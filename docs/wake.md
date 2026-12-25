# Wake-on-LAN for the fleet + opencode integration

**Status: PLAN (implementation starting T1/T2).** v3 — 2026-12-17, after
owner decisions: Pine = best effort; MACs via env vars; traefik-wol plugin
pattern confirmed; **wake-api (T3) DROPPED**; OpenCode side simplified (T5
redesigned); pushes are deliberate — never auto-push (owner triggers fleet
convergence).

Goal: one WoL pattern for the whole fleet — wake any roster host when a
session needs it as a `machine`, from opencode itself, transparently:

- **Off-LAN**: WoL only after authentik authentication — via any
  wake-enabled route (the route IS the trigger; no bare wake endpoint).
- **On LAN**: works as-is, no auth (CLI / plugin / middleware paths).
- **While a PC boots**: opencode waits (polls, doesn't error), stops waiting
  once the host is up.
- **element-wsl chain**: WSL can only boot once Element-Windows is on — wake
  Windows first, then start the distro. WSL is shut down again automatically
  when idle, so its RAM is free for Basalt.
- Wake attempts are **best effort** everywhere: fire, poll, give up at a cap —
  never a hard dependency, never an infinite retry.

## Current state (verified 2026-12-16/17)

| Fact | Where |
| --- | --- |
| `wol_api` listening on `:8086`, API `/wol/<mac>` — **updated 2026-12-19**: the `wake-on-lan` entry in `stacks/traefik.yml` is no longer stale — docker-repo 9da17ef turned it into the repo-managed wake-api container def (profiles `[core, all]`). No host process matching wol_api/docker-wol in current `ps` (narrow pattern; the two rogue root instances since Dec 14 need a sudo enumeration to confirm gone). :8086 answers healthy. Cleanup decision still open (T4.3 + owner sheet): adopt repo-managed container vs keep one host instance. The `setup/wake` script does NOT depend on it (direct broadcast — proven by the old `wake()`); wol_api remains the traefik middleware target only. | `ps`, `ss -tlnp`, docker repo; sudo docker check pending |
| composify is now **standalone** at `~/projects/composify` (moved out of `~/docker`; commit `392a4cc` there / `cfe1f48` in the docker repo). It renders the WoL middleware at gen time: `render_wol_middleware` from `templates/wol-middleware.yml.template` + repo `.env` (`WOL_MAC` / `WOL_HEALTHCHECK` / `WOL_START_BASE`; startUrl = `${WOL_START_BASE}/${WOL_MAC}` -> wol_api directly, POST) -> `middlewares-generated.yml` (root-owned 0600). `COMFY_MIDDLEWARE_BYPASS=middlewares-wol` in services.env. | composify + docker repo |
| Comfy target: **owner confirmed comfy runs on 192.168.0.222** — services.env `COMFY_CONTAINER_NAME=192.168.0.217` is STALE and must be fixed to `.222` (careful patch: services.env carries other WIP). The existing healthCheck `http://192.168.0.222:8188/` is already correct. **Re-verified 2026-12-19: still `.217`, no fix in the sibling WIP diff; patch queued in the docker-repo lane.** | `rules/services.env` |
| WoL enablement **verified**: cashew WoL PROVEN — two successful magic-packet boots 2026-12-16 (~5s each; risk #2 closed by evidence); Element-Windows: Ethernet 3 (Realtek PCIe 5GbE, the up adapter) `WakeOnMagicPacket=Enabled` (OS-level; BIOS inherited assumption). | live checks 2026-12-16 |
| `TXT_AI` route: `chain-authentik` + `ip-bypass` template, NO wol middleware. `BASALT` route exists: `basalt.<domain>` -> `192.168.0.222:16394`, `chain-no-auth-internal` + `internal-only` (LAN-only model API) — gets `middlewares-wol` attached in T4 (same host .222). No dedicated `wake.<domain>` route: the route IS the wake trigger via the plugin; a bare endpoint would put MACs in client URLs. | `rules/services.env` |
| `ip-bypass` template = exactly "LAN as-is, off-LAN authentik": high-priority router matches `ClientIP(INTERNAL_CIDR)` -> `chain-no-auth-internal`; main router -> `chain-authentik`. Same shape as the `oc` route. | `rules/templates/ip-bypass.yml.template` |
| Roster (`dotfiles/ssh/config` = single source): Pistachio .2, Macadamia .3, cashew .166, Pine .141, element = WSL :2222, Element-Windows :22 — both at .222 (mirrored). Host matrix: `dotfiles/zsh/env.zsh` `HOSTS_*`. | roster + env.zsh |
| **Dual boot** (owner, 2026-12-17): Element-Windows hardware dual-boots the `element` WSL distro AND Element-Bazzite; WoL boots whichever OS the machine picks. A WSL distro has no MAC and is reachable only after its Windows host is up. Chain-wake implication: after `wsl.exe` start, probe the DISTRO (:2222) — if Element-Windows :22 answers but :2222 never does, the box likely booted the other OS -> fail honestly (best-effort principle), never guess. | owner |
| Element-Windows: on, Basalt provider `element-win-strata` -> `http://192.168.0.222:16394/v1` (opencode.json). WSL distro `Ubuntu-24.04` registered, currently stopped (sshd :2222 refused) — consistent with "WSL off, RAM to Basalt". | live probes |
| Pine: on LAN via **Wi-Fi en0** (`WAKE_MAC_PINE` in wake.env); Ethernet adapters en4/5/6 have no IP; `powernap 1`. Owner decision: **best effort** — Wi-Fi WoL is unreliable powered-off; document, don't chase Ethernet. | live probe + owner |
| opencode v2.5.1; home server Pistachio :4096; machine workers on cashew/element/element-win/pine (`setup/opencode/machine-worker.mjs`, `docs/opencode-machines.md`). `~/.config/opencode/plugins/` is **auto-discovered** by OpenCode (direct .js files; the fleet plugins dir is symlinked there; busy-wait proves the pattern) — no opencode.json edit needed for plugins; hot-reloads on save. | docs + live |
| Plugin API (opencode.ai/docs/build/plugins/server), verified: `ctx.session.hook("model.request", fn, {providerID})` and `ctx.session.hook("retry", ...)` accept **async callbacks**; `{providerID}` scoping is first-class; plugins can **register commands**; `ctx.tool.hook("execute.before")` exists (deferred — see T5). | docs |
| Pistachio runtimes: node v26, python 3.14, docker (socket not accessible to margey — docker CLI needs sudo here). | live |

## Design

One source of truth for wake logic (the `setup/wake` script) and one for MACs
(`wake.env`); two consumers of the logic: the CLI (humans/agents) and the
opencode plugin (transparent waiting). The traefik side has its own trigger
path that never touches the script: traefik-wol middleware -> `wol_api`
(direct magic packet). **No wake-api service, no dedicated wake route** —
T3 dropped; the route IS the wake trigger.

```
phone (off-LAN) --HTTPS--> any wake-enabled route (e.g. basalt.<domain>)
                             --chain-authentik--> route request
                               --> traefik-wol middleware --> wol_api :8086 --> magic packet

opencode plugin (fleet-wake.js) -- ensureAwake(host) --> setup/wake script
CLI `wake <host>` ------------------------------------>     | direct broadcast
                                                            wake.env (MACs) + tcp/ssh probes
```

### T1 — Wake registry + MAC env vars (dotfiles)

Two files, generic pattern — **MACs never hardcoded** anywhere else:

`dotfiles/fleet/wake.env` — canonical, shell-sourceable (same style as
`dotfiles/zsh/env.zsh`; **gitignored** — every fleet box that runs wake keeps
its own copy):

```sh
WAKE_MAC_ELEMENT_WINDOWS=<mac>   # real values live in each box's gitignored wake.env
WAKE_MAC_CASHEW=<mac>
WAKE_MAC_PINE=<mac>                    # Wi-Fi en0 — best effort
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
- WoL enablement **verified 2026-12-16**: cashew PROVEN (two magic-packet
  boots, ~5s each); Element-Windows Ethernet 3 (Realtek PCIe 5GbE)
  `WakeOnMagicPacket=Enabled` (OS-level; BIOS inherited assumption). Pine:
  best effort only.

### T2 — `setup/wake` script (dotfiles)

Bash, portable, the ONLY implementation of wake logic:

- `wake <host> [--wait <secs>] [--no-wait] [--timeout N]`
  1. Fast path: probe first — if already up, exit 0 (idempotent, no packet).
  2. WoL: resolve MAC via `macEnv` from `wake.env`; **direct broadcast from
     the running host** (raw UDP magic packet — the path the old `wake()`
     proved). **NO wol_api dependency** — wol_api remains the traefik
     middleware target only (T3 dropped). **Single-flight dedup per host**:
     concurrent wakes for the same host collapse into one packet burst.
  3. Chains: for `wake: chain`, wake each predecessor first and wait for its
     probe, then boot the dependent:
     `ssh Element-Windows "wsl.exe -d Ubuntu-24.04 -- true"` (systemd user
     services + lingering keep the distro resident — verify
     `loginctl show-user margey` Linger=yes on element).
     **Dual-boot guardrail** (owner, 2026-12-17): after `wsl.exe` start,
     probe the DISTRO (:2222). If Element-Windows :22 answers but :2222
     never does, the box likely booted the other OS (Element-Bazzite) ->
     fail honestly (best-effort principle), never guess — a WSL distro has
     no MAC of its own.
  4. Wait loop: probe every 10s until up or timeout (`WAKE_WAIT_TIMEOUT`,
     default 300s; Windows boots ~1-3 min, +30s for WSL). Exit 0 when up,
     non-zero on timeout — "stop trying when the PC is booted", never forever.
- `wsl-down` — `ssh Element-Windows "wsl.exe --shutdown"` (+ confirm distro
  gone). The RAM-for-Basalt lever (called by T6 policy and by hand).
- `wsl-policy` — the T6 idle check (see below).
- `wake-status <host>` — last probe result (status surface for humans/agents
  and the T5 plugin; wake-api dropped, T3).
- Sources `wake.env`; state dir `~/.local/state/fleet-wake/` (last-use
  timestamps for T6).

### T3 — `wake-api` service — DROPPED (2026-12-17)

**Status: DROPPED.** The staged implementation (`setup/wake-api.mjs` +
`setup/systemd/user/fleet-wake-api.service` + `setup/lib.sh` wiring) is
reverted (commit `ceab4bd`, "Revert T3 wake-api — owner decision: no
standing wake service"). Rationale:

- The plugin calls **wol_api directly** (traefik middleware path) and
  **shells out to `setup/wake`** directly — no intermediate HTTP service
  needed.
- Off-LAN wake rides **any wake-enabled route through Authentik** — the
  route IS the trigger (T4); a dedicated wake endpoint would only add a bare
  surface that embeds MACs in client URLs.
- Status = CLI `wake-status` (T2); no `GET /status` service needed.
- Drops the LAN-open attack surface (old risk #6) plus the node-server /
  systemd unit / container-test burden entirely.

### T4 — traefik side (docker repo)

No wake route (T3 dropped — the route IS the wake trigger via the plugin; a
bare endpoint would put MACs in client URLs). Remaining pieces:

1. **comfy target fix** — owner confirmed comfy runs on **192.168.0.222**:
   services.env `COMFY_CONTAINER_NAME=192.168.0.217` is stale -> patch to
   `.222`. **Careful patch**: services.env carries other WIP. The existing
   healthCheck `http://192.168.0.222:8188/` is already correct;
   `COMFY_MIDDLEWARE_BYPASS=middlewares-wol` already wired.
   **Status 2026-12-19**: re-verified — still `.217` in the worktree
   (sibling WIP diff carries no COMFY fix); the single-line patch is
   queued in the docker-repo lane. The bypass var is wired at env level
   (services.env:468); whether it resolves at runtime depends on item 2.
2. **Attach `middlewares-wol` to the BASALT route** (same host .222): a
   request to the route — LAN as-is, off-LAN after authentik — is the wake
   trigger via the plugin. AI-domain routes get the middleware whenever they
   return (owner: use the pattern; best-effort semantics — middleware fires
   the wake, the route's own retries/health handle the rest).
   **Status 2026-12-19**: NOT done — the pattern exists (`wol-
   middleware.yml.template` renders `middlewares-wol` via
   `render_wol_middleware`; WOL_MAC/WOL_HEALTHCHECK/WOL_START_BASE in
   repo .env; root-owned `middlewares-generated.yml` present since Dec
   17, contents need sudo to read), but NO generated route attaches it
   (basalt: `BASALT_MIDDLEWARE_CHAIN=chain-no-auth-internal`, no WOL
   refs), and no `traefik-wol` plugin wiring is visible in the traefik
   service def / compose files. Attachment + plugin verification =
   docker-repo lane work.
3. **wol_api cleanup decision** — two rogue root host instances since Dec 14
   + stale `wake-on-lan` entry in `stacks/traefik.yml` (profiles `[core,
   all]`, never actually run as a container). Pending owner decision:
   containerize (repo-managed) vs keep one host instance + delete the stale
   entry. Either way `setup/wake` does NOT depend on wol_api (direct
   broadcast — proven by the old `wake()`); wol_api remains the traefik
   middleware target only.
   **Status 2026-12-19**: the entry is no longer stale — docker-repo
   9da17ef turned `wake-on-lan` into the repo-managed wake-api container
   def (Dockerfile.wake-api build, healthcheck, /data named volume,
   profiles [core, all]). Current `ps` shows no process matching
   wol_api/docker-wol (narrow pattern; broader sudo enumeration = owner
   step). :8086 answers healthy (`{"status":"ok"}`). Decision stays OPEN
   pending that check; recommendation: adopt the repo-managed container,
   remove rogue instances.
4. **Template simplification** — stays a separate DIRECTED track (a
   docker-repo change, not part of these wake.md file edits): owner direction
   "simplify our templates to be more reusable and middlewares if needed so
   it's not hardcoded for a single host with the env var thing". Observation
   stands: most of the current 12 templates are the SAME two-router shape
   (high-priority bypass router + main auth router) differing only in the
   bypass predicate — that's the proliferation. Principle: variability lives
   in services.env vars + composable middlewares, NOT in per-combination
   templates. Target set: `simple`; `bypass` (parameterized predicate — ip /
   api-key / bearer / path+header via env vars, root-domain scope via vars);
   `internal-only`; genuinely-different shapes stay (`path-based-routing`).
   Migration rules: regeneration must be OUTPUT-IDENTICAL for existing apps
   — diff `app-*.yml` before/after per app; generated files are root-owned
   0600, touched only via the cached-sudo gen path; then `just gen-traefik`
   + `just traefik-restart` + spot-check each affected route.

Docker-repo mechanics unchanged: `rules/services.env` vars +
`rules/templates/*.y.template` -> `just gen-traefik` (alias `gt`) renders
root-owned 0600 `app-*.yml` (composify standalone — Current state); `just
traefik-list` inspects, `just traefik-clean` deletes generated files, `just
traefik-restart` reloads traefik.

### T5 — opencode plugin (dotfiles, auto-discovered) — REDESIGNED 2026-12-17

ONE file: `dotfiles/.config/opencode/plugins/fleet-wake.js`.
`~/.config/opencode/plugins/` is auto-discovered by OpenCode (direct .js
files; the fleet plugins dir is symlinked there; busy-wait proves the
pattern) — **no opencode.json edit**, hot-reloads on save. Hooks are no-ops
where nothing is down.

Shared helper `ensureAwake(host)`: registry lookup -> cached ~3s probe ->
single-flight wake via `setup/wake --wait` -> T6 last-use touch.

Registrations (docs verified: hooks accept async callbacks; `{providerID}`
scoping is first-class; plugins can register commands):

1. **Basalt (element-win-strata provider)** —
   a. `ctx.session.hook("model.request", cb, {providerID: "element-win-strata"})`:
      async — probe `192.168.0.222:16394`; down -> wake Element-Windows +
      capped wait BEFORE dispatch. Build-time check: if `model.request`
      doesn't await async callbacks, move to the provider-scoped `context`
      hook — async-proven by busy-wait.
   b. `ctx.session.hook("retry", cb, {providerID: "element-win-strata"})`:
      on connection-type failure fire wake (unawaited) +
      `decision = { retry: true, delay: 15000 }`, capped by `event.attempt`
      (~5 min) — after the cap, the error surfaces. Belt-and-braces for
      requests that land while the box is still booting.
2. **`/wake <host>` command** (plugin-registered, or a static
   `dotfiles/.config/opencode/commands/` shim) so agents and humans can
   trigger wakes explicitly.
3. **Machine-tool `execute.before` hook — DEFERRED to plugin v2** (needs
   tool-id/input introspection — old risk #5). v1 gap covered agent-driven:
   `/wake` + one AGENTS.md line ("machine call fails on an offline roster
   host -> wake <host>, retry").

Result: opencode waits while the PC boots instead of erroring.

### T6 — WSL idle policy (automated; HIGH LEVEL ONLY — no changes yet)

Policy: **WSL runs only while needed; an idle timer reclaims its RAM for
Basalt.** Idle = no recorded use of `element` for `WAKE_WSL_IDLE_HOURS`
(default 3, env-tunable in `wake.env`).

Mechanism (all on Pistachio — the usage signals live there):

1. **Use tracking** — state file `~/.local/state/fleet-wake/element-last-use`
   (epoch). Touched when: `wake element` succeeds, the T5 plugin's
   `ensureAwake` runs for element, or a manual `wake-status` poll during an
   active session. Cheap, no daemons.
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
| T5 plugin | `ensureAwake` touches last-use on element activity |
| `docs/wake.md` | document policy + overrides |

### T7 — Docs + verification

- `docs/wake.md` becomes the reference (this file, trimmed); pointer from
  AGENTS.md layout section; cross-ref in `docs/opencode-machines.md`; one
  AGENTS.md line for the machine-call-offline-host retry guidance (T5 v1 gap
  coverage).
- Live test matrix (after build):
  - cashew — WoL **already proven** (two magic-packet boots 2026-12-16, ~5s
    each); remaining: plugin machine-call waits while cashew boots.
  - element chain: Windows off -> `wake element` -> chain boots Windows ->
    `wsl.exe` start -> probe DISTRO :2222 -> sshd up -> `machine list` shows
    element online. **Dual-boot guard**: if :22 answers but :2222 never does
    -> fail honestly (other OS booted), never guess. Then `wsl-down` -> RAM
    back to Basalt. Then: idle-timer dry run (fake old last-use) -> policy
    shuts WSL down; fresh last-use -> policy no-ops.
  - Basalt off -> start a session on element-win-strata -> plugin wakes +
    waits -> first token flows, no error.
  - Off-LAN: from outside (phone on cellular) hit a wake-enabled route
    (e.g. BASALT) -> authentik prompt -> route request fires the middleware
    -> wake; LAN client -> no prompt.
  - comfy route: after the `.222` target fix, bearer-token request wakes the
    right box (healthCheck `.222:8188` already correct).
  - Pine -> Wi-Fi WoL best-effort test; document outcome (powered-off may
    not answer; powernap/sleep cases may).
  - Container pass for the new setup() units (T6, AGENTS.md rule), twice.

## Milestones

| Milestone | Content |
| --- | --- |
| M1 | ~~T1 + T2~~ — SUPERSEDED by v4 (2026-12-18): per-host `setup/wake` + dotfiles registry retired; wake centralized in the Pistachio wake-api container |
| M3 | T4 — traefik side (docker repo) |
| M4 | T5 — opencode plugin |
| M5 | T6 — WSL idle policy |
| M6 | T7 — docs + verification |

T3 dropped — no milestone.

## Git conventions (2026-12-17)

History was squashed into thematic commits (`6868eb3` wake/guardrails,
`4dab72e` supervisor, `2b4534e` shims, `c4571be` learning loop) — earlier
hash references remain content-valid. **Pushes are deliberate**: commit
locally, owner says when the fleet converges (post-push hook: WoL wake ->
ansible converge) — never auto-push.

## Risks / open decisions (updated 2026-12-17)

1. ~~Pine Wi-Fi~~ — owner: **best effort**. Documented limitation; no
   Ethernet requirement.
2. ~~cashew WoL unverified~~ — **CLOSED by evidence**: two successful
   magic-packet boots 2026-12-16 (~5s each).
3. WSL residency after `wsl.exe -d Ubuntu-24.04 -- true`: verify lingering
   keeps the distro + services alive; otherwise use a keep-alive start
   command. Dual-boot caveat: probe :2222 after start — a Windows-only boot
   must fail honestly, never guess (T2 chain guardrail).
4. `wol_api` cleanup still open — **updated 2026-12-19**: the
   `wake-on-lan` stack entry is now the repo-managed container def
   (9da17ef, T4.3 status). Rogue host instances: none visible in current
   `ps` (narrow pattern); sudo enumeration pending. Pending decision:
   adopt repo-managed container vs keep one host instance (T4.3). Not a
   blocker: `setup/wake` broadcasts directly.
5. ~~Machine-tool hook specifics~~ — DEFERRED to plugin v2 (needs
   tool-id/input introspection). v1 covered: `/wake` command + AGENTS.md
   line (T5).
6. ~~wake-api LAN-open attack surface~~ — GONE with T3 (dropped).
7. Generated traefik rules are root-owned 0600 (unreadable without
   interactive sudo) and the docker socket needs sudo on Pistachio —
   verification steps that touch them may need the owner at the keyboard.
8. ~~Comfy pairing stale~~ — RESOLVED: owner confirmed comfy = **.222**; fix
   `COMFY_CONTAINER_NAME` `.217` -> `.222` (careful patch, T4).

## v4 re-orchestration (2026-12-18)

Owner decision (2026-12-17/18): Pistachio (192.168.0.2) is the always-up
agent-server hub, so wake is **centralized** there — the v3 premise that
wake logic runs per-host (where the box doing the waking might itself be
down) is gone. This section supersedes the v3 design above (the T1/T2
implementation and the M1 milestone are retired); T-IDs stay stable, no
renumbering.

- **Centralized `wake-api` container on Pistachio** (lane L3, built in
  `~/docker`) replaces the per-host bash script: `setup/wake` and the
  dotfiles registry (`dotfiles/fleet/wake.json`) are deleted from this
  repo; `dotfiles/fleet/wake.env` is removed from disk (it was gitignored).
  The container owns the registry, probe-first logic, and the capped wait.
- **API contract (v1)**: `POST /wake/<alias>` — probe → wake → capped
  wait, answering 200 up / 504 timeout / 404 unknown alias;
  `GET /status/<alias>`; `GET /health`; plus `POST /wol/<mac>` — the
  existing traefik middleware contract (T4), unchanged.
- **Consumers become thin HTTP clients**: the plugin `fleet-wake.js` (T5,
  a later lane) does `fetch POST http://192.168.0.2:8086/wake/<alias>`
  from model.request/retry hooks scoped to element-win-strata — no
  shell-out. The CLI `wake <host>` (wol.zsh) is a curl one-liner against
  the same API; the wait happens server-side (up to 300s), so the client
  uses a generous max-time and v1 accepts no `--wait`/`--timeout`.
- **Registry**: `stacks/wake-api/registry.json` in the docker repo
  (aliases element-windows, cashew, Pine); MACs are single-source in the
  gitignored `~/docker/.env` on Pistachio (`mac_env` per alias). No second
  copy lives in dotfiles.
- **WSL chain (element) + idle policy (T6) DEFERRED to v2** — they need a
  dedicated Element-Windows-only ssh key first; not v1 scope.

## v4.1 — sleep (2026-12-18)

Owner decision (2026-12-17): the wake-api container gains
`POST /sleep/<alias>` — wake's inverse, put a box to sleep over ssh.

- **Endpoint semantics** (lane L4, docker repo): probe-first — already
  asleep (probe fails) answers success immediately, no ssh. Otherwise
  ssh-executes the alias's sleep command, then confirms with an
  INVERTED probe (the probe must start failing within `WAKE_SLEEP_TIMEOUT`,
  default 60s). Unconfirmed-by-timeout answers **504 honestly** — never a
  bare 200. Single-flight: concurrent sleeps for one alias collapse into
  one execution.
- **Aliases + commands**: `cashew` → `systemctl suspend`; `Pine` →
  `pmset sleepnow`; `element-windows` → Windows S3 suspend; `element` →
  `wsl.exe --shutdown` from the Windows host — the RAM-for-Basalt lever
  (the old `wsl-down` bullet in T2 above, now an API alias; new registry
  entry, L4).
- **Service key** — a new fleet identity class (service: not a host, not
  GitHub): `~/.ssh/id_ed25519_wakeapi` generated on Pistachio. Pubkey in
  `dotfiles/ssh/authorized_keys` with `restrict,from="192.168.0.2"` (only
  Pistachio's container ever holds the private half) and the
  `(service key, not a fleet node)` marker so key hygiene treats it like a
  manual device; NEVER registered with GitHub. Container side (L4, 1c199f5):
  NO bind mount — the private key is seeded ONE TIME into the existing
  `wake-api-data` named volume at `/data/id_ed25519_wakeapi` (container uid
  10001 can't read a margey-owned 600 host file; a volume avoids touching
  stacks/traefik.yml, which carries sibling WIP). Owner's one-time seed
  (post-rebuild):
  `docker exec -i -u 0 wake-on-lan sh -c 'cat > /data/id_ed25519_wakeapi && chown 10001:10001 /data/id_ed25519_wakeapi && chmod 600 /data/id_ed25519_wakeapi' < ~/.ssh/id_ed25519_wakeapi`.
  `WAKE_SSH_KEY` defaults to that volume path — a future bind-mount stays a
  one-liner. ssh runs StrictHostKeyChecking=accept-new, no staging;
  known_hosts persists at `/data/ssh_known_hosts` in the same volume (the
  wake user has no home). Targets got the line appended live (append-only,
  idempotent) and converge via sync_authorized_keys.
- **Pending owner prerequisites** (full per-alias notes live in the docker
  repo's `stacks/wake-api/registry.json` — the detailed source):
  - cashew — cmd is `sudo -n systemctl suspend`: polkit refuses bare
    systemctl over ssh, and sudo -n needs NOPASSWD. One-time fix ON CASHEW:
    `echo 'margey ALL=(root) NOPASSWD: /usr/bin/systemctl suspend' | sudo tee /etc/sudoers.d/wake-api-suspend && sudo chmod 440 /etc/sudoers.d/wake-api-suspend`.
    Until it lands /sleep/cashew returns an honest 502 (sudo stderr inside).
  - Pine — `pmset sleepnow` exits 0 ("Sleeping now...") but the box did NOT
    sleep: a standing caffeinate PreventSystemSleep from another opencode
    session (~30h old at test time) blocks it. RESOLVED 2026-12-18: the
    serve plist no longer wraps in caffeinate and the pmset pin is gone
    from lib.sh (worker Macs sleep by design — WoL wake on demand); the
    standing assertion was released at the live convergence, so
    /sleep/Pine is unblocked by our side — the sleep-now test itself
    stays owner-triggered.
- **element-windows dual-boot**: sleep is safe — the sleep command never
  picks an OS; the running OS just suspends. The caveat is the wake-BACK:
  WoL boots whichever OS the hardware picks (Windows or Bazzite), same as
  any wake.
- **element-windows stay-awake guard (2026-12-19)**: the box must NOT
  idle-sleep WHILE Basalt is serving. Upstream Basalt's own stay-awake guard
  is integrated-GPU-only, and the desktop UI's SYSTEM power request dies with
  the app — so the owner's 15-min AC idle timer used to suspend the box
  mid-generation on headless dispatches (phone/agent/TUI never reset the
  input timer). Fix lives in `basalt.ps1` `Invoke-Power` (the elevated
  `basalt-power` task, same loop as the GPU power cap): hold
  `ES_SYSTEM_REQUIRED` via SetThreadExecutionState while the model is loaded
  (ActiveStates), release after the idle-confirm gate when it sleeps/unloads
  (IdleStates, cap back to 600W). Per-process request — dies with the loop;
  fail-open — if the guard can't be set up, the cap loop continues without
  it. Idle behavior unchanged: idle-sleep 300s unloads the model → request
  released → the 15-min idle timer applies again. Gotcha that cost a deploy:
  PS hex literals above Int32.Max wrap (`0x80000000` parses as -2147483648) —
  use decimal literals for Win32 flags (HEAL-20261219-q3f).
- **Pine**: Wi-Fi — wake-back stays best effort (v3 caveat, unchanged).
- **Client**: `sleepy <host>` (dotfiles/zsh/wol.zsh) — curl one-liner
  mirroring `wake`, `-m 90` (sits above the server's 60s cap). Named
  `sleepy`, NOT `sleep`: a zsh function named `sleep` would shadow the
  coreutils binary interactively.

## 2026-12-24 — wrong element-windows MAC fixed; long-build wake diagnosis

**Symptom (owner report):** long-running builds on other opencode machines
(cashew/Pine, up to ~an hour) finish and then wake "doesn't work as
intended" — model dispatch hangs/fails for a long stretch instead of waking
the LLM host.

**Root cause:** `WAKE_MAC_ELEMENT_WINDOWS` in the gitignored `~/docker/.env`
held a MAC that matched **no adapter** on Element-Windows (stale/other-NIC
value). The active NIC (`Ethernet 3`, Realtek PCIe 5GbE, `192.168.0.222`)
has a different MAC (confirmed via `Get-NetAdapter` and the Pistachio ARP
table; the real value lives only in `~/docker/.env` — never in git). The
wake-api sent every magic packet to the wrong MAC, so a box in S3 never
received a valid WoL frame — wake-api probes timed out (Dec 19: 8
timeouts; other multi-hour sleeps the same). cashew and Pine's
`WAKE_MAC_*` values matched their active NICs; only element-windows was
wrong.

**Why it looks exactly like the long-build report:** during a quiet build
there are no model requests, so element-windows idle-unloads the model
(300 s) and then AC idle-sleeps (15 min) like any machine. When the build
finishes the session's next model request hits the `fleet-wake` plugin:
`POST /wake/element-windows` waits up to 300 s, the wrong-MAC WoL never
wakes the box, the POST returns 504, dispatch proceeds and fails, the retry
hook waits 15 s and bumps the attempt (`RETRY_CAP = 6`) — each retry
re-enters the 300 s wait, so the session can spin for tens of minutes
before surfacing an error.

**Fix (2026-12-24):** corrected `WAKE_MAC_ELEMENT_WINDOWS` in
`~/docker/.env` to the active Ethernet 3 MAC (backup
`.env.bak-wake-mac-20261224`) and recreated the `wake-on-lan` container
(`docker compose up -d --no-deps wake-on-lan` from `~/docker`); container
env verified, `/status/element-windows` healthy. Ethernet 3 already has
`WakeOnMagicPacket Enabled` + `Shutdown Wake-On-Lan Enabled`; S3 is the only
sleep state (hibernation off, so no S3→hibernate conversion). A live
sleep→wake test was NOT run (Basalt is the fleet's model host —
owner-triggered when no session is active).

