# ansible fleet config — design & plan

Start-here readers: `docs/ansible-fleet-overview.md` (tags, the lists, and
what removal can/can't touch — the readable overview). This file is the deep
operational reference.

Steady-state fleet configuration is moving to ansible; the bash bootstrap
(`fresh_install.sh` + `setup/lib.sh`) stays thin and remains the install path.
This doc is the design reference; rules live in `AGENTS.md`, wake mechanics in
`docs/wake.md` (T1–T7), WSL/SSH mechanics in `docs/wsl-ssh.md` — this file does
not duplicate them.

Structure follows spantaleev/matrix-docker-ansible-deploy (MDAD): one
orchestrating playbook with tags, `requirements.yml` pinning collections,
group_vars/host_vars split, examples committed / instance state gitignored.

## Layout

```
ansible/
  ansible.cfg              pipelining on, retry files off, inventory pointer
  requirements.yml         pinned: ansible.posix, community.general,
                           community.crypto (openssh_keypair)
  setup.yml                orchestrator: `wake` + `common` + PROVISIONING
                           LANES + `restore` passes
  tasks/
    fstab-sync.yml         shared fstab convergence (server + bazzite lanes)
  inventory/
    fleet.py               dynamic inventory DERIVED from the single sources
  group_vars/
    all.yml                GLOBAL CONFIG SURFACE: lane/profile model, package
                           map, constants, feature flags (see "Provisioning
                           lanes")
    server.yml             group defaults: fleet_profile server
    work_mac.yml           group defaults: fleet_profile disney
    llm_primary.yml        fleet_provision false — ALWAYS-ON LLM hosts
                           (tier 1): work only at >= 8192 MB raw free
                           (owner rule 2026-12-23; two-tier model)
    llm_backup.yml         fleet_provision true — BACKUP/on-demand LLM
                           hosts (tier 2): work machines first (machine
                           server always configured), run LLM + work at
                           once; same RAM floor guards work
    wsl.yml / mac.yml / linux.yml   group defaults per roster group
  host_vars/
    Pistachio/vars.yml     per-host config surface (matrix_config pattern —
                           worked example; one vars.yml per host)
    Macadamia/vars.yml     known-bad opt-out (python 3.8 < ansible floor)
  roles/
    common/                Python >= 3.9 assert + managed marker file
    base/ shell/ editor/   deps lane: packages, toolchains, zsh ecosystem, nvim
    dotfiles/              managed-link table (defaults/main.yml) + snippets
    ssh/                   mesh identity, authorized_keys, signing, allowed_signers
    hygiene/               forbidden-terms + heals-ledger sync + pre-push hook activation
    opencode/              CLI + systemd-user/launchd service
    server/ desktop/ disney/   profile lanes (fleet_profile)
    family_ubuntu/ family_bazzite/ family_wsl/ family_mac/   family lanes
    windows/                 Windows node lane (HOSTS_WINDOWS; sshd/git/apps/
                             SMB/EmuDeck/opencode-machine — docs/
                             windows-provisioning.md)
    basalt/                  Basalt inference-host management (llm_primary
                             group — script sync/config/power-tasks/
                             auto-update — docs/basalt.md "Fleet convergence")
    llm_engine/              LLM-host engine selection + GPU policy (BOTH
                             tiers — fleet_gpu_profiles -> gpu-policy conf/json
                             rendering, nvidia-smi sudoers, policy units,
                             Blackwell->basalt / else->strata engine install,
                             model prune — AGENTS.md "LLM-host GPU policy")
    restore/               NAS backup pull — dry-run default, --delete opt-in
setup/
  converge                 entrypoint: bw session management + ansible-playbook
  hooks/
    pre-push               client-side hygiene gate + convergence trigger (installed by lib.sh ensure_git_hooks)
examples/
  inventory-hosts.example  static inventory shape reference (commented)
docs/
  ansible-fleet.md         this file
```

### Inventory derivation (DRY)

`ansible/inventory/fleet.py` introduces NO second roster. At runtime it parses:

- `dotfiles/ssh/config` — Host blocks (blocks without `HostName`, e.g.
  `github.com`, are not fleet nodes and are skipped) → `rostered` group +
  `ansible_host`/`ansible_user`/`ansible_port` hostvars;
- `dotfiles/zsh/env.zsh` — `export HOSTS_<X>=(...)` lists → one ansible group
  per list (lowercased: `linux`, `mac`, `server`, `work_mac`, `wsl`,
  `pistachio`, `llm_primary`, `llm_backup`, ...);
- the wake registry — it lives with the wake-api service in the docker repo
  (`stacks/wake-api/registry.json`: structure, committed, NO MACs; MAC values
  single-sourced in the gitignored `~/docker/.env` on Pistachio) → `wol_mac`
  hostvar + `wakeable` group, resolved at runtime only (see "Wake flow").

Role-list members lacking a roster block, and registry entries lacking one,
produce stderr warnings (roster drift) but never abort the inventory.

### Usage

```sh
ansible-galaxy collection install -r ansible/requirements.yml  # once per box
setup/converge                     # default: common only
setup/converge --tags wake         # wake pass only (WoL + wait_for_connection)
setup/converge --tags wake,common  # wake the fleet, then configure it
setup/converge --tags restore --limit Pistachio   # NAS restore, dry-run default
setup/converge --limit Pistachio --check --diff   # args pass through
```

## Secrets flow

- **Single source: self-hosted Vaultwarden**, fetched at runtime via the `bw`
  CLI (Bitwarden). Playbooks use the `community.general.bitwarden` lookup
  (needs community.general >= 5.4.0) or `bw get password <item>` in shell.
- **Zero secret bytes are committed** — the repo will be public. MACs follow
  the same rule — single source: the gitignored `~/docker/.env` on Pistachio
  (wake-api container config; wake.md v4); ansible session tokens likewise
  never land in the repo.
- **Bitwarden Secrets Manager (bws) is ruled out**: cloud/Enterprise-only —
  incompatible with Vaultwarden.
- Session handling lives in `setup/converge`: reuse an existing `BW_SESSION`;
  else headless unlock via `BW_PASSWORD` (`bw unlock --passwordenv`); else warn
  and continue WITHOUT secrets. Interactive `bw unlock` is never acceptable in
  hook context. `bw` absent → warn + continue (non-secret work proceeds). The
  session is locked on exit only if converge opened it.
- **Unattended runs should prefer API-key login** (`bw login --apikey`) with
  the resulting session exported as `BW_SESSION` — no master password in the
  environment at all.

## Trigger flow

```
git push (main)  ->  pre-push hook (CLIENT-SIDE, on the pushing machine)
                  ->  Art. 7 hygiene gate (forbidden-gate.sh over the pushed
                      range; a hit or a fail-closed condition REJECTS)
                  ->  detached setup/converge (setsid nohup)
                  ->  ansible-playbook -i ansible/inventory/fleet.py ansible/setup.yml
                  ->  log: ~/.local/state/fleet-converge.log (on the pushing machine)
```

- **Client-side, fires on the pushing machine** right before the push lands.
  Converge uses the local working tree — exactly what is being pushed; if the
  push later fails, converge already ran on identical content. Logs live on
  the pushing machine.
- **Install — per checkout**, idempotent, by `setup/lib.sh`
  `ensure_git_hooks()` (fresh `dotfile_setup` + `dotfilesup` update path):
  `git config --local core.hooksPath setup/hooks`. A failed write is
  reported, never fatal.
- **Hygiene gate phase (Art. 7) — the only phase that may reject.** Every
  pushed ref line is scanned with `dotfiles/fleet/forbidden-gate.sh
  --commits <range>` (commit messages + added diff lines) over the exact
  `<remote_sha>..<local_sha>`; a NEW remote ref falls back to the tip
  commit's range. A term hit (exit 1) or a fail-closed condition (exit 2+:
  gitignored term list missing/empty, perl absent) blocks the push — never
  a silent pass. The list converges via `sync_forbidden_terms` on
  `dotfilesup`. Deletions (zero local sha) are skipped.
