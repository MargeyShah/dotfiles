#!/usr/bin/env bash
# strata-render-launch.sh — render the Strata LAUNCH CONFIG / preset from the
# fleet GPU policy conf (~/.config/fleet/gpu-policy.conf, rendered by the
# ansible llm_engine lane from fleet_gpu_profiles — the single source).
#
# Usage: strata-render-launch.sh {--print|--save}
#   --print   echo the launch command (no side effects)
#   --save    run it — `--save-preset` captures the whole choice set as a
#             preset (idempotent: re-running overwrites the same preset id);
#             the model is NOT launched here (the strata-launch unit does).
#
# CORRECTED FLAGS (L1 verified 2026-12-23 — the owner's reference command had
# two wrong-layer values; do not regress them):
#   --context 262144      NOT --max-context (that is the ENGINE arg, passed
#                         through as `--set max-context=N`; the launch flag is
#                         --context, 32k/64k/128k/256k/N).
#   --kv int8             NOT q8_0 — q8_0 is silently downgraded on Qwen4
#                         (q8_0 is NemoChonk-only; family KV choices:
#                         int8/fp16/k8v4/fp8/q4_0; int8 = default everywhere).
#   --drafting dflash2    external draft-model speculator (Qwen4 built-in on
#                         NVIDIA sm_75+; engine defaults --spec 6
#                         --draft-conf 0.35 on the GGUF route).
#   --parallel 3          engine `--batch N`.
#   --vram-reserve-mib 1024   explicit reserve (overrides display-driven auto).
#   --model <build>       Compact|Balanced|Ultra (fit rule: Compact=12-16GB,
#                         Balanced=24GB, Ultra=32GB+; cashew runs Balanced on
#                         12GB via the RAM-overflow path — owner decision
#                         2026-12-23).
#   --save-preset <id>    presets capture the whole choice set.
#
# API KEY (owner 2026-12-23): supplied at LAUNCH time by strata-launch.service
# (EnvironmentFile=%h/.config/fleet/strata_api_key.env + --api-key-env
# STRATA_API_KEY). Do NOT pass --key/--api-key-env on this --save-preset path —
# presets must not embed the secret (Strata would store it in the private
# preset file); the fleet pattern (Basalt precedent) keeps it in the key
# file only. The rendered command below is therefore keyless by design.
#
# KNOWN CONFLICT (verify at first launch — plan DECISION 3): launch help says
# "one request at a time with the DFlash2 drafter" while QWEN4_35B.md §13
# documents per-slot drafting under `--batch N`. Check the actual slot count
# on first launch via the monitor; do not "fix" either side from the repo.
set -u

CONF="${FLEET_GPU_CONF:-$HOME/.config/fleet/gpu-policy.conf}"

log() { printf '[strata-render-launch] %s\n' "$*" >&2; }

main() {
    local mode="${1:---print}"
    case "$mode" in
        --print|--save) ;;
        *) log "usage: $(basename "$0") {--print|--save}"; return 2 ;;
    esac
    if [ ! -f "$CONF" ]; then
        log "no conf at $CONF — render impossible (run the ansible llm_engine lane first)"
        return 1
    fi
    # shellcheck disable=SC1090
    . "$CONF"
    local family="${FLEET_GPU_MODEL_FAMILY:-}" build="${FLEET_GPU_MODEL_BUILD:-Compact}"
    if [ -z "$family" ]; then
        log "conf has no FLEET_GPU_MODEL_FAMILY — nothing to render"
        return 1
    fi
    local -a cmd=(strata launch --family "$family" --model "$build")
    # Fleet reachability: the fleet's opencode provider (cashew-strata ->
    # http://192.168.0.166:8081/v1) routes to this API OFF-BOX, so the
    # server must bind the LAN (Strata's default access binds local).
    # --access is a valid launch flag (launch/cmd.py: local|lan|address|
    # cloudflare|tailscale).
    cmd+=(--access lan)
    [ -n "${FLEET_GPU_MODEL_CONTEXT:-}" ]           && cmd+=(--context "$FLEET_GPU_MODEL_CONTEXT")
    [ -n "${FLEET_GPU_MODEL_KV:-}" ]                && cmd+=(--kv "$FLEET_GPU_MODEL_KV")
    [ -n "${FLEET_GPU_MODEL_PARALLEL:-}" ]          && cmd+=(--parallel "$FLEET_GPU_MODEL_PARALLEL")
    [ -n "${FLEET_GPU_MODEL_DRAFTING:-}" ]          && cmd+=(--drafting "$FLEET_GPU_MODEL_DRAFTING")
    [ -n "${FLEET_GPU_MODEL_VRAM_RESERVE_MIB:-}" ]  && cmd+=(--vram-reserve-mib "$FLEET_GPU_MODEL_VRAM_RESERVE_MIB")
    [ -n "${FLEET_GPU_PRESET:-}" ]                  && cmd+=(--save-preset "$FLEET_GPU_PRESET")
    cmd+=(--no-tui)
    # Compaction flags are declarative policy for the vars dict (opencode
    # client-side compaction: buffer proportional per model); the Strata
    # engine has no compaction CLI surface — they are NOT launch flags.
    if [ "$mode" = "--print" ]; then
        printf '%s\n' "${cmd[*]}"
        return 0
    fi
    command -v strata >/dev/null 2>&1 || { log "strata not on PATH — --save needs the terminal engine installed"; return 1; }
    printf '+ %s\n' "${cmd[*]}" >&2
    "${cmd[@]}"
}

main "$@"