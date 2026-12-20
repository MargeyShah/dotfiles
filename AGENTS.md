# AGENTS.md

Guidance for AI agents (and humans) working in this dotfiles repo.

## Layout

- `dotfiles/` — tracked configs, symlinked into place by `setup/lib.sh`
  - `.zshrc` — shell startup. Top block: lazy update (5-min throttle) of
    **both** `~/.scripts` and the nvim-handroll config — lists the new commit
    subjects and prompts whenever behind origin and fast-forwardable. A dirty
    tree does **not** suppress the dotfiles prompt: a fast-forward is safe (git
    refuses, changing nothing, only if the merge would touch a dirty file), so
    gating on a clean tree would strand a box behind origin over one unrelated
    edit. `y` → dotfiles ff-only merge + `exec zsh` (or a "blocked by local
    changes" note), nvim `fetch --depth 1` + `reset --hard` + `clean` (same as
    `nvim_handroll()`; no restart needed for it alone)
  - `ssh/config` — **the single fleet roster for SSH** (see below); machine-
    specific overrides live in untracked `~/.ssh/config.local` (Included)
  - `ssh/authorized_keys` — fleet mesh of pubkeys. Synced append-only into
    `~/.ssh/authorized_keys` by `sync_authorized_keys()` (`setup/lib.sh`,
    called from `app_ssh()`); local-only entries are never touched
  - `zsh/*.zsh` — sourced at shell start via the symlinks in
    `~/.local/share/zinit/snippets/` (env first). Deliberately **not** loaded
    with `zinit snippet`: zinit copies + compiles local snippets into a cache
    dir it never refreshes, so edits would stay stale until a full install
  - `zsh/env.zsh` — hostname roster (`HOSTS_*` lists); single source of truth
    for "is this one of our machines" (`is_known_host` gates key distribution,
    fleet access, and install extras)
  - `.config/opencode/opencode.json` — shared **non-secret** opencode config,
    symlinked on every host except the server (which is authoritative and keeps
    its own; see "OpenCode service + shared config"). Force-takeover: an existing
    box's real file is backed up and replaced, and a stale local
    `commands/`/`skills/`/`plugins/` set is backed up and cleared.
  - `.config/opencode/{commands,skills,plugins}/` + `.config/opencode/oh-my-opencode-slim/`
    — the top-level agent-pattern assets (owner decision 2026-12-11: the
    pattern lives top level, dir-level `.opencode` configs are cleaned up):
    global command shims (impeccable + the caveman family), user skills
    (impeccable — engine binaries bootstrap per-host via the `~/.impeccable`
    cache —, gha-ci, the caveman family, the vendored ctx-doctor/ctx-stats/
    ctx-upgrade from the context-mode package so they surface as slash
    suggestions), and the slim designer append
    (impeccable lane usage, any app). Same fleet gate + force-takeover as
    opencode.json — the repo copies are the consolidated superset; backups
    land in BACKUP_DIR.
- `setup/` — `fresh_install.sh` (entrypoint, profiles: server|desktop|disney|
  dotfiles) + `lib.sh` (all steps, helpers, app objects)
  - `fresh_install.sh --update` (a.k.a. the `dotfilesup` command) is the
    converge path for an **existing** box: ff-pull, re-link the managed
    dotfiles (`ensure_dotfile_links`, list in `managed_dotfile_links`), install
    only new deps, refresh the nvim mirror, clear zinit's snippet cache, and
    converge the WSL/Windows ssh pieces. The fresh profiles stay the
    take-over path for real files where a link belongs.
  - WSL helpers find Windows PowerShell via `WIN_PS` (PATH, else the
    System32 location) because an ssh session does not inherit the Windows
    PATH — do not call `powershell.exe` bare.
  - `setup/systemd/user/opencode-serve.service` + `setup/launchd/*.plist` — the
    opencode background-service assets installed by `app_opencode_service()`.
- `docs/` — deep reference, one topic per file: `opencode-machines.md`
  (fleet pairing + worker daemon + Basalt provider auth), `wsl-ssh.md`
  (WSL/Windows SSH mechanics, netsh/portproxy details), `bazzite.md`
  (Bazzite bootstrap, Distrobox, gaming/system extras). AGENTS.md keeps the
  rules; these keep the full detail.

