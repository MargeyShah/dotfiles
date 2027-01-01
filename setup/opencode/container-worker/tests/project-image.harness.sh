#!/usr/bin/env bash
# project-image.harness.sh — dep-hash / language detection / Dockerfile
# recipes / prune safety for project-image.sh, against a fake docker.
# Run: bash setup/opencode/container-worker/tests/project-image.harness.sh
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/../../../.." && pwd)
SCRIPT="$ROOT/setup/opencode/container-worker/project-image.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export PATH="$TMP/bin:$PATH"
export FAKE_IMAGES="$TMP/images" FAKE_BUILDS="$TMP/builds" FAKE_DOCKERFILES="$TMP/dockerfiles"
mkdir -p "$TMP/bin" "$FAKE_DOCKERFILES"
printf 'oc-worker-base:latest\n' > "$FAKE_IMAGES"
: > "$FAKE_BUILDS"

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_contains() { grep -qF -- "$2" "$1" || { echo "expected '$2' in $1:" >&2; cat "$1" >&2; fail "$3"; }; }

cat > "$TMP/bin/docker" <<'FAKE'
#!/usr/bin/env bash
set -e
case "$1" in
  images) cat "$FAKE_IMAGES" 2>/dev/null || true ;;
  build)
    # $3 is the -t tag; record argv + the staged context + the Dockerfile.
    printf 'BUILD %s\n' "$*" >> "$FAKE_BUILDS"
    find . -type f | sort >> "$FAKE_BUILDS"
    printf -- '--\n' >> "$FAKE_BUILDS"
    cp Dockerfile "$FAKE_DOCKERFILES/$(printf '%s' "$3" | tr ':' '_').Dockerfile"
    grep -qxF -- "$3" "$FAKE_IMAGES" 2>/dev/null || printf '%s\n' "$3" >> "$FAKE_IMAGES"
    ;;
  rmi) grep -v -x -F -- "$2" "$FAKE_IMAGES" > "$FAKE_IMAGES.tmp" && mv "$FAKE_IMAGES.tmp" "$FAKE_IMAGES" ;;
  *) echo "fake docker: $*" >&2; exit 91 ;;
esac
FAKE
chmod +x "$TMP/bin/docker"

