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
# LLM hosts — TWO tiers (owner hierarchy 2026-12-23):
#
# TIER 1 — ALWAYS-ON model hosts (HOSTS_LLM_PRIMARY): the fleet's standing
# model servers (Basalt today; cashew joins the roster while it stays a work
# machine). Owner rule (2026-12-23): an always-on LLM host MAY be allocated
# work only while it has at least LLM_WORK_MIN_FREE_MB (8192 MB) of RAW FREE
# memory; below that floor it must NOT be allocated work and its machine
# services (worker + serve) are stopped — RAM/VRAM stay dedicated to the
# inference engine. Raw free (the `free -m` free column — total/used/free
# table) is the metric of record — HEAL-20261217-v4n: the fleet RAM guards
# measure raw free, not available (a cache-heavy host shows low raw free
# with high available). Below the floor, the Windows node's MACHINE SERVICES
# stay off — wsl_outbound_opencode() still syncs its config/agent-def assets
# + npm CLI (files only, no processes; owner refinement 2026-12-23: the
# desktop app reads them) — and it stays ssh-able and sleepable (WoL wake on
# demand, the fleet-wake plugin auto-wakes for model requests).
# element-windows is the Windows node of the Element-Windows WSL box — the
# distro shares the hostname, so this one entry covers both.
export HOSTS_LLM_PRIMARY=( "Element-Windows" "cashew" )
# TIER 2 — BACKUP/ON-DEMAND LLM hosts (HOSTS_LLM_BACKUP): the scalable
# second set — LESS POWERFUL boxes (less VRAM) used as ALTERNATIVES when the
# always-on tier is unavailable or in use, so work is still processed. A
# tier-2 host can run an LLM AND do work AT THE SAME TIME — it is a work
# machine FIRST: the machine server/machine code is ALWAYS configured on it
# (same as any work host today; ansible llm_backup group, normal
# provisioning), so work can always be processed. These are NOT "never-work"
# hosts — the SAME raw-free RAM floor guards their work allocation (below
# the floor: no work allocation + machine services stop; the floor invariant
# covers both tiers — see is_llm_tier_work_allowed). Growth path: add a
# hostname here (it must also be in its OS-class list, e.g. HOSTS_LINUX) —
# the ansible inventory derives the llm_backup group from this list; NO
# per-host special cases. EMPTY today — hosts join when the owner
# designates them; cashew (work machine + machine config, tier 1 +
# HOSTS_LINUX) matches the tier-2 profile if the owner ever moves it to the
# alternative tier.
export HOSTS_LLM_BACKUP=( )
# Windows nodes: fleet Windows boxes, dialed on their OWN sshd (:22 — the
# `Element-Windows element-windows` ssh-config block). The hostname string
# is shared with the box's WSL distro (HOSTS_WSL covers that identity — one
# physical box, two nodes, one IP under mirrored networking). Role-list
# semantics: today's only windows node is ALSO an always-on LLM host
# (HOSTS_LLM_PRIMARY) — fleet_provision=false keeps the ansible.windows lane
# dormant; a non-always-on windows box (incl. a tier-2 HOSTS_LLM_BACKUP box)
# joins as a machine target for offload (owner 2026-20).
export HOSTS_WINDOWS=( "Element-Windows" )
# Work-handoff targets (owner rule 2026-12-23): when a TIER-2 LLM host
# (HOSTS_LLM_BACKUP) is ALSO doing machine work and must let it go — below
# the RAM floor (its machine services stop) or otherwise saturated/LLM-busy —
# its queued/pending work is HANDED OFF to this list, never dropped. Entries
# are HOSTNAMES (each must also be in its OS-class list); the ansible
# inventory derives the `work_handoff` group from this list (fleet.py). D17
# preserved on the dispatch side: Pine keeps Apple priority (it is the native
# build/test/sim/sideload target) — Apple work goes to Pine; Pine accepts
# non-Apple work as normal when it is not doing specific Apple work, and
# non-Apple work may land on its `pine-ctr` container worker or on
# Pistachio/`pistachio-ctr`. Growth path: add a hostname here — no
# per-host special cases. Dispatch rule + honest gaps:
# docs/opencode-machines.md §Work handoff.
export HOSTS_WORK_HANDOFF=( "Pine" "Pistachio" )
# Reusable primary worker pool (Pistachio intentionally excluded). Container
# workers are preferred for generic jobs; native hosts are OS-specific fallback.
export HOSTS_PRIMARY_WORKERS=( "Pine" "cashew" )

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

# is_llm_primary_host — true if the current host is a TIER-1 always-on LLM
# host (membership only — work eligibility adds the RAM floor: see
# is_llm_tier_work_allowed below).
is_llm_primary_host() {
    local h; h="$(host_id)"
    [[ " ${HOSTS_LLM_PRIMARY[@]} " == *" $h "* ]]
}

# is_llm_backup_host — true if the current host is a TIER-2 backup/on-demand
# LLM host (HOSTS_LLM_BACKUP). Tier-2 hosts are work machines FIRST (machine
# server always configured — they can run an LLM and do work at the same
# time); the RAM floor still guards their work allocation.
is_llm_backup_host() {
    local h; h="$(host_id)"
    [[ " ${HOSTS_LLM_BACKUP[@]} " == *" $h "* ]]
}

