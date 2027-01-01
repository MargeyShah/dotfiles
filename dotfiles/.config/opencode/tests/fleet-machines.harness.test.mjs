// fleet-machines harness — stubs the opencode plugin API (ctx.session.hook
// / ctx.tool.hook capture) and global fetch (wake-api), loads the plugin
// fresh per test (data: URL import with a unique instance comment —
// HEAL-20261218-n2c: identical data: URLs are one Node module-cache entry,
// which would leak the module-global roster/up caches across tests), and
// asserts the roster injection + wake-on-dispatch behaviour documented in
// the plugin header.
//
// Run: node --test dotfiles/.config/opencode/tests/fleet-machines.harness.test.mjs
// (or from this dir: node --test)
//
// Structure mirrors fleet-wake.harness.test.mjs (stub ctx, stub fetch,
// per-shape scenarios).

import { test, after } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const PLUGIN_PATH = path.join(here, "..", "plugins", "fleet.js");

const DEFAULT_BASE = "http://192.168.0.2:8086"; // Pistachio wake-api
// PROJECT_DIR_RULE suffix appended by renderRoster() (fleet.js); pinned here
// so the roster tests assert the project-dir rule, not just alias states.
const ROSTER_SUFFIX =
  " — project-dir: run machines (shell) work in the calling session's project dir — " +
  "~/projects/<Owner>/<repo> on Linux/mac fleet hosts, ~/Apps/<repo> on Windows hosts " +
  "(no owner dirs) — creating it if missing; never bare ~ (homedir).";
// PROJECT_DIR_RULE itself (the `[fleet-machines] <rule>` directive text).
const PROJECT_DIR_TEXT = ROSTER_SUFFIX.slice(3);
const statusUrl = (alias) => `${DEFAULT_BASE}/status/${alias}`;
const wakeUrl = (alias) => `${DEFAULT_BASE}/wake/${alias}`;

// The plugin logs by design (console.error); capture instead of printing so
// harness output stays assertions-only.
const realError = console.error;
let logs = [];
console.error = (...a) => logs.push(a.map(String).join(" "));

// fetch is swapped per scenario; wakeBase() is read at call time, so
// reassigning the impl variable is enough.
let fetchImpl = async () => {
  throw new Error("fleet-machines harness: no fetch stub set");
};
globalThis.fetch = (...a) => fetchImpl(...a);

// Record every request, delegate the answer to handler(url, opts).
function stubFetch(handler) {
  const calls = [];
  fetchImpl = async (url, opts = {}) => {
    const entry = { url: String(url), method: opts.method ?? "GET" };
    calls.push(entry);
    return handler(entry.url, opts);
  };
  return calls;
}

const statusResponse = (alias, ok) => ({
  ok: true,
  status: 200,
  json: async () => ({ alias, probe: { type: "tcp", ok } }),
});
const wakeResponse = (alias) => ({
  ok: true,
  status: 200,
  json: async () => ({ status: "up", alias }),
});

// Ctx stub capturing both domains: session hooks (context) and tool hooks
// (execute.before), mirroring fleet-wake's makeCtx plus ctx.tool.
function makeCtx() {
  const hooks = {}; // hook name -> [{cb, options}]
  // sessionID -> session directory, read by ctx.session.get (the plugin's
  // resolveSessionDirectory source for the bare-alias project-dir rewrite).
  const sessionDirs = {};
  const ctx = {
    session: {
      hook: async (name, cb, options) => {
        (hooks[name] ??= []).push({ cb, options });
      },
      get: async ({ sessionID } = {}) => {
        const directory = sessionDirs[sessionID];
        return directory ? { data: { directory } } : { data: {} };
      },
    },
    tool: {
      hook: async (name, cb, options) => {
        (hooks[name] ??= []).push({ cb, options });
      },
    },
  };
  return { ctx, hooks, sessionDirs };
}

// HEAL-20261218-n2c: a unique trailing comment per load — an identical data:
// URL is Node's module cache (one shared instance), which would share the
// module-global caches across tests. Distinct source -> distinct instance
// -> per-test isolation.
let loadCount = 0;
async function loadPlugin() {
  const src = await readFile(PLUGIN_PATH, "utf8");
  const unique = `${src}\n// harness instance #${loadCount++}\n`;
  const mod = await import(
    `data:text/javascript;base64,${Buffer.from(unique).toString("base64")}`
  );
  return mod.default;
}

