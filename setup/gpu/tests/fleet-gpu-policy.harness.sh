#!/usr/bin/env bash
# fleet-gpu-policy.harness.sh — focused tests for the L3 GPU-policy scripts
# (owner validation list 2026-12-23: "a small harness for the state-file
# writer (schema, below_floor/in_use verdicts, handoff_targets) + any new
# policy helpers").
#
# Run: bash setup/gpu/tests/fleet-gpu-policy.harness.sh
#
# Method: fake HOME-free environment — a fake repo (env.zsh with test host
# lists) via FLEET_REPO_DIR, fake free/nvidia-smi/sudo/ps/pgrep on PATH,
# FLEET_LLM_TIER_STATE pointed at a temp file. No host state is touched.
# Verdicts under test mirror setup/lib.sh (lib_should_handoff_work /
# lib_llm_tier_stop_services) and the fleet-handoff.js state contract.
set -u

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/fleet-gpu-harness.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
# HOME override: the scripts under test default their state dirs to
# $HOME/.local/state/fleet — keep every write inside $TMP (never touch the
# real home of the machine running the harness).
export HOME="$TMP/home"
mkdir -p "$HOME"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf 'ok %s\n' "$*"; }
not_ok() { FAIL=$((FAIL+1)); printf 'not ok %s — %s\n' "$*" >&2; }

# ---- expected values derived from the REAL env.zsh (no pinned drift) ----
(
    # shellcheck disable=SC1091
    . "$REPO/dotfiles/zsh/env.zsh"
    printf '%s\n' "${HOSTS_WORK_HANDOFF[@]}" > "$TMP/expected-targets"
    printf '%s\n' "$LLM_WORK_MIN_FREE_MB" > "$TMP/expected-floor"
) || { echo "harness: cannot read env.zsh"; exit 1; }
EXPECTED_FLOOR="$(cat "$TMP/expected-floor")"
EXPECTED_TARGETS_JSON="$(awk 'BEGIN{printf "["} {printf "%s\"%s\"", (NR>1?",":""), $0} END{printf "]"}' "$TMP/expected-targets")"

# ---- fake binaries ----------------------------------------------------------
mkdir -p "$TMP/bin" "$TMP/emptybin"
# emptybin: bash + the coreutils the no-GPU paths need, WITHOUT any
# nvidia-smi — the "clean no-op on a unified-memory host" simulation (a bare
# PATH would not even find bash to launch the scripts under test).
for b in bash sed grep head date mktemp ps awk tr cat uname; do
    ln -s "$(command -v "$b")" "$TMP/emptybin/$b" 2>/dev/null || true
done

cat > "$TMP/bin/free" <<'EOF'
#!/usr/bin/env bash
[ "${FAKE_FREE_FAIL:-0}" = "1" ] && exit 1
printf '               total        used        free      shared  buff/cache   available\n'
printf 'Mem:           64234       51000       %s        120        12000       11000\n' "${FAKE_FREE_MB:-30000}"
EOF

cat > "$TMP/bin/nvidia-smi" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_SMI_LOG:-$TMP/nosmi}" 2>/dev/null || true
case "${1:-}" in
    --query-compute-apps=pid,used_memory)
        for entry in ${FAKE_SMI_APPS:-}; do printf '%s\n' "${entry//,/, }"; done
        ;;
    --query-gpu=*)
        field="${1#--query-gpu=}"
        case "$field" in
            compute_cap)
                [ "${FAKE_SMI_CAP_FAIL:-0}" = "1" ] && exit 1
                printf '%s\n' "${FAKE_SMI_CAP:-8.6}"
                ;;
            name)        printf '%s\n' "${FAKE_SMI_NAME:-NVIDIA GeForce RTX 3080}" ;;
            power.limit) printf '%s\n' "${FAKE_SMI_LIMIT:-350}" ;;
            memory.used) printf '%s\n' "${FAKE_SMI_VRAM_USED:-0}" ;;
            *) exit 1 ;;
        esac
        ;;
    -pl|-lgc|-rgc) exit "${FAKE_SMI_RC:-0}" ;;
    *) exit 0 ;;
esac
EOF

cat > "$TMP/bin/sudo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_SUDO_LOG:-/dev/null}"
# drop sudo flags (-n etc.), exec the rest
while [ "${1:0:1}" = "-" ]; do shift; done
exec "$@"
EOF

cat > "$TMP/bin/ps" <<'EOF'
#!/usr/bin/env bash
# minimal: ps -o comm= -p PID  -> name from FAKE_PS_MAP ("pid:name ..." pairs)
pid=""
prev=""
for a in "$@"; do
    [ "$prev" = "-p" ] && pid="$a"
    prev="$a"
done
[ -n "$pid" ] || exit 1
for entry in ${FAKE_PS_MAP:-}; do
    [ "${entry%%:*}" = "$pid" ] && { printf '%s\n' "${entry#*:}"; exit 0; }
done
exit 1
EOF

cat > "$TMP/bin/pgrep" <<'EOF'
#!/usr/bin/env bash
# minimal: pgrep -f NAME -> 0 when NAME in FAKE_PGREP_NAMES
for n in ${FAKE_PGREP_NAMES:-}; do
    [ "$n" = "${2:-}" ] && exit 0
done
exit 1
EOF

