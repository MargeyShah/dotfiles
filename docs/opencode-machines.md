# OpenCode machines (fleet pairing + worker daemon)

Current-state reference for the OpenCode machines fleet. The **home is Pistachio** — the one managed `opencode serve` the mesh cares about, fronted by Traefik at `oc.margeyshah.com`; every other fleet host runs
a peer **worker** that dials it plus its own local app server. Three **container workers** (`cashew-ctr`, `pine-ctr`, `pistachio-ctr`) run the same worker daemon in ephemeral containers with their own
identities. A paired machine is `online` only while its worker holds a live link to the home. The routing/wake/handoff rules are enforced by plugins (`fleet-guard`, `fleet-wake`, `fleet-handoff`, `fleet-attrib`
in `dotfiles/.config/opencode/plugins/`) and the installers reconcile edge cases automatically; history lives in `docs/opencode-heals.md` + git log (referenced by ID here). Treat the wire protocol as resettable
— it moves between releases.

## Version floor (latest, not below 2.6.7)

opencode is installed latest but not below **2.6.7** (`OPENCODE_MIN_VERSION` in
`setup/lib.sh`, `opencode_min_version` in `ansible/group_vars/all.yml`): both
installers probe the installed version and reinstall latest only when the
binary is missing or below the floor, so a host already at/above the floor is
unchanged. The MagnetAPI cloud provider uses the anthropic-compatible provider
(`@opencode/ai/providers/anthropic-compatible`, Messages route
`/v1/messages`); the Responses route 400s tool continuations, so multi-tool
loops pass only on opencode >= 2.6.7.

## Cloud (MagnetAPI) agent set

A duplicate `cloud` + `cloud-*` agent set (cloud, cloud-fixer, cloud-oracle,
cloud-explorer, cloud-designer, cloud-design-expert, cloud-security-expert,
cloud-librarian, cloud-council, cloud-observer) sits alongside the root set in
`dotfiles/.config/opencode/oh-my-opencode-slim.json`, with a `cloud` preset
that remaps the root agent names onto `magnetapi/*` models. Root/default
agents are unchanged and self-hosted (`element-win-strata/muse-glimmer-512k`;
`default_agent` stays `orchestrator`). `cloud` is `mode: primary`
(`agent.cloud` in `opencode.json`) — shift-tab selectable — and delegates to
the `cloud-*` specialists. The `magnetapi` provider in `opencode.json` uses
`@opencode/ai/providers/anthropic-compatible` at
`https://api.magnetapi.org/v1`, with the key from the env `MAGNET_API_KEY`
(never committed; per-host `~/.config/opencode/serve.env` chmod 600, Pine's
launchd plist, or Windows user env). Opt in by selecting `cloud`, or by
applying the `cloud` preset; root agents are unaffected either way. Adding a
cloud model means adding it to the `magnetapi` provider's `models` list —
see the `new-model` skill.

Claude-family `magnetapi` models must additionally carry
`compatibility.supportsThinkingBlockBinding: false`. MagnetAPI rejects
Anthropic's `block_binding` field, which the `@opencode/ai` adapter
auto-injects for Claude model IDs at v5.1+ (plus the
`thinking-binding-controls-2026-08-01` beta header) — otherwise every Claude
request 400s on a generic `invalid_request_error` (fixed in commit d9b942e).
Non-Claude families (GPT/Gemini/DeepSeek/GLM/Astra) need nothing here.

The plugin treats custom agents as subagents for default permissions
(`applyDefaultPermissions` with `isPrimary=false`: `task` → `subagent` deny,
`question` deny, and skills/MCP namespaces deny via `TASK_NO_NESTED_DISPATCH`),
so `agents.cloud` carries explicit `task`/`question`/`task_cancel`/`task_reply`/
`task_status`/`acp_run`/`interview_submit_state` allows, `skills: ["*"]` and
`mcps: ["*", "!context7"]` to give it orchestrator-equivalent delegation while
keeping `edit` deny; without them the cloud orchestrator has no `subagent`
tool. `wait_for_user` and `marketplace_*` stay plugin-forced deny for
non-builtin primaries (known minor parity gap).

## Fleet

| Host | OS | role | worker runtime |
|---|---|---|---|
| Pistachio | linux | **home** — the one managed `opencode serve` (`0.0.0.0:4096`, Traefik `oc.margeyshah.com`) | — |
| cashew | linux | worker + its own app server (`0.0.0.0:4096`) | bun (`~/.bun/bin/bun`) |
| element | WSL | worker + its own app server (`0.0.0.0:4096`) | bun |
| element (Windows) | Windows | worker + its own app server (`0.0.0.0:4097`) | node (`node.exe`) |
| Pine | macOS | worker + its own app server (`0.0.0.0:4096`) | bun |

element (Windows) uses `:4097` because it shares the mirrored LAN IP with the WSL distro — two nodes cannot share a port (AGENTS.md "WSL fleet boxes").

## 0. The home's managed server (one server, no stray `:49374`)

The home runs **one** server, as the CLI's managed background service:

- `~/.config/systemd/user/opencode-serve.service` → `ExecStart=%h/.opencode/bin/opencode serve --service`, with `EnvironmentFile=-%h/.config/opencode/serve.env` (`OPENCODE_FLAGS=machines`).
- `serve --service` reads `~/.config/opencode/service.json` (`{"hostname":"0.0.0.0","port":4096,"password":"<pw>"}`, mode 600) and writes the registration `~/.local/state/opencode/service.json`, so the
  CLI/TUI/agents attach to **this** server instead of spawning a second one on the default loopback port (`:49374` — it only appears when `--service` finds no `service.json`).
- `service.json` is provisioned by the installer on every fleet host (`ensure_opencode_service_json` in `setup/lib.sh`): the server's password comes from the docker secret `~/docker/secrets/oc_basic_auth`
  (base64 `opencode:<pw>`) — never committed, never rotates, matches Traefik's prefilled Authorization; a peer keeps its own password (generated on first write).

## 1. Each host as an app server (Settings > Servers)

Beyond the mesh, each fleet host runs its own managed server the app/browser connects to directly: **Settings > Servers > Add server** takes a URL + optional password (Basic user `opencode`).
`ensure_opencode_service_json` binds every fleet host to `0.0.0.0` on `OPENCODE_PORT` (`4096`; the Windows node uses `OPENCODE_WIN_PORT` `4097`) with its own password. The list lives in the app/browser, not on
the server — add each entry once per device.

