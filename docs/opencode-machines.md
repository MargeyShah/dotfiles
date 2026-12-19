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

## cashew-ctr — ephemeral container worker (v1, manual)

First container worker: an ephemeral podman container on cashew (Bazzite)
running `machine-worker.mjs` under its OWN machine name (`cashew-ctr`) with a
FRESH Ed25519 key — separate from the bare `cashew` host worker. Two workers,
two keys, two names: no flap risk (two workers sharing one key make the home
replace the link and the machine flap — "Pitfalls"), reversible by
construction (stop the container, the machine drops).

Design constraints (owner-approved, v1):

- BUILD/TEST only — no deploy key yet, no clone auth; trivial jobs only.
  Pushes/signing stay on the host.
- Ephemeral: `--rm`, NO volume mounts; the identity seed is injected via
  stdin at run time; nothing persists inside the container.
- Image built ONCE on the target host (persists for reuse); per-project
  dep images exist since 2026-12-19 (`project-image.sh`; §Files).
- lib.sh wiring EXISTS since 2026-12-19 (opt-in `OC_CONTAINER_WORKER=<name>`
  → provision.sh; §Files). cashew stays manual until its podman live
  verification window (asleep at wiring time).

### Files (repo)

- `setup/opencode/container-worker/Dockerfile` — `node:22-slim` base
  (node ≥ 22 = global WebSocket; `machine-worker.mjs` needs nothing else).
  The build context MUST be `setup/opencode/` (machine-worker.mjs lives
  there, one level up from the Dockerfile).
- `setup/opencode/container-worker/entrypoint.sh` — stages the seed from
  stdin (raw 32 bytes, or base64/base64url of them) into a 600 temp file
  inside the container, then execs `machine-worker.mjs` with the
  `KEY_FILE`/`HOME_KEY`/`HOME_URL` env overrides (machine-worker.mjs:56-60 —
  the entire identity rides as injected secrets; no opencode install, no
  data dir).
- `setup/opencode/machine-worker.mjs` (shared with native workers) —
  idle backstop, opt-in: `BACKSTOP_TOUCH=<path>` rewrites an activity
  file on EVERY inbound message (job start/exit/stdin, fs ops);
  `BACKSTOP_IDLE_MINUTES=<n>` exits 0 once it is stale AND no job
  child is running (idle self-stop: `--rm` cleans up, the host unit
  and its sleep guard release = automated suspend-on-done). Reaping is
  job-aware — a long silent job (builds emit no inbound frames) is
  never reaped mid-run. Native workers set neither env var →
  behavior unchanged. Verified 2026-12-19 (pine-ctr dead-URL test:
  exit 0 at ~75s on a 1-min setting, container removed itself).
- `setup/opencode/container-worker/provision.sh` — idempotent per-host
  provisioning (lib.sh opt-in: `OC_CONTAINER_WORKER=<name>`): seed (node
  ≥22, openssl fallback), build-once image (runtime auto-detect
  container/podman/docker, absolute-path resolution for ssh PATH gaps),
  per-OS unit install (templates `oc-worker.plist.template` /
  `oc-worker.service.template`; sleep guard + backstop env), `--image`
  override (per-project dep images via project-image.sh), owner-setup
  summary (sudoers/linger/wake-api seed). `--check`/`--dry-run` included;
  Linux guard = `systemd-inhibit --mode=DELAY` (block mode needs polkit
  auth_admin — denied in headless user units; delay needs no auth and
  yields to an explicit owner sleep). Docker runtime: the unit's docker
  calls run under setuid `sg docker -c` (a user manager started before
  `usermod -aG docker` carries stale groups — SupplementaryGroups= dies
  216/GROUP; sg switches from the group DB regardless) + a docker-group
  membership prerequisite check.
  pairing stays a separate step (short-TTL join). Verified 2026-12-19:
  ubuntu:26.04 container (seed gen + podman image build + degraded unit
  install + idempotency ×2 + dead-URL backstop e2e exit 0) and Pine
  real-host READY (unit renamed to the full-name convention and
  provisioned by provision.sh itself).
