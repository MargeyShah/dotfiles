#!/usr/bin/env bash
# keep-awake.sh — hold a sleep inhibitor while an LLM-tier Linux host is busy,
# release it when idle so the host can sleep (cashew: LLM host + worker).
#
# Busy if EITHER (checked every 15 s):
#   a. Worker activity: the BACKSTOP_TOUCH file (written by the machines
#      worker plugin in dotfiles/.config/opencode/plugins/fleet.js on every
#      inbound message — touchActivity()) has an mtime < 120 s old. Default
#      path ~/.local/state/opencode/worker-activity, the path
#      ensure_opencode_serve_env writes into serve.env as BACKSTOP_TOUCH
#      (non-home hosts only; the plugin reads it from its serve process).
#      Native workers set no BACKSTOP_IDLE_MINUTES — this file is the only
#      worker signal, and a silent-but-running job is covered by (b) plus
#      the 120 s grace after its last inbound frame (job start/exit/stdin).
#   b. Strata engine busy: GET http://127.0.0.1:<port>/health (loopback —
#      the fleet.js cashew entry probes the same endpoint off-box at
#      192.168.0.166:8081/health; port here comes from FLEET_GPU_PORT in
#      ~/.config/fleet/gpu-policy.conf — rendered by the llm_engine lane
#      from fleet_gpu_profiles[cashew].port, ansible/group_vars/all.yml:
#      8081 because Steam's steamwebhelper owns 8080 — defaulting to 8081
#      when no conf is present) reports "loaded": true, OR a non-engine
#      compute app holds VRAM / an FLEET_GPU_INUSE_PROCS process is running
#      — the in_use verdict mirrored from write-llm-tier-state.sh (the
#      basalt.ps1 game/VRAM guard equivalent). Fail-open: curl error / no
#      nvidia-smi / no pgrep match -> that signal is not busy, so a dead
#      engine never holds sleep hostage.
#
# Inhibitor: one `systemd-inhibit --what=sleep --mode=delay --who=opencode
# --why=llm-or-worker-busy -- sleep infinity` child (delay, not block: no
# polkit auth needed in a headless user unit, yields to an explicit owner
# sleep — the container-worker provision.sh precedent). Its PID lives in
# ~/.local/state/opencode/keep-awake-inhibit.pid; a stale PID is replaced,
# never duplicated. Idle -> the child is killed. trap EXIT/TERM/INT releases
# it on unit stop.
#
# Log transitions to stdout only (journal via Type=simple); no other state.
# Env overrides: BACKSTOP_TOUCH, KEEP_AWAKE_STRATA_PORT, FLEET_GPU_CONF,
# KEEP_AWAKE_INTERVAL_SEC (default 15), KEEP_AWAKE_ACTIVITY_FRESH_SEC
# (default 120). Requires: systemd-inhibit (Linux only), curl optional.
set -u

ACTIVITY_FILE="${BACKSTOP_TOUCH:-$HOME/.local/state/opencode/worker-activity}"
STATE_DIR="${KEEP_AWAKE_STATE_DIR:-$HOME/.local/state/opencode}"
PID_FILE="$STATE_DIR/keep-awake-inhibit.pid"
INTERVAL_SEC="${KEEP_AWAKE_INTERVAL_SEC:-15}"
FRESH_SEC="${KEEP_AWAKE_ACTIVITY_FRESH_SEC:-120}"
CONF="${FLEET_GPU_CONF:-$HOME/.config/fleet/gpu-policy.conf}"

# Strata port / in_use inputs: conf is the single source (llm_engine lane).
# Sourced once at startup — a re-render needs a unit restart, same as the
# other gpu-policy.sh consumers. Defaults mirror write-llm-tier-state.sh.
STRATA_PORT="${KEEP_AWAKE_STRATA_PORT:-}"
FLEET_GPU_INUSE_PROCS=""
FLEET_GPU_ENGINE_PROCS="strata|basalt|llama|ollama|vllm"
if [ -f "$CONF" ]; then
    # shellcheck disable=SC1090
    . "$CONF"
    STRATA_PORT="${KEEP_AWAKE_STRATA_PORT:-${FLEET_GPU_PORT:-8081}}"
fi
STRATA_PORT="${STRATA_PORT:-8081}"
ENGINE_RE="${FLEET_GPU_ENGINE_PROCS:-strata|basalt|llama|ollama|vllm}"

mkdir -p "$STATE_DIR" "$(dirname "$ACTIVITY_FILE")" 2>/dev/null || true

log() { printf '[fleet-keep-awake] %s\n' "$*"; }

# ---- inhibitor lifecycle (at most one child) --------------------------------

