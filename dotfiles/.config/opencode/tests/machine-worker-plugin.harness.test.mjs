// machine-worker plugin harness — light contract test for the opt-in
// opencode adaptation in dotfiles/.config/opencode/plugins/fleet.js (worker section)
// of the headless daemon in setup/opencode/machine-worker.mjs.
//
// The reconnect / Noise / ToWorker loop itself is not unit-tested here: it
// needs a live home server (machines.json {url, home} + the peer key at
// ~/.local/state/opencode/machine/home-key, or KEY_FILE / HOME_URL /
// HOME_KEY overrides). What this pins is the plugin gating the serve
// lifecycle relies on:
//   - default export { id: "machine-worker", setup }
//   - FLEET_WORKER_PLUGIN unset (anything !== "1") -> setup resolves, nothing
//     starts (no WebSocket, no log)
//   - FLEET_WORKER_PLUGIN=1 + no readable machines.json -> setup resolves
//     without throwing or hanging, nothing starts, the missing config is
//     logged once
//   - a second setup() on the same instance is a no-op (module `started`
//     guard, set before the machines.json check)
//   - setup never reads its ctx argument ({} works) and never exits the
//     process (serve lifecycle owns stopping; zero `process.exit` in source)
//
// Loads the plugin fresh per test (data: URL import with a unique instance
// comment — HEAL-20261218-n2c: identical data: URLs are one Node module
// cache entry, which would leak the module-global `started` across tests),
// mirroring fleet-machines.harness.test.mjs. HOME is pointed at an empty
// temp dir under os.tmpdir() for the enabled cases so the real
// ~/.config/opencode/machines.json is never read, and globalThis.WebSocket
// is stubbed to record constructions. No network, so no proxy vars matter.
//
// Run: node --test dotfiles/.config/opencode/tests/machine-worker-plugin.harness.test.mjs

import { test, after } from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readFile, rm, writeFile, mkdir } from "node:fs/promises";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const PLUGIN_PATH = path.join(here, "..", "plugins", "fleet.js");

// The plugin logs by design (console.error); capture instead of printing so
// harness output stays assertions-only.
const realError = console.error;
let logs = [];
console.error = (...a) => logs.push(a.map(String).join(" "));

const ALL_FLAGS = ['FLEET_MACHINES_PLUGIN', 'FLEET_WAKE_PLUGIN', 'FLEET_GUARD_PLUGIN', 'FLEET_ATTRIB_PLUGIN', 'FLEET_HANDOFF_PLUGIN', 'FLEET_BUSY_WAIT_PLUGIN', 'FLEET_DOCS_GUARD_PLUGIN', 'FLEET_WORKER_PLUGIN'];
const savedWorkerPlugin = process.env.FLEET_WORKER_PLUGIN;
const savedHome = process.env.HOME;
const savedWebSocket = globalThis.WebSocket;
after(() => {
  console.error = realError;
  if (savedWorkerPlugin === undefined) delete process.env.FLEET_WORKER_PLUGIN;
  else process.env.FLEET_WORKER_PLUGIN = savedWorkerPlugin;
  if (savedHome === undefined) delete process.env.HOME;
  else process.env.HOME = savedHome;
  globalThis.WebSocket = savedWebSocket;
});

const tick = (ms = 50) => new Promise((r) => setTimeout(r, ms));

