// fleet-wake harness — stubs the opencode plugin API (ctx.session.hook
// capture, including the {providerID} scoping option) and global fetch
// (wake-api), loads the plugin fresh per test (data: URL import with a
// unique instance comment — HEAL-20261218-n2c: identical data: URLs are one
// Node module-cache entry, which would leak the module-global up-cache /
// single-flight state across tests), and asserts the wake-before-dispatch +
// retry-rescue behaviour documented in the plugin header.
//
// Run: node --test dotfiles/.config/opencode/tests/fleet-wake.harness.test.mjs
// (or from this dir: node --test)
//
// Structure mirrors fleet-attrib.harness.test.mjs (stub ctx, stub fetch,
// per-shape scenarios, counted pass/fail).

import { test, after } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const FLEETWAKE = path.join(here, "..", "plugins", "fleet.js");

const PROVIDER = "element-win-strata";
const ALIAS = "element-windows";
const ALT_PROVIDER = "cashew-strata";
const ALT_ALIAS = "cashew";
const DEFAULT_BASE = "http://192.168.0.2:8086"; // Pistachio wake-api
const WAKE_URL = `${DEFAULT_BASE}/wake/${ALIAS}`;
const ALT_WAKE_URL = `${DEFAULT_BASE}/wake/${ALT_ALIAS}`;

// The plugin logs by design (console.error); capture instead of printing so
// harness output stays assertions-only — and so the "honest logged false"
// paths are assertable.
const realError = console.error;
let logs = [];
console.error = (...a) => logs.push(a.map(String).join(" "));

// fetch is swapped per scenario; wakeBase() is read at call time, so
// reassigning the impl variable is enough.
let fetchImpl = async () => {
  throw new Error("fleet-wake harness: no fetch stub set");
};
globalThis.fetch = (...a) => fetchImpl(...a);

// wake-api stub: records every request, answers per scenario.
function stubWakeApi({
  status = 200,
  body = { status: "up" },
  throws = null,
  jsonThrows = false,
} = {}) {
  const calls = [];
  fetchImpl = async (url, opts = {}) => {
    calls.push({ url: String(url), method: opts.method });
    if (throws) throw throws;
    return {
      ok: status >= 200 && status < 300,
      status,
      json: async () => {
        if (jsonThrows) throw new Error("not json");
        return body;
      },
    };
  };
  return calls;
}

// Gate stub: fetch never resolves until release() — proves the retry
// decision is set synchronously and that single-flight joins work.
function stubGatedWake() {
  const calls = [];
  let release;
  const gate = new Promise((r) => (release = r));
  fetchImpl = async (url, opts = {}) => {
    calls.push({ url: String(url), method: opts.method });
    await gate;
    return { ok: true, status: 200, json: async () => ({ status: "up" }) };
  };
  return { calls, release: () => release() };
}

// Ctx stub capturing registration order AND options (fleet-wake scopes
// model.request and leaves retry unscoped on purpose).
function makeCtx() {
  const hooks = {}; // hook name -> [{cb, options}]
  const ctx = {
    session: {
      hook: async (name, cb, options) => {
        (hooks[name] ??= []).push({ cb, options });
      },
    },
  };
  return { ctx, hooks };
}

// HEAL-20261218-n2c: a unique trailing comment per load — an identical data:
// URL is Node's module cache (one shared instance), which would share the
// module-global upSince/inflight maps across tests. Distinct source ->
// distinct instance -> per-test isolation.
let loadCount = 0;
async function loadPlugin() {
  const src = await readFile(FLEETWAKE, "utf8");
  const unique = `${src}\n// harness instance #${loadCount++}\n`;
  const mod = await import(
    `data:text/javascript;base64,${Buffer.from(unique).toString("base64")}`
  );
  return mod.default;
}

// Fresh plugin instance (module state is per-import) on a stub ctx.
async function freshPlugin() {
  logs = [];
  // Only wake on: every other feature off.
  for (const k of ['FLEET_MACHINES_PLUGIN', 'FLEET_GUARD_PLUGIN', 'FLEET_ATTRIB_PLUGIN', 'FLEET_HANDOFF_PLUGIN', 'FLEET_BUSY_WAIT_PLUGIN', 'FLEET_DOCS_GUARD_PLUGIN', 'FLEET_WORKER_PLUGIN']) process.env[k] = "0";
  delete process.env.FLEET_WAKE_PLUGIN;
  const { ctx, hooks } = makeCtx();
  const plugin = await loadPlugin();
  await plugin.setup(ctx);
  return { ctx, hooks, plugin };
}

