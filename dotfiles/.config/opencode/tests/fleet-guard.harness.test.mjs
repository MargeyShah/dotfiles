// fleet-guard harness — stubs the v2 plugin API (ctx.session.hook /
// ctx.session.get / ctx.tool.hook / ctx.permission.hook capture), loads
// fleet.js (guard section) fresh per test (data: URL import — the plugins are .js
// without a package.json type field, and data: URLs are always ESM), and
// asserts the deny/allow/tripwire/reminder behaviour.
//
// Run: node --test dotfiles/.config/opencode/tests/fleet-guard.harness.test.mjs
// (or from this dir: node --test)
//
// Structure mirrors fleet-attrib.harness.test.mjs (stub ctx, per-shape
// scenarios, fresh instance per test, counted pass/fail).

import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { readFile, writeFile, mkdir, mkdtemp, rm } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";
import os from "node:os";

const here = path.dirname(fileURLToPath(import.meta.url));
const GUARD = path.join(here, "..", "plugins", "fleet.js");
const DEMO_DIR = path.join(os.homedir(), "projects/demo-org/demo-app");

// The plugin logs by design (console.error); keep harness output to
// assertions only.
const realError = console.error;
console.error = () => {};

// ---------------------------------------------------------------- fixtures
let tmpRoot;
let driftLog;

before(async () => {
  tmpRoot = await mkdtemp(path.join(os.tmpdir(), "fleet-guard-harness-"));
  driftLog = path.join(tmpRoot, "drift.jsonl");
  // The plugin resolves the drift log at call time; the env override keeps
  // tripwires out of the real ~/.local/state tree.
  process.env.FLEET_GUARD_DRIFT_LOG = driftLog;
});

after(async () => {
  console.error = realError;
  delete process.env.FLEET_GUARD_DRIFT_LOG;
  if (tmpRoot) await rm(tmpRoot, { recursive: true, force: true });
});

// ---------------------------------------------------------------- stubs
// opts: { directory } — what ctx.session.get reports for every session;
//       { getThrows } — make ctx.session.get reject (fail-open probe).
function makeCtx(opts = {}) {
  const hooks = { session: {}, tool: {}, permission: {} };
  const ctx = {
    location: { directory: "/repo" },
    session: {
      hook: async (name, cb) => {
        (hooks.session[name] ??= []).push(cb);
      },
      get: opts.noGet
        ? undefined
        : async () => {
            if (opts.getThrows) throw new Error("session.get unavailable");
            return {
              data: {
                directory: opts.directory ?? "/unknown/project",
                parentID: opts.parentID,
              },
            };
          },
    },
    tool: {
      hook: async (name, cb) => {
        (hooks.tool[name] ??= []).push(cb);
      },
      transform: async (cb) => {
        (hooks.transforms ??= []).push(cb);
      },
    },
    permission: {
      hook: async (name, cb) => {
        (hooks.permission[name] ??= []).push(cb);
      },
    },
  };
  return { ctx, hooks };
}

// A unique trailing comment per load: identical data: URLs hit Node's module
// cache (one shared instance), which would leak module state (maps, caches)
// across tests. Distinct source -> distinct instance -> per-test isolation.
let loadCount = 0;
async function loadPlugin() {
  const src = await readFile(GUARD, "utf8");
  const unique = `${src}\n// harness instance #${loadCount++}\n`;
  const mod = await import(
    `data:text/javascript;base64,${Buffer.from(unique).toString("base64")}`
  );
  return mod.default;
}

async function freshPlugin(opts = {}) {
  // Only guard on: every other feature off.
  for (const k of ['FLEET_MACHINES_PLUGIN', 'FLEET_WAKE_PLUGIN', 'FLEET_ATTRIB_PLUGIN', 'FLEET_HANDOFF_PLUGIN', 'FLEET_BUSY_WAIT_PLUGIN', 'FLEET_DOCS_GUARD_PLUGIN', 'FLEET_WORKER_PLUGIN']) process.env[k] = "0";
  delete process.env.FLEET_GUARD_PLUGIN;
  const { ctx, hooks } = makeCtx(opts);
  const plugin = await loadPlugin();
  await plugin.setup(ctx);
  return { ctx, hooks };
}

// ---------------------------------------------------------------- helpers
async function driftRecords() {
  try {
    const text = await readFile(driftLog, "utf8");
    return text
      .split("\n")
      .filter(Boolean)
      .map((l) => JSON.parse(l));
  } catch {
    return [];
  }
}

async function clearDrift() {
  await rm(driftLog, { force: true });
}

async function fireSession(hooks, name, event) {
  for (const h of hooks.session[name] ?? []) await h(event);
}

// The host refuses the call when a before-hook throws — mirror that by
// letting the throw propagate to the test.
async function fireToolBefore(hooks, event) {
  for (const h of hooks.tool["execute.before"] ?? []) await h(event);
}

async function fireToolAfter(hooks, event) {
  for (const h of hooks.tool["execute.after"] ?? []) await h(event);
}

// Apply the captured tool.transform drafts to a pre-seeded registry (both real
// host names) and return the (wrapped) delegation tool. `update` only touches
// an EXISTING key, so a wrapper that forgets a name is caught. The base
// execute echoes its input so tests can inspect what the wrapper passed.
function delegationTool(hooks, name = "subagent") {
  const registry = {
    subagent: { execute: async (input) => ({ ok: true, input }) },
    task: { execute: async (input) => ({ ok: true, input }) },
  };
  const draft = {
    update: (n, fn) => {
      if (registry[n]) fn(registry[n]);
    },
  };
  for (const cb of hooks.transforms ?? []) cb(draft);
  return registry[name];
}

async function firePermission(hooks, event) {
  for (const h of hooks.permission["evaluate"] ?? []) await h(event);
}

const ctxEvent = (agent, sid = "ses_x") => ({
  sessionID: sid,
  agent,
  model: {},
  system: [],
  messages: [],
  tools: {},
});

const toolEvent = (tool, input, extra = {}) => ({
  tool,
  sessionID: "ses_x",
  agent: undefined,
  messageID: "msg_x",
  id: "call_x",
  input,
  ...extra,
});

// Seed the agent-identity map via the context hook (v2 chat.message
// equivalent). Also drives the nudge path — harmless for rule tests.
async function seedAgent(hooks, agent, sid = "ses_x") {
  await fireSession(hooks, "context", ctxEvent(agent, sid));
}

const nudgeParts = (event) =>
  (event.system ?? []).filter(
    (p) => p && typeof p.text === "string" && p.text.startsWith("[fleet-guard]"),
  );

// ---------------------------------------------------------------- tests
// ── Rule 1: edit-deny (orchestrator code edits) ──

