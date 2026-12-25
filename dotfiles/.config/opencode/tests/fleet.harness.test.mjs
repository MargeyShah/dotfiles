// fleet harness — shape + gating only; behaviour lives in the sibling
// harnesses (one per feature, all re-pointed at fleet.js). Stubs the
// opencode plugin API (ctx.session.hook
// / ctx.tool.hook capture) and global fetch (wake-api) and WebSocket,
// loads the plugin fresh per test (data: URL import with a unique instance
// comment — HEAL-20261218-n2c: identical data: URLs are one Node module
// cache entry, which would leak module-global caches / `started`), and
// asserts the merged export + env-flag gating documented in the header.
//
// Run: node --test dotfiles/.config/opencode/tests/fleet.harness.test.mjs

import { test, after } from "node:test";
import assert from "node:assert/strict";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const PLUGIN_PATH = path.join(here, "..", "plugins", "fleet.js");

// The plugin logs by design (console.error); capture instead of printing.
const realError = console.error;
let logs = [];
console.error = (...a) => logs.push(a.map(String).join(" "));

// fetch is stubbed globally; setup() only registers hooks, so no fetch
// should fire — a throw here would surface a stray import-time call.
globalThis.fetch = async () => {
  throw new Error("fleet harness: no fetch stub set");
};

// Ctx stub capturing both domains: session hooks (context / model.request /
// retry) and tool hooks (execute.before), mirroring the sibling harnesses.
function makeCtx() {
  const hooks = {}; // hook name -> [{cb, options}]
  const ctx = {
    session: {
      hook: async (name, cb, options) => {
        (hooks[name] ??= []).push({ cb, options });
      },
    },
    tool: {
      hook: async (name, cb, options) => {
        (hooks[name] ??= []).push({ cb, options });
      },
    },
    permission: {
      hook: async (name, cb, options) => {
        (hooks[`permission:${name}`] ??= []).push({ cb, options });
      },
    },
  };
  return { ctx, hooks };
}

// HEAL-20261218-n2c: unique trailing comment per load — distinct source ->
// distinct instance -> per-test isolation.
let loadCount = 0;
async function loadPlugin() {
  const src = await readFile(PLUGIN_PATH, "utf8");
  const unique = `${src}\n// harness instance #${loadCount++}\n`;
  const mod = await import(
    `data:text/javascript;base64,${Buffer.from(unique).toString("base64")}`
  );
  return mod.default;
}

const FLAG_ENV = ["FLEET_MACHINES_PLUGIN", "FLEET_WAKE_PLUGIN", "FLEET_GUARD_PLUGIN", "FLEET_ATTRIB_PLUGIN", "FLEET_HANDOFF_PLUGIN", "FLEET_BUSY_WAIT_PLUGIN", "FLEET_DOCS_GUARD_PLUGIN", "FLEET_WORKER_PLUGIN", "WAKE_API_URL"];
// Every feature flag off (worker included), for isolated gating tests.
const ALL_OFF = Object.fromEntries(FLAG_ENV.filter((k) => k !== "WAKE_API_URL").map((k) => [k, "0"]));
const savedEnv = Object.fromEntries(FLAG_ENV.map((k) => [k, process.env[k]]));
const savedHome = process.env.HOME;
const savedWebSocket = globalThis.WebSocket;
after(async () => {
  console.error = realError;
  for (const [k, v] of Object.entries(savedEnv)) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  if (savedHome === undefined) delete process.env.HOME;
  else process.env.HOME = savedHome;
  globalThis.WebSocket = savedWebSocket;
});

// Fresh plugin instance on a stub ctx, with a recording FakeWebSocket
// installed before load (so an import-time dial would be caught too).
// Returns the constructions recorded up to setup() resolving.
async function freshPlugin({ env = {}, ctx, home } = {}) {
  logs = [];
  for (const k of FLAG_ENV) delete process.env[k];
  Object.assign(process.env, env);
  const constructions = [];
  class FakeWebSocket {
    constructor(url) {
      constructions.push(String(url));
      this.url = url;
      this.binaryType = "arraybuffer";
    }
    addEventListener() {}
    send() {}
    close() {}
  }
  const realWS = globalThis.WebSocket;
  globalThis.WebSocket = FakeWebSocket;
  try {
    const { ctx: stubCtx, hooks } = makeCtx();
    const plugin = await loadPlugin();
    await plugin.setup(ctx ?? stubCtx);
    return { plugin, hooks, constructions, ctx: ctx ?? stubCtx };
  } finally {
    globalThis.WebSocket = realWS;
  }
}

// Point os.homedir() (POSIX: $HOME) at an empty temp dir, then remove it.
async function tempHome(fn) {
  const dir = await mkdtemp(path.join(os.tmpdir(), "fleet-harness-"));
  const saved = process.env.HOME;
  process.env.HOME = dir;
  try {
    return await fn();
  } finally {
    if (saved === undefined) delete process.env.HOME;
    else process.env.HOME = saved;
    await rm(dir, { recursive: true, force: true });
  }
}