## OpenCode service + shared config

`app_opencode_service()` (`setup/lib.sh`) installs the fleet's opencode
background service — **fleet hosts only** (`is_known_host`), **LLM hosts
excepted** (`HOSTS_LLM` in `env.zsh` — see below) — systemd `--user`
on Linux/WSL, a launchd agent on macOS (no caffeinate wrap: worker Macs sleep,
WoL wake on demand), and (from the WSL distro) a hidden `.vbs` Startup
launcher chain on the Windows host (lnk -> vbs -> `OpenCodeMachine.exe`
supervisor; its server exe resolved per start — prefer the desktop-app-bundled
CLI, fallback npm) — plus the machines worker daemon that makes a paired peer
`online`. Every fleet host except the LLM hosts runs its own managed server:
`opencode serve --service` reads `~/.config/opencode/service.json` (hostname
`0.0.0.0`, `OPENCODE_PORT`; the Windows node `OPENCODE_WIN_PORT`) so the host can
be added under Settings > Servers — the server's password from the docker
secret, a peer's kept/generated. The shared non-secret config
`dotfiles/.config/opencode/opencode.json` is symlinked on every fleet host
except the server (the server is authoritative and keeps its own config; a
non-fleet device is never touched).

**LLM hosts** (`HOSTS_LLM` — element-windows, the Basalt box) are excluded:
they run Basalt only and are NEVER allocated work. No opencode
service/machines provisioning — `wsl_outbound_opencode()` skips them, so
`dotfilesup` never re-stages the Windows chain (the live one was removed at
the 2026-12-18 demotion). They stay fully ssh-able (`wsl_outbound_ssh` still
provisions identities/mesh) and sleepable: Basalt holds no power request, and
WoL wake + the fleet-wake plugin (auto-wake for `element-win-strata` model
requests) bring them back on demand. **Basalt provisioning is the carve-out,
not an exception** (owner 2026-20): the `llm` group also *drives* Basalt
management — `roles/basalt` (ansible, `--tags basalt`; not gated on
`fleet_provision`) syncs `setup/basalt/basalt.ps1` to the install root,
re-asserts config locks (`configure`), registers the `basalt-power` task
(`power-tasks`, headless admin token, fail-soft), and AUTO-updates when a
new STABLE release exists (`fleet_basalt_update`; equality-only version
check vs `releases/latest`). It also makes idle sleep safe: the daemon
sleep-guard holds a `SetThreadExecutionState` blocker while busy and
releases it when idle, and the lane sets the AC standby timeout
(`fleet_basalt_sleep_timeout_min`) so native idle sleep can proceed —
fleet-wake WoL covers the next request. Managing the model host itself is
not work allocation — RAM/VRAM stay dedicated to the inference engine. The
Linux/Bazzite branch of the lane is a documented gap pending the
Basalt→Bazzite migration.
The server's Basic password is derived from the docker secret
`~/docker/secrets/oc_basic_auth` (base64 of `opencode:<password>`); it is never
committed and never rotates. Host lists live in `dotfiles/zsh/env.zsh`.
Machine pairing (join strings, the Noise link, reset) is documented in
`docs/opencode-machines.md`.

