#!/usr/bin/env bash
# provision.sh — idempotent provisioning of an opencode CONTAINER machine worker.
#
# One host, one worker: seed -> image -> unit -> (pairing is a separate,
# orchestrator-driven step — the join string is single-use/short-TTL).
# Re-running is safe: every step is a no-op when its artifact is present.
#
# Usage:
#   provision.sh --name <worker> [options]
#
# Options:
#   --name <n>            worker name (container/unit/seed suffix; REQUIRED)
#   --idle-minutes <n>    backstop idle threshold (default 15)
#   --seed <path>         seed file (default ~/.config/opencode/seeds/<name>)
#   --home-url <url>      home link ws:// URL (default: parsed from the
#                         host's ~/.config/opencode/machines.json)
#   --home-key <key>      home ed25519 pub, base64url (same default source)
#   --image <tag>         worker image (default oc-worker-base:latest;
#                         per-project dep images: project-image.sh)
#   --runtime <r>         container|podman|docker (default: auto-detect)
#   --rebuild             force image rebuild (default: rebuild when inputs change)
#   --no-guard            Linux only: skip the systemd-inhibit sleep guard
#   --check               report state only, change nothing (exit 0 = ready)
#   --dry-run             print actions, execute nothing
#
# Env overrides read for --check/--dry-run parity: none beyond the flags.
# See docs/opencode-machines.md §cashew-ctr / §pine-ctr for the design.
set -euo pipefail

NAME="" IDLE_MINUTES=15 SEED="" HOME_URL="" HOME_KEY="" RUNTIME=""
IMAGE="oc-worker-base:latest"
REBUILD=0 CHECK=0 DRYRUN=0 NO_GUARD=0

die() { echo "provision: $*" >&2; exit 1; }
info() { echo "provision: $*"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --name) NAME="${2:?}"; shift 2 ;;
    --idle-minutes) IDLE_MINUTES="${2:?}"; shift 2 ;;
    --seed) SEED="${2:?}"; shift 2 ;;
    --home-url) HOME_URL="${2:?}"; shift 2 ;;
    --home-key) HOME_KEY="${2:?}"; shift 2 ;;
    --image) IMAGE="${2:?}"; shift 2 ;;
    --runtime) RUNTIME="${2:?}"; shift 2 ;;
    --rebuild) REBUILD=1; shift ;;
    --no-guard) NO_GUARD=1; shift ;;
    --check) CHECK=1; shift ;;
    --dry-run) DRYRUN=1; shift ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done
[ -n "$NAME" ] || die "--name is required"
case "$IDLE_MINUTES" in (*[!0-9]*|'') die "--idle-minutes must be a positive integer" ;; esac

REPO_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
KIT="$REPO_ROOT/setup/opencode"
BUILD_DIR="${TMPDIR:-/tmp}/oc-worker-build"
SEED="${SEED:-$HOME/.config/opencode/seeds/$NAME}"
UNIT_NAME="oc-worker-$NAME"
STATE_DIR="$HOME/.local/state/opencode"
ACTIVITY_FILE="$STATE_DIR/worker-activity"
JOB_LEASE_FILE="$STATE_DIR/worker-activity.jobs.$NAME"
LABEL="com.margeyshah.opencode-machine-worker-$NAME"

run() { if [ "$DRYRUN" = 1 ]; then echo "+ $*"; else "$@"; fi; }

# --- runtime detection -----------------------------------------------------
# ssh sessions often lack /opt/homebrew/bin (mac) — probe known install
# locations, not just PATH (the same gotcha as Pine's nvm node).
RT_BIN=""
resolve_rt_bin() {  # $1 = runtime short name -> echoes absolute path
  local cand
  local resolved
  for cand in "$1" "/opt/homebrew/bin/$1" "/usr/local/bin/$1" "/usr/bin/$1"; do
    if resolved="$(command -v "$cand" 2>/dev/null)"; then echo "$resolved"; return 0; fi
  done
  return 1
}
detect_runtime() {
  if [ -n "$RUNTIME" ]; then
    RT_BIN="$(resolve_rt_bin "$RUNTIME")" || die "--runtime $RUNTIME not resolvable on this host"
    return 0
  fi
  local r
  # order: container (Apple/mac), podman (cashew rootless; docker is its shim
  # there — podman first), docker.
  for r in container podman docker; do
    if RT_BIN="$(resolve_rt_bin "$r")"; then RUNTIME="$r"; return 0; fi
  done
  return 1
}
runtime_bin() { echo "$RT_BIN"; }