chmod +x "$TMP/bin/"*

# ---- fake repo (env.zsh with test host lists) --------------------------------
make_envzsh() {
    local prim="$1" back="$2"
    mkdir -p "$TMP/repo/dotfiles/zsh"
    sed -e "s|^export HOSTS_LLM_PRIMARY=(.*)|export HOSTS_LLM_PRIMARY=( $prim )|" \
        -e "s|^export HOSTS_LLM_BACKUP=(.*)|export HOSTS_LLM_BACKUP=( $back )|" \
        "$REPO/dotfiles/zsh/env.zsh" > "$TMP/repo/dotfiles/zsh/env.zsh"
}

run_writer() {
    HOST="${TEST_HOST:-TestBox}" \
    FLEET_REPO_DIR="$TMP/repo" \
    FLEET_LLM_TIER_STATE="$TMP/state.json" \
    FLEET_GPU_CONF="${TEST_CONF:-$TMP/nonexistent-conf}" \
    PATH="$TMP/bin:$PATH" \
    bash "$REPO/setup/gpu/write-llm-tier-state.sh" >/dev/null 2>&1
}

state_field() {
    python3 - "$TMP/state.json" "$1" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
v = d[sys.argv[2]]
if v is None:
    print("None")
elif isinstance(v, bool):
    print(str(v).lower())
elif isinstance(v, str):
    print(v)
else:
    print(json.dumps(v, separators=(",", ":")))
PYEOF
}

state_keys() {
    python3 - "$TMP/state.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
print(",".join(sorted(d.keys())))
PYEOF
}

# ---- T1: tier-2 below floor — schema + verdicts + targets -------------------
make_envzsh '' '"TestBox"'
rm -f "$TMP/state.json"
FAKE_FREE_MB=1000 run_writer
if [ -f "$TMP/state.json" ]; then
    ok "T1 state file written (tier-2)"
else
    not_ok "T1 state file written" "no file at \$FLEET_LLM_TIER_STATE"
fi
[ "$(state_field host)" = "TestBox" ] && ok "T1 host" || not_ok "T1 host" "$(state_field host)"
[ "$(state_field tier)" = "2" ] && ok "T1 tier=2" || not_ok "T1 tier" "$(state_field tier)"
[ "$(state_field free_mb)" = "1000" ] && ok "T1 free_mb" || not_ok "T1 free_mb" "$(state_field free_mb)"
[ "$(state_field floor_mb)" = "$EXPECTED_FLOOR" ] && ok "T1 floor_mb mirrors env.zsh" || not_ok "T1 floor_mb" "$(state_field floor_mb)"
[ "$(state_field below_floor)" = "true" ] && ok "T1 below_floor=true (1000 < $EXPECTED_FLOOR)" || not_ok "T1 below_floor" "$(state_field below_floor)"
[ "$(state_field handoff_targets)" = "$EXPECTED_TARGETS_JSON" ] && ok "T1 handoff_targets = HOSTS_WORK_HANDOFF snapshot" || not_ok "T1 targets" "$(state_field handoff_targets)"
[ "$(state_field handoff_started_at)" != "None" ] && ok "T1 handoff_started_at set on handoff verdict" || not_ok "T1 started_at" "null while handing off"

# ---- T7: exact schema key set -------------------------------------------------
GOT_KEYS="$(state_keys)"
WANT_KEYS="below_floor,floor_mb,free_mb,generated_at,handoff_started_at,handoff_targets,host,in_use,tier"
[ "$GOT_KEYS" = "$WANT_KEYS" ] && ok "T7 schema key set exact (L2 contract)" || not_ok "T7 keys" "$GOT_KEYS"

# ---- T6: handoff_started_at lifecycle (set -> cleared -> set) -----------------
FAKE_FREE_MB=30000 run_writer
[ "$(state_field below_floor)" = "false" ] && ok "T6 healthy: below_floor=false" || not_ok "T6 below_floor" "$(state_field below_floor)"
[ "$(state_field handoff_started_at)" = "None" ] && ok "T6 healthy: started_at cleared" || not_ok "T6 cleared" "$(state_field handoff_started_at)"
FAKE_FREE_MB=1000 run_writer
[ "$(state_field handoff_started_at)" != "None" ] && ok "T6 below floor again: started_at set" || not_ok "T6 re-set" "null"

# ---- T3: free undetectable -> degrade eligible --------------------------------
FAKE_FREE_FAIL=1 run_writer
[ "$(state_field free_mb)" = "None" ] && ok "T3 undetectable: free_mb=null" || not_ok "T3 free_mb" "$(state_field free_mb)"
[ "$(state_field below_floor)" = "false" ] && ok "T3 undetectable: below_floor=false (eligible)" || not_ok "T3 below_floor" "$(state_field below_floor)"

# ---- T2: tier-1 ---------------------------------------------------------------
make_envzsh '"TestBox"' ''
rm -f "$TMP/state.json"
FAKE_FREE_MB=1000 run_writer
[ "$(state_field tier)" = "1" ] && ok "T2 tier=1 (primary)" || not_ok "T2 tier" "$(state_field tier)"
[ "$(state_field below_floor)" = "true" ] && ok "T2 tier-1 floor verdict still computed" || not_ok "T2 below_floor" "$(state_field below_floor)"
[ "$(state_field handoff_started_at)" = "None" ] && ok "T2 tier-1 never hands off (started_at null)" || not_ok "T2 started_at" "$(state_field handoff_started_at)"

