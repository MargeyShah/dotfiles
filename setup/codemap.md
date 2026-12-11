# setup/

## Responsibility
The install engine for the whole fleet: `fresh_install.sh` is the single
entrypoint for every host (mac / ubuntu incl. WSL / Bazzite); `lib.sh`
(~2700 lines, sourced by it) holds all shared logic — constants, detection,
failure tracking, helpers, the app framework, profiles, dotfiles, system
config, the OpenCode service, Bazzite host steps, the menu.

## Design
- **Entrypoint dispatch** (`fresh_install.sh`): arg parsing (`--profile`,
  `--yes`, `--nvim`, `--update`, `--no-gaming`, `--no-extras`), root refusal,
  `--nvim` → `nvim_handroll` exit, `--update` → `dotfiles_update` exit, no
  profile → `display_menu` (lib.sh §12). Profiles validated to
  `server|desktop|disney|dotfiles` (fresh_install.sh:101; Bazzite rejects
  server/disney). Every profile runs `dotfile_setup` (= `install_deps` +
  `dotfile_config`); server/desktop add `install_server`/`install_desktop` +
  `remove_snap` (ubuntu); disney adds `install_disney`; Bazzite runs
  `bazzite_core` → `bazzite_desktop_extras` (desktop) → `provision_container`
  (re-runs this script inside the Distrobox, which shares $HOME).
- **`--update` converge** (`dotfiles_update`, lib.sh:1846): ff-only pull
  (clean-tree + ancestor gates) → `sshd_acceptenv_zellij` →
  `ensure_dotfile_links` → `install_deps` (non-Bazzite host or in-box) →
  `nvim_handroll` → `clear_zinit_snippet_cache` → summary.
- **lib.sh numbered sections** (header lib.sh:7-13): 1. Constants (ports/IPs,
  `WIN_PS`, `GUI_APPS`, `APPIMAGE_APPS`, `DECKY_PLUGINS`) · 2. OS/identity
  detection (`detect_os`, `OS`/`FAMILY`, `is_distrobox`, `load_host_lists`,
  `is_known_host`) · 3. Failure tracking (`step`, `backup_path`, `on_fail`,
  ERR trap) · 4. Generic helpers (`link`, `line_present`, `append_if_missing`)
  · 5. Idempotency checks (`pkg_exists`, `installed_by`, `appimage_*`,
  `ujust_installed`, `decky_plugin_installed`) · 6. Package-manager primitives
  (`apt_repo`, `brew_tap`, `resolve_pkg`, `install_pkg`, `install_apps`) ·
  7. App objects · 8. Profiles (`install_deps/desktop/server/disney`) ·
  9. Dotfiles (`managed_dotfile_links`, `ensure_dotfile_links`,
  `dotfiles_update`, `nvim_handroll`, `sync_system_config`,
  `sync_system_units`, OpenCode service fns, `dotfile_config`,
  `dotfile_setup`) · 10. `remove_snap` · 11. Bazzite host steps · 12. Menu.
- **App framework**: `install_apps` (lib.sh:435) dispatches each logical name
  to `app_<name>`, skipping `GUI_APPS` (element, vscode) inside a Distrobox;
  simple apps go through the `resolve_pkg` registry (name → apt/brew/cargo per
  FAMILY), bespoke apps do repo/keyring/setup work (ordering inline).
- **Failure machinery**: `set -eE` + `trap 'on_fail' ERR`; each step appends
  to `$STEP_LOG` (`$TEMP_DIR/steps.log`, `TEMP_DIR=$HOME/install`);
  destructive overwrites go through `backup_path` into `$BACKUP_DIR`;
  `on_fail` prints the last step + backup dir, exits 1; `$TEMP_DIR` is removed
  only on success. Non-fatal zones bracket with `trap - ERR` … re-arm.
- **Managed-link convergence**: `managed_dotfile_links` (lib.sh:1701) is the
  single src/dst pair list (TAB-separated; 3rd field `1` = force takeover),
  shared by fresh install (`dotfile_config`) and `--update`
  (`ensure_dotfile_links`), so the two paths cannot drift.

## Flow
`fresh_install.sh` sources `lib.sh` (shell options + ERR trap apply at source
time), creates `$TEMP_DIR`, dispatches per flags/profile, runs the app chain,
then `rm -rf "$TEMP_DIR"`. Host gating flows through `dotfiles/zsh/env.zsh`
lists via `load_host_lists` / `is_known_host` / `is_server` / `is_pistachio`.

## Integration
Assets land in host paths: dotfile symlinks (§9); `/etc/fstab` + crontabs +
`/etc/sysctl.d` (`sync_system_config`); systemd units + AppArmor override
(`sync_system_units`, server/pistachio gates); `~/.config/systemd/user` +
`~/Library/LaunchAgents` OpenCode service (`sync_opencode_service`); Windows
host provisioning from WSL (`wsl_outbound_ssh`, `wsl_outbound_opencode`; gated
on `OS == wsl` + `WIN_PS` + `is_known_host`).