image_exists() {  # $1 = image ref (repo:tag)
  case "$RUNTIME" in
    # container image ls prints name / tag / ID columns — match both parts
    container) "$(runtime_bin)" image ls 2>/dev/null |
                 awk -v r="${1%%:*}" -v t="${1##*:}" '$1==r && $2==t {found=1} END {exit !found}' ;;
    podman) "$(runtime_bin)" image exists "$1" 2>/dev/null ;;
    docker) "$(runtime_bin)" image inspect "$1" >/dev/null 2>&1 ;;
  esac
}

preclean_cmd() {  # kill/delete the stale container before a (re)start
  case "$RUNTIME" in
    container) echo "$(runtime_bin) kill oc-worker-$NAME 2>/dev/null; $(runtime_bin) delete oc-worker-$NAME 2>/dev/null; true" ;;
    *) echo "$(runtime_bin) rm -f oc-worker-$NAME 2>/dev/null; true" ;;
  esac
}

image_exists_base() {
  case "$RUNTIME" in
    container) "$(runtime_bin)" image ls 2>/dev/null | grep -q oc-worker-base ;;
    podman) "$(runtime_bin)" image exists "$IMAGE" 2>/dev/null ;;
    docker) "$(runtime_bin)" image inspect "$IMAGE" >/dev/null 2>&1 ;;
  esac
}

# --- seed (node >= 22 preferred; openssl fallback) ---------------------------
find_node() {
  if command -v node >/dev/null 2>&1; then
    [ "$(node -p 'Number(process.versions.node.split(".")[0])')" -ge 22 ] && { command -v node; return 0; }
  fi
  # nvm installs (e.g. Pine: not on the ssh default PATH) — newest wins.
  local n
  for n in $(ls -d "$HOME"/.nvm/versions/node/v*/bin/node 2>/dev/null | sort -V); do
    if [ "$("$n" -p 'Number(process.versions.node.split(".")[0])')" -ge 22 ] 2>/dev/null; then echo "$n"; return 0; fi
  done
  return 1
}

ensure_seed() {
  if [ -f "$SEED" ]; then
    local sz; sz="$(wc -c < "$SEED" | tr -d ' ')"
    [ "$sz" = 32 ] || die "seed $SEED exists but is $sz bytes (want raw 32)"
    info "seed present: $SEED (32B)"
    return 0
  fi
  [ "$DRYRUN" = 1 ] && { info "+ generate seed -> $SEED"; return 0; }
  mkdir -p "$(dirname "$SEED")"; chmod 700 "$(dirname "$SEED")"
  local tmp; tmp="$(mktemp)"
  if NODE_BIN="$(find_node)"; then
    "$NODE_BIN" -e '
      const c = require("crypto"), f = require("fs");
      const { privateKey } = c.generateKeyPairSync("ed25519");
      f.writeFileSync(process.argv[1],
        privateKey.export({ type: "pkcs8", format: "der" }).subarray(-32), { mode: 0o600 });
    ' "$tmp"
  elif command -v openssl >/dev/null 2>&1; then
    # PKCS8 ed25519 DER = 16-byte prefix + 32-byte seed; last 32 = the seed.
    openssl genpkey -algorithm ed25519 -out "$tmp.pem" 2>/dev/null
    openssl pkey -in "$tmp.pem" -outform DER 2>/dev/null | tail -c 32 > "$tmp"
    rm -f "$tmp.pem"
  else
    rm -f "$tmp"; die "need node >= 22 or openssl to generate a seed"
  fi
  chmod 600 "$tmp"; mv "$tmp" "$SEED"
  info "seed generated: $SEED (32B, 600)"
  info "NEXT (pairing — separate step, join string is short-TTL; docs §Pairing):"
  info "  home: opencode machine add $NAME --replace --url <home-url>   # -> ocjoin_..."
  info "  here: node <repo>/setup/opencode/container-worker/pair.mjs - $SEED"
}

