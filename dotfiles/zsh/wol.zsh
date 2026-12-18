# Wake-on-LAN for fleet boxes — thin client of the Pistachio wake-api container.
#
# An unreachable fleet host ("no route to host" / connection refused) is
# usually asleep, not broken: run `wake <host>` before declaring a box down.
#
# v4 (2026-12-18): wake is CENTRALIZED — the wake-api container on Pistachio
# (192.168.0.2:8086) owns the registry (MACs in its gitignored ~/docker/.env),
# the probe-first logic and the capped wait (server-side, up to 300s). This
# file keeps the `wake <host>` UX as a curl one-liner: no MACs, no packets,
# no wake logic here (the per-host setup/wake script is retired — docs/wake.md).

typeset -g WAKE_API_URL="${WAKE_API_URL:-http://192.168.0.2:8086}"

wake() {
    local host=${1:?usage: wake <host> [args...]}
    shift || true
    # v1 API takes no --wait/--timeout: the wait happens server-side. Extra
    # args are accepted for forward-compat but ignored (with a note).
    if (( $# )); then
        echo "wake: note — extra args ignored ($*); the wait happens server-side (up to 300s; v1 API takes no --wait/--timeout yet)" >&2
    fi
    local out rc=0
    out=$(curl -sS -m 330 -X POST "$WAKE_API_URL/wake/$host" 2>&1) || rc=$?
    if (( rc != 0 )); then
        echo "wake: wake-api not reachable on Pistachio (192.168.0.2:8086) — is the container up? (owner: dcup2 wake-on-lan)" >&2
        [[ -n $out ]] && echo "wake: $out" >&2
        return 1
    fi
    echo "$out"
}