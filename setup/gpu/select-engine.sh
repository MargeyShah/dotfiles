#!/usr/bin/env bash
# select-engine.sh — the fleet ENGINE SELECTION RULE (owner 2026-12-23):
#
#   Blackwell / RTX 5xxx  -> basalt
#   everything else (NVIDIA) -> strata
#   no NVIDIA GPU         -> none
#
# Echoes ONE of: basalt | strata | none. Exits 0 in all three cases (the
# caller branches on the value); exits 1 only on internal error.
#
# Derivation (runtime check against the ansible fleet_gpu_profiles `engine`
# field — a mismatch is reported loudly by the llm_engine lane, never silently
# reconciled):
#   1. compute cap major >= 10  -> basalt (Blackwell: RTX 50xx = sm_120)
#   2. else name matches RTX 5[0-9]xx -> basalt (name rule; covers drivers
#      where the compute_cap query is unavailable)
#   3. else -> strata
# nvidia-smi absent / query fails with no usable name -> none (no GPU).
#
# Used by: ansible/roles/llm_engine (engine selection at converge), the
# harness (setup/gpu/tests/fleet-gpu-policy.harness.sh).
set -u

smi_query() {
    # smi_query <field> — first GPU's value (ends trimmed; internal spaces
    # KEPT — the GPU name must stay matchable, e.g. "RTX 5090") or nothing.
    command -v nvidia-smi >/dev/null 2>&1 || return 1
    nvidia-smi --query-gpu="$1" --format=csv,noheader 2>/dev/null | head -n1 \
        | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

main() {
    local name cap major
    name="$(smi_query name)"
    if [ -z "$name" ]; then
        echo "none"
        return 0
    fi
    # Rule 1: compute cap major >= 10 -> Blackwell.
    cap="$(smi_query compute_cap)"
    if [ -n "$cap" ]; then
        major="${cap%%.*}"
        case "$major" in
            ''|*[!0-9]*) : ;;  # unparsable cap — fall through to the name rule
            *)
                if [ "$major" -ge 10 ]; then
                    echo "basalt"
                    return 0
                fi
                ;;
        esac
    fi
    # Rule 2: RTX 5xxx name rule.
    case "$name" in
        *[Rr][Tt][Xx]\ 5[0-9]*)
            echo "basalt"
            return 0
            ;;
    esac
    # Rule 3: everything else -> strata.
    echo "strata"
    return 0
}

main "$@"