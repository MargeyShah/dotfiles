// fleet: the fleet's opencode plugins in ONE extensible file — machine
// roster + wake-on-dispatch (fleet-machines), LLM-host wake-before-dispatch
// + retry rescue (fleet-wake), guard deny/rules + stack reminders
// (fleet-guard), model-host error attribution (fleet-attrib), LLM-tier
// handoff directives (fleet-handoff), Basalt busy-wait pause (basalt-busy-
// wait), docs tier leak/structure guards (fleet-docs-guard), and the opt-in
// plugin worker (machine-worker).
//
// Feature flags (read at setup() time; default ON except the worker):
//   FLEET_MACHINES_PLUGIN=0  disable roster context hook + execute.before
//   FLEET_WAKE_PLUGIN=0      disable model.request + retry hooks
//   FLEET_GUARD_PLUGIN=0     disable guard deny/rules + reminders
//   FLEET_ATTRIB_PLUGIN=0    disable model-host attribution
//   FLEET_HANDOFF_PLUGIN=0   disable handoff / llm-pause directives
//   FLEET_BUSY_WAIT_PLUGIN=0 disable Basalt busy-wait pause
//   FLEET_DOCS_GUARD_PLUGIN=0 disable docs tier leak/structure guards
//   FLEET_WORKER_PLUGIN=1    enable the worker (default OFF — two workers
//                            on one peer key flap the link)
// WAKE_API_URL overrides the wake-api base URL (default
// http://192.168.0.2:8086, Pistachio — same as dotfiles/zsh/wol.zsh).
//
// Managed config: ~/.config/opencode/fleet.json (written by
// ensure_fleet_config in setup/lib.sh; schema: {role, home_url,
// wake_api_url, aliases[], features{}}). Read once at setup(), cached
// module-level, fail-open to the hardcoded defaults on missing/malformed
// JSON. Precedence: env (WAKE_API_URL, FLEET_*_PLUGIN) > fleet.json >
// hardcoded defaults. role is "home" (serve host, e.g. Pistachio) or
// "client" (paired worker peer) — stored in module-level FLEET_ROLE and
// logged once at setup() when a fleet.json was read; worker behaviour is
// unchanged (still FLEET_WORKER_PLUGIN / features.worker gated).
//
// Fail-open ethos: a dead wake-api never bricks a session. Every probe /
// wake / roster render is wrapped, hooks always return normally, and the
// worker logs once and stays idle when machines.json is unreadable. The
// model.request / retry hooks are the one exception by design: wake is
// awaited so dispatch blocks until the host confirms up (or ensureAwake
// honestly gives up and the retry hook rescues connection-type failures).
//
// Shared wake state (module-global, host-wide — every session on this box
// shares it): one up-cache (60s) + one single-flight wake map + one roster
// cache (45s) serve BOTH the machines and wake features, so a wake fired
// by one feature warms the other. Distinct semantics are kept distinct:
// the roster cache (45s) is not the up-cache (60s); wakeAlias() does no
// up-cache check itself (its caller probes first, then wakes), while
// ensureAwake() checks the up-cache before POSTing; neither collapses into
// a busy-until concept — fleet-wake has none (busyUntil lives in
// basalt-busy-wait, a sibling, not merged here).
//
// Extensibility: add a feature = one section + one FLEET_* flag + harness
// cases. Sections below: shared wake-api helpers, machines, wake, worker.
// Module importable with no side effects (no top-level fetch / timers /
// file reads — the worker's seed/config reads are lazy, in ensureInit()).
//
// wake-api contract:
//   GET  /status/<alias> -> {alias, probe: {ok, ...}, ...}
//   POST /wake/<alias>   -> 200 {status:"already-up"|"up", ...}
import crypto from "node:crypto";
import os from "node:os";
import { homedir, hostname } from "node:os";
import { readFileSync, appendFileSync, writeFileSync, lstatSync, readdirSync, mkdirSync, rmSync, renameSync, existsSync } from "node:fs";
import { spawn, spawnSync } from "node:child_process";
import path from "node:path";
import { dirname } from "node:path";

// --- shared wake-api state -------------------------------------------------

// Aliases are hardcoded verbatim (case matters: "Pine") from the top-level
// keys of ~/docker/stacks/wake-api/registry.json. Plugins must be
// self-contained: Windows hosts get config COPIES without ~/docker, so the
// registry file is not read at runtime — fleet.json's aliases (when present)
// replace this default list at setup().
const DEFAULT_ALIASES = ["element-windows", "cashew", "Pine", "element"];
const DEFAULT_FEATURES = {
  machines: true,
  wake: true,
  guard: true,
  attrib: true,
  handoff: true,
  busy_wait: true,
  docs_guard: true,
  worker: false,
};
let activeAliases = [...DEFAULT_ALIASES];
let configuredWakeApiUrl = "http://192.168.0.2:8086"; // Pistachio
let configuredFeatures = { ...DEFAULT_FEATURES };
let FLEET_ROLE = "home"; // "home" | "client" (fleet.json role; default home)
let fleetConfigLoaded = false;
let fleetConfigRead = false; // true only when a fleet.json parsed OK

const escapeRegExpEarly = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
function buildAliasForms(aliases) {
  const formToAlias = new Map();
  for (const alias of aliases) {
    formToAlias.set(alias, alias);
    formToAlias.set(alias.toLowerCase(), alias);
  }
  const matchForms = [...formToAlias.keys()].sort((a, b) => b.length - a.length);
  return {
    formToAlias,
    matchForms,
    // `:/` or `:~/` — a rewritten bare-alias workdir (`pine:~/projects/...`)
    // must still wake-dispatch like any other machine path.
    pattern: "(^|[\\s\"'`(=:])(" + matchForms.map(escapeRegExpEarly).join("|") + "):(?:/|~)",
  };
}
let aliasForms = buildAliasForms(activeAliases);

function loadFleetConfig() {
  if (fleetConfigLoaded) return;
  fleetConfigLoaded = true;
  try {
    const parsed = JSON.parse(
      readFileSync(`${os.homedir()}/.config/opencode/fleet.json`, "utf8"),
    );
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return;
    fleetConfigRead = true;
    if (typeof parsed.wake_api_url === "string" && parsed.wake_api_url.trim()) {
      configuredWakeApiUrl = parsed.wake_api_url.trim();
    }
    if (Array.isArray(parsed.aliases)) {
      const aliases = [...new Set(parsed.aliases.filter((a) => typeof a === "string" && a))];
      if (aliases.length) {
        activeAliases = aliases;
        aliasForms = buildAliasForms(activeAliases);
      }
    }
    if (parsed.features && typeof parsed.features === "object" && !Array.isArray(parsed.features)) {
      for (const key of Object.keys(DEFAULT_FEATURES)) {
        if (typeof parsed.features[key] === "boolean") configuredFeatures[key] = parsed.features[key];
      }
    }
    if (parsed.role === "home" || parsed.role === "client") FLEET_ROLE = parsed.role;
  } catch {
    /* fail-open: missing / unreadable / malformed fleet.json -> defaults */
  }
}

function featureEnabled(key, envVar) {
  const raw = process.env[envVar];
  if (raw !== undefined) return key === "worker" ? raw === "1" : raw !== "0";
  return configuredFeatures[key];
}

// Every fleet LLM host that can serve model dispatch; providerID ->
// wake-api registry alias. Grows with the LLM hosts (tier-2 hosts sleep
// like tier 1 — the same wake machinery applies).
const PROVIDER_ALIASES = {
  "element-win-strata": "element-windows",
  "cashew-strata": "cashew",
};

const DEFAULT_WAKE_API = "http://192.168.0.2:8086"; // Pistachio
const ROSTER_CACHE_TTL_MS = 45_000;
const UP_CACHE_TTL_MS = 60_000;
const STATUS_TIMEOUT_MS = 2_000;
const WAKE_TIMEOUT_MS = 330_000; // server caps <=300s + 30s cushion

const RETRY_DELAY_MS = 15_000;
// Retry cap (physical attempts): retries are granted while event.attempt <=
// RETRY_CAP. First retry = attempt 2, so the last retry runs as physical
// attempt 6 -> 5 retries past the initial failure. Past the cap a genuinely
// dead host (or a down wake-api) surfaces the error instead of looping.
const RETRY_CAP = 6;

// Connection-type failures that mean "host may be asleep" — the same
// pattern basalt-busy-wait.js uses for host-down detection.
const HOST_DOWN = /ECONNREFUSED|ETIMEDOUT|EHOSTUNREACH|EHOSTDOWN|ENETUNREACH|fetch failed|socket hang up|other side closed|terminated/i;

// Read at call time (a service env change takes effect without re-import);
// trailing slashes stripped so base + "/status/..." composes cleanly.
const wakeBase = () =>
  (process.env.WAKE_API_URL || configuredWakeApiUrl || DEFAULT_WAKE_API).replace(/\/+$/, "");

const wakeLog = (...args) => console.error("[fleet-wake]", ...args);

// Module-global on purpose: host up/down state is host-wide, so every
// session on this box shares it.
let rosterCacheText = null;
let rosterCacheAt = 0;
const upSince = new Map(); // alias -> epoch ms last confirmed up
const wakeInflight = new Map(); // alias -> in-flight POST /wake promise

// --- shared wake-api helpers ----------------------------------------------

// POST /wake/<alias>, single-flight per alias (shared by both features).
// Caches up on 200. Never throws. `verbose` (fleet-wake's ensureAwake path)
// logs the answer; the machines path stays silent, as before.
async function wakeViaApi(alias, { verbose = false } = {}) {
  const existing = wakeInflight.get(alias);
  if (existing) return existing; // single-flight: join the in-flight wake
  const run = (async () => {
    const t0 = Date.now();
    try {
      const res = await fetch(`${wakeBase()}/wake/${encodeURIComponent(alias)}`, {
        method: "POST",
        signal: AbortSignal.timeout(WAKE_TIMEOUT_MS),
      });
      let body = null;
      try {
        body = await res.json();
      } catch {
        /* non-JSON body is fine — status code is the contract */
      }
      if (res.ok) {
        upSince.set(alias, Date.now());
        if (verbose)
          wakeLog(
            `wake ${alias}: ${body?.status ?? "ok"} (${Math.round((Date.now() - t0) / 1000)}s)`,
          );
        return true;
      }
      if (verbose)
        wakeLog(
          `wake ${alias}: wake-api answered HTTP ${res.status} (${body?.status ?? "no body"}) — proceeding without a confirmed wake`,
        );
      return false;
    } catch (err) {
      if (verbose)
        wakeLog(
          `wake ${alias}: wake-api unreachable or failed (${err?.message ?? err}) — proceeding without a confirmed wake`,
        );
      return false;
    }
  })();
  wakeInflight.set(alias, run);
  try {
    return await run;
  } finally {
    wakeInflight.delete(alias);
  }
}

// fleet-wake entry point: 60s up-cache first, then a (single-flight) wake.
// NEVER throws: an unreachable API or a 404/504 answer is an honest false.
async function ensureAwake(alias) {
  const cached = upSince.get(alias);
  if (cached !== undefined && Date.now() - cached < UP_CACHE_TTL_MS) return true;
  return wakeViaApi(alias, { verbose: true });
}

// fleet-machines entry point: no up-cache check here — the caller probes
// first (probeUp) and wakes only when asleep, then allows either way.
async function wakeAlias(alias) {
  return wakeViaApi(alias);
}

// Probe one alias for the roster: {state, threw}. Never throws.
async function probeState(alias) {
  try {
    const res = await fetch(`${wakeBase()}/status/${encodeURIComponent(alias)}`, {
      signal: AbortSignal.timeout(STATUS_TIMEOUT_MS),
    });
    if (!res.ok) return { state: "down", threw: false };
    const body = await res.json();
    if (body?.probe && typeof body.probe.ok === "boolean") {
      return { state: body.probe.ok ? "online" : "asleep", threw: false };
    }
    return { state: "down", threw: false };
  } catch {
    return { state: "?", threw: true };
  }
}

// Render the roster line, or null when every probe threw. Never throws.
async function renderRoster() {
  const results = await Promise.all(activeAliases.map(probeState));
  if (results.every((r) => r.threw)) return null;
  return (
    "[fleet-machines] " +
    activeAliases.map((alias, i) => `${alias}=${results[i].state}`).join(" ") +
    ` — ${PROJECT_DIR_RULE}`
  );
}

// Probe one alias for the tool hook: true only on probe.ok === true.
async function probeUp(alias) {
  try {
    const res = await fetch(`${wakeBase()}/status/${encodeURIComponent(alias)}`, {
      signal: AbortSignal.timeout(STATUS_TIMEOUT_MS),
    });
    if (!res.ok) return false;
    const body = await res.json();
    return body?.probe?.ok === true;
  } catch {
    return false;
  }
}

// --- machines feature ------------------------------------------------------

// Machine-path matching: registry spelling + its lowercased form (so
// "pine:" matches canonical "Pine"; case-sensitive otherwise). Alternation
// is longest-first so "element-windows:" wins over "element:" inside it.
// Forms live in `aliasForms` (built from activeAliases at loadFleetConfig()
// time in setup(); defaults until then — see buildAliasForms above).

// Project-dir rule (owner ticket): machines (shell) work runs in the SAME
// project dir as the calling session — ~/projects/<Owner>/<repo> on Linux/mac
// fleet hosts, ~/Apps/<repo> on Windows hosts (no owner dirs) — creating it
// if missing (the worker mkdirs a given cwd before spawn), never bare ~.
// Carried in the roster context line + the guard hit messages + the bare-alias
// rewrite below, so the model sees it wherever dispatch is decided.
const PROJECT_DIR_RULE =
  "project-dir: run machines (shell) work in the calling session's project dir — " +
  "~/projects/<Owner>/<repo> on Linux/mac fleet hosts, ~/Apps/<repo> on Windows hosts " +
  "(no owner dirs) — creating it if missing; never bare ~ (homedir).";

// All spellings a bare workdir alias may use: aliasForms forms (registry +
// lowercased) plus FLEET_HOSTS and their -ctr container forms (the default
// alias list does not carry -ctr). Same set hasMachineWorkdir uses.
function machineAliasForms() {
  const forms = new Set(aliasForms.matchForms);
  for (const host of FLEET_HOSTS) {
    forms.add(host);
    forms.add(host.toLowerCase());
    if (!host.endsWith("-ctr")) forms.add(`${host}-ctr`);
  }
  return forms;
}

