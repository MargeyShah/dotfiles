# setup/apparmor/

## Responsibility
An AppArmor *local* override that lets the fleet's containers FUSE-mount under
`/data` (the media stack) — something the stock `fusermount3` profile does not
allow (it permits only `$HOME`, `/mnt`, `/media`, `/tmp`, `/run/user`).

## Design
- `fusermount3` — a local include file (not a standalone profile): the stock
  `/etc/apparmor.d/fusermount3` pulls it in via
  `include if exists <local/fusermount3>`. It grants mount/umount of
  `@{fuse_types}` under `/data/**/` with the same option constraints as the
  stock profile (nosuid/nodev, ro/rw/...). Landing at
  `/etc/apparmor.d/local/fusermount3` keeps the stock profile untouched, so OS
  updates never clobber it.

## Flow
`sync_system_units` (lib.sh:2021) installs it via `install_system_file`
(idempotent `sudo install -D -m 0644`), then
`sudo apparmor_parser -r /etc/apparmor.d/fusermount3` (best-effort, `|| true`)
to reload. Servers only (`is_server` gate); runs from
`app_system_host_config` before docker starts.

## Integration
Consumers: the server profile (`install_server` → `app_system_host_config`);
the `/data` FUSE mounts come from container workloads on the server host.