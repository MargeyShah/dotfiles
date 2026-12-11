# dotfiles/

## Responsibility
The user-facing config tree of the fleet repo: shell (`.zshrc` + `zsh/` snippets),
SSH roster (`ssh/`), terminal/multiplexer/prompt configs (`.config/kitty`,
`.config/zellij`, `.config/starship.toml`), shared opencode agent assets
(`.config/opencode/`), and exported KDE/Plasma looks (`kde/`). Everything here
is consumed by `setup/lib.sh`, never edited in place on a host.

## Design — patterns/abstractions
- **Single link list**: `managed_dotfile_links()` (setup/lib.sh:1701) is the one
  (src, dst[, force]) table; both the fresh-install take-over (`dotfile_config()`,
  lib.sh:2214, backs up + replaces everything) and the `--update` converge
  (`ensure_dotfile_links()`, lib.sh:1762, non-destructive, force-flag takeover,
  dangling-link sweep) iterate it, so the two paths cannot drift.
- **Symlink, not copy**: edits in the repo take effect on the next shell; no
  install pass needed. `force=1` marks links that must overwrite a real local
  file (backup to BACKUP_DIR first).
- **`authorized_keys` is NOT linked** — it is append-merged into the live
  `~/.ssh/authorized_keys` by `sync_authorized_keys()` (lib.sh:918), so local-only
  keys survive.
- **Source-through-symlink**: `zsh/` snippets live in
  `~/.local/share/zinit/snippets/` as symlinks and are `source`d directly (see
  `.zshrc:83-93`) instead of `zinit snippet`, which would copy+compile into a
  cache dir that never refreshes.

## Flow — .zshrc structure (top to bottom)
1. **Lazy-update top block** (lines 4-68): interactive shells only, 5-min
   throttle via `~/.cache/.dotfiles-check`. Fetches `origin/main` for both
   `~/.scripts` and `~/.local/share/nvim-handroll` (shallow mirror), lists new
   commit subjects, asks once. `y` → nvim: `reset --hard` + `clean` (effective
   next nvim start); dotfiles: `merge --ff-only` then `exec zsh`; a blocked ff
   only prints guidance. A dirty tree never suppresses the dotfiles prompt —
   git refuses an ff that would touch dirty files, changing nothing.
2. Zinit bootstrap (70-77), Starship prompt (79-81).
3. **Snippet source loop** (83-93): `env init_apps aliases config server wsl`,
   in that order (env first — the rest call its `is_*` predicates).
4. compinit + zstyles (95-125), plugins: zsh-autosuggestions,
   zsh-syntax-highlighting last (127-134), history, SDKMAN, zoxide, lazy pyenv
   (158-175), lazy fzf via precmd (177-184), lazy NVM that still exposes the
   highest installed node to child processes (186-231), opencode/bun PATH
   (233-244).

## Integration — consumers and host paths
From `managed_dotfile_links()`:
- `dotfiles/.zshrc` → `~/.zshrc`; `dotfiles/ssh/config` → `~/.ssh/config`.
- `dotfiles/zsh/*` → `~/.local/share/zinit/snippets/<name>` (per-file loop).
- `.config/kitty` → `~/.config/kitty` (all hosts); `.config/zellij` →
  `~/.config/zellij` (Linux desktops only, `is_linux_desktop_host`);
  `.config/starship.toml` → `~/.config/starship.toml`.
- `.config/opencode/opencode.json` → `~/.config/opencode/opencode.json`,
  force-takeover, fleet hosts except the server (`is_known_host && ! is_server`
  — the server is authoritative). `oh-my-opencode-slim.json`, `commands/`
  (caveman family shims), `skills/` (impeccable, gha-ci, caveman family) and
  `oh-my-opencode-slim/` (designer append) link on ALL known hosts; commands/
  and skills/ are force-takeover.
- Both link paths also run `clear_zinit_snippet_cache()` and
  `clear_opencode_local_config()` (stale local commands/skills/plugins backup +
  clear).
- `kde/hosts/<hostname>/` (Plasma theme/panel exports) is intentionally NOT
  wired into the install — see `kde/README.md`.