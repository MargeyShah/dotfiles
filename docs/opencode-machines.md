# OpenCode machines (fleet pairing + worker daemon)

**Status: working, one-off, experimental.** All four peers show `online`. The
wire protocol moves between releases, so treat this as resettable. This file
records the whole process so it is not reinvented.

## Fleet

| Host | OS | role | worker runtime |
|---|---|---|---|
| Pistachio | linux | **home** — the one managed `opencode serve` (`0.0.0.0:4096`, Traefik `oc.margeyshah.com`) | — |
| cashew | linux | worker + its own app server (`0.0.0.0:4096`) | bun (`~/.bun/bin/bun`) |
| element | WSL | worker + its own app server (`0.0.0.0:4096`) | bun |
| element (Windows) | Windows | worker + its own app server (`0.0.0.0:4097`) | node (`node.exe`) |
| Pine | macOS | worker + its own app server (`0.0.0.0:4096`) | bun |

The **home is the only server the mesh cares about**: workers dial it, and
Traefik fronts it. Each peer also runs its own managed `opencode serve` (for its
local CLI and to be added under Settings > Servers) — that is separate from the
mesh and does not need to be the home.

element (Windows) uses `:4097` for its local server because it shares the
mirrored LAN IP with the WSL distro (AGENTS.md "WSL fleet boxes": two nodes
cannot share a port).

## 0. The home's managed server (one server, no stray `:49374`)

The home runs **one** server, as the CLI's managed background service:

- `~/.config/systemd/user/opencode-serve.service` →
  `ExecStart=%h/.opencode/bin/opencode serve --service`, with
  `EnvironmentFile=-%h/.config/opencode/serve.env` (`OPENCODE_FLAGS=machines`).
- `serve --service` reads `~/.config/opencode/service.json`
  (`{"hostname":"0.0.0.0","port":4096,"password":"<pw>"}`, mode 600) and writes
  the registration `~/.local/state/opencode/service.json`, so the CLI/TUI/agents
  attach to **this** server instead of spawning a second one on the default
  loopback port (`:49374`). That default only appears when `--service` finds no
  `service.json`.
- `service.json` is provisioned by the installer on every fleet host
  (`ensure_opencode_service_json` in `setup/lib.sh`): the server's password comes
  from the docker secret `~/docker/secrets/oc_basic_auth` (base64
  `opencode:<pw>`) — never committed, never rotates, matches Traefik's prefilled
  Authorization; a peer keeps its own password (generated on first write).

## 1. Each host as an app server (Settings > Servers)

Beyond the mesh, each fleet host runs its own managed server that the OpenCode
app/browser can connect to directly: **Settings > Servers > Add server** takes a
URL + optional password. `ensure_opencode_service_json` binds every fleet host to
`0.0.0.0` on `OPENCODE_PORT` (`4096`; the Windows node uses `OPENCODE_WIN_PORT`
`4097`, since it shares the mirrored LAN IP with the WSL distro) with its own
password (the server's from the docker secret; a peer keeps its existing one or
gets one generated on first write, mode 600).

