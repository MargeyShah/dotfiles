#!/usr/bin/env bash
# keep-awake.sh — hold a sleep inhibitor while an LLM-tier Linux host is busy,
# then release after a bounded idle grace period. Uses delay inhibition:
# headless user services lack polkit authorization for block mode.
#
# Busy if ANY (checked every 15 s):
#   a. Worker activity: the BACKSTOP_TOUCH file (written by the machines
#      worker on every inbound message — touchActivity()) has an mtime < 120 s
#      old, OR a per-producer job lease file (worker-activity.jobs.<name>)
#      is fresh (< 90 s) with a positive active count. Separate lease files
#      protect silent jobs and keep one producer from clearing another's lease.
#   b. LLM queue metrics: documented live fields only. Basalt /health uses
#      live.state + queue_limits.waiting; Strata /metrics uses live.state +
#      queued/running/waiting/admitting (outside_slots when provided).
#      Historical request/slot telemetry is not current work. A known-idle
#      response stays idle even if /health says loaded:true; when metrics
#      auth/HTTP/JSON/shape is unknown, conservatively fall back to loopback
#      /health loaded:true so an active engine is not allowed to sleep.
#   c. Non-engine compute VRAM or an FLEET_GPU_INUSE_PROCS process (the
#      in_use verdict mirrored from write-llm-tier-state.sh).
#
# Strata metrics are authenticated with the per-host strata_api_key.env via a
# private mode-600 curl config file (never a curl argv secret); the temp file
# is removed on normal/error/signal exit. Queue URL/auth path and the engine
# name come from ~/.config/fleet/gpu-policy.conf (rendered from
# fleet_gpu_profiles by the llm_engine lane).
#
# Inhibitor: one `systemd-inhibit --what=sleep --mode=delay --who=opencode
# --why=llm-or-worker-busy -- sleep infinity` child. Its PID lives in
# ~/.local/state/opencode/keep-awake-inhibit.pid; a stale/foreign PID is
# replaced, never duplicated, and only a verified inhibitor is killed.
#
# Log transitions to stdout only (journal via Type=simple); no other state.
# Env overrides: BACKSTOP_TOUCH, KEEP_AWAKE_STATE_DIR, FLEET_GPU_CONF,
# KEEP_AWAKE_QUEUE_URL, KEEP_AWAKE_QUEUE_AUTH_FILE, KEEP_AWAKE_STRATA_PORT,
# KEEP_AWAKE_STRATA_KEY_FILE, KEEP_AWAKE_JOB_LEASE_FILE,
# KEEP_AWAKE_INTERVAL_SEC (default 15), KEEP_AWAKE_ACTIVITY_FRESH_SEC
# (default 120), KEEP_AWAKE_IDLE_GRACE_SEC (default 120), FLEET_REPO_ROOT.
# Requires: systemd-inhibit (Linux only), curl optional, python3 for queue
# JSON parsing.
set -u
umask 077
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${FLEET_REPO_ROOT:-$HOME/.scripts}"
if [ -f "$SCRIPT_DIR/keep-awake-json.py" ]; then
    JSON_PARSER="$SCRIPT_DIR/keep-awake-json.py"
else
    JSON_PARSER="$REPO_ROOT/setup/gpu/keep-awake-json.py"
fi

ACTIVITY_FILE="${BACKSTOP_TOUCH:-$HOME/.local/state/opencode/worker-activity}"
STATE_DIR="${KEEP_AWAKE_STATE_DIR:-$HOME/.local/state/opencode}"
PID_FILE="$STATE_DIR/keep-awake-inhibit.pid"
INTERVAL_SEC="${KEEP_AWAKE_INTERVAL_SEC:-15}"
FRESH_SEC="${KEEP_AWAKE_ACTIVITY_FRESH_SEC:-120}"
IDLE_GRACE_SEC="${KEEP_AWAKE_IDLE_GRACE_SEC:-120}"
LEASE_BASE="${KEEP_AWAKE_JOB_LEASE_FILE:-${ACTIVITY_FILE}.jobs}"
CONF="${FLEET_GPU_CONF:-$HOME/.config/fleet/gpu-policy.conf}"
METRICS_AUTH_CONF=""
SLEEP_PID=""