# --- image -------------------------------------------------------------------
worker_image_fingerprint() {
  local checksum hashes
  local -a checksum_args=() build_inputs=(
    machine-worker.mjs
    container-worker/Dockerfile
    container-worker/entrypoint.sh
  )
  if command -v sha256sum >/dev/null 2>&1; then
    checksum=sha256sum
  elif command -v shasum >/dev/null 2>&1; then
    checksum=shasum
    checksum_args=(-a 256)
  else
    die "need sha256sum or shasum to fingerprint the worker image inputs"
  fi
  hashes="$(cd "$KIT" && "$checksum" "${checksum_args[@]}" "${build_inputs[@]}")"
  printf '%s\n' "$hashes" | "$checksum" "${checksum_args[@]}" | awk '{print $1}'
}

ensure_image() {
  if [ "$IMAGE" != "oc-worker-base:latest" ]; then
    # Per-project dep image: built by project-image.sh, not here. Verify
    # presence only; this provisioning path manages the shared base image.
    if image_exists "$IMAGE"; then info "image present: $IMAGE"; else
      die "image $IMAGE missing — build it first: project-image.sh --project <dir>"
    fi
  fi

  local fingerprint stamp
  fingerprint="$(worker_image_fingerprint)"
  stamp="$HOME/.local/state/opencode/oc-worker-base.${RUNTIME}.fingerprint"
  if image_exists_base && [ "$REBUILD" = 0 ]; then
    if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$fingerprint" ]; then
      info "base image current: oc-worker-base:latest (build inputs unchanged)"
      return 0
    fi
    info "base image outdated or unstamped: rebuilding from current build inputs"
  fi
  [ "$DRYRUN" = 1 ] && { info "+ stage kit + build oc-worker-base:latest ($RUNTIME)"; return 0; }
  mkdir -p "$BUILD_DIR/container-worker"
  cp "$KIT/machine-worker.mjs" "$BUILD_DIR/machine-worker.mjs"
  cp "$KIT/container-worker/Dockerfile" "$KIT/container-worker/entrypoint.sh" "$BUILD_DIR/container-worker/"
  ( cd "$BUILD_DIR" && "$(runtime_bin)" build -t oc-worker-base:latest -f container-worker/Dockerfile . )
  mkdir -p "$(dirname "$stamp")"
  local stamp_tmp="${stamp}.$$"
  printf '%s\n' "$fingerprint" > "$stamp_tmp"
  mv -f "$stamp_tmp" "$stamp"
  info "image built: oc-worker-base:latest"
}

# --- home link config (machines.json is the single source on the host) -------
load_home_cfg() {
  [ -n "$HOME_URL" ] && [ -n "$HOME_KEY" ] && return 0
  local mj="$HOME/.config/opencode/machines.json"
  [ -f "$mj" ] || die "no --home-url/--home-key and no $mj to parse"
  local py=""
  command -v python3 >/dev/null 2>&1 && py=python3
  [ -z "$py" ] && command -v node >/dev/null 2>&1 && py=node
  [ -n "$py" ] || die "need python3 or node to parse machines.json (or pass --home-url/--home-key)"
  if [ "$py" = python3 ]; then
    HOME_URL="${HOME_URL:-$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("url",""))' "$mj")}"
    HOME_KEY="${HOME_KEY:-$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("home",""))' "$mj")}"
  else
    HOME_URL="${HOME_URL:-$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).url||"")' "$mj")}"
    HOME_KEY="${HOME_KEY:-$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).home||"")' "$mj")}"
  fi
  [ -n "$HOME_URL" ] && [ -n "$HOME_KEY" ] || die "machines.json lacks url/home — pass --home-url/--home-key"
}

# --- unit install (mac: launchd, linux: systemd --user) ----------------------
run_cmd_str() {  # the container-run line (seed on stdin, mounted host activity/job state)
  echo "$(preclean_cmd); mkdir -p $STATE_DIR; cat $SEED | $(runtime_bin) run -i --rm --name oc-worker-$NAME \
    -v $STATE_DIR:$STATE_DIR \
    -e HOME_URL=$HOME_URL -e HOME_KEY=$HOME_KEY \
    -e BACKSTOP_TOUCH=$ACTIVITY_FILE -e WORKER_JOB_LEASE_FILE=$JOB_LEASE_FILE -e BACKSTOP_IDLE_MINUTES=$IDLE_MINUTES $IMAGE"
}