test("orchestrator + edit CODE (*.rs) -> deny + edit-deny tripwire", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("edit", { path: "/repo/src/main.rs", oldString: "a", newString: "b" }, { agent: "orchestrator" }),
      ),
    /schedule and delegate/,
  );
  const recs = await driftRecords();
  assert.ok(
    recs.some((r) => r.kind === "edit-deny" && /main\.rs/.test(r.detail)),
    "edit-deny record logged",
  );
});

test("orchestrator + write CODE (*.swift), agent learned via context hook -> deny", async () => {
  const { hooks } = await freshPlugin();
  await seedAgent(hooks, "orchestrator");
  // No agent on the tool event — the learned map must carry the decision.
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("write", { path: "/repo/apps/ios/App/View.swift", content: "x" }),
      ),
    /schedule and delegate/,
  );
});

test("orchestrator + patch touching a CODE file -> deny", async () => {
  const { hooks } = await freshPlugin();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent(
          "patch",
          {
            patch:
              "*** Begin Patch\n*** Update File: src/lib.rs\n@@\n-a\n+b\n*** End Patch\n",
          },
          { agent: "orchestrator" },
        ),
      ),
    /schedule and delegate/,
  );
});

test("orchestrator + apply_patch alias -> deny (raw tool name matched)", async () => {
  const { hooks } = await freshPlugin();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent(
          "apply_patch",
          { patch: "*** Begin Patch\n*** Add File: NewThing.kt\n+fun x() {}\n*** End Patch\n" },
          { agent: "orchestrator" },
        ),
      ),
    /schedule and delegate/,
  );
});

test("orchestrator + edit DOCS (*.md) -> allowed", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  await fireToolBefore(
    hooks,
    toolEvent("edit", { path: "/repo/README.md", oldString: "a", newString: "b" }, { agent: "orchestrator" }),
  );
  const recs = await driftRecords();
  assert.ok(!recs.some((r) => r.kind === "edit-deny"), "no edit-deny record");
});

test("orchestrator + edit .scratch/** -> allowed (docs win)", async () => {
  const { hooks } = await freshPlugin();
  await fireToolBefore(
    hooks,
    toolEvent("write", { path: ".scratch/plan.md", content: "x" }, { agent: "orchestrator" }),
  );
  // Relative path resolves against ctx.location.directory (/repo).
});

test("orchestrator + edit **/TODO* -> allowed; DOCS beats CODE", async () => {
  const { hooks } = await freshPlugin();
  await fireToolBefore(
    hooks,
    toolEvent("edit", { path: "/repo/packages/discord-rs/TODO.md", oldString: "a", newString: "b" }, { agent: "orchestrator" }),
  );
});

test("lane (designer/fixer) + edit CODE -> allowed", async () => {
  const { hooks } = await freshPlugin();
  await seedAgent(hooks, "designer");
  await fireToolBefore(
    hooks,
    toolEvent("edit", { path: "/repo/apps/ios/App/View.swift", oldString: "a", newString: "b" }),
  );
  await seedAgent(hooks, "fixer", "ses_f");
  const evt = toolEvent("edit", { path: "/repo/crates/demo-web/src/main.ts", oldString: "a", newString: "b" });
  evt.sessionID = "ses_f";
  await fireToolBefore(hooks, evt);
});

test("unknown agent + edit CODE -> allowed + unknown-agent tripwire (fail-open)", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  // No agent on the event, nothing learned for the session.
  await fireToolBefore(
    hooks,
    toolEvent("edit", { path: "/repo/src/main.rs", oldString: "a", newString: "b" }),
  );
  const recs = await driftRecords();
  assert.ok(
    recs.some((r) => r.kind === "unknown-agent" && /main\.rs/.test(r.detail)),
    "unknown-agent fail-open tripwire logged",
  );
});

test("orchestrator + edit UNCATEGORIZED path -> allowed + uncategorized-path tripwire", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  await fireToolBefore(
    hooks,
    toolEvent("edit", { path: "/repo/data/mystery.db", oldString: "a", newString: "b" }, { agent: "orchestrator" }),
  );
  const recs = await driftRecords();
  assert.ok(
    recs.some((r) => r.kind === "uncategorized-path" && /mystery\.db/.test(r.detail)),
    "uncategorized-path tripwire logged",
  );
});

// ── Rule 2: routing-deny (heavy work on host) ──

test("bash ./gradlew (any known agent) -> deny, redirect to cashew", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  // Routing is not orchestrator-specific: a fixer lane hits it too.
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("shell", { command: "cd apps/android && ./gradlew testDebugUnitTest" }, { agent: "fixer" }),
      ),
    /cashew/,
  );
  const recs = await driftRecords();
  assert.ok(
    recs.some((r) => r.kind === "routing-deny" && /gradle/.test(r.detail)),
    "routing-deny record logged",
  );
});

test("bash gradle (bare) -> deny", async () => {
  const { hooks } = await freshPlugin();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("bash", { command: "gradle assembleRelease" }, { agent: "designer" }),
      ),
    /cashew/,
  );
});

test("bash xcodebuild -> deny, redirect to PINE (preferred Apple target)", async () => {
  const { hooks } = await freshPlugin();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("shell", { command: "xcodebuild -project App.xcodeproj -scheme App build" }, { agent: "designer" }),
      ),
    /PINE/,
  );
});

test("bash Apple family: xcrun/simctl/pod/devicectl/idb/sideload/.xcworkspace -> deny", async () => {
  const { hooks } = await freshPlugin();
  const cases = [
    "xcrun simctl boot iPhone-15",
    "pod install",
    "devicectl list devices",
    "idb list-targets",
    "./scripts/ios-sideload.sh",
    "open MyApp.xcworkspace",
    "sudo xcodebuild -version",
    "FOO=1 ./gradlew --version", // env prefix stripped; gradle head still matches
  ];
  for (const command of cases) {
    await assert.rejects(
      () =>
        fireToolBefore(
          hooks,
          toolEvent("shell", { command }, { agent: "fixer" }),
        ),
      /PINE|cashew/,
      `expected deny for: ${command}`,
    );
  }
});

test("swift build/test: allowed on linux (SwiftPM exempt), denied on simulated darwin", async () => {
  // Linux hosts: swift is cross-platform SwiftPM work (apps/shared-core) — allow.
  const { hooks } = await freshPlugin();
  for (const command of ["swift build", "swift test", "swift run app"]) {
    await fireToolBefore(hooks, toolEvent("shell", { command }, { agent: "fixer" }));
  }
  // Simulated darwin host: the Apple redirect still applies.
  process.env.FLEET_GUARD_PLATFORM = "darwin";
  try {
    const { hooks: darwinHooks } = await freshPlugin();
    for (const command of ["swift build", "swift test"]) {
      await assert.rejects(
        () => fireToolBefore(darwinHooks, toolEvent("shell", { command }, { agent: "fixer" })),
        /PINE/,
        `expected deny on darwin for: ${command}`,
      );
    }
  } finally {
    delete process.env.FLEET_GUARD_PLATFORM;
  }
});