const retryEvent = (
  error,
  { model = { providerID: PROVIDER, id: "m" }, attempt = 2 } = {},
) => ({
  sessionID: "ses_test",
  agent: "build",
  model,
  error,
  attempt,
});

function fireRetry(hooks, event) {
  for (const { cb } of hooks.retry ?? []) cb(event);
  return event;
}

// Scope-aware, mirroring the runtime {providerID} filter: a hook with no
// options (or a matching providerID) fires; a hook scoped to another
// provider does not. The default keeps existing call sites on the
// element-win-strata path.
async function fireModelRequest(hooks, providerID = PROVIDER) {
  for (const { cb, options } of hooks["model.request"] ?? []) {
    if (!options || options.providerID === providerID) await cb({});
  }
}

// Let the retry hook's unawaited wake .then() land.
const flush = () => new Promise((r) => setImmediate(r));

const savedWakeApiUrl = process.env.WAKE_API_URL;
after(() => {
  console.error = realError;
  if (savedWakeApiUrl === undefined) delete process.env.WAKE_API_URL;
  else process.env.WAKE_API_URL = savedWakeApiUrl;
});

// ---------------------------------------------------------------- tests

test("plugin shape: id fleet-wake; model.request provider-scoped, retry unscoped", async () => {
  const { hooks, plugin } = await freshPlugin();
  assert.equal(plugin.id, "fleet");
  assert.ok(
    hooks["model.request"]?.length === 2,
    "one model.request hook per mapped LLM host",
  );
  assert.deepEqual(
    new Set(hooks["model.request"].map((h) => h.options?.providerID)),
    new Set([PROVIDER, ALT_PROVIDER]),
    "each model.request hook is scoped to exactly one mapped LLM host",
  );
  assert.ok(hooks.retry?.length === 1, "retry hook registered");
  assert.equal(
    hooks.retry[0].options,
    undefined,
    "retry is UNSCOPED on purpose (event.model can be absent on connection failures)",
  );
});

test("model.request wakes the alias via the default wake-api before dispatch", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubWakeApi();
  await fireModelRequest(hooks);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, WAKE_URL);
  assert.equal(calls[0].method, "POST");
});

test("model.request on the cashew-strata scope wakes ONLY the cashew alias", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubWakeApi();
  await fireModelRequest(hooks, ALT_PROVIDER);
  assert.equal(calls.length, 1, "exactly one wake — element-windows NOT woken");
  assert.equal(calls[0].url, ALT_WAKE_URL);
  assert.equal(calls[0].method, "POST");
});

test("scoping isolation: element-win then cashew dispatch wake each alias once", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubWakeApi();
  await fireModelRequest(hooks); // default scope: element-win-strata
  await fireModelRequest(hooks, ALT_PROVIDER);
  assert.equal(calls.length, 2);
  assert.equal(calls[0].url, WAKE_URL);
  assert.equal(calls[1].url, ALT_WAKE_URL);
});

test("WAKE_API_URL override is honoured — read at call time, after load", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubWakeApi();
  process.env.WAKE_API_URL = "http://wake.test:9000";
  try {
    await fireModelRequest(hooks);
  } finally {
    delete process.env.WAKE_API_URL;
  }
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, "http://wake.test:9000/wake/element-windows");
});

test("WAKE_API_URL trailing slashes are stripped", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubWakeApi();
  process.env.WAKE_API_URL = "http://wake.test:9000///";
  try {
    await fireModelRequest(hooks);
  } finally {
    delete process.env.WAKE_API_URL;
  }
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, "http://wake.test:9000/wake/element-windows");
});

test("60s up-cache: a second dispatch within the TTL skips the round-trip", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubWakeApi();
  await fireModelRequest(hooks);
  await fireModelRequest(hooks);
  assert.equal(calls.length, 1, "second model.request hit the up-cache");
});