Agent-asset propagation (verify per host after changes):
- `dotfiles/.config/opencode/{commands,skills,oh-my-opencode-slim,plugins}` are the single source. Linux fleet hosts get them as managed force-takeover symlinks (`managed_dotfile_links`) at install/`dotfilesup` time; Windows hosts get recursive COPIES via `wsl_outbound_opencode()` — its copy list now includes `plugins/` (auto-loaded; `basalt-busy-wait.js` lives there). New assets reach a Windows box only when its WSL distro re-runs that provisioning; if the distro is unreachable, hand-transfer from any fleet box is the stopgap. LLM hosts (`HOSTS_LLM`) are skipped by that provisioning — element-windows gets no config copies (its Windows node is Basalt-only, demoted 2026-12-18).
- The `ctx-doctor`/`ctx-stats`/`ctx-upgrade` skills are VENDORED from the context-mode npm package (`~/.cache/opencode/npm/context-mode@latest/*/node_modules/context-mode/skills/`) so they surface as slash suggestions — the plugin registers its tools in-memory only. Re-vendor when context-mode updates.
- The 38 openai/plugins skills (iOS/SwiftUI, macOS, web, Expo platform build/debug guidance) are VENDORED from github.com/openai/plugins — `dotfiles/scripts/vendor-openai-plugins.sh` + `.lock` (pinned SHA; skip list + sanitize ops; attribution; docs/openai-plugins.md). Re-pin deliberately (`--repin`) and review the diff — the script ABORTS on sanitize-anchor drift or a normalize structural surprise, and that abort is the review trigger. Propagation: the same skills/ symlink (Linux fleet hosts) + recursive copy (Windows hosts) as ctx-*; discovery keys on the skill DIR name (frontmatter `name` is a display label only).
- `dotfiles/.config/opencode/plugins/fleet-attrib.js` — model-host error attribution: labels Basalt (element-win-strata) OOM/busy/down failures with a `[model-host]` context directive + live /health enrichment (loaded/loading, queue waiting/refused); observe-only (never touches retry decisions), complements basalt-busy-wait (PAUSE cadence) + fleet-wake (wake/retry). Harness: `dotfiles/.config/opencode/tests/fleet-attrib.harness.test.mjs` (`node --test`, 29/29). Windows hosts get it via the existing `wsl_outbound_opencode()` plugins/ copy list.
- 2026-12-16: element-windows lacked the vendored ctx-* skills (its config copy predated vendoring and the element distro was unreachable for a re-run); hand-transferred meanwhile — motivates the verify-per-host rule.

## The SSH roster — q() / fzf

`dotfiles/ssh/config` is the **only** place fleet hosts are listed. `q()`
(`dotfiles/zsh/config.zsh`) parses `Host` blocks at runtime from
`~/.ssh/config` + `config.local`: **fleet blocks only** (a block pins an IP
`HostName` per the convention below — DNS-resolved service endpoints stay
out), one canonical (first) spelling per machine, config order (no sort — do
not re-sort); Pistachio is hoisted to first for every other box regardless of
roster order (owner rule — it is the wake-api/ansible anchor). The current
machine's **whole block** is hidden when ANY of its aliases matches
(case-insensitive, both directions, plus the hostname's first segment, so
`element` is hidden on `Element-Windows`) — its LAN-IP/service aliases go with
it. An unreachable pick is **woken first** (`wake <alias>`, wake-api on
Pistachio: probe-first + capped wait server-side) before ssh dials it.

**Adding a host to q() on every box = add a Host block to `dotfiles/ssh/config`,
commit, push.** Each box picks it up at its next shell start (lazy-pull prompt)
or `git -C ~/.scripts pull`. There is no second list — do not reintroduce a
static host array.

Entry conventions:

- Pin `HostName` (no DNS). Host matching is case-sensitive on the first pass,
  so list both the capitalised and lowercase forms for capitalised names
  (`Host Pistachio pistachio`).
- Every fleet box: `User <user>`, `IdentityFile ~/.ssh/id_ed25519_mesh`,
  `IdentitiesOnly yes` (one ed25519 mesh key per box — the fleet standard
  name, renamed IN PLACE from the legacy `id_ed25519` so key material — and
  every box's trust in it — is preserved; the mesh of pubkeys lives in
  `dotfiles/ssh/authorized_keys`).
- Use `HostKeyAlias <alias>` when the dial address is not the host's name
  (WSL portproxy, tunnels). Register the host key once per box:
  `<alias> <keytype base64>` in `~/.ssh/known_hosts`.
