# ansible fleet config — design & plan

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
  requirements.yml         pinned: ansible.posix, community.general (>= 5.4.0)
  setup.yml                orchestrator: `wake` + `common` + `restore` passes
  inventory/
    fleet.py               dynamic inventory DERIVED from the single sources
  group_vars/
    all.yml                fleet-wide non-secret facts (placeholder)
  roles/
    common/
      defaults/main.yml    fleet_marker_dir / fleet_marker_file
      tasks/main.yml       Python >= 3.9 assert + managed marker file
      templates/ansible-facts.j2
    restore/
      defaults/main.yml    NAS backup source/dest + safety defaults
      tasks/main.yml       rsync pull — dry-run default, --delete opt-in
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
  `pistachio`, ...);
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

## Wake flow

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
- **Windows strategy**: keep the `wsl.exe` bootstrap (fresh_install targets
  mac|ubuntu|wsl|bazzite; the Windows host is provisioned FROM the distro —
  docs/wsl-ssh.md). WinRM / `microsoft.wsl` as ansible transport is a later
  experiment, not a Phase 1 dependency.

## Caveats

- **Python 3.9+ on targets** (ansible-core 2.20). Macadamia runs 3.8 —
  `roles/common` asserts with a clear failure message instead of an obscure
  interpreter error, until its python3 is upgraded.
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