// Fresh plugin instance (module state is per-import) on a stub ctx.
async function freshPlugin() {
  logs = [];
  // Only machines on: every other feature off (worker stays off unless tested).
  for (const k of ['FLEET_WAKE_PLUGIN', 'FLEET_GUARD_PLUGIN', 'FLEET_ATTRIB_PLUGIN', 'FLEET_HANDOFF_PLUGIN', 'FLEET_BUSY_WAIT_PLUGIN', 'FLEET_DOCS_GUARD_PLUGIN', 'FLEET_WORKER_PLUGIN']) process.env[k] = "0";
  delete process.env.FLEET_MACHINES_PLUGIN;
  const { ctx, hooks, sessionDirs } = makeCtx();
  const plugin = await loadPlugin();
  await plugin.setup(ctx);
  return { ctx, hooks, plugin, sessionDirs };
}

async function fireContext(hooks, event = { system: [] }) {
  for (const { cb } of hooks.context ?? []) await cb(event);
  return event;
}

async function fireBefore(hooks, event) {
  for (const { cb } of hooks["execute.before"] ?? []) await cb(event);
}

const savedWakeApiUrl = process.env.WAKE_API_URL;
const savedDisable = process.env.FLEET_MACHINES_PLUGIN;
after(() => {
  console.error = realError;
  if (savedWakeApiUrl === undefined) delete process.env.WAKE_API_URL;
  else process.env.WAKE_API_URL = savedWakeApiUrl;
  if (savedDisable === undefined) delete process.env.FLEET_MACHINES_PLUGIN;
  else process.env.FLEET_MACHINES_PLUGIN = savedDisable;
});

// ---------------------------------------------------------------- tests

test("plugin shape: id fleet-machines; context + execute.before registered", async () => {
  const { hooks, plugin } = await freshPlugin();
  assert.equal(plugin.id, "fleet");
  assert.equal(hooks.context?.length, 1);
  assert.equal(hooks["execute.before"]?.length, 1);
});

test("disable env: FLEET_MACHINES_PLUGIN=0 registers nothing", async () => {
  process.env.FLEET_MACHINES_PLUGIN = "0";
  for (const k of ['FLEET_WAKE_PLUGIN', 'FLEET_GUARD_PLUGIN', 'FLEET_ATTRIB_PLUGIN', 'FLEET_HANDOFF_PLUGIN', 'FLEET_BUSY_WAIT_PLUGIN', 'FLEET_DOCS_GUARD_PLUGIN', 'FLEET_WORKER_PLUGIN']) process.env[k] = "0";
  process.env.FLEET_MACHINES_PLUGIN = "0";
  try {
    logs = [];
    const { ctx, hooks } = makeCtx();
    const plugin = await loadPlugin();
    await plugin.setup(ctx);
    assert.equal(plugin.id, "fleet");
    assert.deepEqual(hooks, {});
  } finally {
    delete process.env.FLEET_MACHINES_PLUGIN;
  }
});

test("context: roster line with correct states (online/asleep/?)", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubFetch((url) => {
    if (url === statusUrl("cashew")) return statusResponse("cashew", true);
    if (url === statusUrl("Pine")) return statusResponse("Pine", false);
    throw new Error(`probe failed: ${url}`);
  });
  const event = await fireContext(hooks);
  assert.equal(calls.length, 4, "probes every alias");
  assert.deepEqual(event.system, [
    {
      type: "text",
      // Registry order, verbatim case: Pine stays capitalised.
      text: `[fleet-machines] element-windows=? cashew=online Pine=asleep element=?${ROSTER_SUFFIX}`,
    },
  ]);
});

test("context: deduped on second call and roster cache (45s) skips re-probe", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubFetch((url) => {
    if (url === statusUrl("cashew")) return statusResponse("cashew", true);
    throw new Error(`probe failed: ${url}`);
  });
  const event = await fireContext(hooks);
  assert.equal(event.system.length, 1);
  const callsAfterFirst = calls.length;
  // Same system array, second assembly within the cache window.
  await fireContext(hooks, event);
  assert.equal(event.system.length, 1, "no duplicate roster line");
  assert.equal(calls.length, callsAfterFirst, "cached roster: no re-probe");
});