- **Contract: convergence must never reject a push.** The gate above is a
  different contract — a gate hit REJECTS on purpose. So the CONVERGE phase
  exits 0 ALWAYS: when any pushed ref line
  (`<local_ref> <local_sha> <remote_ref> <remote_sha>`) targets
  `refs/heads/main` with a non-zero local sha, it spawns `setup/converge`
  DETACHED (setsid nohup), appends its output to the log, and exits. A zero
  local sha is a deletion → skip. A converge failure is logged visibly there
  (header + exit code) and cannot affect the push. Nothing interactive.
- Convergence is **LAN-only**: traefik is deliberately bypassed (owner
  decision) — no public-edge hop, no public exposure of the control plane.
- The detached converge runs the DEFAULT (common only). Waking the fleet in
  the same run is the invoker's choice: `setup/converge --tags wake,common`.
- Testability: `CONVERGE_SCRIPT` overrides the converge script path and
  `GATE_SCRIPT` the gate path (the hook smoke test points them at a stub /
  the real gate).
- History: earlier drafts ran convergence from a server-side relay
  (pre-receive on a bare repo); the trigger moved client-side by owner
  decision.

## Provisioning lanes (fresh_install conversion)

The fresh_install lanes (profiles `server|desktop|disney|dotfiles|sshkeys`;
families `mac|ubuntu|wsl|bazzite`; in-container/distrobox cases) are being
converted to ansible, FULLY NATIVE (owner directive 2026-19: no shell-lib
bridges; community/official collections and standard provisioning patterns
where they exist). The old path (`setup/fresh_install.sh` + `setup/lib.sh`)
STAYS WORKING in parallel until the owner retires it — nothing switches over
automatically.

