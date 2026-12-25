// fleet-docs-guard harness — stubs the opencode plugin API and the two env
// seams (FORBIDDEN_TERMS_LIST + FLEET_DOCS_GUARD_DRIFT_LOG), loads the plugin
// fresh per test (data: URL import — the plugins are .js without a package.json
// type field, and data: URLs are always ESM), and asserts the leak guard /
// structure / completion-nudge / stale-ticket behaviour across every tier.
//
// Run: node --test dotfiles/.config/opencode/tests/fleet-docs-guard.harness.test.mjs
// (or from this dir: node --test)
//
// PRIVACY: this file lives under tier1 (~/.scripts/**, GitHub-safe) and MUST
// NEVER embed a raw forbidden-term literal (that would be a Tier-1 leak and a
// maintenance blocker once the leak guard is active). All leak/boundary tests
// therefore run against a SYNTHETIC forbidden-terms list (terms `zeta`/`kappa`)
// supplied via the plugin's FORBIDDEN_TERMS_LIST env override. The synthetic
// terms exercise the SAME semantics the real list relies on: case-insensitive
// matching; alphanumeric-only word boundaries ((?<![A-Za-z0-9])term(?![A-Za-z0-9]))
// so `_`/punctuation act as separators; and a term never fires inside a longer
// word. ONE test loads the REAL ~/.scripts/dotfiles/fleet/forbidden-terms via
// the default path (no env override) and asserts only that it PARSES (list
// non-empty, regex builds, no throw) — never asserting on or embedding contents.
//
// Structure mirrors the fleet-attrib lane harness (stub ctx, per-scenario
// fresh plugin instance, counted assertions). The plugin registers its hooks on
// the TOOL namespace bus (ctx.tool.hook("execute.before"|"execute.after")), so
// makeCtx captures both ctx.tool.hook and ctx.session.hook.

import { test, after } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { mkdtempSync, writeFileSync, readFileSync, rmSync, existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { tmpdir, homedir } from "node:os";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const PLUGINS = path.join(here, "..", "plugins");
const GUARD = path.join(PLUGINS, "fleet.js");
// The real list path (the plugin's DEFAULT_TERMS_LIST) — used ONLY by the
// parse test below, which never asserts on its contents.
const REAL_TERMS_LIST = path.join(homedir(), ".scripts/dotfiles/fleet/forbidden-terms");

// The plugin logs by design (console.error); keep harness output to assertions.
const realError = console.error;
console.error = () => {};

// ---------------------------------------------------------------- temp workspace
const workdir = mkdtempSync(path.join(tmpdir(), "fdg-harness-"));
const driftLog = path.join(workdir, "drift.log");
const termsList = path.join(workdir, "forbidden-terms");
// SYNTHETIC forbidden list — NO real forbidden terms. These two terms exercise
// the gate semantics (case-insensitive; alphanumeric-only boundaries; `_`/
// punctuation as separators; never inside a longer word).
writeFileSync(
  termsList,
  "# fleet-docs-guard harness SYNTHETIC list (no real terms)\n" +
    "# semantics: case-insensitive; (?<![A-Za-z0-9])term(?![A-Za-z0-9]);\n" +
    "#           _ / punctuation are separators; no match inside a longer word.\n" +
    "zeta\nkappa\n",
  "utf8",
);
// Missing-list path for the config-error scenario.
const missingList = path.join(workdir, "does-not-exist-terms");

// Point the plugin's env seams at the temp files (read at call time by the
// plugin; set once here, overridden per-test where needed).
process.env.FLEET_DOCS_GUARD_DRIFT_LOG = driftLog;
process.env.FORBIDDEN_TERMS_LIST = termsList;

// ---------------------------------------------------------------- plugin loading
// A unique trailing comment per load: identical data: URLs hit Node's module
// cache (one shared instance), which would leak module state (cachedList /
// todoEdited / nudged) across tests. Distinct source -> distinct instance.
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
        (hooks[`session:${name}`] ??= []).push(cb);
      },
    },
  };
  return { ctx, hooks };
}

async function freshPlugin() {
  // Only docs-guard on: every other feature off.
  for (const k of ["FLEET_MACHINES_PLUGIN", "FLEET_WAKE_PLUGIN", "FLEET_GUARD_PLUGIN", "FLEET_ATTRIB_PLUGIN", "FLEET_HANDOFF_PLUGIN", "FLEET_BUSY_WAIT_PLUGIN", "FLEET_WORKER_PLUGIN"]) process.env[k] = "0";
  delete process.env.FLEET_DOCS_GUARD_PLUGIN;
  const { ctx, hooks } = makeCtx();
  const plugin = await loadPlugin(GUARD);
  await plugin.setup(ctx);
  return { ctx, hooks };
}

