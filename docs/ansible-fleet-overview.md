# ansible fleet — overview: tags, lists, and what removal can touch

Start-here overview. Deep operational reference (mechanism tables, worked
decommission example, honest limits): `docs/ansible-fleet.md` §CRUD.

## The two paths

| | old path | ansible path |
|---|---|---|
| entry | `setup/fresh_install.sh --profile <p>` | `setup/converge [tags]` |
| code | `setup/lib.sh` (shell functions) | `ansible/` (roles, tasks, tables) |
| status | STAYS WORKING — untouched, retired only by owner decision | the conversion; same outcomes, declarative |

Nothing switches over automatically. The ansible lanes are 1:1 with the old
path's behaviour (every parity gap found in container testing was closed or
documented in `docs/ansible-fleet.md` §Gaps).

## Where things are declared (the lists)

| Fact | Single source | Consumed by |
|---|---|---|
| which hosts exist + family (linux/mac/wsl/bazzite/server/llm…) | `dotfiles/zsh/env.zsh` `HOSTS_*` arrays | `ansible/inventory/fleet.py` → inventory groups; `q()` reads the same roster |
| host dial details | `dotfiles/ssh/config` (the ONLY roster — no second list) | fleet.py host blocks; ssh |
| per-host config (profile, flags, extra packages) | `host_vars/<host>/vars.yml` | lane gating |
| shared artifact tables (packages, managed links, markers) | `group_vars/all.yml` | all lanes + deprovision |
| crontab lines | `setup/cron/<user>` | server lane marker block |
| fstab lines | `setup/etc/fstab[.<family>]` | server lane marker block |
| units / drop-ins / apparmor / sysctl / apt sources | `setup/systemd/*`, `setup/apparmor/*`, `setup/etc/*` | server/base lanes |
| managed dotfile links | `fleet_dotfile_links` table (group_vars) | dotfiles lane |

Note the mental model: **the repo lists ARE the desired state.** There are no
parallel state files — the single exception is the link-state file
(`~/.local/state/fleet/managed-links`), where "which links existed in the
past" is not re-derivable from the current table.

## Tag surface (`setup/converge`)

| invocation | effect |
|---|---|
| (no args) | steady state: common + every applicable lane, every converged host |
| `--tags <lane>` | one lane: `base`, `shell`, `editor`, `dotfiles`, `ssh`, `hygiene`, `opencode`, `server`, `desktop`, `disney`, `family_ubuntu`, `family_bazzite`, `family_wsl`, `family_mac` |
| `--tags provisioning` | every lane (umbrella tag) |
| `--tags wake` | wake the fleet first (WoL + ssh wait), then converge |
| `--tags restore` | pull the NAS backup home (opt-in) |
| `--tags deprovision` | the machine-removal pass (see below — double-gated) |
| `--limit` / `--check` / … | passed straight through to ansible-playbook |

Lane gating: profile lanes gate on `fleet_profile` (per-host), family lanes
gate on ansible FACTS (os family / distribution / kernel / container
markers) — never on env.zsh at runtime (DRY: env.zsh feeds the inventory,
the inventory feeds the facts).

## What happens when something is removed

Three removal scenarios, three mechanisms:

### 1. A line leaves a repo list (cron/fstab)
The next converge regenerates the `BEGIN/END fleet-managed (ansible)` block
from the repo source. The removed line is gone from the block; FOREIGN lines
(outside the block) are never touched. Immediate — no deprovision needed.

### 2. A link / snippet leaves the table or the repo
The dotfiles lane records every link it creates in the link-state file. A
link whose dst left `fleet_dotfile_links` is unlinked (only while it is
still a symlink — a replaced real file is never clobbered). Zsh snippet
links are derived from the repo listing: sources that left get unlinked.

### 3. A file artifact leaves the repo (unit / drop-in / source / fragment)
Converge stays ADDITIVE for file artifacts — a unit removed from the repo is
NOT deleted by the next converge. It is cleaned when the host is
deprovisioned: every file artifact ansible writes carries the first-line
marker `# fleet-managed (ansible)`, and the deprovision pass scans the
standard dirs for that marker (regex-escaped), stops+disables units, then
removes the files. The marker survives the repo source's removal — that is
the point.

### 4. A host leaves the roster
A removed machine leaves `env.zsh` + `ssh/config` → it leaves the generated
inventory → it is simply never converged again. Physical removal of its
footprint is the deprovision pass:

1. owner removes it from the roster (commit + push);
2. add it to `fleet_deprovision_hosts` (group_vars/all.yml) — dial metadata
   (`ansible_host` when DNS won't resolve, `ansible_user`/`ansible_connection`
   optional);
3. `setup/converge --tags deprovision` — ad-hoc `add_host` entries, dialed
   over mesh ssh (strict host-key checking: a reinstalled box with a changed
   key FAILS LOUDLY — investigate, don't bypass);
4. remove the entry afterwards; file the removal in `docs/host-change-log.md`.

Double-gated like wake/restore: the add_host task carries the `deprovision`
tag AND checks `ansible_run_tags` — a default converge never dials a
decommissioned host; an empty list leaves the play unmatched (clean skip).

## What CAN be removed vs. everything (the core principle)

The distinction is the whole design: **removal inverts the lists the fleet
reads. Anything the fleet did not add stays.**

REMOVABLE — the fleet's own footprint, tracked one of three ways:

| tracked by | examples | removed by |
|---|---|---|
| repo lists/tables | cron lines, fstab lines, managed links, snippet links, packages in `fleet_packages` | converge inverts the list (next run) |
| write-time marker | units, drop-ins, apparmor/sysctl fragments, apt sources, keyrings | deprovision marker scan |
| explicit flags (default OFF) | ssh key material (`fleet_deprovision_keys`), packages beyond the map (`fleet_deprovision_packages`) | deprovision ONLY with the flag set |

NEVER REMOVED — not the fleet's, by any path:

- foreign crontab/fstab lines (outside the marker blocks);
- user files and config the tables don't mention;
- unmarked artifacts (anything ansible didn't write);
- packages outside `fleet_packages` (role-internal: docker engine, gh,
  virtualbox — documented limit; extend the map or remove by hand);
- key material / authorized_keys entries unless `fleet_deprovision_keys`;
- Windows-side (WSL outbound) artifacts — the WSL Windows provisioning is
  owner-driven (`docs/wsl-ssh.md`); deprovision covers the distro side only.

The test for any artifact: *did ansible write it (marker), or is it in a
repo list?* If neither — it stays, forever, by design.

## Verification status (container evidence, 2026-19)

Full campaign in an Ubuntu container: provision green (all lanes),
idempotency (re-run changed=0 apart from by-design temp fetch cycles),
block inversion (repo-line removal inverts the marker block; foreign lines
survive), deprovision (full removal matrix green; docker/gh binaries
SURVIVE — packages gated off; idem re-run changed=0). Harness lessons
filed in `docs/opencode-learnings.md` (LRN-20261219-*).