- A box that is unreachable ("no route" / refused) is likely asleep or sshd-down,
  not broken: `wake <host>` (wol.zsh) is a thin curl client of the wake-api
  container on Pistachio (192.168.0.2:8086) — the registry (MACs) lives in its
  gitignored ~/docker/.env there, and probe-first + capped wait (≤300s) happen
  server-side; `sleepy <host>` is its v4.1 sleep twin (POST /sleep/<alias>,
  ssh-executed, probe-inverted confirm). WSL distros are the exception — they
  idle-stop by design and WoL cannot reach them (see "WSL fleet boxes — SSH
  both ways").

## Work allocation

- Allocatable build/work machines: cashew, Pine, Pistachio — plus their
  container workers (`cashew-ctr`, `pine-ctr`, `pistachio-ctr`) as they come
  online. `pine-ctr` = the Apple container (owner-reported 2026-19).
- RAM relief: Pistachio's RAM guard kills lanes below ~2 GB raw free —
  heavy loops (gradle, emulator, large builds) offload to container
  workers on OTHER machines (`cashew-ctr`, `pine-ctr`); `pistachio-ctr`
  shares this host's RAM (isolation only, no relief). "As they come
  online" is literal: verify via the machine list before dispatch; wake
  the host first (`wake <alias>`, docs/wake.md). Status: cashew-ctr
  proven (docs/opencode-machines.md §cashew-ctr); pine-ctr VERIFIED
  2026-12-19 — Apple container 1.8.0 via brew on Pine (owner kept brew
  after the version-parity check vs the GitHub release), both workers
  online (docs/opencode-machines.md §pine-ctr).
- NEVER allocate work to `element-windows` (LLM host — Basalt only, HOSTS_LLM
  demotion) or `element` (WSL distro — RAM-for-Basalt lever, idle-stops by
  design). The prohibition covers EVERY device in HOSTS_LLM (owner 2026-20):
  all RAM/VRAM is dedicated to the inference engine. The llm group's Basalt
  provisioning lane (`roles/basalt`) manages the host ITSELF — script sync,
  config, power task, updates — and that is not work allocation.
- Machine-path tool calls (`<machine>:/path`, shell workdir) name paired
  machines; if a named roster host is offline → `wake <alias>` (wake-api on
  Pistachio, `docs/wake.md`) then retry — best effort, capped, honest.
- Machine shell jobs: never pass a NON-EXISTING machine path as the shell
  workdir — home-side bug (v2.5.1) drops the worker link ("Lost connection
  to <machine>", repro 5/5). Owner-approved pattern (2026-12-18): existing
  workdir + `mkdir -p` inside the command; file tools via machine paths are
  unaffected.
- element-win-strata (Basalt) failures are MODEL-HOST conditions — the
  fleet-attrib plugin labels them; don't debug local resources for them.

## WSL fleet boxes — SSH both ways

Rules; full mechanics + exact netsh/PowerShell commands in `docs/wsl-ssh.md`.

WSL distros **idle-stop by design**: ssh-refused on a distro alias is the
expected down-state. WoL cannot reach a distro (no MAC) and waking the Windows
host does not autostart it — start via `wsl.exe` from the Windows host
(`docs/wsl-ssh.md`, "Lifecycle: idle stop + wsl start").

There is **no Windows-side installer**: `fresh_install.sh` targets
`mac|ubuntu|wsl|bazzite` (Windows is not a family). The Windows host is
provisioned entirely *from the WSL distro* by `wsl_inbound_ssh()` (distro
inbound + Windows sshd) and `wsl_outbound_ssh()` (Windows `.ssh` + git), both
called from `app_ssh()` on the distro's install (`--profile dotfiles` is
enough). A box that never ran the distro's install — or whose `app_ssh()` was
skipped — leaves Windows unprovisioned; re-run the distro install (or
`dotfilesup`). `wsl_outbound_opencode()` (from `app_opencode_service()`) also
provisions the Windows host as its own opencode node — config + npm CLI + a
local `opencode serve` and the machines worker, kept up by ONE supervisor
chain: a Startup `.lnk` ("OpenCode Machine") -> hidden `.vbs` ->
`OpenCodeMachine.exe` running `opencode-machine.ps1` — EXCEPT on LLM hosts
(`HOSTS_LLM`: element-windows' Windows node is Basalt-only, never allocated
work, never re-provisioned) — see "OpenCode service + shared config".

- The WSL box's **networking mode** (`networkingMode` in `.wslconfig`, detected
  by comparing the distro's primary IP with the Windows host's LAN IP) decides
  the inbound shape: **mirrored** → the distro's sshd moves to
  `WSL_SSH_MIRRORED_PORT` (`2222`), Windows sshd serves `:22`, no portproxy
  (one IP, two nodes — `HostKeyAlias` disambiguates the host keys); **NAT** →
  the distro keeps `:22` and inbound goes through a netsh portproxy + firewall
  allow on `WSL_SSH_PROXY_PORT` (`2225`). A WSL box's roster entry therefore
  registers **two** host keys (distro + Windows) on one IP. Mode transitions
  self-heal: stale rules/drop-ins are removed and the entries rewritten.
