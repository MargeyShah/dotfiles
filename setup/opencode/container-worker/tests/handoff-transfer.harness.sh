#!/usr/bin/env bash
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/../../../.." && pwd)
HELPER="$ROOT/setup/opencode/container-worker/primary-workers.sh"
TMP=$(mktemp -d)
REAL_RSYNC=$(command -v rsync || true)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/source/.git" "$TMP/source/target" "$TMP/source/node_modules" "$TMP/remote"
printf 'source file\n' > "$TMP/source/main.c"
mkdir -p "$TMP/source/src/nested"
printf 'nested source file\n' > "$TMP/source/src/nested/module.c"
printf 'cache\n' > "$TMP/source/target/ignored"
printf 'module\n' > "$TMP/source/node_modules/ignored"
printf 'git env example\n' > "$TMP/source/.git/.env.example"
printf 'node modules public key\n' > "$TMP/source/node_modules/id_ed25519_mesh.pub"
printf 'secret\n' > "$TMP/source/.env"
printf 'secret\n' > "$TMP/source/.env.local"
printf 'example config\n' > "$TMP/source/.env.example"
printf 'nested secret\n' > "$TMP/source/src/.env.private"
printf 'nested example config\n' > "$TMP/source/src/nested/.env.example"
printf 'root rsa private key\n' > "$TMP/source/id_rsa"
printf 'root ed25519 private key\n' > "$TMP/source/id_ed25519"
printf 'nested rsa private key\n' > "$TMP/source/src/id_rsa"
printf 'nested ed25519 private key\n' > "$TMP/source/src/nested/id_ed25519"
printf 'root mesh private key\n' > "$TMP/source/id_ed25519_mesh"
printf 'root git private key\n' > "$TMP/source/id_ed25519_site_account"
printf 'nested rsa private key family\n' > "$TMP/source/src/id_rsa_backup"
printf 'nested mesh private key\n' > "$TMP/source/src/nested/id_ed25519_mesh"
printf 'root public key\n' > "$TMP/source/id_ed25519_mesh.pub"
printf 'nested public key\n' > "$TMP/source/src/id_ed25519_site_account.pub"
cat > "$TMP/bin/ssh" <<'SH'
#!/usr/bin/env bash
host=$1; shift
[[ "$host" == cashew ]] || exit 90
if [[ -n "${REMOTE_PATH:-}" ]]; then PATH=$REMOTE_PATH; export PATH; fi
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
    case "$rel" in
      .git/*|*/.git/*|node_modules/*|*/node_modules/*|target/*|*/target/*) continue ;;
    esac
    case "$rel" in
      .env.example|*/.env.example|id_rsa*.pub|*/id_rsa*.pub|id_ed25519*.pub|*/id_ed25519*.pub) ;;
      .env|*/.env|.env.*|*/.env.*|*.pem|*.key|id_rsa*|*/id_rsa*|id_ed25519*|*/id_ed25519*|local.properties|*/local.properties|*.keystore|*.p12|*.mobileprovision) continue ;;
    esac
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
if [[ -n "$REAL_RSYNC" ]]; then
  "$HELPER" excludes > "$TMP/real-rsync.excludes"
  "$REAL_RSYNC" -a --exclude-from="$TMP/real-rsync.excludes" "$TMP/source/" "$TMP/real-rsync-target/"
  for included in .env.example src/nested/.env.example id_ed25519_mesh.pub src/id_ed25519_site_account.pub; do
    [[ -f "$TMP/real-rsync-target/$included" ]] || { echo "real rsync omitted included file: $included" >&2; exit 1; }
  done
  for excluded in .env .env.local src/.env.private id_rsa id_ed25519 id_ed25519_mesh src/id_rsa_backup src/nested/id_ed25519_mesh .git/.env.example node_modules/id_ed25519_mesh.pub; do
    [[ ! -e "$TMP/real-rsync-target/$excluded" ]] || { echo "real rsync transferred excluded file: $excluded" >&2; exit 1; }
  done
  echo 'real rsync filter harness: PASS'