test("bash ssh to fleet machines -> deny; ssh elsewhere -> allowed", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  for (const host of ["pine", "cashew-ctr", "element-win", "user@cashew"]) {
    await assert.rejects(
      () =>
        fireToolBefore(
          hooks,
          toolEvent("shell", { command: `ssh ${host} uptime` }, { agent: "fixer" }),
        ),
      /machines route/,
      `expected deny for ssh ${host}`,
    );
  }
  // Flag-heavy forms.
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("shell", { command: "ssh -t element-win powershell.exe" }, { agent: "fixer" }),
      ),
    /machines route/,
  );
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("shell", { command: "ssh -i ~/.ssh/id_ed25519 margey@pine ls" }, { agent: "fixer" }),
      ),
    /machines route/,
  );
  // Non-fleet hosts stay allowed (light/irrelevant work).
  await fireToolBefore(
    hooks,
    toolEvent("shell", { command: "ssh otherhost uptime" }, { agent: "fixer" }),
  );
  await fireToolBefore(
    hooks,
    toolEvent("shell", { command: "ssh git@github.com whoami" }, { agent: "fixer" }),
  );
  await fireToolBefore(
    hooks,
    toolEvent("shell", { command: "ssh -i ~/.ssh/id_ed25519 build@10.0.0.9 make" }, { agent: "fixer" }),
  );
  const recs = await driftRecords();
  assert.ok(
    recs.every((r) => !(r.kind === "routing-deny" && /otherhost|github|10\.0\.0\.9/.test(r.detail))),
    "non-fleet ssh produced no routing-deny",
  );
});

test("bash light work (cargo test, rsync, just) -> allowed", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  const light = [
    "cargo test",
    "cargo build --release",
    "rsync -a src/ dest/",
    "just check",
    "ssh worker1 make -j2", // non-fleet host
  ];
  for (const command of light) {
    await fireToolBefore(
      hooks,
      toolEvent("shell", { command }, { agent: "fixer" }),
    );
  }
  const recs = await driftRecords();
  assert.ok(
    !recs.some((r) => r.kind === "routing-deny"),
    "light work produced no routing-deny",
  );
});

// ── Rule 2 (LRN-20261222-Q7M): workdir-aware, command-position keywords ──

test("quoted build-tool pattern (grep) -> allowed, no redirect", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  const quoted = [
    // The 2026-12-28 sighting: keyword lives in the grep pattern only.
    'grep -nE "xcodebuild|gradlew|swift" file.js',
    "grep -nE 'xcodebuild|gradlew|swift' file.js",
    'grep -n "App.xcodeproj" file.js',
    'echo "gradlew" && cargo test',
  ];
  for (const command of quoted) {
    await fireToolBefore(
      hooks,
      toolEvent("shell", { command }, { agent: "fixer" }),
    );
  }
  const recs = await driftRecords();
  assert.ok(
    !recs.some((r) => r.kind === "routing-deny"),
    "quoted keywords produced no routing-deny",
  );
});

test("same keywords at command position, no workdir -> redirect", async () => {
  const { hooks } = await freshPlugin();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("shell", { command: "./gradlew testDebugUnitTest" }, { agent: "fixer" }),
      ),
    /cashew/,
  );
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("shell", { command: "xcodebuild -version" }, { agent: "fixer" }),
      ),
    /PINE/,
  );
  // Real command after a separator still counts (quote-aware split).
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("shell", { command: "echo hi && xcodebuild -version" }, { agent: "fixer" }),
      ),
    /PINE/,
  );
});

test("xcodebuild/gradlew with machine-path workdir -> no host-RAM redirect", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  // input.workdir, machine form used by the machines route.
  await fireToolBefore(
    hooks,
    toolEvent(
      "shell",
      { command: "xcodebuild -project App.xcodeproj -scheme App build", workdir: "pine:/work/project" },
      { agent: "fixer" },
    ),
  );
  await fireToolBefore(
    hooks,
    toolEvent(
      "shell",
      { command: "./gradlew testDebugUnitTest", workdir: "cashew:/work/project" },
      { agent: "fixer" },
    ),
  );
  await fireToolBefore(
    hooks,
    toolEvent(
      "shell",
      { command: "./gradlew testDebugUnitTest", workdir: "cashew-ctr:/work/project" },
      { agent: "fixer" },
    ),
  );
  // Event-level workdir (extra spread) is honoured too.
  await fireToolBefore(
    hooks,
    toolEvent(
      "shell",
      { command: "xcodebuild -version" },
      { agent: "fixer", workdir: "pine:/work/project" },
    ),
  );
  const recs = await driftRecords();
  assert.ok(
    !recs.some((r) => r.kind === "routing-deny"),
    "machine workdir suppressed the host-RAM redirect",
  );
});

test("xcodebuild with host (non-machine) workdir -> still redirect", async () => {
  const { hooks } = await freshPlugin();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent(
          "shell",
          { command: "xcodebuild -version", workdir: "/repo" },
          { agent: "fixer" },
        ),
      ),
    /PINE/,
  );
});

test("script-wrap workaround (sh/bash script.sh) -> passes unchanged", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  for (const command of ["sh script.sh", "bash ~/script.sh"]) {
    await fireToolBefore(
      hooks,
      toolEvent("shell", { command }, { agent: "fixer" }),
    );
  }
  const recs = await driftRecords();
  assert.ok(
    !recs.some((r) => r.kind === "routing-deny"),
    "script-wrap produced no routing-deny",
  );
});

test("unknown agent + heavy command -> allowed + unknown-agent tripwire", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  await fireToolBefore(
    hooks,
    toolEvent("shell", { command: "./gradlew test" }),
  );
  const recs = await driftRecords();
  assert.ok(
    recs.some((r) => r.kind === "unknown-agent" && /gradle/.test(r.detail)),
    "unknown-agent fail-open tripwire logged for heavy command",
  );
});

// ── (c) permission tripwire ──

test("permission.evaluate -> tripwire logged, effect never touched", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  const event = {
    action: "edit",
    effect: "allow",
    sessionID: "ses_x",
    agent: "fixer",
    resources: ["/repo/crates/demo-engine/src/lib.rs"],
  };
  await firePermission(hooks, event);
  assert.equal(event.effect, "allow", "effect untouched");
  const recs = await driftRecords();
  assert.ok(
    recs.some(
      (r) => r.kind === "permission" && /effect=allow/.test(r.detail) && r.tool === "edit",
    ),
    "permission record logged",
  );
});

// ── (e) bypass-suspect (execute.after) ──

test("orchestrator shell redirect to CODE path -> bypass-suspect logged (not denied)", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  await seedAgent(hooks, "orchestrator");
  await fireToolAfter(
    hooks,
    toolEvent("shell", { command: "echo hack > /repo/crates/demo-engine/src/main.rs" }, { agent: "orchestrator", status: "completed" }),
  );
  const recs = await driftRecords();
  assert.ok(
    recs.some((r) => r.kind === "bypass-suspect" && /main\.rs/.test(r.detail)),
    "bypass-suspect record logged",
  );
});

