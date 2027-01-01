// fleet-handoff harness — stubs the opencode plugin API (ctx.session.hook
// capture), points the plugin's env seams (FLEET_LLM_TIER_STATE,
// WORK_HANDOFF_FORCED, HOST) at temp files/values, loads the plugin fresh
// per test (data: URL import — the plugins are .js without a package.json
// type field, and data: URLs are always ESM), writes a state file per
// scenario, and asserts the handoff / handback / llm-pause directives
// across every tier-2 state transition.
//
// Run: node --test dotfiles/.config/opencode/tests/fleet-handoff.harness.test.mjs
// (or from this dir: node --test)
//
// Structure mirrors the fleet-attrib lane harness (stub ctx, per-scenario
// fresh plugin instance, counted assertions) + the fleet-docs-guard harness
// (temp workspace + env seams read at call time by the plugin).
//
// State-contract under test (documented in the plugin header):
//   ~/.local/state/fleet/llm-tier-state.json (FLEET_LLM_TIER_STATE override)
//   { host, tier, free_mb, floor_mb, below_floor, in_use, handoff_targets,
//     handoff_started_at }

import { test, before, beforeEach, after } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { writeFileSync, rmSync, mkdtempSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { tmpdir } from "node:os";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const PLUGINS = path.join(here, "..", "plugins");
const FLEET = path.join(PLUGINS, "fleet.js");
const HANDOFF = "handoff";
const BUSYWAIT = "busy";
const ATTRIB = "attrib";

// The plugins log by design (console.error); keep harness output to
// assertions only.
const realError = console.error;
console.error = () => {};

// ---------------------------------------------------------------- temp workspace
const workdir = mkdtempSync(path.join(tmpdir(), "fleet-handoff-harness-"));
const stateFile = path.join(workdir, "llm-tier-state.json");
const missingState = path.join(workdir, "no-such-state.json");

// Env seams — the plugin reads them at call time; reset in beforeEach.
const HOST_ID = "TestBox";
const realDateNow = Date.now.bind(Date);
const HANDBACK_WINDOW_MS = 10 * 60 * 1000; // mirrors the plugin constant

function resetEnv() {
  process.env.HOST = HOST_ID;
  process.env.FLEET_LLM_TIER_STATE = stateFile;
  delete process.env.WORK_HANDOFF_FORCED;
  rmSync(stateFile, { force: true });
  Date.now = realDateNow;
}
before(resetEnv);
beforeEach(resetEnv);
after(() => {
  console.error = realError;
  Date.now = realDateNow;
  delete process.env.HOST;
  delete process.env.FLEET_LLM_TIER_STATE;
  delete process.env.WORK_HANDOFF_FORCED;
  rmSync(workdir, { recursive: true, force: true });
});

function stubNow(epochMs) {
  Date.now = () => epochMs;
}

// ---------------------------------------------------------------- state writers
function writeState(obj) {
  writeFileSync(stateFile, JSON.stringify(obj), "utf8");
}
// A tier-2 host below the floor (the canonical handoff scenario).
const tier2Below = (extra = {}) => ({
  generated_at: "2026-12-23T12:00:00Z",
  host: HOST_ID,
  tier: 2,
  free_mb: 1234,
  floor_mb: 8192,
  below_floor: true,
  handoff_targets: ["Pine", "Pistachio"],
  ...extra,
});
const tier2Healthy = (extra = {}) =>
  tier2Below({ free_mb: 12000, below_floor: false, ...extra });

// ---------------------------------------------------------------- plugin loading
// A unique trailing comment per load: identical data: URLs hit Node's
// module cache (one shared instance), which would leak module state
// (lastVerdict / handbackUntil) across tests. Distinct source -> distinct
// instance -> per-test isolation.
let loadCount = 0;
async function loadPlugin(file) {
  const src = await readFile(file, "utf8");
  const unique = `${src}\n// harness instance #${loadCount++}\n`;
  const mod = await import(
    `data:text/javascript;base64,${Buffer.from(unique).toString("base64")}`
  );
  return mod.default;
}

function makeCtx() {
  const hooks = {};
  const ctx = {
    tool: {
      hook: async (name, cb) => {
        (hooks[`tool:${name}`] ??= []).push(cb);
      },
    },
    session: {
      hook: async (name, cb) => {
        (hooks[name] ??= []).push(cb);
      },
    },
  };
  return { ctx, hooks };
}

// All features now live in one fleet.js: `files` selects which feature
// flags are on (others =0), and a single setup() registers exactly those.
const ALL_FLAGS = ['FLEET_MACHINES_PLUGIN', 'FLEET_WAKE_PLUGIN', 'FLEET_GUARD_PLUGIN', 'FLEET_ATTRIB_PLUGIN', 'FLEET_HANDOFF_PLUGIN', 'FLEET_BUSY_WAIT_PLUGIN', 'FLEET_DOCS_GUARD_PLUGIN', 'FLEET_WORKER_PLUGIN'];
const FILE_FLAGS = { handoff: "FLEET_HANDOFF_PLUGIN", busy: "FLEET_BUSY_WAIT_PLUGIN", attrib: "FLEET_ATTRIB_PLUGIN" };
async function freshPlugin(files = [HANDOFF]) {
  for (const k of ALL_FLAGS) process.env[k] = "0";
  for (const f of files) {
    const flag = FILE_FLAGS[f];
    if (flag) process.env[flag] = "1";
  }
  const { ctx, hooks } = makeCtx();
  const plugin = await loadPlugin(FLEET);
  await plugin.setup(ctx);
  return { ctx, hooks };
}

async function fireContext(hooks, system = []) {
  const event = { system };
  for (const h of hooks.context ?? []) await h(event);
  // Detached health refreshes are intentionally nonblocking in the plugin.
  // Let their promise continuations settle before assertions on cache behavior.
  await new Promise((resolve) => setImmediate(resolve));
  return event;
}

const handoffParts = (system) =>
  system.filter(
    (p) => p && typeof p.text === "string" && p.text.startsWith("[fleet-handoff]"),
  );
const llmPauseParts = (system) =>
  system.filter(
    (p) => p && typeof p.text === "string" && p.text.startsWith("[fleet-llm-pause]"),
  );

// ---------------------------------------------------------------- fetch stub
// (only the interaction test needs it — fleet-attrib's /health probe;
// fleet-handoff itself never fetches.)
let fetchImpl = async () => {
  throw new Error("fleet-handoff harness: no fetch stub set");
};
globalThis.fetch = (...a) => fetchImpl(...a);
const HEALTH_BODY = {
  status: "ok",
  loaded: true,
  loading: false,
  queue_limits: { max: null, timeout_s: 300, waiting: 0, refused: { full: 0, timeout: 0 } },
};
function stubFetch({ health = HEALTH_BODY } = {}) {
  fetchImpl = async (url) => {
    const u = String(url);
    if (u.includes("/health")) return { ok: true, status: 200, json: async () => health };
    throw new Error(`unexpected fetch: ${u}`);
  };
}

// ---------------------------------------------------------------- tests

test("plugin shape: id fleet-handoff, registers exactly one context hook", async () => {
  const { hooks } = await freshPlugin();
  const plugin = await loadPlugin(FLEET);
  assert.equal(plugin.id, "fleet");
  assert.equal(typeof plugin.setup, "function");
  assert.equal(hooks.context?.length, 1, "one context hook");
  // Observe-and-guide only: no retry/tool hooks (busy-wait/fleet-wake own
  // retry decisions; fleet-guard owns tool enforcement).
  assert.equal(hooks.retry, undefined, "no retry hook");
  assert.equal(hooks["tool:execute.before"], undefined, "no tool hook");
});

test("unknown host state (no state file, no manual hook) stays silent", async () => {
  process.env.FLEET_LLM_TIER_STATE = missingState;
  const { hooks } = await freshPlugin();
  const ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 0);
  assert.equal(llmPauseParts(ctxEvent.system).length, 0);
});