// ---------------------------------------------------------------- drift log
function readDrift() {
  if (!existsSync(driftLog)) return [];
  return readFileSync(driftLog, "utf8")
    .split("\n")
    .filter(Boolean)
    .map((l) => JSON.parse(l));
}
function clearDrift() {
  writeFileSync(driftLog, "");
}
function kinds(drift) {
  return drift.map((d) => d.kind);
}

// ---------------------------------------------------------------- hook firing
// Before hook: capture a throw (deny) without aborting the test.
async function fireBefore(hooks, event) {
  let threw = false;
  let error = null;
  for (const h of hooks["tool:execute.before"] ?? []) {
    try {
      await h(event);
    } catch (e) {
      threw = true;
      error = e;
    }
  }
  return { threw, error };
}
// After hook: returns the (possibly mutated) event.
async function fireAfter(hooks, event) {
  for (const h of hooks["tool:execute.after"] ?? []) await h(event);
  return event;
}

// Event builders (mirror the runtime shapes documented in the plugin header).
const writeEvent = (p, content, sessionID = "ses_t") => ({
  tool: "write",
  sessionID,
  callID: "call_1",
  input: { path: p, content },
});
const editEvent = (p, newString, sessionID = "ses_t") => ({
  tool: "edit",
  sessionID,
  callID: "call_1",
  input: { path: p, oldString: "old", newString },
});
const patchEvent = (patchText, sessionID = "ses_t") => ({
  tool: "patch",
  sessionID,
  callID: "call_1",
  input: { patchText },
});
// An after event for a write, with an annotatable result.
const afterWriteEvent = (p, content, sessionID = "ses_t", output = "") => ({
  tool: "write",
  sessionID,
  callID: "call_1",
  input: { path: p, content },
  status: "completed",
  result: { output, content: [], metadata: {} },
});

const HOME = homedir();
const T1 = (rel) => path.join(HOME, ".scripts", rel); // tier1 (GitHub-safe)
const T2 = (rel) => path.join(HOME, "projects", rel); // tier2 (owner-private)
const AMBIG = "/var/tmp/fdg-ambiguous-target.md"; // neither tier

// ---------------------------------------------------------------- tests

test("plugin shape: id fleet-docs-guard, registers execute.before + execute.after tool hooks", async () => {
  const { hooks } = await freshPlugin();
  assert.equal((await loadPlugin(GUARD)).id, "fleet");
  assert.ok(hooks["tool:execute.before"]?.length === 1, "execute.before tool hook registered");
  assert.ok(hooks["tool:execute.after"]?.length === 1, "execute.after tool hook registered");
  // Not registered on the session bus (tool hooks live on the tool namespace).
  assert.ok(!hooks["session:execute.before"], "no session:execute.before");
});

test("leak guard: a synthetic term on a Tier-1 path is DENIED (throws) + leak-deny tripwire", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  const { threw, error } = await fireBefore(hooks, writeEvent(T1("docs/x.md"), "the zeta settled in"));
  assert.ok(threw, "expected a throw (deny) for a Tier-1 forbidden term");
  assert.match(error.message, /Tier-1 \(GitHub-safe\) surface/);
  assert.match(error.message, /forbidden term\(s\) detected: zeta/);
  assert.match(error.message, /constitution Art\. 7/);
  const drift = readDrift();
  assert.ok(kinds(drift).includes("leak-deny"), "leak-deny tripwire logged");
});

test("leak guard: the SAME term on a Tier-2 path is ALLOWED (no throw, no tripwire)", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  const { threw } = await fireBefore(
    hooks,
    writeEvent(T2("demo-org/demo-app/notes.md"), "the zeta settled in"),
  );
  assert.equal(threw, false, "Tier-2 must never be denied");
  assert.deepEqual(readDrift(), [], "no tripwire for a clean Tier-2 write");
});

test("leak guard: a clean term on Tier-1 is ALLOWED", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  const { threw } = await fireBefore(hooks, writeEvent(T1("docs/clean.md"), "hello world, nothing flagged"));
  assert.equal(threw, false);
  assert.deepEqual(readDrift(), []);
});