// ------------------------------------------------------------------ tests

test("plugin shape: default export id fleet + setup function", async () => {
  const { plugin } = await freshPlugin();
  assert.equal(plugin.id, "fleet");
  assert.equal(typeof plugin.setup, "function");
});

test("all flags unset: every default-on feature registers, worker not started", async () => {
  const { hooks, constructions } = await freshPlugin();
  // context: machines roster + guard + attrib + handoff + busy-wait.
  assert.equal(hooks.context?.length, 5);
  // execute.before: machines + guard + docs-guard.
  assert.equal(hooks["execute.before"]?.length, 3);
  // model.request: wake x2 providers + guard learning backstop.
  assert.equal(hooks["model.request"]?.length, 3);
  // retry: wake + attrib + busy-wait.
  assert.equal(hooks.retry?.length, 3);
  assert.equal(hooks["execute.after"]?.length, 2, "guard + docs-guard");
  assert.equal(hooks["permission:evaluate"]?.length, 1, "guard tripwire");
  assert.deepEqual(constructions, [], "worker off by default");
});

// Env with every feature off except `feature` (left unset = default ON).
function isolated(feature) {
  const env = { ...ALL_OFF };
  delete env[feature];
  return env;
}

test("FLEET_MACHINES_PLUGIN=0: no roster/tool hooks, wake still registered", async () => {
  // Isolate machines + wake (all other features off), machines off.
  const env = { ...ALL_OFF };
  delete env.FLEET_WAKE_PLUGIN; // wake on (default)
  const { hooks, constructions } = await freshPlugin({ env });
  assert.equal(hooks.context, undefined);
  assert.equal(hooks["execute.before"], undefined);
  assert.equal(hooks["model.request"]?.length, 2);
  assert.equal(hooks.retry?.length, 1);
  assert.deepEqual(constructions, []);
});

test("FLEET_WAKE_PLUGIN=0: no model.request/retry, machines still registered", async () => {
  // Isolate machines + wake (all other features off), wake off.
  const env = { ...ALL_OFF };
  delete env.FLEET_MACHINES_PLUGIN; // machines on (default)
  const { hooks } = await freshPlugin({ env });
  assert.equal(hooks["model.request"], undefined);
  assert.equal(hooks.retry, undefined);
  assert.equal(hooks.context?.length, 1);
  assert.equal(hooks["execute.before"]?.length, 1);
});

test("FLEET_GUARD_PLUGIN: default registers guard hooks, =0 registers none", async () => {
  const { hooks } = await freshPlugin({ env: isolated("FLEET_GUARD_PLUGIN") });
  assert.equal(hooks.context?.length, 1, "guard context");
  assert.equal(hooks["model.request"]?.length, 1, "guard learning backstop");
  assert.equal(hooks["execute.before"]?.length, 1);
  assert.equal(hooks["execute.after"]?.length, 1);
  assert.equal(hooks["permission:evaluate"]?.length, 1);
  const off = await freshPlugin({ env: { ...ALL_OFF, FLEET_GUARD_PLUGIN: "0" } });
  assert.deepEqual(off.hooks, {});
});

test("FLEET_ATTRIB_PLUGIN: default registers retry + context, =0 registers none", async () => {
  const { hooks } = await freshPlugin({ env: isolated("FLEET_ATTRIB_PLUGIN") });
  assert.equal(hooks.retry?.length, 1);
  assert.equal(hooks.context?.length, 1);
  const off = await freshPlugin({ env: { ...ALL_OFF, FLEET_ATTRIB_PLUGIN: "0" } });
  assert.deepEqual(off.hooks, {});
});

test("FLEET_HANDOFF_PLUGIN: default registers one context hook, =0 registers none", async () => {
  const { hooks } = await freshPlugin({ env: isolated("FLEET_HANDOFF_PLUGIN") });
  assert.equal(hooks.context?.length, 1);
  assert.equal(hooks.retry, undefined);
  assert.equal(hooks["execute.before"], undefined);
  const off = await freshPlugin({ env: { ...ALL_OFF, FLEET_HANDOFF_PLUGIN: "0" } });
  assert.deepEqual(off.hooks, {});
});

test("FLEET_BUSY_WAIT_PLUGIN: default registers retry + context, =0 registers none", async () => {
  const { hooks } = await freshPlugin({ env: isolated("FLEET_BUSY_WAIT_PLUGIN") });
  assert.equal(hooks.retry?.length, 1);
  assert.equal(hooks.context?.length, 1);
  const off = await freshPlugin({ env: { ...ALL_OFF, FLEET_BUSY_WAIT_PLUGIN: "0" } });
  assert.deepEqual(off.hooks, {});
});