test("tee to CODE path -> bypass-suspect; docs target / lane agent -> silent", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  await seedAgent(hooks, "orchestrator");
  await fireToolAfter(
    hooks,
    toolEvent("shell", { command: "echo x | tee /repo/crates/demo-web/src/main.ts" }, { agent: "orchestrator", status: "completed" }),
  );
  await fireToolAfter(
    hooks,
    toolEvent("shell", { command: "echo x > /repo/README.md" }, { agent: "orchestrator", status: "completed" }),
  );
  await fireToolAfter(
    hooks,
    toolEvent("shell", { command: "echo x > /repo/crates/demo-engine/src/lib.rs" }, { agent: "fixer", status: "completed" }),
  );
  const recs = await driftRecords();
  const suspects = recs.filter((r) => r.kind === "bypass-suspect");
  assert.equal(suspects.length, 1, "exactly one bypass-suspect (tee, code path, orchestrator)");
  assert.match(suspects[0].detail, /main\.ts/);
});

// ── (d) stack-aware skill reminder (context hook) ──

test("demo-app directory -> reminder lists native+rust+web skills, NOT expo*", async () => {
  const { hooks } = await freshPlugin({ directory: DEMO_DIR });
  await clearDrift();
  const event = ctxEvent("designer", "ses_d");
  await fireSession(hooks, "context", event);
  const parts = nudgeParts(event);
  assert.equal(parts.length, 1, "exactly one [fleet-guard] part");
  const text = parts[0].text;
  for (const skill of [
    "ios-swiftui",
    "swiftui-ui-patterns",
    "android-compose",
    "webapp-frontend",
    "backend-rust",
    "access-pattern",
    "impeccable",
  ]) {
    assert.ok(text.includes(skill), `reminder lists ${skill}`);
  }
  assert.ok(!/expo/i.test(text), "no expo* skill in the reminder (owner: demo-app does not use Expo)");
  assert.match(text, /agent: designer/, "reminder tagged with the agent");
  // Second assembly: no stacking (once per session).
  const event2 = ctxEvent("designer", "ses_d");
  await fireSession(hooks, "context", event2);
  assert.equal(nudgeParts(event2).length, 0, "no duplicate reminder");
});

test("unknown directory -> no reminder, no throw", async () => {
  const { hooks } = await freshPlugin({ directory: "/some/other/project" });
  const event = ctxEvent("fixer", "ses_u");
  await fireSession(hooks, "context", event);
  assert.equal(nudgeParts(event).length, 0, "default stack entry -> no reminder");
});

test("orchestrator session -> no reminder", async () => {
  const { hooks } = await freshPlugin({ directory: DEMO_DIR });
  const event = ctxEvent("orchestrator", "ses_o");
  await fireSession(hooks, "context", event);
  assert.equal(nudgeParts(event).length, 0, "orchestrator excluded");
});

test("session.get throws -> reminder path fails open (no throw, no part)", async () => {
  const { hooks } = await freshPlugin({ getThrows: true, directory: DEMO_DIR });
  const event = ctxEvent("fixer", "ses_e");
  await fireSession(hooks, "context", event);
  assert.equal(nudgeParts(event).length, 0, "fail-open: no reminder");
  // The location fallback (/repo) is not in the manifest either -> default
  // entry -> still no reminder, and still no throw.
});

// ── fail-open + bounds ──

test("malformed events never throw", async () => {
  const { hooks } = await freshPlugin();
  await fireToolBefore(hooks, {});
  await fireToolBefore(hooks, { tool: "edit", input: null });
  await fireToolBefore(hooks, { tool: "shell", input: {} });
  await fireToolBefore(hooks, { tool: undefined, sessionID: undefined, input: undefined });
  await fireToolAfter(hooks, {});
  await fireSession(hooks, "context", {});
  await fireSession(hooks, "model.request", {});
  await firePermission(hooks, {});
});

test("agent map is FIFO-capped (512) — oldest session evicted -> fail-open", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  // Seed 513 distinct sessions; the oldest (ses_0) must be evicted.
  for (let i = 0; i < 513; i++) {
    await fireSession(hooks, "context", ctxEvent("orchestrator", `ses_${i}`));
  }
  // ses_0 no longer known -> an edit on it fails open with a tripwire.
  await fireToolBefore(
    hooks,
    toolEvent("edit", { path: "/repo/src/main.rs", oldString: "a", newString: "b" }, { sessionID: "ses_0", agent: undefined }),
  );
  const recs = await driftRecords();
  assert.ok(
    recs.some((r) => r.kind === "unknown-agent"),
    "evicted session treated as unknown (fail-open)",
  );
  // A recent session (ses_512) is still known -> deny still fires.
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("edit", { path: "/repo/src/other.rs", oldString: "a", newString: "b" }, { sessionID: "ses_512", agent: undefined }),
      ),
    /schedule and delegate/,
  );
});

// ── Orchestrator handoff (owner 2026-12-28, LRN-20261221-k9p Rec-3) ──

test("orchestrator + systemctl --user restart -> handoff deny; fixer -> allowed", async () => {
  const { hooks } = await freshPlugin();
  await assert.rejects(
    () => fireToolBefore(hooks, toolEvent("shell", { command: "systemctl --user restart opencode-serve" }, { agent: "orchestrator" })),
    /dispatch a fixer lane/i,
  );
  await fireToolBefore(hooks, toolEvent("shell", { command: "systemctl restart opencode-serve" }, { agent: "fixer" }));
});

test("orchestrator + opencode machine add/remove/update -> deny; machine list -> allowed", async () => {
  const { hooks } = await freshPlugin();
  for (const cmd of ["opencode machine add cashew-ctr", "opencode machine remove cashew-ctr", "opencode machine update cashew-ctr"]) {
    await assert.rejects(
      () => fireToolBefore(hooks, toolEvent("shell", { command: cmd }, { agent: "orchestrator" })),
      /dispatch a fixer lane/i,
      `expected deny for ${cmd}`,
    );
  }
  await fireToolBefore(hooks, toolEvent("shell", { command: "opencode machine list" }, { agent: "orchestrator" }));
});

test("orchestrator + ssh/scp to fleet hosts -> deny; non-fleet ssh stays allowed", async () => {
  const { hooks } = await freshPlugin();
  await assert.rejects(
    () => fireToolBefore(hooks, toolEvent("shell", { command: "ssh cashew hostname" }, { agent: "orchestrator" })),
    /dispatch a fixer lane/i,
  );
  await assert.rejects(
    () => fireToolBefore(hooks, toolEvent("shell", { command: "scp file.txt pine:/tmp/file.txt" }, { agent: "orchestrator" })),
    /dispatch a fixer lane/i,
  );
  await fireToolBefore(hooks, toolEvent("shell", { command: "ssh otherhost uptime" }, { agent: "orchestrator" }));
});