test("malformed state file degrades to silence, never throws (fail-open)", async () => {
  const { hooks } = await freshPlugin();
  writeFileSync(stateFile, "not json{{{", "utf8");
  let ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 0);
  writeFileSync(stateFile, "[1,2,3]", "utf8"); // JSON array, not an object
  ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 0);
  writeFileSync(stateFile, "null", "utf8");
  ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 0);
  // Missing event.system is initialised when a directive DOES fire.
  writeState(tier2Below());
  const bare = {};
  for (const h of hooks.context ?? []) await h(bare);
  assert.ok(Array.isArray(bare.system));
  assert.equal(handoffParts(bare.system).length, 1);
});

test("tier-2 below floor -> handoff directive (D17 + targets + measurement + honest scope)", async () => {
  const { hooks } = await freshPlugin();
  writeState(tier2Below());
  const ctxEvent = await fireContext(hooks);
  const parts = handoffParts(ctxEvent.system);
  assert.equal(parts.length, 1, "exactly one [fleet-handoff] part");
  const text = parts[0].text;
  assert.match(text, /TIER-2 LLM host \(HOSTS_LLM_BACKUP\)/);
  assert.match(text, /below the RAM floor \(raw free 1234 MB < floor 8192 MB\)/);
  assert.match(text, /machine services are stopped/);
  // Targets ride from the state file's HOSTS_WORK_HANDOFF snapshot.
  assert.match(text, /targets \(HOSTS_WORK_HANDOFF snapshot\): Pine, Pistachio/);
  // D17 preserved: Apple -> Pine priority; non-Apple -> ctr workers/Pistachio.
  assert.match(text, /Apple work stays on PINE \(priority/);
  assert.match(text, /pine-ctr \/ pistachio-ctr \/ Pistachio/);
  assert.match(text, /never drop it/);
  // Honest scope: guides dispatch, does not move work.
  assert.match(text, /no live work queue\/scheduler/);
  assert.match(text, /moving the work is your job/);
  // State-driven (no window): a second assembly carries it again, once.
  const ctxEvent2 = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent2.system).length, 1);
  // Dedupe: a pre-seeded [fleet-handoff] part suppresses a second push.
  const preseeded = await fireContext(hooks, [
    { type: "text", text: "[fleet-handoff] pre-seeded" },
  ]);
  assert.equal(handoffParts(preseeded.system).length, 1);
});