test("FLEET_DOCS_GUARD_PLUGIN: default registers tool hooks, =0 registers none", async () => {
  const { hooks } = await freshPlugin({ env: isolated("FLEET_DOCS_GUARD_PLUGIN") });
  assert.equal(hooks["execute.before"]?.length, 1);
  assert.equal(hooks["execute.after"]?.length, 1);
  assert.equal(hooks.context, undefined);
  const off = await freshPlugin({ env: { ...ALL_OFF, FLEET_DOCS_GUARD_PLUGIN: "0" } });
  assert.deepEqual(off.hooks, {});
});

test("FLEET_WORKER_PLUGIN unset: setup resolves, zero WebSockets", async () => {
  const { constructions } = await freshPlugin();
  assert.deepEqual(constructions, []);
});

test("setup({}) never throws with all features enabled by default", async () => {
  const { constructions } = await freshPlugin({ ctx: {} });
  assert.deepEqual(constructions, []);
});

test("FLEET_WORKER_PLUGIN=1 + unreadable machines.json: no WebSocket, logged once", async () => {
  await tempHome(async () => {
    const { constructions } = await freshPlugin({
      env: { FLEET_WORKER_PLUGIN: "1" },
    });
    assert.deepEqual(constructions, []);
    assert.ok(logs.some((l) => l.includes("machines.json not readable")));
  });
});

// --- fleet.json (Pass 3 config seam) ---------------------------------------

async function writeFleetJson(dir, contents) {
  const cfgDir = path.join(dir, ".config", "opencode");
  await mkdir(cfgDir, { recursive: true });
  await writeFile(
    path.join(cfgDir, "fleet.json"),
    typeof contents === "string" ? contents : JSON.stringify(contents),
  );
}

async function fireRosterContext(hooks) {
  const event = { system: [] };
  for (const { cb } of hooks.context ?? []) await cb(event);
  return event;
}

function stubOkFetch(urls) {
  globalThis.fetch = async (url) => {
    urls.push(String(url));
    return { ok: true, status: 200, json: async () => ({ probe: { ok: true } }) };
  };
}

test("fleet.json aliases override hardcoded ALIASES in the roster", async () => {
  await tempHome(async () => {
    await writeFleetJson(process.env.HOME, {
      role: "client",
      wake_api_url: "http://file.example:9999",
      aliases: ["TestHost", "other"],
    });
    const env = { ...ALL_OFF };
    delete env.FLEET_MACHINES_PLUGIN; // machines only
    const urls = [];
    stubOkFetch(urls);
    try {
      const { hooks } = await freshPlugin({ env });
      const event = await fireRosterContext(hooks);
      const line = event.system.find((p) => p?.text?.startsWith("[fleet-machines]"))?.text ?? "";
      assert.match(line, /TestHost=online/);
      assert.match(line, /other=online/);
      assert.doesNotMatch(line, /element-windows|cashew|Pine|element=/);
      assert.ok(urls.length > 0 && urls.every((u) => u.startsWith("http://file.example:9999/")),
        `expected fleet.json wake_api_url, got ${JSON.stringify(urls)}`);
    } finally {
      globalThis.fetch = async () => { throw new Error("fleet harness: no fetch stub set"); };
    }
  });
});

test("env WAKE_API_URL beats fleet.json wake_api_url", async () => {
  await tempHome(async () => {
    await writeFleetJson(process.env.HOME, {
      wake_api_url: "http://file.example:9999",
      aliases: ["TestHost"],
    });
    const env = { ...ALL_OFF, WAKE_API_URL: "http://env.example:1234" };
    delete env.FLEET_MACHINES_PLUGIN; // machines only
    const urls = [];
    stubOkFetch(urls);
    try {
      const { hooks } = await freshPlugin({ env });
      await fireRosterContext(hooks);
      assert.ok(urls.length > 0 && urls.every((u) => u.startsWith("http://env.example:1234/")),
        `expected env WAKE_API_URL, got ${JSON.stringify(urls)}`);
    } finally {
      globalThis.fetch = async () => { throw new Error("fleet harness: no fetch stub set"); };
    }
  });
});

test("malformed fleet.json: defaults, no throw", async () => {
  await tempHome(async () => {
    await writeFleetJson(process.env.HOME, "{not json");
    const urls = [];
    stubOkFetch(urls);
    try {
      const { hooks } = await freshPlugin();
      assert.equal(hooks.context?.length, 5, "default-on features still register");
      const event = await fireRosterContext(hooks);
      const line = event.system.find((p) => p?.text?.startsWith("[fleet-machines]"))?.text ?? "";
      assert.match(line, /element-windows=online/);
      assert.match(line, /Pine=online/);
      assert.ok(urls.every((u) => u.startsWith("http://192.168.0.2:8086/")),
        `expected default wake-api, got ${JSON.stringify(urls)}`);
    } finally {
      globalThis.fetch = async () => { throw new Error("fleet harness: no fetch stub set"); };
    }
  });
});
