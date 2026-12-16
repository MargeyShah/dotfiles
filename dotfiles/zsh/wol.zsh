# Wake-on-LAN + patient wait for fleet boxes that power off.
#
# An unreachable fleet host ("no route to host" / connection refused) is
# usually asleep or sshd-down, not broken. wake() sends the magic packet
# from WOL_MACS (env.zsh) and then polls ssh patiently — a cold box can
# take a couple of minutes to post and boot sshd, so the wait is long and
# quiet. Agents: run `wake <host>` before declaring a fleet box down.

wake() {
    local host=${1:?usage: wake <host>}
    local mac=${WOL_MACS[$host]}
    if [[ -z $mac ]]; then
        # A WSL distro has no MAC of its own and idle-stops when nothing keeps
        # it alive, so WoL can never reach it — and waking the Windows host does
        # not autostart the distro (no autostart task exists). The distro's
        # down-state is NORMAL, not a broken box: guide to the wsl.exe start
        # path instead of the bare "no MAC" error. The distro alias is derived
        # from HOSTS_WSL (env.zsh): lowercase the entry, strip "-windows".
        local entry distro_alias
        for entry in "${HOSTS_WSL[@]}"; do
            distro_alias="${(L)entry}"
            distro_alias="${distro_alias%%-windows}"
            if [[ $distro_alias == "$host" ]]; then
                echo "wake: '$host' is a WSL distro — WoL cannot reach it (the VM has no MAC; idle-stop is its normal down-state)." >&2
                echo "Start it from its Windows host instead, e.g.:" >&2
                echo "  ssh $entry 'wsl.exe -d Ubuntu-24.04 -- true'" >&2
                echo "then retry ssh (systemd boots sshd within seconds; one reset right after start is normal)." >&2
                return 1
            fi
        done
        echo "wake: no MAC for '$host' in WOL_MACS (env.zsh)" >&2
        return 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        echo "wake: python3 required for the magic packet" >&2
        return 1
    fi
    python3 -c '
import socket, sys
pkt = b"\xff" * 6 + bytes.fromhex(sys.argv[1].replace(":", "")) * 16
for dest in ("192.168.0.255", "255.255.255.255"):
    # Each send is independent: a sendto failure on the first (e.g. no route
    # to the subnet-directed broadcast) must not abort the second attempt.
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        s.sendto(pkt, (dest, 9))
        s.close()
    except OSError:
        pass
' "$mac"
    echo "wake: magic packet for $host ($mac); waiting up to 180s"
    local i
    for ((i = 0; i < 36; i++)); do
        if ssh -o BatchMode=yes -o ConnectTimeout=3 "$host" true 2>/dev/null; then
            echo "wake: $host up after $((i * 5))s"
            return 0
        fi
        sleep 5
    done
    echo "wake: $host still down after 180s" >&2
    return 1
}