test("leak guard: matching is case-insensitive (ZETA / Zeta on Tier-1 denied)", async () => {
  for (const content of ["this is ZETA content", "a Zeta token"]) {
    clearDrift();
    const { hooks } = await freshPlugin();
    const { threw, error } = await fireBefore(hooks, writeEvent(T1("docs/x.md"), content));
    assert.ok(threw, `${JSON.stringify(content)} should match term 'zeta' case-insensitively`);
    assert.match(error.message, /forbidden term\(s\) detected: zeta/i);
  }
});

test("boundary: a term matches ONLY on alphanumeric word boundaries (gate semantics)", async () => {
  // [content, shouldMatch] — mirrors the real-term boundary cases on synthetic terms.
  const cases = [
    ["a zeta here", true], // standalone
    ["ZETA", true], // case-insensitive
    ["(zeta)", true], // punctuation is a separator
    ["zeta_points", true], // `_` is a separator (embedded form caught)
    ["zeta-cool", true], // `-` at a term edge is a separator
    ["ze-ta", false], // a hyphen INSIDE the literal breaks the match (gate matches literal terms)
    ["zetab", false], // trailing alphanumeric -> no match
    ["myzeta", false], // leading alphanumeric -> no match
    ["zetaful", false], // trailing alphanumeric -> no match
    ["kappaberry", false], // second term, trailing alphanumeric -> no match
  ];
  for (const [content, shouldMatch] of cases) {
    clearDrift();
    const { hooks } = await freshPlugin();
    const { threw } = await fireBefore(hooks, writeEvent(T1("docs/b.md"), content));
    assert.equal(threw, shouldMatch, `content ${JSON.stringify(content)} should ${shouldMatch ? "MATCH" : "NOT match"}`);
    if (!shouldMatch) assert.deepEqual(readDrift(), [], `no tripwire for non-matching ${JSON.stringify(content)}`);
  }
});

test("leak guard: multiple detected terms are all reported (dedup + join)", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  const { threw, error } = await fireBefore(hooks, writeEvent(T1("docs/multi.md"), "a zeta and a KAPPA here"));
  assert.ok(threw);
  assert.match(error.message, /forbidden term\(s\) detected: zeta, kappa/);
});

test("leak guard: edit tool scans newString (a scrub that REMOVES a term is allowed)", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  // Removing a forbidden term (newString clean) on Tier-1 -> allowed.
  const scrub = await fireBefore(hooks, editEvent(T1("docs/x.md"), "clean replacement"));
  assert.equal(scrub.threw, false, "an edit whose newString is clean must not be denied");
  // Introducing a forbidden term via edit newString on Tier-1 -> denied.
  const leak = await fireBefore(hooks, editEvent(T1("docs/x.md"), "now with zeta"));
  assert.equal(leak.threw, true);
});

test("leak guard: patch tool scans ADDED lines only (a deletion of a term is allowed)", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  // Update File removing the term (the '-' line carries it) -> allowed.
  const del = patchEvent(
    [
      "*** Begin Patch",
      "*** Update File: " + T1("docs/x.md"),
      "@@",
      "-the zeta line",
      "+the clean line",
      "*** End Patch",
    ].join("\n"),
  );
  assert.equal((await fireBefore(hooks, del)).threw, false, "removing a term via patch must be allowed");

  // Add File introducing the term -> denied (same instance; no session-state dependency).
  clearDrift();
  const add = patchEvent(
    [
      "*** Begin Patch",
      "*** Add File: " + T1("docs/new.md"),
      "+secret zeta content",
      "*** End Patch",
    ].join("\n"),
  );
  const r = await fireBefore(hooks, add);
  assert.equal(r.threw, true, "adding a forbidden term via patch must be denied");
  assert.match(r.error.message, /forbidden term\(s\) detected: zeta/);
});

