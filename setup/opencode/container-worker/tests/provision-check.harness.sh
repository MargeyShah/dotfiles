#!/usr/bin/env bash
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname "$0")/../../../.." && pwd)
PROVISION="$ROOT/setup/opencode/container-worker/provision.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home/.config/opencode/seeds" "$TMP/home/.config/opencode"
printf '%032d' 0 > "$TMP/home/.config/opencode/seeds/test-ctr"
cat > "$TMP/bin/podman" <<'SH'
#!/usr/bin/env bash
set -e
if [[ "$1" == --version ]]; then echo 'podman version test'; exit 0; fi
if [[ "$1" == image && "$2" == exists ]]; then
  [[ "$3" == oc-worker-base:latest ]] && exit 0
  exit 1
fi
exit 91
SH
chmod +x "$TMP/bin/podman"
set +e
output=$(HOME="$TMP/home" PATH="$TMP/bin:$PATH" bash "$PROVISION" --check --name test-ctr --runtime podman 2>&1)
check_rc=$?
set -e
[[ $check_rc -eq 1 ]] || { printf 'expected NOT READY rc=1, got %s\n%s\n' "$check_rc" "$output" >&2; exit 1; }
grep -q 'seed: OK' <<<"$output"
grep -q 'image: OK' <<<"$output"
grep -q 'NOT READY' <<<"$output" # no live service/unit exists in the fixture
if HOME="$TMP/home" PATH="$TMP/bin:$PATH" bash "$PROVISION" --check --name test-ctr --runtime podman --image missing:latest >/dev/null 2>&1; then
  echo 'missing project image unexpectedly passed check' >&2; exit 1
fi
echo 'provision check harness: PASS'
