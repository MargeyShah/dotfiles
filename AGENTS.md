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
  - `.config/opencode/{commands,skills}/` + `.config/opencode/oh-my-opencode-slim/`
    — the top-level agent-pattern assets (owner decision 2026-12-11: the
    pattern lives top level, dir-level `.opencode` configs are cleaned up):
    global command shims (impeccable + the caveman family), user skills
    (impeccable — engine binaries bootstrap per-host via the `~/.impeccable`
    cache —, gha-ci, the caveman family), and the slim designer append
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

## OpenCode service + shared config

`app_opencode_service()` (`setup/lib.sh`) installs the fleet's opencode
background service — **fleet hosts only** (`is_known_host`) — systemd `--user`
on Linux/WSL, a launchd agent on macOS, and (from the WSL distro) hidden `.vbs`
Startup launchers on the Windows host — plus the machines worker daemon that
makes a paired peer `online`. Every fleet host runs its own managed server:
`opencode serve --service` reads `~/.config/opencode/service.json` (hostname
`0.0.0.0`, `OPENCODE_PORT`; the Windows node `OPENCODE_WIN_PORT`) so the host can
be added under Settings > Servers — the server's password from the docker
secret, a peer's kept/generated. The shared non-secret config
`dotfiles/.config/opencode/opencode.json` is symlinked on every fleet host
except the server (the server is authoritative and keeps its own config; a
non-fleet device is never touched).
The server's Basic password is derived from the docker secret
`~/docker/secrets/oc_basic_auth` (base64 of `opencode:<password>`); it is never
committed and never rotates. Host lists live in `dotfiles/zsh/env.zsh`.
Machine pairing (join strings, the Noise link, reset) is documented in
`docs/opencode-machines.md`.

## The SSH roster — q() / fzf

`dotfiles/ssh/config` is the **only** place fleet hosts are listed. `q()`
(`dotfiles/zsh/config.zsh`) parses `Host` aliases at runtime from
`~/.ssh/config` + `config.local`, resolves each entry's user with `ssh -G`,
and filters the current machine (case-insensitive, including the hostname's
first segment, so `element` is hidden on `Element-Windows`). The picker keeps
the config's order (no sort), so the first `Host` block — Pistachio — lists
first; do not re-sort.

**Adding a host to q() on every box = add a Host block to `dotfiles/ssh/config`,
commit, push.** Each box picks it up at its next shell start (lazy-pull prompt)
or `git -C ~/.scripts pull`. There is no second list — do not reintroduce a
static host array.

Entry conventions:

- Pin `HostName` (no DNS). Host matching is case-sensitive on the first pass,
  so list both the capitalised and lowercase forms for capitalised names
  (`Host Pistachio pistachio`).
- Every fleet box: `User <user>`, `IdentityFile ~/.ssh/id_ed25519`,
  `IdentitiesOnly yes` (one ed25519 key per box; the mesh of pubkeys lives in
  `dotfiles/ssh/authorized_keys`).
- Use `HostKeyAlias <alias>` when the dial address is not the host's name
  (WSL portproxy, tunnels). Register the host key once per box:
  `<alias> <keytype base64>` in `~/.ssh/known_hosts`.

## WSL fleet boxes — SSH both ways

There is **no Windows-side installer**: `fresh_install.sh` targets
`mac|ubuntu|wsl|bazzite` (Windows is not a family). The Windows host is
provisioned entirely *from the WSL distro* by `wsl_inbound_ssh()` (distro
inbound + Windows sshd) and `wsl_outbound_ssh()` (Windows `.ssh` + git), both
called from `app_ssh()` on the distro's install (`--profile dotfiles` is
enough). A box that never ran the distro's install — or whose `app_ssh()` was
skipped — leaves Windows unprovisioned; re-run the distro install (or
`dotfilesup`). `wsl_outbound_opencode()` (from `app_opencode_service()`) also
provisions the Windows host as its own opencode node — config + npm CLI + a
local `opencode serve` and the machines worker, each launched by a hidden `.vbs`
loop via a Startup `.lnk` — see "OpenCode service + shared config".

The WSL box's networking mode decides the inbound shape (`networkingMode` in
`.wslconfig` on the Windows host; the install detects it by comparing the
distro's primary IP with the Windows host's LAN IP):