test("tier-2 below floor without handoff_targets -> directive points at the canonical source", async () => {
  const { hooks } = await freshPlugin();
  writeState(tier2Below({ handoff_targets: undefined }));
  const ctxEvent = await fireContext(hooks);
  const text = handoffParts(ctxEvent.system)[0].text;
  assert.match(text, /HOSTS_WORK_HANDOFF in dotfiles\/zsh\/env\.zsh/);
  // The list is NOT copied as data into the plugin (DRY: one source per fact).
  assert.ok(!text.includes("snapshot"));
});

test("tier-2 healthy (at/above floor) -> silent", async () => {
  const { hooks } = await freshPlugin();
  writeState(tier2Healthy());
  const ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 0);
  assert.equal(llmPauseParts(ctxEvent.system).length, 0);
});

test("tier-1 below floor -> silent (tier-1 never hands off — behavior unchanged)", async () => {
  const { hooks } = await freshPlugin();
  writeState(tier2Below({ tier: 1, host: HOST_ID }));
  const ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 0);
});

test("tier-1 in_use + saturated Basalt queue -> unresolved routing directive only", async () => {
  const { hooks } = await freshPlugin();
  stubFetch({ health: { ...HEALTH_BODY, queue_limits: { waiting: 2, refused: { full: 1, timeout: 0 } } } });
  writeState(tier2Healthy({ tier: 1, in_use: true }));
  const ctxEvent = await fireContext(hooks);
  const parts = llmPauseParts(ctxEvent.system);
  assert.equal(parts.length, 1);
  assert.match(parts[0].text, /primary LLM host is marked in use/);
  assert.match(parts[0].text, /Basalt queue health is unknown|Basalt's live queue is saturated/);
  assert.match(parts[0].text, /No eligible secondary is established/);
  assert.match(parts[0].text, /directive-only/);
  assert.match(parts[0].text, /destination as unresolved/);
  assert.equal(handoffParts(ctxEvent.system).length, 0);
  assert.equal(ctxEvent.decision, undefined, "consumer does not dispatch or mutate a decision");
});

test("tier-1 in_use + non-saturated Basalt queue keeps host signal distinct", async () => {
  const { hooks } = await freshPlugin();
  stubFetch();
  writeState(tier2Healthy({ tier: 1, in_use: true }));
  const ctxEvent = await fireContext(hooks);
  assert.match(llmPauseParts(ctxEvent.system)[0].text, /host-side in_use signal remains active|Basalt queue health is unknown/);
  assert.doesNotMatch(llmPauseParts(ctxEvent.system)[0].text, /queue is saturated/);
});

test("tier-1 in_use + malformed Basalt queue fields remain unknown", async () => {
  const { hooks } = await freshPlugin();
  stubFetch({ health: { ...HEALTH_BODY, queue_limits: { waiting: "unknown", refused: {} } } });
  writeState(tier2Healthy({ tier: 1, in_use: true }));
  const ctxEvent = await fireContext(hooks);
  assert.match(llmPauseParts(ctxEvent.system)[0].text, /Basalt queue health is unknown/);
});

test("tier-1 below floor + in_use -> no machine handoff; primary guidance still fires", async () => {
  const { hooks } = await freshPlugin();
  stubFetch();
  writeState(tier2Below({ tier: 1, in_use: true }));
  const ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 0);
  assert.equal(llmPauseParts(ctxEvent.system).length, 1);
});