| Host | URL the app dials | notes |
|---|---|---|
| Pistachio | `https://oc.margeyshah.com` | Traefik + Authentik |
| cashew | `http://192.168.0.166:4096` | LAN, Basic auth |
| element (WSL) | `http://192.168.0.222:4096` | mirrored IP, distinct port |
| element (Windows) | `http://192.168.0.222:4097` | same IP, its own port |
| Pine | `http://192.168.0.141:4096` | LAN, Basic auth |

### The server list is browser-local (and per origin)

The web UI persists Settings > Servers in the browser's **localStorage** (key `opencode.global.dat:server`; a legacy `server.v3` key migrates), never server-side — the desktop app uses its own store
(`drafts.sqlite`, `opencode.global.dat` → `server`). Consequences: the list is scoped to **(origin, browser profile)** — another origin looks "gone", clearing site data wipes it, a server restart never does.
**Canonical origin for managing LAN peers: `http://192.168.0.2:4096`** — an https page cannot fetch http peers (mixed content); `https://oc.margeyshah.com` is for external access only.

Recovery: re-add via the dialog, or seed the store from DevTools on the origin you want (passwords are in each host's `~/.config/opencode/service.json`): `localStorage.setItem("opencode.global.dat:server",
JSON.stringify({list: [{type: "http", http: {url, password}}, …], hidden: {}, lastProjectID: {}, usedProjectIDs: {}, closedProjectIDs: {}, hostnames: {}, projects: {}}))`, then reload the page.

CORS: every host sends headers for the fleet origins (`OPENCODE_CORS_ORIGINS` in `setup/lib.sh`; exact origins only, no wildcard expansion). WSL mirrored hairpin: the Windows host reaches the distro at the
shared LAN IP only with `[experimental] hostAddressLoopback=true` in `%USERPROFILE%\.wslconfig` (the installer writes it via `wsl_ensure_host_loopback`; apply with `wsl --shutdown`).

## 2. Pairing (no CLI exists — use the client)

As of `2.5.1` there is **no** `opencode machine link`/`join` route; the redemption is a Noise XX dial the desktop app performs. To pair headlessly, use the client `pair.mjs` (implements
`core/src/machine/link.ts`).

1. Mint a join with a **LAN-reachable** URL (otherwise `reach` is loopback-only):
   ```sh
   PW=$(grep -oP '(?<=^OPENCODE_SERVER_PASSWORD=).*' ~/.config/opencode/serve.env)
   OPENCODE_SERVER_PASSWORD=$PW ~/.opencode/bin/opencode --server http://127.0.0.1:4096 \
       machine add <name> --replace --url http://192.168.0.2:4096      # -> ocjoin_…
   ```
2. On behalf of the peer, dial with that peer's Ed25519 identity and the secret (peer key: 32-byte seed at `~/.local/state/opencode/machine/home-key`, mode 600; create if absent; macOS `base64` reads stdin:
   `base64 < file`):
   ```sh
   bun pair.mjs "$OCJOIN" <peer-home-key>     # prints WELCOME <name>
   ```

Wire (link.ts): msg1 `e`32; msg2 `e,s,{home||sig(HOME||homeStatic||h1)}`192; msg3 `s,{workerKey||sig(MACHINE||workerStatic||h2)||flag||secret}`193. After msg3 the **home sends one transport message that is not
a frame** (the welcome / machine name); consume it before reading framed messages. Reconnect sends `flag=0` + 32 zero bytes instead of a secret. Ed25519 seed↔DER `302e…04220420`/`302a…032100`; X25519
`302e…656e04220420`/`302a…656e032100`.

### Reset

- Unpair: home `opencode machine remove <name>`.
- Worker fresh: delete `~/.local/state/opencode/machine/`; restart the worker.
- Whole fleet: stop the `opencode-*` services, clear machine state home + peers, re-run an install pass, re-pair, restart workers.

## 3. Worker daemon (makes a paired peer `online`)

A paired machine is `offline` until a worker dials the home, sends its `Hello` (wire.ts protocol 3), and services `ToWorker` frames. opencode ships **no** headless worker, so `setup/opencode/machine-worker.mjs`
implements the needed subset (protocol `Noise_XX_25519_AESGCM_SHA256`):

- reconnect (no secret), `Hello` (advertises capability `output-file`);
- **stale-link watchdog**: a half-open TCP connection (peer slept, network dropped without FIN/RST) NEVER fires ws `close` — the serve loop would block forever while KeepAlive holds the process up. Inbound
  silence beyond `WORKER_STALE_MINUTES` (default 15; 0 disables) with no jobs in flight forces a reconnect. Backstop (container) workers disable it — their idle self-stop already covers them. Reconnect backoff:
  3s → 60s cap while attempts keep failing fast;
- process lifecycle: `start`/`stdin`/`attach`/`kill`/`release`, and `output` frames when the home does not ask for an output file;
- `output-file` mode: create the output file (and its parent) before `started` so the home can read it immediately, append child output to it, and serve the home's `fs` calls
  (`read`/`stat`/`list`/`write`/`append`/`mkdir`/`remove`/`move`) — this is how the home reads command output back.

Requires a runtime with a global `WebSocket`: **bun** (linux/mac) or **node ≥ 22** (Windows has v26). It reads `~/.config/opencode/machines.json` = `{ "url": <ws link>, "home": <home ed25519 pub, base64url> }`
and the peer key at `~/.local/state/opencode/machine/home-key`. For this fleet: `url=ws://192.168.0.2:4096/api/experimental/machine/link`, `home=RrFIVnqIFZ9UHl0Ama6nDqq-jd8vN1ZCtHTHBbbz0JA`.

Services per OS live in "Service shapes per OS" below. A host with only the worker shows `online` but serves no sessions; a host with only serve is reachable directly but never dials home. Verify:
`OPENCODE_SERVER_PASSWORD=$PW opencode --server http://127.0.0.1:4096 machine list` → `online  <os>/<arch>  websocket`.

### Windows needs a POSIX `sh`

The home renders shell commands as `sh -c "<cmd>"` **regardless of the target's OS**, so the Windows worker prepends Git for Windows' userland (`C:\Program Files\Git\usr\bin`) to `PATH` before spawning. Without
it, every Windows command fails with `spawn sh ENOENT` and the home drops the link (`Lost connection to <machine>`).

## 4. Windows startup — `OpenCode Serve` task (serve only, LLM host)

