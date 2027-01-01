---
name: new-model
description: "Use when adding a new LLM model to the fleet (Basalt on element-windows or Strata on cashew/other LLM hosts) and making it the opencode default or an agent model — 'add Muse', 'new model', 'switch default model', 'add qwen5', 'add muse to cashew/strata'. Covers the engine pack/config, the shared opencode.json provider entry (limit + reasoning effort trims), slim agent mapping, fleet_gpu_profiles allowlist, propagation/reload to every host, and verification. Models are per-host: a model exists only where its engine serves it."
metadata:
  provenance: fleet-learning
  captured: 2026-12-24
---

# New model — engine → opencode → agents → fleet

One model, four surfaces. Miss one and the fleet disagrees about what
exists. Worked examples on disk: Muse Glimmer 1.5 (Basalt,
element-windows, 2026-12-24) and Qwen4-35B-A3B Balanced (Strata, cashew).

## 1. Decide engine + host first

- **Blackwell / RTX 5xxx → basalt; everything else → strata; no GPU → none.**
  `setup/gpu/select-engine.sh` derives it from `nvidia-smi` (compute cap
  ≥ 10, else the RTX 5xxx name rule). A mismatch vs the declared `engine`
  in `fleet_gpu_profiles` is reported loudly — never silently reconciled.
- `ansible/group_vars/all.yml` `fleet_gpu_profiles` is the **single
  source** for engine, GPU, power/clock, port, and the per-host model
  allowlist (`models:` — the llm_engine lane prunes managed models to
  it; vision models are NEVER pruned).
- A model lives only where its engine serves it. cashew doesn't have
  Muse and shouldn't until Strata supports it — that's the normal
  state, not a gap. Agents opt into a host's model via
  `opencode_agent_model` (see §4).

## 2. Engine side

### Basalt (element-windows)

Install root `$B` = `C:\Users\Margey\Apps\Personal\Basalt`; repo
`setup/basalt/basalt.ps1` → `<install>\basalt.ps1`. Engine v0.11.0
(since 2026-12-24). Daemon + server on `0.0.0.0:16394`.

1. Pack into `<install>\bin\models\*.basalt`.
2. `bin\basalt_config.json` — add a `models[]` entry:

   | Field | Rule |
   |---|---|
   | `model` | `models/<pack>.basalt` |
   | `alias` | `<model-slug>-<ctx>` (e.g. `muse-glimmer-512k`) — this becomes the opencode model id |
   | `max-context` | the pack's real context (524288 for 512K) |
   | `kv` | pack's KV type (`int8` for Muse; `nvfp4` for Qwen4) |
   | `vision` | `dynamic` (packs are vision-capable) |
   | `max-running` | 3 |
   | reasoning tuning | **only if the pack/engine wants it** — Qwen4 carries `reasoning-effort`/`reasoning-budget-tokens`/`thinking-loop-tokens`/`answer-room`/`ple-io: direct` (Qwen-specific); Muse shipped with engine defaults. Don't copy Qwen's tuning onto a different family. |

3. Engine locks stay global: `engine.idle-unload = 300`,
   `server.queue-timeout = 300` (queue-timeout is 0.8.0+ only).
4. Back up first: `basalt_config.json.bak-<date>`, `flags.toml.bak-<date>`
   (see `docs/basalt.md`). Restart the daemon (basalt-power task
   re-applies the 400 W cap).

### Strata (cashew / other Linux LLM hosts)

1. Add the model to `fleet_gpu_profiles[<host>].models` in
   `ansible/group_vars/all.yml` (family, build, context, kv, parallel,
   drafting, vram_reserve_mib, compaction — copy the precedent entry
   for the same family).
2. Render/launch via `setup/gpu/strata-render-launch.sh` — **corrected
   flags**: `--context` (not `--max-context`), `--kv int8` (not `q8_0`),
   `--drafting dflash2`. `strata-install.sh` deploys BOTH terminal
   service + AppImage/Gearlever.