# ---- T8: non-LLM host -> no-op (no file) ---------------------------------------
make_envzsh '"TestBox"' ''
rm -f "$TMP/state.json"
TEST_HOST=OtherBox FAKE_FREE_MB=100 run_writer
[ ! -f "$TMP/state.json" ] && ok "T8 non-LLM host: no state file (no-op)" || not_ok "T8 no-op" "file written for a non-LLM host"

# ---- T4: in_use — VRAM holder analysis (engine vs non-engine) ------------------
make_envzsh '' '"TestBox"'
rm -f "$TMP/state.json"
FAKE_SMI_APPS="4242,5000" FAKE_PS_MAP="4242:firefox" FAKE_FREE_MB=30000 run_writer
[ "$(state_field in_use)" = "true" ] && ok "T4 non-engine VRAM holder -> in_use=true" || not_ok "T4 vram in_use" "$(state_field in_use)"
rm -f "$TMP/state.json"
FAKE_SMI_APPS="4242,5000" FAKE_PS_MAP="4242:strata" FAKE_FREE_MB=30000 run_writer
[ "$(state_field in_use)" = "false" ] && ok "T4 engine's own VRAM -> in_use=false" || not_ok "T4 engine vram" "$(state_field in_use)"

# ---- T5a: Windows Basalt publication (fresh true only; fail open otherwise) ----
make_envzsh '"Element-Windows"' ''
TEST_HOST=Element-Windows
WINSTATE="$TMP/windows-inuse.json"
write_win_state() {
    printf '{"generated_at":"%s","in_use":%s}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" > "$WINSTATE"
}
write_win_state true
rm -f "$TMP/state.json"
TEST_HOST=Element-Windows FLEET_WINDOWS_LLM_IN_USE_STATE="$WINSTATE" run_writer
[ "$(state_field in_use)" = true ] && ok "T5a fresh Windows Basalt true -> in_use=true on primary" || not_ok "T5a Windows true" "$(state_field in_use)"
write_win_state false
TEST_HOST=Element-Windows FLEET_WINDOWS_LLM_IN_USE_STATE="$WINSTATE" run_writer
[ "$(state_field in_use)" = false ] && ok "T5a fresh Windows false clears signal" || not_ok "T5a Windows false" "$(state_field in_use)"
printf '{bad json' > "$WINSTATE"
TEST_HOST=Element-Windows FLEET_WINDOWS_LLM_IN_USE_STATE="$WINSTATE" run_writer
[ "$(state_field in_use)" = false ] && ok "T5a malformed Windows signal fails open" || not_ok "T5a malformed" "$(state_field in_use)"
write_win_state true
# A valid but old signal is also ignored.
python3 - "$WINSTATE" <<'PYEOF'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d["generated_at"]="2000-01-01T00:00:00Z"; json.dump(d,open(p,"w"))
PYEOF
TEST_HOST=Element-Windows FLEET_WINDOWS_LLM_IN_USE_STATE="$WINSTATE" run_writer
[ "$(state_field in_use)" = false ] && ok "T5a stale Windows signal fails open" || not_ok "T5a stale" "$(state_field in_use)"

# ---- T5: in_use — game/proc list (basalt.ps1 -GameProcesses equivalent) --------
printf 'FLEET_GPU_INUSE_PROCS="steam"\n' > "$TMP/conf"
rm -f "$TMP/state.json"
TEST_CONF="$TMP/conf" FAKE_PGREP_NAMES="steam" FAKE_FREE_MB=30000 run_writer
[ "$(state_field in_use)" = "true" ] && ok "T5 INUSE_PROCS match -> in_use=true" || not_ok "T5 procs in_use" "$(state_field in_use)"
rm -f "$TMP/state.json"
TEST_CONF="$TMP/conf" FAKE_PGREP_NAMES="" FAKE_FREE_MB=30000 run_writer
[ "$(state_field in_use)" = "false" ] && ok "T5 no proc match -> in_use=false" || not_ok "T5 no match" "$(state_field in_use)"

# ---- T9: select-engine (Blackwell -> basalt, else -> strata, none) -------------
sel() { PATH="$TMP/bin:$PATH" FAKE_SMI_CAP="${1:-8.6}" FAKE_SMI_NAME="${2:-NVIDIA GeForce RTX 3080}" \
        FAKE_SMI_CAP_FAIL="${3:-0}" bash "$REPO/setup/gpu/select-engine.sh"; }
[ "$(sel 12.0 'NVIDIA GeForce RTX 5090')" = "basalt" ] && ok "T9 compute_cap 12.0 -> basalt" || not_ok "T9 cap12" "$(sel 12.0)"
[ "$(sel 8.6 'NVIDIA GeForce RTX 3080')" = "strata" ] && ok "T9 compute_cap 8.6 -> strata" || not_ok "T9 cap86" "$(sel 8.6)"
[ "$(sel 0.0 'NVIDIA GeForce RTX 5090 Ti' 1)" = "basalt" ] && ok "T9 cap query fails + RTX 5xxx name -> basalt" || not_ok "T9 name rule" "$(sel 0.0 'NVIDIA GeForce RTX 5090 Ti' 1)"
[ "$(PATH="$TMP/emptybin" bash "$REPO/setup/gpu/select-engine.sh")" = "none" ] && ok "T9 no nvidia-smi -> none" || not_ok "T9 none" "not none"