The Windows node (Element-Windows) is a primary LLM host: `opencode serve --service`
starts at logon via a user-level **scheduled task** (`OpenCode Serve`, hidden,
restart 3×/1 min, AtLogOn) running the desktop-app-bundled `opencode-cli.exe`
(fallback: npm `opencode`). It reads `%USERPROFILE%\.config\opencode\service.json`
(port 4097, password preserved) and `fleet.json` (role `llm`, `features.worker: false`).
**Not a machine**: no worker, no `machines.json` — RAM/VRAM stay with Basalt.
Provisioned by `wsl_outbound_opencode()` in `setup/lib.sh` (always-run; idempotent).
The old Startup `.lnk` → `.vbs` → `OpenCodeMachine.exe` supervisor chain is retired
(2026-12-25); legacy entries are cleaned up on provisioning. Everything lives in
`%USERPROFILE%\.config\opencode`:

```
Startup:  "OpenCode Machine.lnk"        <- the Task Manager > Startup apps name
  -> OpenCodeMachineHidden.vbs          <- hidden launch: wscript window-style 0,
                                           one-shot, no wait
    -> OpenCodeMachine.exe              <- a renamed powershell.exe copy = the
       -NoProfile -ExecutionPolicy        obvious Task Manager name; the supervisor
       Bypass -File <cfg>\
       opencode-machine.ps1
       children: opencode.exe serve --service   (the node's own server, :4097)
                 node.exe machine-worker.mjs    (the machines worker)
```

- A resident loop must not live in a closable console window (a bare powershell console under a Startup lnk dies with `0xC000013A`); the hidden VBS wrapper is the answer, `wscript.exe` stays a thin hidden host
  BY DESIGN. Do **not** drop the `.vbs` itself into Startup.
- The supervisor (`setup/opencode/opencode-machine.ps1`) owns the restart logic: per-child detection (process name + commandline), a per-child crash guard (5 rapid consecutive restarts -> stretch the interval
  to 60s + a loud log; reset after 60s of sustained uptime), a single-instance mutex (`Global\opencode-machine`), and one `.prev` rotation per log. Logs in `%LOCALAPPDATA%`: `opencode-server.log` (+
  `.log.err`), `opencode-worker.log` (+ `.log.err` — the worker's `connected; hello sent` evidence), `opencode-machine.log` (the supervisor's own actions).
- The server exe is resolved **per start** (never cached): prefer the newest desktop-app-bundled CLI — `%APPDATA%\rune-opencode\cli\*\opencode-cli.exe`, newest `LastWriteTime` wins — with npm `@opencode/cli` as
  fallback. Child detection adopts ANY `opencode.exe` OR `opencode-cli.exe` process running `serve`, so the app's own local server on :4097 (a detached `opencode-cli.exe serve --service`) is adopted, not fought
  — whoever binds :4097 first owns it. Reason: the desktop app auto-updates its bundled CLI, so the version always matches the app's expectation; the npm binary (v2.5.1) triggers the app's version-mismatch
  warning.

## Basalt provider auth — per-host credential store

Basalt (the fleet model server on Element-Windows, `:16394`) can run with `--api-key-file <file>`; when that flag is active, every client must send `Authorization: Bearer <key>` — unkeyed calls fail with
`AI.Error: missing or wrong API key` (401).

opencode v2.5.1 does **not** read `auth.json` at runtime: credentials live in its SQLite credential table (`opencode.db` in the data dir). The legacy file `~/.local/share/opencode/auth.json` — entry `element-
win-strata: {"type": "api", "key": "<64-hex>"}` — is imported **once** by migration `import_legacy_credentials`, on the host's first run. Seeding or editing that file afterwards does nothing. Rule: **never
verify this by curl alone** — curl validates the key, not the opencode integration; verify with `opencode auth list` + a real `opencode run`.

Seed an already-migrated host with the supported export/import (the export file contains the secret: transfer out-of-band, delete after import):

```sh
# on a host that has it (e.g. element/WSL):
opencode auth export element-win-strata > basalt-auth-export.json
# on the target host:
opencode auth import basalt-auth-export.json   # → "Imported 1 credential"
opencode auth list   # → Basalt (Element-Windows)  stored
opencode run --model element-win-strata/qwen4-512k "Reply with OK."
```

Fresh-host shortcut: seed the legacy `auth.json` *before* the host's first-ever opencode run and the one-time migration imports it (verify with `auth list` anyway). The running serve picks an imported
credential up with no restart. The key is a secret: **never** in the shared dotfiles config (that is non-secret by design — `wsl_outbound_opencode` copies config but never auth).

### Strata model hosts (cashew) — same pattern, STABLE key (owner 2026-12-23)

cashew runs Strata (`cashew-strata` provider, `:8081`, model `qwen4-35b-a3b-balanced` @256K) under the same two-sided pattern as Basalt — server-side key file + per-host client credential store — with one
addition: **the server key is stable across restarts** (verified: a `systemctl --user restart strata-launch` re-served the SAME key, keyed 200 / unkeyed 401). Strata generates a fresh random API key on EVERY
start when none is set (`check_access`) — the fleet never uses that path. Instead:

- Server side: `setup/gpu/strata-install.sh` generates `~/.config/fleet/strata_api_key.env` (`STRATA_API_KEY=<64-hex>`, mode 600) **once** — never overwritten on re-run. `strata-launch.service` supplies it at
  every start: `EnvironmentFile=%h/.config/fleet/strata_api_key.env` (required — the unit must not start keyless) + `--api-key-env STRATA_API_KEY` on the launch command (the real flag is `--api-key-env`, NOT
  `--key-env`). The unit is `Type=oneshot` + `RemainAfterExit=yes` + an `ExecStop` that runs `strata launch --stop --preset cashew-256k` — `strata launch --no-tui` daemonizes by design, so a `Type=simple` unit
  would flap. The preset (`cashew-256k`) and the shared dotfiles config never embed the secret (same rule as Basalt).
- Port: **8081, not Strata's default 8080.** Steam's `steamwebhelper` binds `127.0.0.1:8080` on cashew; Strata with `--access lan` binds `0.0.0.0:8080` → `EADDRINUSE`. The port is a per-host
  `fleet_gpu_profiles` value (`port: 8081` on cashew → `FLEET_GPU_PORT` in the rendered conf → `--port` on the launch command; empty → omit, Strata default).
