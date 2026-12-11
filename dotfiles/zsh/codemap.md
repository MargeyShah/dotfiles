# dotfiles/zsh/

## Responsibility
The shell payload: host-classification helpers, app PATH/autostart, aliases,
interactive functions, and server/WSL-only tooling. Loaded on every box via
`~/.zshrc` → `~/.local/share/zinit/snippets/` symlinks (created by
`managed_dotfile_links()` in setup/lib.sh, which symlinks each `dotfiles/zsh/*`
into the snippets dir).

## Design — patterns/abstractions
- **Hostname lists as data** (env.zsh): `HOSTS_WSL` (Element-Windows),
  `HOSTS_LINUX` (Pistachio, octopi, Macadamia, Element-Bazzite, cashew),
  `HOSTS_MAC` (FR95FPVKK6, Pine) are the OS-class lists; role subsets
  `HOSTS_SERVER` (Pistachio), `HOSTS_WORK_MAC` (FR95FPVKK6); hardware list
  `HOSTS_PISTACHIO` (Pistachio). This file is the single source of truth —
  setup/lib.sh's `load_host_lists()` sources it and `is_known_host()` reads it.
- **One normalization point**: `host_id()` (env.zsh:22) strips the search
  domain (`Pine.localdomain` → `Pine`); every list comparison goes through it.
- **Predicate gating**: `current_env()` → wsl|linux|mac (explicit lists win,
  then uname//etc/wsl.conf fallback); `is_env`, `is_linuxlike`,
  `is_linux_desktop` (HOSTS_LINUX minus HOSTS_SERVER — strict list test,
  unlike is_env's fallback), `is_server` (true in a Distrobox via
  `$CONTAINER_ID`, or on HOSTS_SERVER — so zellij never autostarts in-box),
  `is_work_mac`, `is_pistachio`.
- **Guarded blocks**: server.zsh wraps everything in `if is_server`; wsl.zsh
  in `if is_env wsl`; init_apps.zsh branches on is_env/is_linuxlike/
  is_linux_desktop/is_work_mac.

## Flow — sourcing order and runtime parsing
`.zshrc:90` sources, in order: **env → init_apps → aliases → config → server →
wsl**, straight through the symlinks (NOT `zinit snippet` — that copies +
compiles into a cache dir zinit never refreshes, so edits would go stale;
`clear_zinit_snippet_cache()` in lib.sh exists for stray caches). env must be
first: every later file calls its predicates.
- **config.zsh `q()`** (lines 72-93) derives its picker at runtime: awk
  `/^Host /` over `~/.ssh/config` + `~/.ssh/config.local`, skips wildcards and
  entries `ssh -G` can't resolve, lowercases the current host (`host_id`) and
  each alias, filters the current machine in both directions plus the hostname's
  first segment (`selfseg="${self%%[-.]*}"`, so "element-tunnel" hides on
  "Element-Windows"), de-dupes the capitalised/lowercase spellings keeping the
  config's order (Pistachio first), then `fzf` → `ssh`.
- **config.zsh `box()`**: `distrobox list` → single container enters directly,
  several go through fzf.

## Integration — consumers and host paths
- Files: `env.zsh` (helpers above), `init_apps.zsh` (PATH: ~/.local/bin, go,
  linuxbrew (skip NixOS), platform-tools; lms on Linux desktops; mac brew +
  work-Mac `sshi`/`ps2` bastion helpers; zellij auto-start unless is_server),
  `aliases.zsh` (vim→nvim, ls→lsd, grep→rg, `d*` docker-nuke aliases,
  Ctrl+arrow bindkeys, `xh` wrapper), `config.zsh` (`box`, `run`, `matrixup`,
  `dotfiles`, `nvimup`, `dotfilesup`, `q`, `run_disowned`/`dos`/`dcexec`),
  `server.zsh` (CrowdSec + docker-compose wrappers dc*/gt*/sb* for
  T2/gatherly/gatherly-dev/supabase stacks, with compdef completions),
  `wsl.zsh` (LS_COLORS fix, ssh-agent + `id_ed25519_professional`, OSC-52
  `pbcopy`).
- Landing spots: symlinks at `~/.local/share/zinit/snippets/{env,init_apps,
  aliases,config,server,wsl}.zsh`; env.zsh additionally sourced directly by
  setup/lib.sh (`load_host_lists`).