# build <project-dir> -> prints the `tag -> ...` line; resets the build
# log so the last build's Dockerfile is unambiguous.
build() {
  : > "$FAKE_BUILDS"; rm -f "$FAKE_DOCKERFILES"/*.Dockerfile
  bash "$SCRIPT" --runtime docker --project "$1" 2>&1 | grep '^project-image: tag -> ' | sed 's/.*tag -> //'
}
last_dockerfile() { ls -t "$FAKE_DOCKERFILES"/*.Dockerfile | head -n 1; }

mk_rust() { # $1=dir $2=toolchain-file-content (empty = none)
  mkdir -p "$1/crates/foo"
  printf '[workspace]\nresolver = "2"\nmembers = ["crates/*"]\n' > "$1/Cargo.toml"
  printf 'version = 4\n[[package]]\nname = "foo"\nversion = "0.1.0"\n' > "$1/Cargo.lock"
  printf '[package]\nname = "foo"\nversion = "0.1.0"\nedition = "2021"\n' > "$1/crates/foo/Cargo.toml"
  if [ -n "$2" ]; then printf '%s\n' "$2" > "$1/rust-toolchain.toml"; fi
}

# --- rust: root, toolchain pin, hash follows Cargo.lock ----------------------
mk_rust "$TMP/rust-proj" '[toolchain]
channel = "1.92"'
tag1="$(build "$TMP/rust-proj")" || fail "rust root build failed"
df="$(last_dockerfile)"
assert_contains "$df" 'FROM rust:1.92-bookworm' "rust toolchain pin"
assert_contains "$df" 'libsqlite3-dev pkg-config build-essential' "rust apt deps"
assert_contains "$df" 'cargo chef prepare --recipe-path recipe.json' "cargo-chef planner"
assert_contains "$df" 'cargo chef cook --release --tests --recipe-path recipe.json' "cargo-chef cook"
assert_contains "$df" '# deps source: Cargo.lock rust-toolchain.toml' "rust deps source"
assert_contains "$FAKE_BUILDS" './crates/foo/Cargo.toml' "member manifest staged"
assert_contains "$FAKE_BUILDS" './Cargo.lock' "Cargo.lock staged"
grep -q '^BUILD .*oc-worker-proj-rust-proj:' "$FAKE_BUILDS" || fail "rust tag slug"

printf '[[package]]\nname = "changed"\nversion = "0.2.0"\n' >> "$TMP/rust-proj/Cargo.lock"
tag2="$(build "$TMP/rust-proj")" || fail "rust rebuild failed"
[ "$tag1" != "$tag2" ] || fail "rust hash must change when Cargo.lock changes ($tag1)"
[ "${tag2%:*}" = "oc-worker-proj-rust-proj" ] || fail "rust tag scheme: $tag2"

# --- rust: no toolchain file -> default 1.90; bare rust-toolchain is a pin ---
mk_rust "$TMP/rust-legacy" ""
tag="$(build "$TMP/rust-legacy")" || fail "rust no-toolchain build failed"
assert_contains "$(last_dockerfile)" 'FROM rust:1.90-bookworm' "rust default pin"
mkdir -p "$TMP/rust-bare"; cp -a "$TMP/rust-legacy/." "$TMP/rust-bare/"
printf '1.88\n' > "$TMP/rust-bare/rust-toolchain"
tag="$(build "$TMP/rust-bare")" || fail "rust bare-toolchain build failed"
assert_contains "$(last_dockerfile)" 'FROM rust:1.88-bookworm' "bare rust-toolchain pin"

# --- rust: nested workspace under packages/<name>/ ----------------------------
mkdir -p "$TMP/nested-monorepo/packages/discord-rs/crates/bar"
mk_rust "$TMP/nested-monorepo/packages/discord-rs" ""
printf '[package]\nname = "bar"\nversion = "0.1.0"\nedition = "2021"\n' > "$TMP/nested-monorepo/packages/discord-rs/crates/bar/Cargo.toml"
tag="$(build "$TMP/nested-monorepo")" || fail "nested rust build failed"
df="$(last_dockerfile)"
assert_contains "$df" '# deps source: packages/discord-rs/Cargo.lock' "nested rust deps source"
assert_contains "$df" 'FROM rust:1.90-bookworm' "nested rust default pin"
assert_contains "$FAKE_BUILDS" './crates/bar/Cargo.toml' "nested member manifest staged"

# --- rust: nested backend/ beats a nested frontend crate ----------------------
mkdir -p "$TMP/mono/backend" "$TMP/mono/frontend/src-tauri"
mk_rust "$TMP/mono/backend" '[toolchain]
channel = "1.92"'
mk_rust "$TMP/mono/frontend/src-tauri" ""
tag="$(build "$TMP/mono")" || fail "mono rust build failed"
assert_contains "$(last_dockerfile)" '# deps source: backend/Cargo.lock backend/rust-toolchain.toml' "nearest (backend) rust root wins"

# --- bun: root bun.lock outranks package.json; hash follows bun.lock ---------
mkdir -p "$TMP/bun-proj"
printf '{"name":"bun-proj"}\n' > "$TMP/bun-proj/package.json"
printf '{"lockfileVersion":2,"packages":{}}\n' > "$TMP/bun-proj/bun.lock"
tag1="$(build "$TMP/bun-proj")" || fail "bun build failed"
df="$(last_dockerfile)"
assert_contains "$df" 'FROM oven/bun:1' "bun base"
assert_contains "$df" 'bun install --frozen-lockfile' "bun frozen install"
assert_contains "$df" '# deps source: bun.lock' "bun deps source"
printf '{"lockfileVersion":2,"packages":{"x":{}}}\n' >> "$TMP/bun-proj/bun.lock"
tag2="$(build "$TMP/bun-proj")" || fail "bun rebuild failed"
[ "$tag1" != "$tag2" ] || fail "bun hash must change when bun.lock changes"
[ "${tag2%:*}" = "oc-worker-proj-bun-proj" ] || fail "bun tag scheme: $tag2"

# nested bun (monorepo frontend/)
mkdir -p "$TMP/mono-bun/frontend"
printf '{"name":"fe"}\n' > "$TMP/mono-bun/frontend/package.json"
printf '{"lockfileVersion":2}\n' > "$TMP/mono-bun/frontend/bun.lock"
tag="$(build "$TMP/mono-bun")" || fail "nested bun build failed"
assert_contains "$(last_dockerfile)" '# deps source: frontend/bun.lock' "nested bun deps source"

# --- node / python: unchanged -------------------------------------------------
mkdir -p "$TMP/node-proj"
printf '{"name":"node-proj"}\n' > "$TMP/node-proj/package.json"
printf '{}\n' > "$TMP/node-proj/package-lock.json"
tag="$(build "$TMP/node-proj")" || fail "node build failed"
df="$(last_dockerfile)"
assert_contains "$df" 'FROM oc-worker-base:latest' "node base unchanged"
assert_contains "$df" 'npm ci --ignore-scripts' "node install unchanged"

mkdir -p "$TMP/py-proj"; printf 'requests==1.0\n' > "$TMP/py-proj/requirements.txt"
if out="$(bash "$SCRIPT" --runtime docker --project "$TMP/py-proj" 2>&1)"; then
  fail "python project should keep its v1 error"
fi
grep -q 'python projects are NOT supported in v1' <<<"$out" || fail "python error text: $out"

# --- prune: stale project tags only, never oc-worker-base --------------------
printf 'oc-worker-proj-node-proj:stalehash\n' >> "$FAKE_IMAGES"
bash "$SCRIPT" --runtime docker --prune --project "$TMP/node-proj" >/dev/null
grep -qxF 'oc-worker-base:latest' "$FAKE_IMAGES" || fail "prune must never touch oc-worker-base"
grep -qxF "$tag" "$FAKE_IMAGES" || fail "prune must keep the current node tag"
! grep -qxF 'oc-worker-proj-node-proj:stalehash' "$FAKE_IMAGES" || fail "prune must drop stale tag"

# prune without --project only reports
printf 'oc-worker-proj-node-proj:stalehash2\n' >> "$FAKE_IMAGES"
out="$(bash "$SCRIPT" --runtime docker --prune 2>&1)"
grep -q 'stalehash2' <<<"$out" || fail "prune report lists tags"
grep -qxF 'oc-worker-proj-node-proj:stalehash2' "$FAKE_IMAGES" || fail "prune without --project removes nothing"

echo 'project-image harness: PASS'