- Client side: identical to Basalt — credential in the per-host SQLite store via `opencode auth import`. The importer wants the **export array shape** (`opencode auth export` emits a JSON array of `{id,
  integrationID, label, active, value:{type:"key", key}}` — e.g. `integrationID: "cashew-strata"`, `value.type: "key"`), NOT a bare `{provider: {type, key}}` object (that errors "Expected array"). Transfer the
  key file out-of-band, build the array, `opencode auth import <file>`, then delete the file. Verify with `opencode auth list` + a real `opencode run --model cashew-strata/qwen4-35b-a3b-balanced "Reply with
  OK."` — never curl alone. Seed Pistachio first (the orchestrator host), then every host that dispatches to the Strata provider.
- AppImage updates (Bazzite/cashew): Gear Lever tracks the Strata release via `--set-update-source <appimage> --manager GithubUpdater repo=Niko1221/Strata repo_filename='Strata-*-x86_64.AppImage'
  allow_prereleases=false` — `--manager` takes the CLASS name (`GithubUpdater`, not the `Github` label) and ALL THREE config keys are required (Tauri AppImages carry no embedded zsync string, hence the release-
  pattern source).
- Routing: the opencode configs carry BOTH providers; when tier 1 (element-win-strata) is backed up — Basalt `/health` `queue_limits` waiting/refused > 0 — dispatch to `cashew-strata` instead.

## Service shapes per OS

How each OS family gets the `serve --service` + machines-worker pair (installed by `app_opencode_service()` / `wsl_outbound_opencode()` in `setup/lib.sh`; rules in `AGENTS.md`):

- **Linux/WSL** — `setup/systemd/user/opencode-serve.service` + `opencode-machine-worker.service`, installed to `~/.config/systemd/user/` and enabled, with `enable-linger` so they survive logout.
- **macOS** — the matching `setup/launchd/*.plist` agents (`com.margeyshah.opencode-serve.plist` / `com.margeyshah.opencode-machine-worker.plist`; `KeepAlive`; the server runs bare — no caffeinate wrap, no
  `pmset disablesleep` pin: worker Macs sleep by design, WoL wake on demand). **Desktop-app port rule (corrected approach):** the MANAGED launchd agent owns `:4096`. If the desktop app's bundled CLI
  (`~/Library/Application Support/rune-opencode.stable/cli/<ver>/opencode-cli serve --service`) holds the port instead, the 2.5.1 managed binary silently exits 0 when the port is busy, so `KeepAlive` restarts
  it every ~10 s forever (Pine, 2026-12-24). The installer (`sync_opencode_service` in `setup/lib.sh`) and `ansible/roles/opencode/tasks/main.yml` now stop a non-managed port-holder before bootstrapping — only
  the managed binary (`~/.opencode/bin/opencode`) holds the port.
- **Distrobox** — no user systemd, so only the config is written; a paired box auto-connects when opencode runs there (a Distrobox shares `$HOME`).
- **Windows** — provisioned from the WSL distro (`wsl_outbound_opencode`): the shared config is copied to `%USERPROFILE%\.config\opencode`, the CLI is kept current via npm, and ONE startup chain is launched at
  logon (§4). `wsl_ensure_host_loopback` also sets `[experimental] hostAddressLoopback=true` in `.wslconfig` so the Windows host can reach the distro's server at the shared LAN IP (mirrored-networking hairpin).

All opencode setup except the generic CLI binary is gated by `is_known_host`; a device that is not ours is never touched.

## Pitfalls learned