test("up-cache is per alias: a cached element-win hit does not cache cashew", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubWakeApi();
  await fireModelRequest(hooks); // element-win confirmed up -> up-cache entry
  await fireModelRequest(hooks); // cached -> no call
  assert.equal(calls.length, 1, "second element-win dispatch hit the up-cache");
  await fireModelRequest(hooks, ALT_PROVIDER); // different alias -> still wakes
  assert.equal(calls.length, 2);
  assert.equal(calls[1].url, ALT_WAKE_URL);
});

test("single-flight: concurrent dispatches share one in-flight wake", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubWakeApi();
  await Promise.all([
    fireModelRequest(hooks),
    fireModelRequest(hooks),
    fireModelRequest(hooks),
  ]);
  assert.equal(calls.length, 1);
});

test("wake-api unreachable: honest logged false, never throws into the session", async () => {
  const { hooks } = await freshPlugin();
  stubWakeApi({ throws: new Error("fetch failed: ECONNREFUSED") });
  await fireModelRequest(hooks); // must not throw
  assert.ok(
    logs.some(
      (l) => l.includes("unreachable") && l.includes("proceeding without a confirmed wake"),
    ),
    `logged honest false, got: ${JSON.stringify(logs)}`,
  );
});

test("wake-api 504 timeout: false + logged, no throw", async () => {
  const { hooks } = await freshPlugin();
  stubWakeApi({ status: 504, body: { status: "timeout" } });
  await fireModelRequest(hooks);
  assert.ok(logs.some((l) => l.includes("HTTP 504")));
  assert.ok(logs.some((l) => l.includes("proceeding without a confirmed wake")));
});

test("wake-api 404 unknown alias: false + logged, no throw", async () => {
  const { hooks } = await freshPlugin();
  stubWakeApi({ status: 404, body: { status: "unknown alias" } });
  await fireModelRequest(hooks);
  assert.ok(logs.some((l) => l.includes("HTTP 404")));
  assert.ok(logs.some((l) => l.includes("proceeding without a confirmed wake")));
});

test("non-JSON body is fine — the status code is the contract", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubWakeApi({ jsonThrows: true });
  await fireModelRequest(hooks); // ok:true counts as up even with a broken body
  await fireModelRequest(hooks); // up-cache set -> no second call
  assert.equal(calls.length, 1);
});

test("retry rescue: HOST_DOWN on the provider -> retry decision (15s) + wake fired", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubWakeApi();
  const event = fireRetry(
    hooks,
    retryEvent({ message: "fetch failed: ECONNREFUSED", type: "" }),
  );
  assert.deepEqual(event.decision, { retry: true, delay: 15_000 });
  assert.equal(calls.length, 1, "wake fired for the next attempt");
  assert.equal(calls[0].url, WAKE_URL);
});

test("retry rescue covers cashew-strata — wake fired at the cashew alias", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubWakeApi();
  const event = fireRetry(
    hooks,
    retryEvent(
      { message: "fetch failed: EHOSTUNREACH", type: "" },
      { model: { providerID: ALT_PROVIDER, id: "m" } },
    ),
  );
  assert.deepEqual(event.decision, { retry: true, delay: 15_000 });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, ALT_WAKE_URL);
});

test("retry rescue: model absent on connection failure — error.providerID carries the match", async () => {
  const { hooks } = await freshPlugin();
  stubWakeApi();
  const event = fireRetry(
    hooks,
    retryEvent(
      { message: "ECONNREFUSED", type: "", providerID: PROVIDER },
      { model: null },
    ),
  );
  assert.deepEqual(event.decision, { retry: true, delay: 15_000 });
});

test("retry: other providers untouched — no scope creep (model wins over error)", async () => {
  const { hooks } = await freshPlugin();
  stubWakeApi();
  const event = fireRetry(
    hooks,
    retryEvent(
      { message: "fetch failed", type: "", providerID: PROVIDER },
      { model: { providerID: "anthropic", id: "m" } },
    ),
  );
  assert.equal(event.decision, undefined, "model.providerID match gates every action");
});

test("retry: unmapped provider (no PROVIDER_ALIASES entry) stays untouched", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubWakeApi();
  const event = fireRetry(
    hooks,
    retryEvent(
      { message: "ECONNREFUSED", type: "", providerID: "anthropic" },
      { model: null }, // error.providerID fallback carries an unmapped id
    ),
  );
  assert.equal(event.decision, undefined, "no map entry -> no action, no wake");
  assert.equal(calls.length, 0);
});

