#!/bin/sh
set -eu
SCRIPT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)/primary-workers.sh
ROOT=$(CDPATH= cd -- "$(dirname "$SCRIPT")/../../.." && pwd)
fail() { echo "FAIL: $*" >&2; exit 1; }

[ "$("$SCRIPT" candidates general | tr '\n' ' ')" = "Pine-ctr cashew-ctr Pine cashew " ] || fail 'general ordering'
[ "$("$SCRIPT" candidates ios)" = Pine ] || fail 'OS-specific ordering'
[ "$("$SCRIPT" select general 'cashew Pine-ctr Pine')" = Pine-ctr ] || fail 'online ctr priority'
[ "$("$SCRIPT" select general 'cashew Pine-ctr')" = cashew ] || fail 'container requires reachable parent'
if "$SCRIPT" select general 'Pine-ctr' >/dev/null 2>&1; then fail 'container identity alone cannot prove parent reachable'; fi
[ "$("$SCRIPT" select general 'Pine-ctr Pine')" = Pine-ctr ] || fail 'online container and parent select container first'
[ "$("$SCRIPT" select ios 'cashew Pine-ctr Pine')" = Pine ] || fail 'bare OS-specific selection'
if "$SCRIPT" select general pistachio >/dev/null 2>&1; then fail 'must reject Pistachio'; fi
if "$SCRIPT" select general '' >/dev/null 2>&1; then fail 'empty availability must fail'; fi
if HOST=fake "$SCRIPT" provision-host >/dev/null 2>&1; then fail 'non-primary host must not provision'; fi
if HOST=Pine OC_WORKER_RUNTIME=missing "$SCRIPT" provision-host cashew-ctr >/dev/null 2>&1; then fail 'must reject another host worker name'; fi
if HOST=Pine OC_WORKER_RUNTIME=missing "$SCRIPT" provision-host pine-ctr >/dev/null 2>&1; then fail 'runtime must be available'; fi
# The no-argument path must select the local primary container worker; a fake
# provisioner records argv and avoids creating a runtime/container in this test.
fakebin=$(mktemp -d)
trap 'rm -rf "$fakebin"' EXIT HUP INT TERM
cat > "$fakebin/container" <<'FAKE'
#!/bin/sh
exit 0
FAKE
chmod +x "$fakebin/container"
cat > "$fakebin/provision.sh" <<'FAKE'
#!/bin/sh
printf '%s\n' "$*" > "$PROVISION_ARGS_FILE"
FAKE
chmod +x "$fakebin/provision.sh"
# Temporarily shadow the real provisioner via a copied helper tree so the
# host selection can be verified without touching a container runtime.
mockrepo="$fakebin/repo"
mkdir -p "$mockrepo/setup/opencode/container-worker" "$mockrepo/dotfiles/zsh"
cp "$ROOT/dotfiles/zsh/env.zsh" "$mockrepo/dotfiles/zsh/env.zsh"
cp "$SCRIPT" "$mockrepo/setup/opencode/container-worker/primary-workers.sh"
cp "$ROOT/setup/opencode/container-worker/provision.sh" "$mockrepo/setup/opencode/container-worker/provision.real.sh"
cp "$fakebin/provision.sh" "$mockrepo/setup/opencode/container-worker/provision.sh"
chmod +x "$mockrepo/setup/opencode/container-worker/provision.sh"
PATH="$fakebin:$PATH" HOST=Pine PROVISION_ARGS_FILE="$fakebin/args" "$mockrepo/setup/opencode/container-worker/primary-workers.sh" provision-host
[ "$(cat "$fakebin/args")" = "--name Pine-ctr --runtime container" ] || fail 'no-argument provision-host must select Pine-ctr'
PATH="$fakebin:$PATH" HOST=pInE PROVISION_ARGS_FILE="$fakebin/args" "$mockrepo/setup/opencode/container-worker/primary-workers.sh" provision-host
[ "$(cat "$fakebin/args")" = "--name Pine-ctr --runtime container" ] || fail 'host normalization must be case-insensitive'
if grep -Fq '${candidate_host,,}' "$SCRIPT"; then fail 'host normalization must remain Bash 3.2-compatible'; fi
rm -rf "$fakebin"; trap - EXIT HUP INT TERM