- No `machine link` CLI; the join is redeemed by a Noise client (this repo's `pair.mjs`).
- Attach the join to the LAN serve: `--server http://127.0.0.1:4096` + `--url http://192.168.0.2:4096`, or `reach` is loopback-only and no peer can dial it.
- Consume the home's welcome message (first transport message after msg3) before the frame loop, or `JSON.parse` chokes on the machine name.
- `serve --service` with no `service.json` binds the default `127.0.0.1:49374`; with one it binds what the file says. The home MUST have a `service.json` (`0.0.0.0:4096` + password) — provision it from the
  docker secret.
- The home's `start` frame names an `outputFile` it reads back via `fs`; create that file (and its parent) before replying `started`, and implement `fs.read`.
- Never give a worker a `recv` timeout while waiting for home messages — it churns the link and the machine flaps offline. End on the socket closing.
- Run **one** worker per peer key: two instances with the same key but different `instance` make the home replace the link and the machine flap. A leftover process holding the same window as a fresh one must be
  killed (`taskkill /PID <pid> /T /F` on Windows).
- Stale half-open links (slept peer, no FIN/RST) never fire ws `close` — the stale-link watchdog (`WORKER_STALE_MINUTES`) is the recovery.
- The managed launchd agent owns `:4096` on mac — keep the desktop app's bundled CLI off it (Service shapes per OS).
- Windows can't run bare `.vbs` from Startup — use a `.lnk` whose target is the `.vbs`; and prepend Git for Windows `usr\bin` to `PATH` (no `sh` otherwise).
- element (Windows) and element (WSL) must use different ports (mirrored IP).
- Machine (shell) work runs in the SAME project dir as the calling session — `~/projects/<Owner>/<repo>` on Linux/mac fleet hosts, `~/Apps/<repo>` on Windows hosts (no owner dirs) — never bare `~`. The fleet plugin rewrites a bare-alias workdir (`pine:`, `cashew-ctr:`) to that project dir, and the worker now `mkdir -p`s a given `cwd` before spawn (a `failed` frame instead of a homedir spawn when the mkdir fails), so a missing project dir is safe — pass the project dir explicitly (§Operational caveats).

## cashew-ctr — ephemeral container worker

An ephemeral podman container on cashew (Bazzite) running `machine-worker.mjs` under its OWN machine name (`cashew-ctr`) with a FRESH Ed25519 key — separate from the bare `cashew` host worker. Two workers, two
keys, two names: no flap risk, reversible by construction (stop the container, the machine drops). Design constraints (owner-approved, v1): BUILD/TEST only — no deploy key yet, no clone auth; pushes/signing
stay on the host. Ephemeral: `--rm`, NO volume mounts; the identity seed is injected via stdin at run time; nothing persists inside the container. Image built ONCE on the target host; per-project dep images via
`project-image.sh` (§Files). lib.sh wiring: opt-in `OC_CONTAINER_WORKER=<name>` → `provision.sh` (§Files).

### Files (repo)

- `setup/opencode/container-worker/Dockerfile` — `node:22-slim` base (node ≥ 22 = global WebSocket). The build context MUST be `setup/opencode/` (machine-worker.mjs lives one level up from the Dockerfile).
- `setup/opencode/container-worker/entrypoint.sh` — stages the seed from stdin (raw 32 bytes, or base64/base64url of them) into a 600 temp file, then execs `machine-worker.mjs` with the
  `KEY_FILE`/`HOME_KEY`/`HOME_URL` env overrides (machine-worker.mjs:56-60 — the entire identity rides as injected secrets; no opencode install, no data dir).
- `setup/opencode/machine-worker.mjs` (shared with native workers) — idle backstop, opt-in: `BACKSTOP_TOUCH=<path>` rewrites an activity file on EVERY inbound message; `BACKSTOP_IDLE_MINUTES=<n>` exits 0 once
  it is stale AND no job child is running (idle self-stop: `--rm` cleans up, the host unit and its sleep guard release = automated suspend-on-done). Reaping is job-aware — a long silent job is never reaped mid-
  run. Native workers set neither env var → behavior unchanged.
- `setup/opencode/container-worker/provision.sh` — idempotent per-host provisioning (lib.sh opt-in `OC_CONTAINER_WORKER=<name>`): seed (node ≥ 22, openssl fallback), content-fingerprinted base image (runtime auto-detect
  container/podman/docker, per-runtime stamp; rebuilds when machine-worker.mjs, Dockerfile, or entrypoint changes; `--rebuild` forces it), per-OS unit install (templates `oc-worker.plist.template` / `oc-worker.service.template`; sleep guard + backstop env), `--image` override,
  owner-setup summary (sudoers/linger/wake-api seed); `--check`/`--dry-run` included. Linux guard = `systemd-inhibit --mode=DELAY` (block mode needs polkit auth_admin — denied in headless user units; delay
  needs no auth and yields to an explicit owner sleep). Docker runtime: docker calls run under setuid `sg docker -c` (a user manager started before `usermod -aG docker` carries stale groups —
  SupplementaryGroups= dies 216/GROUP; sg switches from the group DB regardless) + a docker-group membership prerequisite check. Pairing stays a separate step (short-TTL join). Unit naming convention: the FULL
  worker name (unique labels for multi-worker hosts).
- `setup/opencode/container-worker/project-image.sh` — per-project dependency images on top of the worker base: `oc-worker-proj-<slug>:<dep-hash>` (hash = sha256/12 over the lockfiles; image keyed to the
  lockfile STATE). Build-once per hash (skip when the tag exists); `--list` prints repo:tag; `--prune --project <dir>...` keeps the listed projects' CURRENT tags and removes stale ones — the base image is never
  touched (owner rule: ASK before base). v1 language: node (the base is node-only; python gives a clear v1 error + extension point).
- `setup/opencode/container-worker/pair.mjs` — headless join redemption (implements `Link.dial`: Noise XX, msg3 flag=1 + join secret; prints `WELCOME <name>`). The join string is single-use and short-TTL (~15
  min): pass it via stdin (`-`) so it never lands in argv/shell history.
- `setup/opencode/container-worker/ctr-job.sh` — the oc-worker job-window MECHANICS (`start|sync|exec|stop <host>`). `sync` is clear-first by construction (rm -rf + mkdir -p before podman cp); machine-local
  config is EXCLUDED from the sync via `CTR_SYNC_EXCLUDES` (the container resolves the Android SDK via ANDROID_HOME — no local.properties ever rides); `stop` releases the inhibitor immediately (the 15-min idle
  backstop remains the automated valve). The repo justfile's ctr-sync/ctr-test/ctr-apk recipes delegate to it.

### Seed convention (cashew)

`~/.config/opencode/seeds/<name>` — dir 700, file 600 (`cashew-ctr` first). Why: `~/docker/secrets` does not exist on Bazzite boxes; `~/.config/opencode` is cashew's established opencode state dir and is NOT a
git repo, so seeds stay out of git by construction; and it is deliberately SEPARATE from the bare worker's `~/.local/state/opencode/machine/` — the whole-worker reset (§Reset) must not wipe container seeds. The
seed never enters the image.

### Pairing (once per container identity)

On the home (Pistachio):

```sh
PW=$(grep -oP '(?<=^OPENCODE_SERVER_PASSWORD=).*' ~/.config/opencode/serve.env)
OPENCODE_SERVER_PASSWORD=$PW ~/.opencode/bin/opencode --server http://127.0.0.1:4096 \
    machine add cashew-ctr --replace --url http://192.168.0.2:4096   # -> ocjoin_…
```

Generate the seed FIRST — pair.mjs READS an existing seed file (it does not generate one; ENOENT otherwise, HEAL-20261219-k9r). Any node ≥ 22 (global WebSocket); on Pine the nvm one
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

Notes: the join's `reach` already carries the full ws link URL (`ws://192.168.0.2:4096/api/experimental/machine/link`) — pair.mjs dials it directly (an http(s) reach would be converted + the link path
appended). After `WELCOME`, every later dial is key-identity-only (flag=0 + 32 zero bytes): a stable per-container seed means ZERO re-pairing per start; fresh state = full join dance. ONE worker per key.

### Build / refresh

`provision.sh` fingerprints `machine-worker.mjs`, the Dockerfile, and entrypoint per runtime. Existing images are reused while those inputs match; the next provision run rebuilds once after a change, and `--rebuild` forces a rebuild. The manual recipe below bypasses the fingerprint stamp, so the next managed provision run rebuilds once to record it.

cashew's runtime: **podman rootless is the real runtime** (the `docker` CLI is the podman-docker shim; `podman info` → `rootless: true`).

```sh
# context = setup/opencode/ (repo root) — stage the two inputs on the target:
ssh cashew 'mkdir -p /tmp/oc-worker-build/container-worker'
scp setup/opencode/machine-worker.mjs cashew:/tmp/oc-worker-build/
scp setup/opencode/container-worker/{Dockerfile,entrypoint.sh,pair.mjs} \
    cashew:/tmp/oc-worker-build/container-worker/
ssh cashew 'cd /tmp/oc-worker-build && podman build -t oc-worker-base:latest -f container-worker/Dockerfile .'
```

Image tag `oc-worker-base:latest` persists across runs when its fingerprint matches (232 MB on cashew, node:22-slim base); `--rebuild` forces a refresh.

