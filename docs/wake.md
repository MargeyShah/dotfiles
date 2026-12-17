# Wake-on-LAN for the fleet + opencode integration

**Status: IMPLEMENTING.** v2 — T1+T2 landed 2026-12-17 (wake.env gitignored +
wake.json registry + setup/wake single implementation; wake() delegates;
WOL_MACS removed from env.zsh — cashew's MAC moved to wake.env). T3
(wake-api) STAGED 2026-12-17 (server + unit + lib.sh wiring; local smoke
test passed incl. no-packet audit; container verification PENDING — docker
socket needs sudo here and sudo is password-gated — do NOT live-install
until container-tested); T4 lives in the docker repo; T5 plugin pending
(needs live opencode introspection); T6 high-level only. Original owner
decisions (2026-12-15):
Pine = best effort; MACs referenced via env vars (generic pattern); WSL
shutdown = automated idle policy (planned below, high level only); the
traefik-wol middleware pattern stays in use.

Goal: one WoL pattern for the whole fleet — wake any roster host when a
session needs it as a `machine`, from opencode itself, transparently:

- **Off-LAN**: WoL only after authentik authentication (the old pattern).
- **On LAN**: works as-is, no auth.
- **While a PC boots**: opencode waits (polls, doesn't error), stops waiting
  once the host is up.
- **element-wsl chain**: WSL can only boot once Element-Windows is on — wake
  Windows first, then start the distro. WSL is shut down again automatically
  when idle, so its RAM is free for Basalt.
- Wake attempts are **best effort** everywhere: fire, poll, give up at a cap —
  never a hard dependency, never an infinite retry.

## Current state (verified 2026-12-15)

| Fact | Where |
| --- | --- |
| `wol_api` (rix1337/docker-wol_api, python, root) listening on `:8086`, API `/wol/<mac>` — runs on Pistachio as a host process, NOT a docker container (the `wake-on-lan` entry in `stacks/traefik.yml` is stale; two root instances are running) | `ps`, `ss -tlnp` |
| traefik plugin `traefik-wol` v0.1.1 registered; middleware `middlewares-wol-element` exists (healthCheck `192.168.0.222:8188`, startUrl -> `172.19.0.1:8086/wol/<mac>`). It IS still wired: `COMFY_MIDDLEWARE_BYPASS=middlewares-wol-element` (bearer-token-bypass route) in services.env, and generated rules were regenerated today. NOTE: generated `app-*.yml` are root-owned 0600 — unreadable without interactive sudo; comfy's service target is now `192.168.0.217:8188` while the wol middleware healthCheck probes `.222:8188` — stale pairing to verify. | `rules/services.env`, `rules/middlewares.yml`, `ls -la rules/` |
| `TXT_AI` route: `chain-authentik` + `ip-bypass` template, NO wol middleware. `BASALT` route now exists: `basalt.<domain>` -> `192.168.0.222:16394`, `chain-no-auth-internal` + `internal-only` (LAN-only model API). | `rules/services.env` |
| `ip-bypass` template = exactly "LAN as-is, off-LAN authentik": high-priority router matches `ClientIP(INTERNAL_CIDR)` -> `chain-no-auth-internal`; main router -> `chain-authentik`. Same shape as the `oc` route. | `rules/templates/ip-bypass.yml.template` |
| Roster (`dotfiles/ssh/config` = single source): Pistachio .2, Macadamia .3, cashew .166 (currently down), Pine .141, element = WSL :2222, Element-Windows :22 — both at .222 (mirrored). Host matrix: `dotfiles/zsh/env.zsh` `HOSTS_*`. | roster + env.zsh |
| Element-Windows: on, Basalt provider `element-win-strata` -> `http://192.168.0.222:16394/v1` (opencode.json). WSL distro `Ubuntu-24.04` registered, currently stopped (sshd :2222 refused) — consistent with "WSL off, RAM to Basalt". | live probes |
| Pine: on LAN via **Wi-Fi en0** (`<mac>`); Ethernet adapters en4/5/6 have no IP; `powernap 1`. Owner decision: **best effort** — Wi-Fi WoL is unreliable powered-off; document, don't chase Ethernet. | live probe + owner |
| opencode v2.5.1; home server Pistachio :4096; machine workers on cashew/element/element-win/pine (`setup/opencode/machine-worker.mjs`, `docs/opencode-machines.md`). Plugins are npm packages today; **local plugin dirs are supported** (`"plugins": ["./plugins/x"]`). | docs + live |
| Plugin API (opencode.ai/docs/build/plugins/server): `ctx.tool.hook("execute.before")` (inspect/replace tool input, async), `ctx.session.hook("model.request", fn, {providerID})` (per-provider, every session request), `ctx.session.hook("retry")` (override retry decisions for provider failures, `event.attempt` available), `ctx.event.subscribe`, plugins can add tools. | docs |
| Pistachio runtimes: node v26, python 3.14, docker (socket not accessible to margey — docker CLI needs sudo here). | live |

## Design

One source of truth for wake logic (a script) and one for MACs (an env file),
three consumers of the logic: the CLI (humans/agents), the HTTP service
(off-LAN traefik route + traefik-wol middleware target), and the opencode
plugin (transparent waiting).

```
phone (off-LAN) --HTTPS--> traefik wake.margeyshah.com --chain-authentik--+
                                                                          v
LAN caller / opencode plugin / traefik-wol middleware ------------> wake-api :8090 (192.168.0.2)
                                                                          | shells out
CLI `wake <host>` ------------------------------------------------> setup/wake script
                                                                          |
                                     wake.env (MACs, by env var) + wol_api :8086 + ssh probes
```

### T1 — Wake registry + MAC env vars (dotfiles)

Two files, generic pattern — **MACs never hardcoded** anywhere else:

`dotfiles/fleet/wake.env` — canonical, shell-sourceable (same style as
`dotfiles/zsh/env.zsh`):

```sh
WAKE_MAC_ELEMENT_WINDOWS=<mac>
WAKE_MAC_CASHEW=<mac>
WAKE_MAC_PINE=<mac>          # Wi-Fi en0 — best effort
WAKE_WSL_IDLE_HOURS=3                     # T6 idle policy
WAKE_WAIT_TIMEOUT=300
```

`dotfiles/fleet/wake.json` — structure only (no MACs):

```jsonc
{
  "Element-Windows": { "macEnv": "WAKE_MAC_ELEMENT_WINDOWS", "wake": "wol",
                       "probe": { "type": "tcp", "host": "192.168.0.222", "port": 22 } },
  "element":         { "wake": "chain", "chain": ["Element-Windows"],
                       "wsl": { "distro": "Ubuntu-24.04", "via": "Element-Windows" },
                       "probe": { "type": "tcp", "host": "192.168.0.222", "port": 2222 },
                       "machineName": "element" },
  "cashew":          { "macEnv": "WAKE_MAC_CASHEW", "wake": "wol",
                       "probe": { "ssh": true } },
  "Pine":            { "macEnv": "WAKE_MAC_PINE", "wake": "wol",
                       "probe": { "ssh": true }, "note": "Wi-Fi — best effort" }
}
```

- `macEnv` defaults to `WAKE_MAC_<NORMALIZED-ALIAS>` when absent (alias
  uppercased, `-`/space -> `_`) — adding a host = one roster entry + one env
  var (+ optional registry structure).
- IPs/users/ports still derive from `ssh -G <alias>` at runtime — roster
  stays the source for hosts.
- Roster host without registry entry -> `wake` errors honestly ("no wake
  config"), never guesses.
- WoL enablement still to verify on cashew (`ethtool` -> `Wake-on: g`, BIOS)
  and Element-Windows NIC (worked before; re-verify). Pine: best effort only.

### T2 — `setup/wake` script (dotfiles)

Bash, portable, the ONLY implementation of wake logic:

- `wake <host> [--wait <secs>] [--no-wait] [--timeout N]`
  1. Fast path: probe first — if already up, exit 0 (idempotent, no packet).
  2. WoL: resolve MAC via `macEnv` from `wake.env`; send through
     `curl -fsS "http://127.0.0.1:8086/wol/<mac>"` (existing `wol_api`;
     fallback: raw broadcast via `/dev/udp` if wol_api is down).
  3. Chains: for `wake: chain`, wake each predecessor first and wait for its
     probe, then boot the dependent:
     `ssh Element-Windows "wsl.exe -d Ubuntu-24.04 -- true"` (systemd user
     services + lingering keep the distro resident — verify
     `loginctl show-user margey` Linger=yes on element).
  4. Wait loop: probe every 10s until up or timeout (`WAKE_WAIT_TIMEOUT`,
     default 300s; Windows boots ~1-3 min, +30s for WSL). Exit 0 when up,
     non-zero on timeout — "stop trying when the PC is booted", never forever.
- `wsl-down` — `ssh Element-Windows "wsl.exe --shutdown"` (+ confirm distro
  gone). The RAM-for-Basalt lever (called by T6 policy and by hand).
- `wsl-policy` — the T6 idle check (see below).
- `wake-status <host>` — last probe result (used by wake-api).
- Sources `wake.env`; state dir `~/.local/state/fleet-wake/` (last-use
  timestamps for T6).

### T3 — `wake-api` service (dotfiles setup/, Pistachio)

**Status: STAGED 2026-12-17** — implemented as `setup/wake-api.mjs` +
`setup/systemd/user/fleet-wake-api.service` + `app_wake_api`/`sync_wake_api`
in `setup/lib.sh` (fleet+server gated, idempotent, wired into `install_deps`
next to `opencode_service`). Local smoke test passed (202/200/404/400/405 +
no-packet audit: wol_api path neutralized + WAKE_DRY_RUN, dry-run branch
confirmed, nothing on the wire). **Container verification PENDING** — the
docker socket on Pistachio is root:docker (margey not a member) and sudo is
password-gated, so the AGENTS.md container run (ubuntu:26.04, `ci`, twice)
could not execute; do NOT live-install until container-tested. Spawn detail:
the detached run is `setup/wake wake <host> --no-wait` (the `wake`
subcommand is part of the script's dispatch — smoke-tested).

Small node http server (node v26 on Pistachio), systemd `--user` unit added to
`setup/lib.sh` (same shape as `app_opencode_service`'s unit; fleet-gated,
server-gated), bound to **192.168.0.2:8090** (LAN only — off-LAN arrives via
traefik):

- `POST /wake/:host` -> 202, runs `setup/wake --no-wait` (chains run async in
  background; the script owns the waiting).
- `GET /status/:host` -> up/down + last state.
- No auth in the service itself — the trust boundary is traefik (route is
  authentik-gated off-LAN) vs direct LAN access (open by design). LAN-open is
  the requested behavior; note it in docs.
- Shells out to the T2 script — no duplicated logic. Also the single target
  for traefik-wol middleware startUrls (T4), so the docker repo never holds
  a MAC.
- Container-tested per AGENTS.md (ubuntu:26.04, non-root `ci`, twice for
  idempotency) before live install.

### T4 — traefik side (docker repo)

Three pieces: the wake route, MAC-free wol middlewares, template
simplification (a directed follow-up). Docker-repo work follows
`README_TRAEFIK_SYSTEM.md`: `rules/services.env` vars +
`rules/templates/*.y.template` -> `just gen-traefik` (alias `gt`; composify
generate-traefik) renders root-owned 0600 `app-*.yml`; `just traefik-list`
inspects, `just traefik-clean` deletes generated files, `just
traefik-restart` reloads traefik.

1. **`wake` route** — `rules/services.env` entry:

   ```sh
   WAKE_SERVICE_NAME=wake
   WAKE_CONTAINER_NAME=192.168.0.2       # wake-api's host LAN IP (T3)
   WAKE_SUBDOMAIN=wake
   WAKE_SERVICE_PORT=8090
   WAKE_MIDDLEWARE_CHAIN=chain-authentik
   WAKE_TEMPLATE=ip-bypass               # today's name; after the
                                         # consolidation in piece 3 lands,
                                         # use the canonical bypass
                                         # template's name instead
   ```

   Then `just gen-traefik` + `just traefik-restart`. Verification: `just
   traefik-list` shows `app-wake.yml`; a LAN client hitting `wake.<domain>`
   lands on the ip-bypass template's two-router shape — the priority-110
   bypass router (`ClientIP(INTERNAL_CIDR)` / `CF-Connecting-IP WAN_IP`
   header -> `chain-no-auth-internal`, works as-is) outranks the priority-90
   main router (`chain-authentik`), so everyone else gets authentik — WoL
   only after authentication (the old guarantee). Direct LAN access stays
   open by design (T3).

2. **traefik-wol middlewares, MAC-free (the env var thing)** — keep the
   plugin + per-host middlewares, but point `startUrl` at wake-api instead
   of embedding MACs:
   - Naming: `middlewares-wol-<alias>` — the alias matches T1's normalized
     name (`WAKE_MAC_<NORMALIZED-ALIAS>` in `dotfiles/fleet/wake.env`).
   - `startUrl: http://192.168.0.2:8090/wake/<alias>` — wake-api resolves
     host -> MAC from wake.env at runtime (T1/T3): the docker repo holds
     zero MACs, zero per-host literals, no secret material.
   - `healthCheck` MUST match the route's real backend. Existing
     `middlewares-wol-element` (comfy bearer-bypass wiring,
     `COMFY_MIDDLEWARE_BYPASS` in services.env) gets its startUrl rewritten
     to wake-api; **verify** comfy's real host first — service target moved
     to `.217:8188` while the middleware healthCheck still probes
     `.222:8188` (stale pairing; fix healthCheck to match the route's
     backend, or retire the wiring if comfy no longer lives on
     Element-Windows).
   - Adding a wakeable host to a route = one middleware entry + one
     `WAKE_MAC_*` var — no template work, no docker-repo secret material.
   - AI-domain routes get the middleware whenever they return (owner: use
     the pattern; best-effort semantics — middleware fires the wake, the
     route's own retries/health handle the rest).

3. **Template simplification (directed follow-up — a docker-repo change,
   not part of these wake.md file edits)** — owner direction: "simplify our
   templates to be more reusable and middlewares if needed so it's not
   hardcoded for a single host with the env var thing". Observation: most of
   the current 12 templates are the SAME two-router shape (high-priority
   bypass router + main auth router) differing only in the bypass predicate
   (ClientIP / Bearer header / ApiKey / path+header combos) — that's the
   proliferation: `api-key-bypass`, `basic-auth-prefill`,
   `bearer-token-bypass`, `internal-only`, `ip-and-api-bypass`,
   `ip-bypass-basic-auth-prefill`, `ip-bypass`, `path-and-header-bypass`,
   `path-based-routing`, `root-domain`, `root-domain-ip-bypass`, `simple`.
   Principle: variability lives in services.env vars + composable
   middlewares, NOT in per-combination templates.
   - Collapse into a small canonical set — e.g. `simple` + ONE parameterized
     bypass template whose bypass predicate/router is expressed via
     services.env vars, OR push the bypass predicate into reusable
     middleware chains (traefik chains compose). Basic-auth prefill becomes
     a chain/middleware option on the main router, not its own template.
   - Current 12 -> proposed target: `simple`; `bypass` (parameterized
     predicate — ip / api-key / bearer / path+header via env vars,
     root-domain scope via vars — absorbing `ip-bypass`, `api-key-bypass`,
     `bearer-token-bypass`, `ip-and-api-bypass`, `path-and-header-bypass`,
     `root-domain`, `root-domain-ip-bypass`, `basic-auth-prefill`,
     `ip-bypass-basic-auth-prefill`); `internal-only`; `path-based-routing`
     (genuinely different shapes stay).
   - Migration rules: regeneration must be OUTPUT-IDENTICAL for existing
     apps — diff `app-*.yml` before/after per app; generated files are
     root-owned 0600, touched only via the cached-sudo gen path; then
     `just gen-traefik` + `just traefik-restart` + spot-check each affected
     route.

### T5 — opencode plugin (dotfiles, local plugin dir)

`dotfiles/.config/opencode/plugins/fleet-wake/` + add `"./plugins/fleet-wake"`
to the `plugins` array in `opencode.json` (shared across fleet; hooks are
no-ops where nothing is down). Behavior:

1. **machine tool** — `ctx.tool.hook("execute.before", ...)`: when the tool is
   the machine tool and the target maps to a registry host (via `machineName`),
   probe it (tcp/ssh, ~3s). If down -> run `setup/wake <host> --wait` (blocking,
   capped, progress logged to the session) -> tool call proceeds against a
   now-up host. If timeout -> let the call fail honestly. Also touches the
   host's last-use timestamp (T6). Result: opencode waits while the PC boots
   instead of erroring.
   (Exact tool id + input shape: introspect `event.tool`/`event.input` during
   build — the machine namespace has several tools.)
2. **Basalt (element-win-strata provider)** —
   a. `ctx.session.hook("model.request", fn, { providerID: "element-win-strata" })`:
      probe `192.168.0.222:16394` (tcp, result cached ~30s); if down -> wake
      Element-Windows and wait (capped) before the request goes out.
   b. `ctx.session.hook("retry", ...)`: on provider connection failure for
      element-win-strata -> fire wake (if not already) and set
      `decision = { retry: true, delay: 15_000 }`, capped by `event.attempt`
      (~5 min) — after the cap, the error surfaces. Belt-and-braces for
      requests that land while the box is still booting.
3. Optional ergonomics: expose `wake`/`wsl-down` as a plugin tool (or a
   `/wake` command shim in `dotfiles/.config/opencode/commands/`) so agents
   and humans can trigger wakes explicitly.

### T6 — WSL idle policy (automated; HIGH LEVEL ONLY — no changes yet)

Policy: **WSL runs only while needed; an idle timer reclaims its RAM for
Basalt.** Idle = no recorded use of `element` for `WAKE_WSL_IDLE_HOURS`
(default 3, env-tunable in `wake.env`).

Mechanism (all on Pistachio — the usage signals live there):

1. **Use tracking** — state file `~/.local/state/fleet-wake/element-last-use`
   (epoch). Touched when: `wake element` succeeds, the T5 plugin hook sees a
   machine-tool call targeting element, or a manual `wake-status` poll during
   an active session. Cheap, no daemons.
2. **Timer** — systemd `--user` pair on Pistachio: `fleet-wsl-idle.timer`
   (e.g. `OnUnitActiveSec=15min`, persistent) -> `fleet-wsl-idle.service`
   runs `setup/wake wsl-policy`:
   - probe element :2222 — if WSL already down, exit 0 (nothing to do);
   - read last-use — if newer than idle threshold, exit 0;
   - guard: skip if an opencode session is actively bound to element
     (v1: timestamp guard only; session-API guard optional later) and honor
     `WAKE_WSL_FORCE=0` kill-switch;
   - else run `wsl-down`, log, refresh state.
3. **Fail-safe** — policy errors never wake anything and never touch Windows;
   worst case WSL stays up longer than ideal. `wsl-down` remains available by
   hand at any time.

Considered and set aside for v1: Windows Task Scheduler on Element-Windows
(closer to WSL, but every usage signal — machine calls, sessions — is on the
Pistachio side; would need a state sync back).

**Files to be touched/added (T6 only, high level):**

| File | Change |
| --- | --- |
| `setup/lib.sh` | new `app_fleet_wsl_idle()` — installs the two units, fleet+server gated, into the existing unit-install flow (next to `app_opencode_service`) |
| `setup/systemd/user/fleet-wsl-idle.service` | new — `ExecStart=%h/.scripts/setup/wake wsl-policy` (Oneshot) |
| `setup/systemd/user/fleet-wsl-idle.timer` | new — 15-min cadence, persistent |
| `setup/wake` (T2) | new `wsl-policy` subcommand + last-use touch points |
| `dotfiles/fleet/wake.env` (T1) | `WAKE_WSL_IDLE_HOURS`, `WAKE_WSL_FORCE` |
| T5 plugin | touch last-use on element-targeted machine calls |
| `docs/wake.md` | document policy + overrides |

### T7 — Docs + verification

- `docs/wake.md` becomes the reference (this file, trimmed); pointer from
  AGENTS.md layout section; cross-ref in `docs/opencode-machines.md`.
- Live test matrix (after build):
  - cashew (down now) -> `wake cashew` -> comes up; plugin machine-call waits.
  - Pine -> Wi-Fi WoL best-effort test; document outcome (powered-off may not
    answer; powernap/sleep cases may).
  - element-wsl: Windows off -> `wake element` -> chain boots Windows -> WSL ->
    sshd :2222 -> `machine list` shows element online. Then `wsl-down` -> RAM
    back to Basalt. Then: idle-timer dry run (fake old last-use) -> policy
    shuts WSL down; fresh last-use -> policy no-ops.
  - Basalt off -> start a session on element-win-strata -> plugin wakes + waits
    -> first token flows, no error.
  - Off-LAN: wake.margeyshah.com from outside (phone on cellular) ->
    authentik prompt -> wake fires; LAN client -> no prompt.
  - comfy route: verify host pairing (.217 vs .222) before/after middleware
    rewrite; bearer-token request wakes the right box.
  - Container pass for the new setup() units (AGENTS.md rule), twice.

## Risks / open decisions (updated)

1. ~~Pine Wi-Fi~~ — owner: **best effort**. Documented limitation; no Ethernet
   requirement.
2. cashew MAC recorded (`<mac>`); WoL enablement on cashew still
   unverified (box down — `ethtool`/BIOS check when up).
3. WSL residency after `wsl.exe -d Ubuntu-24.04 -- true`: verify lingering
   keeps the distro + services alive; otherwise use a keep-alive start command.
4. `wol_api` runs as **root** with two instances (SO_REUSEPORT?) — works, but
   worth a cleanup note; wake script treats it as optional (broadcast fallback).
5. Machine-tool hook specifics (tool id, input schema, blocking-hook UX) —
   introspect during build; fallback: agent-facing `/wake` command +
   AGENTS.md guidance instead of the hook.
6. Security surface: wake-api is open on the LAN by design (requested);
   off-LAN is authentik-gated at traefik. The `ip-bypass` template also
   bypasses for `CF-Connecting-IP == WAN_IP` (same as every other service
   using it) — consistent with house pattern.
7. Generated traefik rules are root-owned 0600 (unreadable without
   interactive sudo) and the docker socket needs sudo on Pistachio —
   verification steps that touch them may need the owner at the keyboard.
8. Comfy pairing stale: route target `.217:8188` vs wol middleware
   healthCheck `.222:8188` — verify which box actually runs comfy before
   rewriting the middleware wiring.