test("context: all probes throw -> injects nothing", async () => {
  const { hooks } = await freshPlugin();
  stubFetch(() => {
    throw new Error("wake-api unreachable");
  });
  const event = await fireContext(hooks);
  assert.deepEqual(event.system, []);
});

test("tool: asleep alias wakes once; second call in up-cache window fetches nothing", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubFetch((url, opts) => {
    if (url === statusUrl("cashew")) return statusResponse("cashew", false);
    if (url === wakeUrl("cashew") && opts.method === "POST") return wakeResponse("cashew");
    throw new Error(`unexpected: ${opts.method} ${url}`);
  });
  const event = {
    tool: "shell",
    sessionID: "ses_test",
    input: { workdir: "cashew:/work/project" },
  };
  await fireBefore(hooks, event);
  assert.deepEqual(
    calls.map((c) => `${c.method} ${c.url}`),
    [`GET ${statusUrl("cashew")}`, `POST ${wakeUrl("cashew")}`],
  );
  await fireBefore(hooks, event);
  assert.equal(calls.length, 2, "60s up-cache: no new status/wake fetch");
});

test("tool: online alias -> status probe only, no wake POST", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubFetch((url) => {
    if (url === statusUrl("cashew")) return statusResponse("cashew", true);
    throw new Error(`unexpected: ${url}`);
  });
  await fireBefore(hooks, {
    tool: "shell",
    sessionID: "ses_test",
    input: { command: "ls cashew:/work/project" },
  });
  assert.deepEqual(calls.map((c) => `${c.method} ${c.url}`), [
    `GET ${statusUrl("cashew")}`,
  ]);
});

test("tool: non-machine input -> zero fetches", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubFetch(() => {
    throw new Error("should not fetch");
  });
  await fireBefore(hooks, {
    tool: "shell",
    sessionID: "ses_test",
    input: { command: "ls /tmp", path: "/tmp/foo" },
  });
  assert.equal(calls.length, 0);
});

test("tool: lowercased pine matches Pine; element: does not match element-windows", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubFetch((url, opts) => {
    if (url === statusUrl("Pine")) return statusResponse("Pine", false);
    if (url === wakeUrl("Pine") && opts.method === "POST") return wakeResponse("Pine");
    if (url === statusUrl("element")) return statusResponse("element", false);
    if (url === wakeUrl("element") && opts.method === "POST") return wakeResponse("element");
    throw new Error(`unexpected: ${opts.method} ${url}`);
  });
  await fireBefore(hooks, {
    tool: "shell",
    sessionID: "ses_test",
    input: { command: "cat pine:/etc/hosts && ls element:/work" },
  });
  assert.deepEqual(
    calls.map((c) => `${c.method} ${c.url}`),
    [
      `GET ${statusUrl("Pine")}`,
      `POST ${wakeUrl("Pine")}`,
      `GET ${statusUrl("element")}`,
      `POST ${wakeUrl("element")}`,
    ],
    "canonical aliases, longest-first: no element-windows fetches",
  );
});

test("fail-open: fetch always throws -> context and tool hooks resolve", async () => {
  const { hooks } = await freshPlugin();
  stubFetch(() => {
    throw new Error("boom");
  });
  await assert.doesNotThrow(async () => fireContext(hooks));
  await assert.doesNotThrow(async () =>
    fireBefore(hooks, {
      tool: "shell",
      sessionID: "ses_test",
      input: { command: "ls cashew:/work" },
    }),
  );
});