test("leak guard: a GIT-IGNORED tier1 path is ALLOWED (never pushed, not a leak surface); a COMMITTED tier1 path with the same term is still DENIED", async () => {
  // F3 regression pin. ~/.scripts/.slim/** (deepwork state) and
  // ~/.scripts/.scratch/** are GITIGNORED in the ~/.scripts repo — they are
  // never pushed, so they are NOT GitHub leak surfaces and a forbidden term in
  // them must be ALLOWED (consistent with Tier-2). The guard detects this via
  // `git check-ignore` (isGitIgnored). A COMMITTED tier1 path (not gitignored)
  // carrying the SAME synthetic term must STILL be denied (zero regression).
  // Synthetic term via the FORBIDDEN_TERMS_LIST override — no raw literal.
  // NOTE: tier1 is anchored to ~/.scripts/**, so this uses the real ~/.scripts
  // repo (the harness's tier1 anchor, same as the REAL-terms-list parse test)
  // and asserts its real .gitignore invariant (.slim/ + .scratch/ ignored;
  // docs/ committed). If git detection ever failed-open, the gitignored paths
  // below would be treated as Tier-1 and DENIED, failing threw===false.
  const { hooks } = await freshPlugin();

  // Git-ignored tier1 subtrees → allowed, no leak-deny tripwire.
  for (const rel of [
    ".slim/deepwork/fdg-gitignore-test/notes.md",
    ".scratch/fdg-gitignore-test/notes.md",
  ]) {
    clearDrift();
    const { threw } = await fireBefore(hooks, writeEvent(T1(rel), "the zeta settled in"));
    assert.equal(threw, false, `a git-ignored tier1 path (${rel}) must be ALLOWED`);
    assert.ok(
      !kinds(readDrift()).includes("leak-deny"),
      `no leak-deny tripwire for a git-ignored path (${rel})`,
    );
  }

  // A COMMITTED tier1 path (not gitignored) with the SAME term → still denied.
  clearDrift();
  const denied = await fireBefore(
    hooks,
    writeEvent(T1("docs/fdg-committed.md"), "the zeta settled in"),
  );
  assert.equal(denied.threw, true, "a committed tier1 path must STILL be denied");
  assert.match(denied.error.message, /forbidden term\(s\) detected: zeta/);
  assert.ok(kinds(readDrift()).includes("leak-deny"), "leak-deny tripwire for a committed path");
});

test("ambiguous path (neither tier) is ALLOWED + uncategorized-path tripwire", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  const { threw } = await fireBefore(hooks, writeEvent(AMBIG, "a zeta here"));
  assert.equal(threw, false, "an uncategorized path must fail-open (allow)");
  const drift = readDrift();
  assert.ok(kinds(drift).includes("uncategorized-path"), "uncategorized-path tripwire logged");
  assert.ok(!kinds(drift).includes("leak-deny"), "no leak-deny for an uncategorized path");
});

test("missing forbidden-terms list is ALLOWED (fail-open) + config-error tripwire", async () => {
  clearDrift();
  const prev = process.env.FORBIDDEN_TERMS_LIST;
  process.env.FORBIDDEN_TERMS_LIST = missingList; // nonexistent
  try {
    const { hooks } = await freshPlugin();
    const { threw } = await fireBefore(hooks, writeEvent(T1("docs/x.md"), "a zeta here"));
    assert.equal(threw, false, "a missing list must never brick the write (fail-open)");
    const drift = readDrift();
    assert.ok(kinds(drift).includes("config-error"), "config-error tripwire logged");
    assert.ok(!kinds(drift).includes("leak-deny"), "no deny when the list is missing");
  } finally {
    process.env.FORBIDDEN_TERMS_LIST = prev;
  }
});

test("empty forbidden-terms list is treated as a misconfig (fail-open + config-error)", async () => {
  clearDrift();
  const emptyList = path.join(workdir, "empty-terms");
  writeFileSync(emptyList, "# only a comment, no terms\n\n");
  const prev = process.env.FORBIDDEN_TERMS_LIST;
  process.env.FORBIDDEN_TERMS_LIST = emptyList;
  try {
    const { hooks } = await freshPlugin();
    const { threw } = await fireBefore(hooks, writeEvent(T1("docs/x.md"), "a zeta here"));
    assert.equal(threw, false);
    assert.ok(kinds(readDrift()).includes("config-error"), "empty list -> config-error tripwire");
  } finally {
    process.env.FORBIDDEN_TERMS_LIST = prev;
  }
});

test("REAL forbidden-terms list PARSES via the default path (no env override) — contents never asserted", async () => {
  clearDrift();
  const prev = process.env.FORBIDDEN_TERMS_LIST;
  delete process.env.FORBIDDEN_TERMS_LIST; // plugin falls back to DEFAULT_TERMS_LIST (the real file)
  try {
    assert.ok(existsSync(REAL_TERMS_LIST), `real list should exist at ${REAL_TERMS_LIST}`);
    const { hooks } = await freshPlugin();
    // Content is a SYNTHETIC token absent from the real list, so a successful
    // parse yields: no throw (regex built + scan ran) and NO config-error
    // (config-error is what a missing/empty list produces). These two
    // observables prove the real list parsed (non-empty) and its regexes built,
    // WITHOUT asserting on or embedding any real term.
    const { threw } = await fireBefore(hooks, writeEvent(T1("docs/real-parse.md"), "zeta"));
    assert.equal(threw, false, "real list parsed + synthetic content => no deny");
    const drift = readDrift();
    assert.ok(
      !kinds(drift).includes("config-error"),
      "no config-error => the real list is non-empty and its regexes built (it PARSED)",
    );
  } finally {
    process.env.FORBIDDEN_TERMS_LIST = prev;
  }
});

