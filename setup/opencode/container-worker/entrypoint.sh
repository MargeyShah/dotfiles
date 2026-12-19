#!/bin/sh
# Container worker entrypoint: stage the identity seed from stdin into a
# 600 temp file inside the container, then exec machine-worker.mjs with the
# injected identity/env.
#
# stdin: the worker's 32-byte Ed25519 seed — raw bytes, or base64 (standard
# or url-safe, padding optional) of them. The seed never enters the image
# and never persists past the --rm container.
#
# Env (required): HOME_KEY (home ed25519 pub, base64url),
# HOME_URL (ws:// link URL). See docs/opencode-machines.md.
set -eu

: "${HOME_KEY:?HOME_KEY must be set (home ed25519 pub, base64url)}"
: "${HOME_URL:?HOME_URL must be set (ws:// link URL)}"

SEED_FILE="$(mktemp /tmp/oc-seed.XXXXXXXX)"
chmod 600 "$SEED_FILE"
IN_FILE="$(mktemp /tmp/oc-in.XXXXXXXX)"
chmod 600 "$IN_FILE"
cat > "$IN_FILE"

if [ "$(wc -c < "$IN_FILE")" -eq 32 ]; then
  cat "$IN_FILE" > "$SEED_FILE"
else
  # base64, standard or url-safe, padding optional.
  tr -d '\n' < "$IN_FILE" | tr '_-' '/+' |
    awk '{ m = length($0) % 4; if (m == 2) $0 = $0 "=="; else if (m == 3) $0 = $0 "="; print }' |
    base64 -d > "$SEED_FILE" 2>/dev/null ||
    { echo "entrypoint: stdin is neither a raw 32-byte seed nor base64 of one" >&2; exit 1; }
fi
[ "$(wc -c < "$SEED_FILE")" -eq 32 ] ||
  { echo "entrypoint: seed is not 32 bytes" >&2; exit 1; }
rm -f "$IN_FILE"

exec env KEY_FILE="$SEED_FILE" HOME_KEY="$HOME_KEY" HOME_URL="$HOME_URL" \
  node /worker/machine-worker.mjs