test("tier-1 without in_use -> no primary routing directive", async () => {
  const { hooks } = await freshPlugin();
  writeState(tier2Healthy({ tier: 1, in_use: false }));
  const ctxEvent = await fireContext(hooks);
  assert.equal(llmPauseParts(ctxEvent.system).length, 0);
  assert.equal(handoffParts(ctxEvent.system).length, 0);
});

test("tier-2 in_use remains a secondary in-use directive", async () => {
  const { hooks } = await freshPlugin();
  writeState(tier2Healthy({ tier: 2, in_use: true }));
  const ctxEvent = await fireContext(hooks);
  assert.match(llmPauseParts(ctxEvent.system)[0].text, /TIER-2 LLM host is IN USE/);
});

// Secondary producer state is host-local, not globally queryable by this
// plugin. A tier-2 local in_use signal must not be mistaken for primary routing eligibility.

test("WORK_HANDOFF_FORCED manual hook, no state file -> handoff directive", async () => {
  const { hooks } = await freshPlugin();
  process.env.FLEET_LLM_TIER_STATE = missingState;
  process.env.WORK_HANDOFF_FORCED = "1";
  const ctxEvent = await fireContext(hooks);
  const text = handoffParts(ctxEvent.system)[0]?.text ?? "";
  assert.match(text, /TIER-2 LLM host/);
  assert.match(text, /WORK_HANDOFF_FORCED manual hook \(no state file\)/);
  assert.match(text, /Apple work stays on PINE/);
});

test("WORK_HANDOFF_FORCED cannot force a tier-1 host (is_llm_backup_host gate mirrored)", async () => {
  const { hooks } = await freshPlugin();
  process.env.WORK_HANDOFF_FORCED = "1";
  writeState(tier2Healthy({ tier: 1 }));
  let ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 0, "tier-1 never hands off, even forced");
  // ...but on a real tier-2 host the forced hook fires (saturation reason).
  writeState(tier2Healthy()); // tier 2, at/above floor
  ctxEvent = await fireContext(hooks);
  const text = handoffParts(ctxEvent.system)[0]?.text ?? "";
  assert.match(text, /WORK_HANDOFF_FORCED manual saturation hook/);
});

