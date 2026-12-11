# ~/.scripts — Repository Atlas

The fleet dotfiles repo (`MargeyShah/dotfiles`, cloned to `~/.scripts`): the
install engine, the shell/SSH/terminal config tree it symlinks into place, and
the reference docs. Rules for agents live in `AGENTS.md`; human onboarding in
`README.md`; deep reference in `docs/`.

## How it fits together

- `setup/fresh_install.sh` — single entrypoint for every host (profiles
  `server|desktop|disney|dotfiles`, `--update` converge path, Bazzite/WSL/mac
  dispatch). Arguments, guards, `FAMILY` dispatch only.
- `setup/lib.sh` — the engine (~2600 lines): constants (section 1), OS/identity
  detection, `step`/`on_fail`/`backup_path` machinery (scratch `~/install`,
  backups `~/install/backup`, ERR trap), app framework, fleet gates
  (`is_known_host` from `dotfiles/zsh/env.zsh` lists), managed-link convergence
  (`managed_dotfile_links` → `ensure_dotfile_links`), WSL/Windows SSH +
  OpenCode provisioning, service assets installation.
- `dotfiles/` — the payload: symlinked into `$HOME` by lib.sh (zsh snippets,
  SSH roster + mesh, opencode shared config/assets, kitty/starship/zellij).
- `docs/` — reference: `opencode-machines.md` (pairing, worker, Basalt auth),
  `wsl-ssh.md` (WSL/Windows SSH mechanics), `bazzite.md` (Bazzite bootstrap).
- `vendor/oh-my-opencode-slim/` — gitignored upstream clone (plugin source);
  its own AGENTS.md is upstream-owned, not part of this repo's guidance.

## Repository Directory Map

| Directory | Responsibility | Link |
|-----------|----------------|------|
| `setup/` | Install engine: entrypoint dispatch + lib.sh (steps, gates, convergence, provisioning) | [View Map](setup/codemap.md) |
| `setup/systemd/` | System units (server/pistachio hardware, service ordering) + user-unit and docker drop-in trees | [View Map](setup/systemd/codemap.md) |
| `setup/systemd/user/` | systemd --user units keeping the OpenCode service + machines worker alive on Linux/WSL | [View Map](setup/systemd/user/codemap.md) |
| `setup/systemd/docker.service.d/` | Drop-in ordering docker.service after the NFS mount units | [View Map](setup/systemd/docker.service.d/codemap.md) |
| `setup/launchd/` | macOS launchd user agents — the mac counterpart of `systemd/user/` | [View Map](setup/launchd/codemap.md) |
| `setup/etc/` | Repo-managed non-dotfiles host config: NFS fstab + sysctl drops | [View Map](setup/etc/codemap.md) |
| `setup/etc/sysctl.d/` | Kernel parameter drops for `/etc/sysctl.d/` | [View Map](setup/etc/sysctl.d/codemap.md) |
| `setup/cron/` | Fleet crontab lines, merged idempotently into live crontabs | [View Map](setup/cron/codemap.md) |
| `setup/apparmor/` | AppArmor local override: container FUSE mounts under `/data` | [View Map](setup/apparmor/codemap.md) |
| `setup/opencode/` | Headless machines-worker daemon (Node/bun single file): Noise handshake, home dial-in | [View Map](setup/opencode/codemap.md) |
| `setup/bazzite/` | Bazzite assets: Distrobox definition (apt toolchain) + KDE config exporter | [View Map](setup/bazzite/codemap.md) |
| `setup/emudeck/` | Cross-device EmuDeck save sharing (NAS layout enforcement, Win+Linux) | [View Map](setup/emudeck/codemap.md) |
| `dotfiles/` | User-facing config tree: shell, SSH, opencode assets, terminal/prompt configs | [View Map](dotfiles/codemap.md) |
| `dotfiles/zsh/` | Shell payload: host classification, app PATH/autostart, aliases, helpers | [View Map](dotfiles/zsh/codemap.md) |
| `dotfiles/ssh/` | Fleet SSH truth: roster (`config`) + mesh (`authorized_keys`) | [View Map](dotfiles/ssh/codemap.md) |

## Root files

- `AGENTS.md` — agent guidance: layout, fleet gates, roster conventions, DRY
  rules, container-testing procedure. Registers this codemap below.
- `README.md` — human onboarding: clone/install, prompts, host-gated config,
  per-family summaries linking to `docs/`.
- `.gitignore` — `vendor/`, `.slim/` (codemap state), `tokens.zsh`, `.DS_Store`.
- `docs/` — deep reference, one topic per file (see table above).

<!-- codemap state: .slim/codemap.json (local, gitignored) -->