Add each peer by its LAN address with its **own** password (the Add-server
dialog's password field; the Basic user is `opencode`). This list lives in the
app/browser, not on the home server — you add each entry once per device.

### The server list is browser-local (and per origin)

The web UI (v2.5.1) persists Settings > Servers in the **browser's
localStorage**, never on the server: key `opencode.global.dat:server` (a legacy
`server.v3` key is also read on migration). The store's `sync` flag is a
BroadcastChannel — cross-tab, same browser — not server-side sync; there is no
API that stores the list (upstream issue #66437 proposes server-side preferences
but keeps credentials local regardless). The desktop app persists it in its own
store instead (`drafts.sqlite`, `opencode.global.dat` → `server`), which has its
own known add-does-not-persist bug (#61437).

Consequences:

- The list is scoped to **(origin, browser profile)**. Open the app on another
  origin — `http://192.168.0.2:4096` vs `https://oc.margeyshah.com` vs
  `http://localhost:4096` — and it looks "gone"; clearing site data (or storage
  eviction) wipes it too. A server restart never does.
- **Canonical origin for managing LAN peers: `http://192.168.0.2:4096`.** An
  https page cannot fetch http peers at all (mixed content), so the peer list
  can only be built and used from an http origin. `https://oc.margeyshah.com`
  is for external access, not for adding LAN peers.
- Recovery: re-add via the dialog, or seed the store from DevTools on the
  origin you want (passwords are in each host's `~/.config/opencode/service.json`):

  ```js
  localStorage.setItem("opencode.global.dat:server", JSON.stringify({
    list: [
      { type: "http", http: { url: "http://192.168.0.166:4096", password: "<cashew pw>" } },
      { type: "http", http: { url: "http://192.168.0.222:4096", password: "<element pw>" } },
      { type: "http", http: { url: "http://192.168.0.222:4097", password: "<element-win pw>" } },
      { type: "http", http: { url: "http://192.168.0.141:4096", password: "<pine pw>" } },
    ],
    hidden: {}, lastProjectID: {}, usedProjectIDs: {}, closedProjectIDs: {},
    hostnames: {}, projects: {},
  }))
  ```

  Then reload the page.

Cross-origin: the app talks to each server from a different origin, so every
host sends CORS headers for the fleet origins (`OPENCODE_CORS_ORIGINS` in
`setup/lib.sh`; exact origins only, the server does not expand wildcards). Two
browser caveats: an https page cannot reach an http server (**mixed content**),
so load the app over http (`http://192.168.0.2:4096`) to add the LAN peers; and
the peer must answer the CORS preflight for the app's origin (it does, once the
origin is in the list).

WSL mirrored hairpin: the Windows host cannot reach the **distro** at the shared
LAN IP unless `%USERPROFILE%\.wslconfig` sets `[experimental]
hostAddressLoopback=true` (the installer writes it via `wsl_ensure_host_loopback`;
apply it with `wsl --shutdown`). Without it the distro's server is reachable from
other devices but times out from Windows itself (where `127.0.0.1:<port>` still
reaches it). That is why `element` (WSL) needs the setting to be addable as a
server on the Windows host too.

| Host | URL the app dials | notes |
|---|---|---|
| Pistachio | `https://oc.margeyshah.com` | Traefik + Authentik |
| cashew | `http://192.168.0.166:4096` | LAN, Basic auth |
| element (WSL) | `http://192.168.0.222:4096` | mirrored IP, distinct port |
| element (Windows) | `http://192.168.0.222:4097` | same IP, its own port |
| Pine | `http://192.168.0.141:4096` | LAN, Basic auth |

## 2. Pairing (no CLI exists — use the client)

As of `2.5.1` there is **no** `opencode machine link`/`join` and no route; the
redemption is a Noise XX dial the desktop app performs. To pair headlessly, use
the client `pair.mjs` (implements `core/src/machine/link.ts`).

1. Mint a join with a **LAN-reachable** URL (otherwise `reach` is loopback-only):
   ```sh
   PW=$(grep -oP '(?<=^OPENCODE_SERVER_PASSWORD=).*' ~/.config/opencode/serve.env)
   OPENCODE_SERVER_PASSWORD=$PW ~/.opencode/bin/opencode --server http://127.0.0.1:4096 \
       machine add <name> --replace --url http://192.168.0.2:4096      # -> ocjoin_…
   ```
2. On behalf of the peer, dial with that peer's Ed25519 identity and the secret:
   ```sh
   # peer key: 32-byte seed at ~/.local/state/opencode/machine/home-key (mode 600); create if absent
   bun pair.mjs "$OCJOIN" <peer-home-key>     # prints WELCOME <name>
   ```
   (macOS `base64` reads stdin: `base64 < file`.)

Wire (link.ts): msg1 `e`32; msg2 `e,s,{home||sig(HOME||homeStatic||h1)}`192;
msg3 `s,{workerKey||sig(MACHINE||workerStatic||h2)||flag||secret}`193.
After msg3 the **home sends one transport message that is not a frame** (the
welcome / machine name); consume it before reading framed messages.
Reconnect sends `flag=0` + 32 zero bytes instead of a secret.
Ed25519 seed↔DER `302e…04220420`/`302a…032100`; X25519 `302e…656e04220420`/`302a…656e032100`.

## 3. Worker daemon (makes a paired peer `online`)

A paired machine is `offline` until a worker dials the home, sends its `Hello`
(wire.ts protocol 3), and services `ToWorker` frames. opencode ships **no**
headless worker (no CLI/npm/repo/desktop binary), so
`setup/opencode/machine-worker.mjs` implements the needed subset:

- reconnect (no secret), `Hello` (advertises capability `output-file`);
- process lifecycle: `start`/`stdin`/`attach`/`kill`/`release`, and `output`
  frames when the home does not ask for an output file;
- `output-file` mode: create the output file (and its parent) before `started`
  so the home can read it immediately, append child output to it, and serve the
  home's `fs` calls (`read`/`stat`/`list`/`write`/`append`/`mkdir`/`remove`/
  `move`) — this is how the home reads command output back over the link.

Requires a runtime with a global `WebSocket`: **bun** (linux/mac) or **node ≥ 22**
(Windows has v26).

It reads `~/.config/opencode/machines.json` = `{ "url": <ws link>, "home": <home ed25519 pub, base64url> }`
and the peer key at `~/.local/state/opencode/machine/home-key`. The home key is
the home's Ed25519 public (derive from Pistachio's home-key, or take `home` from
any `ocjoin_`). For this fleet: `url=ws://192.168.0.2:4096/api/experimental/machine/link`,
`home=RrFIVnqIFZ9UHl0Ama6nDqq-jd8vN1ZCtHTHBbbz0JA`.

