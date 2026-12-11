# setup/systemd/user/

## Responsibility
systemd --user units that keep the fleet's OpenCode background service and
machines worker alive on Linux/WSL hosts.

## Design
- `opencode-serve.service` — runs `opencode serve --service` (reads
  `~/.config/opencode/service.json` for hostname/port/password);
  `EnvironmentFile=-~/.config/opencode/serve.env` supplies
  `OPENCODE_FLAGS=machines` (+ server password on the server). Includes
  deliberate cgroup memory caps (`MemoryHigh=12G`, `MemoryMax=16G`,
  `MemorySwapMax=4G`) after a documented 2026-12-10 OOM incident — children
  are targeted first via opencode's `oom_score_adj`.
- `opencode-machine-worker.service` — runs
  `bun ~/.config/opencode/machine-worker.mjs` (dials the machines home, keeps
  the peer `online`). Windows uses node>=22 via the `.vbs` launchers instead
  (see `wsl_outbound_opencode` in lib.sh).
- Both: `Restart=on-failure`, `WantedBy=default.target`, `%h`-relative paths so
  they work for any user.

## Flow
Installed by lib.sh `configure_opencode_worker` / `sync_opencode_service`
(lib.sh:2152, 2174) via `install_user_unit` into
`~/.config/systemd/user/`, then `systemctl --user daemon-reload && enable &&
restart`. Skipped inside a Distrobox (no user systemd; config-only) and on
hosts without a user manager; `loginctl enable-linger` makes `--user` usable
over ssh. Fleet-only (`is_known_host` gate in `sync_opencode_service`).

## Integration
Depends on assets written elsewhere: `serve.env`/`service.json`
(`ensure_opencode_serve_env`/`ensure_opencode_service_json`),
`machine-worker.mjs` + `machines.json` (`setup/opencode/`), bun runtime
(`app_bun` dep). Mac equivalent: `setup/launchd/` plists.