# ---- T10: strata-render-launch (corrected flags) --------------------------------
cp "$REPO/setup/gpu/gpu-policy.conf.example" "$TMP/conf"
RENDER="$(FLEET_GPU_CONF="$TMP/conf" PATH="$TMP/bin:$PATH" bash "$REPO/setup/gpu/strata-render-launch.sh" --print)"
for frag in "--family qwen4-35b-a3b" "--model Balanced" "--context 262144" "--kv int8" \
            "--parallel 3" "--drafting dflash2" "--vram-reserve-mib 1024" \
            "--save-preset cashew-256k" "--no-tui"; do
    case "$RENDER" in
        *"$frag"*) ok "T10 render contains '$frag'" ;;
        *) not_ok "T10 render" "missing '$frag' in: $RENDER" ;;
    esac
done
case "$RENDER" in
    *--max-context*) not_ok "T10 render" "regressed to --max-context (engine arg)" ;;
    *) ok "T10 render uses --context (NOT --max-context)" ;;
esac

# ---- T11: fleet-gpu-policy apply (sudo -n + -pl/-lgc/-rgc) ----------------------
rm -f "$TMP/sudo.log"
FLEET_GPU_CONF="$TMP/conf" FAKE_SUDO_LOG="$TMP/sudo.log" FAKE_SMI_LOG="$TMP/smi.log" PATH="$TMP/bin:$PATH" \
    bash "$REPO/setup/gpu/fleet-gpu-policy.sh" apply active >/dev/null 2>&1
grep -q -- "-pl 250" "$TMP/sudo.log" && ok "T11 apply active: sudo -n nvidia-smi -pl 250" || not_ok "T11 active -pl" "$(cat "$TMP/sudo.log" 2>/dev/null)"
grep -q -- "-lgc 210,1400" "$TMP/sudo.log" && ok "T11 apply active: -lgc 210,1400" || not_ok "T11 active -lgc" "$(cat "$TMP/sudo.log" 2>/dev/null)"
rm -f "$TMP/sudo.log"
FLEET_GPU_CONF="$TMP/conf" FAKE_SUDO_LOG="$TMP/sudo.log" PATH="$TMP/bin:$PATH" \
    bash "$REPO/setup/gpu/fleet-gpu-policy.sh" apply idle >/dev/null 2>&1
grep -q -- "-rgc" "$TMP/sudo.log" && ok "T11 apply idle: -rgc" || not_ok "T11 idle -rgc" "$(cat "$TMP/sudo.log" 2>/dev/null)"
grep -q -- "-pl 350" "$TMP/sudo.log" && ok "T11 apply idle: -pl 350" || not_ok "T11 idle -pl" "$(cat "$TMP/sudo.log" 2>/dev/null)"

# ---- T12: no-GPU host -> clean no-op (status + apply) ---------------------------
NOGPU="$(PATH="$TMP/emptybin" FLEET_GPU_CONF="$TMP/conf" bash "$REPO/setup/gpu/fleet-gpu-policy.sh" status 2>&1)"
[ $? -eq 0 ] && ok "T12 status no-GPU: exit 0" || not_ok "T12 status" "$NOGPU"
case "$NOGPU" in
    *"no nvidia-smi"*) ok "T12 status no-GPU: logged no-op" ;;
    *) not_ok "T12 status log" "$NOGPU" ;;
esac
PATH="$TMP/emptybin" FLEET_GPU_CONF="$TMP/conf" bash "$REPO/setup/gpu/fleet-gpu-policy.sh" apply active >/dev/null 2>&1
[ $? -eq 0 ] && ok "T12 apply no-GPU: exit 0 (no-op)" || not_ok "T12 apply" "non-zero"

# ---- T13: prune dry-run default (vision exempt) ----------------------------------
mkdir -p "$TMP/strata-home"
printf '{"id": "qwen4-35b-a3b"}\n' > "$TMP/strata-home/strata-qwen4-35b-a3b-balanced.json"
cat > "$TMP/bin/strata" <<'EOF'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
    "models list") printf 'qwen4-35b-a3b\nvision\nstray-model\n' ;;
    "models remove") printf 'removed %s\n' "${3:-}" ;;
    *) exit 0 ;;
esac
EOF
chmod +x "$TMP/bin/strata"
STRATA_OUT="$(STRATA_HOME="$TMP/strata-home" FLEET_GPU_CONF="$TMP/conf" PATH="$TMP/bin:$PATH" \
    bash "$REPO/setup/gpu/strata-prune-models.sh" 2>&1)"
case "$STRATA_OUT" in
    *"EXEMPT"*"vision"*) ok "T13 dry-run: vision model EXEMPT" ;;
    *) not_ok "T13 vision exempt" "$STRATA_OUT" ;;
esac
case "$STRATA_OUT" in
    *"stray-model"*) ok "T13 dry-run: non-allowlisted id planned for prune" ;;
    *) not_ok "T13 stray plan" "$STRATA_OUT" ;;