Service per OS (all start hidden and restart on failure):
- Linux/WSL: `~/.config/systemd/user/opencode-machine-worker.service`
  → `ExecStart=%h/.bun/bin/bun %h/.config/opencode/machine-worker.mjs`.
- macOS: `~/Library/LaunchAgents/com.margeyshah.opencode-machine-worker.plist`
  (`KeepAlive`, bun).
- Windows: the `OpenCodeMachine.exe` supervisor (§4) runs `node machine-worker.mjs`
  (its stderr carries the `connected; hello sent` evidence).

Every machine runs the pair — worker (above, link to home) + serve (the
machine's own backend: `opencode serve --service` on :4096, shaped by
`~/.config/opencode/service.json`). Serve per OS, all hidden with
restart-on-failure:
- Linux/WSL: `~/.config/systemd/user/opencode-serve.service` (the unit in
  §0; `EnvironmentFile=-%h/.config/opencode/serve.env`, e.g.
  `OPENCODE_FLAGS=machines`).
- Windows: the `OpenCodeMachine.exe` supervisor in §4 runs `serve --service`.
- macOS: a `KeepAlive` LaunchAgent alongside the worker plist.

A host with only the worker shows `online` but serves no sessions; a host
with only serve is reachable directly but never dials home.

Verify: `OPENCODE_SERVER_PASSWORD=$PW opencode --server http://127.0.0.1:4096 machine list`
→ `online  <os>/<arch>  websocket`.

### Windows needs a POSIX `sh`

The home renders shell commands as `sh -c "<cmd>"` **regardless of the target's
OS**, so the Windows worker prepends Git for Windows' userland
(`C:\Program Files\Git\usr\bin`) to `PATH` before spawning. Without it, every
Windows command fails with `spawn sh ENOENT` and the home drops the link
(`Lost connection to <machine>`).

## 4. Windows startup — one Startup entry, one supervisor chain

Windows on this box cannot run a bare `.vbs` from the Startup folder (no `.vbs`
association -> a logon error). The existing `start_basalt.vbs - Shortcut.lnk`
is the pattern: a **`.lnk`** in Startup whose **target is the `.vbs`**. Task
Manager > Startup apps then shows the `.lnk` name ("OpenCode Machine"); a
`.lnk` that instead targets `wscript.exe` shows as "wscript.exe".

ONE chain (replaces the old two independent vbs restart loops — provisioning
removes them). Everything lives in `%USERPROFILE%\.config\opencode`:

```
Startup:  "OpenCode Machine.lnk"        <- the Task Manager > Startup apps name
  -> OpenCodeMachineHidden.vbs          <- hidden launch: wscript window-style 0,
                                           one-shot, no wait
    -> OpenCodeMachine.exe              <- a renamed powershell.exe copy = the
       -NoProfile -ExecutionPolicy        obvious Task Manager name (the
       Bypass -File <cfg>\               BasaltMonitor.exe trick); the supervisor
       opencode-machine.ps1
       children: opencode.exe serve --service   (the node's own server, :4097)
                 node.exe machine-worker.mjs    (the machines worker)
```

Rationale (all e2e-proven on basalt):
- A resident loop must not live in a closable console window — a bare
  powershell console under a Startup lnk can be closed and dies with
  `0xC000013A` (STATUS_CONTROL_C_EXIT). The hidden VBS wrapper is the proven
  answer; `wscript.exe` stays as a thin hidden host BY DESIGN.
- The supervisor owns the restart logic (the vbs no longer loops): per-child
  detection (process name + commandline), a per-child crash guard (5 rapid
  consecutive restarts -> stretch the interval to 60s + a loud log; reset
  after 60s of sustained uptime), a single-instance mutex
  (`Global\opencode-machine`), and one `.prev` rotation per log. Logs in
  `%LOCALAPPDATA%`: `opencode-server.log` (+ `.log.err`), `opencode-worker.log`
  (+ `.log.err` — the worker's `connected; hello sent` evidence),
  `opencode-machine.log` (the supervisor's own actions).
- Do **not** drop the `.vbs` itself into Startup.

The server exe is resolved **per start** (never cached): prefer the newest
desktop-app-bundled CLI — `%APPDATA%\rune-opencode\cli\*\opencode-cli.exe`,
newest `LastWriteTime` wins (version-dir names don't name-sort reliably) —
with npm `@opencode/cli` as fallback. Child detection adopts ANY
`opencode.exe` OR `opencode-cli.exe` process running `serve`, so the app's
own local server on :4097 (a detached `opencode-cli.exe serve --service`) is
adopted, not fought. Reason: the desktop app auto-updates its bundled CLI, so
the version always matches the app's "local server" expectation — running the
npm binary (v2.5.1) instead triggers the app's version-mismatch warning.

## Basalt provider auth — per-host credential store

Basalt (the fleet model server on Element-Windows, `:16394`) can run with
`--api-key-file <file>`; when that flag is active, every client must send
`Authorization: Bearer <key>` — unkeyed calls fail with
`AI.Error: missing or wrong API key` (401; observed 2026-12-11 after a Basalt
restart with the flag: hosts without the key broke mid-session).

opencode v2.5.1 does **not** read `auth.json` at runtime: credentials live in
its SQLite credential table (`opencode.db` in the data dir). The legacy file
`~/.local/share/opencode/auth.json` — entry
`element-win-strata: {"type": "api", "key": "<64-hex>"}` — is imported **once**
by migration `import_legacy_credentials`, on the host's first run. Seeding or
editing that file afterwards does nothing.

> Incident 2026-12-11 (Windows node): migration ran at the 07:31 boot, the key
> was seeded into `auth.json` at 11:40, and every Windows CLI/serve call still
> 401'd (`auth list` → "No authenticated integrations") while
> `curl -H "Authorization: Bearer <key>" /v1/models` returned 200 — curl
> validates the key, not the opencode integration. Never verify this fix by
> curl alone.

Seed an already-migrated host with the supported export/import (the export
file contains the secret: transfer out-of-band, delete after import):

```sh
# on a host that has it (e.g. element/WSL):
opencode auth export element-win-strata > basalt-auth-export.json
# on the target host:
opencode auth import basalt-auth-export.json   # → "Imported 1 credential"
opencode auth list   # → Basalt (Element-Windows)  stored
opencode run --model element-win-strata/qwen4-512k "Reply with OK."
```

Fresh-host shortcut: seed the legacy `auth.json` *before* the host's first-ever
opencode run and the one-time migration imports it (verify with `auth list`
anyway). The running serve picks an imported credential up with no restart.

The key is a secret: **never** in the shared dotfiles config (that is
non-secret by design — `wsl_outbound_opencode` copies config but never auth).

Fleet state 2026-12-11: Pistachio + cashew have carried the key since Dec 2;
element (WSL) verified stored + CLI OK; the Windows node was fixed the same
day via `auth import` (`auth list` + CLI verified); pine was seeded in the
same pass (curl-verified — re-verify with `auth list`, re-import if it 401s).
**Re-verified 2026-12-11 with `auth list` on all five hosts (Pistachio,
cashew, element, pine, Windows node): Basalt stored everywhere — pine
included.**
Candidate follow-up (design decision, not done): provisioning
(`wsl_outbound_opencode` / setup) could run `auth import` from an
out-of-band export during install — the `OPENCODE_HOME_KEY` constant
precedent shows fleet secrets can ride the install pass.

## Reset

- Unpair: home `opencode machine remove <name>`.
- Worker fresh: delete `~/.local/state/opencode/machine/`; restart the worker.
- Whole fleet: stop the `opencode-*` services, clear machine state home + peers,
  re-run an install pass, re-pair, restart workers.

## Pitfalls learned

- No `machine link` CLI; the join is redeemed by a Noise client (this repo's `pair.mjs`).
- Attach the join to the LAN serve: `--server http://127.0.0.1:4096` + `--url http://192.168.0.2:4096`,
  or `reach` is loopback-only and no peer can dial it.
- Consume the home's welcome message (first transport message after msg3) before
  the frame loop, or `JSON.parse` chokes on the machine name.
- `serve --service` with no `service.json` binds the default `127.0.0.1:49374`;
  with one it binds what the file says. The home MUST have a `service.json`
  (`0.0.0.0:4096` + password) — provision it from the docker secret.
- The home's `start` frame names an `outputFile` it reads back via `fs`; create
  that file (and its parent) before replying `started`, and implement `fs.read`.
- Never give a worker a `recv` timeout while waiting for home messages — it
  churns the link and the machine flaps offline. End on the socket closing.
- Run **one** worker per peer key: two instances (e.g. a manual run + the
  service) with the same key but different `instance` make the home replace the
  link and the machine flaps. A leftover process holding the same window as a
  fresh one must be killed (`taskkill /PID <pid> /T /F` on Windows).
- Windows can't run bare `.vbs` from Startup (association) — use a `.lnk` whose
  target is the `.vbs` (not `wscript.exe`, which just shows as "wscript.exe").
- Windows has no `sh` on `PATH`; prepend Git for Windows `usr\bin` (above).
- element (Windows) and element (WSL) must use different ports (mirrored IP).

## Service shapes per OS

How each OS family gets the `serve --service` + machines-worker pair (installed
by `app_opencode_service()` / `wsl_outbound_opencode()` in `setup/lib.sh`;
rules in `AGENTS.md`):

- **Linux/WSL** — `setup/systemd/user/opencode-serve.service` +
  `opencode-machine-worker.service`, installed to `~/.config/systemd/user/`
  and enabled, with `enable-linger` so they survive logout.
- **macOS** — the matching `setup/launchd/*.plist` agents (`KeepAlive`; the
  server runs bare — no caffeinate wrap, no `pmset disablesleep` pin: worker
  Macs sleep by design, WoL wake on demand).
- **Distrobox** — no user systemd, so only the config is written; a paired box
  auto-connects when opencode runs there (a Distrobox shares `$HOME`).
- **Windows** — provisioned from the WSL distro (`wsl_outbound_opencode`): the
  shared config is copied to `%USERPROFILE%\.config\opencode`, the CLI is kept
  current via npm, and ONE startup chain is launched at logon: Startup `.lnk`
  ("OpenCode Machine") -> hidden `.vbs` -> `OpenCodeMachine.exe` supervisor (a
  renamed powershell.exe copy) running the pair (its own `serve --service` +
  the machines worker) with crash-guarded restarts — one obvious Task Manager
  entry with the process tree under it, not scattered wscript/Bun/node (see
  §4). `wsl_ensure_host_loopback` also sets
  `[experimental] hostAddressLoopback=true` in `.wslconfig` so the Windows
  host can reach the distro's server at the shared LAN IP (mirrored-networking
  hairpin).

All opencode setup except the generic CLI binary is gated by `is_known_host`;
a device that is not ours is never touched.