3. Port: cashew uses **8081** (Steam's steamwebhelper holds 8080).
   Rendered as `FLEET_GPU_PORT` from the profile; the unit omits
   `--port` when unset.

## 3. opencode config — shared + server mirror

Edit **both** `dotfiles/.config/opencode/opencode.json` (shared fleet
config) and the server-local `~/.config/opencode/opencode.json` on
Pistachio (authoritative; differs only by the `mcp.caveman` block —
preserve it). Provider blocks: `element-win-strata` →
`http://192.168.0.222:16394/v1`, `cashew-strata` → cashew's Strata
port (8081). Model entry:

- **Name**: `"<Model> <version> <variant> (<CTX>)"` — **no quantizer
  in the display name** (e.g. `Muse Glimmer 1.5 30B Uncensored
  (512K)`; the quantizer lives in the engine config's `kv`). The
  `(512K)`/`(256K)` suffix is the context.
- **limit**: copy the precedent for the *same context size* — never
  invent. 512K precedent: `context 524288, input 400000, output
  32768`. 256K precedent: `context 262144, input 245760, output
  32768`.
- **capabilities.reasoning.effort**: mirror the live `/v1/models`
  `reasoning.supported_efforts`, then add the fleet's client trims
  (Qwen4 precedent): keep the fleet order
  `["none", "low", "medium", "high", "xhigh", "max"]` even when the
  server doesn't list `none`/`max` — variants only request what the
  server supports, and the trims are harmless. **Verify** every agent
  variant (§4) is in the live `supported_efforts`.
- **MagnetAPI Claude entries**: also set
  `compatibility.supportsThinkingBlockBinding: false`. MagnetAPI rejects
  Anthropic's `block_binding`, which the `@opencode/ai` adapter
  auto-injects for Claude model IDs at v5.1+ — without the override every
  Claude request 400s (commit d9b942e). Non-Claude families need nothing.
- Default model: `model` + `agent.title` in the same file.

## 4. Agents — all of them

`dotfiles/.config/opencode/oh-my-opencode-slim.json` — **all 10
agents** (orchestrator, explorer, oracle, designer, fixer,
design-expert, security-expert, librarian, council, observer) point at
the new model; **variants stay shared**: orchestrator/designer/fixer/
design-expert/security-expert = `high`, oracle = `xhigh`,
explorer/librarian/council/observer = `medium`.

The cloud set is a separate duplicate, not part of the 10 above: `cloud` +
`cloud-*` agents on `magnetapi/*` (there is no `presets.cloud` any more —
`sessionPresetRouting` is off; the cloud set is plain agents). Adding a model
for cloud means adding it to the `magnetapi` provider's `models` list in
`opencode.json` — env key `MAGNET_API_KEY` (never committed), no engine /
`fleet_gpu_profiles` entry; root agents stay self-hosted.

Prefer the per-host knobs over editing the static file. In
`ansible/group_vars/all.yml` or `host_vars/<host>/vars.yml`, select a
named `opencode_active_profile` from `opencode_profiles`, set individual
`opencode_agent_models`, or retain the scalar `opencode_agent_model`
fallback (`element-win-strata/muse-glimmer-512k`). Resolution is
profile → per-agent override → scalar fallback. The Ansible role validates
every provider/model against `opencode_provider_hosts` and the mapped
`fleet_gpu_profiles[host].models`; unknown agents/providers/unserved models
fail the render. For one-host, one-agent temporary selection, edit
`~/.config/opencode/oh-my-opencode-slim.local.json` as
`{"agents":{"fixer":"provider/model"}}`; only a model listed in the
rendered `oh-my-opencode-slim.json.fleet` allow-list is accepted by
`slim-local-merge`. Linux fresh-install keeps the checked-in static JSON
until Ansible renders a host profile. WSL-to-Windows sync copies the active
rendered profile and local override sidecar; it does not recalculate models.

Verify coverage: `grep -rn "element-win-strata/\|cashew-strata/"
dotfiles/.config/opencode` (excl. `tests/`) — every agent + default +
title must point at the new model; `commands/` normally carry no model.

## 5. Propagation + reload

- **Pistachio is the source.** Sync shared config (`opencode.json`,
  `oh-my-opencode-slim.json`, `AGENTS.md`), `plugins/` (single
  `fleet.js` now — never the old per-feature files), `commands/`,
  and new skills from Pistachio to every client. Ansible converge is
  the formal path (managed links, force takeover); manual stopgaps
  use `scp`/`tar` into each host's `~/.config/opencode` (Linux
  symlinks to the repo, Windows/Pine are copies). Remote worktrees
  show local changes until commit+push — expected.
- **Config, not just assets**: `fleet.json` is per-host (role
  `home` Pistachio / `client` workers / `llm` LLM hosts, written by
  `ensure_fleet_config` / `wsl_outbound_opencode`); `machines.json`
  only on worker hosts; `serve.env` only on Linux serves (Windows
  uses the `OpenCode Serve` scheduled task + `service.json`).
- **Cleanup the old**: after syncing, remove stragglers on every
  host — old `fleet-*.js` plugin files, stray `fleet.js`/`fleet-*.md`
  in the config root (not `plugins/`/`commands/`), `*.mjs`/`*.ps1`/
  `.vbs`/`.lnk` leftovers, `opencode.jsonc.bak.*`, old
  `opencode-machine-worker` systemd/launchd units, and stale
  `machines.json` on LLM hosts. WSL distros idle-stop: wake with
  `wsl.exe -d Ubuntu-24.04 -- bash -c 'sleep 90 &'` and sync inside
  the window (its config uses repo symlinks — sync the repo, not the
  config dir).
- **Reload**: servers hot-reload via the config-dir watcher — confirm
  `model.updated`/`provider.updated`/`agent.updated` in the host log.
  Plugin load is lazy (first `opencode run`); a serve restart alone
  may not start the worker — trigger a run and check
  `[machine-worker] connected; hello sent`. Restart only if no reload
  (systemd `opencode-serve` / launchd `com.margeyshah.opencode-serve`
  / Windows `OpenCode Serve` task).

## 6. Verify end-to-end

1. Engine: `/health` (`status ok`, model loaded, `max_context`,
   `images true`) and `/v1/models` (alias, `context_length`, loaded
   `kv`, `slots`, `video`, `supported_efforts`/`default_effort`).
2. opencode: `opencode models` shows the provider/model on every host;
   a smoke prompt through the agent (e.g. reply `MUSE-OK`).
3. Tests: `node --test dotfiles/.config/opencode/tests/*.harness.test.mjs`
   (all feature harnesses, re-pointed at the single `fleet.js`) — all
   green. Verify `fleet-status` marks LLM hosts (`llm=primary`,
   `worker=n/a (llm-primary)`) instead of flagging them offline.
4. Tool/skills sweep (a model change can silently drop tools): `ctx_search`
   and `ctx_execute` answer, `ctx_doctor` all PASS (version WARN only),
   `dotfiles/scripts/validate-skills.sh` all PASS, and the new model is
   the default + all 10 agents + `agent.title` — grep for stale
   `qwen4|qwen3|deepseek` agent/default references (historical examples in
   skill prose are fine). Self-heal/self-learning still load; file a
   HEAL entry if a command/test/tool had to be fixed mid-task.
4. Keep the old pack + config backups until the new model is proven
   in daily use; then delete stale packs (Qwen3.8 removal freed
   ~42 GiB on element-windows).

## Growth path (new host / new engine support)

When Strata gains a model the fleet wants: add it to
`fleet_gpu_profiles[<host>].models` + a provider entry in the shared
opencode.json, and let hosts opt in with `opencode_agent_model` — no
per-host special cases, no re-layout of the shared config.
