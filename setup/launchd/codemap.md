# setup/launchd/

## Responsibility
macOS launchd user agents for the fleet's OpenCode background service and
machines worker — the mac counterpart of `setup/systemd/user/`.

## Design
- Templates with a `__HOME__` placeholder (launchd plists cannot expand `$HOME`
  portably here); rendered and installed by `install_launch_agent`
  (lib.sh:2055): `sed "s|__HOME__|${HOME}|g"` into a mktemp, then
  `install -m 0644` to the destination.
- `com.margeyshah.opencode-serve.plist` — wraps `opencode serve --service` in
  `caffeinate -s` (keeps the system awake on AC for the process lifetime;
  launchd `KeepAlive` restarts after network drop/wake). Sets
  `OPENCODE_FLAGS=machines`; logs under `~/.local/share/opencode/log/`.
- `com.margeyshah.opencode-machine-worker.plist` — runs
  `~/.bun/bin/bun ~/.config/opencode/machine-worker.mjs`, `RunAtLoad` +
  `KeepAlive`, same log dir.

## Flow
`sync_opencode_service` / `configure_opencode_worker` (lib.sh:2152, 2174) take
the `FAMILY == mac` branch: render each plist into `~/Library/LaunchAgents/`,
then `launchctl bootout` (ignore errors) + `launchctl bootstrap gui/<uid>`.
The serve branch also runs `ensure_opencode_service_json` and
`sudo pmset -c displaysleep 1 disablesleep 1` (stay up on AC).

## Integration
Consumers: fleet hosts only (`is_known_host` gate in `sync_opencode_service`);
depends on `~/.config/opencode/{service.json,machines.json,machine-worker.mjs}`
written by the same lib.sh functions and `setup/opencode/`. Not containerizable
— verify on a real mac (per AGENTS.md testing rules).