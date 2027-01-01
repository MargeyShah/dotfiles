#!/usr/bin/env python3
"""Dynamic Ansible inventory derived from the fleet's existing single sources
of truth - no second roster is introduced (repo DRY rule):

  - dotfiles/ssh/config   Host blocks -> aliases, HostName, User, Port,
                          HostKeyAlias (blocks without HostName, e.g.
                          github.com, are not fleet nodes and are skipped)
  - dotfiles/zsh/env.zsh  export HOSTS_<X>=(...) lists -> ansible groups
  - ~/docker/stacks/wake-api/registry.json  wake registry — structure only
                          (mac_env mapping); lives in the docker repo on
                          Pistachio (v4: wake centralized in the wake-api
                          container). Absent -> graceful {} (e.g. control
                          node is not Pistachio)
  - ~/docker/.env         WAKE_MAC_* values — GITIGNORED, read at runtime ONLY
                          (the single source the wake-api container reads too);
                          resolved into the `wol_mac` hostvar so the playbook's
                          wake tag can send WoL. MAC bytes never enter a
                          committed file (wake.md v4 owner decision).

Groups produced:
  rostered   every ssh-config block with a HostName
  <list>     one group per HOSTS_* list (linux, mac, server, work_mac, wsl,
             pistachio, ...) — members without a roster block are kept in the
             group and warned about on stderr (roster drift)
  wakeable   rostered hosts whose WAKE_MAC_* resolves in ~/docker/.env (registry
             mac_env when present, else the normalized-alias fallback the
             wake-api container uses). Empty when the registry/.env is absent
             — graceful.

Usage (legacy external-inventory protocol):
  fleet.py --list
  fleet.py --host <name>
"""
import json
import os
import re
import sys


def repo_root():
    d = os.path.dirname(os.path.abspath(__file__))
    while d != os.sep:
        if os.path.isfile(os.path.join(d, "dotfiles", "ssh", "config")):
            return d
        d = os.path.dirname(d)
    sys.stderr.write("fleet_inventory: cannot locate repo root\n")
    sys.exit(1)


ROOT = repo_root()


def parse_ssh_config(path):
    hosts = {}
    cur = None
    with open(path) as f:
        for line in f:
            line = line.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            if not line[0].isspace():  # top-level keyword
                parts = line.split()
                if parts[0] == "Host" and len(parts) > 1:
                    cur = parts[1]
                    hosts[cur] = {"aliases": parts[1:]}
                else:
                    cur = None
                continue
            if cur is None:
                continue
            key, _, val = line.strip().partition(" ")
            if key in ("HostName", "User", "Port", "HostKeyAlias", "IdentityFile"):
                hosts[cur][key] = val
    return {name: h for name, h in hosts.items() if "HostName" in h}


def parse_hosts_lists(path):
    groups = {}
    pat = re.compile(r'export\s+HOSTS_([A-Z_]+)=\(([^)]*)\)')
    with open(path) as f:
        for line in f:
            m = pat.match(line.strip())
            if m:
                groups[m.group(1).lower()] = re.findall(r'"([^"]+)"', m.group(2))
    return groups


def load_wake_registry(path):
    """Registry JSON = structure only (no MACs). Missing/broken -> {} (graceful)."""
    try:
        with open(path) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def parse_wake_env(path):
    """Parse WAKE_MAC_* assignments from the gitignored ~/docker/.env.

    Shell-sourceable format; values may be quoted and/or carry a trailing
    comment. Missing file -> {} (graceful: no wol_mac hostvars, empty
    wakeable group — the inventory still works without it).
    """
    env = {}
    try:
        with open(path) as f:
            for line in f:
                m = re.match(
                    r'\s*(?:export\s+)?(WAKE_MAC_[A-Za-z0-9_]+)\s*=\s*(.*)', line
                )
                if not m:
                    continue
                name, val = m.group(1), m.group(2).strip()
                if len(val) >= 2 and val[0] == val[-1] and val[0] in "\"'":
                    val = val[1:-1]
                else:
                    val = val.split("#", 1)[0].strip()
                if val:
                    env[name] = val
    except OSError:
        return {}
    return env


def normalize_mac_env(alias):
    """Fallback env-var name for an alias with no registry mac_env entry —
    the wake-api container's normalization (upper, '-' -> '_')."""
    return "WAKE_MAC_" + alias.upper().replace("-", "_").replace(" ", "")