async function withTimeout(promise, ms, label) {
  let timer;
  try {
    return await Promise.race([
      promise,
      new Promise((_, rej) => {
        timer = setTimeout(() => rej(new Error(label)), ms);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

// HEAL-20261218-n2c: a unique trailing comment per load — an identical data:
// URL is Node's module cache (one shared instance), which would share the
// module-global `started` across tests. Distinct source -> distinct instance
// -> per-test isolation.
let loadCount = 0;
async function loadPlugin() {
  logs = [];
  const src = await readFile(PLUGIN_PATH, "utf8");
  const unique = `${src}\n// harness instance #${loadCount++}\n`;
  const mod = await import(
    `data:text/javascript;base64,${Buffer.from(unique).toString("base64")}`
  );
  return mod.default;
}

// Record every WebSocket construction (runOnce dials via `new WebSocket(url)`).
// Installed before loadPlugin() so an import-time dial would be caught too.
async function withFakeWebSocket(fn) {
  const constructions = [];
  const Real = globalThis.WebSocket;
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
  globalThis.WebSocket = FakeWebSocket;
  try {
    return await fn({ constructions });
  } finally {
    globalThis.WebSocket = Real;
  }
}

// Point os.homedir() (POSIX: $HOME) at an empty temp dir, then remove it.
async function tempHome(fn) {
  const dir = await mkdtemp(path.join(os.tmpdir(), "machine-worker-harness-"));
  const saved = process.env.HOME;
  process.env.HOME = dir;
  try {
    return await fn(dir);
  } finally {
    if (saved === undefined) delete process.env.HOME;
    else process.env.HOME = saved;
    await rm(dir, { recursive: true, force: true });
  }
}

async function withWorkerEnv(value, fn) {
  const saved = Object.fromEntries(ALL_FLAGS.map((k) => [k, process.env[k]]));
  // Only the worker is under test: every other feature off.
  for (const k of ALL_FLAGS) if (k !== "FLEET_WORKER_PLUGIN") process.env[k] = "0";
  if (value === undefined) delete process.env.FLEET_WORKER_PLUGIN;
  else process.env.FLEET_WORKER_PLUGIN = value;
  try {
    return await fn();
  } finally {
    for (const [k, v] of Object.entries(saved)) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
  }
}

// ---------------------------------------------------------------- tests

test("plugin shape: default export id machine-worker + setup function", async () => {
  const plugin = await loadPlugin();
  assert.equal(plugin.id, "fleet");
  assert.equal(typeof plugin.setup, "function");
});

test("env unset: setup resolves, nothing starts", async () => {
  await withWorkerEnv(undefined, async () => {
    await withFakeWebSocket(async ({ constructions }) => {
      const plugin = await loadPlugin();
      await plugin.setup({});
      // runLoop is fire-and-forget (void), so a short tick proves no
      // async start slipped past the synchronous early return.
      await tick();
      assert.deepEqual(constructions, []);
      assert.deepEqual(logs, []);
    });
  });
});

test("enabled + empty HOME (no machines.json): resolves within 2s, zero WebSockets, minimal {} ctx", async () => {
  await tempHome(async () => {
    await withWorkerEnv("1", async () => {
      await withFakeWebSocket(async ({ constructions }) => {
        const plugin = await loadPlugin();
        // setup never reads ctx and wraps everything in try/catch, so {}
        // is a valid argument; a hang would mean runLoop started without a
        // readable config.
        await withTimeout(plugin.setup({}), 2000, "setup hung >2000ms");
        await tick();
        assert.deepEqual(constructions, []);
        assert.ok(
          logs.some((l) => l.includes("machines.json not readable")),
          `expected a missing-config log, got: ${JSON.stringify(logs)}`,
        );
      });
    });
  });
});

test("setup retry (subprocess): no machines.json first, then file appears and second setup starts", async () => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "machine-worker-retry-"));
  try {
    await mkdir(path.join(dir, ".config/opencode"), { recursive: true });
    const script = `
      import fs from "node:fs";
      import path from "node:path";
      (async () => {
        const plugin = (await import(${JSON.stringify(PLUGIN_PATH.replace(".js", ".js"))})).default;
        await plugin.setup({});
        await new Promise((r) => setTimeout(r, 200));
        fs.writeFileSync(path.join(process.env.HOME, ".config/opencode/machines.json"),
          JSON.stringify({ home: { url: "ws://127.0.0.1:1" } }));
        await plugin.setup({});
        await new Promise((r) => setTimeout(r, 800));
        process.exit(0);
      })().catch((e) => { console.error("ERR", e); process.exit(1); });
    `;
    const { stdout, stderr } = await promisify(execFile)("node", ["--input-type=module", "-e", script], {
      env: { ...process.env, HOME: dir, FLEET_WORKER_PLUGIN: "1", FLEET_MACHINES_PLUGIN: "0", FLEET_WAKE_PLUGIN: "0", FLEET_GUARD_PLUGIN: "0", FLEET_ATTRIB_PLUGIN: "0", FLEET_HANDOFF_PLUGIN: "0", FLEET_BUSY_WAIT_PLUGIN: "0", FLEET_DOCS_GUARD_PLUGIN: "0" },
      timeout: 8000,
    });
    const out = stdout + stderr;
    assert.match(out, /machines\.json not readable/);
    assert.match(out, /link ended:/);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test("source: zero process.exit occurrences (serve lifecycle owns stopping)", async () => {
  const src = await readFile(PLUGIN_PATH, "utf8");
  assert.equal((src.match(/process\.exit/g) ?? []).length, 0);
});