install_unit() {
  detect_runtime
  load_home_cfg
  if [ "$(uname)" = Darwin ]; then
    local tpl="$KIT/container-worker/oc-worker.plist.template"
    local dst="$HOME/Library/LaunchAgents/$LABEL.plist"
    [ -f "$tpl" ] || die "template missing: $tpl"
    if [ "$DRYRUN" = 1 ]; then info "+ render plist -> $dst; bootout+bootstrap $LABEL"; return 0; fi
    mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs" "$STATE_DIR"
    sed -e "s|__NAME__|$NAME|g" -e "s|__HOME__|$HOME|g" -e "s|__RUNTIME__|$(runtime_bin)|g" \
        -e "s|__HOME_URL__|$HOME_URL|g" -e "s|__HOME_KEY__|$HOME_KEY|g" \
        -e "s|__IDLE_MINUTES__|$IDLE_MINUTES|g" -e "s|__IMAGE__|$IMAGE|g" \
        -e "s|__STATE_DIR__|$STATE_DIR|g" -e "s|__ACTIVITY_FILE__|$ACTIVITY_FILE|g" \
        -e "s|__JOB_LEASE_FILE__|$JOB_LEASE_FILE|g" "$tpl" > "$dst"
    plutil -lint "$dst" >/dev/null || die "plist lint failed: $dst"
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "$dst"
    info "launchd unit installed+started: $LABEL"
  else
    local tpl="$KIT/container-worker/oc-worker.service.template"
    local dst="$HOME/.config/systemd/user/$UNIT_NAME.service"
    [ -f "$tpl" ] || die "template missing: $tpl"
    local inhibit=""
    if [ "$NO_GUARD" != 1 ] && command -v systemd-inhibit >/dev/null 2>&1; then
      # Delay is a best-effort backstop only; fleet-keep-awake consumes the
      # shared host activity/job lease for actual job-lifetime protection. The
      # delay inhibitor still yields to explicit owner sleep.
      inhibit="systemd-inhibit --what=sleep --mode=delay --who=oc-worker --why=${NAME}_container_window"
    fi
    # Docker runtime: the unit process needs docker.sock access. A user
    # manager started before `usermod -aG docker` carries STALE groups, and
    # SupplementaryGroups= cannot fix that (an unprivileged manager cannot
    # setgroups() to a group it does not itself hold — the unit dies with
    # 216/GROUP). Wrap the docker calls in setuid `sg docker -c` instead:
    # it switches groups from the GROUP DATABASE regardless of the manager's
    # state (and keeps working after a re-login refreshes it).
    local gwrap="/bin/sh -c"
    if [ "$RUNTIME" = docker ]; then
      id -nG "$(id -un)" | grep -qw docker ||
        die "docker runtime: $(id -un) is not in the docker group — sudo usermod -aG docker $(id -un), then re-run"
      id -nG | grep -qw docker ||
        info "note: this shell lacks the docker group (stale session — predates usermod);" \
             "provision's own docker steps may need: sg docker -c '<command>'"
      gwrap="sg docker -c"
    fi
    mkdir -p "$STATE_DIR"
    local body
    body="$(sed -e "s|__NAME__|$NAME|g" -e "s|__HOME__|$HOME|g" -e "s|__RUNTIME__|$(runtime_bin)|g" \
          -e "s|__HOME_URL__|$HOME_URL|g" -e "s|__HOME_KEY__|$HOME_KEY|g" \
          -e "s|__IDLE_MINUTES__|$IDLE_MINUTES|g" -e "s|__SEED__|$SEED|g" \
          -e "s|__INHIBIT__|$inhibit|g" -e "s|__PRECLEAN__|$(preclean_cmd)|g" \
          -e "s|__IMAGE__|$IMAGE|g" -e "s|__GROUPWRAP__|$gwrap|g" \
          -e "s|__STATE_DIR__|$STATE_DIR|g" -e "s|__ACTIVITY_FILE__|$ACTIVITY_FILE|g" \
          -e "s|__JOB_LEASE_FILE__|$JOB_LEASE_FILE|g" "$tpl")"
    if [ "$DRYRUN" = 1 ]; then info "+ render unit -> $dst"; info "$body"; return 0; fi
    if ! systemctl --user show-environment >/dev/null 2>&1; then
      # No user systemd (container test, headless): install the file, print the
      # manual commands — degrade cleanly (AGENTS.md no-op rule).
      mkdir -p "$(dirname "$dst")"; printf '%s\n' "$body" > "$dst"
      info "user systemd unavailable — unit file installed at $dst; enable with:"
      info "  systemctl --user daemon-reload && systemctl --user enable --now $UNIT_NAME"
      return 0
    fi
    mkdir -p "$(dirname "$dst")"; printf '%s\n' "$body" > "$dst"
    systemctl --user daemon-reload
    systemctl --user enable "$UNIT_NAME"
    systemctl --user restart "$UNIT_NAME"
    info "systemd user unit installed+started: $UNIT_NAME"
  fi
}

