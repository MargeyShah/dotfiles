// fleet-attrib harness — stubs the opencode plugin API (ctx.session.hook
// capture) and global fetch (Basalt /health + cashew /health + wake-api),
// loads the plugins fresh per test (data: URL import — the plugins are .js
// without a package.json type field, and data: URLs are always ESM), and
// asserts the attribution directive's behaviour across every Basalt AND
// cashew failure shape.
//
// Run: node --test dotfiles/.config/opencode/tests/fleet-attrib.harness.test.mjs
// (or from this dir: node --test)
//
// Structure mirrors the fleet-wake lane harness (stub ctx, stub fetch,
// per-shape scenarios, counted pass/fail).

import { test, after } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const PLUGINS = path.join(here, "..", "plugins");
const FLEET = path.join(PLUGINS, "fleet.js");
const ATTRIB = "attrib";
const BUSYWAIT = "busy";
const FLEETWAKE = "wake";

// The plugins log by design (console.error); keep harness output to
// assertions only.
const realError = console.error;
console.error = () => {};

// ---------------------------------------------------------------- stubs

// fetch is swapped per scenario; the plugin resolves globalThis.fetch at
// call time, so reassigning the impl variable is enough.
let fetchImpl = async () => {
  throw new Error("fleet-attrib harness: no fetch stub set");
};
globalThis.fetch = (...a) => fetchImpl(...a);

const HEALTH_BODY = {
  status: "ok",
  loaded: true,
  loading: false,
  queue_limits: {
    max: null,
    timeout_s: 300.0,
    waiting: 2,
    refused: { full: 0, timeout: 1 },
  },
};

// cashew's Strata /health (open, no auth) — VERIFIED shape: live probe
// 2026-12-23 + Strata source terminal/serve/server.py /health handler.
// NOTE: no queue_limits / loading — Strata's open /health exposes only
// status/max_context/model/family/images/api_key/image_generation/loaded/
// service; the queue counters live behind the Bearer key, which the
// observe-only plugin never seeks. Enrichment asserts on what IS public.
const STRATA_HEALTH_BODY = {
  status: "ok",
  max_context: 262144,
  model: "qwen4-35b-a3b-balanced",
  family: "qwen4",
  images: true,
  api_key: true,
  image_generation: false,
  loaded: true,
  service: "strata",
};

// Route: /wake/... answers up (fleet-wake), /health answers per scenario.
function stubFetch({ health = null, wake = true } = {}) {
  fetchImpl = async (url) => {
    const u = String(url);
    if (u.includes("/wake/")) {
      if (!wake) throw new Error("wake-api unreachable");
      return { ok: true, status: 200, json: async () => ({ status: "up" }) };
    }
    if (u.includes("/health")) {
      if (health instanceof Error) throw health;
      if (health === null) throw new Error("fetch failed"); // default down
      return { ok: true, status: 200, json: async () => health };
    }
    throw new Error(`unexpected fetch: ${u}`);
  };
}

function makeCtx() {
  const hooks = {};
  const ctx = {
    session: {
      hook: async (name, cb) => {
        (hooks[name] ??= []).push(cb);
      },
    },
  };
  return { ctx, hooks };
}

// A unique trailing comment per load: identical data: URLs hit Node's
// module cache (one shared instance), which would leak module state
// (attribUntil / healthCache) across tests. Distinct source -> distinct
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

