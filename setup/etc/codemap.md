# setup/etc/

## Responsibility
Repo-managed host system configuration that is not dotfiles: the NFS fstab
lines and kernel sysctl drops.

## Design
- `fstab` — plain lines synced idempotently, not copied: `sync_system_config`
  (lib.sh:1973) first deletes deprecated `/disks/pistachio/*` lines, then
  appends each line only if absent (`append_if_missing` + `line_present`), so
  local edits survive and re-runs are no-ops.
- `sysctl.d/` — see its own codemap; installed verbatim via
  `install_system_file` (idempotent `sudo install -D`).

## Flow
`app_cron` (server profile) → `sync_system_config`: fstab lines →
`/etc/fstab`; crontabs → root + current-user crontab; `sysctl.d/*.conf` →
`/etc/sysctl.d/`; then `sudo sysctl --system`. The mounts are brought up by
`app_system_host_config` (`sudo mount -a`) before docker starts.

## Integration
Consumers: `setup/systemd/docker.service.d/override.conf` requires the mount
units this fstab defines; `setup/cron/` supplies the crontab lines merged in
the same function. All server-profile gated (via `install_server`'s app order).