test("structure: a >40-line progress.md tripwires structure-violation (NOT a deny)", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  const p = T1(".slim/deepwork/structure-test/progress.md");
  const lines = ["status: active"];
  for (let i = 0; i < 44; i++) lines.push(`line ${i}: neutral filler`);
  const content = lines.join("\n");
  // Before (leak guard) must NOT throw (clean content; soft structure is after-only).
  const before = await fireBefore(hooks, writeEvent(p, content));
  assert.equal(before.threw, false, "structure is a soft tripwire, never a deny");
  const after = await fireAfter(hooks, afterWriteEvent(p, content));
  const drift = readDrift();
  assert.ok(kinds(drift).includes("structure-violation"), "structure-violation tripwire logged");
  assert.ok(
    drift.some((d) => d.kind === "structure-violation" && /45 lines \(> 40\)/.test(d.detail)),
    "detail names the line-count breach",
  );
  assert.equal(after.input.path, p, "after hook does not mutate the write");
});

test("structure: a tombstone (>15 lines) tripwires structure-violation", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  const p = T2("test-repo/.slim/deepwork/tomb/progress.md");
  const lines = ["status: completed"];
  for (let i = 0; i < 19; i++) lines.push(`line ${i}: neutral filler`);
  const content = lines.join("\n");
  await fireAfter(hooks, afterWriteEvent(p, content, "ses_tomb", "done"));
  const drift = readDrift();
  assert.ok(kinds(drift).includes("structure-violation"), "structure-violation tripwire logged");
  assert.ok(
    drift.some((d) => d.kind === "structure-violation" && /tombstone.*20 lines \(> 15\)/.test(d.detail)),
    "detail names the tombstone line-count breach",
  );
});

test("structure: progress.md missing a 'status:' first line tripwires", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  const p = T2("test-repo/.slim/deepwork/nostatus/progress.md");
  await fireAfter(hooks, afterWriteEvent(p, "# just a heading\nsome body", "ses_ns"));
  const drift = readDrift();
  assert.ok(
    drift.some((d) => d.kind === "structure-violation" && /first line is not 'status:'/.test(d.detail)),
    "missing status: key tripwires",
  );
});

test("structure: a router head missing status:/slug: tripwires; a well-formed one does not", async () => {
  // Malformed router head.
  clearDrift();
  let { hooks } = await freshPlugin();
  const bad = path.join(HOME, ".scripts", ".slim", "deepwork", "ses_abc123.md");
  await fireAfter(hooks, afterWriteEvent(bad, "status: active\n", "ses_rh"));
  assert.ok(
    readDrift().some((d) => d.kind === "structure-violation" && /missing 'slug:' key/.test(d.detail)),
    "router head missing slug: tripwires",
  );
  // Well-formed router head.
  clearDrift();
  ({ hooks } = await freshPlugin());
  const good = path.join(HOME, ".scripts", ".slim", "deepwork", "ses_def456.md");
  await fireAfter(hooks, afterWriteEvent(good, "status: active\nslug: my-task\n", "ses_rh2"));
  assert.equal(readDrift().filter((d) => d.kind === "structure-violation").length, 0);
});

test("structure: non-deepwork writes are never structure-checked", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  // A 100-line file OUTSIDE .slim/deepwork -> no structure violation.
  const lines = ["status: active"];
  for (let i = 0; i < 99; i++) lines.push(`line ${i}`);
  await fireAfter(hooks, afterWriteEvent(T2("test-repo/src/long.md"), lines.join("\n"), "ses_nd"));
  assert.equal(readDrift().filter((d) => d.kind === "structure-violation").length, 0);
});