// Fresh plugin instance (module state is per-import) registered on a stub
// ctx. All features now live in one fleet.js: `files` selects which feature
// flags are on (others =0), and a single setup() registers exactly those.
const ALL_FLAGS = ['FLEET_MACHINES_PLUGIN', 'FLEET_WAKE_PLUGIN', 'FLEET_GUARD_PLUGIN', 'FLEET_ATTRIB_PLUGIN', 'FLEET_HANDOFF_PLUGIN', 'FLEET_BUSY_WAIT_PLUGIN', 'FLEET_DOCS_GUARD_PLUGIN', 'FLEET_WORKER_PLUGIN'];
const FILE_FLAGS = { attrib: "FLEET_ATTRIB_PLUGIN", busy: "FLEET_BUSY_WAIT_PLUGIN", wake: "FLEET_WAKE_PLUGIN" };
async function freshPlugin(files = [ATTRIB]) {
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

const retryEvent = (error, model = { providerID: "element-win-strata", id: "m" }) => ({
  sessionID: "ses_test",
  agent: "build",
  model,
  error,
  attempt: 2,
});

async function fireRetry(hooks, event) {
  for (const h of hooks.retry ?? []) await h(event);
  return event;
}

async function fireContext(hooks, system = []) {
  const event = { system };
  for (const h of hooks.context ?? []) await h(event);
  return event;
}

const attribParts = (system) =>
  system.filter(
    (p) => p && typeof p.text === "string" && p.text.startsWith("[model-host]"),
  );

// Trigger an attributed failure and return the directive text (fails the
// test if nothing was injected).
async function triggerAndGetDirective(error, opts = {}) {
  const { hooks } = await freshPlugin(opts.files);
  stubFetch(opts.fetchOpts ?? {});
  const event = await fireRetry(hooks, retryEvent(error, opts.model));
  const ctxEvent = await fireContext(hooks);
  const parts = attribParts(ctxEvent.system);
  assert.equal(parts.length, 1, `expected exactly one [model-host] part`);
  return { directive: parts[0].text, event, ctxEvent };
}

// ---------------------------------------------------------------- tests

test("plugin shape: id fleet-attrib, registers retry + context hooks", async () => {
  const { hooks } = await freshPlugin();
  assert.equal((await loadPlugin(FLEET)).id, "fleet");
  assert.ok(hooks.retry?.length === 1, "retry hook registered");
  assert.ok(hooks.context?.length === 1, "context hook registered");
});

test("429 rate_limit_error (element-win-strata) triggers once", async () => {
  const { directive } = await triggerAndGetDirective({
    message: "Too many requests in the queue",
    type: "rate_limit_error",
    status: 429,
  });
  assert.match(directive, /\[model-host\] element-win-strata \(Basalt @ element-windows, 192\.168\.0\.222\) failed with HTTP 429 \(rate_limit_error\)\./);
  assert.match(directive, /This is a MODEL-HOST condition — do NOT debug or restart anything on this machine\./);
  assert.match(directive, /Precheck: GET http:\/\/192\.168\.0\.222:16394\/health \(no auth\): loaded\/loading, queue_limits\.waiting, refused\.full, refused\.timeout\./);
});

test("503 overloaded_error triggers", async () => {
  const { directive } = await triggerAndGetDirective({
    message: "queue wait timed out",
    type: "overloaded_error",
    status: 503,
  });
  assert.match(directive, /failed with HTTP 503 \(overloaded_error\)/);
});

test("500 EngineError text (CUDA/device-wait) triggers", async () => {
  const { directive } = await triggerAndGetDirective({
    message: "EngineError: CUDA device-side assert triggered while waiting",
    type: "",
    status: 500,
  });
  assert.match(directive, /failed with HTTP 500/);
});

test("5xx range (502) triggers on element-win provider", async () => {
  const { directive } = await triggerAndGetDirective({
    message: "bad gateway",
    type: "",
    status: 502,
  });
  assert.match(directive, /failed with HTTP 502/);
});

test("GpuBusy text WITHOUT provider info still triggers (Basalt-unique)", async () => {
  const { directive } = await triggerAndGetDirective(
    { message: "GpuBusy: free VRAM 120 MiB < min_free_vram_mib 4096", type: "" },
    { model: undefined },
  );
  assert.match(directive, /failed with GpuBusy/);
});

test("'GPU is in use by another program' text triggers", async () => {
  const { directive } = await triggerAndGetDirective(
    { message: "GPU is in use by another program", type: "" },
    { model: undefined },
  );
  assert.match(directive, /failed with GPU is in use/);
});

test("queue_timeout text triggers", async () => {
  const { directive } = await triggerAndGetDirective(
    { message: "queue_timeout: waited 300s for a slot", type: "" },
    { model: undefined },
  );
  assert.match(directive, /failed with queue_timeout/);
});

test("EngineDied text triggers", async () => {
  const { directive } = await triggerAndGetDirective(
    { message: "EngineDied: engine ended mid-request", type: "" },
    { model: undefined },
  );
  assert.match(directive, /failed with EngineDied/);
});

test("EngineStartError text triggers", async () => {
  const { directive } = await triggerAndGetDirective(
    { message: "EngineStartError: ended before READY — cuda init failed", type: "" },
    { model: undefined },
  );
  assert.match(directive, /failed with EngineStartError/);
});

test("WakeBlocked text triggers", async () => {
  const { directive } = await triggerAndGetDirective(
    { message: "WakeBlocked: GPU guard refused to start the engine", type: "" },
    { model: undefined },
  );
  assert.match(directive, /failed with WakeBlocked/);
});

test("coded context_overflow|context_no_room|context_kv_room each trigger", async () => {
  for (const code of ["context_overflow", "context_no_room", "context_kv_room"]) {
    const { directive } = await triggerAndGetDirective(
      { message: `ERR ${code}: no room for the prompt`, type: "" },
      { model: undefined },
    );
    assert.match(directive, new RegExp(`failed with ${code}`), code);
  }
});

test("KvRoomRefused (HTTP 400 shape) triggers — status + token both labelled", async () => {
  const { directive } = await triggerAndGetDirective(
    { message: "KvRoomRefused: KV cache has no room", type: "", status: 400 },
    { model: undefined },
  );
  assert.match(directive, /failed with HTTP 400 \(KvRoomRefused\)/);
});

test("connection-refused class on element-win provider triggers + wake line", async () => {
  const { directive } = await triggerAndGetDirective({
    message: "fetch failed: ECONNREFUSED 192.168.0.222:16394",
    type: "",
  });
  assert.match(directive, /failed with fetch failed/);
  assert.match(directive, /wake element-windows/);
  assert.match(directive, /the host may be asleep/);
});

test("HOST_DOWN text WITHOUT element-win provider stays silent", async () => {
  const { hooks } = await freshPlugin();
  stubFetch({});
  await fireRetry(hooks, retryEvent(
    { message: "fetch failed", type: "" },
    { providerID: "anthropic", id: "m" },
  ));
  const ctxEvent = await fireContext(hooks);
  assert.equal(attribParts(ctxEvent.system).length, 0);
});

test("NON-Basalt provider 429 rate_limit_exceeded stays silent", async () => {
  const { hooks } = await freshPlugin();
  stubFetch({});
  await fireRetry(hooks, retryEvent(
    { message: "Rate limit reached", type: "rate_limit_exceeded", status: 429 },
    { providerID: "anthropic", id: "claude" },
  ));
  const ctxEvent = await fireContext(hooks);
  assert.equal(attribParts(ctxEvent.system).length, 0);
});

test("NON-Basalt provider server_error text stays silent (provider-gated)", async () => {
  const { hooks } = await freshPlugin();
  stubFetch({});
  await fireRetry(hooks, retryEvent(
    { message: "server_error", type: "server_error", status: 500 },
    { providerID: "openai", id: "gpt" },
  ));
  const ctxEvent = await fireContext(hooks);
  assert.equal(attribParts(ctxEvent.system).length, 0);
});

test("Basalt 200 success stays silent (no failure observed)", async () => {
  const { hooks } = await freshPlugin();
  let healthCalls = 0;
  fetchImpl = async (url) => {
    if (String(url).includes("/health")) {
      healthCalls += 1;
      return { ok: true, status: 200, json: async () => HEALTH_BODY };
    }
    throw new Error(`unexpected fetch: ${url}`);
  };
  // A healthy turn: no retry error event at all, then a context assembly.
  const ctxEvent = await fireContext(hooks);
  assert.equal(attribParts(ctxEvent.system).length, 0);
  // Unattributed context: no health probe needed either.
  assert.equal(healthCalls, 0);
});

test("enrichment: health 200 fields embedded in the directive", async () => {
  const { directive } = await triggerAndGetDirective(
    { message: "GpuBusy", type: "", status: 503 },
    { fetchOpts: { health: HEALTH_BODY } },
  );
  assert.match(directive, /loaded=true/);
  assert.match(directive, /loading=false/);
  assert.match(directive, /waiting=2/);
  assert.match(directive, /refused\.full=0/);
  assert.match(directive, /refused\.timeout=1/);
  assert.doesNotMatch(directive, /health precheck failed/);
});

test("health fetch failure -> honest tail, no enrichment fields", async () => {
  const { directive } = await triggerAndGetDirective(
    { message: "GpuBusy", type: "", status: 503 },
    { fetchOpts: { health: new Error("ECONNREFUSED") } },
  );
  assert.match(directive, /\(health precheck failed: ECONNREFUSED\)/);
  assert.doesNotMatch(directive, /waiting=/);
  assert.doesNotMatch(directive, /loaded=/);
});

test("health non-200 -> honest tail with the status", async () => {
  const { hooks } = await freshPlugin();
  fetchImpl = async (url) => {
    if (String(url).includes("/health"))
      return { ok: false, status: 503, json: async () => ({}) };
    throw new Error(`unexpected fetch: ${url}`);
  };
  await fireRetry(hooks, retryEvent({ message: "GpuBusy", type: "" }));
  const ctxEvent = await fireContext(hooks);
  const parts = attribParts(ctxEvent.system);
  assert.equal(parts.length, 1);
  assert.match(parts[0].text, /\(health precheck failed: HTTP 503\)/);
});

test("health JSON garbage -> honest tail (json() throw)", async () => {
  const { hooks } = await freshPlugin();
  fetchImpl = async (url) => {
    if (String(url).includes("/health"))
      return { ok: true, status: 200, json: async () => { throw new Error("not json"); } };
    throw new Error(`unexpected fetch: ${url}`);
  };
  await fireRetry(hooks, retryEvent({ message: "GpuBusy", type: "" }));
  const ctxEvent = await fireContext(hooks);
  const parts = attribParts(ctxEvent.system);
  assert.equal(parts.length, 1);
  assert.match(parts[0].text, /\(health precheck failed: not json\)/);
});

test("dedupe: one [model-host] part per context assembly; pre-seeded part suppresses push", async () => {
  const { hooks } = await freshPlugin();
  stubFetch({ health: HEALTH_BODY });
  await fireRetry(hooks, retryEvent({ message: "GpuBusy", type: "", status: 503 }));
  // Two separate context assemblies in the window: each gets exactly one.
  const a = await fireContext(hooks);
  const b = await fireContext(hooks);
  assert.equal(attribParts(a.system).length, 1);
  assert.equal(attribParts(b.system).length, 1);
  // A part already carrying the marker (different text) suppresses a push.
  const seeded = [{ type: "text", text: "[model-host] pre-existing label" }];
  const c = await fireContext(hooks, seeded);
  assert.equal(attribParts(c.system).length, 1);
  assert.equal(c.system[0].text, "[model-host] pre-existing label");
});

test("attribution window expires -> silence", async () => {
  const { hooks } = await freshPlugin();
  stubFetch({ health: HEALTH_BODY });
  const realNow = Date.now;
  try {
    await fireRetry(hooks, retryEvent({ message: "GpuBusy", type: "", status: 503 }));
    // Jump past the 10-minute window.
    Date.now = () => realNow() + 11 * 60 * 1000;
    const ctxEvent = await fireContext(hooks);
    assert.equal(attribParts(ctxEvent.system).length, 0);
  } finally {
    Date.now = realNow;
  }
});

test("fleet-attrib NEVER sets event.decision (busy-wait/fleet-wake own it)", async () => {
  const { hooks } = await freshPlugin();
  stubFetch({});
  const event = retryEvent({ message: "GpuBusy", type: "", status: 503 });
  await fireRetry(hooks, event);
  assert.equal(event.decision, undefined);
  // Same for a connection-class event.
  const event2 = retryEvent({ message: "fetch failed", type: "" });
  await fireRetry(hooks, event2);
  assert.equal(event2.decision, undefined);
});

test("interaction: busy-wait PAUSE + fleet-attrib label coexist, no duplication", async () => {
  const { hooks } = await freshPlugin([BUSYWAIT, ATTRIB]);
  stubFetch({ health: HEALTH_BODY });
  const event = retryEvent({
    message: "GPU is in use by another program",
    type: "server_error",
    status: 503,
  });
  await fireRetry(hooks, event);
  // busy-wait owns the retry decision; fleet-attrib leaves it untouched.
  assert.deepEqual(event.decision, { retry: true, delay: 30_000 });
  const ctxEvent = await fireContext(hooks);
  const pause = ctxEvent.system.filter(
    (p) => p && typeof p.text === "string" && p.text.includes("Defer non-urgent work"),
  );
  const attrib = attribParts(ctxEvent.system);
  assert.equal(pause.length, 1, "busy-wait PAUSE present exactly once");
  assert.equal(attrib.length, 1, "attribution label present exactly once");
  // Complementary texts, no sentence overlap in either direction.
  assert.ok(!attrib[0].text.includes("Defer non-urgent work"));
  assert.ok(!pause[0].text.includes("[model-host]"));
  assert.ok(!attrib[0].text.includes(pause[0].text));
  assert.ok(!pause[0].text.includes(attrib[0].text));
  // A second assembly does not stack either text.
  const ctxEvent2 = await fireContext(hooks);
  assert.equal(
    ctxEvent2.system.filter((p) => p.text === pause[0].text).length, 1,
  );
  assert.equal(attribParts(ctxEvent2.system).length, 1);
});

test("interaction: fleet-wake coexists — HOST_DOWN decision stays fleet-wake's", async () => {
  const { hooks } = await freshPlugin([FLEETWAKE, ATTRIB]);
  stubFetch({ health: HEALTH_BODY, wake: true });
  const event = retryEvent(
    { message: "fetch failed: ECONNREFUSED", type: "" },
    { providerID: "element-win-strata", id: "m" },
  );
  await fireRetry(hooks, event);
  // fleet-wake granted the retry (cap 6, attempt 2); fleet-attrib labelled.
  assert.deepEqual(event.decision, { retry: true, delay: 15_000 });
  const ctxEvent = await fireContext(hooks);
  const parts = attribParts(ctxEvent.system);
  assert.equal(parts.length, 1);
  assert.match(parts[0].text, /wake element-windows/);
});

test("fail-open: missing event.system is initialised; malformed events never throw", async () => {
  const { hooks } = await freshPlugin();
  stubFetch({ health: HEALTH_BODY });
  // Malformed retry events: no throw, no attribution.
  await fireRetry(hooks, { sessionID: "s", error: null });
  await fireRetry(hooks, {});
  await fireRetry(hooks, { error: { message: null, type: undefined, status: "NaN-ish" } });
  // Trigger properly, then assemble a context with system missing.
  await fireRetry(hooks, retryEvent({ message: "GpuBusy", type: "", status: 503 }));
  const event = { system: undefined };
  for (const h of hooks.context ?? []) await h(event);
  assert.ok(Array.isArray(event.system));
  assert.equal(attribParts(event.system).length, 1);
  // Null/odd parts in system do not break the dedupe check.
  const odd = await fireContext(hooks, [null, { type: "text" }, "string-part"]);
  assert.equal(attribParts(odd.system).length, 1); // the pre-seeded one
});

test("health fetch is single-flight + cached (one probe per burst)", async () => {
  const { hooks } = await freshPlugin();
  let healthCalls = 0;
  fetchImpl = async (url) => {
    if (String(url).includes("/health")) {
      healthCalls += 1;
      return { ok: true, status: 200, json: async () => HEALTH_BODY };
    }
    throw new Error(`unexpected fetch: ${url}`);
  };
  await fireRetry(hooks, retryEvent({ message: "GpuBusy", type: "", status: 503 }));
  // Concurrent context assemblies share one probe (single-flight + 5s cache).
  await Promise.all([fireContext(hooks), fireContext(hooks), fireContext(hooks)]);
  assert.equal(healthCalls, 1);
});

// ---------------------------------------------------------------- cashew
// (the SECOND model host — cashew-strata / Strata on cashew, 8081)

test("cashew-strata 503 server_error triggers + Strata directive shape", async () => {
  const { directive } = await triggerAndGetDirective(
    {
      message: "this instance is draining; retry against the next instance",
      type: "server_error",
      status: 503,
    },
    {
      model: { providerID: "cashew-strata", id: "m" },
      fetchOpts: { health: STRATA_HEALTH_BODY },
    },
  );
  assert.match(directive, /\[model-host\] cashew-strata \(Strata @ cashew, 192\.168\.0\.166\) failed with HTTP 503 \(server_error\)\./);
  assert.match(directive, /This is a MODEL-HOST condition — do NOT debug or restart anything on this machine\./);
  // Per-provider health URL (cashew's own endpoint, port 8081 — Steam owns 8080 there).
  assert.match(directive, /Precheck: GET http:\/\/192\.168\.0\.166:8081\/health \(no auth\): status, loaded, model\./);
  // A cashew event never claims Basalt.
  assert.doesNotMatch(directive, /Basalt|element-win|192\.168\.0\.222/);
});

test("cashew-strata 429 rate_limit_error (Strata queue/admission shape) triggers", async () => {
  // Strata source (terminal/serve/server.py): QueueWaitExpired -> 429
  // rate_limit_error (code queue_wait_timeout); admission_full ->
  // rate_limit_error. Same generic type as Basalt — provider-gated to a
  // mapped model host, no Strata-only strings invented.
  const { directive } = await triggerAndGetDirective(
    {
      message: "the inference queue wait deadline expired; retry later",
      type: "rate_limit_error",
      status: 429,
    },
    {
      model: { providerID: "cashew-strata", id: "m" },
      fetchOpts: { health: STRATA_HEALTH_BODY },
    },
  );
  assert.match(directive, /cashew-strata \(Strata @ cashew, 192\.168\.0\.166\) failed with HTTP 429 \(rate_limit_error\)\./);
});

test("cashew enrichment: status/loaded/model from the open /health; no invented queue fields", async () => {
  const { directive } = await triggerAndGetDirective(
    { message: "the engine is not running", type: "server_error", status: 503 },
    {
      model: { providerID: "cashew-strata", id: "m" },
      fetchOpts: { health: STRATA_HEALTH_BODY },
    },
  );
  assert.match(directive, /Live health: status=ok, loaded=true, model=qwen4-35b-a3b-balanced\./);
  // Strata's open /health exposes NO queue state (source-verified) — the
  // directive must not invent loading/waiting/refused numbers.
  assert.doesNotMatch(directive, /waiting=|refused\.|loading=/);
  assert.doesNotMatch(directive, /health precheck failed/);
});

test("cashew connection-refused triggers + wake cashew line", async () => {
  const { directive } = await triggerAndGetDirective(
    { message: "fetch failed: ECONNREFUSED 192.168.0.166:8081", type: "" },
    { model: { providerID: "cashew-strata", id: "m" } },
  );
  assert.match(directive, /failed with fetch failed/);
  assert.match(directive, /wake cashew/);
  assert.match(directive, /the host may be asleep/);
  assert.doesNotMatch(directive, /wake element-windows/);
});

test("provider-gating: Basalt-specific strings on cashew events are NOT claimed as Basalt", async () => {
  // (a) GpuBusy text + 503 on a cashew event: attributed via the GENERIC
  // 503 signal (Strata source: GpuBusy/EngineStarting -> 503 server_error),
  // but the directive makes no Basalt-vocabulary claim (no GpuBusy token).
  const { hooks } = await freshPlugin();
  stubFetch({ health: STRATA_HEALTH_BODY });
  await fireRetry(hooks, retryEvent(
    { message: "GpuBusy: free VRAM 120 MiB < min_free_vram_mib 4096", type: "server_error", status: 503 },
    { providerID: "cashew-strata", id: "m" },
  ));
  const ctxEvent = await fireContext(hooks);
  const parts = attribParts(ctxEvent.system);
  assert.equal(parts.length, 1);
  assert.match(parts[0].text, /cashew-strata \(Strata @ cashew/);
  assert.doesNotMatch(parts[0].text, /Basalt|element-win|GpuBusy|192\.168\.0\.222/);

  // (b) Basalt-unique text ALONE (no status/type) on a cashew event: stays
  // silent — neither a Basalt claim nor a speculative cashew claim.
  const fresh = await freshPlugin();
  stubFetch({});
  await fireRetry(fresh.hooks, retryEvent(
    { message: "GpuBusy: free VRAM 120 MiB < min_free_vram_mib 4096", type: "" },
    { providerID: "cashew-strata", id: "m" },
  ));
  const silent = await fireContext(fresh.hooks);
  assert.equal(attribParts(silent.system).length, 0);
});

test("per-provider health URLs: Basalt failure probes 16394, cashew failure probes 8081", async () => {
  const { hooks } = await freshPlugin();
  const probed = [];
  fetchImpl = async (url) => {
    const u = String(url);
    probed.push(u);
    if (u.includes("16394"))
      return { ok: true, status: 200, json: async () => HEALTH_BODY };
    if (u.includes("8081"))
      return { ok: true, status: 200, json: async () => STRATA_HEALTH_BODY };
    throw new Error(`unexpected fetch: ${u}`);
  };
  // Basalt failure -> ITS OWN URL probed, Basalt shape parsed.
  await fireRetry(hooks, retryEvent({ message: "GpuBusy", type: "", status: 503 }));
  const basaltCtx = await fireContext(hooks);
  assert.deepEqual(probed, ["http://192.168.0.222:16394/health"]);
  assert.match(basaltCtx.system[0].text, /waiting=2/);
  // Then a cashew failure: the label tracks the most recently attributed
  // failure (names cashew), the probe goes to CASHEW's URL — not one
  // hardcoded URL for both hosts — and the per-URL cache does not cross
  // hosts (Strata shape parsed, not Basalt's).
  await fireRetry(hooks, retryEvent(
    { message: "the engine is not running", type: "server_error", status: 503 },
    { providerID: "cashew-strata", id: "m" },
  ));
  const cashewCtx = await fireContext(hooks);
  assert.deepEqual(probed, [
    "http://192.168.0.222:16394/health",
    "http://192.168.0.166:8081/health",
  ]);
  assert.match(cashewCtx.system[0].text, /\[model-host\] cashew-strata \(Strata @ cashew/);
  assert.match(cashewCtx.system[0].text, /model=qwen4-35b-a3b-balanced/);
});

after(() => {
  console.error = realError;
});