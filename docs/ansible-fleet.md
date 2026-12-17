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
  setup.yml                orchestrator: `wake` tag (opt-in) + `common` role
  inventory/
    fleet.py               dynamic inventory DERIVED from the single sources
  group_vars/
    all.yml                fleet-wide non-secret facts (placeholder)
  roles/
    common/
      defaults/main.yml    fleet_marker_dir / fleet_marker_file
      tasks/main.yml       Python >= 3.9 assert + managed marker file
      templates/ansible-facts.j2
setup/
  converge                 entrypoint: bw session management + ansible-playbook
  hooks/
    post-push              convergence trigger template (install: core.hooksPath)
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
- `dotfiles/fleet/wake.json` + `dotfiles/fleet/wake.env` — the wake registry
  (structure, committed) and the gitignored MAC values → `wol_mac` hostvar +
  `wakeable` group, resolved at runtime only (see "Wake flow").

Role-list members lacking a roster block, and `wake.json` entries lacking one,
produce stderr warnings (roster drift) but never abort the inventory.

### Usage

```sh
ansible-galaxy collection install -r ansible/requirements.yml  # once per box
setup/converge                     # default: common only
setup/converge --tags wake         # wake pass only (WoL + wait_for_connection)
setup/converge --tags wake,common  # wake the fleet, then configure it
setup/converge --limit Pistachio --check --diff   # args pass through
```

## Secrets flow

- **Single source: self-hosted Vaultwarden**, fetched at runtime via the `bw`
  CLI (Bitwarden). Playbooks use the `community.general.bitwarden` lookup
  (needs community.general >= 5.4.0) or `bw get password <item>` in shell.
- **Zero secret bytes are committed** — the repo will be public. MACs follow
  the same rule (`dotfiles/fleet/wake.env`, gitignored — wake.md v2 owner
  decision); ansible session tokens likewise never land in the repo.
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
git push (main)  ->  setup/hooks/post-push  ->  setup/converge
                  ->  ansible-playbook -i ansible/inventory/fleet.py ansible/setup.yml
```

- Convergence is **LAN-only**: traefik is deliberately bypassed (owner
  decision) — no public-edge hop, no public exposure of the control plane.
- The hook runs the DEFAULT converge (common only). Waking the fleet in the
  same run is the invoker's choice: `setup/converge --tags wake,common`.
- A non-zero converge exit never breaks the push (it already happened); it is
  teed to `~/.local/state/fleet-converge.log` and reported visibly.
- **Install step (documented, not run by the hook):**
  `git config core.hooksPath setup/hooks` — per box, when the owner decides
  convergence should be automatic.
- **git reality check (verified on git 2.53.0): git has no native post-push
  hook** — `git push` never invokes a file named `post-push`. The hook file is
  written to the post-push contract and also safe to invoke directly (it
  re-checks that main was pushed before converging). Recommended wiring — a
  zsh wrapper, owner's call, this lane does not touch `dotfiles/zsh`:

  ```zsh
  # after every successful push of main, converge the fleet
  function gp() {
      git push "$@" || return
      [[ "$(git symbolic-ref --quiet --short HEAD)" == main ]] \
          && "$HOME/.scripts/setup/hooks/post-push"
  }
  ```

## Wake flow

`setup/wake` (docs/wake.md T2) is the ONLY implementation of wake logic; the
ansible `wake` tag does not reimplement it — it consumes the same sources:

- the inventory resolves `wol_mac` per host from `wake.json`'s `macEnv`
  mapping (normalized-alias fallback `WAKE_MAC_<UPPER, -/_>`), reading values
  from the gitignored `wake.env` at runtime;
- the tag sends WoL via `community.general.wakeonlan` (`delegate_to:
  localhost`) for the `wakeable` group, then `wait_for_connection` (timeout
  180, delay 5). Best effort means **opt-in** (`--tags wake`), not
  `ignore_errors` — a host that never comes up fails the run loudly.
- richer flows (chains, probes, WSL start, state) stay in `setup/wake`:
  `wake <host> [--wait N|--no-wait|--timeout N]`.

Nuances (see AGENTS.md + docs/wake.md):

- **Dual-boot**: the Element-Windows hardware dual-boots the `element` WSL
  distro and Element-Bazzite — WoL boots whichever OS the machine would pick;
  power state is a decision, never automatic after a commit.
- **WSL has no MAC** — distros are reached by chain: wake the Windows host,
  wait for its probe, then `wsl.exe -d <distro>` start (registry `wake:
  chain`). The ansible wake tag covers direct-WoL hosts only; `element` is
  woken via `setup/wake element` (or converged once its Windows host is up).
- **homeassistant is a VirtualBox VM on the server** — not a WoL target (it
  has no registry entry; its lifecycle follows the host VM, not magic
  packets).

## Phases

- **Phase 1 (this foundation)**: derived inventory; orchestrator with
  `wake`/`common` tags; `roles/common` skeleton (Python >= 3.9 assert + a
  harmless managed marker file); `setup/converge` entrypoint; post-push hook
  template; docs + examples. Deliberately NOT a port of `setup/lib.sh`.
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
  wake.json entries) without a roster block — informational; convergence
  continues with what is rostered. Consequence: such members stay in their
  groups, so a full-fleet `hosts: all` converge tries (and fails) to dial
  them — FR95FPVKK6 is the known case (the work laptop intentionally has NO
  roster block: it dials in, never a dial target). Use `--limit` for
  targeted runs until it becomes a dial target.
- **Collection shadowing**: a stale community.general 3.0.0 in
  `~/.ansible/collections` shadows the newer system copy (user dir is searched
  first). Refresh with `ansible-galaxy collection install -r
  ansible/requirements.yml`; the bitwarden lookup needs >= 5.4.0.
- **No native post-push hook** in git (2.53.0 verified) — see Trigger flow
  for the wiring.

## Examples committed / instance state gitignored

MDAD lesson: commit the EXAMPLES, gitignore the INSTANCE state. Here:
`examples/inventory-hosts.example` documents the generated group shape;
instance state — MACs (`dotfiles/fleet/wake.env`), bw sessions/tokens,
per-box overrides — never enters git. `host_vars/<host>.yml` may be committed
only when it carries fleet knowledge, not instance secrets.