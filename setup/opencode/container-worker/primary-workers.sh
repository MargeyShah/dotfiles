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
+ .env.example
+ id_rsa*.pub
+ id_ed25519*.pub
- .git/
- node_modules/
- target/
- .next/
- dist/
- build/
- out/
- .gradle/
- .cargo/
- .pnpm-store/
- .cache/
- DerivedData/
- Pods/
- Carthage/Build/
- .env
- .env.*
- *.pem
- *.key
- /id_rsa*
- /id_ed25519*
- **/id_rsa*
- **/id_ed25519*
- local.properties
- *.keystore
- *.p12
- *.mobileprovision
- *.o
- *.a
- *.dylib
- *.so
- *.class
- *.jar
- *.apk
- *.aab
- *.ipa
EXCLUDES
}

checksum_tool() {
    if command -v sha256sum >/dev/null 2>&1; then
        printf '%s\n' sha256sum
    elif command -v shasum >/dev/null 2>&1; then
        printf '%s\n' shasum
    else
        echo 'sha256sum or shasum is required for verified handoff' >&2
        return 127
    fi
}

manifest_path_excluded() {
    local path=${1#./}
    case "$path" in
        .git/*|*/.git/*|node_modules/*|*/node_modules/*|target/*|*/target/*|.next/*|*/.next/*|dist/*|*/dist/*|build/*|*/build/*|out/*|*/out/*|.gradle/*|*/.gradle/*|.cargo/*|*/.cargo/*|.pnpm-store/*|*/.pnpm-store/*|.cache/*|*/.cache/*|DerivedData/*|*/DerivedData/*|Pods/*|*/Pods/*|Carthage/Build/*|*/Carthage/Build/*) return 0 ;;
        .env.example|*/.env.example) return 1 ;;
        .env|*/.env|.env.*|*/.env.*) return 0 ;;
        id_rsa*.pub|*/id_rsa*.pub|id_ed25519*.pub|*/id_ed25519*.pub) return 1 ;;
        *.pem|*.key|id_rsa*|*/id_rsa*|id_ed25519*|*/id_ed25519*|local.properties|*/local.properties|*.keystore|*.p12|*.mobileprovision|*.o|*.a|*.dylib|*.so|*.class|*.jar|*.apk|*.aab|*.ipa) return 0 ;;
    esac
    return 1
}

write_manifest() {
    local src=$1 out=$2 tool path
    tool=$(checksum_tool) || return $?
    (cd "$src" && while IFS= read -r -d '' path; do
        manifest_path_excluded "$path" && continue
        case "$tool" in
            sha256sum) sha256sum "$path" ;;
            shasum) shasum -a 256 "$path" ;;
        esac
    done < <(find . -type f -print0)) > "$out"
}

handoff_cleanup() {
    [[ -n "${handoff_host:-}" ]] || return 0
    if [[ "${handoff_owned:-0}" == 1 ]]; then
        ssh "$handoff_host" "if [ -f '$handoff_lock/owner' ] && [ \"\$(cat '$handoff_lock/owner')\" = '$handoff_id' ]; then rm -rf '$handoff_stage' '$handoff_manifest'; rm -f '$handoff_lock/owner'; rmdir '$handoff_lock' 2>/dev/null || :; fi" >/dev/null 2>&1 || :
    fi
    [[ -n "${handoff_local_manifest:-}" ]] && rm -f "$handoff_local_manifest"
}

handoff_repo() {
    [[ $# -eq 3 ]] || { echo 'usage: primary-workers.sh handoff <source-dir> <host> <destination-dir>' >&2; return 2; }
    local src=$1 host=$2 dest=$3 id remote_verify
    [[ -e "$src/.git" ]] || { echo "source is not a git worktree: $src" >&2; return 2; }
    case " $PRIMARY_WORKERS " in *" $host "*) ;; *) echo "not a primary worker: $host" >&2; return 2 ;; esac
    case "$dest" in /*) ;; *) echo 'destination must be absolute' >&2; return 2 ;; esac
    case "$dest" in *[!A-Za-z0-9_./-]*) echo 'destination must use only letters, digits, slash, dot, underscore, hyphen' >&2; return 2 ;; esac
    dest=$(printf '%s\n' "$dest" | sed 's#//*#/#g; s#/$##')
    [[ -n "$dest" && "$dest" != / ]] || { echo 'destination cannot be the filesystem root' >&2; return 2; }
    case "$dest" in */../*|*/..|*/./*|*/.) echo 'destination cannot contain . or .. path components' >&2; return 2 ;; esac
    command -v rsync >/dev/null && command -v ssh >/dev/null || { echo 'rsync and ssh are required' >&2; return 127; }
    handoff_local_manifest=$(mktemp)
    id=${handoff_local_manifest##*/}-$$
    handoff_stage="${dest}.handoff-$id"
    handoff_manifest="${handoff_stage}.sha256"
    handoff_lock="${dest}.handoff.lock"
    handoff_id=$id
    handoff_host=$host
    handoff_owned=1
    trap handoff_cleanup EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    write_manifest "$src" "$handoff_local_manifest"
    ssh "$host" "mkdir -p '$(dirname "$dest")' && mkdir '$handoff_lock' && printf '%s\\n' '$id' > '$handoff_lock/owner' && test ! -e '$dest' && test ! -L '$dest' && mkdir '$handoff_stage'"
    if rsync -a --checksum --partial --exclude-from=<(manifest_excludes) "$src/" "$host:$handoff_stage/"; then
        :
    else
        echo 'rsync failed; staging area cleaned' >&2
        return 1
    fi
    rsync -a "$handoff_local_manifest" "$host:$handoff_manifest"
    remote_verify="if command -v sha256sum >/dev/null 2>&1; then sha256sum -c '$handoff_manifest' >/dev/null; elif command -v shasum >/dev/null 2>&1; then shasum -a 256 -c '$handoff_manifest' >/dev/null; else echo 'sha256sum or shasum is required for verified handoff' >&2; exit 127; fi"
    ssh "$host" "cd '$handoff_stage' && $remote_verify && test ! -e '$dest' && test ! -L '$dest' && mv '$handoff_stage' '$dest'"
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
            candidate_host_lc=$(printf '%s' "$candidate_host" | LC_ALL=C tr '[:upper:]' '[:lower:]')
            host_id_lc=$(printf '%s' "$host_id" | LC_ALL=C tr '[:upper:]' '[:lower:]')
            if [[ "$candidate_host_lc" == "$host_id_lc" ]]; then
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
