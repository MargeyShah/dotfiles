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
`wsl.zsh` (WSL-only).

### OpenCode background service + machines mesh

Every fleet (`is_known_host`) Linux/WSL/macOS host (not just the server) runs
`opencode serve --service` as a kept-alive background service — the CLI's managed
server — plus a headless **machines worker** daemon that dials the home so the
host shows `online` in the mesh:

- **Linux/WSL** — `setup/systemd/user/opencode-serve.service` +
  `opencode-machine-worker.service`, installed by `app_opencode_service()` to
  `~/.config/systemd/user/` and enabled, with `enable-linger` so they survive
  logout.
- **macOS** — the matching `setup/launchd/*.plist` agents (`KeepAlive`, the
  server wrapped in `caffeinate -s`), plus `pmset -c displaysleep 1 disablesleep 1`
  so the lid can stay closed on AC.
- **Distrobox** — no user systemd, so only the config is written; a paired box
  auto-connects when opencode runs there (a Distrobox shares `$HOME`).
- **Windows (Element)** — provisioned from the WSL distro
  (`wsl_outbound_opencode`): the shared config is copied to
  `%USERPROFILE%\.config\opencode`, the CLI is kept current via npm, and two
  hidden `.vbs` loops (its own `serve --service` + the machines worker) are
  launched at logon by Startup `.lnk`s whose target is the `.vbs` (so Task
  Manager > Startup apps shows the name, not `wscript.exe`).
  `wsl_ensure_host_loopback` also sets `[experimental] hostAddressLoopback=true`
  in `.wslconfig` so the Windows host can reach the distro's server at the shared
  LAN IP (mirrored-networking hairpin).

`serve --service` reads `~/.config/opencode/service.json`, written by
`ensure_opencode_service_json` on every fleet host: bind `0.0.0.0` on
`OPENCODE_PORT` (`4096`; the Windows node `OPENCODE_WIN_PORT` `4097`) so the host
can be added under the app's Settings > Servers, with the CORS origins in
`OPENCODE_CORS_ORIGINS`. The **server's** password is the authority — derived from
the docker repo secret `~/docker/secrets/oc_basic_auth` (base64 of
`opencode:<password>`) so it never rotates and always matches Traefik's prefilled
Basic header (the secret ships with `~/docker`); a peer keeps its own
(kept/generated). `~/.config/opencode/serve.env` (installer-managed) adds the
`machines` flag and, on the server, `OPENCODE_SERVER_PASSWORD`.

The shared (non-secret) `opencode.json` — `dotfiles/.config/opencode/opencode.json`
— is symlinked on every fleet host (`is_known_host`) except the server; a device
that is not ours is never touched. The server is authoritative and keeps its own
caveman-rich config. On an existing fleet box the install **force-takes-over** a
local `opencode.json` (backup in `~/install/backup`, then replace — no prompt)
and clears a stale local `commands/`/`skills/`/`plugins/` set (also backed up), so
the shared mesh config wins; run the dotfiles profile or `dotfilesup`. All
opencode setup except the generic CLI binary is gated by `is_known_host`. Pairing
(join strings, the Noise link, reset) is in `docs/opencode-machines.md`.

## Bazzite

Bazzite is image-based (rpm-ostree), so the host is never apt-managed. The same
`fresh_install.sh` handles it: on Bazzite it does the per-user host work, creates
an Ubuntu Distrobox, and runs itself **inside** that container with the chosen
profile. Steps:

