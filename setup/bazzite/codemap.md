# setup/bazzite/

## Responsibility
Assets for the image-based (rpm-ostree) Bazzite gaming hosts: the Ubuntu
Distrobox definition that holds the apt CLI toolchain, and a KDE/Plasma config
export helper. All Bazzite *steps* live in lib.sh §11; this dir is the data.

## Design
- `distrobox.ini` — distrobox-assemble definition for `bazzite-ubuntu`
  (image `ubuntu:24.04`): shares host `$HOME` (so the dotfiles symlinks the
  installer writes are the host's too), boots the minimal CLI glue
  (`sudo curl wget git ca-certificates unzip`) that must exist before
  `fresh_install.sh` can source lib.sh, and forces the container's login shell
  to zsh via `pre_init_hooks` (the documented distrobox custom-login-shell
  pattern).
- `kde-config-export.sh` — exports a curated, non-secret subset of Plasma
  config (`~/.config/plasma-org.kde.plasma.desktop-appletsrc`, kdeglobals,
  kwinrc, look-and-feel) into `dotfiles/kde/hosts/<hostname>/` as committable
  code. Privacy guards: aborts if a source config matches a secret regex;
  rewrites `/home/...` paths to `~/`. Standalone (run manually on the KDE
  device), `set -euo pipefail`.

## Flow
`create_container` (lib.sh:2646) runs `distrobox assemble create --file
setup/bazzite/distrobox.ini` when the ini exists (fallback: plain
`distrobox create --image ubuntu:24.04`); guarded by `distrobox list` so it is
idempotent. `provision_container` then re-runs `fresh_install.sh --profile <p>
--yes` inside the box — the same OOP app framework, no bespoke provisioning
script; GUI_APPS are skipped in-box.

## Integration
Consumers: lib.sh §11 (`bazzite_core`, `provision_container`) and
`fresh_install.sh`'s Bazzite dispatch. The in-box re-run is also the `--update`
converge path for the box (`provision_update` gate in `dotfiles_update`).