esac
case "$STRATA_OUT" in
    *"dry-run complete"*) ok "T13 default is dry-run" ;;
    *) not_ok "T13 dry-run default" "$STRATA_OUT" ;;
esac

# ---- T14: strata-install stable API key (owner 2026-12-23) ----------------------
# Strata regenerates a random key on EVERY start when none is set; the fleet
# supplies a stable one (Basalt api-key-sharing pattern). Method per the
# harness rule: call the REAL script with the minimal env it tolerates —
# fake HOME (exported above), no conf (preset render skips), fakes on PATH:
# fake strata (T13) short-circuits the terminal install (no network), fake
# systemctl + fake flatpak keep the unit/appimage steps inert. Assert on the
# file. Assumes a Linux harness host (strata-install no-ops on Darwin by
# design — the unit is Linux-only).
cat > "$TMP/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_SYSTEMCTL_LOG:-/dev/null}"
exit 0
EOF
cat > "$TMP/bin/flatpak" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$TMP/bin/systemctl" "$TMP/bin/flatpak"

KEYFILE="$HOME/.config/fleet/strata_api_key.env"
run_strata_install() {
    FLEET_GPU_CONF="${TEST_CONF:-$TMP/nonexistent-conf}" PATH="$TMP/bin:$PATH" \
        bash "$REPO/setup/gpu/strata-install.sh" 2>&1
}
rm -f "$KEYFILE"
OUT1="$(run_strata_install)"
[ -f "$KEYFILE" ] && ok "T14 first run creates strata_api_key.env" || not_ok "T14 key file" "missing after first run"
grep -qE '^STRATA_API_KEY=[0-9a-f]{64}$' "$KEYFILE" \
    && ok "T14 key shape STRATA_API_KEY=<64-hex>" \
    || not_ok "T14 key shape" "$(cat "$KEYFILE" 2>/dev/null)"
[ "$(stat -c '%a' "$KEYFILE")" = "600" ] && ok "T14 key file mode 600" || not_ok "T14 mode" "$(stat -c '%a' "$KEYFILE" 2>/dev/null)"
case "$OUT1" in
    *"generated strata API key (once — never regenerated)"*) ok "T14 first run logs generation" ;;
    *) not_ok "T14 gen log" "$OUT1" ;;
esac
cp "$KEYFILE" "$TMP/key-run1"
OUT2="$(run_strata_install)"
cmp -s "$TMP/key-run1" "$KEYFILE" \
    && ok "T14 second run: key byte-identical (never regenerated)" \
    || not_ok "T14 stability" "key changed between runs"
case "$OUT2" in
    *"keeping existing strata API key"*) ok "T14 second run logs keep" ;;
    *) not_ok "T14 keep log" "$OUT2" ;;
esac

# ---- T15: rendered strata-launch unit — stable-key wiring + oneshot shape --------
# Key file first (main: ensure_strata_api_key before install_user_units — the
# unit's EnvironmentFile is REQUIRED, so the unit must never precede it),
# then the rendered unit carries EnvironmentFile + --api-key-env and NO
# secret. Shape (live cashew 2026-12-23): `strata launch --no-tui`
# DAEMONIZES BY DESIGN ("serve, print the address and return": exits 0
# while the server lives on) — so the unit is Type=oneshot +
# RemainAfterExit=yes with an ExecStop, NOT simple+Restart (that
# flap-looped: "Main process exited, status=2/INVALIDARGUMENT" + restart
# storms). conf2 = the example (cashew shape, FLEET_GPU_PORT=8081).
rm -f "$KEYFILE"
cp "$REPO/setup/gpu/gpu-policy.conf.example" "$TMP/conf2"
OUT3="$(FLEET_GPU_CONF="$TMP/conf2" PATH="$TMP/bin:$PATH" bash "$REPO/setup/gpu/strata-install.sh" 2>&1)"
UNIT="$HOME/.config/systemd/user/strata-launch.service"
[ -f "$UNIT" ] && ok "T15 launch unit rendered (preset conf)" || not_ok "T15 unit" "missing after render: $OUT3"
[ -f "$KEYFILE" ] && ok "T15 key file exists alongside the unit install" || not_ok "T15 key ordering" "key file missing"
if [ -f "$UNIT" ]; then
    grep -q '^EnvironmentFile=%h/.config/fleet/strata_api_key.env$' "$UNIT" \
        && ok "T15 unit: EnvironmentFile (required, no dash)" \
        || not_ok "T15 EnvironmentFile" "$(grep -n EnvironmentFile "$UNIT" 2>/dev/null)"
    case "$(grep '^ExecStart=' "$UNIT")" in
        *"--access lan --api-key-env STRATA_API_KEY"*) ok "T15 ExecStart: --api-key-env STRATA_API_KEY (the real flag)" ;;
        *) not_ok "T15 ExecStart flag" "$(grep '^ExecStart=' "$UNIT")" ;;
    esac
    case "$(grep '^ExecStart=' "$UNIT")" in
        *--key-env*) not_ok "T15 ExecStart flag" "regressed to --key-env (strata: 'not a strata launch option')" ;;
        *) ok "T15 ExecStart: no --key-env (the flag strata does not have)" ;;
    esac
    if grep -q 'systemctl --user enable --now strata-launch.service' "$REPO/setup/gpu/strata-install.sh"; then
        not_ok "T15 install activation" "launch unit is enabled/started during install"
    else
        ok "T15 install activation: launch unit remains explicitly startable, not enabled"
    fi
    grep -q '^Type=oneshot$' "$UNIT" \
        && ok "T15 shape: Type=oneshot (launch --no-tui daemonizes by design)" \
        || not_ok "T15 Type" "$(grep '^Type=' "$UNIT" 2>/dev/null)"
    grep -q '^RemainAfterExit=yes$' "$UNIT" \
        && ok "T15 shape: RemainAfterExit=yes" \
        || not_ok "T15 RemainAfterExit" "missing"
    if grep -qE '^Restart(=|Sec=)' "$UNIT"; then
        not_ok "T15 shape" "Restart=/RestartSec= present (flap-loops a daemonizing launch)"
    else
        ok "T15 shape: no Restart=/RestartSec="
    fi
    case "$(grep '^ExecStop=' "$UNIT")" in
        *"strata launch --stop --preset cashew-256k"*) ok "T15 ExecStop: launch --stop --preset <same preset as ExecStart>" ;;
        *) not_ok "T15 ExecStop" "$(grep '^ExecStop=' "$UNIT" 2>/dev/null)" ;;
    esac
    case "$UNIT" in
        *__HOME__*|*__STRATA_PRESET__*|*__STRATA_PORT__*) not_ok "T15 placeholders" "unrendered placeholder in unit" ;;
        *) ok "T15 placeholders rendered (__HOME__/__STRATA_PRESET__/__STRATA_PORT__)" ;;
    esac
    KEYVAL="$(sed -n 's/^STRATA_API_KEY=//p' "$KEYFILE")"
    case "$UNIT" in
        *"$KEYVAL"*) not_ok "T15 secret" "unit embeds the key value" ;;
        *) ok "T15 unit does NOT embed the key value (name-only via --api-key-env)" ;;
    esac