fi
# Successful transfer verifies source and excludes generated data/secrets.
PATH="$TMP/bin:$PATH" "$HELPER" handoff "$TMP/source" cashew "$TMP/remote//project///"
[[ -f "$TMP/remote/project/main.c" ]]
cmp "$TMP/source/src/nested/module.c" "$TMP/remote/project/src/nested/module.c"
[[ -f "$TMP/remote/project/.env.example" ]]
[[ -f "$TMP/remote/project/src/nested/.env.example" ]]
[[ ! -e "$TMP/remote/project/target/ignored" ]]
[[ ! -e "$TMP/remote/project/node_modules/ignored" ]]
for env_file in .env .env.local src/.env.private; do
  [[ ! -e "$TMP/remote/project/$env_file" ]] || { echo "environment secret transferred: $env_file" >&2; exit 1; }
done
for ignored in .git/.env.example node_modules/id_ed25519_mesh.pub; do
  [[ ! -e "$TMP/remote/project/$ignored" ]] || { echo "ignored-tree file transferred: $ignored" >&2; exit 1; }
done
for key in id_rsa id_ed25519 src/id_rsa src/nested/id_ed25519 id_ed25519_mesh id_ed25519_site_account src/id_rsa_backup src/nested/id_ed25519_mesh; do
  [[ ! -e "$TMP/remote/project/$key" ]] || { echo "private key transferred: $key" >&2; exit 1; }
done
for pubkey in id_ed25519_mesh.pub src/id_ed25519_site_account.pub; do
  [[ -f "$TMP/remote/project/$pubkey" ]] || { echo "public key omitted: $pubkey" >&2; exit 1; }
done
# The checksum manifest must omit root and nested private keys too.
manifest="$TMP/manifest.sha256"
eval "$(sed -n '/^checksum_tool()/,/^handoff_cleanup()/ { /^handoff_cleanup()/d; p; }' "$HELPER")"
write_manifest "$TMP/source" "$manifest"
for key in id_rsa id_ed25519 src/id_rsa src/nested/id_ed25519 id_ed25519_mesh id_ed25519_site_account src/id_rsa_backup src/nested/id_ed25519_mesh; do
  ! grep -Eq "  \\./$key$" "$manifest" || { echo "private key in manifest: $key" >&2; exit 1; }
done
for pubkey in id_ed25519_mesh.pub src/id_ed25519_site_account.pub; do
  grep -Eq "  \\./$pubkey$" "$manifest" || { echo "manifest omitted public key: $pubkey" >&2; exit 1; }
done
for env_file in .env .env.local src/.env.private; do
  ! grep -Eq "  \\./$env_file$" "$manifest" || { echo "environment secret in manifest: $env_file" >&2; exit 1; }
done
for ignored in .git/.env.example node_modules/id_ed25519_mesh.pub; do
  ! grep -Eq "  \\./$ignored$" "$manifest" || { echo "ignored-tree file in manifest: $ignored" >&2; exit 1; }
done
grep -Fq '  ./.env.example' "$manifest" || { echo 'manifest omitted .env.example' >&2; exit 1; }
grep -Fq '  ./src/nested/.env.example' "$manifest" || { echo 'manifest omitted nested .env.example' >&2; exit 1; }
grep -Fq '  ./main.c' "$manifest" || { echo 'manifest omitted regular source' >&2; exit 1; }
# Normalized aliases of an existing destination must not overwrite it.
if PATH="$TMP/bin:$PATH" "$HELPER" handoff "$TMP/source" cashew "$TMP/remote/project/" >/dev/null 2>&1; then
  echo 'existing destination overwritten' >&2; exit 1
fi
[[ ! -e "$TMP/remote/project.handoff.lock" ]] || { echo 'failed handoff left its promotion lock' >&2; exit 1; }
if PATH="$TMP/bin:$PATH" "$HELPER" handoff "$TMP/source" cashew / >/dev/null 2>&1; then
  echo 'filesystem root accepted as a destination' >&2; exit 1
fi
# Exercise the macOS-default checksum command locally and remotely, even on Linux.
shasum_path="$TMP/shasum-only"
mkdir -p "$shasum_path"
for tool in bash env find cat sed tr date mktemp dirname rm mkdir mv cp cmp sleep shasum; do
  tool_path=$(command -v "$tool") || { echo "required harness tool missing: $tool" >&2; exit 1; }
  ln -s "$tool_path" "$shasum_path/$tool"