// The alias of a BARE machine workdir (`pine:`, `pine`, `cashew-ctr:` — colon
// optional, NO path part), as written, or null. `pine:/...`, `pine:~/...` and
// plain paths have a path part and are left alone by the caller.
function bareMachineWorkdirAlias(workdir) {
  if (typeof workdir !== "string") return null;
  const v = workdir.trim().replace(/^(['"])(.*)\1$/, "$2").trim();
  const m = /^([A-Za-z0-9_.-]+):?$/.exec(v);
  if (!m) return null;
  const lowerForms = new Set([...machineAliasForms()].map((f) => f.toLowerCase()));
  return lowerForms.has(m[1].toLowerCase()) ? m[1] : null;
}

// Map a calling session's directory to its remote project dir, or null when
// the session dir is not project-shaped. `.../projects/<Owner>/<repo>` ->
// ~/projects/<Owner>/<repo> (a deeper subdir still maps to the repo root);
// `.../Apps/<repo>` -> ~/Apps/<repo>. Backslashes are normalized first, so
// Windows-shaped session dirs (C:\Users\...\Apps\repo) map too. A bare
// `~/projects/<Owner>` (no repo) or any non-project dir returns null.
function machineProjectDirFromSessionDir(sessionDir) {
  if (typeof sessionDir !== "string" || !sessionDir) return null;
  const normalized = sessionDir.replace(/\\/g, "/");
  const projects = /(?:^|\/)projects\/([^/]+)\/([^/]+)/.exec(normalized);
  if (projects) return `~/projects/${projects[1]}/${projects[2]}`;
  const apps = /(?:^|\/)Apps\/([^/]+)/.exec(normalized);
  if (apps) return `~/Apps/${apps[1]}`;
  return null;
}

// Resolve the calling session's directory for the bare-alias rewrite. The
// execute.before event carries sessionID (see collectCandidates); the
// reliable directory source is the guard section's resolveSessionDirectory:
// ctx.session.get({sessionID}) -> info.directory, cached per session, with
// ctx.location.directory as fallback (function/const declared below — both
// initialized at module load, before any hook fires). Without a sessionID
// only ctx.location.directory is available; without either, the session dir
// is unknown and the caller leaves the workdir untouched + adds a directive.
async function resolveProjectSessionDir(event, ctx) {
  const sid = typeof event?.sessionID === "string" ? event.sessionID : undefined;
  if (sid) {
    try {
      return await resolveSessionDirectory(sid, ctx);
    } catch {
      /* fall through to ctx.location */
    }
  }
  if (typeof ctx?.location?.directory === "string" && ctx.location.directory)
    return ctx.location.directory;
  return undefined;
}

// Bare-alias project-dir rewrite for shell tool calls. Only event.input.workdir
// with NO path part is rewritten, to `<alias>:~/projects/<Owner>/<repo>` (or
// `<alias>:~/Apps/<repo>` for a Windows-shaped session dir); an explicit path
// part is never touched. Non-project / unavailable session dirs leave the
// workdir untouched and push a [fleet-machines] directive line (same
// event.system push pattern as the context hooks) so the model applies the
// rule itself. Returns true when rewritten. Fail-open: never throws.
async function applyMachineProjectDir(event, ctx) {
  try {
    if (!SHELL_TOOLS.has(normalizeToolName(event?.tool))) return false;
    const input = event?.input;
    if (!input || typeof input !== "object") return false;
    const alias = bareMachineWorkdirAlias(input.workdir);
    if (!alias) return false;
    const mapped = machineProjectDirFromSessionDir(
      await resolveProjectSessionDir(event, ctx),
    );
    if (mapped) {
      input.workdir = `${alias}:${mapped}`;
      return true;
    }
    if (!Array.isArray(event.system)) event.system = [];
    const text = `[fleet-machines] ${PROJECT_DIR_RULE}`;
    if (!event.system.some((p) => p && p.text === text))
      event.system.push({ type: "text", text });
    return false;
  } catch {
    return false;
  }
}

// Candidate strings from a v2.5.1 execute.before event
// ({tool, sessionID, agent, input, ...}). Defensive optional chaining
// throughout; the JSON-serialized input is a fallback net for any other
// string arg carrying a machine path.
function collectCandidates(event) {
  const out = [];
  const add = (v) => {
    if (typeof v === "string" && v && !out.includes(v)) out.push(v);
  };
  const input = event?.input;
  if (input && typeof input === "object") {
    for (const key of ["workdir", "path", "filePath", "file_path", "command", "directory"]) {
      add(input[key]);
    }
    try {
      add(JSON.stringify(input));
    } catch {
      /* circular input — named fields above already collected */
    }
  }
  add(event?.workdir);
  add(event?.path);
  add(event?.filePath);
  add(event?.command);
  return out;
}

// Canonical aliases referenced as <alias>:/... in the event, deduped.
function matchedAliases(event) {
  const matched = new Set();
  for (const candidate of collectCandidates(event)) {
    const re = new RegExp(aliasForms.pattern, "g");
    let m;
    while ((m = re.exec(candidate)) !== null) {
      const canonical = aliasForms.formToAlias.get(m[2]);
      if (canonical) matched.add(canonical);
      if (m[0].length === 0) re.lastIndex++; // defensive: never spin
    }
  }
  return activeAliases.filter((alias) => matched.has(alias));
}

const setupMachines = async (ctx) => {
  if (typeof ctx?.session?.hook === "function") {
    // Roster injection, deduped by text (basalt-busy-wait.js pattern).
    await ctx.session.hook("context", async (event) => {
      try {
        let line = null;
        if (
          rosterCacheText !== null &&
          Date.now() - rosterCacheAt < ROSTER_CACHE_TTL_MS
        ) {
          line = rosterCacheText;
        } else {
          line = await renderRoster();
          if (line === null) return; // wake-api unreachable: inject nothing
          rosterCacheText = line;
          rosterCacheAt = Date.now();
        }
        if (!Array.isArray(event.system)) event.system = [];
        if (!event.system.some((p) => p && p.text === line)) {
          event.system.push({ type: "text", text: line });
        }
      } catch {
        /* fail-open: a roster bug never bricks a session */
      }
    });
  }

  if (typeof ctx?.tool?.hook === "function") {
    await ctx.tool.hook("execute.before", async (event) => {
      try {
        // Bare-alias workdir (`pine:`, `cashew-ctr:`) -> the calling
        // session's project dir, BEFORE wake matching so the rewritten
        // `alias:~/...` workdir wakes like any other machine path.
        await applyMachineProjectDir(event, ctx);
        for (const alias of matchedAliases(event)) {
          const cached = upSince.get(alias);
          if (cached !== undefined && Date.now() - cached < UP_CACHE_TTL_MS) {
            continue; // just confirmed up — ~zero overhead
          }
          if (await probeUp(alias)) {
            upSince.set(alias, Date.now());
            continue;
          }
          await wakeAlias(alias); // asleep: wake, then allow either way
        }
      } catch {
        /* fail-open: allow — if still down, the tool fails naturally */
      }
    });
  }
};

// --- wake feature ----------------------------------------------------------

// Provider identity on a retry event: the nested Model object is the
// reliable carrier (event.providerID does not exist); event.model can be
// absent on connection-level failures, hence the error.providerID fallback.
const providerOf = (event) => {
  const m = event?.model;
  return String((m && m.providerID) || event?.error?.providerID || "");
};

const setupWake = async (ctx) => {
  if (typeof ctx?.session?.hook !== "function") return;
  // 1) Wake-before-dispatch. ONE hook per mapped LLM host, each scoped
  //    {providerID}: the model.request event carries model (so the option
  //    filter fires) and async callbacks are awaited (so dispatch blocks
  //    until the host is up — or ensureAwake honestly gives up, the request
  //    proceeds, fails, and lands in the retry hook below).
  for (const [provider, alias] of Object.entries(PROVIDER_ALIASES)) {
    await ctx.session.hook(
      "model.request",
      async () => {
        await ensureAwake(alias);
      },
      { providerID: provider },
    );
  }

  // 2) Retry rescue — connection-type failures on the critical-path LLM
  //    hosts. Registered UNSCOPED on purpose: the {providerID} option
  //    filters on event.model.providerID, which can be absent on
  //    connection-level failures — the exact case this hook must catch — so
  //    the provider is matched internally instead; an empty providerOf()
  //    matches no map entry, so a model-less event never rescues by accident.
  await ctx.session.hook("retry", (event) => {
    const pid = providerOf(event);
    const entry = Object.entries(PROVIDER_ALIASES).find(([p]) => pid.includes(p));
    if (!entry) return;
    const alias = entry[1];
    const msg = `${event?.error?.message ?? ""} ${event?.error?.type ?? ""}`;
    if (!HOST_DOWN.test(msg)) return;
    const attempt = event?.attempt ?? 0;
    if (attempt > RETRY_CAP) {
      wakeLog(
        `retry ${alias}: still unreachable at attempt ${attempt} (cap ${RETRY_CAP}) — surfacing the error instead of looping`,
      );
      event.decision = { retry: false };
      return;
    }
    // Fire the wake unawaited (the decision must be set synchronously): the
    // next attempt's model.request hook joins the same in-flight wake via
    // single-flight and blocks dispatch until the host confirms up.
    void ensureAwake(alias).then((ok) => {
      if (!ok)
        wakeLog(
          `retry ${alias}: wake did not confirm up (attempt ${attempt}) — retrying anyway in ${RETRY_DELAY_MS / 1000}s`,
        );
    });
    event.decision = { retry: true, delay: RETRY_DELAY_MS };
  });
};

// --- worker feature --------------------------------------------------------
// Opt-in opencode adaptation of the headless "machines" worker daemon in
// setup/opencode/machine-worker.mjs (Link.connect + wire.ts). Dials the
// home, completes Noise_XX_25519_AESGCM_SHA256, sends Hello, and serves
// ToWorker frames. Starts only when FLEET_WORKER_PLUGIN=1 AND
// ~/.config/opencode/machines.json is readable; `started` is set only
// after that check, so a hot reload after machines.json appears retries
// instead of early-returning forever. Plugin lifecycle owns the process:
// no idle backstop, no exit call. Body kept as-is from machine-worker.js
// (log prefix [machine-worker], runLoop/ensureInit/backoff unchanged).

const PROTOCOL = "Noise_XX_25519_AESGCM_SHA256";
const PROLOGUE = Buffer.from("opencode-link-v1");
const HOME = Buffer.from("opencode-link-v1/home:");
const MACHINE = Buffer.from("opencode-link-v1/machine:");
const XPRIV = Buffer.from("302e020100300506032b656e04220420", "hex");
const XPUB = Buffer.from("302a300506032b656e032100", "hex");
const EPRIV = Buffer.from("302e020100300506032b657004220420", "hex");
const EPUB = Buffer.from("302a300506032b6570032100", "hex");
const EMPTY = Buffer.from([]);
const NO_SECRET = Buffer.alloc(32);
const PIECE = 65535 - 16 - 1;
const cat = (...xs) => Buffer.concat(xs.map((x) => Buffer.from(x)));
const sha256 = (d) => crypto.createHash("sha256").update(d).digest();
const hmac = (k, d) => crypto.createHmac("sha256", k).update(d).digest();
const hkdf = (ck, ikm) => { const t = hmac(ck, ikm); const o1 = hmac(t, Buffer.from([1])); return [o1, hmac(t, cat(o1, Buffer.from([2])))]; };
const xPriv = (s) => crypto.createPrivateKey({ key: cat(XPRIV, s), format: "der", type: "pkcs8" });
const xPub = (p) => new Uint8Array(crypto.createPublicKey(p).export({ format: "der", type: "spki" }).subarray(XPUB.length));
const xDH = (p, peer) => new Uint8Array(crypto.diffieHellman({ privateKey: p, publicKey: crypto.createPublicKey({ key: cat(XPUB, peer), format: "der", type: "spki" }) }));
const edPriv = (s) => crypto.createPrivateKey({ key: cat(EPRIV, s), format: "der", type: "pkcs8" });
const edPub = (p) => new Uint8Array(crypto.createPublicKey(p).export({ format: "der", type: "spki" }).subarray(EPUB.length));
const edSign = (p, d) => new Uint8Array(crypto.sign(null, d, p));
const edVerify = (pub, d, sig) => { try { return crypto.verify(null, d, crypto.createPublicKey({ key: cat(EPUB, pub), format: "der", type: "spki" }), sig); } catch { return false; } };

class Noise {
  constructor(s, e) { this.h = Buffer.alloc(32); Buffer.from(PROTOCOL).copy(this.h); this.ck = this.h.slice(); this.k = undefined; this.n = 0n; this.s = s; this.e = e; this.step = 0; this.pattern = [["e"], ["e","ee","s","es"], ["s","se"]]; this.mixHash(PROLOGUE); }
  mixHash(d) { this.h = sha256(cat(this.h, d)); }
  mixKey(ikm) { const [ck,k] = hkdf(this.ck, ikm); this.ck = ck; this.k = k; this.n = 0n; }
  nonce() { const b = Buffer.alloc(12); b.writeBigUInt64BE(this.n, 4); return b; }
  enc(pt) { if (!this.k) return Buffer.from(pt); const c = crypto.createCipheriv("aes-256-gcm", this.k, this.nonce(), { authTagLength: 16 }); c.setAAD(this.h); return cat(c.update(pt), c.final(), c.getAuthTag()); }
  dec(ct) { if (!this.k) return Buffer.from(ct); const d = crypto.createDecipheriv("aes-256-gcm", this.k, this.nonce(), { authTagLength: 16 }); d.setAAD(this.h); d.setAuthTag(ct.subarray(ct.length-16)); return cat(d.update(ct.subarray(0, ct.length-16)), d.final()); }
  encHash(pt) { const c = this.enc(pt); this.mixHash(c); this.n++; return c; }
  decHash(ct) { const p = this.dec(ct); this.mixHash(ct); this.n++; return p; }
  dh(tok) { const local = tok[0]==="e"?this.e:this.s; const remote = tok[1]==="e"?this.re:this.rs; this.mixKey(xDH(local.priv, remote)); }
  write(payload) { const parts=[]; for (const tok of this.pattern[this.step]) { if (tok==="e") { parts.push(this.e.pub); this.mixHash(this.e.pub); } else if (tok==="s") parts.push(this.encHash(this.s.pub)); else this.dh(tok); } parts.push(this.encHash(payload)); this.step++; return cat(...parts); }
  read(msg) { let off=0; for (const tok of this.pattern[this.step]) { if (tok==="e") { this.re = msg.subarray(off, off+32); off += 32; this.mixHash(this.re); } else if (tok==="s") { const len = 32 + (this.k?16:0); this.rs = this.decHash(msg.subarray(off, off+len)); off += len; } else this.dh(tok); } const p = this.decHash(msg.subarray(off)); this.step++; return p; }
}
const cipherState = (key) => { let k = key, n = 0n; const nonce = () => { const b = Buffer.alloc(12); b.writeBigUInt64BE(n++, 4); return b; }; return {
  enc: (pt) => { const c = crypto.createCipheriv("aes-256-gcm", k, nonce(), { authTagLength: 16 }); return cat(c.update(pt), c.final(), c.getAuthTag()); },
  dec: (ct) => { const d = crypto.createDecipheriv("aes-256-gcm", k, nonce(), { authTagLength: 16 }); d.setAuthTag(ct.subarray(ct.length-16)); return cat(d.update(ct.subarray(0, ct.length-16)), d.final()); },
}; };

const log = (...a) => console.error(new Date().toISOString(), "[machine-worker]", ...a); // plugin-adapted: prefix
// plugin-adapted: daemon read the seed key + machines.json at top level
// (crashing on a missing file); plugin import must have no side effects,
// so the same reads happen lazily, once, on first runOnce() and retry
// after a failure. Path resolution is identical (os.homedir()).
let idPriv, idPub, cfg, homeKey, url;
let _init = false;
function ensureInit() {
  if (_init) return;
  // plugin-adapted: Windows POSIX-userland PATH patch, moved from top
  // level into lazy init so import has no side effects.
  if (os.platform() === "win32") {
    for (const dir of ["C:\\Program Files\\Git\\usr\\bin", "C:\\Program Files\\Git\\bin"]) {
      if (existsSync(dir)) {
        const key = Object.keys(process.env).find((k) => k.toUpperCase() === "PATH") || "PATH";
        process.env[key] = dir + ";" + (process.env[key] || "");
        break;
      }
    }
  }
  const seed = readFileSync(process.env.KEY_FILE || `${os.homedir()}/.local/state/opencode/machine/home-key`);
  idPriv = edPriv(seed); idPub = edPub(idPriv);
  cfg = (() => { try { return JSON.parse(readFileSync(`${os.homedir()}/.config/opencode/machines.json`, "utf8")); } catch { return {}; } })();
  homeKey = Buffer.from(process.env.HOME_KEY || cfg.home, "base64url");
  url = process.env.HOME_URL || cfg.url;
  _init = true;
}
// Backstop (opt-in, container workers): BACKSTOP_TOUCH=<path> — a file
// rewritten on every inbound message (job start/exit/stdin, fs ops, …);
// BACKSTOP_IDLE_MINUTES=<n> — exit 0 once that file is stale beyond n
// minutes (idle self-stop: the container's --rm cleans up, the host unit
// and its sleep guard release). Reaping is job-aware: a spawned job is
// never reaped mid-run even if it stays silent (long builds emit no
// inbound frames). Native workers set neither env var, so their
// behavior is unchanged. See docs/opencode-machines.md §cashew-ctr ›
// Files + §Next increments.
const ACTIVITY_FILE = process.env.BACKSTOP_TOUCH || "";
const IDLE_MIN = 0; // plugin-adapted: BACKSTOP_IDLE_MINUTES inert — serve lifecycle owns stopping; STALE_MS below therefore always uses WORKER_STALE_MINUTES
// Stale-link watchdog (native workers only): a half-open TCP connection
// (peer slept, network dropped without FIN/RST) NEVER fires ws "close", so
// the serve loop below blocks forever on readMsg() while KeepAlive keeps the
// process up — alive but unreachable (the 2026-12-21 incident: worker up
// since Saturday, route offline for days, no log to show why). With no
// spawned jobs, treat inbound silence beyond STALE_MS as dead: throw so the
// outer loop reconnects. Jobs in flight are never reaped (quiet builds emit
// no inbound frames; their exit frame is lost on a dead link — home-side
// timeouts cover that). Backstop (container) workers disable this (0):
// their idle self-stop already ends the process, and reconnect churn would
// fight it. The window re-arms per frame (it measures inbound silence); a
// healthy-but-silent idle link is recycled at the window edge — one cheap
// handshake per idle window, harmless because no jobs are in flight by
// definition.
const STALE_MS = IDLE_MIN > 0 ? 0 : Number(process.env.WORKER_STALE_MINUTES || 15) * 60000;
let lastActivity = Date.now();
let liveJobs = 0; // spawned children still running (their exit event = done)
const touchActivity = () => {
  if (!ACTIVITY_FILE) return;
  try { writeFileSync(ACTIVITY_FILE, new Date().toISOString()); } catch {}
};
const enc = (d) => Buffer.from(d).toString("base64");
const ftype = (s) => s.isFile() ? "file" : s.isDirectory() ? "directory" : s.isSymbolicLink() ? "symlink" : "other";
const fileInfo = (p) => { const s = lstatSync(p); return { type: ftype(s), size: s.isDirectory() ? 0 : s.size, mtimeMs: s.mtimeMs }; };
const direntType = (e) => e.isFile() ? "file" : e.isDirectory() ? "directory" : e.isSymbolicLink() ? "symlink" : "other";

// plugin-adapted: Windows PATH patch moved into ensureInit() (above).

async function runOnce() {
  ensureInit(); // plugin-adapted: lazy seed/config reads
  const ws = new WebSocket(url);
  ws.binaryType = "arraybuffer";
  const q = [], w = []; let closed = false;
  ws.addEventListener("message", (e) => { const d = Buffer.from(new Uint8Array(e.data)); w.length ? w.shift()(d) : q.push(d); });
  ws.addEventListener("close", () => { closed = true; while (w.length) w.shift()(undefined); });
  const recv = () => new Promise((res, rej) => { if (closed) return rej(new Error("closed")); q.length ? res(q.shift()) : w.push(res); });
  const recvTimeout = (ms) => new Promise((res, rej) => { const t=setTimeout(()=>rej(new Error("recv timeout")),ms); const done=(d)=>{clearTimeout(t);res(d);}; q.length?done(q.shift()):w.push(done); });
  const sendRaw = (b) => ws.send(new Uint8Array(b));
  await new Promise((res, rej) => { ws.addEventListener("open", res); ws.addEventListener("error", () => rej(new Error("ws error"))); ws.addEventListener("close", (e) => rej(new Error("ws closed "+e.code))); });

  const sKp = { priv: xPriv(crypto.randomBytes(32)) }; const eKp = { priv: xPriv(crypto.randomBytes(32)) };
  sKp.pub = xPub(sKp.priv); eKp.pub = xPub(eKp.priv);
  const noise = new Noise(sKp, eKp);
  sendRaw(noise.write(EMPTY));
  const h1 = noise.h.slice();
  const m2 = await recvTimeout(15000);
  if (m2.length !== 192) throw new Error("bad msg2");
  const payload = noise.read(m2);
  if (!Buffer.from(payload.subarray(0,32)).equals(homeKey)) throw new Error("home key mismatch");
  if (!edVerify(homeKey, cat(HOME, noise.rs, h1), payload.subarray(32,96))) throw new Error("home sig invalid");
  const h2 = noise.h.slice();
  sendRaw(noise.write(cat(idPub, edSign(idPriv, cat(MACHINE, sKp.pub, h2)), Buffer.from([0]), NO_SECRET)));
  const [i2r, r2i] = hkdf(noise.ck, EMPTY);
  const send = cipherState(i2r), receive = cipherState(r2i);
  // The home's first transport message is the welcome (this machine's name), not
  // a frame: Link.dial reads it right after msg3. Consume it before framing.
  try { const welcome = await recvTimeout(10000); if (welcome) receive.dec(welcome); } catch {}

  const sendMsg = (obj) => { const msg = Buffer.from(JSON.stringify(obj)); const n = Math.max(1, Math.ceil(msg.length/PIECE)); for (let i=0;i<n;i++){ const slice=msg.subarray(i*PIECE, i*PIECE+PIECE); const fr=Buffer.alloc(1+slice.length); fr[0] = (i+1)*PIECE>=msg.length ? 0 : 1; Buffer.from(slice).copy(fr,1); sendRaw(send.enc(fr)); } };
  const readMsg = async () => { const pieces=[]; for(;;){ const d = await recv(); if (!d) throw new Error("closed"); const fr=receive.dec(d); const tag=fr[0]; pieces.push(fr.subarray(1)); if(tag===0) return JSON.parse(Buffer.concat(pieces).toString("utf8")); } };
  // Stale-link race (see STALE_MS above): resolve with the next frame, or
  // reject when the silence window expires with no jobs in flight — the
  // half-open case a ws "close" event can never catch. While jobs run, the
  // window re-arms (a quiet build emits no inbound frames; reconnecting
  // mid-job would kill its output stream).
  const recvOrStale = () => new Promise((resolve, reject) => {
    if (STALE_MS <= 0) return readMsg().then(resolve, reject);
    let timer;
    const arm = () => { timer = setTimeout(() => {
      if (liveJobs === 0) { try { ws.close(); } catch {} reject(new Error("stale link: no inbound frames for " + Math.round(STALE_MS / 60000) + "min — reconnecting")); }
      else arm();
    }, STALE_MS); };
    arm();
    readMsg().then((m) => { clearTimeout(timer); resolve(m); }, (e) => { clearTimeout(timer); reject(e); });
  });

  sendMsg({ type: "hello", protocol: 3, os: os.platform(), arch: os.arch(), home: os.homedir(), instance: crypto.randomUUID(), processes: [], links: [], version: "0.2.0", capabilities: ["output-file"] });
  log("connected; hello sent");

  const procs = new Map();
  const exitMsg = (id, rec) => { const base = { type:"exit", id, bytes: rec.bytes, lines: rec.lines }; return rec.code === null ? { ...base, code: null, signal: rec.signal } : { ...base, code: rec.code }; };
  for (;;) {
    const msg = await recvOrStale();
    lastActivity = Date.now(); touchActivity();
    if (msg.type === "start") {
      const rec = { bytes: 0, lines: 0, outputFile: msg.outputFile, code: undefined, signal: undefined };
      procs.set(msg.id, rec);
      // The home reads outputFile as soon as `started` lands, so create it (and
      // its parent) up front rather than on first output.
      if (msg.outputFile) { try { mkdirSync(path.dirname(msg.outputFile), { recursive: true }); writeFileSync(msg.outputFile, ""); } catch {} }
      let cwd = msg.cwd || os.homedir();
      if (msg.cwd) {
        // Create a missing project dir before spawn (recursive mkdir is a
        // no-op on an existing dir); a failed mkdir answers `failed` rather
        // than spawning in homedir. Absent msg.cwd keeps the homedir default.
        try { mkdirSync(cwd, { recursive: true }); }
        catch (e) { sendMsg({ type: "failed", id: msg.id, request: "start", message: String(e) }); continue; }
      }
      let p;
      try { p = spawn(msg.argv[0], msg.argv.slice(1), { cwd, env: { ...process.env, ...(msg.env||{}) }, stdio: ["pipe","pipe","pipe"] }); }
      catch (e) { sendMsg({ type:"failed", id: msg.id, request:"start", message: String(e) }); continue; }
      rec.proc = p; liveJobs++;
      sendMsg({ type: "started", id: msg.id, pid: p.pid });
      const onData = (d, stream) => {
        if (rec.outputFile) { try { appendFileSync(rec.outputFile, d); } catch {} } else { sendMsg({ type:"output", id: msg.id, offset: rec.bytes, stream, data: enc(d) }); }
        rec.bytes += d.length; for (let i=0;i<d.length;i++) if (d[i]===10) rec.lines++;
      };
      p.stdout.on("data", (d) => onData(d, "stdout"));
      p.stderr.on("data", (d) => onData(d, "stderr"));
      p.on("error", (e) => sendMsg({ type:"failed", id: msg.id, request:"start", message: String(e) }));
      p.on("exit", (code, sig) => { rec.code = code; rec.signal = sig; liveJobs--; sendMsg(exitMsg(msg.id, rec)); });
    } else if (msg.type === "attach") {
      const rec = procs.get(msg.id); if (!rec) continue;
      if (rec.outputFile) { try { const buf = readFileSync(rec.outputFile); const slice = buf.subarray(msg.from||0); if (slice.length) sendMsg({ type:"output", id: msg.id, offset: msg.from||0, stream: "stdout", data: enc(slice) }); } catch {} }
      else if (msg.from === 0) { /* nothing to replay; streamed live */ }
      if (rec.code !== undefined || rec.signal !== undefined) sendMsg(exitMsg(msg.id, rec));
    } else if (msg.type === "stdin") {
      const rec = procs.get(msg.id);
      if (!rec || !rec.proc) { sendMsg({ type:"stdin", id: msg.id, req: msg.req, ok:false, message:"no process" }); continue; }
      try { rec.proc.stdin.write(msg.data ? Buffer.from(msg.data, "base64") : undefined); if (msg.data===null) rec.proc.stdin.end(); sendMsg({ type:"stdin", id: msg.id, req: msg.req, ok:true }); }
      catch (e) { sendMsg({ type:"stdin", id: msg.id, req: msg.req, ok:false, message: String(e) }); }
    } else if (msg.type === "kill") { const rec = procs.get(msg.id); if (rec && rec.proc) rec.proc.kill(msg.signal); }
    else if (msg.type === "release") { procs.delete(msg.id); }
    else if (msg.type === "fs") {
      try {
        if (msg.call === "read") {
          let buf = readFileSync(msg.path);
          if (msg.range) buf = buf.subarray(msg.range.offset, msg.range.offset + msg.range.length);
          sendMsg({ type:"fs", req: msg.req, ok:true, result: { info: fileInfo(msg.path), bytes: enc(buf) } });
        } else if (msg.call === "stat") { sendMsg({ type:"fs", req: msg.req, ok:true, result: fileInfo(msg.path) }); }
        else if (msg.call === "list") { sendMsg({ type:"fs", req: msg.req, ok:true, result: readdirSync(msg.path, { withFileTypes:true }).map((e) => ({ name: e.name, type: direntType(e) })) }); }
        else if (msg.call === "remove") { rmSync(msg.path, { recursive:true, force:true }); sendMsg({ type:"fs", req: msg.req, ok:true, result: null }); }
        else if (msg.call === "mkdir") { mkdirSync(msg.path, { recursive:true }); sendMsg({ type:"fs", req: msg.req, ok:true, result: null }); }
        else if (msg.call === "write") { writeFileSync(msg.path, Buffer.from(msg.bytes||"", "base64")); sendMsg({ type:"fs", req: msg.req, ok:true, result: null }); }
        else if (msg.call === "append") { appendFileSync(msg.path, Buffer.from(msg.bytes||"", "base64")); sendMsg({ type:"fs", req: msg.req, ok:true, result: null }); }
        else if (msg.call === "move") { renameSync(msg.from, msg.to); sendMsg({ type:"fs", req: msg.req, ok:true, result: null }); }
        else { sendMsg({ type:"fs", req: msg.req, ok:false, error:{ kind:"failed", message:"unknown fs call "+msg.call } }); }
      } catch (e) { sendMsg({ type:"fs", req: msg.req, ok:false, error:{ kind: e && e.code === "ENOENT" ? "not_found" : "failed", message: String(e) } }); }
    }
    else if (typeof msg.type === "string" && msg.type.startsWith("peer")) { sendMsg({ type:"peer", req: msg.req, ok:false, message:"worker: peer not implemented" }); }
    else if (msg.type === "hello-refused") { throw new Error("hello refused: " + msg.reason); }
  }
}

// plugin-adapted: idle backstop removed — serve lifecycle owns stopping.

// Outer reconnect loop: fixed 3s normally; exponential backoff (3s -> 60s
// cap) while attempts keep failing fast, so a down home does not spam the
// log every 3s. A successful run resets the backoff.
// plugin-adapted: wrapped as runLoop() instead of a top-level for(;;);
// the loop body is identical.
async function runLoop() {
  let reconnectDelay = 3000;
  for (;;) {
    try { await runOnce(); reconnectDelay = 3000; } catch (e) {
      log("link ended:", e.message);
      reconnectDelay = Math.min(reconnectDelay * 2, 60000);
    }
    await new Promise((r) => setTimeout(r, reconnectDelay));
  }
}

let started = false;
const setupWorker = async (ctx) => {
  try {
    if (!featureEnabled("worker", "FLEET_WORKER_PLUGIN")) return;
    if (started) return;
    // plugin-adapted: one readability check, logged once — a missing
    // machines.json must not loop-log. Same path resolution as source.
    // `started` set only after the check passes, so a hot reload after
    // machines.json appears retries instead of early-returning forever.
    try {
      JSON.parse(readFileSync(`${os.homedir()}/.config/opencode/machines.json`, "utf8"));
    } catch (e) {
      log("machines.json not readable, plugin not starting:", e.message);
      return;
    }
    started = true;
    void runLoop().catch((e) => log("runLoop ended:", e && e.message ? e.message : String(e)));
  } catch (e) {
    log("setup:", e && e.message ? e.message : String(e));
  }
};

// --- guard feature (fleet-guard) ---------------------------------------
// Body kept verbatim from fleet-guard.js (projectDir logic guard-local,
// own agent/directory/nudged maps, globCache, driftLog). Only the setup
// is renamed to setupGuard.
// ── BOUNDARY — owner-tunable glob lists ────────────────────────────────────
// CODE: the orchestrator may NOT edit these → dispatch a fixer/designer lane.
// DOCS: the orchestrator MAY edit these. DOCS WINS over CODE (a .md inside a
// code dir is still allowed). A path matching neither → fail-open allow +
// `uncategorized-path` tripwire (tune the lists to shrink that stream).
// Gray area (flagged, shipped as proposed): *.toml / *.yml / *.yaml are
// config-ish in this fleet (Cargo.toml, compose/CI yaml) — they ride the
// CODE list per the proposed defaults; move them to `docs` here if the
// owner rules otherwise.
const BOUNDARY = {
  code: [
    "*.rs", "*.kt", "*.kts", "*.swift",
    "*.ts", "*.tsx", "*.js", "*.jsx",
    "*.css", "*.scss", "*.tera", "*.html",
    "*.sh", "*.bash", "*.sql", "*.proto",
    "Dockerfile*", "*.gradle", "justfile",
    "*.toml", "*.yml", "*.yaml",
  ],
  docs: [
    "*.md",
    ".scratch/**", ".slim/**",
    "**/plans/**", "**/progress*", "**/TODO*",
    "**/DESIGN*", "**/PRODUCT*", "**/README*",
    "docs/**",
  ],
};

// ── STACK_MANIFEST — owner-tunable skill-reminder data (component 6) ────────
// Stack-aware replacement for a static per-agent hint table (owner direction
// 2026-12-21: demo-app does NOT use the Expo skills; the hook determines the
// current app stack and lists the specific skills as needed).
// Each entry:
//   match   — path prefix (absolute or ~-prefixed; the session directory
//             matches exactly or under it) OR a directory marker (a relative
//             path whose presence inside the session directory identifies the
//             stack, e.g. "packages/discord-rs").
//   skills  — the skills relevant to that stack.
//   exclude — globs removed from `skills` (e.g. "expo*").
// Longest match wins (ties → first in list); the DEFAULT entry (match "*")
// catches everything else — shipped with an EMPTY skill list so unknown
// projects get no reminder (harness-pinned). The owner adds entries here;
// no code change needed.
// Deferred refinement (owner: "only if trivial"): a file-type→skill nudge map
// (".swift"/apps/ios → ios-swiftui, …) is NOT shipped — the reminder fires on
// the session's FIRST context assembly, before any file-touching tool call,
// so there is no touch signal to key on at injection time; adding one would
// need a second injection point or a deferred nudge (ordering complexity).
const STACK_MANIFEST = [
  {
    match: "~/projects/demo-org/demo-app",
    skills: [
      "ios-swiftui",
      "swiftui-ui-patterns",
      "android-compose",
      "webapp-frontend",
      "backend-rust",
      "access-pattern",
      "impeccable",
    ],
    exclude: ["expo*"], // owner 2026-12-21: demo-app does not use Expo
  },
  // Default fallback — no reminder until the owner adds stack entries.
  { match: "*", skills: [] },
];

const ORCHESTRATOR = "orchestrator";
const MAX_TRACKED_SESSIONS = 512; // FIFO cap, tool-loop-guard precedent

// Canonical v2 ids + raw aliases both matched (host normalization map:
// bash→shell, task→subagent, apply_patch→patch, lowercased).
const EDIT_TOOLS = new Set(["edit", "write", "patch", "apply_patch"]);
const SHELL_TOOLS = new Set(["shell", "bash"]);
const TOOL_ALIASES = new Map([
  ["bash", "shell"],
  ["task", "subagent"],
  ["apply_patch", "patch"],
]);

// ── delegation hardening (fleet-work-rules §Delegation, owner 2027-01-01) ──
// Primary orchestrator loops (orchestrator + cloud) delegate with the
// subagent tool and must never create/drive sessions themselves — doing so
// spawns a parentless orchestrator session and recurses. Two rules:
//  (a) SELF-HEAL: a primary that passes its OWN session id (or a placeholder)
//      as `sessionID` on a NEW delegation makes the host reject the call, and
//      the model then "recovers" by spawning a session. Strip the bad id so
//      the call proceeds as a fresh child (mutation, fail-open).
//  (b) DENY: a primary calling session.create/session.move through Code Mode
//      execute is refused with a directive to use the subagent tool.
const ORCHESTRATOR_AGENTS = new Set([ORCHESTRATOR, "cloud"]);
const SUBAGENT_TOOL = "subagent";
// Host names the delegation tool may be registered under (host normalization
// maps task -> subagent; a host may still register the raw `task`).
const DELEGATION_TOOL_NAMES = ["subagent", "task"];
const EXECUTE_TOOL = "execute";
// A real child session id is `ses_` + a long alphanumeric token; shorter or
// differently shaped strings (ses_new, sese, sessions-placeholder, …) are
// model placeholders.
const SESSION_ID_RE = /^ses_[A-Za-z0-9]{16,}$/;
// A session-management call inside a Code Mode execute body. Matches the dot
// and bracket/string-property forms for each segment (`tools.opencode.session
// .create`, `tools["opencode"]["session"]["create"]`, …) and prompt as well
// as create/move. (Fully aliased/destructured forms cannot be caught by a
// string scan — a documented limit; the self-heal + subagent path cover the
// real failure mode.)
const SESSION_MGMT_RE =
  /\btools\s*(?:\.\s*opencode\s*|\[\s*["']opencode["']\s*\])\s*(?:\.\s*session\s*|\[\s*["']session["']\s*\])\s*(?:\.\s*(?:create|move|prompt)\b|\[\s*["'](?:create|move|prompt)["']\s*\])/;

// Fleet machine names (AGENTS.md §Fleet machines) — raw ssh to these is
// denied in favor of the opencode machines route.
const FLEET_HOSTS = new Set([
  "pine", "pine-ctr", "cashew", "cashew-ctr",
  "pistachio-ctr", "element", "element-win",
]);

// ── Orchestrator handoff — owner directive 2026-12-28 (LRN-20261221-k9p Rec-3) ──
// The BOUNDARY edit rule blocks orchestrator CODE-FILE writes, but mutation-
// class SHELL ops sailed through. Orchestrator sessions schedule and delegate:
// infra/ops mutations dispatch a fixer lane; read-only probes stay inline.
// Owner-tunable lists (pattern-based, non-exhaustive); classification is
// quote-aware + command-position via splitSegments()/tokenize() above, so a
// keyword inside a quoted read-only argument never trips the rule.
const ORCHESTRATOR_MUTATIONS = {
  systemctl: new Set([
    "start", "stop", "restart", "kill", "reload", "enable", "disable",
    "mask", "unmask", "daemon-reload",
  ]),
  launchctl: new Set([
    "bootstrap", "bootout", "kickstart", "load", "unload", "enable",
    "disable", "remove", "submit",
  ]),
  container: new Set([ // docker / podman / container heads
    "run", "start", "stop", "rm", "build", "exec", "kill", "delete",
    "restart", "create", "pause", "unpause",
  ]),
  opencodeMachine: new Set(["add", "remove", "update", "connect", "disconnect"]),
  kitScripts: new Set(["pair.mjs", "provision.sh"]),
  fileOps: new Set(["rm", "mv", "chmod", "chown"]), // only at machine-route paths
};
const SYSTEMCTL_VALUE_FLAGS = new Set(["-M", "--machine", "--root", "--host", "-H"]);
const DOCKER_VALUE_FLAGS = new Set(["-H", "--host", "--config", "--context", "--log-level"]);
const SUDO_VALUE_FLAGS = new Set(["-u", "-g", "-h", "-p", "-C", "-T", "-U", "--user", "--group", "--host", "--prompt", "--command"]);
const SCP_VALUE_FLAGS = new Set(["-i", "-o", "-P", "-F", "-J", "-l", "-c", "-m", "-S", "-O"]);

// Apple-specific command-position heads → PINE (preferred Apple target).
const APPLE_HEADS = new Set([
  "xcodebuild", "xcrun", "simctl", "devicectl", "idb", "pod",
]);
const SWIFT_BUILD_SUBCMDS = new Set(["build", "run", "package", "test"]);
// Linux SwiftPM exemption (owner-approved 2026-12-23): Apple toolchains do not
// exist on linux hosts — any `swift` invocation there is cross-platform SwiftPM
// work (e.g. apps/shared-core builds/tests on the fleet linux host per plan).
// The owner rule is "Apple work → pine", not "every swift invocation".
// FLEET_GUARD_PLATFORM overrides the detected platform (harness testing).
function swiftPlatformExempt() {
  const p = (process.env.FLEET_GUARD_PLATFORM || process.platform).toLowerCase();
  return p === "linux";
}
// ssh flags that consume the following token as their value.
const SSH_VALUE_FLAGS = new Set([
  "-i", "-l", "-p", "-J", "-o", "-E", "-F", "-b", "-c", "-m", "-S",
]);
// Command-position words that are not the real command (prefixes to skip).
const COMMAND_PREFIXES = new Set([
  "sudo", "nohup", "time", "command", "env", "nice", "ionice",
]);

// Component 6 — skill-adoption reminder marker (context hook).
const NUDGE_PREFIX = "[fleet-guard]";

// ── module state (per process; sessions are the keys) ──────────────────────
const agentBySession = new Map(); // sessionID -> agent (FIFO-capped)
const directoryBySession = new Map(); // sessionID -> project directory (FIFO-capped)
const nudged = new Map(); // sessionID -> true (reminder outcome settled)
const laneSquashPending = new Map(); // sessionID -> a `merge --squash omos/*` was seen; next main-checkout commit is the landing
const laneReviewPending = new Map(); // sessionID -> slug armed by `merge --squash omos/<slug>`; survives the landing commit, consumed by the gated push (blocked push stays armed)
const globCache = new Map();
const stderrWarned = new Set();

function keepBounded() {
  for (const map of [agentBySession, directoryBySession, nudged, laneSquashPending, laneReviewPending]) {
    while (map.size > MAX_TRACKED_SESSIONS) {
      map.delete(map.keys().next().value);
    }
  }
}

function stderrOnce(kind, err) {
  if (stderrWarned.has(kind)) return;
  stderrWarned.add(kind);
  console.error(
    `[fleet-guard] ${kind} (fail-open):`,
    err && err.message ? err.message : err,
  );
}

// ── tripwire logging (fail-open; never throws) ─────────────────────────────
function driftLogPath() {
  return (
    process.env.FLEET_GUARD_DRIFT_LOG ||
    `${homedir()}/.local/state/opencode/fleet-guard-drift.log`
  );
}

function logDrift(kind, rec) {
  try {
    const file = driftLogPath();
    mkdirSync(dirname(file), { recursive: true });
    appendFileSync(
      file,
      `${JSON.stringify({
        ts: new Date().toISOString(),
        kind,
        sessionID: rec.sessionID ?? null,
        agent: rec.agent ?? null,
        tool: rec.tool ?? null,
        detail: rec.detail ?? "",
      })}\n`,
    );
  } catch (err) {
    stderrOnce("drift-log", err);
  }
}

// ── small helpers ───────────────────────────────────────────────────────────
function baseName(p) {
  const i = p.lastIndexOf("/");
  return i >= 0 ? p.slice(i + 1) : p;
}

function snippet(s, max = 160) {
  const flat = String(s).replace(/\s+/g, " ").trim();
  return flat.length > max ? `${flat.slice(0, max)}…` : flat;
}

function normalizeToolName(raw) {
  if (typeof raw !== "string") return "";
  const lower = raw.toLowerCase();
  return TOOL_ALIASES.get(lower) ?? lower;
}

function normalizeSlash(p) {
  const abs = p.startsWith("/");
  const segs = [];
  for (const s of p.split("/")) {
    if (!s || s === ".") continue;
    if (s === "..") {
      segs.pop();
      continue;
    }
    segs.push(s);
  }
  return (abs ? "/" : "") + segs.join("/");
}

// Candidate forms of one target path: the raw (slash-normalized) string and,
// for relative paths, the project-resolved absolute form.
function pathCandidates(raw, projectDir) {
  const slash = raw.replace(/\\/g, "/").trim();
  const out = [];
  const push = (p) => {
    if (p && !out.includes(p)) out.push(p);
  };
  push(slash);
  if (!slash.startsWith("/")) {
    const base = (projectDir || process.cwd()).replace(/\\/g, "/");
    push(normalizeSlash(`${base}/${slash}`));
  }
  return out;
}

// Minimal glob → RegExp: `**/` spans zero-or-more dirs, `**` spans anything,
// `*` stays within a segment, `?` is one char, `[...]` passes through.
function globToRegExp(glob) {
  const cached = globCache.get(glob);
  if (cached) return cached;
  let re = "";
  for (let i = 0; i < glob.length; i++) {
    const c = glob[i];
    if (c === "*") {
      if (glob[i + 1] === "*") {
        i++;
        if (glob[i + 1] === "/") {
          re += "(?:.*/)?";
          i++;
        } else {
          re += ".*";
        }
      } else {
        re += "[^/]*";
      }
    } else if (c === "?") {
      re += "[^/]";
    } else if (c === "[") {
      const close = glob.indexOf("]", i + 1);
      if (close > i) {
        re += glob.slice(i, close + 1);
        i = close;
      } else {
        re += "\\[";
      }
    } else {
      re += c.replace(/[.+^${}()|\\]/g, "\\$&");
    }
  }
  const rx = new RegExp(`^${re}$`);
  globCache.set(glob, rx);
  return rx;
}

function matchGlob(glob, candidates) {
  const rx = globToRegExp(glob);
  const hasSlash = glob.includes("/");
  for (const cand of candidates) {
    if (!hasSlash) {
      // Segment-less patterns (*.rs, Dockerfile*, justfile) match the basename.
      if (rx.test(baseName(cand))) return true;
      continue;
    }
    if (rx.test(cand)) return true;
    // Segment-suffix tolerance: relative directory patterns (.scratch/**,
    // docs/**) match at any depth of an absolute/resolved path.
    const segs = cand.split("/");
    for (let i = 1; i < segs.length; i++) {
      if (rx.test(segs.slice(i).join("/"))) return true;
    }
  }
  return false;
}

// 'docs' wins over 'code'; null = uncategorized (fail-open allow + tripwire).
function classifyPath(candidates) {
  for (const g of BOUNDARY.docs) {
    if (matchGlob(g, candidates)) return "docs";
  }
  for (const g of BOUNDARY.code) {
    if (matchGlob(g, candidates)) return "code";
  }
  return null;
}

// ── edit-target extraction ──────────────────────────────────────────────────
function extractEditTargets(tool, input) {
  if (!input || typeof input !== "object" || Array.isArray(input)) return [];
  if (tool === "patch" || tool === "apply_patch") {
    // Patch bodies: parse the *** Add/Update/Delete File + *** Move to
    // headers. The arg key is `patch` on the inspected host; scan every
    // string value as a fallback in case the key differs.
    const bodies = [];
    if (typeof input.patch === "string") bodies.push(input.patch);
    else {
      for (const v of Object.values(input)) {
        if (typeof v === "string" && v.includes("***")) bodies.push(v);
      }
    }
    const out = [];
    const re = /\*\*\*\s*(?:Add File|Update File|Delete File|Move to):\s*(.+)/g;
    for (const body of bodies) {
      re.lastIndex = 0;
      let m;
      while ((m = re.exec(body)) !== null) {
        const p = m[1].trim();
        if (p) out.push(p);
      }
    }
    return out;
  }
  // edit / write: `path` (new) ?? `filePath` (legacy) — host helper order.
  for (const key of ["path", "filePath", "file_path"]) {
    const v = input[key];
    if (typeof v === "string" && v.trim()) return [v.trim()];
  }
  return [];
}

// ── shell command classification (routing rule) ─────────────────────────────
// Split on command separators (&&, ||, ;, newline, |) that sit OUTSIDE
// quotes: a `|` inside a grep pattern ("xcodebuild|gradlew") is pattern
// text, not a pipe, and must not promote a pattern word to command position.
// Backslash escapes the next char outside single quotes.
function splitSegments(command) {
  const segments = [];
  let cur = "";
  let inSingle = false;
  let inDouble = false;
  const text = String(command);
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (inSingle) {
      cur += ch;
      if (ch === "'") inSingle = false;
      continue;
    }
    if (inDouble) {
      cur += ch;
      if (ch === "\\" && i + 1 < text.length) cur += text[++i];
      else if (ch === '"') inDouble = false;
      continue;
    }
    if (ch === "'") {
      inSingle = true;
      cur += ch;
      continue;
    }
    if (ch === '"') {
      inDouble = true;
      cur += ch;
      continue;
    }
    if (ch === "\\" && i + 1 < text.length) {
      cur += ch + text[++i];
      continue;
    }
    if (ch === "&" && text[i + 1] === "&") {
      segments.push(cur);
      cur = "";
      i++;
      continue;
    }
    if (ch === "|" && text[i + 1] === "|") {
      segments.push(cur);
      cur = "";
      i++;
      continue;
    }
    if (ch === ";" || ch === "\n" || ch === "|") {
      segments.push(cur);
      cur = "";
      continue;
    }
    cur += ch;
  }
  segments.push(cur);
  return segments;
}

// Quote-aware tokenization: a quoted span is one token (quotes stripped),
// so `grep -nE "xcodebuild|gradlew" file.js` tokenizes with head `grep`
// instead of promoting the pattern words to command position.
function tokenize(seg) {
  const tokens = [];
  let cur = "";
  let hasToken = false;
  let inSingle = false;
  let inDouble = false;
  const text = String(seg);
  const flush = () => {
    if (hasToken) tokens.push(cur);
    cur = "";
    hasToken = false;
  };
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (inSingle) {
      if (ch === "'") inSingle = false;
      else cur += ch;
      continue;
    }
    if (inDouble) {
      if (ch === '"') inDouble = false;
      else if (ch === "\\" && i + 1 < text.length && '"\\$`'.includes(text[i + 1])) {
        cur += text[++i];
      } else cur += ch;
      continue;
    }
    if (ch === "'") {
      inSingle = true;
      hasToken = true;
      continue;
    }
    if (ch === '"') {
      inDouble = true;
      hasToken = true;
      continue;
    }
    if (ch === "\\" && i + 1 < text.length) {
      cur += text[++i];
      hasToken = true;
      continue;
    }
    if (/\s/.test(ch)) {
      flush();
      continue;
    }
    cur += ch;
    hasToken = true;
  }
  flush();
  return tokens;
}

// The segment with quoted spans blanked out (for checks that must see only
// unquoted text, e.g. a *.xcodeproj/*.xcworkspace argument — a pattern
// quoting that extension is not an Apple command).
function stripQuoted(seg) {
  let out = "";
  let inSingle = false;
  let inDouble = false;
  const text = String(seg);
  for (let i = 0; i < text.length; i++) {
    const ch = text[i];
    if (inSingle) {
      if (ch === "'") inSingle = false;
      out += " ";
      continue;
    }
    if (inDouble) {
      if (ch === "\\" && i + 1 < text.length) {
        out += "  ";
        i++;
        continue;
      }
      if (ch === '"') inDouble = false;
      out += " ";
      continue;
    }
    if (ch === "'") {
      inSingle = true;
      out += " ";
      continue;
    }
    if (ch === '"') {
      inDouble = true;
      out += " ";
      continue;
    }
    out += ch;
  }
  return out;
}

// A workdir that is itself a machine path (`pine:/...`, `cashew-ctr:/...`)
// means the command already runs on that machine, so the host-local
// (Apple/gradle) redirect must not fire. Reuses the machines feature's
// alias forms (canonical + lowercased, from aliasForms) plus the
// FLEET_HOSTS spellings and their -ctr container forms, which the default
// alias list does not carry. Only workdir-ish fields count — a machine
// path mentioned in the command text is not a workdir.
function hasMachineWorkdir(event) {
  const candidates = [];
  const add = (v) => {
    if (typeof v === "string" && v.trim()) candidates.push(v.trim());
  };
  add(event?.input?.workdir);
  add(event?.input?.directory);
  add(event?.workdir);
  add(event?.directory);
  if (!candidates.length) return false;
  const forms = new Set(aliasForms.matchForms);
  for (const host of FLEET_HOSTS) {
    forms.add(host);
    forms.add(host.toLowerCase());
    if (!host.endsWith("-ctr")) forms.add(`${host}-ctr`);
  }
  for (const candidate of candidates) {
    const v = candidate.replace(/^(['"])(.*)\1$/, "$2");
    for (const form of forms) {
      if (v === form || v.startsWith(`${form}:`)) return true;
    }
  }
  return false;
}

// Skip `VAR=value` env assignments and command prefixes (sudo, env, ...).
function stripCommandPrefixes(tokens) {
  let i = 0;
  while (i < tokens.length) {
    const t = tokens[i];
    if (
      /^[A-Za-z_][A-Za-z0-9_]*=/.test(t) ||
      COMMAND_PREFIXES.has(t.toLowerCase())
    ) {
      i++;
      continue;
    }
    break;
  }
  return tokens.slice(i);
}

// First positional token of an `ssh ...` segment = host spec (user@host:port).
function sshHostToken(toks) {
  let skipNext = false;
  for (let i = 1; i < toks.length; i++) {
    const t = toks[i];
    if (skipNext) {
      skipNext = false;
      continue;
    }
    if (t.startsWith("-")) {
      const flag = t.split("=")[0];
      skipNext = SSH_VALUE_FLAGS.has(flag) && !t.includes("=");
      continue;
    }
    let host = t;
    const at = host.lastIndexOf("@");
    if (at >= 0) host = host.slice(at + 1);
    const colon = host.indexOf(":");
    if (colon >= 0) host = host.slice(0, colon);
    return host.toLowerCase();
  }
  return null;
}

// Decision tree (owner refinement 2026-12-21): Apple-specific → PINE
// (preferred Apple target); other heavy build patterns (gradle/Android) →
// cashew(-ctr); raw ssh to a fleet machine → machines route; else allow.
function classifyCommand(command, event) {
  const machineWorkdir = hasMachineWorkdir(event);
  for (const seg of splitSegments(command)) {
    const toks = stripCommandPrefixes(tokenize(seg));
    if (!toks.length) continue;
    const head = baseName(toks[0]).toLowerCase();
    // Machine workdir: the command already runs on a fleet machine, so
    // the host-local Apple/gradle redirects below are suppressed; the
    // raw-ssh rule still applies (it is not host-RAM discipline).
    if (!machineWorkdir) {
      // 1. Apple-specific → PINE.
      if (APPLE_HEADS.has(head)) return appleHit(seg);
      if (
        head === "swift" &&
        SWIFT_BUILD_SUBCMDS.has((toks[1] || "").toLowerCase()) &&
        !swiftPlatformExempt()
      ) {
        return appleHit(seg);
      }
      if (/sideload/i.test(head)) return appleHit(seg);
      if (
        /(?:^|[\s"'(/])\S*\.(?:xcodeproj|xcworkspace)\b/i.test(stripQuoted(seg))
      ) {
        return appleHit(seg);
      }
      // 2. Android/gradle heavy → cashew(-ctr). ALWAYS-redirect approach.
      if (head === "gradlew" || head === "gradle") return gradleHit(seg);
    }
    // 3. Raw ssh to a fleet machine → machines route.
    if (head === "ssh") {
      const host = sshHostToken(toks);
      if (host && FLEET_HOSTS.has(host)) return sshHit(seg, host);
    }
  }
  return null;
}

function appleHit(seg) {
  return {
    kind: "apple",
    message:
      "Apple-specific work prefers PINE bare metal; the guard only blocks local execution and does not dispatch. " +
      "Verify Pine is online with `opencode machine list`, then use an explicit machines route with the ios-sideload / ios-swiftui skills. " +
      `${PROJECT_DIR_RULE} ` +
      `Redirected from: ${snippet(seg)}`,
  };
}

function gradleHit(seg) {
  return {
    kind: "gradle",
    message:
      "Host RAM discipline: heavy Android/gradle builds prefer a container worker " +
      "(Pine-ctr, then cashew-ctr), but its parent host must also be reachable. " +
      "Check both identities in `opencode machine list`, then use the explicit " +
      "machines route or `just ctr-test` / `just ctr-apk`; this guard does not dispatch. " +
      `${PROJECT_DIR_RULE} ` +
      `Redirected from: ${snippet(seg)}`,
  };
}

function sshHit(seg, host) {
  return {
    kind: "ssh",
    message:
      "Use the opencode machines route (workdir: pine:... / cashew-ctr:...), " +
      `not raw ssh to ${host}. ${PROJECT_DIR_RULE} ` +
      `Redirected from: ${snippet(seg)}`,
  };
}

// ── orchestrator handoff classification ─────────────────────────────────────
// Index of the first non-flag token at/after `start`, skipping a flag's value
// when the flag takes one (`--user`/`--machine X`/`-H host`). -1 = none.
function firstPositional(toks, start, valueFlags = new Set()) {
  for (let i = start; i < toks.length; i++) {
    const t = toks[i];
    if (t.startsWith("-") && t !== "-") {
      if (!t.includes("=") && valueFlags.has(t.split("=")[0])) i++;
      continue;
    }
    return i;
  }
  return -1;
}

function machineRouteFormsLower() {
  const forms = new Set();
  for (const f of aliasForms.matchForms) forms.add(String(f).toLowerCase());
  for (const host of FLEET_HOSTS) {
    forms.add(host.toLowerCase());
    if (!host.endsWith("-ctr")) forms.add(`${host.toLowerCase()}-ctr`);
  }
  return forms;
}

function isFleetHost(host) {
  return typeof host === "string" && machineRouteFormsLower().has(host.toLowerCase());
}

// `pine:/...` / `cashew-ctr:/...` workdir-form path (colon + slash required,
// so `file:foo` and `host:port` args do not count).
function isMachineRoutePath(token) {
  const m = /^([A-Za-z0-9_.-]+):\//.exec(String(token ?? ""));
  return !!m && isFleetHost(m[1]);
}

function scpHasFleetTarget(toks) {
  let skipNext = false;
  for (let i = 1; i < toks.length; i++) {
    const t = toks[i];
    if (skipNext) {
      skipNext = false;
      continue;
    }
    if (t.startsWith("-")) {
      skipNext = SCP_VALUE_FLAGS.has(t.split("=")[0]) && !t.includes("=");
      continue;
    }
    const m = /^(?:[^@:/]+@)?([A-Za-z0-9_.-]+):/.exec(t);
    if (m && isFleetHost(m[1])) return true;
  }
  return false;
}

function handoffHit(label, seg) {
  return {
    label,
    message:
      "[fleet-guard] Orchestrator sessions schedule and delegate; they do " +
      `not implement. Dispatch a fixer lane for this infra op (${label}). ` +
      `Blocked: ${snippet(seg)}. Read-only probes stay inline: ps, ls, ` +
      "cat/grep, journalctl, `opencode machine list`, status probes.",
  };
}

function classifyOrchestratorMutation(command) {
  for (const seg of splitSegments(command)) {
    let toks = stripCommandPrefixes(tokenize(seg));
    if (!toks.length) continue;
    // `sudo -u <user> <cmd>`: stripCommandPrefixes consumed `sudo` only —
    // skip the leftover flag/value pairs to reach the real head.
    if (toks[0].startsWith("-") && toks[0] !== "-") {
      const idx = firstPositional(toks, 0, SUDO_VALUE_FLAGS);
      if (idx < 0) continue;
      toks = toks.slice(idx);
    }
    const head = baseName(toks[0]).toLowerCase();
    const subAt = (from, valueFlags) => {
      const idx = firstPositional(toks, from, valueFlags);
      return idx < 0 ? "" : toks[idx].toLowerCase();
    };
    if (head === "systemctl") {
      const sub = subAt(1, SYSTEMCTL_VALUE_FLAGS);
      if (ORCHESTRATOR_MUTATIONS.systemctl.has(sub)) return handoffHit(`systemctl ${sub}`, seg);
    } else if (head === "launchctl") {
      const sub = subAt(1);
      if (ORCHESTRATOR_MUTATIONS.launchctl.has(sub)) return handoffHit(`launchctl ${sub}`, seg);
    } else if (head === "docker" || head === "podman" || head === "container") {
      const sub = subAt(1, DOCKER_VALUE_FLAGS);
      if (ORCHESTRATOR_MUTATIONS.container.has(sub)) return handoffHit(`${head} ${sub}`, seg);
    } else if (head === "opencode" && toks[1]?.toLowerCase() === "machine") {
      const sub = subAt(2);
      if (ORCHESTRATOR_MUTATIONS.opencodeMachine.has(sub)) return handoffHit(`opencode machine ${sub}`, seg);
    } else if (head === "ssh") {
      const host = sshHostToken(toks);
      if (host && isFleetHost(host)) return handoffHit(`ssh ${host}`, seg);
    } else if (head === "scp") {
      if (scpHasFleetTarget(toks)) return handoffHit("scp to fleet host", seg);
    } else if (ORCHESTRATOR_MUTATIONS.fileOps.has(head)) {
      if (toks.slice(1).some(isMachineRoutePath)) return handoffHit(`${head} at machine-route path`, seg);
    }
    // Kit scripts that mutate state: invoked directly, or via a runner
    // (`node …/pair.mjs`, `bash …/provision.sh`). A bare filename as a grep
    // argument is not an invocation — head must be the script or a runner.
    if (ORCHESTRATOR_MUTATIONS.kitScripts.has(head)) {
      return handoffHit(`kit script ${head}`, seg);
    }
    if (["node", "bash", "sh", "zsh", "python3", "python"].includes(head)) {
      const script = toks
        .slice(1)
        .find((t) => !t.startsWith("-") && ORCHESTRATOR_MUTATIONS.kitScripts.has(baseName(t).toLowerCase()));
      if (script) return handoffHit(`kit script ${baseName(script).toLowerCase()}`, seg);
    }
  }
  return null;
}

// ── lane-workflow (owner 2026-12-28, LRN-20261228-j5f) ─────────────────────
// LANE sessions (any agent except orchestrator; unknown fails open) work in
// a git worktree on a transient omos/<slug> branch, then land by squash-
// merging into main and auto-pushing. The hook only sees one tool call at a
// time, so worktree context is detected mechanically from the event workdir,
// a `cd` / `git -C` target, or a `/.slim/worktrees/` path — and the landing
// commit is distinguished from iterative main work by the preceding
// `git merge --squash omos/<slug>` in the same command or the same session
// (one-shot pending flag, consumed by the next main-checkout commit).
// Plain `git commit` / `git merge` / `git cherry-pick` / `git am` /
// `git rebase` on the main checkout outside a worktree are the violation
// class. `git push` (auto-push) and read-only git are always allowed, and
// orchestrator sessions are untouched (handled before this rule runs).
const LANE_GIT_MUTATIONS = new Set(["cherry-pick", "am", "rebase"]);

function isWorktreePath(p) {
  if (typeof p !== "string" || !p.trim()) return false;
  const n = p.replace(/\\/g, "/");
  return (
    n.includes("/.slim/worktrees/") ||
    n.startsWith(".slim/worktrees/") ||
    n === ".slim/worktrees"
  );
}

function eventWorkdir(event) {
  for (const v of [
    event?.input?.workdir,
    event?.input?.directory,
    event?.workdir,
    event?.directory,
  ]) {
    if (typeof v === "string" && v.trim()) return v.trim();
  }
  return null;
}

// Parse a stripped `git ...` segment: skip global flags (-C/-c/--git-dir/
// --work-tree take values) and return { sub, args, target } or null.
function gitSegmentInfo(toks) {
  if (!toks.length || baseName(toks[0]).toLowerCase() !== "git") return null;
  let target = null;
  for (let i = 1; i < toks.length; i++) {
    const t = toks[i];
    if (t === "-C" || t === "--work-tree" || t === "--git-dir") {
      if (i + 1 < toks.length) target = toks[++i];
      continue;
    }
    if (t.startsWith("--git-dir=") || t.startsWith("--work-tree=")) {
      target = t.slice(t.indexOf("=") + 1);
      continue;
    }
    if (t === "-c" || t.startsWith("-c")) {
      if (t === "-c") i++;
      continue;
    }
    if (t.startsWith("-") && t !== "-") continue;
    return { sub: t.toLowerCase(), args: toks.slice(i + 1), target };
  }
  return null;
}

function laneGitHit(label, seg) {
  return {
    label,
    message:
      "[fleet-guard] Lane workflow: work in a worktree: git worktree add " +
      "<abs>/.slim/worktrees/<slug> -b omos/<slug>; land via merge --squash " +
      "+ commit + push. Lanes do iterative work on the omos/<slug> branch " +
      "in the worktree (pathspec commits), then squash-merge into main " +
      "from the main checkout and auto-push main. Blocked: " +
      snippet(seg) +
      ". Read-only git stays allowed; `git push` to main is review-gated.",
  };
}

// ── review gate (owner 2026-12-28): receipt-gated lane push ────────────────
// The appdev-review stage writes `.slim/reviews/<slug>.json` (gitignored
// via `.slim/`) after the squash-merge landing commit, bound to that
// landing HEAD; the push is the only gated step. Design: option (a) — the
// build lane runs the appdev-review stage itself before pushing (a separate
// review lane is equally fine — the gate only reads the receipt), so the
// flow never deadlocks: a blocked push keeps its slug armed, no re-merge.
// Receipt shape:
//   { slug, tier: "trivial"|"bounded"|"risky"|"large",
//     verdict: "NO_ISSUES"|"findings"|...,
//     evidence: { mechanical_gates: [...], e2e: "<result or documented N/A>" },
//     reviewed_head: "<landing HEAD sha>", timestamp: "<ISO-8601>" }
// Tier matrix: trivial → receipt alone (slug + HEAD binding); bounded →
// NO_ISSUES + mechanical_gates; risky/large → NO_ISSUES + mechanical_gates
// + e2e. Stale receipt (reviewed_head no longer the current HEAD) = invalid.
// Env overrides (tests): FLEET_REVIEW_DIR, FLEET_REVIEW_HEAD.
const REVIEW_TIERS = new Set(["trivial", "bounded", "risky", "large"]);

function reviewRepoRoot(dir) {
  if (typeof dir !== "string" || !dir) return process.cwd();
  const marker = "/.slim/worktrees/";
  const idx = dir.replace(/\\/g, "/").indexOf(marker);
  return idx >= 0 ? dir.slice(0, idx) || "/" : dir;
}

function reviewReceiptPath(slug, effective, projectDir) {
  if (typeof process.env.FLEET_REVIEW_DIR === "string" && process.env.FLEET_REVIEW_DIR.trim()) {
    return path.join(process.env.FLEET_REVIEW_DIR.trim(), `${slug}.json`);
  }
  return path.join(
    reviewRepoRoot(effective ?? projectDir ?? process.cwd()),
    ".slim", "reviews", `${slug}.json`,
  );
}

function currentReviewHead(effective, projectDir) {
  if (typeof process.env.FLEET_REVIEW_HEAD === "string") {
    return process.env.FLEET_REVIEW_HEAD.trim();
  }
  const root = reviewRepoRoot(effective ?? projectDir ?? process.cwd());
  try {
    const res = spawnSync("git", ["rev-parse", "HEAD"], {
      cwd: root, encoding: "utf8", timeout: 3000, windowsHide: true,
    });
    if (res.status === 0 && typeof res.stdout === "string" && res.stdout.trim()) {
      return res.stdout.trim();
    }
  } catch { /* fail-closed: caller rejects receipts when HEAD is unavailable */ }
  return null;
}

function evidencePresent(evidence, keys) {
  if (!evidence || typeof evidence !== "object" || Array.isArray(evidence)) return false;
  for (const key of keys) {
    const v = evidence[key];
    if (Array.isArray(v) && v.some((x) => typeof x === "string" && x.trim())) return true;
    if (typeof v === "string" && v.trim()) return true;
  }
  return false;
}

function tierRequirement(tier) {
  if (tier === "trivial") return "tier 'trivial' (no verdict/evidence beyond slug + reviewed_head binding)";
  if (tier === "bounded") return "tier 'bounded': verdict NO_ISSUES + evidence.mechanical_gates (non-empty)";
  if (tier === "risky" || tier === "large") {
    return `tier '${tier}': verdict NO_ISSUES + evidence.mechanical_gates (non-empty) + evidence.e2e (result or documented N/A)`;
  }
  return "tier 'trivial' | 'bounded' | 'risky' | 'large'";
}

function validateReviewReceipt(receipt, slug, head) {
  if (!receipt || typeof receipt !== "object" || Array.isArray(receipt)) {
    return { ok: false, reason: "receipt is not a JSON object" };
  }
  if (receipt.slug !== slug) {
    return { ok: false, reason: `receipt slug ${JSON.stringify(receipt.slug)} != omos/${slug}` };
  }
  if (!REVIEW_TIERS.has(receipt.tier)) {
    return { ok: false, reason: `receipt tier ${JSON.stringify(receipt.tier)} is not one of trivial|bounded|risky|large` };
  }
  if (typeof receipt.reviewed_head !== "string" || !receipt.reviewed_head.trim()) {
    return { ok: false, reason: "receipt has no reviewed_head" };
  }
  if (typeof head !== "string" || !head.trim()) {
    return { ok: false, reason: "current HEAD unavailable; cannot verify reviewed_head binding" };
  }
  if (!/^(?:[0-9a-f]{40}|[0-9a-f]{64})$/i.test(receipt.reviewed_head)) {
    return { ok: false, reason: "reviewed_head must be a full 40- or 64-character commit hash" };
  }
  if (receipt.reviewed_head.toLowerCase() !== head.toLowerCase()) {
    return { ok: false, reason: `stale receipt: reviewed_head ${receipt.reviewed_head} != current HEAD ${head} — re-run the review after the landing commit` };
  }
  if (typeof receipt.timestamp !== "string" || !receipt.timestamp.trim() || Number.isNaN(Date.parse(receipt.timestamp))) {
    return { ok: false, reason: "receipt has no valid ISO-8601 timestamp" };
  }
  if (receipt.tier === "trivial") return { ok: true };
  if (receipt.verdict !== "NO_ISSUES") {
    return { ok: false, reason: `verdict is ${JSON.stringify(receipt.verdict)}, not NO_ISSUES (findings/ESCALATE need another round)` };
  }
  if (!evidencePresent(receipt.evidence, ["mechanical_gates", "mechanical"])) {
    return { ok: false, reason: "evidence.mechanical_gates missing or empty" };
  }
  if ((receipt.tier === "risky" || receipt.tier === "large") &&
      !evidencePresent(receipt.evidence, ["e2e", "e2e_evidence"])) {
    return { ok: false, reason: "evidence.e2e missing (result or documented N/A) for risky/large" };
  }
  return { ok: true };
}

function checkReviewReceipt(slug, effective, projectDir) {
  const receiptPath = reviewReceiptPath(slug, effective, projectDir);
  let raw;
  try {
    raw = readFileSync(receiptPath, "utf8");
  } catch {
    return { ok: false, receiptPath, reason: `no receipt at ${receiptPath}`, requirement: tierRequirement(undefined) };
  }
  let receipt;
  try {
    receipt = JSON.parse(raw);
  } catch {
    return { ok: false, receiptPath, reason: `receipt at ${receiptPath} is not valid JSON`, requirement: tierRequirement(undefined) };
  }
  const verdict = validateReviewReceipt(receipt, slug, currentReviewHead(effective, projectDir));
  if (verdict.ok) return { ok: true, receiptPath };
  return { ok: false, receiptPath, reason: verdict.reason, requirement: tierRequirement(receipt?.tier) };
}

// `git push` positionals: remote first, refspec second; value-taking flags
// (and --flag=value forms) are skipped. Returns {remote, dest} (null = absent).
function gitPushTarget(args) {
  const valueFlags = new Set(["--set-upstream-to", "--push-option", "-o", "--exec", "--receive-pack"]);
  const booleanFlags = new Set(["-u", "--set-upstream"]);
  const positionals = [];
  for (let i = 0; i < args.length; i++) {
    const t = args[i];
    if (t.startsWith("--") && t.includes("=")) continue;
    if (valueFlags.has(t)) { i++; continue; }
    if (booleanFlags.has(t)) continue;
    if (t.startsWith("-") && t !== "-") continue;
    positionals.push(t);
  }
  return {
    remote: positionals[0] ?? null,
    dest: positionals.length > 1 ? positionals[1] : null,
  };
}

function pushDestBranch(dest) {
  if (!dest) return null;
  const d = dest.includes(":") ? dest.split(":")[1] : dest;
  return d.replace(/^refs\/heads\//, "");
}

function reviewGateHit(slug, gate, seg) {
  return {
    kind: "review-gate",
    label: `review gate for omos/${slug}`,
    message:
      `[fleet-guard] Review gate: push to main needs a review receipt ` +
      `at ${gate.receiptPath} for omos/${slug} — ${gate.reason}. Required: ` +
      `${gate.requirement}. Run the appdev-review stage (skill) in this lane ` +
      `(or dispatch a review lane to write the receipt bound to the landing ` +
      `HEAD), then push again — the landing is already done; the blocked ` +
      `push stays armed, no re-merge needed. Blocked: ${snippet(seg)}.`,
  };
}

function classifyLaneGit(command, event, sessionID, projectDir) {
  let cwdOverride = eventWorkdir(event); // null = main checkout (outside a worktree)
  let pendingLocal = false;
  let squashSlugLocal = null; // slug armed by a `merge --squash omos/<slug>` earlier in this command
  for (const seg of splitSegments(command)) {
    const toks = stripCommandPrefixes(tokenize(seg));
    if (!toks.length) continue;
    const head = baseName(toks[0]).toLowerCase();
    if (head === "cd") {
      if (typeof toks[1] === "string" && toks[1]) cwdOverride = toks[1];
      continue;
    }
    if (head !== "git") continue;
    const info = gitSegmentInfo(toks);
    if (!info) continue;
    const effective = info.target ?? cwdOverride;
    const inWorktree = effective ? isWorktreePath(effective) : false;
    if (info.sub === "merge") {
      if (inWorktree) continue;
      const squash = info.args.some((a) => a === "--squash");
      const omosArg = info.args.find(
        (a) => !a.startsWith("-") && a.startsWith("omos/"),
      );
      if (squash && omosArg) {
        pendingLocal = true;
        const slug = omosArg.slice("omos/".length);
        if (/^[A-Za-z0-9._-]+$/.test(slug)) {
          squashSlugLocal = slug;
          if (typeof sessionID === "string" && sessionID) {
            laneReviewPending.set(sessionID, slug);
            keepBounded();
          }
        }
        if (typeof sessionID === "string" && sessionID) {
          laneSquashPending.set(sessionID, true);
          keepBounded();
        }
        continue;
      }
      return laneGitHit("git merge on main checkout", seg);
    }
    if (info.sub === "commit") {
      if (inWorktree) continue;
      if (pendingLocal || (typeof sessionID === "string" && laneSquashPending.get(sessionID))) {
        pendingLocal = false;
        if (typeof sessionID === "string" && sessionID) laneSquashPending.delete(sessionID);
        continue;
      }
      return laneGitHit("git commit on main checkout", seg);
    }
    if (LANE_GIT_MUTATIONS.has(info.sub)) {
      if (inWorktree) continue;
      return laneGitHit(`git ${info.sub} on main checkout`, seg);
    }
    if (info.sub === "push") {
      // Lane branches are never pushed (j5f) — defense in depth.
      if (info.args.some((a) => !a.startsWith("-") && /^(?:refs\/heads\/)?omos\//.test(a))) {
        return laneGitHit("git push of omos/<slug> branch", seg);
      }
      const { remote, dest } = gitPushTarget(info.args);
      const destBranch = pushDestBranch(dest);
      // Explicit non-main refspecs are not landing pushes. With no refspec,
      // the configured upstream may target main; treat that conservatively as
      // a main push whenever a landing receipt is armed.
      const isMainPush = destBranch === "main" || destBranch === null;
      if (!isMainPush) continue;
      const slug =
        squashSlugLocal ??
        (typeof sessionID === "string" ? laneReviewPending.get(sessionID) : undefined);
      if (!slug) continue; // no landing armed this session → fail-open (pre-landing push / reloaded hook)
      const gate = checkReviewReceipt(slug, effective, projectDir);
      if (gate.ok) {
        if (typeof sessionID === "string" && sessionID) laneReviewPending.delete(sessionID);
        squashSlugLocal = null;
        continue;
      }
      return reviewGateHit(slug, gate, seg);
    }
    // pull / fetch / add / log / status / diff / show / branch /
    // worktree / stash / ...: always allowed.
  }
  return null;
}

// ── agent identity (spec's chat.message Map, v2-resolved) ───────────────────
function learnAgent(sessionID, agent) {
  if (
    typeof sessionID !== "string" ||
    !sessionID ||
    typeof agent !== "string" ||
    !agent
  ) {
    return;
  }
  agentBySession.set(sessionID, agent.trim().toLowerCase());
  keepBounded();
}

// event.agent (v2 tool/context events carry it) wins; the learned map is the
// fallback. undefined = genuinely unknown → callers fail open.
function resolveAgent(event) {
  const direct =
    typeof event?.agent === "string" ? event.agent.trim().toLowerCase() : "";
  const sid =
    typeof event?.sessionID === "string" ? event.sessionID : undefined;
  if (direct) {
    learnAgent(sid, direct);
    return direct;
  }
  if (!sid) return undefined;
  const learned = agentBySession.get(sid);
  return typeof learned === "string" ? learned : undefined;
}

// ── stack-aware skill reminder (component 6) ────────────────────────────────
function expandTilde(p) {
  if (p === "~") return homedir();
  if (p.startsWith("~/")) return `${homedir()}/${p.slice(2)}`;
  return p;
}

// Lazy session-directory pull: ctx.session.get (Session info carries
// `directory`; the vendored plugin reads `response.data` ?? `response`
// defensively) → cache per session → ctx.location fallback. Fail-open:
// unresolved directory = no reminder, never a throw.
async function resolveSessionDirectory(sessionID, ctx) {
  const cached = directoryBySession.get(sessionID);
  if (typeof cached === "string" && cached) return cached;
  let dir;
  try {
    if (typeof ctx?.session?.get === "function") {
      const response = await ctx.session.get({ sessionID });
      const info =
        response &&
        typeof response === "object" &&
        response.data &&
        typeof response.data === "object"
          ? response.data
          : response;
      if (info && typeof info.directory === "string" && info.directory) {
        dir = info.directory;
      }
    }
  } catch (err) {
    stderrOnce("session-get", err);
  }
  if (!dir && typeof ctx?.location?.directory === "string" && ctx.location.directory) {
    dir = ctx.location.directory;
  }
  if (dir) {
    directoryBySession.set(sessionID, dir);
    keepBounded();
  }
  return dir;
}

// Manifest lookup: path-prefix (absolute/~) or directory-marker matches;
// longest match wins, ties → first in list; "*" default catches the rest.
function matchStack(dir) {
  if (typeof dir !== "string" || !dir) return undefined;
  const d = dir.replace(/\\/g, "/");
  let best;
  let bestLen = -1;
  for (const entry of STACK_MANIFEST) {
    const raw = String(entry?.match ?? "*");
    if (raw === "*") {
      if (best === undefined) {
        best = entry;
        bestLen = 0;
      }
      continue;
    }
    const expanded = expandTilde(raw).replace(/\\/g, "/");
    let hit = false;
    if (expanded.startsWith("/") || expanded.startsWith("~")) {
      hit =
        d === expanded ||
        d.startsWith(expanded.endsWith("/") ? expanded : `${expanded}/`);
    } else {
      // Directory marker: presence inside the session dir identifies the stack.
      try {
        hit = existsSync(`${d.replace(/\/+$/, "")}/${raw}`);
      } catch {
        hit = false;
      }
    }
    if (hit && expanded.length > bestLen) {
      best = entry;
      bestLen = expanded.length;
    }
  }
  return best;
}

// Skills minus the exclude globs (owner-tunable; e.g. expo* for demo-app).
function relevantSkills(stack) {
  if (!stack || !Array.isArray(stack.skills)) return [];
  const excludes = Array.isArray(stack.exclude) ? stack.exclude : [];
  return stack.skills
    .map((s) => String(s))
    .filter((name) => !excludes.some((g) => globToRegExp(String(g)).test(name)));
}

// Once per session (outcome settled: injected OR deterministically empty),
// non-orchestrator only, fail-open everywhere. An UNRESOLVED directory does
// not settle — the next context assembly retries (cheap: one session.get).
async function nudge(event, ctx) {
  const sid =
    typeof event?.sessionID === "string" ? event.sessionID : undefined;
  if (!sid || nudged.has(sid)) return;
  const direct =
    typeof event?.agent === "string" ? event.agent.trim().toLowerCase() : "";
  const agent = direct || agentBySession.get(sid);
  if (!agent || agent === ORCHESTRATOR) return;
  const dir = await resolveSessionDirectory(sid, ctx);
  if (!dir) return; // unresolved — retry next assembly, no reminder yet
  const skills = relevantSkills(matchStack(dir));
  nudged.set(sid, true); // outcome settled — once per session
  keepBounded();
  if (!skills.length) return; // default/unknown stack → no reminder
  // Guard: event.system may be missing or not an array — init before push
  // (fleet-attrib precedent). Marker dedupe as second insurance.
  if (!Array.isArray(event.system)) event.system = [];
  if (
    event.system.some(
      (p) => p && typeof p.text === "string" && p.text.startsWith(NUDGE_PREFIX),
    )
  ) {
    return;
  }
  event.system.push({
    type: "text",
    text:
      `${NUDGE_PREFIX} skill routing (agent: ${agent}, stack: ${dir}): ` +
      `load the relevant skills as needed: ${skills.join(", ")}.`,
  });
}

// ── delegation self-heal (mutation only) ────────────────────────────────────
// See SESSION_MGMT_RE/SESSION_ID_RE above. Strips a misused `sessionID` from a
// subagent/task call so a fresh delegation succeeds instead of erroring (which
// is what drove the session.create fallback). A sessionID is legitimate ONLY
// when it resolves to one of the CALLER's own children; own ids, placeholders,
// and well-formed-but-nonexistent/foreign ids are all stripped. Returns the
// (possibly new) input object; never returns a deny. Fail-open.
async function selfHealDelegation(event, ctx) {
  const input = event?.input;
  if (normalizeToolName(event?.tool) !== SUBAGENT_TOOL) return input;
  if (!input || typeof input !== "object") return input;
  const sid = input.sessionID;
  if (typeof sid !== "string" || !sid) return input;
  const caller =
    typeof event?.sessionID === "string" ? event.sessionID : undefined;
  let bad = (caller !== undefined && sid === caller) || !SESSION_ID_RE.test(sid);
  // A well-formed id still has to resolve to a child of THIS session. When we
  // cannot verify (no session.get capability), the id is unusable — a fresh
  // child is always safe, so fail closed at the delegation boundary.
  if (!bad) {
    if (typeof ctx?.session?.get !== "function") {
      bad = true;
    } else {
      try {
        const info = await ctx.session.get({ sessionID: sid });
        const rec =
          info && typeof info === "object" && info.data && typeof info.data === "object"
            ? info.data
            : info;
        const parentID =
          rec && typeof rec.parentID === "string"
            ? rec.parentID
            : rec && typeof rec.parent_id === "string"
              ? rec.parent_id
              : undefined;
        bad = !(parentID !== undefined && caller !== undefined && parentID === caller);
      } catch {
        bad = true; // unknown/unreadable id -> treat the call as a new delegation
      }
    }
  }
  if (!bad) return input;
  const next = { ...input };
  delete next.sessionID;
  logDrift("delegation-selfheal", {
    sessionID: caller ?? null,
    agent: resolveAgent(event),
    tool: event?.tool,
    detail: `stripped sessionID ${JSON.stringify(sid).slice(
      0,
      60,
    )} — not a child of the caller; treated as a new child`,
  });
  return next;
}

// ── rule evaluation (pure decision; tripwires logged inside) ────────────────
function evaluateBefore(event, projectDir) {
  const tool = normalizeToolName(event?.tool);
  const agent = resolveAgent(event);
  const sessionID =
    typeof event?.sessionID === "string" ? event.sessionID : undefined;
  const input = event?.input;

  if (EDIT_TOOLS.has(tool)) {
    const targets = extractEditTargets(tool, input);
    const codeHits = [];
    const uncategorized = [];
    for (const raw of targets) {
      const cls = classifyPath(pathCandidates(raw, projectDir));
      if (cls === "code") codeHits.push(raw);
      else if (cls === null) uncategorized.push(raw);
    }
    if (uncategorized.length) {
      logDrift("uncategorized-path", {
        sessionID,
        agent: agent ?? null,
        tool,
        detail: `edit target(s) matched neither BOUNDARY list: ${uncategorized
          .join(", ")
          .slice(0, 400)}`,
      });
    }
    if (!codeHits.length) return null;
    if (agent === undefined) {
      // Fail-open on unknown agent — but tripwire a would-be code edit.
      logDrift("unknown-agent", {
        sessionID: sessionID ?? null,
        agent: null,
        tool,
        detail: `fail-open: code edit by UNKNOWN agent on ${codeHits
          .join(", ")
          .slice(0, 400)}`,
      });
      return null;
    }
    if (agent !== ORCHESTRATOR) return null; // lanes may edit code
    return {
      kind: "edit-deny",
      agent,
      detail: `code edit by orchestrator: ${codeHits.join(", ").slice(0, 400)}`,
      message:
        "Orchestrator sessions schedule and delegate; they do not edit code. " +
        `Dispatch a fixer/designer lane for this change. Blocked: ${codeHits
          .join(", ")
          .slice(0, 400)}. (Docs/config exception: ${BOUNDARY.docs.join(
          ", ",
        )}. Override boundary in fleet-guard.js BOUNDARY.)`,
    };
  }

  if (SHELL_TOOLS.has(tool)) {
    const command =
      input && typeof input.command === "string" ? input.command : null;
    if (!command) return null;
    // Orchestrator-only handoff first (owner 2026-12-28): mutation-class
    // infra ops dispatch a fixer lane; lanes keep full exec ability and
    // unknown agents fail open (the routing rule below still applies).
    if (agent === ORCHESTRATOR) {
      const mut = classifyOrchestratorMutation(command);
      if (mut) {
        return {
          kind: "orchestrator-handoff",
          agent,
          detail: `${mut.label}: ${snippet(command)}`,
          message: mut.message,
        };
      }
    }
    // Lane-workflow (owner 2026-12-28): lanes work in a worktree and land
    // via squash-merge + commit + push; orchestrator unchanged above,
    // unknown agents fail open.
    if (agent !== undefined && agent !== ORCHESTRATOR) {
      const lane = classifyLaneGit(command, event, sessionID, projectDir);
      if (lane) {
        return {
          kind: "lane-workflow",
          agent,
          detail: `${lane.label}: ${snippet(command)}`,
          message: lane.message,
        };
      }
    }
    const hit = classifyCommand(command, event);
    if (!hit) return null;
    if (agent === undefined) {
      // Fail-open on unknown agent — but tripwire the heavy pattern.
      logDrift("unknown-agent", {
        sessionID: sessionID ?? null,
        agent: null,
        tool,
        detail: `fail-open: heavy ${hit.kind} command by UNKNOWN agent: ${snippet(command)}`,
      });
      return null;
    }
    return {
      kind: "routing-deny",
      agent,
      detail: `${hit.kind}: ${snippet(command)}`,
      message: hit.message,
    };
  }

  // Delegation hardening: a primary orchestrator creating/moving sessions
  // through Code Mode execute bypasses the subagent tool and spawns a
  // parentless orchestrator session. Refuse it; lanes (non-orchestrators)
  // are left alone, and an unknown agent fails open (tripwired).
  if (tool === EXECUTE_TOOL) {
    const code = input && typeof input.code === "string" ? input.code : null;
    if (!code || !SESSION_MGMT_RE.test(code)) return null;
    if (agent === undefined) {
      logDrift("unknown-agent", {
        sessionID: sessionID ?? null,
        agent: null,
        tool,
        detail: `fail-open: session mgmt by UNKNOWN agent via execute: ${snippet(
          code,
        )}`,
      });
      return null;
    }
    if (!ORCHESTRATOR_AGENTS.has(agent)) return null; // lanes may
    return {
      kind: "session-deny",
      agent,
      detail: `session mgmt via execute: ${snippet(code)}`,
      message:
        "Primary orchestrators delegate with the subagent tool; they never " +
        "create, move, or drive sessions (session.create / session.move / " +
        `session.prompt). Dispatch a specialist via the subagent tool ` +
        `instead. Blocked: ${snippet(code)}. ` +
        "(fleet-work-rules §Delegation.)",
    };
  }

  return null;
}

// ── bypass-suspect (execute.after): the before hook cannot catch shell-based
// writes, so an orchestrator shell redirect/tee touching a CODE path is
// logged (never denied — after cannot refuse). ───────────────────────────────
function bypassWatch(event, projectDir) {
  const tool = normalizeToolName(event?.tool);
  if (!SHELL_TOOLS.has(tool)) return;
  const agent = resolveAgent(event);
  if (agent !== ORCHESTRATOR) return;
  const command =
    event?.input && typeof event.input.command === "string"
      ? event.input.command
      : null;
  if (!command) return;
  // Fresh regexes per call (no shared lastIndex state).
  const redirectRe =
    /(?:^|[\s|;&(])>{1,2}\s*(?:"([^"]+)"|'([^']+)'|([^\s;|&>]+))/g;
  const teeRe = /\btee\s+(?:-\w+\s+)*(?:"([^"]+)"|'([^']+)'|([^\s;|&]+))/g;
  const hits = new Set();
  for (const re of [redirectRe, teeRe]) {
    let m;
    while ((m = re.exec(command)) !== null) {
      const target = m[1] || m[2] || m[3];
      if (!target || target.startsWith("/dev/")) continue;
      if (classifyPath(pathCandidates(target, projectDir)) === "code") {
        hits.add(target);
      }
    }
  }
  if (hits.size) {
    logDrift("bypass-suspect", {
      sessionID: event?.sessionID ?? null,
      agent,
      tool,
      detail: `orchestrator shell write targeting code path(s): ${[...hits]
        .join(", ")
        .slice(0, 300)} — command: ${snippet(command)}`,
    });
  }
}

// ── plugin entry (v2.5.1 host shape: { id, setup }) ─────────────────────────

const setupGuard = async (ctx) => {
  const projectDir =
    typeof ctx?.location?.directory === "string" && ctx.location.directory
      ? ctx.location.directory
      : process.cwd();

  // (a)+(d) agent learning + stack-aware skill reminders — v2 session hooks.
  // `context` fires per LLM request carrying {sessionID, agent, system};
  // `model.request` is a learning backstop. Both fail-open. The context hook
  // is async (awaited by the host dispatcher — fleet-wake precedent) because
  // the one-time directory pull awaits ctx.session.get.
  if (typeof ctx?.session?.hook === "function") {
    await ctx.session.hook("context", async (event) => {
      try {
        learnAgent(event?.sessionID, event?.agent);
        await nudge(event, ctx);
      } catch (err) {
        stderrOnce("context", err);
      }
    });
    await ctx.session.hook("model.request", (event) => {
      try {
        learnAgent(event?.sessionID, event?.agent);
      } catch (err) {
        stderrOnce("model.request", err);
      }
    });
  }

  // (b) the two deny rules. ONLY an intentional decision throws; any guard
  // bug is swallowed (fail-open) so a broken guard never bricks a session.
  if (typeof ctx?.tool?.hook === "function") {
    await ctx.tool.hook("execute.before", async (event) => {
      // Delegation self-heal runs FIRST and mutates input only (own-guard so
      // a self-heal bug can never suppress the deny rules below). NOTE: the
      // delegation tool is not routed through this hook on all hosts — the
      // tool.transform wrapper below is the primary seam; this is a backstop.
      try {
        const healed = await selfHealDelegation(event, ctx);
        if (healed !== event.input) event.input = healed;
      } catch (err) {
        stderrOnce("selfheal", err);
      }
      let decision = null;
      try {
        decision = evaluateBefore(event, projectDir);
      } catch (err) {
        stderrOnce("before", err);
        return; // fail-open on guard bugs
      }
      if (decision) {
        logDrift(decision.kind, {
          sessionID: event?.sessionID,
          agent: decision.agent,
          tool: event?.tool,
          detail: decision.detail,
        });
        throw new Error(decision.message); // v2 refuses the call
      }
    });
    await ctx.tool.hook("execute.after", (event) => {
      try {
        bypassWatch(event, projectDir);
      } catch (err) {
        stderrOnce("after", err);
      }
    });
    // Delegation self-heal — PRIMARY seam. The subagent/task tool is NOT
    // routed through execute.before; it is wrapped here (native v2
    // tool.transform), exactly as the Slim preset wrapper does. We strip a
    // misused sessionID from the args before the tool's own validation runs,
    // so a fresh delegation succeeds instead of erroring into the
    // session.create fallback. Fail-open.
    if (typeof ctx?.tool?.transform === "function") {
      try {
        const wrapped = new WeakSet();
        await ctx.tool.transform((draft) => {
          // Register under every host name the delegation tool may use
          // (host normalization maps task -> subagent, but a host may register
          // the raw `task`); the WeakSet dedupes a shared execute fn.
          for (const name of DELEGATION_TOOL_NAMES) {
            try {
              draft.update(name, (tool) => {
                if (typeof tool?.execute !== "function" || wrapped.has(tool.execute))
                  return;
                const execute = tool.execute;
                const healed = async (input, context) => {
                  let next = input;
                  try {
                    next = await selfHealDelegation(
                      {
                        tool: SUBAGENT_TOOL,
                        input,
                        sessionID: context?.sessionID,
                        agent: context?.agent,
                      },
                      ctx,
                    );
                  } catch (err) {
                    stderrOnce("selfheal", err);
                  }
                  return execute.call(tool, next, context);
                };
                wrapped.add(healed);
                tool.execute = healed;
              });
            } catch (err) {
              stderrOnce("selfheal-transform", err);
            }
          }
        });
      } catch (err) {
        stderrOnce("selfheal-transform-reg", err);
      }
    }
  } else {
    // Degraded host: rules inactive, loudly. Never brick the session.
    stderrOnce(
      "tool-domain",
      new Error("ctx.tool.hook unavailable — edit/routing rules INACTIVE"),
    );
  }

  // (c) permission tripwire — v2.5.1's only permission hook is `evaluate`.
  // Observability only: event.effect is never touched.
  if (typeof ctx?.permission?.hook === "function") {
    await ctx.permission.hook("evaluate", (event) => {
      try {
        logDrift("permission", {
          sessionID: event?.sessionID,
          agent: event?.agent,
          tool: event?.action,
          detail: `effect=${event?.effect} resources=${JSON.stringify(
            event?.resources ?? null,
          )?.slice(0, 300)}`,
        });
      } catch (err) {
        stderrOnce("permission", err);
      }
    });
  }
};


// --- attrib feature (fleet-attrib) -------------------------------------
// Body kept verbatim from fleet-attrib.js (own /health enrichment, health
// cache/inflight, attribUntil window). Renames only: log -> attribLog,
// PREFIX -> ATTRIB_PREFIX; the identical local providerOf was dropped in
// favour of the shared one above.
// Provider -> model-host map, same style as fleet-wake.js's PROVIDER_ALIASES
// (sibling plugin; plugins cannot import each other, so the small map is
// duplicated here, extended with each host's health URL + label parts).
// The health URL is PER PROVIDER — never one URL for both hosts.
const MODEL_HOSTS = [
  {
    // Any element-win provider qualifies (element-win-strata is the fleet
    // default; the regex covers siblings without hardcoding a roster).
    match: /element-win/i,
    provider: "element-win-strata",
    engine: "Basalt",
    host: "element-windows",
    ip: "192.168.0.222",
    healthUrl: "http://192.168.0.222:16394/health", // Basalt, no auth
    // Basalt's open /health exposes loaded/loading + queue_limits.
    basaltVocab: true, // GpuBusy/EngineDied/queue_timeout/... strings are Basalt's
    precheckFields:
      "loaded/loading, queue_limits.waiting, refused.full, refused.timeout",
    // [directive label, parsed health value] pairs for the "Live health:" tail.
    healthPairs: [
      ["loaded", "loaded"],
      ["loading", "loading"],
      ["waiting", "waiting"],
      ["refused.full", "full"],
      ["refused.timeout", "timeout"],
    ],
  },
  {
    // cashew runs the Strata engine (qwen4-35b-a3b-balanced @262144 ctx).
    // Its open /health exposes status/loaded/model but NO queue state — see
    // the header note; enrichment uses what IS public.
    match: /cashew/i,
    provider: "cashew-strata",
    engine: "Strata",
    host: "cashew",
    ip: "192.168.0.166",
    healthUrl: "http://192.168.0.166:8081/health", // Strata, no auth; Steam owns 8080
    basaltVocab: false, // Basalt's strings are NOT claimed for cashew
    precheckFields: "status, loaded, model",
    healthPairs: [
      ["status", "status"],
      ["loaded", "loaded"],
      ["model", "model"],
    ],
  },
];
const BASEALT_HOST = MODEL_HOSTS[0];

// Generic connection/host-down errors — NOT host-specific: only counted
// when the provider is a mapped model host (busy-wait/fleet-wake precedent).
const HOST_DOWN_RE =
  /ECONNREFUSED|ETIMEDOUT|EHOSTUNREACH|EHOSTDOWN|ENETUNREACH|fetch failed|socket hang up|other side closed|terminated/i;
// Basalt-UNIQUE shapes: safe to match on text alone when the provider is
// unknown or Basalt-family (busy-wait precedent — these strings are Basalt's),
// no provider needed. NEVER claimed for a cashew event (different engine):
// cashew's saturation shapes are caught by the generic gating below —
// verified from Strata source (terminal/serve/server.py): QueueWaitExpired ->
// 429 rate_limit_error (code queue_wait_timeout), admission_full ->
// rate_limit_error, draining/GpuBusy/EngineStarting/EngineStuck/ModelBusy ->
// 503 server_error. No speculative Strata-only strings are added here.
const BASEALT_TEXT = /GPU is in use|GpuBusy|another program|queue_timeout|EngineError|EngineDied|EngineStartError|WakeBlocked|KvRoomRefused|context_overflow|context_no_room|context_kv_room/i;
// Generic error TYPE strings BOTH fleet model hosts emit (429 rate_limit_error /
// 503 overloaded_error / 503 server_error — Strata's verified from source, see
// BASEALT_TEXT comment). Other providers emit similar types too, so these are
// PROVIDER-GATED to a mapped model host (busy-wait's deliberate
// rate_limit_exceeded exclusion, same reasoning).
const MODEL_HOST_TYPES = /rate_limit_error|overloaded_error|server_error/i;

const HEALTH_TIMEOUT_MS = 3_000;
const HEALTH_CACHE_TTL_MS = 5_000; // many sessions assemble context at once
// Attribution window: same shape as busy-wait's pause window — the label is
// fleet-wide and lasts as long as the condition plausibly does (refreshed on
// every new attributed failure).
const ATTR_WINDOW_MS = 10 * 60 * 1000;
const ATTRIB_PREFIX = "[model-host]";

const attribLog = (...args) => console.error("[fleet-attrib]", ...args);

// Module-global on purpose: an attributed failure labels the model-host
// condition for EVERY session on this box (same reasoning as busyUntil in
// basalt-busy-wait.js / upSince in fleet-wake.js). With two model hosts the
// label tracks the MOST RECENTLY attributed failure (last writer wins within
// the window); the directive always names its own host + health URL.
let attribUntil = 0;
let lastAttrib = null; // { host, label, hostDown }

const statusOf = (event) => event?.error?.status ?? event?.error?.statusCode;

// Resolve the provider to its model-host entry (fleet-wake.js-style map
// lookup, case-insensitive like the element-win regex precedent); null for
// providers outside the fleet's model hosts.
const hostFor = (providerId) => {
  const pid = String(providerId ?? "");
  if (!pid) return null;
  return MODEL_HOSTS.find((h) => h.match.test(pid)) ?? null;
};

// "failed with <status/type>" — HTTP status + error type when present, and
// when a Basalt-unique token matched AND it is Basalt's vocabulary to claim
// (unknown/Basalt-family provider), the token rides along in parens (the
// status alone hides e.g. KvRoomRefused's specific cause). A cashew event
// never carries Basalt tokens. No status -> the matched token, else the
// HOST_DOWN shape, else the type, else a generic fallback.
const describeFailure = (event, msg, host) => {
  const status = Number(statusOf(event));
  const type = String(event?.error?.type ?? "").trim();
  const token =
    !host || host.basaltVocab ? msg.match(BASEALT_TEXT)?.[0] : undefined;
  const hasStatus = Number.isFinite(status) && status > 0;
  if (hasStatus && token) return `HTTP ${status} (${token})`;
  if (hasStatus) return type ? `HTTP ${status} (${type})` : `HTTP ${status}`;
  return token || msg.match(HOST_DOWN_RE)?.[0] || type || "provider failure";
};

// Classify a failure as attributable to a fleet model host. Returns
// {host, label, hostDown} or null. Basalt-unique text suffices alone when the
// provider is unknown or Basalt-family; status / generic-type / connection
// shapes require a mapped model host (no cross-provider scope creep —
// busy-wait precedent). Basalt-unique strings are NEVER claimed for cashew.
const classify = (event) => {
  const msg = `${event?.error?.message ?? ""} ${event?.error?.type ?? ""}`;
  const host = hostFor(providerOf(event));
  if (!host || host.basaltVocab) {
    if (BASEALT_TEXT.test(msg))
      // No provider on the event (connection-level failure): the Basalt
      // vocabulary is still Basalt's — label it as such (precedent).
      return {
        host: host ?? BASEALT_HOST,
        label: describeFailure(event, msg, host),
        hostDown: false,
      };
  }
  if (!host) return null;
  const status = Number(statusOf(event));
  if (HOST_DOWN_RE.test(msg))
    return { host, label: describeFailure(event, msg, host), hostDown: true };
  if (MODEL_HOST_TYPES.test(msg))
    return { host, label: describeFailure(event, msg, host), hostDown: false };
  if (status === 429 || status === 503 || (status >= 500 && status <= 599))
    return { host, label: describeFailure(event, msg, host), hostDown: false };
  return null;
};

// Best-effort live health probe: 3s timeout, small TTL cache + single-flight
// PER HOST URL (many sessions assemble context concurrently; each host has
// its own cache so a Basalt probe never answers for cashew), NEVER throws —
// an unreachable/degraded host answers {ok:false, reason} and the directive
// degrades to the honest "(health precheck failed: ...)" tail.
const healthCache = new Map(); // healthUrl -> { at, value }
const healthInflight = new Map(); // healthUrl -> promise

async function fetchHealth(host) {
  const url = host.healthUrl;
  const now = Date.now();
  const cached = healthCache.get(url);
  if (cached && now - cached.at < HEALTH_CACHE_TTL_MS) return cached.value;
  if (healthInflight.has(url)) return healthInflight.get(url);
  const run = (async () => {
    try {
      const res = await fetch(url, {
        signal: AbortSignal.timeout(HEALTH_TIMEOUT_MS),
      });
      if (!res.ok) return { ok: false, reason: `HTTP ${res.status}` };
      const body = await res.json();
      // Parse per host shape: Basalt exposes queue_limits; Strata's open
      // /health does not (see header) — parse only what each exposes.
      const value = host.basaltVocab
        ? {
            ok: true,
            loaded: body?.loaded,
            loading: body?.loading,
            waiting: body?.queue_limits?.waiting,
            full: body?.queue_limits?.refused?.full,
            timeout: body?.queue_limits?.refused?.timeout,
          }
        : {
            ok: true,
            status: body?.status,
            loaded: body?.loaded,
            model: body?.model,
          };
      healthCache.set(url, { at: Date.now(), value });
      return value;
    } catch (err) {
      const value = { ok: false, reason: err?.message ?? String(err) };
      healthCache.set(url, { at: Date.now(), value });
      return value;
    }
  })();
  healthInflight.set(url, run);
  try {
    return await run;
  } finally {
    healthInflight.delete(url);
  }
}

const fmt = (v) => (v === undefined || v === null ? "n/a" : v);

const buildDirective = (attrib, health) => {
  const host = attrib.host;
  const head =
    `${ATTRIB_PREFIX} ${host.provider} (${host.engine} @ ${host.host}, ${host.ip}) ` +
    `failed with ${attrib.label}. This is a MODEL-HOST condition — do NOT ` +
    `debug or restart anything on this machine. Precheck: GET ${host.healthUrl} ` +
    `(no auth): ${host.precheckFields}.`;
  const tail = health.ok
    ? ` Live health: ${host.healthPairs
        .map(([label, key]) => `${label}=${fmt(health[key])}`)
        .join(", ")}.`
    : ` (health precheck failed: ${health.reason})`;
  const wake = attrib.hostDown
    ? ` If the precheck itself is unreachable (connection error), the host may be asleep: run \`wake ${host.host}\` and retry — fleet-wake auto-wakes on dispatch.`
    : "";
  return head + tail + wake;
};

const setupAttrib = async (ctx) => {
  if (typeof ctx?.session?.hook !== "function") return;
  // Observe failures; NEVER set event.decision (busy-wait/fleet-wake own
  // the retry decision — this plugin must not interfere with them).
  await ctx.session.hook("retry", (event) => {
    try {
      const hit = classify(event);
      if (!hit) return;
      const fresh = Date.now() >= attribUntil; // window just expired?
      attribUntil = Date.now() + ATTR_WINDOW_MS;
      lastAttrib = hit;
      if (fresh) attribLog(`attributing to model host: ${hit.label}`);
    } catch {
      /* fail-open: labeling is best-effort */
    }
  });

  // Label injection: async hook (awaited — fleet-wake precedent), so the
  // best-effort health fetch is the only added latency.
  await ctx.session.hook("context", async (event) => {
    try {
      if (Date.now() >= attribUntil || !lastAttrib) return;
      // Guard: event.system may be missing or not an array — init before
      // push (basalt-busy-wait.js precedent).
      if (!Array.isArray(event.system)) event.system = [];
      // Once per context assembly: any [model-host] part already present
      // suppresses a second push. busy-wait's PAUSE dedupes by its own
      // exact text — the two markers never collide.
      if (
        event.system.some(
          (p) =>
            p && typeof p.text === "string" && p.text.startsWith(ATTRIB_PREFIX),
        )
      )
        return;
      const health = await fetchHealth(lastAttrib.host);
      event.system.push({ type: "text", text: buildDirective(lastAttrib, health) });
    } catch {
      /* fail-open: never throw into context assembly */
    }
  });
};


// --- handoff feature (fleet-handoff) -----------------------------------
// Body kept verbatim from fleet-handoff.js (own lastVerdict /
// handbackUntil state, FLEET_LLM_TIER_STATE seam). Renames only:
// log -> handoffLog, PREFIX -> HANDOFF_PREFIX, stderr* -> handoff*.
// ── state-file seam ─────────────────────────────────────────────────────────
const DEFAULT_STATE_PATH = `${homedir()}/.local/state/fleet/llm-tier-state.json`;
// Read at call time (a service env change takes effect without re-import —
// fleet-wake wakeBase() precedent).
const statePath = () => process.env.FLEET_LLM_TIER_STATE || DEFAULT_STATE_PATH;

// ── handback window ─────────────────────────────────────────────────────────
// Same shape as fleet-attrib's ATTR_WINDOW_MS: the recovery condition is
// host-wide, so every session on this box shares the window; the directive
// lasts as long as the handback decision plausibly takes.
const HANDBACK_WINDOW_MS = 10 * 60 * 1000;

// Two markers, two concerns (same discipline as busy-wait's PAUSE text vs
// fleet-attrib's [model-host]: complementary, each deduped by its own
// marker, never colliding):
//   [fleet-handoff]   — handoff + handback directives (machine-work routing)
//   [fleet-llm-pause] — in-use directive (LLM-routing gate, tier-2 only)
const HANDOFF_PREFIX = "[fleet-handoff]";
const LLM_PAUSE_PREFIX = "[fleet-llm-pause]";

const handoffLog = (...args) => console.error("[fleet-handoff]", ...args);

// ── module state (per process; host-wide, every session on this box shares
// it — same reasoning as busyUntil in basalt-busy-wait.js / upSince in
// fleet-wake.js) ─────────────────────────────────────────────────────────────
let lastVerdict = null; // last observed handoff verdict (null = unseen/unknown)
let handbackUntil = 0; // epoch ms the handback directive stays live
const handoffStderrWarned = new Set(); // fail-open: handoffLog each failure kind once

function handoffStderrOnce(kind, err) {
  if (handoffStderrWarned.has(kind)) return;
  handoffStderrWarned.add(kind);
  handoffLog(
    `${kind} (fail-open, staying silent):`,
    err && err.message ? err.message : err,
  );
}

// host_id() equivalent (dotfiles/zsh/env.zsh): HOST env or hostname(), first
// dot-segment. Case-insensitive compare on purpose — the state file may be
// hand-written by the orchestrator.
function hostId() {
  const raw = process.env.HOST || hostname();
  return String(raw).split(".")[0].toLowerCase();
}

// Lenient state-file read: absent file -> null (the common case until the
// host-side policy writer exists — the plugin is then inert unless
// WORK_HANDOFF_FORCED is set). Malformed JSON / wrong shape -> null + a
// once-per-kind stderr note. Never throws.
function readState() {
  let raw;
  try {
    raw = readFileSync(statePath(), "utf8");
  } catch (err) {
    if (err?.code !== "ENOENT") handoffStderrOnce("state-read", err);
    return null;
  }
  try {
    const parsed = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      handoffStderrOnce("state-shape", new Error("state file is not a JSON object"));
      return null;
    }
    return parsed;
  } catch (err) {
    handoffStderrOnce("state-parse", err);
    return null;
  }
}

// True when the state file describes THIS host (host field cross-check).
function stateForThisHost(state) {
  if (!state) return false;
  const declared = typeof state.host === "string" ? state.host.trim() : "";
  if (!declared) return true; // no host field: trust the local file by location
  return declared.toLowerCase() === hostId();
}

const forcedHook = () =>
  process.env.WORK_HANDOFF_FORCED !== undefined &&
  process.env.WORK_HANDOFF_FORCED !== "";

// Verdict resolution — mirrors lib_should_handoff_work (setup/lib.sh):
//   handoff = tier-2 AND (WORK_HANDOFF_FORCED OR below_floor)
//   llm-paused = tier-2 AND in_use (tier-1 guarded by basalt.ps1, not here)
// Returns handoff / in-use signals from the local producer file. This is
// directive-only: no request dispatch or destination selection occurs here.
function resolveVerdict() {
  const state = readState();
  const mine = stateForThisHost(state);
  const forced = forcedHook();
  if (!mine) {
    // No usable state for this host: the env var alone is the manual hook,
    // and it marks the host tier-2 by assumption (only tier-2 hosts get it).
    // in_use is unknowable without a state file -> no llm-pause directive.
    return forced ? { handoff: true, llmPaused: false, state: null, forced } : null;
  }
  const tier2 = state.tier === 2;
  const belowFloor = state.below_floor === true;
  const inUse = state.in_use === true;
  return {
    handoff: tier2 && (forced || belowFloor),
    llmPaused: tier2 && inUse,
    primaryInUse: state.tier === 1 && inUse,
    state,
    forced,
  };
}

// Target list for the directive: the state file's HOSTS_WORK_HANDOFF
// snapshot when present; otherwise the D17 rule text points at the canonical
// source (dotfiles/zsh/env.zsh HOSTS_WORK_HANDOFF — the list is NOT copied
// here as data; DRY: one source per fact).
function targetClause(state) {
  const targets =
    state && Array.isArray(state.handoff_targets)
      ? state.handoff_targets.filter((t) => typeof t === "string" && t.trim())
      : [];
  if (targets.length > 0)
    return `targets (HOSTS_WORK_HANDOFF snapshot): ${targets.join(", ")}`;
  return (
    "targets: HOSTS_WORK_HANDOFF in dotfiles/zsh/env.zsh (Pine + Pistachio " +
    "today — see docs/opencode-machines.md §Work handoff)"
  );
}

// Handoff directive. Reason clause mirrors WHY the predicate fired: below
// the floor (services stopped — the measured condition wins) vs the manual
// saturation hook (forced without below_floor).
const buildHandoffDirective = (v) => {
  const s = v.state;
  const below = s && s.below_floor === true;
  const measure =
    below && typeof s.free_mb === "number" && typeof s.floor_mb === "number"
      ? ` (raw free ${s.free_mb} MB < floor ${s.floor_mb} MB)`
      : "";
  const reason = below
    ? `below the RAM floor${measure} — its machine services are stopped`
    : s
      ? "marked for handoff by the WORK_HANDOFF_FORCED manual saturation hook"
      : "marked for handoff by the WORK_HANDOFF_FORCED manual hook (no state file)";
  return (
    `${HANDOFF_PREFIX} This host is a TIER-2 LLM host (HOSTS_LLM_BACKUP) ` +
    `${reason}. Do NOT allocate new machine work here, and hand off ` +
    `queued/pending work — never drop it — to the work-handoff targets: ` +
    `${targetClause(s)}. D17 preserved: Apple work stays on PINE (priority ` +
    `— the native build/test/sim/sideload target); non-Apple work may land ` +
    `on pine-ctr / pistachio-ctr / Pistachio. Verify each target is online ` +
    `(machine list) before dispatch and wake it first if asleep ` +
    `(docs/wake.md). HONEST SCOPE: this plugin only GUIDES dispatch — there ` +
    `is no live work queue/scheduler in the fleet; moving the work is your ` +
    `job. Tier-1 hosts never hand off (unchanged).`
  );
};

const buildHandbackDirective = (v) => {
  const s = v?.state;
  const measure =
    s && typeof s.free_mb === "number" && typeof s.floor_mb === "number"
      ? ` (raw free ${s.free_mb} MB >= floor ${s.floor_mb} MB)`
      : "";
  return (
    `${HANDOFF_PREFIX} This host is BACK above the RAM floor / healthy — it ` +
    `recovered from work handoff${measure}. Work that was redirected to the ` +
    `handoff targets (${targetClause(s)}) can be handed BACK to this host: ` +
    `verify it is online (machine list) and re-dispatch there instead of ` +
    `leaving the work on the targets. HONEST SCOPE: this plugin only GUIDES ` +
    `dispatch — no live work queue/scheduler moves work by itself.`
  );
};

// In-use / LLM-pause directive (tier-2 only). Mirrors the consequence of
// basalt.ps1's game/VRAM guard on a tier-2 host: the model yields while the
// box is in use, so LLM-bound work goes elsewhere.
const buildLlmPauseDirective = (v) => {
  const s = v.state;
  const measure =
    s && typeof s.free_mb === "number" && typeof s.floor_mb === "number"
      ? ` (raw free ${s.free_mb} MB, floor ${s.floor_mb} MB — work may continue; ` +
        `only LLM serving yields)`
      : "";
  return (
    `${LLM_PAUSE_PREFIX} This TIER-2 LLM host is IN USE — work is consuming ` +
    `VRAM / a game is active / the box is saturated${measure}. The host-side ` +
    `VRAM monitor mirrors basalt.ps1's game/VRAM guard (game active or VRAM ` +
    `free below threshold -> the model yields); this plugin consumes its ` +
    `signal, it does not implement it. Do NOT use this host as an LLM host ` +
    `while in use: route LLM-bound work/sessions to the PRIMARY tier ` +
    `(HOSTS_LLM_PRIMARY — Basalt / element-win-strata) or another healthy ` +
    `LLM host instead of dispatching model requests here. HONEST SCOPE: ` +
    `this plugin only GUIDES dispatch — there is no live router/queue in ` +
    `the fleet.`
  );
};

// Primary in-use signal shares the LLM routing marker. No secondary eligibility
// contract exists in the producer: the accurate destination is unresolved.
function basaltQueueState(health) {
  if (!health?.ok) return "unknown";
  const values = [health.waiting, health.full, health.timeout];
  if (values.some((v) => typeof v !== "number" || !Number.isFinite(v))) return "unknown";
  return values.some((v) => v > 0) ? "saturated" : "available";
}

const buildPrimaryInUseDirective = (health) => {
  const queue = basaltQueueState(health);
  const detail = queue === "saturated"
    ? "Basalt's live queue is saturated or refusing requests"
    : queue === "available"
      ? "the host-side in_use signal remains active despite no reported queue saturation"
      : "Basalt queue health is unknown";
  return (
    `${LLM_PAUSE_PREFIX} The primary LLM host is marked in use; ${detail}. ` +
    `No eligible secondary is established by the available host-local state. ` +
    `This plugin is directive-only: do not claim or imply a reroute. Treat ` +
    `the destination as unresolved and report the routing limitation.`
  );
};

function observePrimaryInUse(event) {
  const cached = healthCache.get(BASEALT_HOST.healthUrl)?.value;
  pushPart(event, LLM_PAUSE_PREFIX, buildPrimaryInUseDirective(cached ?? { ok: false }));
  // Refresh in the background; this context assembly must never wait on health.
  void fetchHealth(BASEALT_HOST);
}

// Push one directive part into event.system, deduped by marker prefix
// (fleet-attrib precedent: one part per marker per context assembly).
// Guard: event.system may be missing or not an array — init before push
// (basalt-busy-wait.js precedent).
function pushPart(event, prefix, text) {
  if (!Array.isArray(event.system)) event.system = [];
  if (
    event.system.some(
      (p) => p && typeof p.text === "string" && p.text.startsWith(prefix),
    )
  )
    return;
  event.system.push({ type: "text", text });
}

const setupHandoff = async (ctx) => {
  if (typeof ctx?.session?.hook !== "function") return;
  // Directive injection ONLY — observe-and-guide, fleet-attrib posture:
  // never touches event.decision, never gates/pauses (host-side policy owns
  // service stop/start + the VRAM guard; basalt-busy-wait / fleet-wake own
  // retry decisions).
  await ctx.session.hook("context", async (event) => {
    try {
      const v = resolveVerdict();
      if (!v) {
        // Unknown host state (no state file, no manual hook): stay silent.
        // (A live handback window is NOT extended on unknown state —
        // fail-safe: no positive evidence of recovery, no handback. The
        // forced-hook-cleared-with-no-state-file edge is a documented gap:
        // clearing WORK_HANDOFF_FORCED alone is not treated as recovery
        // evidence; write a healthy state file for an evidence-based
        // handback.)
        if (lastVerdict === true)
          handoffLog("handoff verdict went unknown after handoff — staying silent (no recovery evidence)");
        lastVerdict = null;
        return;
      }

      // ── handoff / handback (machine-work routing) ──
      if (v.handoff) {
        // Handoff directive: live while the verdict holds (state-driven, no
        // window — the state file is the authority). PRECEDENCE: fires
        // unconditionally — the in-use gate below never suppresses it.
        lastVerdict = true;
        pushPart(event, HANDOFF_PREFIX, buildHandoffDirective(v));
      } else if (Date.now() < handbackUntil) {
        // Handback window live (recovery detected, or restart-gap record):
        // the directive rides until the window expires.
        pushPart(event, HANDOFF_PREFIX, buildHandbackDirective(v));
        lastVerdict = false;
      } else {
        // Verdict false (healthy / tier-1 / not LLM-tier):
        // - true->false transition: open the handback window AND announce
        //   the recovery in this same assembly (the session that observes
        //   it should see the directive immediately).
        // - restart gap: first read sees a recorded handoff
        //   (handoff_started_at) on a now-healthy host -> fire handback once.
        const recorded =
          v.state &&
          typeof v.state.handoff_started_at === "string" &&
          v.state.handoff_started_at.trim() !== "";
        if (lastVerdict === true || (lastVerdict === null && recorded)) {
          handbackUntil = Date.now() + HANDBACK_WINDOW_MS;
          handoffLog("host recovered from handoff — handback directive armed");
          pushPart(event, HANDOFF_PREFIX, buildHandbackDirective(v));
        }
        lastVerdict = false;
      }

      // ── in-use / LLM-pause (LLM-routing gate, tier-2 only) ──
      // Live exactly while `in_use` holds; silence IS the routable state
      // (nothing was moved, so there is nothing to hand back). When both
      // states hold this rides ALONGSIDE the handoff directive (own marker)
      // — handoff precedence means handoff still fires, not that the
      // in-use concern is dropped (owner 2026-12-23: model both).
      if (v.llmPaused) {
        pushPart(event, LLM_PAUSE_PREFIX, buildLlmPauseDirective(v));
      }
      if (v.primaryInUse) {
        observePrimaryInUse(event);
      }
    } catch (err) {
      handoffStderrOnce("context-hook", err);
    }
  });
};


// --- busy-wait feature (basalt-busy-wait) -------------------------------
// Body kept verbatim from basalt-busy-wait.js. busyUntil is busy-wait's
// own pause window — deliberately NOT merged into the wake up-cache;
// the duplicate HOST_DOWN regex was dropped in favour of the shared one.
const BASEALT_PROVIDER = "element-win-strata";
// Basalt-specific busy text. rate_limit_exceeded is deliberately NOT here:
// other providers emit 429 rate_limit_exceeded too, so that case is caught
// below only when the provider is Basalt.
const GPU_BUSY_TEXT = /GPU is in use|GpuBusy|another program|queue_timeout/i;
const BUSY_DELAY_MS = 30_000;
const PAUSE_DIRECTIVE = "Basalt GPU is busy (external use detected). Defer non-urgent work: do not spawn new subagents or fan out; in-flight retries wait with backoff. Resume normal activity once a retry succeeds.";

// Wall-clock deadline of the pause window, set when a GPU-busy retry is seen.
// MODULE-GLOBAL on purpose: Basalt is a single shared GPU host, so when it is
// busy EVERY session on this box should pause — not just the one that saw the
// error. Host-wide single GPU -> all sessions pausing is intended.
let busyUntil = 0;

const setupBusyWait = async (ctx) => {
  if (typeof ctx?.session?.hook !== "function") return;
  // The provider on the retry event lives on the nested Model object, not on
  // the event itself (event.providerID does not exist). event.model can be
  // absent on connection-level failures, hence the ??.
  const providerOf = (event) => {
    const m = event?.model;
    const p = (m && m.providerID) || event?.error?.providerID || "";
    return String(p);
  };
  const isBasalt = (event) => providerOf(event).includes(BASEALT_PROVIDER);

  const busy = (event) => {
    const msg = `${event?.error?.message ?? ""} ${event?.error?.type ?? ""}`;
    const status = event?.error?.status ?? event?.error?.statusCode;
    // Basalt-specific busy text: safe to match on text alone.
    if (GPU_BUSY_TEXT.test(msg)) return true;
    const basalt = isBasalt(event);
    // Host-down / connection errors: ONLY when the provider is Basalt
    // (generic fetch-failed/terminated must not override other providers).
    if (basalt && HOST_DOWN.test(msg)) return true;
    // Basalt 503 (GpuBusy / queue_timeout) or 429 (rate limit), provider known.
    if (basalt && (status === 503 || status === 429)) return true;
    return false;
  };

  // The GPU-busy case specifically (GpuBusy 503 / queue_timeout / GPU-in-use
  // text): also open the pause window. Host-down-only does NOT pause, and a
  // Basalt 429 rate-limit is a wait, not a GPU-busy pause.
  const gpuBusy = (event) => {
    const msg = `${event?.error?.message ?? ""} ${event?.error?.type ?? ""}`;
    if (GPU_BUSY_TEXT.test(msg)) return true;
    const status = event?.error?.status ?? event?.error?.statusCode;
    return isBasalt(event) && status === 503;
  };

  await ctx.session.hook("retry", (event) => {
    if (busy(event)) {
      if (gpuBusy(event)) busyUntil = Date.now() + 10 * 60 * 1000;
      event.decision = { retry: true, delay: BUSY_DELAY_MS };
    }
  });

  // Injection shape copied from context-mode's plugin: the "context" hook
  // event carries .system (array of {type:"text",text}); push deduped by
  // text, so the directive appears once per context assembly.
  await ctx.session.hook("context", async (event) => {
    if (Date.now() >= busyUntil) return;
    // Guard: event.system may be missing or not an array — init before push.
    if (!Array.isArray(event.system)) event.system = [];
    if (!event.system.some((p) => p && p.text === PAUSE_DIRECTIVE)) {
      event.system.push({ type: "text", text: PAUSE_DIRECTIVE });
    }
  });
};


// --- docs-guard feature (fleet-docs-guard) ------------------------------
// Body kept verbatim from fleet-docs-guard.js. Renames only (guard already
// owns EDIT_TOOLS / driftLogPath / logDrift / stderrWarned / nudged):
// docs* equivalents; log -> docsLog.
const docsLog = (...args) => console.error("[fleet-docs-guard]", ...args);

// ───────────────────────────────────────────────────────────────────────────
// TUNABLE MANIFEST — tier classification by path. Everything below is a default
// a future pass may tune; the leak-guard logic reads ONLY this object.
// ───────────────────────────────────────────────────────────────────────────
const MANIFEST = {
  // Tier 1: generic fleet docs, GitHub-safe, MAY be pushed/shared. Forbidden
  //   terms MUST NOT appear. Default glob = the fleet/dotfiles tree.
  //   GIT-IGNORED EXCLUSION (F3): a tier1 path that git-IGNORES (e.g.
  //   ~/.scripts/.slim/** deepwork state, ~/.scripts/.scratch/**, vendor/,
  //   node_modules/, the untracked learnings/heals ledgers) is NEVER pushed —
  //   NOT a GitHub leak surface — so it is NOT treated as Tier-1 (a forbidden
  //   term in it is allowed, consistent with Tier-2). Detection is RUNTIME
  //   (`git check-ignore`, see isGitIgnored below), NOT a hardcoded glob list
  //   here, so it tracks the repo's actual .gitignore instead of a brittle
  //   enumeration that misses new ignored subtrees. Committed tier1 surfaces
  //   (not ignored) are still fully guarded (zero regression).
  tier1: ["~/.scripts/**"],
  // Tier 2: per-app docs, owner-private. Forbidden terms are ALLOWED.
  //   Default glob = the per-app repos tree (e.g. the demo-app repo).
  //   Anything matching NEITHER tier1 NOR tier2 is "uncategorized": ALLOW +
  //   uncategorized-path tripwire (fail-open toward allow).
  tier2: ["~/projects/**"],
  // Editing-tool ids the leak guard scans (case-insensitive). `apply_patch` is
  // opencode's normalization alias for `patch`; both are matched.
  editTools: ["edit", "write", "patch", "apply_patch"],
};

// ───────────────────────────────────────────────────────────────────────────
// Forbidden-terms list (forbidden-gate.sh SEMANTICS, re-implemented in-JS so
// the hook never shells out per edit). The list is read + cached; the regex is
// built with the gate's exact matcher: case-insensitive, term boundaries are
// ALPHANUMERIC ONLY via (?<![A-Za-z0-9])term(?![A-Za-z0-9]) so `_`/punctuation
// act as separators (embedded forms like `demo_m` are caught) and a term
// never fires inside a longer word ("docker" does NOT match "dockerize").
// ───────────────────────────────────────────────────────────────────────────
const DEFAULT_TERMS_LIST = "~/.scripts/dotfiles/fleet/forbidden-terms";

// quotemeta equivalent: escape every non-alphanumeric char so the term matches
// literally (Perl quotemeta quotes non-word chars; we escape all non-alnum).
const escRe = (s) => s.replace(/[^A-Za-z0-9]/g, (c) => "\\" + c);

// Cache keyed by the RESOLVED list path so a FORBIDDEN_TERMS_LIST change (or a
// per-test temp list) is honored without a stale hit; a failed read is NOT
// cached (so a later fix is picked up). Module-global = per plugin instance.
let cachedList = null; // { path, terms, regexes }

// Returns { terms, regexes } on success, or null on missing/unreadable/empty
// (the caller turns null into a config-error tripwire + ALLOW — fail-open).
function loadForbiddenList() {
  const listPath = expandHome(process.env.FORBIDDEN_TERMS_LIST || DEFAULT_TERMS_LIST);
  if (cachedList && cachedList.path === listPath) return cachedList;
  let raw;
  try {
    raw = readFileSync(listPath, "utf8");
  } catch {
    cachedList = null; // do not cache the failure; retry next write
    return null;
  }
  // Mirror the gate's line parsing: strip trailing whitespace, skip blank lines
  // and `#` comments. We ALSO trim leading whitespace defensively (the shipped
  // list is clean, but a leading-space term would otherwise break the boundary).
  const terms = [];
  for (let line of raw.split("\n")) {
    line = line.replace(/\s+$/, "");
    if (/^\s*(?:$|#)/.test(line)) continue;
    const t = line.trim();
    if (t) terms.push(t);
  }
  if (terms.length === 0) {
    // Empty list = a misconfig (no terms => no guard). The gate FAILS CLOSED on
    // empty; we FAIL OPEN (allow + config-error tripwire) — see header.
    cachedList = null;
    return null;
  }
  const regexes = terms.map(
    (t) => new RegExp("(?<![A-Za-z0-9])" + escRe(t) + "(?![A-Za-z0-9])", "i"),
  );
  cachedList = { path: listPath, terms, regexes };
  return cachedList;
}

// Scan content for forbidden terms. Returns:
//   { ok:false }                       list missing/unreadable/empty (config-error)
//   { ok:true, hits:[] }               clean
//   { ok:true, hits:[term,...] }       detected (deduped case-insensitively, list spelling)
function scanForbidden(content) {
  const list = loadForbiddenList();
  if (!list) return { ok: false };
  if (typeof content !== "string" || content === "") return { ok: true, hits: [] };
  const hits = [];
  const seen = new Set();
  for (let i = 0; i < list.terms.length; i++) {
    if (list.regexes[i].test(content)) {
      const key = list.terms[i].toLowerCase();
      if (!seen.has(key)) {
        seen.add(key);
        hits.push(list.terms[i]);
      }
    }
  }
  return { ok: true, hits };
}

// ───────────────────────────────────────────────────────────────────────────
// Path helpers: tier classification + glob matching.
// ───────────────────────────────────────────────────────────────────────────
function expandHome(p) {
  if (typeof p !== "string") return "";
  return p.replace(/^~(?=$|[/\\])/, homedir());
}

// Normalize a target path for matching: expand `~`, resolve relative against
// cwd, collapse `.`/`..`. Defensive — never throws.
function normalizePath(p) {
  try {
    if (typeof p !== "string" || !p) return "";
    let s = expandHome(p);
    if (!path.isAbsolute(s)) s = path.resolve(process.cwd(), s);
    return path.normalize(s);
  } catch {
    return typeof p === "string" ? p : "";
  }
}

// Minimal glob → regex: `**` matches any depth (including across `/`), `*`
// matches within a segment, `?` one char; everything else literal. Anchored.
function globToRegex(glob) {
  const g = expandHome(glob);
  let re = "";
  for (let i = 0; i < g.length; i++) {
    const c = g[i];
    if (c === "*") {
      if (g[i + 1] === "*") {
        re += ".*"; // ** any depth
        i++;
        if (g[i + 1] === "/") i++; // consume a trailing slash after **
      } else {
        re += "[^/]*"; // * within a segment
      }
    } else if (c === "?") {
      re += "[^/]";
    } else {
      re += c.replace(/[.+^${}()|[\]\\]/g, "\\$&");
    }
  }
  return new RegExp("^" + re + "$", "i");
}

// Pre-compile the manifest globs once.
const TIER1_RES = MANIFEST.tier1.map(globToRegex);
const TIER2_RES = MANIFEST.tier2.map(globToRegex);

// "tier1" | "tier2" | "uncategorized"
function classifyTier(rawPath) {
  const p = normalizePath(rawPath);
  if (!p) return "uncategorized";
  for (const re of TIER1_RES) if (re.test(p)) return "tier1";
  for (const re of TIER2_RES) if (re.test(p)) return "tier2";
  return "uncategorized";
}

// ───────────────────────────────────────────────────────────────────────────
// Git-ignore detection (Tier-1 refinement, F3). A tier1 path that git-IGNORES
// is deepwork/scratch/build state that is never pushed, so it is NOT a GitHub
// leak surface (a forbidden term in it is allowed, consistent with Tier-2).
// Committed tier1 surfaces are still guarded. Detection runs `git check-ignore`
// in the path's repo — git discovers the repo from the cwd we pass — so it
// tracks the repo's REAL .gitignore instead of a brittle hardcoded glob list.
// The write target's own directory may not exist yet, so we walk up to the
// nearest EXISTING ancestor to use as git's discovery cwd (a tier1 path always
// resolves to ~/.scripts or deeper, i.e. always inside the repo).
//
// Returns:
//   true  — path IS git-ignored (not a Tier-1 leak surface → allow)
//   false — path is NOT git-ignored (committed Tier-1 surface → scan)
//   null  — could not determine (git missing / errored / not a repo / timeout)
//           => caller falls back to Tier-1 + config-error tripwire (fail-open:
//           never brick the write, never silently allow a real committed
//           surface — a genuine leak is still denied).
// ───────────────────────────────────────────────────────────────────────────
const GIT_CHECK_IGNORE_TIMEOUT_MS = 3000;

function isGitIgnored(absPath) {
  if (typeof absPath !== "string" || !absPath) return null;
  try {
    // git needs an existing cwd to discover the repo from; the write target
    // (or a parent dir) may not exist yet, so walk up to the nearest existing
    // ancestor. (Terminates: path.dirname bottoms out at "/" which exists.)
    let dir = path.dirname(absPath);
    while (dir && !existsSync(dir)) dir = path.dirname(dir);
    if (!dir) return null;
    const res = spawnSync("git", ["check-ignore", "--quiet", "--", absPath], {
      cwd: dir,
      encoding: "utf8",
      timeout: GIT_CHECK_IGNORE_TIMEOUT_MS,
      windowsHide: true,
    });
    if (res.error) return null; // spawn failed (git missing, etc.)
    if (res.status === 0) return true; // ignored  → not a leak surface
    if (res.status === 1) return false; // not ignored → committed tier1
    return null; // 128/fatal (not a repo) / signal / timeout → fail-open
  } catch {
    return null;
  }
}

// ───────────────────────────────────────────────────────────────────────────
// Editing-tool detection + target extraction (path + content being written).
// ───────────────────────────────────────────────────────────────────────────
const docsEditTools = new Set(MANIFEST.editTools.map((t) => t.toLowerCase()));
const isEditingTool = (tool) =>
  typeof tool === "string" && docsEditTools.has(tool.toLowerCase());

// opencode's own path extractor is `n.path ?? n.filePath`; mirror it.
const targetPath = (args) => {
  if (!args || typeof args !== "object") return "";
  const p = args.path ?? args.filePath ?? args.file_path ?? "";
  return typeof p === "string" ? p : "";
};

// Parse an apply-patch `patchText` into per-file { path, content } where
// content = the ADDED lines only (`+` lines, excluding `+++` headers) — the
// content being written. Deletions (`-` lines) are intentionally NOT scanned
// (flagging a removed term would punish the scrub itself — forbidden-gate.sh
// --commits rationale). Mirrors the gate's added-line semantics.
function parsePatchText(patchText) {
  const targets = [];
  if (typeof patchText !== "string" || !patchText) return targets;
  const ADD = "*** Add File: ";
  const UPD = "*** Update File: ";
  let cur = null;
  for (const line of patchText.split("\n")) {
    if (line.startsWith(ADD)) {
      cur = { path: line.slice(ADD.length).trim(), added: [] };
      targets.push(cur);
    } else if (line.startsWith(UPD)) {
      cur = { path: line.slice(UPD.length).trim(), added: [] };
      targets.push(cur);
    } else if (
      line.startsWith("*** Delete File:") ||
      line.startsWith("*** Move to:") ||
      line.startsWith("*** Begin Patch") ||
      line.startsWith("*** End Patch")
    ) {
      cur = null;
    } else if (cur && line.startsWith("+") && !line.startsWith("+++")) {
      cur.added.push(line.slice(1));
    }
  }
  return targets.map((t) => ({ path: t.path, content: t.added.join("\n") }));
}

// Extract the write targets (path + content) from a tool call's args.
// Returns [{ path, content }] (content = what is being ADDED).
function extractTargets(tool, args) {
  if (!isEditingTool(tool) || !args || typeof args !== "object") return [];
  const t = String(tool).toLowerCase();
  if (t === "write") {
    const p = targetPath(args);
    return p ? [{ path: p, content: typeof args.content === "string" ? args.content : "" }] : [];
  }
  if (t === "edit") {
    const p = targetPath(args);
    // Scan newString (the text being written); oldString is what's removed.
    return p ? [{ path: p, content: typeof args.newString === "string" ? args.newString : "" }] : [];
  }
  if (t === "patch" || t === "apply_patch") {
    return parsePatchText(args.patchText);
  }
  return [];
}

// ───────────────────────────────────────────────────────────────────────────
// Tripwire drift docsLog — JSON-lines { ts, kind, sessionID, tool, detail } to a
// SIBLING file (not the sibling plugin's) so the two lanes' writes stay
// disjoint; SAME record shape so a report tool can aggregate both later.
// Fail-open: create dir if missing; on any write error, docsLog to stderr ONCE and
// never throw. Kinds: leak-deny, uncategorized-path, config-error,
// structure-violation, stale-ticket.
// ───────────────────────────────────────────────────────────────────────────
const DRIFT_LOG_DEFAULT = "~/.local/state/opencode/fleet-docs-guard-drift.docsLog";
// Test seam: the harness points this at a temp file (the production default is
// the fixed state-dir path above). Reading the env at call time keeps the seam
// live without a restart.
const docsDriftLogPath = () => expandHome(process.env.FLEET_DOCS_GUARD_DRIFT_LOG || DRIFT_LOG_DEFAULT);
let docsStderrWarned = false;

function docsLogDrift(kind, detail, meta = {}) {
  const rec = {
    ts: new Date().toISOString(),
    kind,
    sessionID: meta.sessionID ?? null,
    tool: meta.tool ?? null,
    detail: detail ?? "",
  };
  try {
    const file = docsDriftLogPath();
    mkdirSync(path.dirname(file), { recursive: true });
    appendFileSync(file, JSON.stringify(rec) + "\n", "utf8");
  } catch (err) {
    if (!docsStderrWarned) {
      docsStderrWarned = true;
      docsLog(`drift docsLog unwritable (${err?.message ?? err}) — tripwires will not persist:`, rec);
    }
  }
}

// ───────────────────────────────────────────────────────────────────────────
// Structure checks (piece b) — mechanical tripwire on deepwork artifacts.
// Thresholds are named constants (tunable). Soft: docsLog a structure-violation
// tripwire, NEVER hard-deny (structure is partly judgment).
// ───────────────────────────────────────────────────────────────────────────
const PROGRESS_MAX_LINES = 40;
const TOMBSTONE_MAX_LINES = 15;
const DEEPWORK_RE = /(^|[/\\])\.slim[/\\]deepwork[/\\]/;
const ROUTER_HEAD_RE = /^ses_.+\.md$/i; // router head = <session-id>.md
const isDeepwork = (p) => DEEPWORK_RE.test(normalizePath(p)) || DEEPWORK_RE.test(p || "");
const isProgress = (p) => path.basename(p || "").toLowerCase() === "progress.md";
const isRouterHead = (p) => ROUTER_HEAD_RE.test(path.basename(p || ""));
const isTombstoneContent = (content) => {
  const first = String(content ?? "").split("\n")[0].trim();
  return /^status:\s*completed\b/i.test(first);
};

// Count real lines (a single trailing newline is not a line).
function lineCount(content) {
  const lines = String(content ?? "").split("\n");
  if (lines.length && lines[lines.length - 1] === "") lines.pop();
  return lines.length;
}

function checkStructure(rawPath, content, meta) {
  const p = rawPath || "";
  if (!isDeepwork(p)) return;
  const base = path.basename(p);
  const lines = lineCount(content);
  const firstLine = String(content ?? "").split("\n")[0].trim();

  if (isProgress(p)) {
    if (!/^status:/i.test(firstLine)) {
      docsLogDrift("structure-violation", `progress.md: first line is not 'status:' (got ${JSON.stringify(firstLine.slice(0, 40))})`, meta);
    }
    if (isTombstoneContent(content)) {
      if (lines > TOMBSTONE_MAX_LINES) {
        docsLogDrift("structure-violation", `tombstone progress.md: ${lines} lines (> ${TOMBSTONE_MAX_LINES})`, meta);
      }
    } else if (lines > PROGRESS_MAX_LINES) {
      docsLogDrift("structure-violation", `progress.md: ${lines} lines (> ${PROGRESS_MAX_LINES})`, meta);
    }
    return;
  }

  if (isRouterHead(p)) {
    const body = String(content ?? "");
    if (!/^status:/im.test(body)) {
      docsLogDrift("structure-violation", `router head (${base}): missing 'status:' key`, meta);
    }
    if (!/^slug:/im.test(body)) {
      docsLogDrift("structure-violation", `router head (${base}): missing 'slug:' key`, meta);
    }
  }
  // Other deepwork files (briefs, diffs, lane docs) — no structure rule.
}

// ───────────────────────────────────────────────────────────────────────────
// Piece (d) tracking: did this session edit a TODO ticket file? Piece (c) the
// completion nudge (once per session). Both are soft / fail-open.
// ───────────────────────────────────────────────────────────────────────────
// "TODO.md (or repo TODO ticket file)" — match basename TODO.md (any case) or
// TODO-*/TODO_*.md. Assumption noted in the report (the deeper stale-ticket
// audit is explicitly out of scope; this is a visibility tripwire only).
const isTodoFile = (p) => {
  const b = path.basename(p || "").toLowerCase();
  return b === "todo.md" || /^todo[-_.].*\.md$/.test(b);
};

const COMPLETION_NUDGE =
  "Pass end: update TODO.md tickets + ranked known-issues; update the right " +
  "doc (DESIGN.md for design decisions, AGENTS.md for process rules, the " +
  "learnings ledger for hard-won lessons); flip the router head to " +
  "`status: completed`; archive stale tickets.";

// Per-session state (module-global = per plugin instance).
const todoEdited = new Set(); // sessionIDs that edited a TODO ticket file
const docsNudged = new Set(); // sessionIDs already given the completion nudge

// ───────────────────────────────────────────────────────────────────────────
// Setup — register the two tool hooks on the TOOL namespace bus.
// ───────────────────────────────────────────────────────────────────────────

const setupDocsGuard = async (ctx) => {
  if (typeof ctx?.tool?.hook !== "function") return;
  // ── BEFORE: the leak guard (piece a, the ONLY hard deny) + TODO tracking. ──
  await ctx.tool.hook("execute.before", async (event) => {
    // `deny` is computed INSIDE the fail-open try/catch but thrown OUTSIDE it,
    // so a guard bug can never masquerade as (or swallow) the explicit deny.
    let deny = null;
    try {
      const tool = event?.tool;
      const sessionID = event?.sessionID;
      const args = event?.input ?? event?.args;
      if (!isEditingTool(tool)) return;
      const targets = extractTargets(tool, args);
      const meta = { sessionID, tool };

      // Piece (d) tracking: record TODO-ticket edits for this session.
      if (targets.some((t) => isTodoFile(t.path))) todoEdited.add(sessionID);

      for (const t of targets) {
        const tier = classifyTier(t.path);
        // Fail-safe: ambiguous path (neither tier) → ALLOW + tripwire.
        if (tier === "uncategorized") {
          docsLogDrift("uncategorized-path", `path matches neither tier1 nor tier2: ${t.path}`, meta);
          continue; // allow
        }
        if (tier !== "tier1") continue; // tier2 → allow (forbidden terms fine)

        // Git-ignore exclusion (F3): a tier1 path that git-IGNORES is state
        // that is never pushed (deepwork/scratch/build) — NOT a leak surface —
        // so allow it even if it carries a forbidden term. Committed tier1
        // surfaces (not ignored) fall through to the scan below (zero
        // regression). Fail-open: if git detection is unavailable we treat the
        // path as Tier-1 (scan it) + a config-error tripwire — never brick the
        // write, never silently allow a real committed surface.
        const gitIgnored = isGitIgnored(normalizePath(t.path));
        if (gitIgnored === true) continue; // git-ignored tier1 subtree → allow
        if (gitIgnored === null) {
          docsLogDrift(
            "config-error",
            `git-ignore detection unavailable for ${JSON.stringify(t.path)} — ` +
              `falling back to Tier-1 scan (fail-open)`,
            meta,
          );
          // fall through to the scan below (treat as Tier-1)
        }

        const scan = scanForbidden(t.content);
        // Fail-open on misconfig: missing/unreadable/empty list → ALLOW + loud
        // config-error tripwire (opposite of the shell gate's fail-closed — a
        // hook blocks the whole session, so a guard misconfig must not brick it).
        if (!scan.ok) {
          docsLogDrift(
            "config-error",
            `forbidden-terms list missing/unreadable/empty (${expandHome(process.env.FORBIDDEN_TERMS_LIST || DEFAULT_TERMS_LIST)}) — Tier-1 leak guard DISABLED (fail-open)`,
            meta,
          );
          continue; // allow
        }
        if (scan.hits.length > 0) {
          const msg =
            `Tier-1 (GitHub-safe) surface — forbidden term(s) detected: ` +
            `${scan.hits.join(", ")}. This content is Tier-2 (per-app/owner-private). ` +
            `Move it to the per-app repo (Tier-2) or scrub it. See ` +
            `dotfiles/fleet/forbidden-gate.sh + constitution Art. 7.`;
          docsLogDrift("leak-deny", `denied write of ${JSON.stringify(scan.hits)} to Tier-1 path ${t.path}`, meta);
          deny = new Error(msg);
          break; // one deny per call is enough
        }
      }
    } catch {
      // Fail-open: any guard bug (extraction, classification, scan) degrades to
      // silence — it must never brick the session. The explicit deny is handled
      // outside this block.
    }
    if (deny) throw deny;
  });

  // ── AFTER: structure checks (piece b) + completion nudge (piece c) +
  //    stale-ticket tripwire (piece d). All soft / fail-open. ──
  await ctx.tool.hook("execute.after", async (event) => {
    try {
      const tool = event?.tool;
      const sessionID = event?.sessionID;
      const args = event?.input ?? event?.args;
      if (!isEditingTool(tool)) return;
      const targets = extractTargets(tool, args);
      const meta = { sessionID, tool };

      let passEnded = false;
      for (const t of targets) {
        // Piece (b): structure tripwire on deepwork artifacts.
        checkStructure(t.path, t.content, meta);
        // Piece (c)+(d) trigger: a tombstone write = pass end.
        if (isProgress(t.path) && isDeepwork(t.path) && isTombstoneContent(t.content)) {
          passEnded = true;
        }
      }

      if (!passEnded) return;

      // Piece (c): completion nudge — once per session, via output annotation.
      if (!docsNudged.has(sessionID)) {
        docsNudged.add(sessionID);
        try {
          const res = event?.result;
          if (res && typeof res === "object" && typeof res.output === "string") {
            res.output = res.output
              ? `${res.output}\n\n${COMPLETION_NUDGE}`
              : COMPLETION_NUDGE;
          }
          // If there is no annotatable result, the tripwire below still gives
          // visibility; fail-open (never throw into the after hook).
        } catch {
          /* fail-open: annotation is best-effort */
        }
      }

      // Piece (d): stale-ticket tripwire — pass ended without a TODO edit.
      if (!todoEdited.has(sessionID)) {
        docsLogDrift(
          "stale-ticket",
          "pass ended without a TODO ticket update — verify tickets are current or record why not",
          meta,
        );
      }
    } catch {
      // Fail-open: structure/nudge/stale are best-effort visibility only.
    }
  });
};


const setup = async (ctx) => {
  loadFleetConfig();
  if (fleetConfigRead) console.error(`[fleet] role=${FLEET_ROLE} (fleet.json)`);
  if (featureEnabled("machines", "FLEET_MACHINES_PLUGIN")) await setupMachines(ctx);
  if (featureEnabled("wake", "FLEET_WAKE_PLUGIN")) await setupWake(ctx);
  if (featureEnabled("guard", "FLEET_GUARD_PLUGIN")) await setupGuard(ctx);
  if (featureEnabled("attrib", "FLEET_ATTRIB_PLUGIN")) await setupAttrib(ctx);
  if (featureEnabled("handoff", "FLEET_HANDOFF_PLUGIN")) await setupHandoff(ctx);
  if (featureEnabled("busy_wait", "FLEET_BUSY_WAIT_PLUGIN")) await setupBusyWait(ctx);
  if (featureEnabled("docs_guard", "FLEET_DOCS_GUARD_PLUGIN")) await setupDocsGuard(ctx);
  if (featureEnabled("worker", "FLEET_WORKER_PLUGIN")) await setupWorker(ctx);
};

export default { id: "fleet", setup };
