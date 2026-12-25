# Basalt — element-windows LLM server (management + game-detection e2e)

Deep reference for the self-hosted Basalt LLM server on element-windows and its
management script `setup/basalt/basalt.ps1` (repo) → deployed to
`<install>\basalt.ps1`. Verified-state dates below are 2026-12-16 unless noted.

## What Basalt is

Self-hosted LLM server on element-windows (RTX 5090):

- Install root `$B` = `C:\Users\Margey\Apps\Personal\Basalt`.
- Engine **v0.11.0** (since 2026-12-24; upgraded from v0.8.0 — Muse
  Glimmer 1.5 support); OpenAI + Anthropic APIs on `:16394` (LAN). A Traefik
  route `basalt.<domain>` exists but is internal-only.
- Fleet provider `element-win-strata` in the shared opencode config. Models:
  **muse-glimmer-512k** (primary/default — Muse Glimmer 1.5 30B NVFP4
  Uncensored pack, added 2026-12-24: 512K, int8 KV, vision dynamic),
  qwen4-512k (max-running 3, ple-io direct). The qwen3.8-256k/512k pair was
  removed 2026-12-24 (config entries + packs).
- Config locks from the 2026-12-16 window: `engine.idle-unload = 300`,
  `server.queue-timeout = 300`. **`server.queue-timeout` is 0.8.0+ only** —
  older engines reject the key at startup.
- Revert criteria: slots back to 2 if `basalt_kv_refused_total` climbs or
  queue-time rises under real parallel load.

## Management script

`setup/basalt/basalt.ps1` → `<install>\basalt.ps1`. **PS 5.1 compatible**
(Windows PowerShell; no pwsh-only syntax). Modes
(`-Mode X`, default `status`):

| Mode | What it does |
|---|---|
| `install` | deploy self + named exes + Startup lnk, configure, start the daemon (unelevated) |
| `update` | fetch a STABLE release, stage-validate-swap the engine, rebuild .venv, relaunch (below) |
| `configure` | set `engine.idle-unload` / `server.queue-timeout` via targeted in-place JSON edits |
| `restart` | stop daemon + server, start server, wait for health (180 s) |
| `daemon` | resident loop (unelevated): server lifecycle + crash guard + game/VRAM guard |
| `power` | GPU power-cap loop (body of the elevated task): 400 W loaded / 600 W idle |
| `power-tasks` | the ONE elevated step: register the merged `basalt-power` task, remove legacy basalt-power-watch / basalt-power-resume |
| `gamecheck` | read-only game-detection diagnostic (below) |
| `status` | current daemon / server / game / power state |

**Architecture (Option B — privilege split).** The daemon runs **unelevated**
from the Startup-folder lnk (`Basalt Monitor.lnk` →
`bin\BasaltMonitor.exe -Mode daemon`) and owns the server lifecycle + crash
guard + game/VRAM guard — no admin needed (nvidia-smi `-pl` does). GPU power
lives in **ONE merged elevated task** `basalt-power` (`-Mode power`,
400 W loaded / 600 W idle). `power-tasks` is the one-time elevated step (a
single UAC click) that registers the merged task and removes the legacy
tasks.

**Named exes for Task Manager:** `BasaltMonitor.exe` (a copy of
powershell.exe) and `BasaltServer.exe` (a copy of the venv python) so the
friendly names are recognizable in Task Manager. Daemon identity is the
**PID file** (`daemon.pid`): lifecycle actions resolve ONLY that process —
never "any BasaltMonitor.exe". Clean stops use the **stop-file protocol**
(`daemon.stop`), not a kill.

**Crash-loop guard:** restart backoff 30 / 120 / 300 / 600 s (capped), gives
up after 5 attempts, resets when the server holds ≥ 60 s uptime.

## Update flow

`basalt.ps1 update [-Version X]` (X optional; empty = latest stable):

- **Releases-only** GitHub fetch; `/releases/latest` excludes pre-releases by
  design, and the script still asserts `prerelease=$false` — a pre-release is
  refused, never used. An explicit `-Version` fetches that tag and refuses if
  it is a pre-release.