1. **Custom image** — `github.com/MargeyShah/bazzite` builds flatpak-first
   Bazzite images (gnome / gnome-nvidia / gnome-nvidia-open / deck-gnome /
   deck-nvidia-gnome / **deck-nvidia — KDE Plasma**). Rebase once (see that
   repo's README), keeping upstream Bazzite updates.
2. **Bootstrap** — on the host, run:

   ```
   ~/.scripts/setup/fresh_install.sh
   ```

   The menu shows two Bazzite options:

   - **Unix PC (desktop)** — host extras (AppImages, gaming/Decky, system extras)
     plus the container provisioned with `--profile desktop`.
   - **dotfiles only** — host core work plus the container provisioned with
     `--profile dotfiles`.

   Either way the host work is: verify `podman-docker`, install **zsh** via
   Homebrew and set it as the login shell (`usermod -s`; there is no `chsh`), and
   grant **Flameshot** the screenshot portal permission (per-user, so it cannot
   be baked into the image).

   The **GUI apps are baked into the image** (`default-flatpaks` in the
   MargeyShah/bazzite recipes: Element, VS Code, Signal, Plexamp, Hidamari,
   osu!, Ludusavi, Heroic, Gear Lever, Flameshot, OBS Studio, GPU Screen
   Recorder, Proton Plus, Sunshine, Prism Launcher, Cemu, RPCS3, Dolphin,
   XIVLauncher), so the bootstrap does not re-install them. The Unix PC tier
   additionally:

   - installs **Helium**, **Sidra**, **Ghostty** and **Vesktop** as AppImages in
     `~/AppImages` via Gear Lever (none has a suitable Flathub package; Gear
     Lever is the recommended way to manage AppImages). Download and integration
     are checked independently, so a re-run only does the missing step,
   - creates the **Ubuntu Distrobox** and provisions it by re-running
     `setup/fresh_install.sh --profile desktop` inside it — the same script and
     app list as any other host, no Bazzite-specific copy. Inside the box the
     host-only GUI apps (`element`, `vscode`; see `GUI_APPS` in `lib.sh`) are
     skipped, so the container gets the apt **CLI toolchain** (`rsync`,
     `neofetch`, adb, kubectl, ...) without duplicating the image's Flatpaks. As
     a Distrobox shares `$HOME`, that also symlinks the dotfiles for the host.

   The dotfiles-only tier provisions the same container with `--profile
   dotfiles` instead (toolchain + dotfiles, no host extras).

   `podman-docker` (baked into the image) provides the `docker` CLI against
   Podman; there is no Docker daemon.

   **Terminals are not modified by the bootstrap.** No Ptyxis profile is written
   and no shell rc file is touched. Enter the toolchain on demand with
   `distrobox enter bazzite-ubuntu`, or run `box` (an fzf picker of every
   Distrobox; it enters straight away when only one exists).

   **Terminal flow:** a new window opens a **host zsh** — the default login
   shell (**Homebrew zsh**, set by `install_host_zsh`; Ptyxis is not touched,
   no profile is written). That host shell auto-starts **zellij**, and zellij's
   `default_shell` is `dotfiles/.config/zellij/box-shell`, so **every pane runs
   inside `bazzite-ubuntu`**. `distrobox enter` runs as a child of that wrapper
   (no `exec`), so `exit` in the box falls back to a **host zsh in the same
   pane**; `exit` again closes the pane. `box` is still there for ad-hoc use.

   zellij never runs inside the container: `is_server()` in `env.zsh` returns
   true when `$CONTAINER_ID` is set (which needs no distrobox binary, so it is
   safe on hosts without it). The zellij config is only symlinked on **Linux
   desktop** hosts (not servers, not mac) by `dotfile_config`.

   **GNOME Shell extensions** are installed *and* default-enabled by the image
   (the `gnome-extensions` + `gschema-overrides` modules), so the bootstrap does
   not touch them. The **Element keyring override** and the **window-manager
   defaults** are baked in the same way (`files` + `gschema-overrides`).

   The script is intentionally a thin harness: everything declarative lives in
   the image; it only does per-user/post-install work and the container.

   Gaming extras are installed automatically (every target host is a gaming
   host; skip with `--no-gaming`): **EmuDeck** (`ujust get-emudeck install`),
   **Decky Loader** (`ujust setup-decky install`), **Bazzite Buddy**
   (`ujust get-decky-bazzite-buddy install`), and these **Decky plugins** from
   the Decky store: CSS Loader, SteamGridDB, ProtonDB Badges, HLTB for Deck,
   TabMaster, PlayCount, IsThereAnyDeal for Deck, Decky LSFG-VK, AutoFlatpaks,
   Decky Terminal, Audio Loader, Game Theme Music, Quick Launch, Volume Mixer,
   EmuDecky, and MusicControl.

   **System extras** are also installed automatically (skip with `--no-extras`):
   Wake-on-LAN (`ujust wol enable`), Boot-to-Windows from Steam, Virtualization
   (`ujust setup-virtualization virt-on`), input group
   (`ujust add-user-to-input-group add`), and LM Studio + VSCodium (Homebrew
   casks from `ublue-os/tap`). Proton Plus, Sunshine and CoolerControl are baked
   into the image instead — CoolerControl is an rpm-ostree layer, so **reboot
   once after rebasing** to activate it. Android Platform Tools (adb/fastboot)
   are part of the regular dotfiles dependency set and so are installed inside
   the Distrobox.

   **KDE/Plasma theme & panel as code.** The `bazzite-deck-nvidia` image is the
   KDE/Plasma variant. To turn a Plasma look that only exists on a live device
   into repeatable code, run `setup/bazzite/kde-config-export.sh` on it — it
   copies the panel layout, color scheme, window decorations and look-and-feel
   into `dotfiles/kde/` for committing (see `dotfiles/kde/README.md`).

   **Hanabi** (the GNOME Shell live-wallpaper extension used with Hidamari) is
   not on Flathub or extensions.gnome.org, so it is not installed automatically.
   To add it manually, clone [jeffshee/gnome-ext-hanabi](https://github.com/jeffshee/gnome-ext-hanabi)
   (use the `javascript` branch for GNOME 45–50, `main` for GNOME 50+), then run
   `make install` and enable it in the Extensions app.

`setup/lib.sh` holds everything shared: constants, OS/identity detection, the
idempotency checks, the app framework, profiles, the dotfiles routines, the
Bazzite host steps, and the menu. `fresh_install.sh` is just arguments, guards,
and the `FAMILY` dispatch. The idempotency checks (`appimage_downloaded`,
`appimage_integrated`, `ujust_installed`, `decky_plugin_installed`) let a re-run
skip work that is already done — `appimage_integrated` asks Gear Lever itself
(`--list-installed --json`) rather than guessing from filenames.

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

Every install runs `app_ssh`. It reuses an existing SSH identity — `id_ed25519`,
else `id_rsa`/`id_ecdsa`, else any other `~/.ssh/id_*` key, else any key with a
matching `.pub` — and only generates `~/.ssh/id_ed25519` when **no** key exists
(it never overwrites or duplicates a key you already have). If SSH signing is
already configured (`user.signingkey` pointing at a key that exists), it keeps
using that key so the signing identity never changes silently. It then configures
git to **sign commits with SSH** (`gpg.format=ssh`, `user.signingkey`,
`commit.gpgsign=true`, and `user.email` pinned to the GitHub-mapped
`margeyshah@live.com`) and writes `~/.ssh/allowed_signers` (setting
`gpg.ssh.allowedSignersFile`) so signatures verify locally too. An explicit GPG
setup (`gpg.format=openpgp`) is left completely untouched.

For GitHub to show a commit as *Verified*, two further things must hold: the
signing key must be registered on GitHub as an SSH **signing** key
(`gh ssh-key add <key.pub> --type signing`; needs the `admin:ssh_signing_key`
scope), and the committer email must be a verified address on the account. On our
listed hosts the script registers the chosen signing key on every pass (an
auth-only key silently leaves commits unverified); a **newly generated** key's
auth key is also pushed to GitHub once. It never sets `user.name`.

Copying that key to **pistachio** (`margey@192.168.0.2`) and registering it on
GitHub via `gh` (best-effort) are **only done on our own machines** — the
hostnames listed in `dotfiles/zsh/env.zsh` (`HOSTS_WSL`/`HOSTS_LINUX`/`HOSTS_MAC`,
including `Element-Bazzite`). `gh` is never auto-authenticated; if `gh` is not
already logged in, the key push is skipped with a note. The managed
`~/.ssh/config` (`dotfiles/ssh/config`) defines the `pistachio` host.

On fleet WSL boxes `app_ssh` also opens the inbound path and makes the
Windows host a first-class node: in **mirrored** mode the distro's sshd moves
to `:2222` while the Windows host's own sshd serves `:22` (both are LAN-dialable
and both get roster entries); in **NAT** mode the distro is reached through a
netsh portproxy on `:2225`. The Windows host's key lookup is also fixed up —
the stock `Match Group administrators` block in `sshd_config` would otherwise
silently break key login for admin users. The Windows host also gets its own
identity and git config (SSH commit signing, `allowed_signers`), so `git push`
and signed commits work from PowerShell, not just from the distro. Details:
AGENTS.md, "WSL fleet boxes".
