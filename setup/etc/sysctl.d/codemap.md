# setup/etc/sysctl.d/

## Responsibility
Kernel parameter drops for the fleet, installed into `/etc/sysctl.d/`.

## Design
- `99-swappiness.conf` — `vm.swappiness = 10`: prefer reclaiming page cache
  over swapping anonymous memory (the comment documents the Dec 2026
  pistachio episode: 13.7G/16G swap resident while RAM sat available). The
  `99-` prefix keeps it last in sysctl's file order.

## Flow
`sync_system_config` (lib.sh:2003-2009) loops `setup/etc/sysctl.d/*.conf`,
installs each via `install_system_file` (idempotent
`sudo install -D -m 0644`), then runs `sudo sysctl --system`.

## Integration
Consumer: server-profile install order (`app_cron` → `sync_system_config`).
Adding a file here is all it takes to ship a new sysctl drop — the loop is
glob-driven.