- `setup/opencode/container-worker/project-image.sh` — per-project
  dependency images on top of the worker base: `oc-worker-proj-<slug>:
  <dep-hash>` (hash = sha256/12 over the lockfiles; image keyed to the
  lockfile STATE). Build-once per hash (skip when the tag exists);
  `--list` prints repo:tag; `--prune --project <dir>...` keeps the
  listed projects' CURRENT tags and removes stale ones — the base image
  is never touched (owner rule: ASK before base). v1 language: node
  (the base is node-only; python gives a clear v1 error + extension
  point). Verified on pine-ctr 2026-12-19 (build/skip/prune/error paths)
  AND cashew 2026-12-19 (podman 6.2.1, full matrix — caught+fixed the
  localhost/ tag-normalization gap, HEAL-20261219-q3z).
- `setup/opencode/container-worker/pair.mjs` — headless join redemption
  (implements `Link.dial` from `core/src/machine/link.ts`: Noise XX, msg3
  flag=1 + join secret; prints `WELCOME <name>`). §2's `pair.mjs` was never
  committed to this repo; v1 ships it here. The join string is single-use
  and short-TTL (~15 min): pass it via stdin (`-`) so it never lands in
  argv/shell history.

### Seed convention (cashew)

`~/.config/opencode/seeds/<name>` — dir 700, file 600 (`cashew-ctr` first).
Why: `~/docker/secrets` does not exist on Bazzite boxes;
`~/.config/opencode` is cashew's established opencode state dir
(machines.json, serve.env, service.json) and is NOT a git repo, so seeds stay
out of git by construction; and the location is deliberately SEPARATE from
the bare worker's `~/.local/state/opencode/machine/` — the documented
whole-worker reset (§"Reset") must not wipe container seeds. The seed never
enters the image.

### Pairing (once per container identity)

On the home (Pistachio):

```sh
PW=$(grep -oP '(?<=^OPENCODE_SERVER_PASSWORD=).*' ~/.config/opencode/serve.env)
OPENCODE_SERVER_PASSWORD=$PW ~/.opencode/bin/opencode --server http://127.0.0.1:4096 \
    machine add cashew-ctr --replace --url http://192.168.0.2:4096   # -> ocjoin_…
```

Generate the seed FIRST — pair.mjs READS an existing seed file (it does
not generate one; ENOENT crash otherwise — HEAL-20261219-k9r). Any
node ≥ 22 (global WebSocket); on Pine the nvm one
(~/.nvm/versions/node/v26.13.1/bin/node) — not on the ssh default PATH:

```sh
ssh <host> 'mkdir -p ~/.config/opencode/seeds && chmod 700 ~/.config/opencode/seeds && node -e '\''
const c = require("crypto"), f = require("fs");
const { privateKey } = c.generateKeyPairSync("ed25519");
f.writeFileSync(process.argv[1],
  privateKey.export({ type: "pkcs8", format: "der" }).subarray(-32), { mode: 0o600 });
'\'' ~/.config/opencode/seeds/<name>'
```

Redeem on the target host with the container's seed (join via stdin):

```sh
printf %s "$OCJOIN" | ssh cashew \
  'node /tmp/oc-worker-build/container-worker/pair.mjs - ~/.config/opencode/seeds/cashew-ctr'
# -> WELCOME cashew-ctr
```

Notes: the join's `reach` already carries the full ws link URL
(`ws://192.168.0.2:4096/api/experimental/machine/link`) — pair.mjs dials it
directly (an http(s) reach would be converted + the link path appended).
After `WELCOME`, every later dial is key-identity-only (flag=0 + 32 zero
bytes): a stable per-container seed means ZERO re-pairing per start — proven
across repeated container restarts during the first loop proof; fresh state
= full join dance. ONE worker per key.

### Build (once per target host)

cashew's runtime: **podman rootless is the real runtime** (the `docker` CLI
is the podman-docker shim; `podman info` → `rootless: true`).

```sh
# context = setup/opencode/ (repo root) — stage the two inputs on the target:
ssh cashew 'mkdir -p /tmp/oc-worker-build/container-worker'
scp setup/opencode/machine-worker.mjs cashew:/tmp/oc-worker-build/
scp setup/opencode/container-worker/{Dockerfile,entrypoint.sh,pair.mjs} \
    cashew:/tmp/oc-worker-build/container-worker/
ssh cashew 'cd /tmp/oc-worker-build && podman build -t oc-worker-base:latest -f container-worker/Dockerfile .'
```

