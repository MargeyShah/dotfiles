# setup/systemd/

## Responsibility
Repo-managed systemd assets for the fleet's Linux hosts: system units for
server/pistachio hardware + service ordering, a docker.service drop-in, and
per-user units for the OpenCode background service.

## Design
- Plain unit files, installed verbatim by lib.sh (`install_system_file` for
  system paths, `install_user_unit` for user paths) — no templating except the
  `user/` plists' mac counterparts in `setup/launchd/`.
- Host gating lives in the installer, not the units: `sync_system_units`
  (lib.sh:2021) installs server units only when `is_server`, and the NIC
  tuning unit only when `is_pistachio`.

## Contents
- `HOMEASSISTANTVM.service` — starts the Home Assistant VirtualBox VM
  headless (`VBoxManage startvm`), acpi power-button stop; enabled on servers.
- `disable-nic-offload-eno1.service` — oneshot `ethtool -K eno1` offload
  disable for pistachio's Intel e1000e NIC; enabled on pistachio only.
- `docker.service.d/override.conf` — see its own codemap.
- `user/` — OpenCode systemd --user units; see its own codemap.

## Flow
`app_system_host_config` (server profile) → `sync_system_units` →
`install_system_file` copies each unit to `/etc/systemd/system/`, enables the
HA VM / NIC unit, `apparmor_parser` reload for the FUSE override, then
`systemctl daemon-reload`. User units are installed by
`configure_opencode_worker` / `sync_opencode_service` into
`~/.config/systemd/user/` with `systemctl --user enable/restart`.

## Integration
Consumers: `install_server` profile ordering (units before docker starts, since
docker.service requires the NFS mount units); `is_server`/`is_pistachio` come
from `dotfiles/zsh/env.zsh` via `load_host_lists`.