# is_llm_tier_host — true for ANY LLM-tier host (tier 1 always-on OR tier 2
# backup/on-demand): the RAM-floor policy below applies to both tiers.
is_llm_tier_host() {
    is_llm_primary_host || is_llm_backup_host
}

# ---------- LLM-tier RAM floor (owner rule 2026-12-23) ----------
# An LLM-tier host (always-on OR backup/on-demand) may be allocated work only
# while its RAW FREE memory is at or above this floor (MB); below it: no work
# allocation + machine services (worker + serve) stopped. Tier 2 is
# work-capable (NOT "never-work") — the floor is its only work guard, and its
# machine server stays configured (re-enabled at/above the floor). Raw free
# (the `free -m` free column) over `available` per HEAL-20261217-v4n — the
# fleet RAM guards measure raw free, not available; a cache-heavy host drops
# caches rather than gating on available. Plain bash-compatible syntax:
# setup/lib.sh sources this file.
export LLM_WORK_MIN_FREE_MB=8192

# llm_tier_free_mb — echo the current host's raw free memory in MB, or
# nothing when it cannot be detected. Linux/WSL: the free column of
# `free -m` (the total/used/free table's THIRD column — awk field $4,
# because the `Mem:` row label occupies field 1; $3 would be USED).
# macOS: vm_stat free pages x page size (built-in-safe). Undetectable
# degrades to ELIGIBLE at every call site (never block work/provisioning
# on a measurement failure).
llm_tier_free_mb() {
    local pages size
    if [ "$(uname)" = "Darwin" ]; then
        pages="$(vm_stat 2>/dev/null | awk '/^Pages free/ {gsub(/\./, "", $3); print $3}')"
        size="$(sysctl -n hw.pagesize 2>/dev/null)"
        [ -n "$pages" ] && [ -n "$size" ] || return 1
        echo $(( pages * size / 1024 / 1024 ))
    else
        free -m 2>/dev/null | awk '/^Mem:/ {print $4}'
    fi
}

# is_llm_tier_work_allowed — true when the current host may be allocated
# work: non-LLM-tier hosts always; LLM-tier hosts (BOTH tiers — tier 2 is
# work-capable, never blanket-excluded) only at/above the RAM floor (and
# when free memory is detectable — undetectable degrades to allowed).
is_llm_tier_work_allowed() {
    is_llm_tier_host || return 0
    local free_mb
    free_mb="$(llm_tier_free_mb)" || free_mb=""
    case "$free_mb" in ''|*[!0-9]*) return 0 ;; esac
    [ "$free_mb" -ge "$LLM_WORK_MIN_FREE_MB" ]
}

# llm_tier_services_should_stop — true when the current host is an LLM-tier
# host (BOTH tiers) BELOW the RAM floor with free memory detectable: its
# machine services (worker + serve) must be stopped. Undetectable free
# memory: do NOT stop (degrade to eligible).
llm_tier_services_should_stop() {
    is_llm_tier_host || return 1
    local free_mb
    free_mb="$(llm_tier_free_mb)" || free_mb=""
    case "$free_mb" in ''|*[!0-9]*) return 1 ;; esac
    [ "$free_mb" -lt "$LLM_WORK_MIN_FREE_MB" ]
}

# ---------- Work handoff (owner rule 2026-12-23) ----------
# A TIER-2 LLM host (HOSTS_LLM_BACKUP) that is ALSO doing machine work must
# be able to hand that work off when it goes below the RAM floor (its
# machine services stop) or is otherwise saturated/LLM-busy: pending work
# goes to the HOSTS_WORK_HANDOFF target list, never dropped. HONEST SCOPE:
# there is NO live scheduler/queue in the repo — this is a predicate + a
# documented dispatch rule (docs/opencode-machines.md §Work handoff). The
# "saturated/LLM-busy" signal has no automatic measurement yet:
# WORK_HANDOFF_FORCED=1 in the host env is the manual hook until a real
# saturation component exists. Tier-1 and non-LLM hosts never hand off
# (tier-1 behavior is unchanged — below the floor it simply takes no new
# work). Plain bash-compatible syntax: setup/lib.sh mirrors these as
# lib_should_handoff_work / lib_work_handoff_targets.

# is_work_handoff_target <host> — true when <host> (already normalized via
# host_id) is a work-handoff target.
is_work_handoff_target() {
    [[ " ${HOSTS_WORK_HANDOFF[@]} " == *" $1 "* ]]
}

# should_handoff_work — true when the CURRENT host should hand off its
# queued/pending work: a tier-2 (HOSTS_LLM_BACKUP) host that is below the
# RAM floor OR has WORK_HANDOFF_FORCED set (manual saturation hook).
should_handoff_work() {
    is_llm_backup_host || return 1
    [ -n "${WORK_HANDOFF_FORCED:-}" ] && return 0
    llm_tier_services_should_stop
}

# is_pistachio — true only on the pistachio hardware (pair with is_server).
# Used for HW-specific installs/tweaks that must not leak to other servers.
is_pistachio() {
    local h; h="$(host_id)"
    [[ " ${HOSTS_PISTACHIO[@]} " == *" $h "* ]]
}