fi
# Source-template check: ExecStop's preset comes from the SAME token as ExecStart's.
TPL="$REPO/setup/systemd/user/strata-launch.service"
ES_TOK="$(sed -n 's|^ExecStart=.*--preset \([^ ]*\).*|\1|p' "$TPL")"
ESSTOP_TOK="$(sed -n 's|^ExecStop=.*--preset \([^ ]*\).*|\1|p' "$TPL")"
if [ -n "$ES_TOK" ] && [ "$ES_TOK" = "$ESSTOP_TOK" ]; then
    ok "T15 template: ExecStart/ExecStop share one preset token ($ES_TOK)"
else
    not_ok "T15 template preset token" "ExecStart='$ES_TOK' ExecStop='$ESSTOP_TOK'"
fi

# ---- T16: launch-port rendering (profile port -> --port; empty -> omitted) -------
# WHY 8081: Steam's steamwebhelper binds 127.0.0.1:8080 on cashew; Strata
# --access lan binds 0.0.0.0:8080 -> EADDRINUSE (live 2026-12-23: "Port 8080
# is already in use"). The profile pins port 8081; unset/empty (the default
# profile) must omit the --port flag ENTIRELY — not a bare `--port `.
printf 'FLEET_GPU_PRESET=port-test\nFLEET_GPU_PORT=8081\n' > "$TMP/conf-port"
FLEET_GPU_CONF="$TMP/conf-port" PATH="$TMP/bin:$PATH" bash "$REPO/setup/gpu/strata-install.sh" >/dev/null 2>&1
case "$(grep '^ExecStart=' "$UNIT" 2>/dev/null)" in
    *"--api-key-env STRATA_API_KEY --port 8081 --no-tui"*) ok "T16 port conf: --port 8081 between the key flag and --no-tui" ;;
    *) not_ok "T16 port present" "$(grep '^ExecStart=' "$UNIT" 2>/dev/null)" ;;
esac
printf 'FLEET_GPU_PRESET=port-test\n' > "$TMP/conf-noport"
FLEET_GPU_CONF="$TMP/conf-noport" PATH="$TMP/bin:$PATH" bash "$REPO/setup/gpu/strata-install.sh" >/dev/null 2>&1
case "$(grep '^ExecStart=' "$UNIT" 2>/dev/null)" in
    *--port*|*__STRATA_PORT__*) not_ok "T16 port omitted" "--port/placeholder leaked into a port-less render" ;;
    *"--api-key-env STRATA_API_KEY --no-tui"*) ok "T16 no-port conf: --port omitted entirely (Strata default 8080)" ;;
    *) not_ok "T16 port omitted" "$(grep '^ExecStart=' "$UNIT" 2>/dev/null)" ;;
esac
printf 'FLEET_GPU_PRESET=port-test\nFLEET_GPU_PORT=\n' > "$TMP/conf-emptyport"
FLEET_GPU_CONF="$TMP/conf-emptyport" PATH="$TMP/bin:$PATH" bash "$REPO/setup/gpu/strata-install.sh" >/dev/null 2>&1
case "$(grep '^ExecStart=' "$UNIT" 2>/dev/null)" in
    *--port*) not_ok "T16 empty port" "--port leaked on FLEET_GPU_PORT=" ;;
    *) ok "T16 empty FLEET_GPU_PORT: --port omitted" ;;
esac

