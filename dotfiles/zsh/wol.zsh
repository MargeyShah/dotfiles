# Wake-on-LAN for fleet boxes that power off.
#
# An unreachable fleet host ("no route to host" / connection refused) is
# usually asleep or sshd-down, not broken: run `wake <host>` before
# declaring a box down. The wake logic lives in ONE place — setup/wake
# (docs/wake.md T2): MACs in the gitignored dotfiles/fleet/wake.env,
# registry structure in dotfiles/fleet/wake.json, WSL distros reached by
# chain (never WoL'd directly — the VM has no MAC; its Windows host must
# be up first). This file keeps the `wake <host>` UX at shell start.

typeset -g _WAKE_SELF="${(%):-%x}"

wake() {
    local repo="${_WAKE_SELF:A:h:h:h}"
    local script="$repo/setup/wake"
    if [[ ! -x "$script" ]]; then
        echo "wake: $script not found (dotfiles checkout incomplete?)" >&2
        return 1
    fi
    "$script" "$@"
}
