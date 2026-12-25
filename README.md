# Scripts

Various scripts to automate tasks, simplify repetitive configuration, etc.

Please make sure to clone this project as `~/.scripts` — the setup scripts
resolve their own files from `$HOME/.scripts`:

```
git clone https://github.com/MargeyShah/dotfiles.git ~/.scripts
cd ~/.scripts/setup
./fresh_install.sh   # 1 server, 2 Unix PC (Linux desktop), 3 disney (Mac work), 4 dotfiles only
```

`fresh_install.sh` is the **single entrypoint for every host**. It detects the OS
family (`mac`, `wsl`, `ubuntu`, `bazzite`) and runs the matching flow; there is
no separate Bazzite script. Option 4 (`--profile dotfiles`) installs the shared
dependency set and symlinks the dotfiles, without the desktop/server extras.

Windows is not a family: a WSL box's Windows host is provisioned **from the
distro** (see "SSH & commit signing"). Re-converge an existing box (ff-pull,
symlinks, new deps, nvim, signing) with `./fresh_install.sh --update` — also
exposed as the `dotfilesup` command.

`nvimup` will update nvim configs from the https://github.com/joermo/dotfiles remote

## Prompt

`starship` uses the managed `dotfiles/.config/starship.toml` (symlinked to
`~/.config/starship.toml`). It only overrides one thing: the `container` module
— the `⬢ [name]` badge shown inside a Distrobox, which is **red** by default —
is recoloured **green**. Everything else (the `<user> in <host> in <dir>`
layout) stays at starship's defaults.

## Host-gated config

`dotfiles/zsh/env.zsh` holds the hostname lists (`HOSTS_WSL`, `HOSTS_LINUX`,
`HOSTS_MAC`, plus role/HW lists `HOSTS_SERVER`, `HOSTS_PISTACHIO`,
`HOSTS_WORK_MAC`) and the `is_env` / `is_linux_desktop` / `is_server` /
`is_pistachio` / `is_work_mac` helpers. Per-host settings are gated on those
lists rather than on the physical OS, e.g. the LM Studio `lms` PATH entry in
`dotfiles/zsh/init_apps.zsh` only applies on `HOSTS_LINUX` hosts.

### Server host config (`install_server`)

A fresh server needs host system config that is not dotfiles, or it will not
come up correctly. The installer lays it down from the repo:

- `nfs-common` (apt) must exist **before** the NFS mounts can be mounted.
- `setup/etc/fstab` (the NFS exports) is synced; deprecated `/disks/pistachio/*`
  lines are pruned automatically.
- `setup/systemd/docker.service.d/override.conf` makes `docker.service` require
  the NFS mount units (`mnt-cloud.mount`, `mnt-win\x2dbackups.mount`,
  `mnt-strm.mount`) so Docker never starts before the shares are mounted.
- `setup/systemd/HOMEASSISTANTVM.service` autostarts the Home Assistant VM.
- `setup/apparmor/fusermount3` (→ `/etc/apparmor.d/local/fusermount3`) lets
  containers FUSE-mount under `/data`; the stock `fusermount3` profile only
  allows `$HOME`, `/mnt`, `/media`, `/tmp`, `/run/user`.
- `setup/systemd/disable-nic-offload-eno1.service` is installed on pistachio
  only (`is_pistachio`) — its Intel NIC needs offload disabled.
- `busybox-static` provides the static shell that holyarr's distroless image
  needs for its mount-sentinel healthcheck (mounted at `/usr/local/bin/busybox`).

Install order (`install_server`): `nfs-common` + fstab (via `cron`) →
`system_host_config` (units + AppArmor + `mount -a`) → `docker`.

The zsh snippets are loaded in order by `.zshrc`:
`env.zsh` (host identity) → `init_apps.zsh` (PATH/app runtime) →
`aliases.zsh` (aliases + keybindings) → `config.zsh` (interactive helpers such
as `box`, `q`) → `server.zsh` (`is_server`-gated docker-compose helpers) →
`wsl.zsh` (WSL-only) → `wol.zsh` (wake() WoL helper).

### OpenCode background service + machines mesh

Every fleet (`is_known_host`) host except the LLM-tier hosts below the
8192 MB raw-free RAM floor (`HOSTS_LLM_PRIMARY`/`HOSTS_LLM_BACKUP` in
`env.zsh` — owner rule 2026-12-23: below the floor no work allocation and
machine services are stopped; at/above the floor they provision like any
other box. Tier 2 = backup/on-demand alternatives that can run an LLM AND
do work at once — their machine server is ALWAYS configured, so work can
always be processed)
runs `opencode serve --service` plus a headless **machines
worker** that dials the home so the host shows `online`: systemd `--user`
units with `enable-linger` on Linux/WSL, launchd agents on macOS (worker Macs
sleep — WoL wake on demand, no caffeinate wrap), and — on the Windows host,
provisioned from the WSL distro — hidden `.vbs` loops behind Startup `.lnk`s.
Distrobox gets only the config (it shares `$HOME`). `serve --service` reads
`~/.config/opencode/service.json` (bind `0.0.0.0` on `OPENCODE_PORT` 4096,
Windows node 4097; the **server's** password derives from the docker secret
`~/docker/secrets/oc_basic_auth` and never rotates; a peer keeps its own), and
`~/.config/opencode/serve.env` adds the machines flag + server password.

The shared (non-secret) `opencode.json` (`dotfiles/.config/opencode/`) is
symlinked on every fleet host except the server, which is authoritative and
keeps its own. Existing boxes are **force-taken-over** on install/converge
(real file backed up to `~/install/backup`, then replaced; a stale local
`commands/`/`skills/`/`plugins/` set is backed up and cleared too).