test("retry: non-HOST_DOWN errors on the provider are untouched", async () => {
  const { hooks } = await freshPlugin();
  stubWakeApi();
  const event = fireRetry(
    hooks,
    retryEvent({ message: "429 rate limit", type: "rate_limit_error" }),
  );
  assert.equal(event.decision, undefined);
});

test("retry: every HOST_DOWN shape matches (basalt-busy-wait parity)", async () => {
  const { hooks } = await freshPlugin();
  stubWakeApi();
  const shapes = [
    "ECONNREFUSED",
    "ETIMEDOUT",
    "EHOSTUNREACH",
    "EHOSTDOWN",
    "ENETUNREACH",
    "fetch failed",
    "socket hang up",
    "other side closed",
    "terminated",
  ];
  for (const shape of shapes) {
    const event = fireRetry(
      hooks,
      retryEvent({ message: `boom: ${shape}`, type: "" }),
    );
    assert.deepEqual(event.decision, { retry: true, delay: 15_000 }, shape);
  }
  // The type is matched too (msg = message + type).
  const viaType = fireRetry(
    hooks,
    retryEvent({ message: "", type: "ECONNREFUSED" }),
  );
  assert.deepEqual(viaType.decision, { retry: true, delay: 15_000 });
});

test("retry cap: attempt 6 (the last retry) still grants", async () => {
  const { hooks } = await freshPlugin();
  stubWakeApi();
  const event = fireRetry(
    hooks,
    retryEvent({ message: "ETIMEDOUT" }, { attempt: 6 }),
  );
  assert.deepEqual(event.decision, { retry: true, delay: 15_000 });
});

test("retry cap: attempt 7 surfaces the error instead of looping", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubWakeApi();
  const event = fireRetry(
    hooks,
    retryEvent({ message: "EHOSTDOWN" }, { attempt: 7 }),
  );
  assert.deepEqual(event.decision, { retry: false });
  assert.equal(calls.length, 0, "no wake past the cap");
  assert.ok(logs.some((l) => l.includes("surfacing the error")));
});

test("retry: missing attempt defaults to 0 — rescued, cap not exceeded", async () => {
  const { hooks } = await freshPlugin();
  stubWakeApi();
  const event = {
    sessionID: "s",
    agent: "build",
    model: { providerID: PROVIDER },
    error: { message: "socket hang up" },
  };
  fireRetry(hooks, event);
  assert.deepEqual(event.decision, { retry: true, delay: 15_000 });
});

test("retry: wake not confirmed — retry stands anyway, honest log", async () => {
  const { hooks } = await freshPlugin();
  stubWakeApi({ throws: new Error("wake-api down") });
  const event = fireRetry(hooks, retryEvent({ message: "fetch failed" }));
  assert.deepEqual(event.decision, { retry: true, delay: 15_000 });
  await flush(); // the unawaited wake's .then() lands
  assert.ok(
    logs.some((l) => l.includes("did not confirm up")),
    `got: ${JSON.stringify(logs)}`,
  );
});

test("retry decision is set synchronously — the wake need not have finished", async () => {
  const { hooks } = await freshPlugin();
  const { calls, release } = stubGatedWake();
  const event = fireRetry(hooks, retryEvent({ message: "terminated" }));
  assert.deepEqual(event.decision, { retry: true, delay: 15_000 });
  assert.equal(calls.length, 1);
  release();
  await flush();
});

test("the next attempt's model.request joins the retry's in-flight wake", async () => {
  const { hooks } = await freshPlugin();
  const { calls, release } = stubGatedWake();
  fireRetry(hooks, retryEvent({ message: "fetch failed" })); // wake in flight
  const mr = fireModelRequest(hooks); // joins it — no second fetch
  release();
  await mr;
  assert.equal(calls.length, 1, "single-flight collapsed both into one wake");
});

test("module state does not leak across loads (HEAL-20261218-n2c cache-bust)", async () => {
  const calls = stubWakeApi();
  const a = await freshPlugin();
  await fireModelRequest(a.hooks); // instance A confirms up -> up-cache set
  assert.equal(calls.length, 1);
  const b = await freshPlugin(); // fresh instance: fresh module state
  await fireModelRequest(b.hooks);
  assert.equal(
    calls.length,
    2,
    "instance B did not inherit instance A's up-cache",
  );
});