# ---------- Hostname-based environment loading ----------
# Define the hostname lists for each environment class.
# These drive which snippets/config load on a given machine.

# OS-class lists (exactly one matches per host). Entries are HOSTNAMES, not
# ssh aliases: the WSL distro's hostname is Element-Windows — the same as the
# Windows node's — so this single entry covers the distro. The roster's
# `element` alias dials the distro (mirrored: :2222), `Element-Windows` /
# `element-windows` dials the Windows node (:22).
export HOSTS_WSL=( "Element-Windows" )
# octopi dropped until provisioned (no IP/key — see the dotfiles/ssh/config
# comment); re-add here when its Host block lands.
export HOSTS_LINUX=( "Pistachio" "Macadamia" "Element-Bazzite" "cashew" "homeassistant" )
export HOSTS_MAC=( "FR95FPVKK6" "Pine" )

# Role lists — subsets of the OS-class lists above (a host in a role list
# must also be in its OS-class list, e.g. server ⊂ linux, work_mac ⊂ mac).
export HOSTS_SERVER=( "Pistachio" )
# FR95FPVKK6 intentionally has NO block in dotfiles/ssh/config: the work
# laptop dials in, it is never a dial target. Do not "fix" the missing entry.
export HOSTS_WORK_MAC=( "FR95FPVKK6" )
# LLM hosts: Basalt-only boxes — they serve the fleet's models and are NEVER
# allocated work. wsl_outbound_opencode() skips them: their Windows node gets
# no opencode service/machines provisioning (it stays ssh-able and sleepable —
# WoL wake on demand, the fleet-wake plugin auto-wakes for model requests).
# element-windows is the Windows node of the Element-Windows WSL box — the
# distro shares the hostname, so this one entry covers both.
export HOSTS_LLM=( "Element-Windows" )
# Windows nodes: fleet Windows boxes, dialed on their OWN sshd (:22 — the
# `Element-Windows element-windows` ssh-config block). The hostname string
# is shared with the box's WSL distro (HOSTS_WSL covers that identity — one
# physical box, two nodes, one IP under mirrored networking). Role-list
# semantics: today's only windows node is ALSO an LLM host (HOSTS_LLM) —
# fleet_provision=false keeps the ansible.windows lane dormant; a non-LLM
# windows box joins as a machine target for offload (owner 2026-20).
export HOSTS_WINDOWS=( "Element-Windows" )

# Hardware-specific list (not a role): hosts whose particular HW needs custom
# tuning applied at install time.
export HOSTS_PISTACHIO=( "Pistachio" )

# host_id -> the current host's short name, no search domain, so a mac's
# "Pine.localdomain" matches the "Pine" list entry. This is the ONE place host
# names are normalized; every comparison against the HOSTS_* lists goes through
# it (and setup/lib.sh's in_host_list takes an already-normalized host).
host_id() {
    local h="${HOST:-$(hostname)}"
    echo "${h%%.*}"
}

# current_env -> "wsl" | "linux" | "mac"
# Explicit hostname lists win (role overrides); unlisted hosts fall back to
# physical OS detection so this stays aligned with setup/fresh_install.sh.
current_env() {
    local h; h="$(host_id)"
    if [[ " ${HOSTS_WSL[@]} " == *" $h "* ]]; then
        echo "wsl"
    elif [[ " ${HOSTS_LINUX[@]} " == *" $h "* ]]; then
        echo "linux"
    elif [[ " ${HOSTS_MAC[@]} " == *" $h "* ]]; then
        echo "mac"
    elif [[ "$(uname)" == "Darwin" ]]; then
        echo "mac"
    elif [[ -f /etc/wsl.conf ]] || grep -qi microsoft /proc/version 2>/dev/null; then
        echo "wsl"
    else
        echo "linux"
    fi
}

# is_env <wsl|linux|mac> — true if current env matches
is_env() {
    [[ "$(current_env)" == "$1" ]]
}

# is_linuxlike — true on apt/Linuxbrew hosts (linux or WSL), i.e. not mac
is_linuxlike() {
    is_env linux || is_env wsl
}

# is_linux_desktop — true on a Linux desktop host (HOSTS_LINUX minus the
# servers). (is_env linux has an "any Linux" fallback for unlisted hosts, so it
# is not strict enough for per-host gating; this tests the explicit list only.)
is_linux_desktop() {
    local h; h="$(host_id)"
    [[ " ${HOSTS_LINUX[@]} " == *" $h "* ]] \
        && [[ " ${HOSTS_SERVER[@]} " != *" $h "* ]]
}

# is_server — true on a server host, and inside a Distrobox container.
# Containers are treated like servers so zellij does not run there (zellij
# lives on the host shell). $CONTAINER_ID is set by distrobox/podman inside the
# box and needs no binary, so this is safe on hosts without distrobox installed.
is_server() {
    [ -n "${CONTAINER_ID:-}" ] && return 0
    local h; h="$(host_id)"
    [[ " ${HOSTS_SERVER[@]} " == *" $h "* ]]
}

# is_work_mac — true if the current host is the work Mac
is_work_mac() {
    local h; h="$(host_id)"
    [[ " ${HOSTS_WORK_MAC[@]} " == *" $h "* ]]
}

# is_llm_host — true if the current host is an LLM host (Basalt-only box,
# never allocated work; the Windows-node opencode provisioning skips it).
is_llm_host() {
    local h; h="$(host_id)"
    [[ " ${HOSTS_LLM[@]} " == *" $h "* ]]
}
# is_pistachio — true only on the pistachio hardware (pair with is_server).
# Used for HW-specific installs/tweaks that must not leak to other servers.
is_pistachio() {
    local h; h="$(host_id)"
    [[ " ${HOSTS_PISTACHIO[@]} " == *" $h "* ]]
}
