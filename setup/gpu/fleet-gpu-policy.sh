#!/usr/bin/env bash
# fleet-gpu-policy.sh — the shared, state-driven GPU power/clock applier
# (owner 2026-12-23: ONE applier parameterized per GPU from the
# fleet_gpu_profiles dict — expandable to the 5090 build and beyond; the
# Windows side mirrors this in setup/basalt/basalt.ps1 -Mode power, which
# reads the same dict rendered as gpu-policy.json).
#
# Usage: fleet-gpu-policy.sh {apply|evaluate|status}
#   apply active   model loaded  -> -pl ACTIVE_W + -lgc CLOCK_LOCK
#   apply idle     not serving   -> -rgc (when locked) + -pl IDLE_W
#   evaluate       VRAM-driven state selection (engine VRAM >= threshold ->
#                  active, else idle), state-change gated, drift re-assert
#                  every REASSERT_TICKS ticks (basalt.ps1 legacy-watcher
#                  precedent: -pl resets on driver reload, -lgc is NOT
#                  persistent — the boot tick re-applies, drift re-assert
#                  covers a reload between ticks), then hands off to
#                  write-llm-tier-state.sh (one tick = policy + state file).
#   status         read-only report (limit, clocks, last applied state).
#
# Config: ~/.config/fleet/gpu-policy.conf (FLEET_GPU_CONF override) —
# rendered by the ansible llm_engine lane from fleet_gpu_profiles; see
# setup/gpu/gpu-policy.conf.example for the key surface. Every key is
# OPTIONAL: absent conf, no nvidia-smi (Mac Studio / unified memory), empty
# power/clock values, or missing sudo all degrade to a logged no-op — this
# script never fails the host for a control that does not apply.
#
# Privileges: nvidia-smi -pl/-lgc/-rgc need root — run via
# `sudo -n nvidia-smi ...` against the NOPASSWD sudoers drop-in
# (/etc/sudoers.d/fleet-gpu-nvidia-smi, installed by the llm_engine lane).
# Without it the applier logs and no-ops (never prompts).
#
# Units: setup/systemd/user/fleet-gpu-policy.{service,timer} — the timer
# runs `evaluate` every 60 s; the first tick after boot re-applies what a
# reboot/driver reload dropped (user systemd + lingering).
set -u

CONF="${FLEET_GPU_CONF:-$HOME/.config/fleet/gpu-policy.conf}"
STATE_DIR="${FLEET_GPU_POLICY_STATE_DIR:-$HOME/.local/state/fleet}"
STATE_FILE="$STATE_DIR/gpu-policy-state"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Defaults (conf overrides). VRAM threshold: engine VRAM-used at/above which
# the card counts as SERVING (model loaded) -> active power state.
VRAM_LOADED_MIB_DEFAULT=2048
# Drift re-assert cadence: every N evaluate ticks (~N*60 s at the unit's
# 60 s timer), re-apply the intended cap even without a state change.
REASSERT_TICKS=5

log() { printf '[fleet-gpu-policy] %s\n' "$*" >&2; }

load_conf() {
    if [ ! -f "$CONF" ]; then
        log "no conf at $CONF — GPU policy no-op (render via the ansible llm_engine lane; see fleet_gpu_profiles)"
        return 1
    fi
    # shellcheck disable=SC1090
    . "$CONF"
    return 0
}

have_smi() { command -v nvidia-smi >/dev/null 2>&1; }

smi_query() {
    # smi_query <field> — first GPU's value (no spaces) or nothing.
    have_smi || return 1
    nvidia-smi --query-gpu="$1" --format=csv,noheader,nounits 2>/dev/null | head -n1 | tr -d '[:space:]'
}

# Engine-attributed VRAM: sum used_memory over compute apps whose owning
# process name matches ENGINE_PROCS. The LLM's own VRAM is what drives the
# power state; a game's/other workload's VRAM must NOT (that is the in_use
# signal's job — write-llm-tier-state.sh).
engine_vram_used_mib() {
    have_smi || return 1
    local engine_re="${FLEET_GPU_ENGINE_PROCS:-strata|basalt|llama|ollama|vllm}"
    local sum=0 pid name mem
    while IFS=', ' read -r pid mem; do
        [ -n "${pid:-}" ] || continue
        name="$(ps -o comm= -p "$pid" 2>/dev/null || true)"
        [ -n "$name" ] || continue
        if printf '%s' "$name" | grep -Eqi "$engine_re"; then
            sum=$(( sum + ${mem:-0} ))
        fi
    done < <(nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader,nounits 2>/dev/null)
    printf '%s' "$sum"
}

smi_sudo() {
    # Privileged control: -pl / -lgc / -rgc (NOPASSWD sudoers drop-in).
    have_smi || return 1
    sudo -n nvidia-smi "$@" >/dev/null 2>&1
}

current_limit_w() { smi_query power.limit; }

apply_active() {
    local changed=0
    if [ -n "${FLEET_GPU_POWER_ACTIVE_W:-}" ]; then
        if smi_sudo -pl "$FLEET_GPU_POWER_ACTIVE_W"; then
            log "active: -pl ${FLEET_GPU_POWER_ACTIVE_W} (model loaded)"
            changed=1
        else
            log "WARN: -pl ${FLEET_GPU_POWER_ACTIVE_W} failed (sudoers drop-in missing? driver?)"
        fi
    fi
    if [ -n "${FLEET_GPU_CLOCK_LOCK:-}" ]; then
        if smi_sudo -lgc "$FLEET_GPU_CLOCK_LOCK"; then
            log "active: -lgc ${FLEET_GPU_CLOCK_LOCK}"
            changed=1
        else
            # GeForce -lgc is community-verified, not officially documented
            # (Volta+ per the manual) — a failure here is LOGGED, never fatal.
            log "WARN: -lgc ${FLEET_GPU_CLOCK_LOCK} failed (GeForce support unverified on this driver — see plan edge cases)"
        fi
    fi
    return 0
}