- **The install path does all of it**: distro-side changes are local sudo; the
  Windows side raises at most one UAC prompt, only when the state differs (if
  declined it prints the manual commands and continues). It stages both nodes'
  Host entries (uncommitted) into `dotfiles/ssh/config` and prints a
  `known_hosts` line for each.
- **The Windows host is a fleet client AND target** (`wsl_outbound_ssh()`):
  its own ed25519 identity (one key per node — never share the distro's),
  pubkey in the fleet mesh + registered with GitHub (auth + signing), roster
  config + `config.local` + merged `known_hosts` in `C:\Users\<user>\.ssh`,
  mesh merged into its `authorized_keys`, and `.gitconfig` on the fleet signing
  convention — signed `git push` works from PowerShell, and every fleet box can
  log into it (`<machine name, lowercased>`) on `:22`.
- **Known limitation:** Windows cannot dial the *distro* at its own mirrored IP
  (hairpin — WSL routes only *external* traffic to the distro's listeners).
  Dial the distro from any other node.

**Wiring a new host into the fleet** — every node (normal LAN box, WSL
distro, or its Windows host) is first-class:

1. **Key** — one ed25519 MESH identity per node (`~/.ssh/id_ed25519_mesh`,
   comment `$USER@<node>`); `app_ssh()` renames the legacy `id_ed25519` in
   place when present, generates when absent, and never overwrites.
2. **Mesh** — the box's pubkey goes into `dotfiles/ssh/authorized_keys`:
   `app_ssh()` stages the box's own key when it is missing (known hosts only),
   and `wsl_outbound_ssh()` stages the Windows host's. Every box syncs the
   mesh append-only into `~/.ssh/authorized_keys` on the next install pass.
3. **GitHub** — register the box's GIT key (`id_ed25519_<site>_<account>`,
   NOT the mesh key — mesh keys are never registered): `gh ssh-key add
   <key.pub>` (auth) and `gh ssh-key add <key.pub> --type signing` (Verified
   commits). `app_ssh()` does this every pass on known hosts via
   `gh_register_key()`; extra accounts are registered AS that account
   (web UI or `gh auth login` as it), never via the main gh token. Commit
   email for extra accounts: the GitHub no-reply address (never a real one).
4. **Roster** — Host block in `dotfiles/ssh/config` (conventions above); WSL
   boxes get theirs staged by `wsl_inbound_ssh()`.
5. **known_hosts** — register the host key on each fleet box (the install
   prints the line, or `ssh-keyscan`). WSL boxes register **two** keys — the
   distro's and the Windows host's (two nodes, one IP).
6. **Commit + push.** Boxes converge at their next install pass / shell start.

**`Element-Bazzite` note:** a Bazzite box (`HOSTS_LINUX`) that may sit at the
same LAN IP as `element` (same NIC). Its roster entry (placeholder in
`dotfiles/ssh/config`) therefore pins the same HostName but carries its own
`HostKeyAlias` — the sshd host key is per install, so it is registered
separately. If it appears with a regenerated key, the install stages the mesh
line itself; finish the roster entry + host key and push.

## Git

- Key naming (one UNIQUE key per host, never shared): fleet MESH identity
  `~/.ssh/id_ed25519_mesh` (dials in/out across the fleet; never registered
  with GitHub); GIT identity `~/.ssh/id_ed25519_<site>_<account>`
  (clone/push + commit signing, `gpg.format=ssh`). Extra accounts get
  machine-local wiring only (`~/.ssh/config.local` alias +
  `~/.gitconfig-<account>` + includeIf for `~/projects/<Handle>/`) — never
  committed.
- Setup is ONE shared path: `fresh_install.sh --profile sshkeys` (menu
  "SSH keys") runs `app_ssh` (mesh) + `ssh_git_identity` (asks git site +
  account; interactive runs choose new-vs-existing key; non-interactive
  callers — other targets, `setup/ssh-account-key.sh <site> <account>
  [email]`, piped stdin, ASSUME_YES — never prompt). Commit email is a fleet
  fact only on known hosts (`FLEET_GIT_EMAIL`); unknown machines are asked —
  an identity is never assumed there.
- Each box verifies locally via its own `~/.ssh/allowed_signers`
  (`ssh_allowed_signers()`).
- Single branch `main`; boxes auto-converge via the lazy-pull prompt. Push
  from any box; others pick it up on next shell start.
- **Pushes are deliberate — never auto-push after a commit.** Wait for the
  owner's explicit confirmation before pushing. A push is the trigger for
  fleet convergence (post-push hook: WoL wake → ansible converge), and power
  state is a decision: WoL boots whichever OS the machine would pick (the
  Element-Windows hardware dual-boots the `element` WSL distro and
  Element-Bazzite; a WSL distro has no MAC and is only reachable after its
  Windows host is up). Commit locally; the owner says when the fleet
  converges.
- Multiple boxes push concurrently: if origin moved, `git fetch && git
  rebase origin/main`, resolve conflicts faithfully (keep both sides'
  intent), put new design work in a separate commit on top, then push.
- **GitHub key hygiene:** GitHub holds the fleet's GIT keys only (mesh keys
  are never registered). A git key on GitHub that matches no box's active
  `id_ed25519_<site>_<account>` is stale; delete it. Exception: manual
  device keys in the mesh (trailing comment `manual device, not a fleet
  node`, e.g. the iPhone) are never registered with GitHub and are exempt
  from staleness. `gh ssh-key list`
  shows both purposes in one table; to
  delete:
  - auth: `gh ssh-key delete -y <id>`
  - signing: `gh ssh-key delete` 404s on these — separate API collection:
    `curl -X DELETE -H "Authorization: token $(gh auth token)"
     https://api.github.com/user/ssh_signing_keys/<id>`
    (list: `GET /user/ssh_signing_keys`).

