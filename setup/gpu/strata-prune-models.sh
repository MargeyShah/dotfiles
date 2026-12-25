#!/usr/bin/env bash
# strata-prune-models.sh — MODEL HYGIENE: prune managed models to the
# fleet_gpu_profiles allow-list (owner 2026-12-23; Basalt's 3-model retention
# is the precedent).
#
# Usage: strata-prune-models.sh [--yes]
#   (no --yes)  DRY-RUN: print the planned actions, delete nothing.
#   --yes       execute.
#
# How (L1 verified 2026-12-23):
#   * `strata models list`  -> managed model ids.
#   * `strata models remove ID`  delists CUSTOM builds ONLY ("weights are
#     never touched") — weight dirs need EXPLICIT removal.
#   * Run configs: `strata-*.json` under the install folder
#     (~/.local/share/strata — verify on-box); each references the model-
#     library folder holding the weights.
#   * Prune = enumerate run configs + `models list`, diff vs the allow-list
#     (FLEET_GPU_PRUNE_ALLOWLIST — union of every models entry's
#     prune_allowlist + vision keys, rendered from fleet_gpu_profiles),
#     delist non-listed ids, delete stale `strata-*.json` configs, and
#     remove weight dirs ONLY on an exact, unambiguous match; anything less
#     certain is REPORTED for manual removal (conservative default — deleting
#     the wrong library dir is not recoverable).
#   * NEVER prune the Strata VISION model (owner rule — Strata needs it):
#     every FLEET_GPU_VISION_MODELS entry is exempt from delist, config
#     removal AND weight-dir removal, unconditionally.
set -u

CONF="${FLEET_GPU_CONF:-$HOME/.config/fleet/gpu-policy.conf}"
STRATA_HOME="${STRATA_HOME:-$HOME/.local/share/strata}"

log() { printf '[strata-prune] %s\n' "$*"; }

in_list() {
    # in_list <needle> <haystack-space-separated>
    local needle="$1" item
    for item in $2; do
        [ "$item" = "$needle" ] && return 0
    done
    return 1
}

main() {
    local act=0
    [ "${1:-}" = "--yes" ] && act=1

    if [ ! -f "$CONF" ]; then
        log "no conf at $CONF — prune no-op (allow-list comes from fleet_gpu_profiles via the ansible lane)"
        return 0
    fi
    # shellcheck disable=SC1090
    . "$CONF"
    local allow="${FLEET_GPU_PRUNE_ALLOWLIST:-}" vision="${FLEET_GPU_VISION_MODELS:-}"
    if [ -z "$allow" ]; then
        log "conf has no FLEET_GPU_PRUNE_ALLOWLIST — nothing managed, prune no-op"
        return 0
    fi
    command -v strata >/dev/null 2>&1 || { log "strata not on PATH — prune no-op"; return 0; }

    # 1. Managed ids (strata models list — one id per line; empty output =
    #    no models or the CLI shape changed: treat as no-op, never guess).
    local ids
    ids="$(strata models list 2>/dev/null)" || { log "'strata models list' failed — no-op"; return 0; }
    if [ -z "$ids" ]; then
        log "strata models list empty — nothing to prune"
        return 0
    fi

    # 2. Run configs under the install folder.
    local -a stale_configs=()
    local cfg
    for cfg in "$STRATA_HOME"/strata-*.json; do
        [ -f "$cfg" ] || continue
        # Config name shape: strata-<family>-<build>.json — a config whose
        # family is not in the allow-list is stale (family match on the id
        # substring; the allow-list holds ids like qwen4-35b-a3b).
        local base; base="$(basename "$cfg" .json)"   # strata-<...>
        local matched=0 fam
        for fam in $allow; do
            case "$base" in
                *"$fam"*) matched=1; break ;;
            esac
        done
        [ "$matched" -eq 0 ] && stale_configs+=("$cfg")
    done

    # 3. Diff + plan.
    local suffix=""
    [ "$act" -eq 0 ] && suffix=" (dry-run)"
    local id lib
    lib="$(sed -n 's/.*"model_library[^"]*"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$STRATA_HOME"/strata-*.json 2>/dev/null | head -n1)"
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        if in_list "$id" "$vision"; then
            log "EXEMPT (vision model — owner rule, never pruned): $id"
            continue
        fi
        if in_list "$id" "$allow"; then
            log "keep: $id"
            continue
        fi
        log "PRUNE$suffix: delist '$id' + remove its strata-*.json config + weight dir (exact match only)"
        if [ "$act" -eq 1 ]; then
            strata models remove "$id" 2>/dev/null \
                && log "delisted: $id" \
                || log "WARN: 'strata models remove $id' failed (custom-build delist only?)"
            # Weight dir: exact-match search inside the model library folder
            # referenced by the run configs; conservative removal only.
            if [ -n "$lib" ] && [ -d "$lib/$id" ]; then
                rm -rf "$lib/$id" && log "weight dir removed: $lib/$id"
            else
                log "NOTE: no exact weight-dir match for '$id' — remove manually if desired (library folder unknown)"
            fi
        fi
    done <<< "$ids"

    # 4. Stale configs.
    for cfg in "${stale_configs[@]:-}"; do
        [ -n "$cfg" ] || continue
        log "PRUNE$suffix: stale run config $cfg"
        [ "$act" -eq 1 ] && rm -f "$cfg"
    done

    [ "$act" -eq 0 ] && log "dry-run complete — re-run with --yes to execute"
    return 0
}

main "$@"