test("tool: wake POST 504 -> no up-cache entry; next call re-probes and re-wakes", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubFetch((url, opts) => {
    if (url === statusUrl("cashew")) return statusResponse("cashew", false);
    if (url === wakeUrl("cashew") && opts.method === "POST")
      return {
        ok: false,
        status: 504,
        json: async () => ({ status: "timeout", alias: "cashew" }),
      };
    throw new Error(`unexpected: ${opts.method} ${url}`);
  });
  const event = {
    tool: "shell",
    sessionID: "ses_test",
    input: { workdir: "cashew:/work/project" },
  };
  await fireBefore(hooks, event);
  await fireBefore(hooks, event);
  assert.deepEqual(
    calls.map((c) => `${c.method} ${c.url}`),
    [
      `GET ${statusUrl("cashew")}`,
      `POST ${wakeUrl("cashew")}`,
      `GET ${statusUrl("cashew")}`,
      `POST ${wakeUrl("cashew")}`,
    ],
    "non-ok wake sets no up-cache entry, so the second dispatch probes and wakes again",
  );
});

test("tool: wake fetch throws -> hook resolves fail-open, no throw", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubFetch((url, opts) => {
    if (url === statusUrl("cashew")) return statusResponse("cashew", false);
    if (url === wakeUrl("cashew") && opts.method === "POST")
      throw new Error("wake timeout");
    throw new Error(`unexpected: ${opts.method} ${url}`);
  });
  // try/await, not assert.doesNotThrow: that returns undefined, not the
  // async fn's promise, so awaiting it would race the fetches.
  let threw = false;
  try {
    await fireBefore(hooks, {
      tool: "shell",
      sessionID: "ses_test",
      input: { workdir: "cashew:/work/project" },
    });
  } catch {
    threw = true;
  }
  assert.equal(threw, false, "fail-open: hook resolves despite wake fetch throwing");
  assert.deepEqual(calls.map((c) => `${c.method} ${c.url}`), [
    `GET ${statusUrl("cashew")}`,
    `POST ${wakeUrl("cashew")}`,
  ]);
});

test("tool: concurrent execute.before for same asleep alias -> exactly one POST /wake", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubFetch((url, opts) => {
    if (url === statusUrl("cashew")) return statusResponse("cashew", false);
    if (url === wakeUrl("cashew") && opts.method === "POST")
      return wakeResponse("cashew");
    throw new Error(`unexpected: ${opts.method} ${url}`);
  });
  const event = {
    tool: "shell",
    sessionID: "ses_test",
    input: { workdir: "cashew:/work/project" },
  };
  // Truly concurrent (not sequential): both hooks probe before either wakes.
  await Promise.all([fireBefore(hooks, event), fireBefore(hooks, event)]);
  assert.equal(
    calls.filter((c) => c.method === "POST").length,
    1,
    "single-flight: the second call joins the in-flight wake",
  );
  assert.equal(calls.filter((c) => c.method === "GET").length, 2);
  assert.equal(calls.length, 3);
});

test("tool: filePath-shaped input (cashew:/tmp/x) -> wake attempted", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubFetch((url, opts) => {
    if (url === statusUrl("cashew")) return statusResponse("cashew", false);
    if (url === wakeUrl("cashew") && opts.method === "POST")
      return wakeResponse("cashew");
    throw new Error(`unexpected: ${opts.method} ${url}`);
  });
  await fireBefore(hooks, {
    tool: "shell",
    sessionID: "ses_test",
    input: { filePath: "cashew:/tmp/x" },
  });
  assert.deepEqual(calls.map((c) => `${c.method} ${c.url}`), [
    `GET ${statusUrl("cashew")}`,
    `POST ${wakeUrl("cashew")}`,
  ]);
});

test("tool: element-windows:/... wakes only element-windows, not element", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubFetch((url, opts) => {
    if (url === statusUrl("element-windows"))
      return statusResponse("element-windows", false);
    if (url === wakeUrl("element-windows") && opts.method === "POST")
      return wakeResponse("element-windows");
    throw new Error(`unexpected: ${opts.method} ${url}`);
  });
  await fireBefore(hooks, {
    tool: "shell",
    sessionID: "ses_test",
    input: { command: "ls element-windows:/work" },
  });
  assert.deepEqual(calls.map((c) => `${c.method} ${c.url}`), [
    `GET ${statusUrl("element-windows")}`,
    `POST ${wakeUrl("element-windows")}`,
  ]);
});

test("tool: 'pine:' without trailing slash -> zero fetches", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubFetch(() => {
    throw new Error("should not fetch");
  });
  await fireBefore(hooks, {
    tool: "shell",
    sessionID: "ses_test",
    input: { command: "ls pine:" },
  });
  assert.equal(calls.length, 0, "machine-path pattern requires :/");
});