Per-OS service shapes, pairing (join strings, Noise link, reset), the worker
daemon and Basalt provider auth: `docs/opencode-machines.md`. Agent rules:
`AGENTS.md` ("OpenCode service + shared config").

Basalt (the self-hosted LLM server) on element-windows is managed by
`setup/basalt/basalt.ps1` — a single script (install/update/configure/
restart/daemon/status; plus the elevated `power`/`power-tasks` modes for the
GPU cap — `power-tasks` registers the merged `basalt-power` task once,
elevated); Windows-only, not part of the install paths.

## Bazzite

Image-based (rpm-ostree) — the host is never apt-managed. The same
`fresh_install.sh` handles it: per-user host work (zsh via Homebrew as the
login shell, Flameshot portal permission, `podman-docker` check), then an
Ubuntu **Distrobox** provisioned by re-running the script inside it with the
chosen profile (GUI apps are baked into the custom image; the box gets the apt
CLI toolchain + dotfiles). Gaming extras (EmuDeck, Decky Loader + ~14 plugins)
and system extras (WoL, Virtualization, LM Studio, ...) install automatically
(`--no-gaming` / `--no-extras` to skip). Terminals are not modified: the host
login shell stays **bash** (homebrew zsh would break non-interactive ssh);
zsh → zellij → Distrobox panes is one step away, plus `box`/`distrobox enter`. KDE/Plasma
looks can be exported as code via `setup/bazzite/kde-config-export.sh`.

Full reference (image variants, bootstrap steps, terminal flow, extras lists,
Hanabi): `docs/bazzite.md`.

## EmuDeck cross-device saves

EmuDeck save data is shared between Windows and Linux over a NAS-backed
`Emulation` root: every emulator's saves physically live under
`<Emulation>/saves/<emu>` on the same share, and shared game installs (RPCS3
`dev_hdd0`, Vita3K `ux0/app`) live under `<Emulation>/storage/<emu>` so games
are installed once. A Linux engine (`setup/emudeck/emudeck-crossdevice-saves.sh`,
data-driven via `setup/emudeck/emulators.conf`) enforces the layout after every
EmuDeck Setup; Windows gets a launcher/settings fix and a verification checker.
Start at the entry point — `setup/emudeck/README.md` — which asks which machine
you are starting from (Windows or Linux) and explains the filesystem
expectations (NFS on Linux, SMB on Windows):

- `setup/emudeck/README.md` — entry point / start here
- `setup/emudeck/emudeck-linux.md` — Linux engine, `emulators.conf` format, migration
- `setup/emudeck/emudeck-windows.md` — Windows fix, verification checklist, round-trip test

`setup/lib.sh`'s `emudeck_crossdevice_saves()` runs after EmuDeck is installed
and symlinks the engine + `emulators.conf` into
`~/.config/EmuDeck/custom_scripts/`, so every EmuDeck Setup re-applies the
current layout.

## SSH & commit signing

Two identities per box — one UNIQUE key per host, never shared:

- **Fleet mesh** `~/.ssh/id_ed25519_mesh` — dials in/out across the fleet.
  The legacy generic `id_ed25519` is renamed IN PLACE (key material
  preserved, so mesh trust never changes). `app_ssh` runs on every profile:
  it syncs the `dotfiles/ssh/authorized_keys` mesh and stages a new box's
  pubkey for commit + push (known hosts only).
- **Git** `~/.ssh/id_ed25519_<site>_<account>` — clone/push + commit
  signing. `fresh_install.sh --profile sshkeys` (menu: "SSH keys") runs the
  shared `ssh_git_identity`: it asks the git site + account; INTERACTIVE
  runs choose between creating a new key and wiring an EXISTING one (keys
  you made by hand); every non-interactive caller — other targets,
  `setup/ssh-account-key.sh <site> <account> [email]`, piped stdin,
  ASSUME_YES — never prompts. An explicit GPG setup (`gpg.format=openpgp`)
  is left completely untouched; `user.name` is never set.

Commit signing (`gpg.format=ssh`, `user.signingkey`, `commit.gpgsign=true`,
local verification via `~/.ssh/allowed_signers`) is wired through
`ssh_configure_signing`. The commit email is a fleet fact only on OUR
machines (`FLEET_GIT_EMAIL` — the GitHub NO-REPLY address, id+login form:
the real address never enters public commit history, and GitHub still
attributes + verifies it to the account once the signing key is
registered); unknown machines are asked — an identity is never assumed
there.

For GitHub to show a commit as *Verified*, the key must be registered as an
SSH **signing** key (`gh ssh-key add <key.pub> --type signing`, needs the
`admin:ssh_signing_key` scope) and the committer email verified on the
account. On our own machines (hostnames in `dotfiles/zsh/env.zsh`) every
pass registers the git key (auth + signing) via `gh_register_key`; `gh` is
never auto-authenticated — if it is not logged in, the push is skipped with
a note. Copying a fresh mesh key to pistachio is likewise fleet-only.

Extra GitHub accounts are machine-local only (`~/.ssh/config.local` alias
with `IdentitiesOnly yes` + `~/.gitconfig-<account>` + includeIf for
`~/projects/<Handle>/`); registration must happen AS that account (web UI
or `gh auth login` as it) — never via the main gh token, never committed.

The fleet SSH roster (`q()`/fzf), the WSL/Windows bidirectional SSH mechanics,
and commit-signing conventions: `AGENTS.md` ("The SSH roster", "WSL fleet
boxes", "Git") + `docs/wsl-ssh.md` + the `fleet-crypto` skill.