# Inventory primary aliases are metadata-only and primaries are unique hosts.
python3 -I - "$ROOT/ansible/inventory/fleet.py" <<'PYTHON'
import importlib.util, sys
spec = importlib.util.spec_from_file_location('fleet', sys.argv[1])
fleet = importlib.util.module_from_spec(spec); spec.loader.exec_module(fleet)
inv = fleet.build()
assert inv['primary_workers']['hosts'] == ['Pine', 'cashew']
assert inv['_meta']['hostvars']['Pine']['fleet_primary_worker_host'] is True
worker_metadata = inv['all']['vars']['fleet_primary_worker_containers']
assert worker_metadata == {
    'Pine-ctr': {
        'fleet_container_host': 'Pine',
        'fleet_worker_kind': 'container',
        'fleet_primary_worker_host': False,
    },
    'cashew-ctr': {
        'fleet_container_host': 'cashew',
        'fleet_worker_kind': 'container',
        'fleet_primary_worker_host': False,
    },
}
assert 'primary_worker_containers' not in inv
assert not {'Pine-ctr', 'cashew-ctr'} & set(inv['_meta']['hostvars'])
inventory_hosts = {
    host
    for group_name, group in inv.items() if group_name != '_meta'
    for host in group.get('hosts', [])
}
assert not {'Pine-ctr', 'cashew-ctr'} & inventory_hosts
assert 'Pistachio' not in inv['primary_workers']['hosts']
assert 'Pistachio-ctr' not in worker_metadata
assert inv['primary_workers']['hosts'].count('Pine') == 1
assert inv['primary_workers']['hosts'].count('cashew') == 1
from pathlib import Path
vars_path = Path(sys.argv[1]).parents[1] / 'group_vars/primary_workers.yml'
text = vars_path.read_text(encoding='utf-8')
assert 'fleet_primary_workers_enabled: false' in text
assert 'fleet_primary_worker_runtime_by_family:' in text
assert 'fleet_primary_worker_runtime_ready_by_host: {}' in text
setup_text = (Path(sys.argv[1]).parents[1] / 'setup.yml').read_text(encoding='utf-8')
assert 'fleet_primary_workers_enabled | default(false) | bool' in setup_text
assert 'verify selected runtime is available after package installation' in (Path(sys.argv[1]).parents[1] / 'roles/primary_workers/tasks/main.yml').read_text(encoding='utf-8')
assert 'require operator-verified runtime when package installation is disabled' in (Path(sys.argv[1]).parents[1] / 'roles/primary_workers/tasks/main.yml').read_text(encoding='utf-8')
assert 'provision primary container worker' in (Path(sys.argv[1]).parents[1] / 'roles/primary_workers/tasks/main.yml').read_text(encoding='utf-8')
role_text = (Path(sys.argv[1]).parents[1] / 'roles/primary_workers/tasks/main.yml').read_text(encoding='utf-8')
assert 'when: fleet_primary_workers_install_runtime | bool' not in role_text.split('- name: provision primary container worker', 1)[1].split('- name: report pairing remains operator-driven', 1)[0]
homebrew_task = role_text.split('- name: ensure worker runtime and transfer tooling are installed via Homebrew', 1)[1].split('- name: ensure worker runtime and transfer tooling are installed via package manager', 1)[0]
linux_package_task = role_text.split('- name: ensure worker runtime and transfer tooling are installed via package manager', 1)[1].split('- name: require operator-verified runtime', 1)[0]
assert 'community.general.homebrew:' in homebrew_task
assert "fleet_family == 'mac'" in homebrew_task
assert 'fleet_primary_workers_install_runtime | bool' in homebrew_task
assert 'ansible.builtin.package:' in linux_package_task
assert "fleet_family in ['ubuntu', 'bazzite', 'wsl']" in linux_package_task
assert 'fleet_primary_workers_install_runtime | bool' in linux_package_task
assert 'become: true' in linux_package_task
assert 'fleet_primary_worker_runtime_ready_by_host.<host>=true' in (Path(sys.argv[1]).parents[2] / 'docs/opencode-machines.md').read_text(encoding='utf-8')
assert 'fleet_primary_workers_enabled: false' in text
assert 'podman' in text
assert 'container' in text
assert 'Pine: false' not in text
assert 'cashew: true' not in text
# This lane is deliberately not a live-operation test; only inspect its default gate.
PYTHON

if command -v ansible-inventory >/dev/null 2>&1; then
  ansible-inventory -i "$ROOT/ansible/inventory/fleet.py" --list |
    python3 -I -c '
import json, sys
inventory = json.load(sys.stdin)
aliases = {"Pine-ctr", "cashew-ctr"}
def hosts(group):
    found = set(group.get("hosts", []))
    for child_name in group.get("children", []):
        child = inventory.get(child_name, {})
        if isinstance(child, dict):
            found.update(hosts(child))
    return found
assert not aliases.intersection(hosts(inventory["all"]))
worker_metadata = inventory["_meta"]["hostvars"]["Pine"]["fleet_primary_worker_containers"]
assert sorted(worker_metadata) == ["Pine-ctr", "cashew-ctr"]
' || fail 'container aliases must not be Ansible inventory hosts and metadata must remain available'
fi

if command -v ansible-playbook >/dev/null 2>&1; then
  ansible-playbook --syntax-check --tags primary_workers -i "$ROOT/ansible/inventory/fleet.py" "$ROOT/ansible/setup.yml" >/dev/null || fail 'primary_workers Ansible syntax check'
fi
echo 'primary-workers harness: PASS'
