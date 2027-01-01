#!/usr/bin/env bash
# write-llm-tier-state.sh — the host-side POLICY WRITER for the LLM-tier
# state file (owner 2026-12-23, L3): the seam the fleet-handoff plugin
# (dotfiles/.config/opencode/plugins/fleet.js handoff section — L2, DONE) consumes.
# The plugin is observe-only and does NOT re-implement the monitor; this
# script IS the host-side monitor + verdict writer.
#
# State file: ~/.local/state/fleet/llm-tier-state.json
#   (FLEET_LLM_TIER_STATE env override — the plugin reads the same var).
# Schema EXACTLY (fleet-handoff.js contract):
#   { "generated_at": "<ISO>", "host": "<host_id>", "tier": 1|2,
#     "free_mb": <int|null>, "floor_mb": <int>, "below_floor": <bool>,
#     "in_use": <bool>, "handoff_targets": ["..."],
#     "handoff_started_at": "<ISO>|null" }
#
# Verdicts mirror lib_should_handoff_work / lib_llm_tier_stop_services
# (setup/lib.sh — local copies on purpose, same reason as there: this script
# must not depend on lib.sh's sourcing side effects; it sources env.zsh for
# the host LISTS + host_id only, which is bash-compatible by contract):
#   free_mb      raw free MB (llm_tier_free_mb: `free -m` free column /
#                vm_stat on mac — HEAL-20261217-v4n: raw free is the metric
#                of record). Undetectable -> null, below_floor=false
#                (degrade to ELIGIBLE — never block work on a measurement
#                failure).
#   below_floor  free_mb < floor (LLM_WORK_MIN_FREE_MB).
#   in_use       the tier-2 VRAM/in-use monitor verdict (basalt.ps1-style
#                game/VRAM guard equivalent for Linux): a NON-engine compute
#                app holds VRAM (nvidia-smi compute-apps whose process is not
#                the LLM engine), OR an INUSE_PROCS game/other process is
#                running. The engine's OWN VRAM is not "in use". No GPU /
#                no measurement -> false (VRAM-unmeasurable hosts have no
#                in-use signal beyond the proc list — honest gap, documented).
#   handoff_targets  HOSTS_WORK_HANDOFF snapshot (env.zsh — single source).
#   handoff_started_at  set when a handoff verdict STARTS (tier-2 AND
#                (below_floor OR WORK_HANDOFF_FORCED)), kept while it holds,
#                cleared (null) when it does not — the plugin's restart-gap
#                handback trigger reads this field.
#
# Tier: 1 = HOSTS_LLM_PRIMARY, 2 = HOSTS_LLM_BACKUP. NON-LLM-tier hosts are
# a clean no-op (no file — the schema describes the LLM-tier policy surface;
# the plugin cross-checks `host` and stays silent on a mismatch anyway).
#
# Idempotent: atomic tmp+mv write; safe to run every timer tick (the
# fleet-gpu-policy unit calls it) and from sync_opencode_service (converge
# immediacy). Zero hard dependencies: bash + coreutils; nvidia-smi/ps optional.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="${FLEET_REPO_DIR:-$HOME/.scripts}"
ENV_ZSH="$REPO_DIR/dotfiles/zsh/env.zsh"
STATE_PATH="${FLEET_LLM_TIER_STATE:-$HOME/.local/state/fleet/llm-tier-state.json}"

log() { printf '[fleet-llm-tier-state] %s\n' "$*" >&2; }

# ---- env.zsh lists + host_id (single source; bash-compatible by contract) ----
if [ ! -f "$ENV_ZSH" ]; then
    log "env.zsh not found at $ENV_ZSH — no-op"
    exit 0
fi
# shellcheck disable=SC1090
. "$ENV_ZSH"

host="$(host_id)"

tier_of() {
    if is_llm_primary_host; then echo 1
    elif is_llm_backup_host; then echo 2
    else echo ""
    fi
}

tier="$(tier_of)"
if [ -z "$tier" ]; then
    log "host $host is not an LLM-tier host — no state file (no-op)"
    exit 0
fi

# ---- free_mb (local mirror of lib_llm_tier_free_mb) ----
free_mb="$(llm_tier_free_mb)" || free_mb=""
case "$free_mb" in ''|*[!0-9]*) free_mb="" ;; esac

floor_mb="$LLM_WORK_MIN_FREE_MB"

below_floor=false
handoff=false
if [ -n "$free_mb" ] && [ "$free_mb" -lt "$floor_mb" ]; then
    below_floor=true
fi

# ---- in_use: the VRAM/game monitor verdict (non-engine signal) ----
in_use=false
engine_re="${FLEET_GPU_ENGINE_PROCS:-strata|basalt|llama|ollama|vllm}"
conf="${FLEET_GPU_CONF:-$HOME/.config/fleet/gpu-policy.conf}"
if [ -f "$conf" ]; then
    # shellcheck disable=SC1090
    . "$conf"
    engine_re="${FLEET_GPU_ENGINE_PROCS:-$engine_re}"
