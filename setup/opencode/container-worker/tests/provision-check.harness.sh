#!/usr/bin/env bash
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/../../../.." && pwd)
PROVISION="$ROOT/setup/opencode/container-worker/provision.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home/.config/opencode/seeds" "$TMP/home/.config/opencode"
printf '%032d' 0 > "$TMP/home/.config/opencode/seeds/test-ctr"
cat > "$TMP/bin/systemctl" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "$TMP/bin/systemctl"
cat > "$TMP/bin/podman" <<'SH'
#!/usr/bin/env bash
set -e
if [[ "$1" == --version ]]; then echo 'podman version test'; exit 0; fi
if [[ "$1" == image && "$2" == exists ]]; then
  [[ "$3" == oc-worker-base:latest ]] && exit 0
  exit 1
fi
if [[ "$1" == build ]]; then
  printf '%s\n' "$*" >> "$BUILD_LOG"
  exit 0
fi
exit 91
SH
chmod +x "$TMP/bin/podman"
set +e
output=$(HOME="$TMP/home" PATH="$TMP/bin:$PATH" bash "$PROVISION" --check --name test-ctr --runtime podman 2>&1)
check_rc=$?
set -e
[[ $check_rc -eq 1 ]] || { printf 'expected NOT READY rc=1, got %s\n%s\n' "$check_rc" "$output" >&2; exit 1; }
grep -q 'seed: OK' <<<"$output"
grep -q 'image: OK' <<<"$output"
grep -q 'NOT READY' <<<"$output" # no live service/unit exists in the fixture
if HOME="$TMP/home" PATH="$TMP/bin:$PATH" bash "$PROVISION" --check --name test-ctr --runtime podman --image missing:latest >/dev/null 2>&1; then
  echo 'missing project image unexpectedly passed check' >&2; exit 1
fi
# Render both OS templates against the same host-state mount contract.
cat > "$TMP/home/.config/opencode/machines.json" <<'JSON'
{"url":"ws://home:4096","home":"test-key"}
JSON
# Linux render uses an unavailable systemd manager, leaving the generated unit for inspection.
mkdir -p "$TMP/build"
BUILD_LOG="$TMP/builds.log" TMPDIR="$TMP/build" HOME="$TMP/home" PATH="$TMP/bin:$PATH" \
  bash "$PROVISION" --name test-ctr --runtime podman > "$TMP/first-provision.log"
[[ $(wc -l < "$TMP/builds.log") -eq 1 ]] || { echo 'unstamped base image must build once' >&2; exit 1; }
BUILD_LOG="$TMP/builds.log" TMPDIR="$TMP/build" HOME="$TMP/home" PATH="$TMP/bin:$PATH" \
  bash "$PROVISION" --name test-ctr --runtime podman > "$TMP/second-provision.log"
grep -q 'base image current' "$TMP/second-provision.log"
[[ $(wc -l < "$TMP/builds.log") -eq 1 ]] || { echo 'unchanged worker image must not rebuild' >&2; exit 1; }

# A deployed machine-worker source change invalidates the stamp and rebuilds once.
FINGERPRINT_REPO="$TMP/fingerprint-repo"
mkdir -p "$FINGERPRINT_REPO/setup/opencode/container-worker"
cp "$PROVISION" "$FINGERPRINT_REPO/setup/opencode/container-worker/provision.sh"
cp "$ROOT/setup/opencode/machine-worker.mjs" "$FINGERPRINT_REPO/setup/opencode/machine-worker.mjs"
cp "$ROOT/setup/opencode/container-worker/Dockerfile" \
  "$ROOT/setup/opencode/container-worker/entrypoint.sh" \
  "$ROOT/setup/opencode/container-worker/oc-worker.service.template" \
  "$FINGERPRINT_REPO/setup/opencode/container-worker/"
chmod +x "$FINGERPRINT_REPO/setup/opencode/container-worker/provision.sh"
FINGERPRINT_PROVISION="$FINGERPRINT_REPO/setup/opencode/container-worker/provision.sh"
BUILD_LOG="$TMP/builds.log" TMPDIR="$TMP/build" HOME="$TMP/home" PATH="$TMP/bin:$PATH" \
  bash "$FINGERPRINT_PROVISION" --name test-ctr --runtime podman > "$TMP/unchanged-fixture.log"
grep -q 'base image current' "$TMP/unchanged-fixture.log"
[[ $(wc -l < "$TMP/builds.log") -eq 1 ]] || { echo 'same source fingerprint must be idempotent' >&2; exit 1; }
printf '\n// fingerprint harness source change\n' >> "$FINGERPRINT_REPO/setup/opencode/machine-worker.mjs"
BUILD_LOG="$TMP/builds.log" TMPDIR="$TMP/build" HOME="$TMP/home" PATH="$TMP/bin:$PATH" \
  bash "$FINGERPRINT_PROVISION" --name test-ctr --runtime podman > "$TMP/changed-fixture.log"
grep -q 'image built: oc-worker-base:latest' "$TMP/changed-fixture.log"
[[ $(wc -l < "$TMP/builds.log") -eq 2 ]] || { echo 'changed worker source must rebuild once' >&2; exit 1; }
BUILD_LOG="$TMP/builds.log" TMPDIR="$TMP/build" HOME="$TMP/home" PATH="$TMP/bin:$PATH" \
  bash "$FINGERPRINT_PROVISION" --name test-ctr --runtime podman > "$TMP/changed-again.log"
[[ $(wc -l < "$TMP/builds.log") -eq 2 ]] || { echo 'repeated changed fingerprint must not rebuild' >&2; exit 1; }

linux_unit="$TMP/home/.config/systemd/user/oc-worker-test-ctr.service"
grep -F -- "-v $TMP/home/.local/state/opencode:$TMP/home/.local/state/opencode" "$linux_unit" >/dev/null
grep -F -- "BACKSTOP_TOUCH=$TMP/home/.local/state/opencode/worker-activity" "$linux_unit" >/dev/null
grep -F -- "WORKER_JOB_LEASE_FILE=$TMP/home/.local/state/opencode/worker-activity.jobs.test-ctr" "$linux_unit" >/dev/null
# The macOS template uses the identical mount/env paths (validated structurally here).
plist="$ROOT/setup/opencode/container-worker/oc-worker.plist.template"
grep -F -- '-v __STATE_DIR__:__STATE_DIR__' "$plist" >/dev/null
grep -F -- 'BACKSTOP_TOUCH=__ACTIVITY_FILE__' "$plist" >/dev/null
grep -F -- 'WORKER_JOB_LEASE_FILE=__JOB_LEASE_FILE__' "$plist" >/dev/null
echo 'provision check harness: PASS'
