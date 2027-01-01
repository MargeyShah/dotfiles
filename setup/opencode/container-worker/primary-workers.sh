#!/usr/bin/env bash
# Primary worker policy and safe staged repository handoff.
set -euo pipefail

repo_root=$(CDPATH= cd -- "$(dirname "$0")/../../.." && pwd)
PRIMARY_WORKERS=$(sed -n 's/^export HOSTS_PRIMARY_WORKERS=( \(.*\) )$/\1/p' "$repo_root/dotfiles/zsh/env.zsh" | tr -d '"')

worker_candidates() {
    local kind=${1:-general} host
    [[ -n "$PRIMARY_WORKERS" ]] || return 0
    case "$kind" in
        apple|ios|macos|xcode)
            for host in $PRIMARY_WORKERS; do [[ "$host" == Pine ]] && printf '%s\n' "$host"; done ;;
        *)
            for host in $PRIMARY_WORKERS; do printf '%s-ctr\n' "$host"; done
            for host in $PRIMARY_WORKERS; do printf '%s\n' "$host"; done ;;
    esac
}

select_worker() {
    local kind=${1:-general} online=${2:-} candidate host
    while IFS= read -r candidate; do
        [[ -n "$candidate" ]] || continue
        case "$candidate" in
            *-ctr)
                host=${candidate%-ctr}
                # The container identity is a child of the host; the host must
                # be reachable, but it need not itself be paired as a worker.
                case " $online " in *" $candidate "*) ;; *) continue ;; esac
                case " $online " in *" $host "*) printf '%s\n' "$candidate"; return 0 ;; esac
                ;;
            *) case " $online " in *" $candidate "*) printf '%s\n' "$candidate"; return 0 ;; esac ;;
        esac
    done < <(worker_candidates "$kind")
    return 1
}

manifest_excludes() {
    cat <<'EXCLUDES'
.git/
node_modules/
target/
.next/
dist/
build/
out/
.gradle/
.cargo/
.pnpm-store/
.cache/
DerivedData/
Pods/
Carthage/Build/
.env
.env.*
!.env.example
*.pem
*.key
/id_rsa
/id_ed25519
**/id_rsa
**/id_ed25519
local.properties
*.keystore
*.p12
*.mobileprovision
*.o
*.a
*.dylib
*.so
*.class
*.jar
*.apk
*.aab
*.ipa
EXCLUDES
}

write_manifest() {
    local src=$1 out=$2
    (cd "$src" && find . -type f -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' path; do
        case "$path" in
            ./.git/*|./node_modules/*|./target/*|./.next/*|./dist/*|./build/*|./out/*|./.gradle/*|./.cargo/*|./.pnpm-store/*|./.cache/*|./DerivedData/*|./Pods/*|./Carthage/Build/*|./.env|./.env.*|*.pem|*.key|id_rsa|id_ed25519|*/id_rsa|*/id_ed25519|*/local.properties|*.keystore|*.p12|*.mobileprovision|*.o|*.a|*.dylib|*.so|*.class|*.jar|*.apk|*.aab|*.ipa) continue ;;
        esac
        sha256sum "$path"
    done) > "$out"
}

handoff_cleanup() {
    [[ -n "${handoff_host:-}" ]] || return 0
    if [[ "${handoff_owned:-0}" == 1 ]]; then
        ssh "$handoff_host" "rm -rf '$handoff_stage' '$handoff_manifest'" >/dev/null 2>&1 || :
    fi
    [[ -n "${handoff_local_manifest:-}" ]] && rm -f "$handoff_local_manifest"
}

handoff_repo() {
    [[ $# -eq 3 ]] || { echo 'usage: primary-workers.sh handoff <source-dir> <host> <destination-dir>' >&2; return 2; }
    local src=$1 host=$2 dest=$3 id
    [[ -e "$src/.git" ]] || { echo "source is not a git worktree: $src" >&2; return 2; }
    case " $PRIMARY_WORKERS " in *" $host "*) ;; *) echo "not a primary worker: $host" >&2; return 2 ;; esac
    case "$dest" in /*) ;; *) echo 'destination must be absolute' >&2; return 2 ;; esac
    case "$dest" in *[!A-Za-z0-9_./-]*) echo 'destination must use only letters, digits, slash, dot, underscore, hyphen' >&2; return 2 ;; esac
    command -v rsync >/dev/null && command -v ssh >/dev/null || { echo 'rsync and ssh are required' >&2; return 127; }
    id=$(date +%s)-$$
    handoff_stage="${dest}.handoff-$id"
    handoff_manifest="${handoff_stage}.sha256"
    handoff_local_manifest=$(mktemp)
    handoff_host=$host
    handoff_owned=0
    trap handoff_cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    write_manifest "$src" "$handoff_local_manifest"
    ssh "$host" "mkdir -p '$(dirname "$dest")' && test ! -e '$dest' && mkdir '$handoff_stage'"
    handoff_owned=1
    if rsync -a --checksum --partial --exclude-from=<(manifest_excludes) "$src/" "$host:$handoff_stage/"; then
        :
    else
        echo 'rsync failed; staging area cleaned' >&2
        return 1
    fi
    rsync -a "$handoff_local_manifest" "$host:$handoff_manifest"
    ssh "$host" "cd '$handoff_stage' && sha256sum -c '$handoff_manifest' >/dev/null && test ! -e '$dest' && mv '$handoff_stage' '$dest'"
    echo "handoff verified: $host:$dest"
    trap - EXIT HUP INT TERM
    handoff_cleanup
}

case ${1:-} in
    candidates) worker_candidates "${2:-general}" ;;
    select) select_worker "${2:-general}" "${3:-}" ;;
    excludes) manifest_excludes ;;
    handoff) shift; handoff_repo "$@" ;;
    provision-host)
        [[ $# -le 2 ]] || { echo 'usage: primary-workers.sh provision-host [worker-name]' >&2; exit 2; }
        host_id=${HOST:-$(hostname)}
        host_id=${host_id%%.*}
        primary_host=
        for candidate_host in $PRIMARY_WORKERS; do
            if [[ "${candidate_host,,}" == "${host_id,,}" ]]; then
                primary_host=$candidate_host
                break
            fi
        done
        [[ -n "$primary_host" ]] || { echo "not a primary worker host: $host_id" >&2; exit 2; }
        worker_name=${2:-$primary_host-ctr}
        case "$worker_name" in
            "$primary_host"|"$primary_host-ctr") ;;
            *) echo "worker name must be $primary_host or $primary_host-ctr on host $primary_host" >&2; exit 2 ;;
        esac
        runtime=${OC_WORKER_RUNTIME:-}
        if [[ -z "$runtime" ]]; then
            for candidate_runtime in container podman docker; do
                case "$candidate_runtime" in
                    container) command -v container >/dev/null 2>&1 && { runtime=container; break; } ;;
                    podman) command -v podman >/dev/null 2>&1 && { runtime=podman; break; } ;;
                    docker) command -v docker >/dev/null 2>&1 && { runtime=docker; break; } ;;
                esac
            done
        fi
        if [[ -z "$runtime" ]]; then
            echo 'no supported container runtime found; install podman on Linux or container on macOS first' >&2
            exit 1
        fi
        "$repo_root/setup/opencode/container-worker/provision.sh" --name "$worker_name" --runtime "$runtime"
        ;;
    *) echo 'usage: primary-workers.sh candidates|select|excludes|handoff|provision-host' >&2; exit 2 ;;
esac