### Run (guarded — container up = machine awake)

cashew idle-suspends ~15 min after every resume (s2idle; seat-based idle detector — ssh activity does not reset it; not gnome-settings-daemon, not logind `IdleAction`), so the run holds a systemd sleep
inhibitor tied to the container's lifetime. Headless `systemd-inhibit` over ssh is REFUSED by polkit, but via `systemd-run --user` it is accepted — the guard runs as a transient user unit:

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

- `podman run -i` (attached): `podman run -di` (detached) does NOT forward piped stdin — the entrypoint's seed read blocks forever.
- Guard semantics: unit up = inhibitor held = machine guarded awake; `systemctl --user stop oc-worker-ctr` = container stopped + guard released = free to idle-sleep (or explicit sleepy). Stopping the unit does
  NOT always reap the container (killing the podman CLI leaves it orphaned) — follow with `podman rm -f oc-worker-cashew-ctr` if `podman ps -a` still lists it.
- Verify registration: `/run/systemd/inhibit/<n>` files (WHO=oc-worker, MODE=block, PID = unit main) — `loginctl list-inhibitors` over ssh printed empty even while registered; check the dir.

### Operational caveats (cashew host)

- **igc NIC resets**: cashew's Intel I225 (`igc`, enp5s0) periodically drops the link (`Timeout reading IGC_PTM_STAT register` → renegotiation) — kills worker TCP links and makes ssh unreachable ("No route to
  host"). Workers self-heal (3 s reconnect after the close event) when the link returns; while asleep, dials fail until wake-api WoL (~10 s). Owner-level hardware/driver issue — not fixed here.
- **Zombie links after harsh flaps**: a worker whose TCP dies without a close event stays ESTAB-but-dead (home sees offline; the worker never notices — by design there is no recv timeout). Recovery: restart the
  worker (`systemctl --user restart opencode-machine-worker.service`) or re-run the container unit.
- **Workdir creation (worker-side, supersedes the v2.5.1 home bug)**: a machine shell job whose workdir did NOT exist on the machine (`<machine>:/tmp/new-dir`) dropped the worker link ("Lost connection to <machine>") — reproduced 5/5
  on both cashew and cashew-ctr; the workdir was never created. The worker now `mkdir -p`s a given `cwd` (recursive) before spawn and answers a `failed` start frame if the mkdir fails, instead of spawning in homedir — so a
  non-existing workdir is safe at the worker. Guidance stays: pass the calling session's project dir (`~/projects/<Owner>/<repo>`, Windows `~/Apps/<repo>`; the plugin rewrites a bare-alias workdir to it), never bare `~`
  (mirrored in AGENTS.md → Work allocation).

### Suspend-on-done (the loop end)

1. `systemctl --user stop oc-worker-ctr` + `podman rm -f oc-worker-cashew-ctr` (container gone via --rm, guard released).
2. Explicit sleep: `POST http://localhost:8086/sleep/cashew` (wake-api) — currently **blocked, two owner-side pieces**: the wake-api container's identity file `/data/id_ed25519_wakeapi` is missing inside the
   container (honest 502 `sleep-failed`; WoL wake works without ssh, which is why wake is unaffected), and behind that cashew's sudoers NOPASSWD line for `/usr/bin/systemctl suspend` is still pending. Until
   both land the machine is left UP: the guard keeps it awake while the container runs; after the container stops it idle-sleeps on its own ~15 min later. Do not fake the sleep.

## pine-ctr — Apple container worker on Pine (VERIFIED 2026-12-19)

Second container worker: Apple container on Pine (macOS 26.7.3, arm64), same ephemeral pattern as cashew-ctr — image/seed/pairing flow shared (§cashew-ctr), Apple-specific deltas below. Owner decision: keep the
Homebrew install — brew 1.8.0 == GitHub release 1.8.0, no pkg migration.

- Runtime: `brew install container` (homebrew-core, bottled) → `container system kernel set --recommended` (kata-static 4.3.1 arm64) → `container system start`. CLI differs from docker/podman: `list/ls` (NO
  `ps`), `delete/rm`, `logs`, `kill`. A `buildkit` shim container (ghcr.io/apple/container-builder-shim/builder) runs persistently after any `container build` — normal, leave it.
- Image: `oc-worker-base:latest` is content-fingerprinted by `provision.sh`; it rebuilds after machine-worker/Dockerfile/entrypoint changes and is otherwise reused. Apple normalizes the tag to
  docker.io/library/oc-worker-base:latest. `--rebuild` forces a refresh.
- Seed: `~/.config/opencode/seeds/pine-ctr` (dir 700, file 600, raw 32B) — generated BEFORE pairing (§Pairing generation step) with the nvm node (v26.13.1 — not on the ssh default PATH). Join redeemed → WELCOME
  pine-ctr. HOME_KEY derived from the home key (PKCS8 wrapper → SPKI tail → base64url), cross-checked equal to the cashew-ctr value.
- Unit: launchd `com.margeyshah.opencode-machine-worker-pine-ctr` (FULL worker name — unique labels for multi-worker hosts), installed by provision.sh (dogfood): sh -c wrapper = `container kill` + `container
  delete` pre-clean (name-collision safety for KeepAlive restarts), then `cat seed | container run -i --rm --name oc-worker-pine-ctr -e HOME_URL=… -e HOME_KEY=… oc-worker-base`; RunAtLoad + KeepAlive; log
  ~/Library/Logs/oc-worker-pine-ctr.log. NO sleep guard — Pine sleeps by design (WoL wake on demand); the container VM suspends with the host and the worker re-dials on wake (machine-worker reconnect logic).
  Backstop WIRED: the wrapper carries `-e BACKSTOP_TOUCH=/tmp/oc-activity -e BACKSTOP_IDLE_MINUTES=15`, and KeepAlive is the dict `{SuccessfulExit = false}` — exit 0 → one run, unit ends (idle self-stop, no
  churn); non-zero exit → throttled restart (crash recovery). On-demand restart after an idle stop: `launchctl kickstart gui/$(id -u)/com.margeyshah.opencode-machine-worker-pine-ctr` (bootstrap the plist if the
  unit has ended).
- Verified 2026-12-19: `machine list` shows `pine-ctr online (linux/arm64 v0.2.0 websocket)` alongside native `pine (darwin/arm64)`; shell job ran IN the container (hostname oc-worker-pine-ctr, Debian 12
  bookworm aarch64, node v22.24.0; workdir /tmp + mkdir-in-command convention); file round-trip via machine paths OK.