STRATA_PORT="${KEEP_AWAKE_STRATA_PORT:-}"
FLEET_GPU_INUSE_PROCS=""
FLEET_GPU_ENGINE=""
FLEET_GPU_ENGINE_PROCS="strata|basalt|llama|ollama|vllm"
FLEET_GPU_QUEUE_URL=""
FLEET_GPU_QUEUE_AUTH_FILE=""
if [ -f "$CONF" ]; then
    # shellcheck disable=SC1090
    . "$CONF"
fi
STRATA_PORT="${STRATA_PORT:-${FLEET_GPU_PORT:-8081}}"
ENGINE_RE="${FLEET_GPU_ENGINE_PROCS:-strata|basalt|llama|ollama|vllm}"
QUEUE_URL="${KEEP_AWAKE_QUEUE_URL:-${FLEET_GPU_QUEUE_URL:-}}"
QUEUE_AUTH_FILE="${KEEP_AWAKE_QUEUE_AUTH_FILE:-${KEEP_AWAKE_STRATA_KEY_FILE:-${FLEET_GPU_QUEUE_AUTH_FILE:-}}}"
if [ -z "$QUEUE_AUTH_FILE" ] && [ "${FLEET_GPU_ENGINE:-}" = "strata" ]; then
    QUEUE_AUTH_FILE="$HOME/.config/fleet/strata_api_key.env"
fi
if [ -z "$QUEUE_URL" ]; then
    case "${FLEET_GPU_ENGINE:-}" in
        strata) QUEUE_URL="http://127.0.0.1:${STRATA_PORT}/metrics" ;;
        basalt) QUEUE_URL="http://127.0.0.1:${STRATA_PORT}/health" ;;
    esac
fi

mkdir -p "$STATE_DIR" "$(dirname "$ACTIVITY_FILE")" "$(dirname "$LEASE_BASE")" 2>/dev/null || true

log() { printf '[fleet-keep-awake] %s\n' "$*"; }

# Write the Bearer header only to a mode-600 curl config file. Curl receives
# the config path (not the key) in argv, and EXIT/signal cleanup removes it.
prepare_metrics_auth() {
    [ -n "$QUEUE_AUTH_FILE" ] && [ -r "$QUEUE_AUTH_FILE" ] || return 1
    local api_key
    api_key="$(awk -F= '$1 == "STRATA_API_KEY" && length($2) == 64 && $2 !~ /[^[:xdigit:]]/ { print $2; exit }' "$QUEUE_AUTH_FILE" 2>/dev/null)"
    [[ "$api_key" =~ ^[[:xdigit:]]{64}$ ]] || { unset api_key; return 1; }
    METRICS_AUTH_CONF="$(umask 077; mktemp "$STATE_DIR/fleet-keep-awake-curl.XXXXXX")" || {
        unset api_key
        return 1
    }
    if ! printf 'header = "Authorization: Bearer %s"\n' "$api_key" > "$METRICS_AUTH_CONF"; then
        rm -f "$METRICS_AUTH_CONF"
        METRICS_AUTH_CONF=""
        unset api_key
        return 1
    fi
    chmod 600 "$METRICS_AUTH_CONF" || {
        rm -f "$METRICS_AUTH_CONF"
        METRICS_AUTH_CONF=""
        unset api_key
        return 1
    }
    unset api_key
    return 0
}

# ---- inhibitor lifecycle (at most one child) --------------------------------

inhibit_pid_alive() {
    local pid="${1:-}" args
    [ -n "$pid" ] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    args="$(ps -o args= -p "$pid" 2>/dev/null)" || return 1
    case "$args" in *systemd-inhibit*--what=sleep*--mode=delay*) return 0 ;; esac
    return 1
}