done
PATH="$shasum_path" write_manifest "$TMP/source" "$TMP/manifest-shasum.sha256"
grep -Fq '  ./.env.example' "$TMP/manifest-shasum.sha256" || { echo 'shasum manifest omitted .env.example' >&2; exit 1; }
PATH="$TMP/bin:$shasum_path" REMOTE_PATH="$shasum_path" "$HELPER" handoff "$TMP/source" cashew "$TMP/remote/shasum-project///"
[[ -f "$TMP/remote/shasum-project/.env.example" ]]
[[ ! -e "$TMP/remote/shasum-project/.env.local" ]]

# A second handoff for the same normalized destination must fail while the
# first owns the atomic promotion lock.
cp "$TMP/bin/rsync" "$TMP/bin/rsync.normal"
cat > "$TMP/bin/rsync" <<'RSCONCURRENT'
#!/usr/bin/env bash
set -euo pipefail
: > "$RSYNC_STARTED"
while [[ ! -e "$RSYNC_RELEASE" ]]; do sleep 0.02; done
exec "$RSYNC_NORMAL" "$@"
RSCONCURRENT
chmod +x "$TMP/bin/rsync"
RSYNC_STARTED="$TMP/rsync-concurrent-started" RSYNC_RELEASE="$TMP/rsync-concurrent-release" RSYNC_NORMAL="$TMP/bin/rsync.normal" PATH="$TMP/bin:$PATH" "$HELPER" handoff "$TMP/source" cashew "$TMP/remote/concurrent/" >"$TMP/concurrent-first.log" 2>&1 &
first_pid=$!
for _ in {1..100}; do [[ -e "$TMP/rsync-concurrent-started" ]] && break; sleep 0.05; done
[[ -e "$TMP/rsync-concurrent-started" ]] || { echo 'first concurrent handoff did not start rsync' >&2; kill "$first_pid" 2>/dev/null || :; exit 1; }
lock_owner=$(cat "$TMP/remote/concurrent.handoff.lock/owner")
[[ "$lock_owner" == tmp.*-* ]] || { echo 'lock owner token lacks mktemp-generated uniqueness' >&2; exit 1; }
if PATH="$TMP/bin:$PATH" "$HELPER" handoff "$TMP/source" cashew "$TMP/remote//concurrent" >/dev/null 2>&1; then
  echo 'concurrent handoff acquired an already-held destination lock' >&2; touch "$TMP/rsync-concurrent-release"; wait "$first_pid" || :; exit 1
fi
[[ -f "$TMP/remote/concurrent.handoff.lock/owner" && "$(cat "$TMP/remote/concurrent.handoff.lock/owner")" == "$lock_owner" ]] || { echo 'losing handoff removed or changed the winner lock owner' >&2; touch "$TMP/rsync-concurrent-release"; wait "$first_pid" || :; exit 1; }
touch "$TMP/rsync-concurrent-release"
wait "$first_pid" || { cat "$TMP/concurrent-first.log" >&2; exit 1; }
[[ -f "$TMP/remote/concurrent/main.c" ]]
[[ ! -e "$TMP/remote/concurrent.handoff.lock" ]] || { echo 'successful concurrent handoff left its lock' >&2; exit 1; }

# Force rsync failure and assert stage + manifest + lock are cleaned.
cat > "$TMP/bin/rsync" <<'RSFAIL'
#!/usr/bin/env bash
exit 1
RSFAIL
chmod +x "$TMP/bin/rsync"
if PATH="$TMP/bin:$PATH" "$HELPER" handoff "$TMP/source" cashew "$TMP/remote/failed" >/dev/null 2>&1; then
  echo 'forced rsync failure unexpectedly succeeded' >&2; exit 1
fi
[[ -z "$(find "$TMP/remote" -maxdepth 1 \( -name 'failed.handoff-*' -o -name 'failed.handoff-*.sha256' -o -name 'failed.handoff.lock' \) -print -quit)" ]]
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
[[ -z "$(find "$TMP/remote" -maxdepth 1 \( -name 'interrupted.handoff-*' -o -name 'interrupted.handoff-*.sha256' -o -name 'interrupted.handoff.lock' \) -print -quit)" ]]
echo 'handoff transfer harness: PASS'