## pistachio-ctr — container worker on the home host (VERIFIED 2026-12-19)

Provisioned with the kit (`provision.sh --name pistachio-ctr`; runtime docker) — the home server's own container worker: job isolation, RAM shared with the host (no relief — §Work allocation). Differences from
the pine-ctr/cashew-ctr shape:

- **Same host as home**: the worker dials the home server on THIS host. ufw INPUT policy DROP needs an explicit rule for the container bridge: `ufw allow from 172.17.0.0/24 to any port 4096 proto tcp` (rule 26;
  LAN + 172.23.0.0/24 were already allowed, rules 24/25). Container->host is local delivery (INPUT), NOT FORWARD.
- **Docker-runtime unit quirks** (fixed in kit): sleep guard = `systemd-inhibit --mode=delay` (block mode needs polkit auth_admin — denied in headless user units; delay needs no auth and yields to an explicit
  owner sleep); docker calls run under setuid `sg docker -c` (stale-groups workaround, §cashew-ctr Files).
- **Never sleeps** (owner note — it is the server): the guard is a harmless no-op here; the 15-min idle backstop still applies (suspend-on-DONE = the container exits, the unit ends cleanly).
- Pairing: `machine add pistachio-ctr --replace --url http://192.168.0.2:4096` + `node pair.mjs <ocjoin> ~/.config/opencode/seeds/pistachio-ctr`. Verified: online + job round-trip (x86_64 node v22.24.0, Debian
  bookworm).

## Work handoff — tier-2 LLM+work hosts (owner rule 2026-12-23)

A TIER-2 LLM host (`HOSTS_LLM_BACKUP` in `dotfiles/zsh/env.zsh`) runs an LLM AND does machine work at the same time — it is a work machine FIRST. When it must let its machine work go, the work is **handed off,
never dropped**:

- **Trigger**: the tier-2 host is BELOW the raw-free RAM floor (`LLM_WORK_MIN_FREE_MB`, 8192 MB — its machine services stop, see §3 / `sync_opencode_service`) OR otherwise saturated/LLM-busy.
- **Targets**: `HOSTS_WORK_HANDOFF` remains the legacy tier-2 handoff policy; reusable primary workers are separately declared by `HOSTS_PRIMARY_WORKERS` in `dotfiles/zsh/env.zsh` (Pine + cashew, no Pistachio). The `primary-workers.sh` helper derives host and `-ctr` candidates from that roster.
- **Dispatch rule**: generic jobs prefer online `Pine-ctr`, then `cashew-ctr`, then eligible bare Pine/Cashew. Bare metal is reserved for OS-specific jobs; Apple/iOS/macOS/Xcode work selects Pine bare metal. An unavailable pool yields an explicit no-selection result, never accidental Pistachio routing. Verify candidates online before dispatch and wake as appropriate (`docs/wake.md`). On Linux hosts, `fleet-keep-awake` consumes the shared worker activity file and the worker's active-job lease, along with the LLM/GPU busy signals. A live job lease keeps sleep protection active even when a build is silent; after all work signals clear, a configurable idle grace (default 120 seconds) releases the inhibitor. Linux queue detection parses documented live metrics: Basalt `/health` fields (`live.state` and `queue_limits.waiting`) and Cashew Strata's authenticated `/metrics` fields (`live.state`, `queued`, `running`, `waiting`, and `admitting`). Strata's `/health` exposes no queue state. The Strata key stays in its per-host `strata_api_key.env`; the guard writes a private mode-600 curl config (never on argv/logs) and removes it on normal, error, or signal exit. Known-idle live metrics stay idle; unknown/error metrics conservatively fall back to loopback `/health` `loaded:true`. The guard uses delay mode: it notifies logind and delays sleep only for the configured inhibitor window (Cashew rejects headless block mode without interactive polkit auth), so it is not a guarantee against indefinitely pending sleep. Stopping the guard service or using an explicit inhibitor override can also interrupt work. Each worker daemon owns a separate lease file, so stopping one worker cannot clear another worker's active lease. Container workers write their activity/lease state under the host user's state directory. Pine/macOS remains wake-on-demand and reconnects after WoL rather than being held awake indefinitely.
- **Provisioning**: the dedicated Ansible lane (`--tags primary_workers` with `-e fleet_primary_workers_enabled=true`) provisions the container runtime, seed, image, and worker unit for roster primaries; it is independent of `fleet_provision`. With `fleet_primary_workers_install_runtime=true`, it installs the mapped packages and probes the runtime before provisioning; Apple Container itself must already be installed, and a missing runtime fails closed. With package installation disabled, explicitly verify the runtime and pass `fleet_primary_worker_runtime_ready_by_host.<host>=true`. The provisioner may enable/start a local worker service, so treat this as an explicit host-changing operation, not a dry-run. It does NOT pair the worker. Pairing uses a short-lived join string and remains an operator step; verify online status with `opencode machine list`.
- **Repo transfer**: `setup/opencode/container-worker/primary-workers.sh handoff <worktree> <Pine|cashew> <absolute-destination>` uses rsync into a unique remote staging directory, checksum verification, explicit excludes for VCS/dependency/build outputs, then promotes only if destination is absent. It does not ship cargo `target/`, node_modules, Gradle/Cargo caches, or generated artifacts; install dependencies on the destination. On failure/interrupt it removes staging data. `rsync` is part of fresh-install dependencies and the primary-workers Ansible lane.
- **Dispatch boundary**: plugin policy provides guidance only. OpenCode’s current plugin hook does not submit remote jobs or rewrite arbitrary tool commands; check online state and choose/dispatch the machine explicitly.
- **Predicate**: `should_handoff_work` (env.zsh) / `lib_should_handoff_work` (setup/lib.sh) — true for a tier-2 host below the floor, or with `WORK_HANDOFF_FORCED=1` set (manual hook).
  `lib_work_handoff_targets` echoes the target list. Tier-1 and non-LLM hosts never hand off.