fi
if command -v nvidia-smi >/dev/null 2>&1; then
    # A compute app whose owning process is NOT the LLM engine -> work
    # consuming VRAM -> in use.
    pid="" mem="" name=""
    while IFS=', ' read -r pid mem; do
        [ -n "${pid:-}" ] || continue
        name="$(ps -o comm= -p "$pid" 2>/dev/null || true)"
        [ -n "$name" ] || continue
        if ! printf '%s' "$name" | grep -Eqi "$engine_re"; then
            in_use=true
            log "in_use: non-engine compute app (pid $pid '$name', ${mem:-?} MiB)"
            break
        fi
    done < <(nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader,nounits 2>/dev/null)
fi
# Windows Basalt publishes its authoritative game verdict to the shared
# LOCALAPPDATA\fleet\llm-tier-in-use.json; WSL exposes that directory at
# /mnt/c/Users/<user>/AppData/Local/fleet. Accept only a fresh, valid boolean.
# Missing, stale, or malformed data is deliberately ignored (fail open).
if [ "${host,,}" = "element-windows" ] || [ "${host,,}" = "element" ]; then
    windows_state="${FLEET_WINDOWS_LLM_IN_USE_STATE:-/mnt/c/Users/${USER}/AppData/Local/fleet/llm-tier-in-use.json}"
    if [ -f "$windows_state" ] && command -v python3 >/dev/null 2>&1; then
        windows_in_use="$(python3 -I - "$windows_state" <<'PYEOF' 2>/dev/null || true
import datetime, json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as f: d = json.load(f)
    stamp = datetime.datetime.fromisoformat(d["generated_at"].replace("Z", "+00:00"))
    age = (datetime.datetime.now(datetime.timezone.utc) - stamp).total_seconds()
    if type(d["in_use"]) is bool and 0 <= age <= 180:
        print("true" if d["in_use"] else "false")
except Exception:
    pass
PYEOF
)"
        if [ "$windows_in_use" = true ]; then
            in_use=true
            log "in_use: fresh Windows Basalt game monitor verdict"
        fi
    fi
fi
# Game/other processes (basalt.ps1 -GameProcesses equivalent for Linux).
for proc in ${FLEET_GPU_INUSE_PROCS:-}; do
    if pgrep -f "$proc" >/dev/null 2>&1; then
        in_use=true
        log "in_use: process match '$proc'"
        break
    fi
done

# ---- handoff verdict (mirror of lib_should_handoff_work) ----
if [ "$tier" = "2" ]; then
    if [ -n "${WORK_HANDOFF_FORCED:-}" ] || [ "$below_floor" = true ]; then
        handoff=true
    fi
fi

# ---- handoff_started_at: set on start, kept while held, cleared after ----
prev_started=""
if [ -f "$STATE_PATH" ]; then
    prev_started="$(sed -n 's/.*"handoff_started_at"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$STATE_PATH" | head -n1)"
    [ "$prev_started" = "null" ] && prev_started=""
fi
now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
if [ "$handoff" = true ]; then
    started_at="${prev_started:-$now}"
else
    started_at=""
fi

# ---- handoff_targets (HOSTS_WORK_HANDOFF snapshot) ----
# Hostnames are [A-Za-z0-9.-] by roster convention — direct JSON quoting is
# safe (no dependency on jq).
targets_json="[]"
if [ "${#HOSTS_WORK_HANDOFF[@]}" -gt 0 ]; then
    targets_json="$(printf '%s\n' "${HOSTS_WORK_HANDOFF[@]}" \
        | awk 'BEGIN{printf "["} {printf "%s\"%s\"", (NR>1?",":""), $0} END{printf "]"}')"
fi

# ---- write (atomic; mkdir first) ----
mkdir -p "$(dirname "$STATE_PATH")"
tmp="$(mktemp "${STATE_PATH}.XXXXXX")"
{
    printf '{\n'
    printf '  "generated_at": "%s",\n' "$now"
    printf '  "host": "%s",\n' "$host"
    printf '  "tier": %s,\n' "$tier"
    if [ -n "$free_mb" ]; then
        printf '  "free_mb": %s,\n' "$free_mb"
    else
        printf '  "free_mb": null,\n'
    fi
    printf '  "floor_mb": %s,\n' "$floor_mb"
    printf '  "below_floor": %s,\n' "$below_floor"
    printf '  "in_use": %s,\n' "$in_use"
    printf '  "handoff_targets": %s,\n' "$targets_json"
    if [ -n "$started_at" ]; then
        printf '  "handoff_started_at": "%s"\n' "$started_at"
    else
        printf '  "handoff_started_at": null\n'
    fi
    printf '}\n'
} > "$tmp"
mv "$tmp" "$STATE_PATH"
log "wrote $STATE_PATH (tier=$tier free_mb=${free_mb:-<unmeasurable>} below_floor=$below_floor in_use=$in_use handoff=$handoff)"
exit 0