test("handback on recovery: handoff -> healthy fires handback, window expires", async () => {
  const { hooks } = await freshPlugin();
  writeState(tier2Below());
  let ctxEvent = await fireContext(hooks);
  assert.match(handoffParts(ctxEvent.system)[0].text, /Do NOT allocate/);

  // Host recovers: below_floor flips false.
  writeState(tier2Healthy());
  ctxEvent = await fireContext(hooks);
  const parts = handoffParts(ctxEvent.system);
  assert.equal(parts.length, 1, "handback directive present exactly once");
  assert.match(parts[0].text, /BACK above the RAM floor \/ healthy/);
  assert.match(parts[0].text, /recovered from work handoff \(raw free 12000 MB >= floor 8192 MB\)/);
  assert.match(parts[0].text, /handed BACK to this host/);
  assert.ok(!parts[0].text.includes("Do NOT allocate"), "handoff directive gone");
  // Within the window: still present, once per assembly.
  ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 1);
  // Window expiry: silence (no recorded handoff_started_at -> no re-arm).
  const armed = Date.now();
  stubNow(armed + HANDBACK_WINDOW_MS + 60_000);
  ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 0);
});

test("restart gap: recorded handoff + healthy first read fires handback once", async () => {
  // Fresh instance = lastVerdict null (a process restart during handoff).
  const { hooks } = await freshPlugin();
  writeState(tier2Healthy({ handoff_started_at: "2026-12-23T10:00:00Z" }));
  let ctxEvent = await fireContext(hooks);
  const parts = handoffParts(ctxEvent.system);
  assert.equal(parts.length, 1, "handback fires from the recorded handoff");
  assert.match(parts[0].text, /BACK above the RAM floor/);
  // Within the window: once per assembly.
  ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 1);
  // After the window: the record does not re-arm (lastVerdict is false).
  stubNow(Date.now() + HANDBACK_WINDOW_MS + 60_000);
  ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 0);
});

test("restart gap negative: healthy first read without a record stays silent", async () => {
  const { hooks } = await freshPlugin();
  writeState(tier2Healthy());
  const ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 0);
});

test("forced hook cleared with no state file -> silent (fail-safe: no recovery evidence)", async () => {
  const { hooks } = await freshPlugin();
  process.env.FLEET_LLM_TIER_STATE = missingState;
  process.env.WORK_HANDOFF_FORCED = "1";
  let ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 1, "handoff fired while forced");
  // The orchestrator clears the hook; no state file ever existed -> the
  // verdict goes UNKNOWN. Documented gap: clearing the manual hook alone is
  // not recovery evidence — write a healthy state file for an evidence-based
  // handback.
  delete process.env.WORK_HANDOFF_FORCED;
  ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 0, "no handback without evidence");
});