Image tag `oc-worker-base:latest` — build-once semantics; the image persists
across runs (232 MB on cashew, node:22-slim base).

### Run (guarded — container up = machine awake)

cashew idle-suspends ~15 min after every resume (mechanism below), so the
run holds a systemd sleep inhibitor tied to the container's lifetime.
Headless `systemd-inhibit` over ssh is REFUSED by polkit ("interactive
authentication has not been enabled"), but via `systemd-run --user` it is
accepted — the guard runs as a transient user unit:

```sh
ssh cashew '
INHIBIT=$(command -v systemd-inhibit)
systemd-run --user --unit=oc-worker-ctr --collect -- "$INHIBIT" \
  --what=sleep --mode=block --who=oc-worker --why="cashew-ctr job window" \
  /bin/sh -c "cat /home/margey/.config/opencode/seeds/cashew-ctr |
    podman run -i --rm --name oc-worker-cashew-ctr \
      -e HOME_URL=ws://192.168.0.2:4096/api/experimental/machine/link \
      -e HOME_KEY=RrFIVnqIFZ9UHl0Ama6nDqq-jd8vN1ZCtHTHBbbz0JA \
      -e BACKSTOP_TOUCH=/tmp/oc-activity -e BACKSTOP_IDLE_MINUTES=15 \
      oc-worker-base"'
```

- `podman run -i` (attached): `podman run -di` (detached) does NOT forward
  piped stdin — the entrypoint's seed read blocks forever (observed).
- Guard semantics: unit up = inhibitor held = machine guarded awake;
  `systemctl --user stop oc-worker-ctr` = container stopped + guard
  released = free to idle-sleep (or explicit sleepy). Matches
  suspend-on-done. Stopping the unit does NOT always reap the container
  (killing the podman CLI leaves it orphaned) — follow with
  `podman rm -f oc-worker-cashew-ctr` if `podman ps -a` still lists it.
- Verify registration: `/run/systemd/inhibit/<n>` files (WHO=oc-worker,
  MODE=block, PID = unit main) — `loginctl list-inhibitors` over ssh printed
  empty even while registered; check the dir.

### cashew sleep mechanism + guard verification (2026-12-18)

- Mechanism: s2idle suspend ~15 min after every resume (journal: `Reached
  target sleep.target` + `PM: suspend entry (s2idle)`; e.g. 17:58:34 resume
  → 18:13:36 suspend = 15:02 later, despite continuous ssh activity — the
  idle detector is seat-based; ssh does not reset it). NOT
  gnome-settings-daemon (not installed on cashew — schema absent, so the
  gsettings fallback is unavailable here), NOT logind `IdleAction` (unset);
  the initiator is not visible in the journal (seat session: sddm →
  `gamescope-session-plus` on a NUC13RNGi9; `steamos-powerbuttond` runs but
  only debounces wake events).
- Guard: `systemd-inhibit --what=sleep --mode=block` via `systemd-run --user`
  (registered in `/run/systemd/inhibit/`, PID = unit main process).
- Empirical verification: guard started 18:41:34; the unguarded cycle
  predicts suspend ~18:56:01 (last resume 18:40:59 + 15:02); at 18:58:04 —
  2 min past prediction — ZERO suspend entries since guard start and the
  machine was still ssh-able. The inhibitor blocks the mechanism.
- Mid-run timeline evidence (same day): wakes/resumes 17:58:34, 18:23:59
  (WoL), 18:40:59; suspends 17:51:14, 18:13:36 — the machine sleeps between
  job windows unless guarded.

### Operational caveats (cashew host)

- **igc NIC resets**: cashew's Intel I225 (`igc`, enp5s0) periodically drops
  the link (`Timeout reading IGC_PTM_STAT register` → renegotiation;
  observed 17:04, 17:36, 17:58, 18:24, 18:40) — kills worker TCP links and
  makes ssh unreachable ("No route to host"). Workers self-heal (3 s
  reconnect after the close event) when the link returns; while asleep,
  dials fail until wake-api WoL (~10 s). Owner-level hardware/driver issue —
  not fixed here.
- **Zombie links after harsh flaps**: a worker whose TCP dies without a
  close event stays ESTAB-but-dead (home sees offline; the worker never
  notices — by design there is no recv timeout). Recovery: restart the
  worker (`systemctl --user restart opencode-machine-worker.service`) or
  re-run the container unit.
- **Home-side workdir-creation bug (v2.5.1)**: a machine shell job whose
  workdir does NOT exist on the machine (`<machine>:/tmp/new-dir`) drops the
  worker link ("Lost connection to <machine>") — reproduced 5/5 on both
  cashew and cashew-ctr; the workdir is never created. Jobs with an EXISTING
  workdir work on both machines. File tools (read/write) via machine paths
  work. Workaround — OWNER-APPROVED convention (2026-12-18): existing dir +
  `mkdir -p` inside the command; do not pass nonexistent workdirs (mirrored
  in AGENTS.md → Work allocation). Upstream issue candidate.

### Suspend-on-done (the loop end)

1. `systemctl --user stop oc-worker-ctr` + `podman rm -f oc-worker-cashew-ctr`
   (container gone via --rm, guard released).
2. Explicit sleep: `POST http://localhost:8086/sleep/cashew` (wake-api) —
   **blocked, two owner-side pieces** (as of 2026-12-18 21:47):
   - the wake-api container cannot ssh to cashew: its identity file
     `/data/id_ed25519_wakeapi` is missing inside the container →
     `Permission denied (publickey…)` → honest 502 `sleep-failed` (WoL wake
     works without ssh, which is why wake is unaffected);
   - behind that, cashew's sudoers NOPASSWD line for
     `/usr/bin/systemctl suspend` is still pending (`sudo -n true` demands a
     password).
   Until both land the machine is left UP: the guard keeps it awake while
   the container runs; after the container stops it idle-sleeps on its own
   ~15 min later. Do not fake the sleep.

### First loop proof (2026-12-18)

- Pairing: `WELCOME cashew-ctr` (identity `94BQ97qT…Jg`, 32-byte seed on
  cashew). Re-pairing never needed across container restarts.
- Both workers online simultaneously, no flap: `cashew` (bare, bun, systemd
  --user) + `cashew-ctr` (container, node 22, podman rootless) —
  `machine list` → both `online linux/x64 v0.2.0 websocket`.
- Work through machine paths: shell job `cashew-ctr:/tmp` ran INSIDE the
  container (`uname -a` = container id `f9ee2ae53687` + Bazzite kernel
  7.3.6-ogc4.1.fc45); file write+read round trip
  `cashew-ctr:/tmp/oc-worker-probe.txt`; bare `cashew:/tmp` control job OK.
- Loop end: container stopped + guard released + sleepy attempt (honest 502,
  two owner-side blockers above) — machine left UP, bare worker undisturbed.

### Next increments (not in v1)

- Per-project base images — MECHANISM DONE 2026-12-19
  (`project-image.sh`: dep-hash tagging `oc-worker-proj-<slug>:<hash>`,
  build-once skip per hash, prune that keeps a listed project's current
  tag and NEVER touches the base — owner rule; `provision.sh --image`
  integration). Verified on pine-ctr: build, skip, prune stale-vs-current,
  python-v1 clear error (base is node-only). cashew VERIFIED 2026-12-19
  (podman 6.2.1, full matrix; localhost/ normalization fix filed).
  Open: usage model (which project gets which worker) + full design
  write-up — owner.
- Deploy key for clone auth — DESIGN DONE 2026-12-19 (section
  "Deploy keys for container workers"; security-reviewed 2026-12-19,
  all findings incorporated): per-(worker,repo) ed25519 keys (GitHub
  deploy keys are single-repo), machine-verified read-only
  registration, binary-safe versioned blob injection, pinned GitHub
  host keys, honest in-container exfil boundary, zero-downtime
  rotation. Implementation = v2 increment, triggered by the first
  private-clone job. v1 stays build/test-only; pushes stay on the
  host.
- Idle-backstop timer — KIT DONE 2026-12-19 (machine-worker.mjs
  BACKSTOP_* env vars, verified; §Files). Per-host wiring: cashew =
  §Run example carries the env vars (applies at the next run — the
  idle self-stop releases the unit → guard releases → cashew free to
  sleep); pine = DONE (wired 2026-12-19: KeepAlive dict
  {SuccessfulExit=false} — throwaway-plist-verified: exit 0 does not
  restart, non-zero does; BACKSTOP_IDLE_MINUTES=15; §pine-ctr);
  pistachio-ctr = at build time.
- ~~lib.sh automation~~ — DONE 2026-12-19 (provision.sh + opt-in
  OC_CONTAINER_WORKER wiring; guard + owner-setup pass ride along).
  Remaining: cashew podman live verification (asleep at wiring time) +
  pistachio-ctr dogfood (blocked on docker access).
- Root-level guard once sudoers exists (sudo inhibit/mask), replacing the
  user-unit workaround.
- Upstream: home-side workdir-creation link drop (repro above).

## pine-ctr — Apple container worker on Pine (VERIFIED 2026-12-19)

Second container worker: Apple container on Pine (macOS 26.7.3, arm64),
same ephemeral pattern as cashew-ctr — image/seed/pairing flow shared
(§cashew-ctr), Apple-specific deltas below. Owner decision: keep the
Homebrew install — brew 1.8.0 == GitHub release 1.8.0 (compared;
"same version → stick with brew"), no pkg migration.

Verified specifics:

- Runtime: `brew install container` (homebrew-core, bottled) →
  `container system kernel set --recommended` (kata-static 4.3.1
  arm64) → `container system start`. CLI differs from docker/podman:
  `list/ls` (NO `ps`), `delete/rm`, `logs`, `kill`. A `buildkit` shim
  container (ghcr.io/apple/container-builder-shim/builder) runs
  persistently after any `container build` — normal, leave it.
- Image: `oc-worker-base:latest` built ONCE on Pine from the repo kit
  (`cd setup/opencode && container build -t oc-worker-base:latest -f
  container-worker/Dockerfile .`); Apple normalizes the tag to
  docker.io/library/oc-worker-base:latest.
- Seed: `~/.config/opencode/seeds/pine-ctr` (dir 700, file 600, raw
  32B) — generated BEFORE pairing (§Pairing generation step) with the
  nvm node (v26.13.1 — not on the ssh default PATH). Identity pub
  3Jy1bDzvzK0YGpfSo9hJeiFrKtGClJ7KgxSWRCQGznI; join redeemed →
  WELCOME pine-ctr. HOME_KEY RrFIVnqIFZ9UHl0Ama6nDqq-jd8vN1ZCtHTB
  Bbbz0JA — derived from the home key (PKCS8 wrapper → SPKI tail →
  base64url), cross-checked equal to the cashew-ctr value.
- Unit: launchd `com.margeyshah.opencode-machine-worker-pine-ctr`
  (renamed from `...worker-ctr` 2026-12-19 — convention: the FULL worker
  name, unique labels for multi-worker hosts), installed by provision.sh
  (dogfood): sh -c wrapper = `container kill` +
  `container delete` pre-clean (name-collision safety for KeepAlive
  restarts), then `cat seed | container run -i --rm --name
  oc-worker-pine-ctr -e HOME_URL=… -e HOME_KEY=… oc-worker-base`;
  RunAtLoad + KeepAlive; log ~/Library/Logs/oc-worker-pine-ctr.log.
  NO sleep guard — Pine sleeps by design (WoL wake on demand); the
  container VM suspends with the host and the worker re-dials on wake
  (machine-worker reconnect logic). Backstop WIRED 2026-12-19: the
  wrapper carries `-e BACKSTOP_TOUCH=/tmp/oc-activity
  -e BACKSTOP_IDLE_MINUTES=15`, and KeepAlive is the dict
  `{SuccessfulExit = false}` — semantics verified with throwaway
  plists: exit 0 → one run, unit ends (idle self-stop, no churn);
  non-zero exit → throttled restart (crash recovery). On-demand
  restart after an idle stop:
  `launchctl kickstart gui/$(id -u)/com.margeyshah.opencode-machine-worker-pine-ctr`
  (bootstrap the plist if the unit has ended). Image note: rebuilt
  2026-12-19 with the FINAL kit — job-aware reaping (digest
  d7372744e3af); rebuild after any kit change (build-once semantics).
- Loop proof 2026-12-19: machine list shows `pine-ctr online
  (linux/arm64 v0.2.0 websocket)` alongside native `pine
  (darwin/arm64)`; shell job ran IN the container (hostname
  oc-worker-pine-ctr, Debian 12 bookworm aarch64, node v22.24.0;
  workdir /tmp + mkdir-in-command convention); file round-trip via
  machine paths OK. One wrapper restart within the first ~2 min
  (cause not isolated — pid churn stopped, log stable since; watch,
  don't chase).
- Incident note: the NATIVE pine worker took a SIGTERM mid-session
  (source unknown); launchd KeepAlive self-recovered and the link
  re-dialed within ~1 min — the zombie-link kickstart was NOT needed
  this time.

## pistachio-ctr — container worker on the home host (VERIFIED 2026-12-19)

Provisioned with the kit (`provision.sh --name pistachio-ctr`; runtime
docker) — the home server's own container worker: job isolation, RAM
shared with the host (no relief — §Work allocation). Differences from the
pine-ctr/cashew-ctr shape:

- **Same host as home**: the worker dials the home server on THIS host.
  ufw INPUT policy DROP needs an explicit rule for the container bridge:
  `ufw allow from 172.17.0.0/24 to any port 4096 proto tcp` (rule 26;
  LAN + 172.23.0.0/24 were already allowed, rules 24/25). Container->host
  is local delivery (INPUT), NOT FORWARD — the egress path that already
  worked. HEAL-20261219-w9p; uninstall path: docs/host-change-log.md.
- **Docker-runtime unit quirks** (HEAL-20261219-r7k/-t2m, fixed in kit
  d8233cc): sleep guard = `systemd-inhibit --mode=delay` (block mode needs
  polkit auth_admin — denied in headless user units; delay needs no auth
  and yields to an explicit owner sleep); docker calls run under setuid
  `sg docker -c` (a user manager started before `usermod -aG docker`
  carries stale groups; SupplementaryGroups dies 216/GROUP — sg switches
  from the group DB regardless).
- **Never sleeps** (owner note 2026-12-19 — it is the server): the guard
  is a harmless no-op here; the 15-min idle backstop still applies
  (suspend-on-DONE = the container exits, the unit ends cleanly).
- Pairing: `machine add pistachio-ctr --replace --url http://192.168.0.2:4096`
  + `node pair.mjs <ocjoin> ~/.config/opencode/seeds/pistachio-ctr`.
  Verified: online + job round-trip (x86_64 node v22.24.0, Debian bookworm).

## Deploy keys for container workers — DESIGN (v2 increment, NOT implemented)

v1 container workers are BUILD/TEST only with NO clone auth; pushes and
signing stay on the host. This section is the design for the increment
that adds READ-ONLY clone auth for build/test repos. Implementation
trigger: the first build/test job that must clone a private repo. Zero
key material lives in this repo or doc (Art. 7).

Security review 2026-12-19 (security-expert, live GitHub docs): 2 major
+ 3 minor + 2 nit — ALL incorporated below (per-(worker,repo) key
model, explicit in-container exfil boundary, pinned host keys, binary-
safe blob framing spec, machine-verified read-only registration,
reordered zero-downtime rotation).

### Key model — one keypair per (worker, repo)

- GitHub constraint (live docs, 2026): a deploy key grants access to a
  SINGLE repository — "You can't reuse a deploy key for multiple
  repositories." The one-key-per-worker model therefore CANNOT cover a
  worker that clones more than one private repo. PRE-IMPLEMENTATION
  CHECK (do not trust the doc sentence alone): create a test key on
  repo A, attempt registration on repo B, observe the rejection.
- ONE fresh ed25519 keypair per (worker, repo) pair — unique per pair,
  never shared across workers or repos (the fleet "one key per
  identity" convention, extended to (worker, repo) identities). NOT the
  mesh key, NOT the host GIT key.
- Host path: `~/.config/opencode/deploy-keys/<worker>/<repo-slug>`
  (dirs 700, files 600 — the seed convention's sibling; deliberately
  NOT under `~/.ssh`: runtime-injected container credentials, not host
  ssh identities). FILE FORMAT: OpenSSH private key text — `ssh-keygen
  -t ed25519 -f <path> -N "" -C "oc-deploy <worker>/<repo-slug> <date>"`
  (`ssh -i` requires the OpenSSH format; the raw-32B seed format does
  NOT apply here).
- NEVER registered as an account SSH key or a signing key; never used
  for commit signing. `IdentitiesOnly yes` is mandatory wherever the
  key is offered (fleet-crypto rule — without it the agent offers other
  keys and auth lands on the wrong identity).

### Registration — read-only is machine-verified, not a checkbox

- Create via the REST API: `POST /repos/{owner}/{repo}/keys` with
  `read_only: true` set EXPLICITLY (the UI checkbox is not a control;
  a write deploy key "can perform the same actions as admin access").
- VERIFY every registration: `GET /repos/{owner}/{repo}/keys/{id}` →
  assert `read_only: true`. Any `read_only: false` is a provisioning
  bug: alert + delete + recreate. The read-only guarantee is
  machine-checkable, never assumed.

### Runtime injection — versioned stdin blob (fully specified)

The container is `--rm`, no volumes — keys cannot persist inside it.
Options weighed:

- **A (chosen): versioned stdin blob.** The unit wrapper pipes one
  stdin stream; the entrypoint parses:
  - MAGIC: the exact 18-byte ASCII `#oc-worker-blob-v2` at offset 0 —
    checked BEFORE the v1 size/base64 logic (v1 accepts raw 32B *or*
    base64, not just raw). Magic collision with a random 32B seed is
    ~2^-144 — negligible; the offset-0 exact-match ordering is what
    makes it safe.
  - RECORDS (after magic): SELF-DELIMITING — no length prefixes, no
    framing tool. Record 1 = the worker seed: exactly the next 32
    bytes (fixed size = zero ambiguity even though the bytes are
    arbitrary binary, incl `\n`/`#`). Records 2..N+1 = the deploy
    keys: OpenSSH private-key TEXT, self-delimiting via their
    `-----BEGIN/END OPENSSH PRIVATE KEY-----` markers, one per repo
    the worker clones. The producer stays pure POSIX (no binary
    escapes, no python/node guarantee on the host PATH) — length-
    prefixed framing was rejected exactly because its producer needs
    binary arithmetic the fleet hosts cannot reliably run.
  - PARSE SIDE: entrypoint v2 (sh reads the magic + the fixed 32B
    seed via head/dd — binary-safe; the remainder goes to a node
    parser — node is in-image — for the BEGIN/END key scan).
  - FAIL-CLOSED: truncated blob, seed short of 32 bytes, a malformed
    or unclosed key block, or trailing garbage after the last END →
    exit 1. Never stage a partial key.
  - Backward compatible: no magic → the v1 path unchanged (existing
    units keep working). UPGRADE ORDER: rebuild the image (v2
    entrypoint) BEFORE upgrading the wrapper — a v2 blob into a v1
    entrypoint fails closed at the 32B check, but under
    `Restart=on-failure` that is a throttled restart loop.
- Wrapper composition: the producer is a subshell —
  `( printf '%s' '#oc-worker-blob-v2'; cat "$SEED" "$DEPLOYKEY_1"
  ... "$DEPLOYKEY_N"; ) | runtime run -i` — printf emits the literal
  magic, cat streams the raw records; NOTHING else touches the stream.
  Traps named: a naive `cat $SEED | cat $DEPLOYKEY | run` DROPS THE
  SEED (the second cat ignores stdin), and a BARE `cat $SEED $KEYS`
  emits an unframed concatenation (no magic → the v2 entrypoint falls
  through to the v1 path → base64 garbage → fail-closed exit →
  restart loop) — the literal command above is the ONLY correct
  composition for this format. Three render surfaces must stay in
  sync when implemented: `provision.sh run_cmd_str`,
  `oc-worker.service.template` (`__SEED__` placeholder),
  `oc-worker.plist.template` (currently hardcodes the seed path —
  unify it onto a `__SEED__` placeholder).
- B (rejected): env var carrying the base64 key — env is readable via
  `/proc/<pid>/environ`; the seed channel deliberately keeps PRIVATE
  material out of env (HOME_KEY is a PUBLIC key — fine).
- C (rejected): per-job injection via the job frame's env — same /proc
  exposure plus a protocol change for no gain.

Staged inside the container exactly like the seed: 600 temp files —
`KEY_FILE` (v1 pattern) plus one `DEPLOY_KEY_FILE_<repo-slug>` per key
(PATHS in env, material in the files; gone with `--rm`).

### Job-side usage — pinned GitHub host keys (no TOFU)

- Only JOBS use the keys (the worker process itself never does). A job
  that clones runs git with:
  `GIT_SSH_COMMAND="ssh -i <keyfile> -o IdentitiesOnly=yes
  -o UserKnownHostsFile=/worker/known_hosts.github
  -o StrictHostKeyChecking=yes"`.
- `/worker/known_hosts.github` = GitHub's PUBLISHED SSH host keys
  (public, stable), baked into the image at the v2 build — no
  `accept-new` TOFU (an egress MITM could otherwise serve a malicious
  repo whose build code then runs in the container).
- ROTATION FAILURE MODE (by design): GitHub's host keys rotate/add
  over time — a stale baked file makes clones FAIL LOUDLY (correct)
  until the image is rebuilt with refreshed keys (fetch `ssh_keys`
  from `api.github.com/meta`). NEVER "fix" clone failures by
  re-enabling `accept-new` — that silently regresses this control.

### Threat model — honest boundaries

- Worker-host compromise hands the attacker the seed + every deploy key
  of that worker. Blast radius: READ access to the registered
  build/test repos only — no push, no signing, no account scope. The
  seed already carries the same host-compromise exposure; this
  increment adds read-only repo access to an existing boundary.
- IN-CONTAINER CODE EXECUTION (the boundary v1 already had, stated
  explicitly): every job — including third-party build/test code or a
  poisoned dependency from the repo being built — runs as ROOT in the
  same container as the staged secrets (no `USER` drop; the base is
  `node:22-slim`), inherits `KEY_FILE`/`DEPLOY_KEY_FILE_*` via env
  (jobs spawn with `{...process.env, ...msg.env}`), can read the
  staged files (mode 600 protects nothing against a same-uid reader),
  and can EXFILTRATE them over the container's network egress. A key
  that leaves the container persists in the attacker's hands — the
  container-FS "never persists past --rm" guarantee does NOT cover
  exfil. Mitigations: keys are read-only + repo-scoped (limits what an
  exfil enables); GitHub-side deploy-key deletion invalidates any
  exfiltrated copy globally (the public key is killed), so revocation
  remains effective after exfil. Optional hardening (noted, not
  v2-required): run jobs as a non-root uid; scrub `KEY_FILE`/
  `DEPLOY_KEY_FILE_*` from the job env (pass paths only to clone jobs
  via `msg.env`).
- Repo-scope discipline: keys go ONLY on build/test repos;
  production/deploy repos never carry a worker deploy key.
- Container-FS guarantees that DO hold: the key never enters the image
  (Dockerfile copies only the worker kit); staging temps die with
  `--rm`; nothing is committed (this section carries zero key
  material — design text only).

### Revocation + rotation (zero-downtime order)

- Revocation: GitHub per repo (keys are per-repo): Settings → Deploy
  keys → delete, or `gh api DELETE /repos/{owner}/{repo}/keys/{id}`
  with a repo-admin token — deploy keys are repo-scoped; the fleet
  rule "register AS the account, never via the main gh token" applies
  when the repo belongs to another account. Host: remove
  `deploy-keys/<worker>/<repo-slug>`. The container never persists the
  key (modulo the exfil boundary above — GitHub-side deletion is what
  covers exfil).
- Rotation (re-inject BEFORE delete — the old order left a live
  container unable to clone between "delete old" and "next run"):
  1. generate the fresh keypair; 2. register it (read_only:true +
  verify); 3. restart the worker (re-injects the new key); 4. verify a
  clone with the new key; 5. THEN delete the old key on GitHub + host.

### Explicit non-goals

Push from workers; signing from workers; deploy-key sharing across
workers OR repos (now also a GitHub constraint); `~/.ssh` placement;
fine-grained PATs (token lifecycle + scope sprawl vs the fleet's
SSH-key convention).