- **Stage-validate-swap, fail closed:**
  1. validate the zip's required entries (`serve\server.py` + the 3 engine
     exes) BEFORE any deletion;
  2. rebuild `.venv` from the zip's `pyproject.toml` + `uv.lock`
     (`uv sync --frozen`) BEFORE the file swap;
  3. stage `serve.new\` + `*.new` beside their final names, validate the
     staged copies; only then delete the old files and move staged into place.
- **Download:** prefers `curl.exe` (ships with Windows 10+) with `-C -`
  resume — PS 5.1 `Invoke-WebRequest` crawls on the ~91 MB asset (measured
  ~22 KB/s vs curl ~4 MB/s, 2026-12-16). The staged zip is
  **integrity-validated** (`ZipFile.OpenRead` entry check) before reuse: a
  partial zip (e.g. left by a killed download) can never be reused.
- **After the swap:** copies NEW `data/` files from the zip (never
  overwrites existing host files). 0.8.0 shipped `data\flags.toml` and the
  host lacked it — the server crash-looped until manual extraction (fixed
  2026-12-16).
- Zip items `data/ docs/ tools/ LICENSE README` are NOT wholesale-replaced —
  existing host copies are left for operator review.
- **Pitfall (2026-12-24, v0.8.0 → v0.11.0):** a release can CHANGE an
  existing `data\` file. `data\flags.toml` (the flag schema the server's
  config parser reads) was stale v0.8.0 after the update and the server
  crashed on start with `AttributeError: 'Namespace' object has no attribute
  'vision_cache_mib'` (`config check` hit the same). Fix: back up the host
  `data\flags.toml`, compare structurally against the zip's copy (no custom
  keys on the host in this case), replace it with the zip's — then
  `basalt.exe config check` passes and the server starts.
- **Over-ssh pitfall:** Win32-OpenSSH kills the ssh session's child tree on
  teardown, so a daemon launched by `basalt.ps1 restart`/`update` inside an
  ssh command dies when the session closes. Launch it detached instead:
  `Invoke-CimMethod Win32_Process Create` with
  `wscript.exe "<B>\bin\BasaltDaemonHidden.vbs"` (or the scheduled
  `basalt-power` task, which is already detached). Also: the elevated power
  task holds `bin\BasaltMonitor.exe` (a renamed powershell.exe copy); stop
  the task + process before an update's `Ensure-DaemonExe` copy, or it fails
  with "file in use by another process".

## Game/VRAM detection + the e2e test process

Detection is **launcher-mediated** (owner requirement — lightweight, ≤ 2
enumerations per poll):

- `Get-GameActive` sees launcher processes (`-Launchers`, default `steam`,
  `heronite-rs`); while a launcher runs it enumerates their children via ONE
  `Win32_Process` projection (Name / ProcessId / ParentProcessId only),
  subtracts `-LauncherNoise` patterns; remaining children are game
  candidates.
- Candidate names are **sticky**: they persist across polls and prune when
  the process exits (so a game that outlives its launcher still counts).
- The guard fires on **game-active OR vram-free < threshold** (default
  6000 MiB) while a model is loaded; `Unload-Drain` then POSTs `/unload`
  until 409 stops (bounded ~60 s).

**Noise-list rule (e2e-proven 2026-12-16):** always-running system processes
MUST be in `-LauncherNoise`, or sticky can never prune. Proof case:
`conhost.exe` — Windows spawns a console host as a child of any console
launcher child; it leaked as a "game candidate", latched sticky, and would
have made the guard consider a game active forever. Defaults now include
`conhost*` + `msedgewebview2*`. `-LauncherNoise` is the owner-tunable knob.

**E2E procedure** (reuse this for future detection changes):

1. `-Mode gamecheck` is the read-only diagnostic: prints launcher / candidate
   / sticky / decision lines plus the guard verdict verbatim.
2. Functional test = **fake launchers in `%TEMP%`** (copies of powershell.exe
   renamed `steam.exe` / `heronite-rs.exe` — NEVER touch the Basalt dirs),
   each spawning a fake game child + a noise child (`steamwebhelper`).
   Scenarios: baseline; launcher+game+noise; launcher dead + game alive
   (stateless=False — daemon stickiness tested via the extracted
   `Get-GameActive` with a seeded `-Sticky` hashtable); noise-only child
   (must be False).
3. Teardown: kill the fake procs, delete the temp dir, verify leftover
   fakes = 0.

Sticky continuity is **in-daemon memory** — `gamecheck` runs start fresh; use
`would-be-sticky` output + the harness for cross-invocation reasoning.

## Operational notes / pitfalls learned 2026-12-16

- **Windows OpenSSH kills the whole process tree** when the session ends —
  launch persistent processes detached (a one-off scheduled task, or
  `Invoke-CimMethod Win32_Process Create`), never as a child of the ssh
  session.
- **PS 5.1 quirks:** `Write-Host` output is swallowed when a script call is
  piped to `ForEach-Object` (don't pipe the call); `echo` in zsh eats `\b` in
  paths (use heredocs/printf for PS scripts); EncodedCommand cmdline limit
  ~8191 chars — large payloads via stdin pipe
  (`base64 -w0 file | ssh host "powershell -EncodedCommand …"`; here-strings
  `<<<` failed for ~135 KB where the pipe worked).
- `server.queue-timeout` is a **0.8.0-only** config key — older engines
  reject it at startup (see "What Basalt is").
- The Basalt host repo (`Apps\Personal\Basalt\.git`) tracks ONLY the owner
  setup layer (`basalt.ps1`, config, living docs). Engine files (`serve/`,
  `docs/`, `tools/`, the exes) are release artifacts — gitignored, never
  committed.
## Fleet convergence — the ansible llm_primary lane (owner 2026-20)

The `llm_primary` group DRIVES Basalt management (`roles/basalt`; gate:
`'llm_primary' in group_names` + windows family branch — NOT
`fleet_provision`, which stays false for build lanes). Below the RAM floor,
work allocation remains forbidden for every HOSTS_LLM_PRIMARY box: RAM/VRAM
stay dedicated to the inference engine; managing the model host itself is
the carve-out, not work. (Tier-2 `llm_backup` hosts do NOT drive this lane
today — owner-gated growth path; they run an LLM AND do work, machine
server always configured.)

What the lane cascades per converge (`--tags basalt`, or the umbrella
`provisioning`; rides `--tags wake` like every roster host — the box
sleeps):

1. **basalt.ps1 sync** — `setup/basalt/basalt.ps1` (this repo) →
   `<install>\basalt.ps1` (win_copy; repo = single source — the box used to
   run whatever was last hand-copied, "not casc at all yet").
2. **Version check + AUTO-update** — installed `bin\basalt.exe --version`
   vs `releases/latest` (equality-only; pre-releases never — the script's
   own invariant; repo slug parsed from basalt.ps1, DRY). New stable →
   `basalt.ps1 update` (stage-validate-swap + .venv rebuild + relaunch +
   180s health wait — the script's fail-closed path; async 900s). Disable:
   `fleet_basalt_update: false`.
3. **configure** — config locks re-asserted every converge (targeted
   in-place JSON edits; idempotent by design).
4. **power-tasks** — the ONE elevated step, run headless (admin-over-ssh
   gets an elevated token automatically — Win32-OpenSSH#84; no UAC prompt
   is possible or needed). Fail-soft: a refusal lands here, never aborts.
5. **status report** — daemon/server/game/power state as converge evidence.
   Daemon NOT running = loud report (the Startup lnk starts it at logon;
   the lane never force-detach-starts — the detached-launch pitfall above).
6. **sleep-guard + standby timeout** — the lane makes idle sleep PERMITTED
   (`powercfg /change standby-timeout-ac`, `fleet_basalt_sleep_timeout_min`,
   default 15 = cashew's backstop precedent; AC only — desktop box; a 0
   timeout = never sleep) and the daemon GUARDS it: `SetThreadExecutionState`
   held while Basalt is busy (engine-busy state = in-flight request, or a
   watched game active), released when idle (owner 2026-20, guard variant:
   Windows native idle sleep does the sleeping; the daemon only guards —
   the Linux oc-worker inhibitor pattern). Transitions log to the daemon
   log (`sleep-blocker HELD/RELEASED`) — the on-box evidence path is
   `powercfg /requests` (holder visible while busy) + the log. The next
   model request after sleep is covered by fleet-wake WoL (auto-wake for
   `element-win-strata`); the owner accepts the wake latency
   ("didn't want host up if nothing pending").

Gaps + owner steps:

- **First run on a fresh box**: the lane converges an EXISTING install only.
  Owner-present: copy basalt.ps1 to the install root, run `basalt.ps1
  install` (deploys self + named exes + Startup lnk, configures, starts
  the daemon).
- **Linux/Bazzite branch**: the manager script is PowerShell-only (engine is
  cross-platform Python) — documented gap; the branch lands with the
  Basalt→Bazzite migration when HOSTS_LLM_PRIMARY moves.
- **Deprovision**: the lane's artifacts leave with the machine (basalt-power
  + legacy tasks, Startup lnk, synced script — `deprovision_windows`); the
  engine + models under the install root are OWNER data (checklist decision,
  like EmuDeck).
- The box-side git repo (`Apps\Personal\Basalt\.git`) tracks the setup
  layer; the lane's sync writes the file directly (deploy model above) —
  the box repo sees the change as owner-managed state.