### Steady state — one command

```
setup/converge                     # no tags: common + EVERY applicable lane
setup/converge --tags wake         # wake first, then the default converge
setup/converge --tags dotfiles     # one lane
setup/converge --tags provisioning # every lane (umbrella tag)
```

A default run converges every lane on every host with `fleet_provision true`.
Opted-out hosts (LLM group default false; `host_vars/<host>/vars.yml`
overlay) are skipped entirely — no connection attempt for their tasks.

### Config surface (matrix_config pattern)

Precedence (low -> high): `group_vars/all.yml` < `group_vars/<group>.yml` <
`host_vars/<host>/vars.yml`. Per-host: one `vars.yml` per host under
`host_vars/<host>/` — set `fleet_profile` (server|desktop|disney|dotfiles),
override any flag, add host-only package entries. The owner's per-host
"configure your stuff" layer is exactly that file.

`opencode_active_profile`, `opencode_profiles`, and `opencode_agent_models` in `group_vars/all.yml` select per-agent model sets. The opencode role resolves profile → per-agent override → scalar `opencode_agent_model`, validates provider/model availability against the provider-host map and GPU model allow-list, and preserves one-off host overrides through `oh-my-opencode-slim.local.json` only when the model is already allow-listed. `wsl_outbound_opencode` copies the rendered active profile to the Windows node; the fresh-install path uses the static checked-in config until Ansible renders a host profile.

`group_vars/all.yml` carries: the lane/profile model, the package map
(`fleet_packages` — apt/brew/cargo per family, resolve_pkg semantics), the
constants moved out of the old shell lib (zinit/pyenv/nvm/nvim-handroll repos,
kubectl version, fleet git email, bazzite container name), and feature flags
(`fleet_gui_apps_in_container`, `fleet_gaming_extras`, `fleet_bazzite_extras`,
`fleet_devx_taps` — the last defaults EMPTY: devx taps carry business
identifiers, Art. 7 keeps them out of this PUBLIC repo; supply them via an
UNCOMMITTED overlay).

### Lanes