# ---- T17: gpu-policy.conf.j2 renders engine-specific policy fields ------------
# cashew pins port 8081; neither Linux profile invents an unused Basalt queue
# URL. Render the real profile/template with jinja2 when available; otherwise source-check.
PY=""
for cand in python3 /usr/bin/python3; do
    command -v "$cand" >/dev/null 2>&1 || continue
    if "$cand" -c 'import yaml, jinja2' >/dev/null 2>&1; then PY="$cand"; break; fi
done
if [ -n "$PY" ]; then
    "$PY" - "$REPO" "$TMP/conf-cashew" "$TMP/conf-basalt" "$TMP/conf-default" <<'PYEOF'
import sys, yaml, jinja2
repo, out_cashew, out_basalt, out_default = sys.argv[1:5]
ctx = yaml.safe_load(open(repo + "/ansible/group_vars/all.yml"))
env = jinja2.Environment(loader=jinja2.FileSystemLoader(repo + "/ansible/roles/llm_engine/templates"))
tpl = env.get_template("gpu-policy.conf.j2")
for host, out in (("cashew", out_cashew), ("element-windows", out_basalt), ("no-such-fleet-host", out_default)):
    with open(out, "w") as f:
        f.write(tpl.render(inventory_hostname=host,
                           fleet_gpu_profiles=ctx["fleet_gpu_profiles"],
                           fleet_gpu_profile_default=ctx["fleet_gpu_profile_default"]))
PYEOF
    if [ $? -eq 0 ]; then
        grep -q '^FLEET_GPU_PORT=8081$' "$TMP/conf-cashew" \
            && ok "T17 j2 render: cashew -> FLEET_GPU_PORT=8081" \
            || not_ok "T17 cashew port" "$(grep '^FLEET_GPU_PORT' "$TMP/conf-cashew" 2>/dev/null)"
        grep -q '^FLEET_GPU_NAME="NVIDIA GeForce RTX 3080 Ti"$' "$TMP/conf-cashew" \
            && ok "T17 j2 render: cashew GPU name = RTX 3080 Ti (on-box verified)" \
            || not_ok "T17 cashew name" "$(grep '^FLEET_GPU_NAME' "$TMP/conf-cashew" 2>/dev/null)"
        grep -q '^FLEET_GPU_PORT=$' "$TMP/conf-default" \
            && ok "T17 j2 render: default profile -> FLEET_GPU_PORT empty (renderer omits --port)" \
            || not_ok "T17 default port" "$(grep '^FLEET_GPU_PORT' "$TMP/conf-default" 2>/dev/null)"
        grep -q '^FLEET_GPU_ENGINE="basalt"$' "$TMP/conf-basalt" \
            && ok "T17 j2 render: Basalt engine contract" \
            || not_ok "T17 Basalt engine" "$(grep '^FLEET_GPU_ENGINE=' "$TMP/conf-basalt" 2>/dev/null)"
        grep -q '^FLEET_GPU_QUEUE_URL=""$' "$TMP/conf-basalt" \
            && ok "T17 j2 render: Basalt Linux queue URL unspecified" \
            || not_ok "T17 Basalt queue URL" "$(grep '^FLEET_GPU_QUEUE_URL=' "$TMP/conf-basalt" 2>/dev/null)"
        grep -q '^FLEET_GPU_QUEUE_URL="http://127.0.0.1:8081/metrics"$' "$TMP/conf-cashew" \
            && ok "T17 j2 render: Cashew Strata metrics URL" \
            || not_ok "T17 Cashew metrics URL" "$(grep '^FLEET_GPU_QUEUE_URL=' "$TMP/conf-cashew" 2>/dev/null)"
        grep -q '^FLEET_GPU_QUEUE_AUTH_FILE="/.config/fleet/strata_api_key.env"$' "$TMP/conf-cashew" \
            && ok "T17 j2 render: Cashew auth file path without a secret" \
            || not_ok "T17 Cashew auth path" "$(grep '^FLEET_GPU_QUEUE_AUTH_FILE=' "$TMP/conf-cashew" 2>/dev/null)"
        grep -q '^FLEET_GPU_QUEUE_AUTH_FILE=""$' "$TMP/conf-basalt" \
            && ok "T17 j2 render: Basalt auth file unspecified" \
            || not_ok "T17 Basalt auth path" "$(grep '^FLEET_GPU_QUEUE_AUTH_FILE=' "$TMP/conf-basalt" 2>/dev/null)"
        grep -q '^FLEET_GPU_QUEUE_AUTH_FILE=""$' "$TMP/conf-default" \
            && ok "T17 j2 render: default auth file unspecified" \
            || not_ok "T17 default auth path" "$(grep '^FLEET_GPU_QUEUE_AUTH_FILE=' "$TMP/conf-default" 2>/dev/null)"
        grep -q '^FLEET_GPU_ENGINE="strata"$' "$TMP/conf-cashew" \
            && ok "T17 j2 render: Strata engine contract" \
            || not_ok "T17 Strata engine" "$(grep '^FLEET_GPU_ENGINE=' "$TMP/conf-cashew" 2>/dev/null)"
    else
        not_ok "T17 j2 render" "python render of the real template failed"
    fi