def build():
    hosts = parse_ssh_config(os.path.join(ROOT, "dotfiles", "ssh", "config"))
    role_groups = parse_hosts_lists(os.path.join(ROOT, "dotfiles", "zsh", "env.zsh"))
    registry = load_wake_registry(os.path.expanduser(
        "~/docker/stacks/wake-api/registry.json"))
    wake_env = parse_wake_env(os.path.expanduser("~/docker/.env"))
    hosts_lower = {h.lower(): h for h in hosts}

    inv = {"_meta": {"hostvars": {}}}
    wakeable = []
    for name, h in hosts.items():
        hv = {
            "ansible_host": h["HostName"],
            "ansible_user": h.get("User", "margey"),
        }
        if "Port" in h:
            hv["ansible_port"] = int(h["Port"])
        if "IdentityFile" in h:
            # The roster pins IdentityFile per alias block; ansible dials the
            # raw HostName IP, which does NOT match the alias block in
            # ~/.ssh/config — without this the default identity is all ssh
            # gets (broke fleet-wide after the id_ed25519 -> _mesh rename).
            hv["ansible_ssh_private_key_file"] = h["IdentityFile"]
        if "HostKeyAlias" in h:
            hv["ansible_ssh_host_key_alias"] = h["HostKeyAlias"]
        hv["fleet_aliases"] = h.get("aliases", [name])

        # Wake resolution: registry mac_env (macEnv also accepted) when
        # present (case-insensitive alias fallback), else the normalized-alias
        # name; the MAC VALUE is read from the gitignored ~/docker/.env at
        # runtime — never committed.
        entry = registry.get(name)
        if entry is None:
            # case-insensitive fallback: roster/registry casing drifts
            # (Pine/pine, Element-Windows/element-windows)
            entry = next(
                (v for k, v in registry.items() if k.lower() == name.lower()),
                None,
            )
        env_name = ((entry or {}).get("mac_env")
                    or (entry or {}).get("macEnv")
                    or normalize_mac_env(name))
        if env_name in wake_env:
            hv["wol_mac"] = wake_env[env_name]
            wakeable.append(name)

        inv["_meta"]["hostvars"][name] = hv
        inv.setdefault("rostered", {"hosts": []})["hosts"].append(name)

    for gname, members in sorted(role_groups.items()):
        # The reusable primary-worker roster expands each primary host to its
        # preferred container worker plus a bare-metal fallback. Keep aliases
        # derived from the one HOSTS_PRIMARY_WORKERS source in env.zsh.
        primary_worker_hosts = members if gname == "primary_workers" else []
        g = inv.setdefault(gname, {"hosts": []})
        if gname == "primary_workers":
            # The provisioning group contains SSH-reachable bare-metal hosts
            # only. Container worker aliases live in a separate metadata group
            # so --limit primary_workers cannot target aliases without SSH.
            g["hosts"].extend(primary_worker_hosts)
            container_group = inv.setdefault("primary_worker_containers", {"hosts": []})
            for host in primary_worker_hosts:
                alias = f"{host}-ctr"
                container_group["hosts"].append(alias)
                inv["_meta"]["hostvars"].setdefault(alias, {}).update({
                    "fleet_container_host": host,
                    "fleet_worker_kind": "container",
                    "fleet_primary_worker_host": False,
                })
                if host in hosts:
                    inv["_meta"]["hostvars"][host]["fleet_primary_worker_host"] = True
                else:
                    sys.stderr.write(
                        f"fleet_inventory: primary worker {host} has no SSH Host block\n"
                    )
                    inv["_meta"]["hostvars"].setdefault(
                        host, {"fleet_no_roster_block": True, "fleet_primary_worker_host": True}
                    )
            continue
        for m in members:
            g["hosts"].append(m)
            if m not in hosts:
                inv["_meta"]["hostvars"].setdefault(
                    m, {"fleet_no_roster_block": True}
                )
                sys.stderr.write(
                    f"fleet_inventory: {m} is in HOSTS_{gname.upper()} but has no "
                    "Host block in dotfiles/ssh/config\n"
                )
                continue
            if gname == "primary_workers":
                inv["_meta"]["hostvars"][m]["fleet_primary_worker_host"] = True


    # Roster-drift warning: a registry entry with no roster block can never be
    # reached (nor woken via the wakeable group) by ansible.
    for reg_name in registry:
        if reg_name not in hosts and reg_name.lower() not in hosts_lower:
            sys.stderr.write(
                f"fleet_inventory: {reg_name} is in the wake registry "
                "(~/docker/stacks/wake-api/registry.json) but has no Host "
                "block in dotfiles/ssh/config\n"
            )

    # Always emitted (possibly empty) so the group shape is stable.
    inv["wakeable"] = {"hosts": sorted(wakeable)}
    return inv


def main():
    inv = build()
    if len(sys.argv) > 2 and sys.argv[1] == "--host":
        name = sys.argv[2]
        hv = inv["_meta"]["hostvars"].get(name, {})
        groups = [g for g, v in inv.items() if name in v.get("hosts", [])]
        hv["group_names"] = ["all", *groups]
        print(json.dumps({"all": {"hosts": [name]}, "_meta": {"hostvars": {name: hv}}}, indent=2))
    else:
        print(json.dumps(inv, indent=2))


if __name__ == "__main__":
    main()