| Lane | Converges | Old-path counterpart |
|---|---|---|
| base | apt/brew/cargo package map, rust, pyenv, nvm, nerd fonts, bun, aws, sdkman, android, gh, kubectl, just, coreutils | `install_deps` families |
| shell | zinit, snippets dir, starship, zellij (not server), chsh | app_zinit/starship/zellij + tail chsh |
| editor | neovim + handroll mirror link | app_nvim + nvim_handroll |
| dotfiles | managed-link table, zsh snippets, cache clear, legacy removal | managed_dotfile_links + dotfile_config |
| ssh | mesh key (openssh_keypair), authorized_keys mesh, signing config, allowed_signers | app_ssh (non-interactive parts) |
| hygiene | forbidden-terms sync + heals-ledger sync (both fail-open, server inventory) + core.hooksPath | sync_forbidden_terms + sync_heals_ledger + ensure_git_hooks |
| opencode | CLI + systemd-user/launchd service | app_opencode + app_opencode_service (unit level) |
| server | fstab, crontabs, sysctl, units/apparmor, docker (order: mounts BEFORE docker), virtualbox, openssh-server, speedtest, L5 toolchain | install_server |
| desktop | rsync, neofetch, element, vscode (GUI apps skip in-container) | install_desktop |
| disney | poetry, kitty, devx taps (overlay) | install_disney |
| family_ubuntu | snap removal | remove_snap |
| family_bazzite | host zsh, podman check, flameshot portal, fstab, distrobox container | bazzite_core |
| family_wsl | distro version/LTS report vs `fleet_latest_ubuntu` + opt-in in-place upgrade (`wsl_upgrade` tag); Windows side = windows lane | wsl_* functions (Windows side) |
| family_mac | brew sanity | app_brew tail |
| windows | Windows node: sshd convention + mesh keys, git signing + GitHub registration, winget/release apps, SMB mappings (win_mapped_drive), EmuDeck fixes + checker, opencode-machine scheduled task (non-always-on-LLM only — tier-2 llm_backup hosts included) — docs/windows-provisioning.md | wsl_inbound_ssh / wsl_outbound_ssh / wsl_outbound_opencode (Windows side) |
| basalt | llm_primary group DRIVES it (not fleet_provision): basalt.ps1 sync + config locks + power-tasks + AUTO-update on new stable + status evidence — docs/basalt.md "Fleet convergence" | (none — manual copy today; the lane IS the cascade) |
| llm_engine | BOTH LLM tiers (llm_primary OR llm_backup; NOT fleet_provision — basalt carve-out precedent): fleet_gpu_profiles -> gpu-policy.conf (linux/bazzite) / gpu-policy.json next to basalt.ps1 (windows), nvidia-smi NOPASSWD sudoers drop-in, fleet-gpu-policy unit+timer, engine selection (Blackwell->basalt, else->strata) + strata-install.sh (Terminal + AppImage/Gearlevel), model prune to the allow-list (vision exempt) — AGENTS.md "LLM-host GPU policy" | `install_llm_engine` via bazzite_core (engine + AppImage; conf/sudoers stay the lane's) |

Profile lanes gate on `fleet_profile` (group defaults: server->server,
work_mac->disney, mac/linux->desktop, wsl->dotfiles, llm_primary/
llm_backup->dotfiles default); family lanes gate
on ansible FACTS (os_family/distribution/kernel microsoft//run/.containerenv),
never on env.zsh (DRY).

### Prerequisites

- **Passwordless sudo on the target** — converge runs as the user over ssh;
  every `become` task (apt/systemd/fstab/docker) needs NOPASSWD. A sudo
  password prompt FAILS the lane (no tty in converge context). Verified NOT
  the case on the control node as of 2026-19 — provision NOPASSWD (or run
  those lanes from a box that has it) before a full-fleet converge.
- The repo checked out at `~/.scripts` on the target (fleet convention;
  `fleet_repo_dir`).
- Python 3.9+ on the target (ansible-core 2.20 floor).
- Collections installed on the control node:
  `ansible-galaxy collection install -r ansible/requirements.yml`.

### Gaps (honest — not migrated, by decision)

- **WSL Windows-side provisioning**: MIGRATED — the native `ansible.windows`
  lane is `roles/windows` (HOSTS_WINDOWS roster; docs/windows-provisioning.md),
  covering sshd convention + mesh, git signing, winget/release apps, SMB
  mappings, EmuDeck fixes, and the opencode-machine scheduled task (which
  REPLACES the Startup lnk -> vbs -> renamed-exe chain — owner principle:
  better ansible patterns replace legacy). DORMANT until a non-LLM Windows
  box joins (the only roster host today is the LLM host). Remaining manual
  bridge: NAT-mode portproxy setup (no module exists; mirrored-mode boxes —
  today's shape — need none; docs/windows-provisioning.md). `roles/family_wsl`
  keeps the distro-side version/LTS posture (report + opt-in upgrade).
- **Bazzite extras tier** (AppImage integration + Decky plugin store):
  owner-image-specific, interactive-adjacent; `fleet_bazzite_extras` default
  false. The ujust system extras (wol/boot-windows/virtualization/input
  group) ARE migrated (opt-in via the same flag).
- **ssh identity audit** (`ssh_audit_identities`) + extra-account wiring:
  report-only/machine-local today; native port pending.
- **opencode service.json / serve-env / worker daemon**: touch secret
  material (basic-auth from the docker secret) — Phase 2 secrets scope (bw
  lookup). Unit-level convergence lands now.
- **gh key registration**: tagged `sshkeys` (opt-in lane — mutates GitHub
  state; the old path ran it every pass).
- **oasdiff**: opt-in in the old path too — not a default step anywhere.
- **mac lane PATH refresh**: the brew bootstrap installs brew, but homebrew-
  module/brew-command tasks assume brew is already on PATH — a FIRST run on a
  freshly-bootstrapped mac needs a new shell (or the module `path` param)
  before the mac lanes converge. Fleet macs already carry brew via the old
  path, so steady state is unaffected; flagged for the first fresh-mac run.



Wake logic lives in the **wake-api container on Pistachio** (192.168.0.2:8086;
docs/wake.md v4) — the per-host `setup/wake` script is retired, and `wake
<host>` (wol.zsh) is a thin curl client of the container. The ansible `wake`
tag does not reimplement it — it consumes the same sources:

- the inventory resolves `wol_mac` per host from the registry's `macEnv`
  mapping (`stacks/wake-api/registry.json` in the docker repo — normalized-
  alias fallback `WAKE_MAC_<UPPER, -/_>`), MAC values single-sourced in the
  gitignored `~/docker/.env` on Pistachio;
- the tag sends WoL via `community.general.wakeonlan` (`delegate_to:
  localhost`) for the `wakeable` group, then `wait_for_connection` (timeout
  180, delay 5). Best effort means **opt-in** (`--tags wake`), not
  `ignore_errors` — a host that never comes up fails the run loudly.
- richer flows (probes, waits, state) are server-side in the container:
  `wake <host>` POSTs `/wake/<alias>` and the wait happens there (≤300s; v1
  takes no `--wait`/`--timeout`). WSL chains + idle policy are deferred to
  v2 (docs/wake.md).

Nuances (see AGENTS.md + docs/wake.md):

- **Dual-boot**: the Element-Windows hardware dual-boots the `element` WSL
  distro and Element-Bazzite — WoL boots whichever OS the machine would pick;
  power state is a decision, never automatic after a commit.
- **WSL has no MAC** — `element` is never WoL'd: start it via `wsl.exe -d
  <distro>` from its Windows host (docs/wsl-ssh.md lifecycle) or converge it
  once it is up. Server-side chains are deferred to v2 (they need a dedicated
  Element-Windows-only ssh key; docs/wake.md). The ansible wake tag covers
  direct-WoL hosts only.
- **homeassistant is a VirtualBox VM on the server** — not a WoL target (it
  has no registry entry; its lifecycle follows the host VM, not magic
  packets).

- **ansible-core 2.24 fact-injection migration**: the codebase reads
  top-level facts (`ansible_user_dir`, `ansible_env`, `ansible_os_family`…)
  throughout; 2.24 removes the auto-injection (`INJECT_FACTS_AS_VARS`
  deprecation warnings are noisy but harmless on 2.20/2.22). One
  mechanical pass (`ansible_facts.*` everywhere) when 2.24 approaches —
  not per-lane.
## CRUD — add/remove semantics (owner directive 2026-19)

Full CRUD: everything the fleet ADDS must be removable when it leaves a
supported list. Two levels, one mechanism per artifact class — the repo
lists/tables ARE the desired state (no parallel state files; the single
exception is the link-state file, where re-derivation is impossible).

### Feature level (converge-time — additive for user config)

A default converge NEVER removes user config, but it inverts the
fleet-managed set every run:

| Artifact class | Source of truth | Removal when it leaves the list |
|---|---|---|
| crontab lines | setup/cron/* | marker block regenerated each converge — gone from the block |
| fstab lines | setup/etc/fstab[.family] | same block mechanism |
| managed links | fleet_dotfile_links table | recorded in ~/.local/state/fleet/managed-links; stale entries unlinked (only while still a symlink) |
| zsh snippet links | repo dotfiles/zsh listing | derived — links whose source file left are unlinked |
| unit/source files | repo setup/{systemd,apparmor,etc} + role vars | marked `# fleet-managed (ansible)` at write time; removed at DEPROVISION (converge stays additive for file artifacts) |
| packages | fleet_packages map | removal gated (fleet_deprovision_packages) |
| ssh keys | role constants | removal gated (fleet_deprovision_keys) |

Marker conventions (single source: group_vars/all.yml):

- `# fleet-managed (ansible)` — first line of every file artifact the
  ansible path writes (units, drop-ins, apparmor/sysctl fragments, apt
  sources). Deprovision scans for them, so a source removed from the repo
  still gets cleaned off the target.
- `# BEGIN/END fleet-managed (ansible)` — line blocks in crontabs/fstab.
  Converge regenerates the block from the repo lists; foreign lines and
  pre-marker bare duplicates are never touched (migration drops exact
  duplicates of repo-managed content only).

### Machine level (`setup/converge --tags deprovision`)

A machine that leaves the supported list (roster: ssh/config + env.zsh)
leaves the generated inventory — the roster IS the inventory source. The
deprovision pass therefore cannot target it by name: list it in
`fleet_deprovision_hosts` (group_vars/all.yml) and the play builds ad-hoc
inventory entries (add_host) and dials them over mesh ssh (IdentitiesOnly,
strict host-key checking — a reinstalled box with a changed key fails
loudly; investigate, don't bypass).

Windows targets: add `ansible_shell_type: powershell` to the entry — that
signal routes the target to the `deprovision_windows` role (the unix body's
python/bash tasks cannot run on Windows) AND joins it to the windows group,
so the lane tables (group_vars/windows.yml) resolve on the ad-hoc target.
Order inside the windows role: userland first, sshd/key material last — the
deprovision connection IS ssh :22; the built-in firewall rule is never
removed (the lane created none). Full checklist: docs/windows-provisioning.md.

Worked example — decommissioning a box:

1. Owner removes it from the roster (ssh/config block + env.zsh lists +
   authorized_keys mesh entry), commits, pushes.
2. Add the entry to `fleet_deprovision_hosts`: `- name: <host>` (plus
   `ansible_host:` when the ssh-config entry is already gone and DNS won't
   resolve it; `ansible_user:`, `ansible_connection:` optional).
3. `setup/converge --tags deprovision` — removes: crontab/fstab blocks
   (+ umount), marked files, services (stop+disable first), links +
   snippet links, hygiene copy, hooksPath. Gated classes need explicit
   flags: keys (`fleet_deprovision_keys`), packages
   (`fleet_deprovision_packages`).
4. Remove the entry from `fleet_deprovision_hosts` afterwards — the entry
   is dial metadata, not history.
5. File the removal in `docs/host-change-log.md` per its convention (one
   entry per host-state change, with the exact uninstall path) — the
   change-log is agent-operated state; converge does not manage it.

Double-gated like wake/restore: the add_host task carries the `deprovision`
tag AND checks ansible_run_tags, so a default converge never dials a
decommissioned host; an empty list leaves the second play unmatched (clean
skip).

### Known limits (honest)

- Converge is additive for FILE artifacts (units/sources): a unit removed
  from the repo is cleaned when the host is deprovisioned, not on the next
  converge (converge-time marker scan is a cheap follow-up if wanted).
- Package removal covers the fleet_packages map only — role-internal
  packages (docker engine, gh, virtualbox) are not in the map; extend the
  map or remove by hand on decommission.
- The link-state file is per-host state (the past table is not
  re-derivable) — the only state file by design.
- Windows-side (WSL outbound) artifacts are not deprovisioned — the WSL
  Windows provisioning is owner-driven (docs/wsl-ssh.md); deprovision covers
  the distro side only.

## Backup & restore

**Backup (existing, server cron):** `setup/cron/root` on the server runs
daily at 00:00:

```
rsync -avx -e ssh --delete /home/margey/ \
    margey@192.168.0.3:/volume1/NetBackup/$(hostname)   <exclude list>
```

The exclude list (verbatim from the cron): `lidarr/`, `snap/`, `go/`,
`Downloads/`, `temp/`, `homeassis/`, `.dbus`, `.local/`, `.cache/`, `.nvm/`,
`.npm/`, `.ansible/`, `.docker/`, `.ssh/`, `.oh-my-zsh/`,
`.local/share/zinit/`.

**Restore (new, tag-gated role):** `roles/restore` + the third play in
`setup.yml` runs ONLY with `--tags restore` (double-gated with the same
`ansible_run_tags` pattern as the wake tasks — a default converge never
touches the NAS). It pulls the per-host backup directory FROM the NAS back
TO the host — the same ssh direction the cron uses (the host dials the NAS;
host -> NAS already works per the cron).

Alias-vs-hostname nuance: the cron names the per-host directory with
`$(hostname)` — the target's OWN hostname. `restore_src_dir` defaults to
`/volume1/NetBackup/{{ ansible_hostname }}` (the same fact), but it can
differ from the roster's ssh alias (e.g. `Element-Windows` vs
`element-windows`); if a host's backup directory was named differently,
override `restore_src_dir` in `host_vars` rather than editing the role.

**Safety rules (role + operator):**

1. ALWAYS `--limit` to one host — a restore overwrites the target's home.
2. Dry-run by DEFAULT: a real run requires `-e restore_confirm=yes`
   explicitly (a typo'd value can never trigger a real restore).
3. `--delete` is opt-in-opt-in: only with `-e restore_delete=yes` —
   restoring must never silently delete live files on the target.

## Phases

- **Phase 1 (this foundation)**: derived inventory; orchestrator with
  `wake`/`common`/`restore` passes; `roles/common` skeleton (Python >= 3.9
  assert + a harmless managed marker file); the NAS restore route
  (`roles/restore`, dry-run by default); `setup/converge` entrypoint;
  client-side pre-push hook; docs + examples. Deliberately NOT a port of
  `setup/lib.sh`.
- **Phase 2+**: migrate the `lib.sh` `app_*` families into roles
  incrementally (one family per change; container-tested per AGENTS.md before
  live runs); secrets via the bitwarden lookup; group_vars/host_vars split per
  MDAD as per-host needs appear.
- **Provisioning lanes (2026-19)**: the fresh_install conversion landed as
  native roles + the vars config surface (owner directive: fully ansible
  native, no shell-lib bridges). Old path kept working in parallel; retirement
  is an owner decision after a live-fleet soak. Gaps are itemized under
  "Provisioning lanes" above.
- **Windows strategy**: keep the `wsl.exe` bootstrap (fresh_install targets
  mac|ubuntu|wsl|bazzite; the Windows host is provisioned FROM the distro —
  docs/wsl-ssh.md). WinRM / `microsoft.wsl` as ansible transport is a later
  experiment, not a Phase 1 dependency.

## Caveats

- **Python 3.9+ on targets** (ansible-core 2.20). Macadamia runs 3.8 —
  `roles/common` asserts with a clear failure message instead of an obscure
  interpreter error, until its python3 is upgraded. Interim: a
  `host_vars/Macadamia/vars.yml` opt-out (`fleet_provision: false`) keeps a
  fleet converge green — remove it when the host's python3 is upgraded.
- **Passwordless sudo required on targets** for the provisioning lanes'
  `become` tasks (converge has no tty — a sudo prompt fails the lane). See
  "Provisioning lanes — Prerequisites".
- **Roster drift warnings**: inventory stderr notes role-list members (and
  registry entries) without a roster block — informational; convergence
  continues with what is rostered. Consequence: such members stay in their
  groups, so a full-fleet `hosts: all` converge tries (and fails) to dial
  them — FR95FPVKK6 is the known case (the work laptop intentionally has NO
  roster block: it dials in, never a dial target). Use `--limit` for
  targeted runs until it becomes a dial target.
- **Collection shadowing**: a stale community.general 3.0.0 in
  `~/.ansible/collections` shadows the newer system copy (user dir is searched
  first). Refresh with `ansible-galaxy collection install -r
  ansible/requirements.yml`; the bitwarden lookup needs >= 5.4.0.

## Examples committed / instance state gitignored

MDAD lesson: commit the EXAMPLES, gitignore the INSTANCE state. Here:
`examples/inventory-hosts.example` documents the generated group shape;
instance state — MACs (single source: the gitignored `~/docker/.env` on
Pistachio, wake-api container config), bw sessions/tokens,
per-box overrides — never enters git. `host_vars/<host>.yml` may be committed
only when it carries fleet knowledge, not instance secrets.