test("completion nudge: a tombstone write annotates the result output (once per session)", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  const p = T2("test-repo/.slim/deepwork/pass/progress.md");
  const tomb = "status: completed\noutcome: done\n";
  const sid = "ses_nudge";
  // First tombstone -> reminder appended to the tool result output.
  const ev1 = await fireAfter(hooks, afterWriteEvent(p, tomb, sid, "wrote progress"));
  assert.match(ev1.result.output, /wrote progress/);
  assert.match(ev1.result.output, /Pass end: update TODO\.md tickets/);
  assert.match(ev1.result.output, /flip the router head to `status: completed`/);
  // Second tombstone in the SAME session -> NOT re-annotated (once per session).
  const ev2 = await fireAfter(hooks, afterWriteEvent(p, tomb, sid, "wrote again"));
  assert.equal(ev2.result.output, "wrote again", "nudge fires once per session");
  // A DIFFERENT session gets its own nudge.
  const ev3 = await fireAfter(hooks, afterWriteEvent(p, tomb, "ses_other", ""));
  assert.match(ev3.result.output, /Pass end: update TODO\.md tickets/);
});

test("completion nudge: a non-tombstone progress write does NOT nudge", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  const p = T2("test-repo/.slim/deepwork/pass/progress.md");
  const ev = await fireAfter(hooks, afterWriteEvent(p, "status: active\nworking...\n", "ses_x", ""));
  assert.equal(ev.result.output, "", "no nudge for a non-completed progress write");
});

test("stale-ticket: a tombstone with NO prior TODO edit tripwires stale-ticket", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  const p = T2("test-repo/.slim/deepwork/pass/progress.md");
  const sid = "ses_stale";
  await fireAfter(hooks, afterWriteEvent(p, "status: completed\noutcome: done\n", sid, "done"));
  const drift = readDrift();
  assert.ok(kinds(drift).includes("stale-ticket"), "stale-ticket tripwire when no TODO edit was seen");
});

test("stale-ticket: a tombstone AFTER a TODO.md edit does NOT tripwire", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  const sid = "ses_fresh";
  // Edit a TODO ticket file first (before hook tracks it for the session).
  await fireBefore(hooks, writeEvent(T2("test-repo/TODO.md"), "- [x] ticket done\n", sid));
  clearDrift(); // isolate: the TODO write itself logs nothing; clear then fire the tombstone
  const p = T2("test-repo/.slim/deepwork/pass/progress.md");
  await fireAfter(hooks, afterWriteEvent(p, "status: completed\noutcome: done\n", sid, "done"));
  const drift = readDrift();
  assert.ok(!kinds(drift).includes("stale-ticket"), "no stale-ticket when a TODO edit was seen this session");
});

test("stale-ticket: TODO tracking is per-session (another session's edit does not clear it)", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  // Session A edits TODO.
  await fireBefore(hooks, writeEvent(T2("repoA/TODO.md"), "- [x] a\n", "ses_A"));
  // Session B (no TODO edit) ends a pass -> stale-ticket fires for B.
  const p = T2("repoB/.slim/deepwork/pass/progress.md");
  await fireAfter(hooks, afterWriteEvent(p, "status: completed\n", "ses_B", "done"));
  const stale = readDrift().filter((d) => d.kind === "stale-ticket");
  assert.equal(stale.length, 1, "exactly one stale-ticket (session B)");
  assert.equal(stale[0].sessionID, "ses_B");
});

test("fail-open: a malformed event never throws into the session", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  // Malformed before/after events: no throw.
  await fireBefore(hooks, {});
  await fireBefore(hooks, { tool: "write", input: null });
  await fireBefore(hooks, { tool: "write", input: { path: 123, content: null } });
  await fireAfter(hooks, {});
  await fireAfter(hooks, { tool: "write", input: { path: T1("docs/x.md") } });
  // A non-editing tool is ignored.
  const r = await fireBefore(hooks, { tool: "bash", sessionID: "s", input: { command: "echo zeta" } });
  assert.equal(r.threw, false, "non-editing tools are never scanned/denied");
});

test("leak-deny tripwire carries sessionID + tool + detail (report-shape contract)", async () => {
  clearDrift();
  const { hooks } = await freshPlugin();
  await fireBefore(hooks, writeEvent(T1("docs/x.md"), "zeta", "ses_shape"));
  const rec = readDrift().find((d) => d.kind === "leak-deny");
  assert.ok(rec, "leak-deny record present");
  assert.equal(rec.sessionID, "ses_shape");
  assert.equal(rec.tool, "write");
  assert.ok(typeof rec.ts === "string" && rec.ts.length > 0, "ts is an ISO string");
  assert.ok(typeof rec.detail === "string" && rec.detail.length > 0, "detail present");
});

after(() => {
  console.error = realError;
  rmSync(workdir, { recursive: true, force: true });
});