- **Signal today** (two layers): (1) `sync_opencode_service` — a tier-2 host below the floor stops + disables its machine services AND prints the handoff-target list; (2) the host-side POLICY WRITER
  `setup/gpu/write-llm-tier-state.sh` maintains `~/.local/state/fleet/llm-tier-state.json` (schema: generated_at, host, tier, free_mb, floor_mb, below_floor, in_use, handoff_targets, handoff_started_at —
  verdicts mirror `lib_should_handoff_work` exactly; `in_use` is the host-side VRAM/game monitor's verdict, the basalt.ps1 game-guard equivalent for Linux) on the 60 s `fleet-gpu-policy` timer + at every
  converge. The `fleet-handoff.js` plugin CONSUMES that file (observe-only directives `[fleet-handoff]` / `[fleet-llm-pause]`, handback on the true→false flip) — it never re-implements the monitor. Harness:
  `setup/gpu/tests/fleet-gpu-policy.harness.sh`.

**Honest gap — no live handoff component exists yet.** The repo has NO work-queue/scheduler: handoff is a predicate + a documented dispatch rule executed by the operator/orchestrator at the signal (the state
file + `fleet-handoff.js` directives GUIDE dispatch; they move nothing by themselves). A LIVE handoff would need a queue component that does not exist. The "saturated/LLM-busy" trigger likewise has no automatic
measurement yet (`in_use` measures VRAM/game load, not saturation); `WORK_HANDOFF_FORCED=1` is the manual hook until such a component exists.

**Growth path**: add a hostname to `HOSTS_WORK_HANDOFF` (it must also be in its OS-class list) — the inventory derives the `work_handoff` group; no per-host special cases.

## Deploy keys for container workers — DESIGN (v2 increment, NOT implemented)

v1 container workers are BUILD/TEST only with NO clone auth; pushes and signing stay on the host. This is the design for the increment that adds READ-ONLY clone auth for build/test repos; implementation trigger
= the first build/test job that must clone a private repo. Zero key material lives in this repo or doc. Security-reviewed 2026-12-19; all findings incorporated.

- **Key model — one keypair per (worker, repo)**: GitHub deploy keys are single-repo ("You can't reuse a deploy key for multiple repositories"). ONE fresh ed25519 keypair per (worker, repo) pair — never shared
  across workers or repos; NOT the mesh key, NOT the host GIT key. Host path `~/.config/opencode/deploy-keys/<worker>/<repo-slug>` (dirs 700, files 600 — deliberately NOT under `~/.ssh`). FILE FORMAT: OpenSSH
  private key text (`ssh-keygen -t ed25519 -f <path> -N "" -C "oc-deploy <worker>/<repo-slug> <date>"` — `ssh -i` requires the OpenSSH format; the raw-32B seed format does NOT apply here). `IdentitiesOnly yes`
  is mandatory wherever the key is offered. PRE-IMPLEMENTATION CHECK: create a test key on repo A, attempt registration on repo B, observe the rejection.
- **Registration — read-only is machine-verified, not a checkbox**: `POST /repos/{owner}/{repo}/keys` with `read_only: true` set EXPLICITLY (a write deploy key "can perform the same actions as admin access");
  VERIFY every registration: `GET /repos/{owner}/{repo}/keys/{id}` → assert `read_only: true`. Any `read_only: false` is a provisioning bug: alert + delete + recreate.
- **Runtime injection — versioned stdin blob**: the container is `--rm`, no volumes. The unit wrapper pipes one stdin stream the entrypoint parses: MAGIC = the exact 18-byte ASCII `#oc-worker-blob-v2` at offset
  0 (checked BEFORE the v1 size/base64 logic); RECORDS = self-delimiting — record 1 = the worker seed (exactly the next 32 bytes), records 2..N+1 = deploy keys (OpenSSH text, delimited by their `-----BEGIN/END
  OPENSSH PRIVATE KEY-----` markers). Producer stays pure POSIX: `( printf '%s' '#oc-worker-blob-v2'; cat "$SEED" "$DEPLOYKEY_1" ... "$DEPLOYKEY_N"; ) | runtime run -i` — nothing else touches the stream. FAIL-
  CLOSED on truncation/malformed/trailing garbage; backward compatible (no magic → v1 path unchanged). UPGRADE ORDER: rebuild the image (v2 entrypoint) BEFORE upgrading the wrapper. Rejected: env var carrying
  the key (readable via `/proc/<pid>/environ`), per-job injection via the job frame's env. Staged inside the container like the seed: 600 temp files — `KEY_FILE` plus one `DEPLOY_KEY_FILE_<repo-slug>` per key
  (PATHS in env, material in the files; gone with `--rm`).
- **Job-side usage — pinned GitHub host keys (no TOFU)**: only JOBS use the keys (the worker process itself never does). A job that clones runs git with `GIT_SSH_COMMAND="ssh -i <keyfile> -o IdentitiesOnly=yes
  -o UserKnownHostsFile=/worker/known_hosts.github -o StrictHostKeyChecking=yes"`. `/worker/known_hosts.github` = GitHub's PUBLISHED SSH host keys (fetch `ssh_keys` from `api.github.com/meta`), baked into the
  image at the v2 build. GitHub's host keys rotate/add over time — a stale baked file makes clones FAIL LOUDLY (correct) until the image is rebuilt. NEVER "fix" clone failures by re-enabling `accept-new`.
- **Threat model — honest boundaries**: worker-host compromise hands the attacker the seed + every deploy key of that worker — blast radius READ access to the registered build/test repos only (no push, no
  signing, no account scope). IN-CONTAINER CODE EXECUTION (the boundary v1 already had): every job runs as ROOT in the same container as the staged secrets and can EXFILTRATE them over network egress — the
  `--rm` guarantee does NOT cover exfil. Mitigations: keys are read-only + repo-scoped; GitHub-side deploy-key deletion invalidates any exfiltrated copy globally, so revocation remains effective after exfil.
  Repo-scope discipline: keys go ONLY on build/test repos; production/deploy repos never carry a worker deploy key.
- **Revocation + rotation (zero-downtime order)**: revocation per repo — Settings → Deploy keys → delete, or `gh api DELETE /repos/{owner}/{repo}/keys/{id}` with a repo-admin token (register AS the account,
  never via the main gh token); host: remove `deploy-keys/<worker>/<repo-slug>`. Rotation re-injects BEFORE delete: 1. generate the fresh keypair; 2. register it (read_only:true + verify); 3. restart the worker
  (re-injects the new key); 4. verify a clone with the new key; 5. THEN delete the old key on GitHub + host.
- **Explicit non-goals**: push from workers; signing from workers; deploy-key sharing across workers OR repos; `~/.ssh` placement; fine-grained PATs (token lifecycle + scope sprawl vs the fleet's SSH-key
  convention).