test("orchestrator + read-only/diagnostic shell -> allowed (no false positives)", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  const readOnly = [
    "ps aux", "grep -rn systemctl src/", "journalctl --user -u opencode-serve -n 20",
    "docker ps", "docker images", "docker logs cashew-ctr",
    "systemctl status opencode-serve", "systemctl --user is-enabled opencode-serve",
    "launchctl list", "opencode machine list", "git log --oneline -5", "git status --short",
    "git diff HEAD", "ls -la pine:/tmp", "cat README.md", "uptime", "hostname",
    "rm -rf .scratch/lanes/tmp", "docker ps && systemctl status x",
  ];
  for (const command of readOnly) {
    await fireToolBefore(hooks, toolEvent("shell", { command }, { agent: "orchestrator" }));
  }
  const recs = await driftRecords();
  assert.ok(!recs.some((r) => r.kind === "orchestrator-handoff"), "read-only ops produced no handoff");
});

test("orchestrator + container/launchctl/kit-script/file-op mutations -> deny", async () => {
  const { hooks } = await freshPlugin();
  const blocked = [
    "docker run -d img", "podman stop cashew-ctr", "docker rm -f x", "docker build .",
    "launchctl bootstrap gui/501 ~/Library/LaunchAgents/x.plist", "launchctl kickstart -k gui/501/x",
    "node setup/opencode/container-worker/pair.mjs - ~/.config/opencode/seeds/cashew-ctr",
    "bash setup/opencode/container-worker/provision.sh cashew-ctr",
    "rm -rf cashew-ctr:/tmp/work", "chmod +x pine:/usr/local/bin/x", "mv pine:/a pine:/b",
  ];
  for (const command of blocked) {
    await assert.rejects(
      () => fireToolBefore(hooks, toolEvent("shell", { command }, { agent: "orchestrator" })),
      /dispatch a fixer lane/i,
      `expected deny for ${command}`,
    );
  }
  // Same ops by a lane stay allowed (lanes implement).
  await fireToolBefore(hooks, toolEvent("shell", { command: "docker run -d img" }, { agent: "fixer" }));
  await fireToolBefore(hooks, toolEvent("shell", { command: "launchctl bootstrap gui/501/x.plist" }, { agent: "designer" }));
});

test("orchestrator + mutation keyword inside quoted read-only arg -> allowed (Q7M nuance)", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  const quoted = [
    'grep -nE "systemctl restart|docker run|launchctl bootstrap" fleet.js',
    "grep -n 'opencode machine remove' docs/opencode-machines.md",
    'echo "systemctl --user restart X" && ps aux',
    'grep -n "pair.mjs" setup/opencode/container-worker/provision.sh',
  ];
  for (const command of quoted) {
    await fireToolBefore(hooks, toolEvent("shell", { command }, { agent: "orchestrator" }));
  }
  const recs = await driftRecords();
  assert.ok(!recs.some((r) => r.kind === "orchestrator-handoff"), "quoted keywords produced no handoff");
  // Same keyword at command position after a separator still blocks.
  await assert.rejects(
    () => fireToolBefore(hooks, toolEvent("shell", { command: "ps aux && systemctl --user restart opencode-serve" }, { agent: "orchestrator" })),
    /dispatch a fixer lane/i,
  );
});

// ── Lane workflow (owner 2026-12-28, LRN-20261228-j5f) ──
// Lanes work in .slim/worktrees/<slug> on omos/<slug>, then land by
// `merge --squash omos/*` + one commit + auto-push. Main-checkout
// iterative mutations block; worktree / landing / push / read-only pass.

test("lane + git commit on main checkout -> blocked, names mandated shape", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  await assert.rejects(
    () => fireToolBefore(hooks, toolEvent("shell", { command: "git commit -m 'iterative fix'" }, { agent: "fixer" })),
    /work in a worktree: git worktree add <abs>\/\.slim\/worktrees\/<slug> -b omos\/<slug>; land via merge --squash \+ commit \+ push/,
  );
  const recs = await driftRecords();
  assert.ok(recs.some((r) => r.kind === "lane-workflow"), "lane-workflow tripwire logged");
});

test("lane + git commit in a worktree (workdir / git -C / cd) -> allowed", async () => {
  const { hooks } = await freshPlugin();
  const wt = "/home/margey/.scripts/.slim/worktrees/hook-lane-policy";
  await fireToolBefore(hooks, toolEvent(
    "shell", { command: "git commit -m 'pathspec commit in worktree'", workdir: wt }, { agent: "fixer" },
  ));
  await fireToolBefore(hooks, toolEvent(
    "shell", { command: `git -C ${wt} commit -m 'via git -C'` }, { agent: "designer" },
  ));
  await fireToolBefore(hooks, toolEvent(
    "shell", { command: `cd ${wt} && git commit -m 'via cd'` }, { agent: "fixer" },
  ));
});

test("lane landing: valid HEAD-bound receipt permits normal and upstream push", async () => {
  const { hooks } = await freshPlugin();
  const repo = path.join(tmpRoot, "review-repo");
  await mkdir(repo, { recursive: true });
  const { execFileSync } = await import("node:child_process");
  const git = (...args) => execFileSync("git", args, { cwd: repo, encoding: "utf8" }).trim();
  git("init", "-b", "main");
  git("config", "user.email", "test@example.invalid");
  git("config", "user.name", "Harness");
  await writeFile(path.join(repo, "README.md"), "landed\n");
  git("add", "README.md");
  git("commit", "-m", "landing");
  const head = git("rev-parse", "HEAD");
  const reviewDir = path.join(repo, ".slim", "reviews");
  await mkdir(reviewDir, { recursive: true });
  await writeFile(path.join(reviewDir, "hook-lane-policy.json"), JSON.stringify({
    slug: "hook-lane-policy", tier: "bounded", verdict: "NO_ISSUES",
    evidence: { mechanical_gates: ["harness passed"] }, reviewed_head: head,
    timestamp: new Date().toISOString(),
  }));
  process.env.FLEET_REVIEW_DIR = reviewDir;
  process.env.FLEET_REVIEW_HEAD = head;
  try {
    await fireToolBefore(hooks, toolEvent("shell", { command: "git merge --squash omos/hook-lane-policy" }, { agent: "fixer" }));
    await fireToolBefore(hooks, toolEvent("shell", { command: "git commit -m 'landing'" }, { agent: "fixer" }));
    await fireToolBefore(hooks, toolEvent("shell", { command: "git push origin main" }, { agent: "fixer" }));
    await fireToolBefore(hooks, toolEvent("shell", { command: "git merge --squash omos/hook-lane-policy && git commit -m 'landing' && git push -u origin main" }, { agent: "fixer" }));
    process.env.FLEET_REVIEW_HEAD = "different-head";
    await fireToolBefore(hooks, toolEvent("shell", { command: "git merge --squash omos/hook-lane-policy" }, { agent: "fixer" }));
    await assert.rejects(
      () => fireToolBefore(hooks, toolEvent("shell", { command: "git push origin main" }, { agent: "fixer" })),
      /stale receipt/,
    );
  } finally {
    delete process.env.FLEET_REVIEW_DIR;
    delete process.env.FLEET_REVIEW_HEAD;
  }
});

