# setup/opencode/

## Responsibility
The headless OpenCode "machines" worker daemon: a single-file Node/bun script
that dials the machines home, completes the Noise link handshake, and serves
worker frames — making a paired peer show `online`.

## Design
- `machine-worker.mjs` — self-contained (only `node:` builtins): implements
  `Noise_XX_25519_AESGCM_SHA256` (prologue `opencode-link-v1`), sends Hello,
  serves ToWorker frames (process run output-file/streamed, stdin, attach,
  kill, release), reconnects on drop. Reads `~/.config/opencode/machines.json`
  (`{url, home}`) and the peer key at
  `~/.local/state/opencode/machine/home-key`. Runs on bun (linux/mac) or
  node >= 22 (Windows).
- No config of its own: the home URL/key come from lib.sh constants
  (`OPENCODE_HOME_URL`, `OPENCODE_HOME_KEY`), rendered into `machines.json` by
  the installer.

## Flow
Linux/WSL: `configure_opencode_worker` (lib.sh:2152) installs the script to
`~/.config/opencode/machine-worker.mjs`, writes `machines.json`, then
installs/enables/restarts `setup/systemd/user/opencode-machine-worker.service`.
mac: same via `setup/launchd/com.margeyshah.opencode-machine-worker.plist`.
Windows host (from a WSL distro): `wsl_outbound_opencode` (lib.sh:1394) copies
the script into `%USERPROFILE%\.config\opencode\` and launches it through a
hidden `.vbs` restart loop behind a Startup `.lnk` (node, not bun).

## Integration
Consumers: `sync_opencode_service` (fleet-gated `is_known_host`; skipped in
Distrobox — config-only there, auto-connects when opencode runs). Depends on
`app_bun` (dep list) and the pairing details in `docs/opencode-machines.md`.