## DRY — single source per fact

Before adding a new list or config surface, grep the repo for an existing
source and **derive from it at runtime** instead of copying:

- fleet boxes to connect to → `dotfiles/ssh/config` (parsed by `q()`)
- "is this one of our machines" → `dotfiles/zsh/env.zsh` (`is_known_host`)
- fleet pubkey mesh → `dotfiles/ssh/authorized_keys`
- install constants (ports, IPs, versions) → `setup/lib.sh` section 1

If you find a third copy of any of these, delete the copy. Verify against the
real helpers (`line_present`, `is_known_host`, …) before trusting test mocks —
they exist and have their own semantics.

## Testing install-script changes — containers

Never validate an install change only on a live host. Run it in a container,
all affected targets, then clean up:

- **ubuntu / wsl targets**: latest Ubuntu LTS image (`ubuntu:26.04` as of
  2026-12). The script refuses root, so create a non-root user with
  NOPASSWD sudo (`useradd -m ci; echo 'ci ALL=(ALL) NOPASSWD:ALL' >
  /etc/sudoers.d/ci` — install `sudo` first if missing, `mkdir -p
  /etc/sudoers.d`). **Bind-mount safety (HEAL-20261219-m4k)**: mount the repo
  at a NEUTRAL path (`-v $HOME/.scripts:/work/repo:rw`) and symlink it into
  the home (`ln -s /work/repo /home/ci/.scripts`) — never mount host data
  under a home dir you then `chown -R`: the chown descends THROUGH the mount
  and re-owns the host tree to the container uid (2026-12-19: ci=1001
  collided with host user amp; repo + .git went to amp:amp, git died on
  dubious ownership until a staged sudo chown restored it). If a mount
  already created the parent root-owned, `chown ci:ci /home/ci` — NO `-R`
  across a mount. Set `TERM` (debconf falls back to Noninteractive
  otherwise). Run: `bash .scripts/setup/fresh_install.sh --profile <p> --yes`,
  tee to a log.