test("lane landing: projectDir resolves receipt root and unavailable HEAD fails closed", async () => {
  const { hooks } = await freshPlugin();
  const repo = path.join(tmpRoot, "projectdir-repo");
  const worktree = path.join(repo, ".slim", "worktrees", "projectdir-lane");
  const reviewDir = path.join(repo, ".slim", "reviews");
  await mkdir(worktree, { recursive: true });
  await mkdir(reviewDir, { recursive: true });
  const { execFileSync } = await import("node:child_process");
  execFileSync("git", ["init", "-b", "main"], { cwd: repo, encoding: "utf8" });
  execFileSync("git", ["config", "user.email", "test@example.invalid"], { cwd: repo });
  execFileSync("git", ["config", "user.name", "Harness"], { cwd: repo });
  await writeFile(path.join(repo, "README.md"), "landed\n");
  execFileSync("git", ["add", "README.md"], { cwd: repo });
  execFileSync("git", ["commit", "-m", "landing"], { cwd: repo });
  const head = execFileSync("git", ["rev-parse", "HEAD"], { cwd: repo, encoding: "utf8" }).trim();
  await writeFile(path.join(reviewDir, "projectdir-lane.json"), JSON.stringify({
    slug: "projectdir-lane", tier: "trivial", reviewed_head: head,
    timestamp: new Date().toISOString(),
  }));
  process.env.FLEET_REVIEW_HEAD = "";
  delete process.env.FLEET_REVIEW_DIR;
  try {
    await fireToolBefore(hooks, toolEvent("shell", { command: "git merge --squash omos/projectdir-lane" }, { agent: "fixer" }));
    const event = toolEvent("shell", { command: "git push -u origin main" }, { agent: "fixer", workdir: worktree });
    await assert.rejects(() => fireToolBefore(hooks, event), /current HEAD unavailable/);
    process.env.FLEET_REVIEW_HEAD = head;
    await fireToolBefore(hooks, event); // valid receipt proves projectDir resolved root
    await fireToolBefore(hooks, toolEvent("shell", { command: "git merge --squash omos/projectdir-lane" }, { agent: "fixer" }));
    process.env.FLEET_REVIEW_HEAD = "";
    process.env.FLEET_REVIEW_DIR = reviewDir;
    await assert.rejects(
      () => fireToolBefore(hooks, toolEvent("shell", { command: "git push -u origin main" }, { agent: "fixer", workdir: worktree })),
      /current HEAD unavailable/,
    );
  } finally {
    delete process.env.FLEET_REVIEW_HEAD;
    delete process.env.FLEET_REVIEW_DIR;
  }
});

test("lane landing: armed implicit upstream pushes are gated; explicit non-main is not", async () => {
  const { hooks } = await freshPlugin();
  process.env.FLEET_REVIEW_HEAD = "abcdef1234567";
  process.env.FLEET_REVIEW_DIR = path.join(tmpRoot, "missing-implicit-receipts");
  try {
    for (const command of ["git push", "git push origin", "git push origin main"]) {
      await fireToolBefore(hooks, toolEvent("shell", { command: "git merge --squash omos/implicit-upstream" }, { agent: "fixer" }));
      let rejection;
      try {
        await fireToolBefore(hooks, toolEvent("shell", { command }, { agent: "fixer" }));
      } catch (err) {
        rejection = err;
      }
      assert.ok(rejection?.message.includes("Review gate"), `${command} should reject with a review gate error`);
    }
    // Without an armed landing, implicit pushes retain their ordinary behavior.
    for (const command of ["git push", "git push origin", "git push origin release", "git push origin feature/topic:feature/topic"]) {
      await fireToolBefore(hooks, toolEvent("shell", { command }, { agent: "fixer", sessionID: "ses_unarmed" }));
    }
  } finally {
    delete process.env.FLEET_REVIEW_HEAD;
    delete process.env.FLEET_REVIEW_DIR;
  }
});

test("lane landing: abbreviated and ambiguous receipt HEADs are rejected", async () => {
  const { hooks } = await freshPlugin();
  const repo = path.join(tmpRoot, "short-hash-repo");
  await mkdir(repo, { recursive: true });
  const { execFileSync } = await import("node:child_process");
  const git = (...args) => execFileSync("git", args, { cwd: repo, encoding: "utf8" }).trim();
  git("init", "-b", "main");
  git("config", "user.email", "test@example.invalid");
  git("config", "user.name", "Harness");
  await writeFile(path.join(repo, "README.md"), "landed\n");
  git("add", "README.md");
  git("commit", "-m", "landing");
  const head = git("rev-parse", "HEAD");
  const reviewDir = path.join(repo, ".slim", "reviews");
  await mkdir(reviewDir, { recursive: true });
  process.env.FLEET_REVIEW_DIR = reviewDir;
  process.env.FLEET_REVIEW_HEAD = head;
  try {
    for (const reviewedHead of [head.slice(0, 12), "deadbee"]) {
      await writeFile(path.join(reviewDir, "short-hash-lane.json"), JSON.stringify({
        slug: "short-hash-lane", tier: "trivial", reviewed_head: reviewedHead,
        timestamp: new Date().toISOString(),
      }));
      await fireToolBefore(hooks, toolEvent("shell", { command: "git merge --squash omos/short-hash-lane" }, { agent: "fixer" }));
      await assert.rejects(
        () => fireToolBefore(hooks, toolEvent("shell", { command: "git push origin main" }, { agent: "fixer" })),
        (err) => err.message.includes("full 40- or 64-character commit hash"),
      );
    }
    await writeFile(path.join(reviewDir, "short-hash-lane.json"), JSON.stringify({
      slug: "short-hash-lane", tier: "trivial", reviewed_head: head.toUpperCase(),
      timestamp: new Date().toISOString(),
    }));
    await fireToolBefore(hooks, toolEvent("shell", { command: "git merge --squash omos/short-hash-lane" }, { agent: "fixer" }));
    await fireToolBefore(hooks, toolEvent("shell", { command: "git push origin main" }, { agent: "fixer" }));
  } finally {
    delete process.env.FLEET_REVIEW_HEAD;
    delete process.env.FLEET_REVIEW_DIR;
  }
});

