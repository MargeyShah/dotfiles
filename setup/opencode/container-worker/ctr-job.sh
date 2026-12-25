#!/bin/sh
# ctr-job.sh — the container-worker job-window mechanics
# (oc-worker-<host>-ctr machines; docs/opencode-machines.md).
#
# The loop's failure patterns are mechanical — this script makes them
# impossible BY CONSTRUCTION (owner correction 2026-12-21: fix the
# implementation, don't capture the procedure):
#   - stale container tree + `podman cp` won't create missing target
#     dirs -> `sync` is clear-first (rm -rf + mkdir -p) always
#   - machine-local config lost on every sync -> local.properties is
#     ALWAYS excluded (construction — the image resolves the Android SDK
#     via ANDROID_HOME); CTR_SYNC_EXCLUDES adds caller-specific patterns
#     (glob-safe: pathname expansion is disabled around the split)
#   - inhibitor left running (host stays awake) -> `stop` stands down
#     in one step; the backstop idle self-stop (15 min) remains the
#     automated valve — `stop` is the immediate, owner-directed one.
#
# Usage:
#   ctr-job.sh start <host>
#   ctr-job.sh sync  <host> <src>/ <dst>     # ensure-start + clear-first
#   ctr-job.sh exec  <host> -- <cmd-string>  # run inside the container
#   ctr-job.sh stop  <host>
#
# <host> = the ssh alias of the container HOST (cashew — NOT the
# machine-list name cashew-ctr); unit/container = oc-worker-<host>-ctr.
# <src> = host-local dir, TRAILING SLASH required (rsync semantics);
# <dst> = container-absolute path (/opt/proj/...). Env:
# CTR_SYNC_EXCLUDES = space-separated rsync exclude patterns (local.
# properties is always added on top). The <cmd-string> for exec is ONE
# quoted argument, no single quotes inside (it rides sh -c on the far
# side — enforced locally: a die).
set -eu

die() { echo "ctr-job: ERROR: $*" >&2; exit 1; }

unit_of() {
    case "$1" in
        "" | *[!A-Za-z0-9._-]*)
            die "host must be a plain ssh alias (alnum/dot/underscore/hyphen): $1" ;;
    esac
    echo "oc-worker-$1-ctr"
}

start() {
    host=$1
    unit=$(unit_of "$host")
    ssh "$host" "systemctl --user start $unit"
    i=0
    while [ "$i" -lt 30 ]; do
        if ssh "$host" "podman ps --format '{{.Names}}' | grep -qx $unit"; then
            echo "ctr-job: $unit Up"
            return 0
        fi
        i=$((i + 1))
        sleep 1
    done
    die "$unit not Up after 30s (check: ssh $host 'systemctl --user status $unit')"
}

sync() {
    host=$1 src=$2 dst=$3
    [ -z "${src##*/}" ] || die "src must be a dir with a TRAILING SLASH: $src"
    case "$dst" in
        /*) ;;
        *) die "dst must be container-absolute (/opt/proj/...): $dst" ;;
    esac
    case "$dst" in
        *"'"*) die "dst must not contain single quotes: $dst" ;;
    esac
    start "$host"
    unit=$(unit_of "$host")
    scratch="/tmp/ctr-job-$(date +%s)-$$"
    excl=""
    set -f  # pathname expansion OFF — exclude patterns are literal;
            # word-splitting of CTR_SYNC_EXCLUDES stays intentional
    for e in ${CTR_SYNC_EXCLUDES:-} local.properties; do
        excl="$excl --exclude=$e"
    done
    set +f
    ssh "$host" "mkdir -p $scratch"
    # shellcheck disable=SC2086  (excl must word-split; set -f killed globbing)
    rsync -a --delete $excl "$src" "$host:$scratch/" || {
        ssh "$host" "rm -rf $scratch"
        die "rsync failed (scratch cleaned)"
    }
    ssh "$host" "set -e
        trap 'rm -rf $scratch' EXIT
        podman exec $unit rm -rf '$dst'
        podman exec $unit mkdir -p '$dst'
        podman cp '$scratch/.' '$unit:$dst/'"
    echo "ctr-job: synced $src -> $unit:$dst"
}

run_exec() {
    [ $# -ge 1 ] || die "usage: exec <host> -- <cmd-string>"
    host=$1
    shift
    [ "${1:-}" = "--" ] && shift
    [ $# -eq 1 ] || die "exec takes ONE quoted command string after --"
    case "$1" in
        *"'"*) die "exec: command string must not contain single quotes (it rides sh -c)" ;;
    esac
    unit=$(unit_of "$host")
    ssh "$host" "podman exec $unit sh -c '$1'"
}

stop() {
    host=$1
    unit=$(unit_of "$host")
    ssh "$host" "systemctl --user stop $unit 2>/dev/null || true
        podman rm -f $unit 2>/dev/null || true
        systemctl --user reset-failed $unit 2>/dev/null || true"
    echo "ctr-job: $unit stood down (guard released)"
}

cmd=${1:-}
[ $# -ge 1 ] || die "usage: ctr-job.sh start|sync|exec|stop <host> [...]"
shift
case "$cmd" in
    start) [ $# -eq 1 ] || die "start <host>"; start "$1" ;;
    sync)  [ $# -eq 3 ] || die "sync <host> <src>/ <dst>"; sync "$1" "$2" "$3" ;;
    exec)  run_exec "$@" ;;
    stop)  [ $# -eq 1 ] || die "stop <host>"; stop "$1" ;;
    *)     die "unknown subcommand: $cmd" ;;
esac