else
    awk '/^  cashew:/,/^  [a-z]/' "$REPO/ansible/group_vars/all.yml" | grep -q '^    port: 8081$' \
        && ok "T17 (source) all.yml cashew pins port: 8081" \
        || not_ok "T17 (source) cashew port" "no port: 8081 under cashew"
    grep -q '^    queue_url: "http://127.0.0.1:8081/metrics"$' "$REPO/ansible/group_vars/all.yml" \
        && ok "T17 (source) all.yml cashew queue_url" \
        || not_ok "T17 (source) cashew queue_url" "missing/changed"
    grep -q '^    queue_auth_file: true$' "$REPO/ansible/group_vars/all.yml" \
        && ok "T17 (source) all.yml cashew queue_auth_file" \
        || not_ok "T17 (source) cashew queue_auth_file" "missing/changed"
    grep -q '^FLEET_GPU_QUEUE_URL=' "$REPO/ansible/roles/llm_engine/templates/gpu-policy.conf.j2" \
        && ok "T17 (source) template renders FLEET_GPU_QUEUE_URL" \
        || not_ok "T17 (source) template queue url line" "missing/changed"
    grep -q '^FLEET_GPU_QUEUE_AUTH_FILE=' "$REPO/ansible/roles/llm_engine/templates/gpu-policy.conf.j2" \
        && ok "T17 (source) template renders FLEET_GPU_QUEUE_AUTH_FILE" \
        || not_ok "T17 (source) template queue auth line" "missing/changed"
    grep -q "^FLEET_GPU_PORT={{ p.get('port') | default('', true) }}$" "$REPO/ansible/roles/llm_engine/templates/gpu-policy.conf.j2" \
        && ok "T17 (source) template renders FLEET_GPU_PORT (optional-key pattern)" \
        || not_ok "T17 (source) template port line" "missing/changed"
fi

# ---- T18: gearlever --set-update-source invocation shape (Gear Lever 4.6.2) ------
# Live-verified 2026-12-23 (Cli.py + GithubUpdater.py read in the flatpak):
# --set-update-source takes the AppImage FILE PATH (the same one --integrate
# got), --manager takes the CLASS name (GithubUpdater — the "Github" label
# fails "Invalid model name"), and ALL THREE config keys are required
# (repo=<user>/<repo>, repo_filename=<glob>, allow_prereleases). The staged
# AppImage is pre-created so no download happens (network-free); the fake
# flatpak logs every invocation.
mkdir -p "$HOME/AppImages/.strata-stage"
: > "$HOME/AppImages/.strata-stage/Strata.AppImage"
cat > "$TMP/bin/flatpak" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_FLATPAK_LOG:-/dev/null}"
exit 0
EOF
chmod +x "$TMP/bin/flatpak"
rm -f "$TMP/flatpak.log"
FLEET_GPU_CONF="$TMP/nonexistent-conf" FAKE_FLATPAK_LOG="$TMP/flatpak.log" PATH="$TMP/bin:$PATH" \
    bash "$REPO/setup/gpu/strata-install.sh" >/dev/null 2>&1
SRC="$HOME/AppImages/.strata-stage/Strata.AppImage"
SET_LINE="$(grep -- '--set-update-source' "$TMP/flatpak.log" 2>/dev/null)"
# Fixed-string match (grep -F): the invocation contains a literal `*` glob
# (repo_filename) that a case-pattern would have to fight with quoting.
EXPECT_LINE="--set-update-source $SRC --manager GithubUpdater repo=Niko1221/Strata repo_filename=Strata-*-x86_64.AppImage allow_prereleases=false"
if printf '%s\n' "$SET_LINE" | grep -qF -- "$EXPECT_LINE"; then
    ok "T18 gearlever: file path + --manager GithubUpdater + all three config keys"
else
    not_ok "T18 gearlever shape" "$SET_LINE"
fi
case "$SET_LINE" in
    *"--set-update-source Niko1221/Strata"*) not_ok "T18 gearlever" "regressed to the old repo-first syntax" ;;
    *) ok "T18 gearlever: old syntax (repo as first arg) gone" ;;
esac
case "$(grep -- '--integrate' "$TMP/flatpak.log" 2>/dev/null)" in
    *"--integrate --yes $SRC"*) ok "T18 gearlever: --integrate uses the same AppImage path as --set-update-source" ;;
    *) not_ok "T18 integrate path" "$(grep -- '--integrate' "$TMP/flatpak.log" 2>/dev/null)" ;;
esac
# Warn-on-failure preserved: a gearlever that rejects the call must warn, not die.
mkdir -p "$HOME/AppImages/.strata-stage"
: > "$HOME/AppImages/.strata-stage/Strata.AppImage"
cat > "$TMP/bin/flatpak" <<'EOF'
#!/usr/bin/env bash
case "$*" in *--set-update-source*) exit 1 ;; esac
exit 0
EOF
chmod +x "$TMP/bin/flatpak"
OUTG="$(FLEET_GPU_CONF="$TMP/nonexistent-conf" PATH="$TMP/bin:$PATH" bash "$REPO/setup/gpu/strata-install.sh" 2>&1)"
case "$OUTG" in
    *"WARN: gearlever --set-update-source failed"*) ok "T18 gearlever failure warns (warn-on-failure kept)" ;;
    *) not_ok "T18 warn" "$OUTG" ;;
esac

# ---- summary --------------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0