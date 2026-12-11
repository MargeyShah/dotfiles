# setup/cron/

## Responsibility
Crontab lines for the fleet's server hosts, shipped as repo files and merged
into the live crontabs idempotently.

## Design
- `root` — root's crontab: weekly Monday 05:00 reboot; daily rsync of
  `/home/margey` to the NAS NetBackup volume (with a long exclude list);
  every-5-min WAN IP check script.
- `margey` — the current user's crontab (currently one commented-out line).
- Merge, not copy: `sync_system_config` (lib.sh:1983-2001) reads the existing
  crontab, appends only lines missing per `line_present` (whitespace-normalized
  match), and writes the union back with `sudo crontab -u <user> -`. Local
  additions survive; re-runs are no-ops.

## Flow
`app_cron` (server profile; installs the `cron` package first) →
`sync_system_config` → both crontabs merged. The fstab half of the same
function brings the NFS mounts the rsync/cron work depends on.

## Integration
Consumers: server-profile install order in `install_server` (lib.sh:1679);
the rsync target (`192.168.0.3:/volume1/NetBackup`) is the same NAS the
`setup/etc/fstab` NFS exports live on.