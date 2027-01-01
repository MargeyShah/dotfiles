#!/usr/bin/env bash
# Run one guard tick in a private temp HOME and verify auth config lifecycle.
set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/curl-auth-harness.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT INT TERM
mkdir -p "$TMP/home/.scripts/setup/gpu" "$TMP/bin"
cp "$REPO/setup/gpu/keep-awake.sh" "$REPO/setup/gpu/keep-awake-json.py" "$TMP/home/.scripts/setup/gpu/"
cat > "$TMP/key.env" <<'EOF'
STRATA_API_KEY=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
EOF
chmod 600 "$TMP/key.env"
cat > "$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
config_path=""
while [ "$#" -gt 0 ]; do
    if [ "$1" = --config ]; then config_path="$2"; shift 2; else shift; fi
done
[ -n "$config_path" ] || exit 2
stat -c '%a' "$config_path" > "$CAPTURE.mode"
cp "$config_path" "$CAPTURE.data"
printf '{"live":{"state":"idle","queued":0,"running":0,"waiting":0,"admitting":0}}'
EOF
cat > "$TMP/bin/systemd-inhibit" <<'EOF'
#!/usr/bin/env bash
exec -a 'systemd-inhibit --what=sleep --mode=delay' /usr/bin/sleep 30
EOF
chmod +x "$TMP/bin/curl" "$TMP/bin/systemd-inhibit"
printf 'FLEET_GPU_ENGINE="strata"\n' > "$TMP/gpu-policy.conf"
CAPTURE="$TMP/capture" PATH="$TMP/bin:$PATH" HOME="$TMP/home" FLEET_REPO_ROOT="$TMP/home/.scripts" FLEET_GPU_CONF="$TMP/gpu-policy.conf" KEEP_AWAKE_QUEUE_AUTH_FILE="$TMP/key.env" KEEP_AWAKE_QUEUE_URL=http://fake/metrics KEEP_AWAKE_STATE_DIR="$TMP/state" KEEP_AWAKE_INTERVAL_SEC=1 KEEP_AWAKE_IDLE_GRACE_SEC=1 timeout 2 bash "$TMP/home/.scripts/setup/gpu/keep-awake.sh" >/dev/null 2>&1 || true
[ "$(cat "$TMP/capture.mode" 2>/dev/null)" = 600 ] || { printf 'config mode not 600\n' >&2; exit 1; }
grep -Eq '^header = "Authorization: Bearer [0-9a-f]{64}"$' "$TMP/capture.data" || { printf 'auth header shape missing\n' >&2; exit 1; }
if find "$TMP" -maxdepth 2 -name 'fleet-keep-awake-curl.*' -print -quit | grep -q .; then
    printf 'auth temp config leaked\n' >&2; exit 1
fi
printf 'curl auth config mode/cleanup: PASS\n'