test("lane landing: missing receipt blocks push", async () => {
  const { hooks } = await freshPlugin();
  process.env.FLEET_REVIEW_HEAD = "abcdef1234567";
  process.env.FLEET_REVIEW_DIR = path.join(tmpRoot, "missing-receipts");
  try {
    await fireToolBefore(hooks, toolEvent("shell", { command: "git merge --squash omos/missing-receipt" }, { agent: "fixer" }));
    await assert.rejects(
      () => fireToolBefore(hooks, toolEvent("shell", { command: "git push origin main" }, { agent: "fixer" })),
      /no receipt/,
    );
  } finally {
    delete process.env.FLEET_REVIEW_HEAD;
    delete process.env.FLEET_REVIEW_DIR;
  }
});

test("lane + git push / read-only git -> allowed", async () => {
  const { hooks } = await freshPlugin();
  const allowed = [
    "git push origin main", "git push", "git push origin",
    "git log --oneline -5", "git status --short", "git diff HEAD",
    "git show HEAD", "git branch --show-current", "git worktree list",
    "git fetch origin", "git add dotfiles/.config/opencode/plugins/fleet.js",
    'grep -n "git commit" dotfiles/.config/opencode/plugins/fleet.js',
  ];
  for (const command of allowed) {
    await fireToolBefore(hooks, toolEvent("shell", { command }, { agent: "fixer" }));
  }
});

test("lane + plain git merge / cherry-pick / am / rebase on main -> blocked", async () => {
  const { hooks } = await freshPlugin();
  for (const command of [
    "git merge omos/hook-lane-policy",
    "git merge origin/main",
    "git cherry-pick abc123",
    "git am patches/0001.patch",
    "git rebase origin/main",
  ]) {
    await assert.rejects(
      () => fireToolBefore(hooks, toolEvent("shell", { command }, { agent: "fixer" })),
      /work in a worktree/,
      `expected block for ${command}`,
    );
  }
  // Same mutations inside a worktree are iterative work, not a landing.
  const wt = "/home/margey/.scripts/.slim/worktrees/hook-lane-policy";
  await fireToolBefore(hooks, toolEvent(
    "shell", { command: "git cherry-pick abc123", workdir: wt }, { agent: "fixer" },
  ));
});

test("lane-workflow: orchestrator + git commit unchanged (allowed); unknown agent fails open", async () => {
  const { hooks } = await freshPlugin();
  await fireToolBefore(hooks, toolEvent("shell", { command: "git commit -m 'orchestrator direct'" }, { agent: "orchestrator" }));
  await fireToolBefore(hooks, toolEvent("shell", { command: "git commit -m 'unknown agent'" }));
});

test("degraded host: no ctx.tool domain -> setup survives, rules inactive", async () => {
  const hooks = { session: {}, permission: {} };
  const ctx = {
    location: { directory: "/repo" },
    session: {
      hook: async (name, cb) => {
        (hooks.session[name] ??= []).push(cb);
      },
    },
    permission: {
      hook: async (name, cb) => {
        (hooks.permission[name] ??= []).push(cb);
      },
    },
    // NOTE: no ctx.tool at all.
  };
  for (const k of ['FLEET_MACHINES_PLUGIN', 'FLEET_WAKE_PLUGIN', 'FLEET_ATTRIB_PLUGIN', 'FLEET_HANDOFF_PLUGIN', 'FLEET_BUSY_WAIT_PLUGIN', 'FLEET_DOCS_GUARD_PLUGIN', 'FLEET_WORKER_PLUGIN']) process.env[k] = "0";
  delete process.env.FLEET_GUARD_PLUGIN;
  const plugin = await loadPlugin();
  await plugin.setup(ctx); // must not throw
  // Session-side still works (agent learning / reminder path alive).
  const event = ctxEvent("designer", "ses_deg");
  for (const h of hooks.session["context"] ?? []) await h(event);
});

// ── Delegation hardening (fleet-work-rules §Delegation) ──
// Self-heal: a misused subagent sessionID is stripped, call proceeds.
// Deny: a primary creating/moving sessions via Code Mode execute is refused.

test("subagent + OWN sessionID -> stripped (self-heal), call proceeds, drift logged", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  const event = toolEvent(
    "subagent",
    { agent: "cloud-explorer", prompt: "review", sessionID: "ses_x" },
    { agent: "cloud", sessionID: "ses_x" },
  );
  await fireToolBefore(hooks, event); // must NOT throw
  assert.equal(event.input.sessionID, undefined, "own sessionID stripped");
  const recs = await driftRecords();
  assert.ok(
    recs.some((r) => r.kind === "delegation-selfheal"),
    "delegation-selfheal tripwire logged",
  );
});

test("subagent + placeholder sessionID (ses_new / sese) -> stripped", async () => {
  const { hooks } = await freshPlugin();
  const e1 = toolEvent("subagent", { agent: "cloud-oracle", sessionID: "ses_new" }, { agent: "cloud" });
  await fireToolBefore(hooks, e1);
  assert.equal(e1.input.sessionID, undefined);
  const e2 = toolEvent("subagent", { agent: "cloud-oracle", sessionID: "sese" }, { agent: "cloud" });
  await fireToolBefore(hooks, e2);
  assert.equal(e2.input.sessionID, undefined);
});

test("subagent + well-formed CHILD sessionID (parent === caller) -> preserved", async () => {
  const { hooks } = await freshPlugin({ parentID: "ses_x" });
  const sid = "ses_d2e7d0dc5ffdkWmUigLLIk7nu7";
  const event = toolEvent("subagent", { agent: "cloud-explorer", sessionID: sid }, { agent: "cloud", sessionID: "ses_x" });
  await fireToolBefore(hooks, event);
  assert.equal(event.input.sessionID, sid, "resumable child id preserved");
});

test("subagent + well-formed FOREIGN id (parent !== caller) -> stripped", async () => {
  const { hooks } = await freshPlugin({ parentID: "ses_other" });
  const sid = "ses_d2e7d0dc5ffdkWmUigLLIk7nu7";
  const event = toolEvent("subagent", { agent: "cloud-explorer", sessionID: sid }, { agent: "cloud", sessionID: "ses_x" });
  await fireToolBefore(hooks, event);
  assert.equal(event.input.sessionID, undefined, "foreign id stripped");
});

test("subagent + well-formed id that does NOT resolve -> stripped", async () => {
  const { hooks } = await freshPlugin({ getThrows: true });
  const sid = "ses_d2dcfbf49ffGJqgvlL3274fPZ"; // real-format, but gone
  const event = toolEvent("subagent", { agent: "cloud-explorer", sessionID: sid }, { agent: "cloud", sessionID: "ses_x" });
  await fireToolBefore(hooks, event);
  assert.equal(event.input.sessionID, undefined, "unresolvable id stripped");
});

test("subagent + no sessionID -> untouched, no throw", async () => {
  const { hooks } = await freshPlugin();
  const event = toolEvent("subagent", { agent: "cloud-explorer", prompt: "x" }, { agent: "cloud" });
  await fireToolBefore(hooks, event);
  assert.equal(event.input.sessionID, undefined);
});

