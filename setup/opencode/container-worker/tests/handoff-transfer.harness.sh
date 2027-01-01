#!/usr/bin/env bash
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/../../../.." && pwd)
HELPER="$ROOT/setup/opencode/container-worker/primary-workers.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/source/.git" "$TMP/source/target" "$TMP/source/node_modules" "$TMP/remote"
printf 'source file\n' > "$TMP/source/main.c"
mkdir -p "$TMP/source/src/nested"
printf 'nested source file\n' > "$TMP/source/src/nested/module.c"
printf 'cache\n' > "$TMP/source/target/ignored"
printf 'module\n' > "$TMP/source/node_modules/ignored"
printf 'secret\n' > "$TMP/source/.env.local"
printf 'root rsa private key\n' > "$TMP/source/id_rsa"
printf 'root ed25519 private key\n' > "$TMP/source/id_ed25519"
printf 'nested rsa private key\n' > "$TMP/source/src/id_rsa"
printf 'nested ed25519 private key\n' > "$TMP/source/src/nested/id_ed25519"
cat > "$TMP/bin/ssh" <<'SH'
#!/usr/bin/env bash
host=$1; shift
[[ "$host" == cashew ]] || exit 90
exec bash -c "$*"
SH
cat > "$TMP/bin/rsync" <<'RS'
#!/usr/bin/env bash
set -euo pipefail
# Accept rsync's actual remote destination spelling, including host:path.
exclude_file=
args=()
while (($#)); do
  case "$1" in
    --exclude-from=*) exclude_file=${1#*=}; shift ;;
    --*) shift ;;
    *) args+=("$1"); shift ;;
  esac
done
# Extract source and destination from the tail; options may be interspersed.
((${#args[@]} >= 2)) || exit 92
src=${args[${#args[@]}-2]}
dest=${args[${#args[@]}-1]}
[[ "$dest" == *:* ]] || exit 91
# The harness filters its synthetic source tree directly; process-substitution
# file descriptors are intentionally not reopened in the rsync stub.
RSFAIL_GUARD=ok
dst=${dest#*:}
if [[ -d "${src%/}" ]]; then
  src=${src%/}
  mkdir -p "$dst"
  while IFS= read -r -d '' f; do
    rel=${f#"$src"/}
    case "$rel" in .git/*|node_modules/*|target/*|.env|.env.*|*.pem|*.key|id_rsa|id_ed25519|*/id_rsa|*/id_ed25519|*/local.properties|*.keystore|*.p12|*.mobileprovision) continue ;; esac
    mkdir -p "$dst/$(dirname "$rel")"
    cp -p "$f" "$dst/$rel"
  done < <(find "$src" -type f -print0)
elif [[ -f "$src" ]]; then
  mkdir -p "$(dirname "$dst")"
  cp -p "$src" "$dst"
else
  exit 93
fi
exit 0
RS
chmod +x "$TMP/bin/ssh" "$TMP/bin/rsync"
# Successful transfer verifies source and excludes generated data/secrets.
PATH="$TMP/bin:$PATH" "$HELPER" handoff "$TMP/source" cashew "$TMP/remote/project"
[[ -f "$TMP/remote/project/main.c" ]]
cmp "$TMP/source/src/nested/module.c" "$TMP/remote/project/src/nested/module.c"
[[ ! -e "$TMP/remote/project/target/ignored" ]]
[[ ! -e "$TMP/remote/project/node_modules/ignored" ]]
[[ ! -e "$TMP/remote/project/.env.local" ]]
for key in id_rsa id_ed25519 src/id_rsa src/nested/id_ed25519; do
  [[ ! -e "$TMP/remote/project/$key" ]] || { echo "private key transferred: $key" >&2; exit 1; }
done
# The checksum manifest must omit root and nested private keys too.
manifest="$TMP/manifest.sha256"
eval "$(sed -n '/^write_manifest()/,/^}/p' "$HELPER")"
write_manifest "$TMP/source" "$manifest"
for key in id_rsa id_ed25519 src/id_rsa src/nested/id_ed25519; do
  ! grep -Fq "  ./$key" "$manifest" || { echo "private key in manifest: $key" >&2; exit 1; }
done
grep -Fq '  ./main.c' "$manifest" || { echo 'manifest omitted regular source' >&2; exit 1; }
# Destination is never overwritten.
if PATH="$TMP/bin:$PATH" "$HELPER" handoff "$TMP/source" cashew "$TMP/remote/project" >/dev/null 2>&1; then
  echo 'existing destination overwritten' >&2; exit 1
fi
# Force rsync failure and assert stage + manifest are cleaned.
cat > "$TMP/bin/rsync" <<'RSFAIL'
#!/usr/bin/env bash
exit 1
RSFAIL
chmod +x "$TMP/bin/rsync"
if PATH="$TMP/bin:$PATH" "$HELPER" handoff "$TMP/source" cashew "$TMP/remote/failed" >/dev/null 2>&1; then
  echo 'forced rsync failure unexpectedly succeeded' >&2; exit 1
fi
[[ -z "$(find "$TMP/remote" -maxdepth 1 \( -name 'failed.handoff-*' -o -name 'failed.handoff-*.sha256' \) -print -quit)" ]]
# Terminate during rsync; the signal must abort before checksum/promotion and clean staging.
cat > "$TMP/bin/rsync" <<'RSINT'
#!/usr/bin/env bash
: > "$RSYNC_STARTED"
exec sleep 30
RSINT
chmod +x "$TMP/bin/rsync"
RSYNC_STARTED="$TMP/rsync-started" PATH="$TMP/bin:$PATH" "$HELPER" handoff "$TMP/source" cashew "$TMP/remote/interrupted" >/dev/null 2>&1 &
pid=$!
for _ in {1..100}; do [[ -e "$TMP/rsync-started" ]] && break; sleep 0.05; done
[[ -e "$TMP/rsync-started" ]] || { echo 'rsync did not start' >&2; kill "$pid" 2>/dev/null || :; exit 1; }
kill -TERM "$pid"
if wait "$pid"; then echo 'interrupted handoff unexpectedly succeeded' >&2; exit 1; fi
[[ ! -e "$TMP/remote/interrupted" ]]
[[ -z "$(find "$TMP/remote" -maxdepth 1 \( -name 'interrupted.handoff-*' -o -name 'interrupted.handoff-*.sha256' \) -print -quit)" ]]
echo 'handoff transfer harness: PASS'