inhibit_pid_alive() {
    # $1 = pid; alive AND still the systemd-inhibit we spawned.
    [ -n "${1:-}" ] || return 1
    kill -0 "$1" 2>/dev/null || return 1
    [ "$(ps -o comm= -p "$1" 2>/dev/null | tr -d ' ')" = "systemd-inhibit" ]
}

read_pid() {
    [ -f "$PID_FILE" ] && tr -d '[:space:]' < "$PID_FILE" 2>/dev/null || true
}

release_inhibit() {
    local pid
    pid="$(read_pid)"
    if [ -n "$pid" ]; then
        if inhibit_pid_alive "$pid"; then
            kill "$pid" 2>/dev/null || true
            # systemd-inhibit exits when its child ends; a lingering
            # `sleep infinity` holds no lock, but reap it anyway.
            pkill -P "$pid" 2>/dev/null || true
        fi
    fi
    rm -f "$PID_FILE"
}

ensure_inhibit() {
    command -v systemd-inhibit >/dev/null 2>&1 || return 1
    local pid
    pid="$(read_pid)"
    if inhibit_pid_alive "$pid"; then
        return 0
    fi
    # Stale / foreign PID: drop the old child before spawning a new one.
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null || true
    fi
    systemd-inhibit --what=sleep --mode=delay --who=opencode \
        --why=llm-or-worker-busy -- sleep infinity >/dev/null 2>&1 &
    pid=$!
    printf '%s\n' "$pid" > "$PID_FILE"
    return 0
}

trap 'release_inhibit; exit 0' TERM INT
trap 'release_inhibit' EXIT

# ---- busy signals ------------------------------------------------------------

worker_busy() {
    [ -f "$ACTIVITY_FILE" ] || return 1
    local mtime now
    mtime="$(stat -c %Y "$ACTIVITY_FILE" 2>/dev/null)" || return 1
    case "$mtime" in ''|*[!0-9]*) return 1 ;; esac
    now="$(date +%s)"
    [ $(( now - mtime )) -lt "$FRESH_SEC" ]
}

# Non-engine VRAM holder (write-llm-tier-state.sh in_use, VRAM half).
vram_busy() {
    command -v nvidia-smi >/dev/null 2>&1 || return 1
    local pid mem name
    while IFS=', ' read -r pid mem; do
        [ -n "${pid:-}" ] || continue
        name="$(ps -o comm= -p "$pid" 2>/dev/null || true)"
        [ -n "$name" ] || continue
        if ! printf '%s' "$name" | grep -Eqi "$ENGINE_RE"; then
            return 0
        fi
    done < <(nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader,nounits 2>/dev/null)
    return 1
}

# FLEET_GPU_INUSE_PROCS pgrep half (write-llm-tier-state.sh in_use, proc half).
inuse_procs_busy() {
    local proc
    for proc in ${FLEET_GPU_INUSE_PROCS:-}; do
        pgrep -f "$proc" >/dev/null 2>&1 && return 0
    done
    return 1
}

strata_busy() {
    local body
    if command -v curl >/dev/null 2>&1; then
        body="$(curl -s -m 3 "http://127.0.0.1:${STRATA_PORT}/health" 2>/dev/null)" || return 1
        [ -n "$body" ] || return 1
        # Strata /health exposes status/loaded/model (fleet.js cashew
        # entry) — loaded:true means a model is serving.
        if printf '%s' "$body" | grep -Eq '"loaded"[[:space:]]*:[[:space:]]*true'; then
            return 0
        fi
    fi
    vram_busy || inuse_procs_busy
}

# ---- main loop ---------------------------------------------------------------

log "starting: activity=$ACTIVITY_FILE strata=http://127.0.0.1:${STRATA_PORT}/health interval=${INTERVAL_SEC}s fresh=${FRESH_SEC}s"
was_busy=""
while true; do
    reason=""
    if worker_busy; then
        reason="worker-activity"
    elif strata_busy; then
        reason="strata-busy"
    fi
    if [ -n "$reason" ]; then
        if ensure_inhibit; then
            [ "$was_busy" != "1" ] && log "busy ($reason) — sleep inhibited"
        else
            [ "$was_busy" != "1" ] && log "busy ($reason) — systemd-inhibit unavailable, no lock"
        fi
        was_busy=1
    else
        if [ "$was_busy" = "1" ]; then
            log "idle — sleep released"
        fi
        release_inhibit
        was_busy=0
    fi
    # wait (not bare sleep) so a TERM trap fires promptly on unit stop.
    sleep "$INTERVAL_SEC" &
    wait $!
done