test("tool: custom WAKE_API_URL with trailing slash -> requests use that base, no double slash", async () => {
  const customBase = "http://10.9.9.9:9000";
  const previous = process.env.WAKE_API_URL;
  process.env.WAKE_API_URL = `${customBase}/`;
  try {
    const { hooks } = await freshPlugin();
    const calls = stubFetch((url, opts) => {
      if (url === `${customBase}/status/cashew`)
        return statusResponse("cashew", false);
      if (url === `${customBase}/wake/cashew` && opts.method === "POST")
        return wakeResponse("cashew");
      throw new Error(`unexpected: ${opts.method} ${url}`);
    });
    await fireBefore(hooks, {
      tool: "shell",
      sessionID: "ses_test",
      input: { workdir: "cashew:/work/project" },
    });
    assert.deepEqual(calls.map((c) => `${c.method} ${c.url}`), [
      `GET ${customBase}/status/cashew`,
      `POST ${customBase}/wake/cashew`,
    ]);
    assert.ok(
      calls.every((c) => !c.url.includes("//status") && !c.url.includes("//wake")),
      "trailing slash stripped: no double slash after the base",
    );
  } finally {
    if (previous === undefined) delete process.env.WAKE_API_URL;
    else process.env.WAKE_API_URL = previous;
  }
});

test("tool: circular input object -> resolves without throwing (JSON.stringify fallback guarded)", async () => {
  const { hooks } = await freshPlugin();
  const calls = stubFetch((url, opts) => {
    if (url === statusUrl("cashew")) return statusResponse("cashew", false);
    if (url === wakeUrl("cashew") && opts.method === "POST")
      return wakeResponse("cashew");
    throw new Error(`unexpected: ${opts.method} ${url}`);
  });
  const input = { command: "ls cashew:/work" };
  input.self = input; // JSON.stringify(input) would throw; named field still collected
  let threw = false;
  try {
    await fireBefore(hooks, { tool: "shell", sessionID: "ses_test", input });
  } catch {
    threw = true;
  }
  assert.equal(threw, false, "circular input resolves without throwing");
  assert.deepEqual(calls.map((c) => `${c.method} ${c.url}`), [
    `GET ${statusUrl("cashew")}`,
    `POST ${wakeUrl("cashew")}`,
  ]);
});

test("context: status res.ok=false -> renders down for every alias", async () => {
  const { hooks } = await freshPlugin();
  stubFetch(() => ({
    ok: false,
    status: 503,
    json: async () => ({}),
  }));
  const event = await fireContext(hooks);
  assert.deepEqual(event.system, [
    {
      type: "text",
      text: `[fleet-machines] element-windows=down cashew=down Pine=down element=down${ROSTER_SUFFIX}`,
    },
  ]);
});

test("context: res.json() throws -> '?' for that alias, others still render", async () => {
  const { hooks } = await freshPlugin();
  stubFetch((url) => {
    if (url === statusUrl("cashew"))
      return {
        ok: true,
        status: 200,
        json: async () => {
          throw new Error("malformed body");
        },
      };
    if (url === statusUrl("element-windows"))
      return statusResponse("element-windows", true);
    if (url === statusUrl("Pine")) return statusResponse("Pine", false);
    if (url === statusUrl("element")) return statusResponse("element", true);
    throw new Error(`unexpected: ${url}`);
  });
  const event = await fireContext(hooks);
  assert.deepEqual(event.system, [
    {
      type: "text",
      text: `[fleet-machines] element-windows=online cashew=? Pine=asleep element=online${ROSTER_SUFFIX}`,
    },
  ]);
});

// ---------------------------------------------------------------- project-dir
// Bare-alias shell workdir -> the calling session's project dir, rewritten on
// event.input.workdir before wake matching; explicit path parts untouched.

