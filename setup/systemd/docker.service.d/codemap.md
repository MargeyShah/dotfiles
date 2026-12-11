# setup/systemd/docker.service.d/

## Responsibility
A systemd drop-in that orders `docker.service` after (and requires) the fleet's
NFS mount units, so Docker never starts before the NAS shares are mounted.

## Design
- `override.conf` sets `Requires=` + `After=` on `mnt-cloud.mount`,
  `mnt-win\x2dbackups.mount`, `mnt-strm.mount` (the `\x2d` is systemd's escape
  for the `-` in `win-backups`). Deliberately `Requires` (not just `After`):
  a missing mount must not let docker come up.

## Flow
Installed by `sync_system_units` (lib.sh:2021) via `install_system_file` to
`/etc/systemd/system/docker.service.d/override.conf`, servers only
(`is_server` gate), followed by `systemctl daemon-reload`. The mounts
themselves come from `setup/etc/fstab` (synced by `sync_system_config`, which
runs in `app_cron` earlier in the server profile) and are brought up by
`app_system_host_config`'s `sudo mount -a` before docker.

## Integration
Consumers: the server profile's install order in `install_server`
(lib.sh:1679) — `cron nfs busybox ... system_host_config ... docker` — which
exists precisely because of this ordering requirement (see README.md
"Server host config").