- **mirrored** — the distro sits directly on the LAN at the Windows host's own
  IP, so the two nodes share the IP and cannot share a port: the distro's sshd
  is moved to `WSL_SSH_MIRRORED_PORT` (`2222`) and the Windows host's own
  sshd serves `:22`. The distro's Host entry dials `<IP>` with `Port 2222` +
  `HostKeyAlias <alias>`; the Windows host gets its own entry on the default
  `:22` with `HostKeyAlias <machine name, lowercased>` (the alias disambiguates
  the two nodes' distinct sshd host keys on one IP). **No portproxy rules are
  needed** (a netsh portproxy can only reach the Windows stack, never the
  distro), and any stale NAT-era rules are removed.
- **NAT** — the distro sits behind the Windows host and keeps listening on
  `:22`; inbound goes through a netsh portproxy + firewall allow on the
  Windows host:

      netsh interface portproxy add v4tov4 listenaddress=0.0.0.0 listenport=2225 \
          connectaddress=<distro IP> connectport=22
      powershell: New-NetFirewallRule -DisplayName 'WSL ssh inbound <alias>' \
          -Direction Inbound -Protocol TCP -LocalPort 2225 -Action Allow

  `2225` is the fleet convention (`WSL_SSH_PROXY_PORT`); the Host entry dials
  the Windows host's LAN IP with `Port 2225` + `HostKeyAlias <alias>`. The
  Windows host's sshd also serves its own `:22` entry. The WSL NAT IP is
  stable across restarts on WSL 3.x.

- **The install path does all of this**: `wsl_inbound_ssh()` (`setup/lib.sh`,
  called from `app_ssh()`) runs on fleet WSL hosts (`is_known_host`). The
  distro-side port change (sshd drop-in, plus an `ssh.socket` override when
  the box uses socket-activated SSH) is local sudo only. The Windows side —
  portproxy/firewall rules, the sshd service (Automatic + running), and
  removal of the stock `Match Group administrators` block from
  `C:\ProgramData\ssh\sshd_config` — raises at most one UAC prompt, only when
  the state differs; if declined it prints the manual commands and continues.
  Why the Match block: for local administrators it silently redirects key
  lookup to `C:\ProgramData\ssh\administrators_authorized_keys`, which no
  fleet sync writes — admin users get a password prompt instead of key login.
  It stages both nodes' Host entries (uncommitted) into `dotfiles/ssh/config`
  and prints a `known_hosts` registration line for each: the distro's key is
  keyscanned from inside, but the Windows host's key is copied out by the
  elevated step (`C:\ProgramData\ssh\ssh_host_ed25519_key.pub` → user
  profile) because the distro cannot reach the Windows stack (hairpin).
  Mode transitions (NAT↔mirrored) self-heal: stale rules/drop-ins are removed
  and the entries are rewritten.
- **The Windows host is a fleet client AND target** (`wsl_outbound_ssh()`):
  it gets its own ed25519 identity (one key per node — the distro's key is
  not shared), its pubkey staged into the fleet mesh, that key registered
  with GitHub (auth + signing), the roster config + `config.local` + merged
  `known_hosts` copied to `C:\Users\<user>\.ssh`, the fleet mesh merged into
  its `authorized_keys`, and its Windows `.gitconfig` set to the fleet
  signing convention (`gpg.format=ssh`, `user.signingkey`, `commit.gpgsign`,
  `gpg.ssh.allowedSignersFile` + `allowed_signers`) — so `git push` and
  signed commits work from PowerShell, and every fleet box can log into the
  Windows host (`<machine name, lowercased>`) on `:22`. Known limitation: the Windows
  host cannot dial the *distro* at its own mirrored IP (`ssh element` from
  Windows times out — hairpin; WSL routes only *external* traffic to the
  distro's listeners). Dial the distro from any other node.

**Wiring a new host into the fleet** — every node (normal LAN box, WSL
distro, or its Windows host) is first-class:

1. **Key** — one ed25519 identity per node (`~/.ssh/id_ed25519`, comment
   `margey@<node>`); `app_ssh()` generates it when absent, reuses it when
   present.
2. **Mesh** — the box's pubkey goes into `dotfiles/ssh/authorized_keys`:
   `app_ssh()` stages the box's own key when it is missing (known hosts only),
   and `wsl_outbound_ssh()` stages the Windows host's. Every box syncs the
   mesh append-only into `~/.ssh/authorized_keys` on the next install pass.
3. **GitHub** — register the pubkey: `gh ssh-key add <key.pub>` (auth) and
   `gh ssh-key add <key.pub> --type signing` (Verified commits). `app_ssh()`
   does the signing part every pass on known hosts and the auth part at key
   generation.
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

- Per-box ed25519 signing keys (`gpg.format=ssh`); each box verifies locally
  via its own `~/.ssh/allowed_signers` (`ssh_allowed_signers()`).
- Single branch `main`; boxes auto-converge via the lazy-pull prompt. Push
  from any box; others pick it up on next shell start.
- Multiple boxes push concurrently: if origin moved, `git fetch && git
  rebase origin/main`, resolve conflicts faithfully (keep both sides'
  intent), put new design work in a separate commit on top, then push.
- **GitHub key hygiene:** GitHub mirrors the fleet mesh — a key that is in
  neither `dotfiles/ssh/authorized_keys` nor the box's own active key is
  stale; delete it. Exception: manual device keys in the mesh (trailing
  comment `manual device, not a fleet node`, e.g. the iPhone) are never
  registered with GitHub and are exempt from staleness. `gh ssh-key list`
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
  /etc/sudoers.d`). Mount the repo rw at the user's `~/.scripts`. Two gotchas:
  the bind mount auto-creates the parent dir root-owned → `chown` `/home/ci`
  before running; set `TERM` (debconf falls back to Noninteractive otherwise).
  Run: `bash .scripts/setup/fresh_install.sh --profile <p> --yes`, tee to a log.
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