read_pid() {
    [ -f "$PID_FILE" ] && tr -d '[:space:]' < "$PID_FILE" 2>/dev/null || true
}

release_inhibit() {
    local pid
    pid="$(read_pid)"
    if [ -n "$pid" ] && inhibit_pid_alive "$pid"; then
        pkill -P "$pid" 2>/dev/null || true
        kill "$pid" 2>/dev/null || true
    fi
    rm -f "$PID_FILE"
}

ensure_inhibit() {
    command -v systemd-inhibit >/dev/null 2>&1 || return 1
    local pid
    pid="$(read_pid)"
    inhibit_pid_alive "$pid" && return 0
    # Do not kill an unverified PID from a stale or malformed state file.
    systemd-inhibit --what=sleep --mode=delay --who=opencode \
        --why=llm-or-worker-busy -- sleep infinity >/dev/null 2>&1 &
    pid=$!
    printf '%s\n' "$pid" > "$PID_FILE"
    sleep 0.1
    inhibit_pid_alive "$pid"
}

cleanup() {
    release_inhibit
    if [ -n "${SLEEP_PID:-}" ]; then
        kill "$SLEEP_PID" 2>/dev/null || true
        SLEEP_PID=""
    fi
    if [ -n "${METRICS_AUTH_CONF:-}" ]; then
        rm -f "$METRICS_AUTH_CONF"
        METRICS_AUTH_CONF=""
    fi
}

trap 'cleanup; exit 0' HUP TERM INT
trap cleanup EXIT
prepare_metrics_auth || true

# ---- busy signals ------------------------------------------------------------

lease_file_busy() {
    local file="$1" stamp count extra now age
    [ -f "$file" ] || return 1
    read -r stamp count extra < "$file" || return 1
    case "$stamp:$count:$extra" in *[!0-9:]*) return 1 ;; esac
    [ -n "$stamp" ] && [ -n "$count" ] && [ -z "$extra" ] || return 1
    [ "${#stamp}" -le 12 ] && [ "${#count}" -le 5 ] || return 1
    now="$(date +%s)"
    age=$((now - 10#$stamp))
    [ "$count" -gt 0 ] && [ "$age" -ge 0 ] && [ "$age" -lt 90 ]
}

worker_busy() {
    # Producers own separate files: one worker exiting must not clear another
    # worker's active lease. Ignore malformed, future, zero-count, stale files.
    local lease mtime now age
    for lease in "$LEASE_BASE" "$LEASE_BASE".*; do
        lease_file_busy "$lease" && return 0
    done
    [ -f "$ACTIVITY_FILE" ] || return 1
    mtime="$(stat -c %Y "$ACTIVITY_FILE" 2>/dev/null)" || return 1
    case "$mtime" in ''|*[!0-9]*) return 1 ;; esac
    now="$(date +%s)"
    age=$((now - mtime))
    [ "$age" -ge 0 ] && [ "$age" -lt "$FRESH_SEC" ]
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

HTTP_JSON_BODY=""
http_json_get() {
    local url="$1" auth_config="${2:-}" response status body last
    local -a curl_args=(--silent --max-time 3 --header 'Accept: application/json' --write-out $'\n%{http_code}')
    command -v curl >/dev/null 2>&1 || return 1
    [ -z "$auth_config" ] || curl_args+=(--config "$auth_config")
    response="$(curl "${curl_args[@]}" "$url" 2>/dev/null)" || return 1
    [ -n "$response" ] || return 1
    if [[ "$response" == *$'\n'* ]]; then
        last="${response##*$'\n'}"
        if [[ "$last" =~ ^[0-9]{3}$ ]]; then
            status="$last"
            body="${response%$'\n'*}"
        else
            status="200"
            body="$response"
        fi
    else
        status="200"
        body="$response"
    fi
    case "$status" in 2[0-9][0-9]) ;; *) return 1 ;; esac
    [ -n "$body" ] || return 1
    HTTP_JSON_BODY="$body"
}