# --- state report ------------------------------------------------------------
do_check() {
  local rc=0
  detect_runtime || info "runtime: NONE found (image check limited)"
  [ -z "$RUNTIME" ] && rc=1
  if [ -f "$SEED" ] && [ "$(wc -c < "$SEED" | tr -d ' ')" = 32 ]; then
    info "seed: OK ($SEED)"
  else info "seed: MISSING/INVALID ($SEED)"; rc=1; fi
  if [ -z "$RUNTIME" ]; then info "image: UNKNOWN (no runtime)"
  elif image_exists "$IMAGE"; then info "image: OK ($IMAGE, $RUNTIME)"; else info "image: MISSING ($IMAGE, $RUNTIME)"; rc=1; fi
  if [ "$(uname)" = Darwin ]; then
    local dst="$HOME/Library/LaunchAgents/$LABEL.plist"
    if [ -f "$dst" ] && launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
      info "unit: OK (loaded: $LABEL)"
    else info "unit: plist=$([ -f "$dst" ] && echo present || echo missing) loaded=no"; rc=1; fi
  else
    local dst="$HOME/.config/systemd/user/$UNIT_NAME.service"
    if [ -f "$dst" ]; then
      if systemctl --user show-environment >/dev/null 2>&1 && systemctl --user is-active --quiet "$UNIT_NAME"; then
        info "unit: OK (active: $UNIT_NAME)"
      else info "unit: file present, not active (user systemd: $(systemctl --user show-environment >/dev/null 2>&1 && echo up || echo down))"; rc=1; fi
    else info "unit: MISSING ($dst)"; rc=1; fi
  fi
  [ "$rc" = 0 ] && info "READY" || info "NOT READY (rc=$rc)"
  return "$rc"
}

# --- owner-setup summary (informational; never executed) ---------------------
owner_summary() {
  cat <<EOF

provision: owner-setup lines for this worker (copy-paste, on the hosts named):
  # suspend-on-done (wake-api ssh-exec suspend) — on $( [ "$(uname)" = Darwin ] && echo "the sleep guard host" || echo "$NAME's host" ):
  echo 'margey ALL=(root) NOPASSWD: /usr/bin/systemctl suspend' | sudo tee /etc/sudoers.d/wake-api-suspend && sudo chmod 440 /etc/sudoers.d/wake-api-suspend
  # linger (user units survive logout) — Linux hosts only:
  loginctl enable-linger margey
  # wake-api key seed (Pistachio, docker sudo) — enables /sleep/<alias>:
  sudo docker exec -i -u 0 wake-on-lan sh -c 'cat > /data/id_ed25519_wakeapi && chown 10001:10001 /data/id_ed25519_wakeapi && chmod 600 /data/id_ed25519_wakeapi' < ~/.ssh/id_ed25519_wakeapi
EOF
}

# --- main --------------------------------------------------------------------
if [ "$CHECK" = 1 ]; then do_check; exit $?; fi
detect_runtime || die "no container runtime found (container/podman/docker); pass --runtime"
info "runtime=$RUNTIME name=$NAME idle=${IDLE_MINUTES}min dry-run=$DRYRUN"
ensure_seed
ensure_image
install_unit
if [ "$DRYRUN" != 1 ]; then owner_summary; fi
info "done. Verify from the home: opencode machine list (expect $NAME online after pairing)."