apply_idle() {
    if [ -n "${FLEET_GPU_CLOCK_LOCK:-}" ] && [ -n "${FLEET_GPU_CLOCK_RESTORE:--rgc}" ]; then
        smi_sudo "${FLEET_GPU_CLOCK_RESTORE:--rgc}" \
            && log "idle: ${FLEET_GPU_CLOCK_RESTORE:--rgc} (clocks unlocked)" \
            || log "WARN: clock restore failed"
    fi
    if [ -n "${FLEET_GPU_POWER_IDLE_W:-}" ]; then
        if smi_sudo -pl "$FLEET_GPU_POWER_IDLE_W"; then
            log "idle: -pl ${FLEET_GPU_POWER_IDLE_W}"
        else
            log "WARN: -pl ${FLEET_GPU_POWER_IDLE_W} failed (sudoers drop-in missing? driver?)"
        fi
    fi
    return 0
}

save_state() {
    # $1 = active|idle — remembered for change-gating + status.
    mkdir -p "$STATE_DIR" 2>/dev/null
    printf 'state=%s\nupdated=%s\n' "$1" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$STATE_FILE" 2>/dev/null || true
}

last_state() {
    [ -f "$STATE_FILE" ] && sed -n 's/^state=//p' "$STATE_FILE" | head -n1
}

ticks() {
    local n=0
    [ -f "$STATE_FILE.ticks" ] && n="$(cat "$STATE_FILE.ticks" 2>/dev/null || echo 0)"
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    n=$(( n + 1 ))
    printf '%s' "$n" > "$STATE_FILE.ticks" 2>/dev/null || true
    printf '%s' "$n"
}

do_evaluate() {
    have_smi || { log "no nvidia-smi — power/clock no-op (unified-memory host)"; return 0; }
    local threshold="${FLEET_GPU_VRAM_LOADED_MIB:-$VRAM_LOADED_MIB_DEFAULT}"
    case "$threshold" in ''|*[!0-9]*) threshold="$VRAM_LOADED_MIB_DEFAULT" ;; esac
    local used prev
    used="$(engine_vram_used_mib)" || used=""
    prev="$(last_state)"
    case "$used" in ''|*[!0-9]*)
        # Unmeasurable: HOLD the current state (basalt.ps1 precedent — never
        # flap on a failed query).
        log "engine VRAM unreadable — holding state ${prev:-<none>}"
        ;;
    esac
    local target
    case "$used" in
        ''|*[!0-9]*) : ;;  # hold (handled above)
        *)
            if [ "$used" -ge "$threshold" ]; then target=active; else target=idle; fi
            ;;
    esac
    [ -n "${target:-}" ] || return 0
    local n; n="$(ticks)"
    if [ "$target" != "$prev" ]; then
        apply_state "$target"
        save_state "$target"
    elif [ $(( n % REASSERT_TICKS )) -eq 0 ]; then
        # Drift re-assert (legacy watcher): -pl resets on driver reload /
        # reboot; re-apply the intended cap on schedule.
        local want cur
        if [ "$target" = active ]; then want="${FLEET_GPU_POWER_ACTIVE_W:-}"; else want="${FLEET_GPU_POWER_IDLE_W:-}"; fi
        cur="$(current_limit_w)"
        if [ -n "$want" ] && [ -n "$cur" ] && [ "$want" != "$cur" ]; then
            log "drift: limit ${cur}W != intended ${want}W — re-asserting"
            apply_state "$target"
            save_state "$target"
        fi
    fi
    # One tick = policy + state file (the fleet-handoff plugin's seam).
    if [ -x "$SCRIPT_DIR/write-llm-tier-state.sh" ]; then
        "$SCRIPT_DIR/write-llm-tier-state.sh" >/dev/null 2>&1 || log "state writer failed (non-fatal)"
    fi
    return 0
}

apply_state() {
    case "$1" in
        active) apply_active ;;
        idle)   apply_idle ;;
        *)      log "unknown state: $1"; return 1 ;;
    esac
}

do_status() {
    load_conf || true
    if ! have_smi; then log "no nvidia-smi — no GPU controls"; return 0; fi
    printf 'engine=%s gpu=%s vram_gb=%s\n' "${FLEET_GPU_ENGINE:-?}" "${FLEET_GPU_NAME:-?}" "${FLEET_GPU_VRAM_GB:-?}"
    printf 'power: active_w=%s idle_w=%s current_limit=%sW\n' \
        "${FLEET_GPU_POWER_ACTIVE_W:-<unset>}" "${FLEET_GPU_POWER_IDLE_W:-<unset>}" "$(current_limit_w)"
    printf 'clock: lock=%s restore=%s\n' "${FLEET_GPU_CLOCK_LOCK:-<none>}" "${FLEET_GPU_CLOCK_RESTORE:-<none>}"
    printf 'last applied state: %s\n' "$(last_state || echo '<none>')"
    return 0
}

main() {
    local cmd="${1:-}"
    case "$cmd" in
        apply)
            load_conf || return 0
            have_smi || { log "no nvidia-smi — no-op"; return 0; }
            apply_state "${2:-}"
            [ -n "${2:-}" ] && save_state "$2"
            ;;
        evaluate)
            load_conf || return 0
            do_evaluate
            ;;
        status)
            do_status
            ;;
        *)
            printf 'usage: %s {apply active|idle|evaluate|status}\n' "$(basename "$0")" >&2
            return 2
            ;;
    esac
    return 0
}

main "$@"