- **Root access when the agent user lacks the docker group** (or must fix
  host-side ownership): `(root) NOPASSWD: /tmp/opencode/root/*` — stage a
  script there (the dir is user-writable), run `sudo -n
  /tmp/opencode/root/<script>.sh [args…]`, remove it after use. Never widen
  the sudoers rule itself.
- **Bazzite target**: run the real image, not a simulation —
  `docker run -d --privileged --security-opt seccomp=unconfined
  --cap-add SYS_ADMIN -v $HOME/.scripts:/home/<user>/.scripts
  ghcr.io/margeyshah/bazzite-gnome:latest /usr/lib/systemd/systemd`, wait for
  systemd, then `docker exec` the install as the image's user. A fresh run
  (`--profile dotfiles`) must do the host work AND provision the nested
  Distrobox: `bazzite_core` (podman-docker check, host zsh, flameshot portal,
  `create_container` from `setup/bazzite/distrobox.ini` → Ubuntu distrobox
  sharing $HOME) then `provision_container()` re-runs the script inside it.
  After that, re-run the install **inside the distrobox** (`distrobox enter
  bazzite-ubuntu -- bash ~/.scripts/fresh_install.sh --profile dotfiles --yes`)
  — it must be idempotent: `create_container` is guarded by `distrobox list`,
  in-box detection is `is_distrobox` (distrobox exports `CONTAINER_ID`), and
  GUI_APPS are skipped in-box. If the image won't boot systemd in a container,
  fall back to the Ubuntu LTS container with `CONTAINER_ID` set (simulates the
  in-box run) and say so in the report.
- **Design decision (do not "fix")**: the bare-metal Bazzite host login shell
  stays **bash**. `install_host_zsh` installs the Homebrew zsh but must not
  change the login shell — the homebrew zsh lives under `$HOME/linuxbrew`, and
  non-interactive ssh sessions exec the login shell in a minimal environment
  where that home-path zsh (and its dotfiles/PATH) is unusable, which breaks
  ssh exec/sftp. zsh is reached through the Distrobox toolchain (its distro
  zsh, per `distrobox.ini`).
- **Test all affected targets**: every profile (`server|desktop|disney|
  dotfiles`) × family the change touches. A new function must degrade to a
  clean no-op where it doesn't apply (see `wsl_inbound_ssh`'s
  `OS == wsl` + `is_known_host` gates).
- **Idempotency**: run the install **twice** in the same container; the second
  run must be clean (no duplicates, no breakage, no new prompts).
- **Prereq discipline**: the `dotfiles` profile must be self-contained —
  `dotfile_setup` runs `install_deps` first. If a new dotfile config needs a
  binary (git for the lazy-pull block, fzf + ssh for `q()`, awk for roster
  parsing), the package must be in `install_deps` / an `app_*`. A fresh-user
  container run is the check — don't rely on tools the live host happens to
  have.
- **Not containerizable**: mac — review those changes and verify on the real
  machine.

### Container cleanup afterwards (no wasted disk)

Tear down every test artifact when done:

```sh
docker rm -f <test-container>
docker rmi <test-image>          # e.g. ubuntu:26.04 if only pulled for the test
docker volume prune -f           # only if no live workloads use volumes
docker system df                 # before/after: confirm nothing was left
```

`podman` / `nerdctl` (containerd) are equivalent (`podman rm -f`,
`podman image prune`). The bulk aliases `dstop && drm && ddelimages`
(`dotfiles/zsh/aliases.zsh`) nuke *everything* — only on boxes with no live
containers/images (element runs workloads; don't).

## Repository Map

Codemaps are NOT tracked here (owner decision 2026-12-14 — the codemap-skill
output stays untracked; the committed set was removed from history).
Navigate via this AGENTS.md and the tree itself.