test("orchestrator + execute session.create -> deny + session-deny tripwire", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent(
          "execute",
          { code: "return await tools.opencode.session.create({title:'x',directory:'/repo'});" },
          { agent: "orchestrator" },
        ),
      ),
    /delegate with the subagent tool/,
  );
  const recs = await driftRecords();
  assert.ok(recs.some((r) => r.kind === "session-deny"), "session-deny logged");
});

test("cloud + execute session.move -> deny", async () => {
  const { hooks } = await freshPlugin();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("execute", { code: "await tools.opencode.session.move({directory:'/repo'});" }, { agent: "cloud" }),
      ),
    /delegate with the subagent tool/,
  );
});

test("lane (fixer) + execute session.create -> deny (all agents)", async () => {
  const { hooks } = await freshPlugin();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("execute", { code: "await tools.opencode.session.create({title:'x'});" }, { agent: "fixer" }),
      ),
    /delegate with the subagent tool/,
  );
});

test("cloud-oracle child + execute session.create -> deny (stray regression)", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent(
          "execute",
          {
            code: "const r=await tools.opencode.session.create({directory:'/repo',title:'L2 read-only code review',agent:'code-review',prompt:'x'}); return r;",
          },
          { agent: "cloud-oracle" },
        ),
      ),
    /delegate with the subagent tool/,
  );
  const recs = await driftRecords();
  assert.ok(
    recs.some((r) => r.kind === "session-deny" && r.agent === "cloud-oracle"),
    "session-deny logged for cloud-oracle",
  );
});

test("cloud-council + execute session.prompt -> deny (all agents)", async () => {
  const { hooks } = await freshPlugin();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("execute", { code: "await tools.opencode.session.prompt({sessionID:'ses_x'});" }, { agent: "cloud-council" }),
      ),
    /delegate with the subagent tool/,
  );
});

test("orchestrator + execute WITHOUT session mgmt -> allowed", async () => {
  const { hooks } = await freshPlugin();
  await fireToolBefore(
    hooks,
    toolEvent("execute", { code: "return await tools.search({query:'x'});" }, { agent: "orchestrator" }),
  );
});

test("orchestrator + execute session mgmt, UNKNOWN agent -> fails open (tripwire)", async () => {
  const { hooks } = await freshPlugin();
  await clearDrift();
  const event = toolEvent("execute", { code: "await tools.opencode.session.create({});" });
  event.agent = undefined;
  await fireToolBefore(hooks, event); // no throw
  const recs = await driftRecords();
  assert.ok(
    recs.some((r) => r.kind === "unknown-agent"),
    "unknown-agent tripwire logged",
  );
});

// The delegation tool is intercepted via tool.transform (not execute.before).
test("transform wrapper: own sessionID -> stripped before the tool runs", async () => {
  const { hooks } = await freshPlugin();
  const tool = delegationTool(hooks);
  const res = await tool.execute(
    { agent: "cloud-explorer", prompt: "review", sessionID: "ses_x" },
    { sessionID: "ses_x" },
  );
  assert.equal(res.input.sessionID, undefined, "own id stripped");
});

test("transform wrapper: placeholder sessionID -> stripped", async () => {
  const { hooks } = await freshPlugin();
  const tool = delegationTool(hooks);
  const res = await tool.execute(
    { agent: "cloud-oracle", sessionID: "ses_new" },
    { sessionID: "ses_x" },
  );
  assert.equal(res.input.sessionID, undefined);
});

test("transform wrapper: real CHILD sessionID -> preserved", async () => {
  const { hooks } = await freshPlugin({ parentID: "ses_x" });
  const tool = delegationTool(hooks);
  const sid = "ses_d2e7d0dc5ffdkWmUigLLIk7nu7";
  const res = await tool.execute(
    { agent: "cloud-explorer", sessionID: sid },
    { sessionID: "ses_x" },
  );
  assert.equal(res.input.sessionID, sid, "resumable child id preserved");
});

// ── Review round 1 fixes ──

test("transform wrapper: also registered under the `task` alias", async () => {
  const { hooks } = await freshPlugin();
  const tool = delegationTool(hooks, "task");
  assert.equal(typeof tool?.execute, "function", "task wrapper registered");
  const res = await tool.execute(
    { agent: "cloud-oracle", sessionID: "ses_new" },
    { sessionID: "ses_x" },
  );
  assert.equal(res.input.sessionID, undefined, "task wrapper strips too");
});

test("transform wrapper: foreign well-formed id -> stripped", async () => {
  const { hooks } = await freshPlugin({ parentID: "ses_other" });
  const tool = delegationTool(hooks);
  const sid = "ses_d2e7d0dc5ffdkWmUigLLIk7nu7";
  const res = await tool.execute(
    { agent: "cloud-explorer", sessionID: sid },
    { sessionID: "ses_x" },
  );
  assert.equal(res.input.sessionID, undefined, "foreign id stripped at transform");
});

test("transform wrapper: no session.get -> well-formed id stripped", async () => {
  const { hooks } = await freshPlugin({ noGet: true });
  const tool = delegationTool(hooks);
  const sid = "ses_d2e7d0dc5ffdkWmUigLLIk7nu7";
  const res = await tool.execute(
    { agent: "cloud-explorer", sessionID: sid },
    { sessionID: "ses_x" },
  );
  assert.equal(res.input.sessionID, undefined, "unverifiable id stripped");
});

test("self-heal: no session.get capability -> well-formed id stripped (fail-closed)", async () => {
  const { hooks } = await freshPlugin({ noGet: true });
  const sid = "ses_d2e7d0dc5ffdkWmUigLLIk7nu7"; // shape-valid
  const event = toolEvent("subagent", { agent: "cloud-explorer", sessionID: sid }, { agent: "cloud", sessionID: "ses_x" });
  await fireToolBefore(hooks, event);
  assert.equal(event.input.sessionID, undefined, "unverifiable id stripped");
});

test("orchestrator + execute bracket session['create'] -> deny", async () => {
  const { hooks } = await freshPlugin();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("execute", { code: `await tools.opencode.session["create"]({title:'x'});` }, { agent: "orchestrator" }),
      ),
    /delegate with the subagent tool/,
  );
});

test("orchestrator + execute fully-bracketed tools['opencode']['session']['create'] -> deny", async () => {
  const { hooks } = await freshPlugin();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("execute", { code: `await tools["opencode"]["session"]["create"]({});` }, { agent: "cloud" }),
      ),
    /delegate with the subagent tool/,
  );
});

test("orchestrator + execute session.prompt -> deny", async () => {
  const { hooks } = await freshPlugin();
  await assert.rejects(
    () =>
      fireToolBefore(
        hooks,
        toolEvent("execute", { code: `await tools.opencode.session.prompt({sessionID:'ses_x'});` }, { agent: "orchestrator" }),
      ),
    /delegate with the subagent tool/,
  );
});