# Print busy|idle|unknown. Known idle metrics stay idle; only unknown (auth,
# HTTP, JSON, or schema) falls back to /health loaded:true.
queue_state() {
    [ -n "$QUEUE_URL" ] && [ -n "${FLEET_GPU_ENGINE:-}" ] || { printf 'unknown\n'; return 0; }
    [ -f "$JSON_PARSER" ] || { printf 'unknown\n'; return 0; }
    local auth_config="" state
    [ -n "${METRICS_AUTH_CONF:-}" ] && auth_config="$METRICS_AUTH_CONF"
    http_json_get "$QUEUE_URL" "$auth_config" || { printf 'unknown\n'; return 0; }
    state="$(printf '%s' "$HTTP_JSON_BODY" | python3 "$JSON_PARSER" "$FLEET_GPU_ENGINE" 2>/dev/null)" || state="${state:-unknown}"
    case "$state" in
        busy|idle) printf '%s\n' "$state" ;;
        *) printf 'unknown\n' ;;
    esac
}

health_url() {
    case "$QUEUE_URL" in
        */metrics) printf '%s\n' "${QUEUE_URL%/metrics}/health" ;;
        */health) printf '%s\n' "$QUEUE_URL" ;;
        *) printf 'http://127.0.0.1:%s/health\n' "${STRATA_PORT:-8081}" ;;
    esac
}

health_loaded() {
    local url
    url="$(health_url)"
    http_json_get "$url" || return 1
    printf '%s' "$HTTP_JSON_BODY" | python3 -c '
import json, sys
try:
    body = json.load(sys.stdin)
    sys.exit(0 if isinstance(body, dict) and body.get("loaded") is True else 1)
except Exception:
    sys.exit(1)
' 2>/dev/null
}

llm_busy() {
    case "$(queue_state)" in
        busy)
            return 0
            ;;
        idle)
            # Known-idle metrics are authoritative for engine queue state;
            # do not treat loaded:true alone as work. Independent host usage
            # signals still keep sleep inhibited.
            vram_busy || inuse_procs_busy
            ;;
        *)
            # Auth/HTTP/JSON/schema failures leave queue state unknown. The
            # open health endpoint is a conservative loaded-engine fallback
            # only when a queue endpoint is configured; otherwise host usage
            # signals remain the only busy sources.
            if [ -n "$QUEUE_URL" ]; then
                health_loaded || vram_busy || inuse_procs_busy
            else
                vram_busy || inuse_procs_busy
            fi
            ;;
    esac
}

strata_busy() { llm_busy; }

# ---- main loop ---------------------------------------------------------------

log "starting: activity=$ACTIVITY_FILE lease-base=$LEASE_BASE queue=${QUEUE_URL:-none} interval=${INTERVAL_SEC}s fresh=${FRESH_SEC}s idle-grace=${IDLE_GRACE_SEC}s"
was_busy=""
idle_until=0
run_once() {
    local reason="" now
    if worker_busy; then
        reason="worker"
    elif llm_busy; then
        reason="llm-or-gpu"
    fi
    now="$(date +%s)"
    if [ -n "$reason" ]; then
        idle_until=$((now + IDLE_GRACE_SEC))
        if ensure_inhibit; then
            [ "$was_busy" = "1" ] || log "busy ($reason) — sleep inhibitor active"
        else
            [ "$was_busy" = "1" ] || log "busy ($reason) — inhibitor unavailable"
        fi
        was_busy=1
    elif [ "$idle_until" -gt "$now" ]; then
        ensure_inhibit || true
    else
        if [ "$was_busy" = "1" ]; then
            log "idle after ${IDLE_GRACE_SEC}s grace — sleep released"
        fi
        release_inhibit
        was_busy=0
    fi
}

while true; do
    run_once
    # wait (not bare sleep) so a TERM trap fires promptly on unit stop.
    sleep "$INTERVAL_SEC" &
    SLEEP_PID=$!
    wait "$SLEEP_PID"
    SLEEP_PID=""
done