test("tier-2 in use -> llm-pause directive (not routed as an LLM host)", async () => {
  const { hooks } = await freshPlugin();
  writeState(tier2Healthy({ in_use: true }));
  const ctxEvent = await fireContext(hooks);
  const parts = llmPauseParts(ctxEvent.system);
  assert.equal(parts.length, 1, "exactly one [fleet-llm-pause] part");
  const text = parts[0].text;
  assert.match(text, /TIER-2 LLM host is IN USE/);
  assert.match(text, /work is consuming VRAM \/ a game is active/);
  // The guard relationship: consumes the host-side monitor, does not implement it.
  assert.match(text, /basalt\.ps1's game\/VRAM guard/);
  assert.match(text, /consumes its signal, it does not implement it/);
  // Routing consequence: LLM-bound work goes to the primary tier / healthy hosts.
  assert.match(text, /Do NOT use this host as an LLM host while in use/);
  assert.match(text, /HOSTS_LLM_PRIMARY — Basalt \/ element-win-strata/);
  assert.match(text, /no live router\/queue/);
  // Machine work is unaffected (only LLM serving yields) — no handoff part.
  assert.equal(handoffParts(ctxEvent.system).length, 0);
});

test("in-use recovery -> routable (silence; no handback — distinct concern)", async () => {
  const { hooks } = await freshPlugin();
  writeState(tier2Healthy({ in_use: true }));
  let ctxEvent = await fireContext(hooks);
  assert.equal(llmPauseParts(ctxEvent.system).length, 1);
  // The host frees up: the directive is live exactly while in_use holds.
  writeState(tier2Healthy());
  ctxEvent = await fireContext(hooks);
  assert.equal(llmPauseParts(ctxEvent.system).length, 0, "routable again");
  // No handback fires for an in-use recovery (nothing was moved).
  assert.equal(handoffParts(ctxEvent.system).length, 0);
});

test("in use + below floor -> handoff still wins (both directives, handoff not suppressed)", async () => {
  const { hooks } = await freshPlugin();
  writeState(tier2Below({ in_use: true }));
  const ctxEvent = await fireContext(hooks);
  // Precedence: the handoff directive fires unconditionally.
  const handoff = handoffParts(ctxEvent.system);
  assert.equal(handoff.length, 1, "handoff directive present (wins)");
  assert.match(handoff[0].text, /below the RAM floor/);
  // The in-use concern is modeled alongside (own marker), not dropped.
  const llmPause = llmPauseParts(ctxEvent.system);
  assert.equal(llmPause.length, 1, "llm-pause directive rides alongside");
  assert.match(llmPause[0].text, /IN USE/);
});

test("host mismatch: state for another host stays silent; case-insensitive match works", async () => {
  const { hooks } = await freshPlugin();
  writeState(tier2Below({ host: "OtherBox" }));
  let ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 0, "wrong host: silent");
  // Case-insensitive cross-check (hand-written files may differ in case).
  writeState(tier2Below({ host: "testbox" }));
  ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 1, "case-insensitive match fires");
  // No host field: trust the local file by location.
  writeState(tier2Below({ host: undefined }));
  ctxEvent = await fireContext(hooks);
  assert.equal(handoffParts(ctxEvent.system).length, 1);
});

test("interaction: coexists with busy-wait PAUSE + fleet-attrib label, no duplication", async () => {
  const { hooks } = await freshPlugin([HANDOFF, BUSYWAIT, ATTRIB]);
  stubFetch({ health: HEALTH_BODY });
  writeState(tier2Below());
  const retryEvent = {
    sessionID: "ses_test",
    agent: "build",
    model: { providerID: "element-win-strata", id: "m" },
    error: { message: "GPU is in use by another program", type: "server_error", status: 503 },
    attempt: 2,
  };
  for (const h of hooks.retry ?? []) await h(retryEvent);
  // busy-wait owns the retry decision; fleet-handoff never touches it.
  assert.deepEqual(retryEvent.decision, { retry: true, delay: 30_000 });
  const ctxEvent = await fireContext(hooks);
  const pause = ctxEvent.system.filter(
    (p) => p && typeof p.text === "string" && p.text.includes("Defer non-urgent work"),
  );
  const attrib = ctxEvent.system.filter(
    (p) => p && typeof p.text === "string" && p.text.startsWith("[model-host]"),
  );
  assert.equal(pause.length, 1, "busy-wait PAUSE present exactly once");
  assert.equal(attrib.length, 1, "attribution label present exactly once");
  assert.equal(handoffParts(ctxEvent.system).length, 1, "handoff directive present exactly once");
  // Complementary texts, no sentence overlap in either direction.
  assert.ok(!handoffParts(ctxEvent.system)[0].text.includes("Defer non-urgent work"));
  assert.ok(!pause[0].text.includes("[fleet-handoff]"));
  assert.ok(!attrib[0].text.includes("[fleet-handoff]"));
});