test("project-dir: bare 'pine:' + project session dir -> pine:~/projects/<Owner>/<repo>, then wakes", async () => {
  const { hooks, sessionDirs } = await freshPlugin();
  sessionDirs["ses_test"] = "/home/margey/projects/Acme/widgets";
  const calls = stubFetch((url) => {
    if (url === statusUrl("Pine")) return statusResponse("Pine", true);
    throw new Error(`unexpected: ${url}`);
  });
  const event = {
    tool: "shell",
    sessionID: "ses_test",
    input: { workdir: "pine:", command: "pwd" },
  };
  await fireBefore(hooks, event);
  assert.equal(event.input.workdir, "pine:~/projects/Acme/widgets");
  assert.deepEqual(
    calls.map((c) => `${c.method} ${c.url}`),
    [`GET ${statusUrl("Pine")}`],
    "rewritten alias:~/... workdir still wake-dispatches",
  );
  assert.equal(event.system, undefined, "no directive when rewritten");
});

test("project-dir: bare 'cashew-ctr:' + Windows-shaped session dir -> cashew-ctr:~/Apps/<repo>", async () => {
  const { hooks, sessionDirs } = await freshPlugin();
  sessionDirs["ses_test"] = "C:\\Users\\margey\\Apps\\widgets";
  const calls = stubFetch(() => {
    throw new Error("should not fetch: cashew-ctr is not a wake-api alias");
  });
  const event = {
    tool: "shell",
    sessionID: "ses_test",
    input: { workdir: "cashew-ctr:", command: "pwd" },
  };
  await fireBefore(hooks, event);
  assert.equal(event.input.workdir, "cashew-ctr:~/Apps/widgets");
  assert.equal(calls.length, 0);
});

test("project-dir: non-project session dir -> workdir untouched + directive line", async () => {
  const { hooks, sessionDirs } = await freshPlugin();
  sessionDirs["ses_test"] = "/home/margey/random/work";
  stubFetch(() => {
    throw new Error("should not fetch");
  });
  const event = {
    tool: "shell",
    sessionID: "ses_test",
    input: { workdir: "pine:", command: "pwd" },
  };
  await fireBefore(hooks, event);
  assert.equal(event.input.workdir, "pine:", "non-project session dir: untouched");
  assert.deepEqual(event.system, [
    {
      type: "text",
      text: `[fleet-machines] ${PROJECT_DIR_TEXT}`,
    },
  ]);
});

test("project-dir: unavailable session dir (session.get empty) -> workdir untouched + directive", async () => {
  const { hooks } = await freshPlugin();
  // No sessionDirs entry: ctx.session.get returns { data: {} }.
  stubFetch(() => {
    throw new Error("should not fetch");
  });
  const event = {
    tool: "shell",
    sessionID: "ses_test",
    input: { workdir: "cashew:", command: "pwd" },
  };
  await fireBefore(hooks, event);
  assert.equal(event.input.workdir, "cashew:");
  assert.equal(event.system?.length, 1);
  assert.match(event.system[0].text, /~/);
});

test("project-dir: workdir with a path part is never rewritten", async () => {
  const { hooks, sessionDirs } = await freshPlugin();
  sessionDirs["ses_test"] = "/home/margey/projects/Acme/widgets";
  const calls = stubFetch((url) => {
    if (url === statusUrl("Pine")) return statusResponse("Pine", true);
    throw new Error(`unexpected: ${url}`);
  });
  const event = {
    tool: "shell",
    sessionID: "ses_test",
    input: { workdir: "pine:~/projects/Other/repo", command: "pwd" },
  };
  await fireBefore(hooks, event);
  assert.equal(event.input.workdir, "pine:~/projects/Other/repo");
  assert.equal(event.system, undefined, "explicit path part: no directive");
  assert.deepEqual(calls.map((c) => c.url), [statusUrl("Pine")]);
});

test("project-dir: bare alias on a non-shell tool is left alone", async () => {
  const { hooks, sessionDirs } = await freshPlugin();
  sessionDirs["ses_test"] = "/home/margey/projects/Acme/widgets";
  stubFetch(() => {
    throw new Error("should not fetch");
  });
  const event = {
    tool: "read",
    sessionID: "ses_test",
    input: { workdir: "pine:", path: "pine:~/x" },
  };
  await fireBefore(hooks, event);
  assert.equal(event.input.workdir, "pine:", "only shell calls get the rewrite");
});
