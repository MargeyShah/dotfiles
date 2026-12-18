// fleet-attrib: model-host error attribution for the fleet's Basalt LLM
// host (element-win-strata / Basalt on element-windows, 192.168.0.222:16394).
//
// Problem (verified from Basalt source + live probes): Basalt surfaces
// "model host is out of memory / busy / down" as GENERIC provider errors
// (503 server_error, 429 rate_limit_error, GpuBusy/EngineDied/
// EngineStartError/WakeBlocked text, coded context_overflow|context_no_room|
// context_kv_room, connection-refused class) that agents misread as
// LOCAL-host problems and debug the wrong machine. This plugin OBSERVES
// those failures and labels them: a MODEL-HOST directive is injected into
// the system context (once per context assembly), enriched with Basalt's
// LIVE /health fields (no auth, ~ms): loaded/loading,
// queue_limits.waiting, refused.full, refused.timeout.
//
// Division of labour (no duplication):
//   - basalt-busy-wait.js owns the RETRY DECISION + fleet PAUSE cadence
//     (GPU busy -> retry with 30s delay + PAUSE directive while busy).
//   - fleet-wake.js owns waking the host before dispatch + rescuing
//     connection-type retries (HOST_DOWN, cap 6).
//   - fleet-attrib.js NEVER touches event.decision, never pauses, never
//     wakes: it only labels. When busy-wait's PAUSE also fires, the two
//     texts are complementary (pause vs. label), each deduped by its own
//     marker — no interaction loop, no duplicated sentence.
//
// Runtime shapes relied on (verified precedents in this dir, opencode
// v2.5.1): the "context" hook event carries .system (array of
// {type:"text",text}); async hook callbacks are awaited (fleet-wake
// header); the providerID carrier on a retry event is
// event.model.providerID / event.error.providerID (event.model can be
// absent on connection-level failures).
//
// Fail-open posture (same as fleet-wake): never throws, never blocks
// dispatch beyond the best-effort health fetch (3s timeout), degrades to
// silence on anything odd. Health-fetch failure -> directive WITHOUT
// enrichment plus an honest "(health precheck failed: <reason>)" tail.

const BASEALT_PROVIDER = "element-win-strata";
// Any element-win provider qualifies (element-win-strata is the fleet
// default; the regex covers siblings without hardcoding a roster).
const ELEMENT_WIN_PROVIDER = /element-win/i;
const HEALTH_URL = "http://192.168.0.222:16394/health"; // Basalt, no auth
const HEALTH_TIMEOUT_MS = 3_000;
const HEALTH_CACHE_TTL_MS = 5_000; // many sessions assemble context at once
// Attribution window: same shape as busy-wait's pause window — Basalt is a
// single shared host, so the label is host-wide and lasts as long as the
// condition plausibly does (refreshed on every new attributed failure).
const ATTR_WINDOW_MS = 10 * 60 * 1000;
const PREFIX = "[model-host]";

// --- Detection vocabulary: REUSED from the existing plugins, not parallel.
// Mirrors basalt-busy-wait.js GPU_BUSY_TEXT / fleet-wake.js HOST_DOWN (same
// pattern — plugins cannot import each other, so it is copied with this
// note), extended with Basalt's engine/queue shapes (serve/engine/errors.py
// + serve/handler.py).
// Generic connection/host-down errors — NOT Basalt-specific: only counted
// when the provider is element-win (busy-wait/fleet-wake precedent).
const HOST_DOWN = /ECONNREFUSED|ETIMEDOUT|EHOSTUNREACH|EHOSTDOWN|ENETUNREACH|fetch failed|socket hang up|other side closed|terminated/i;
// Basalt-UNIQUE shapes: safe to match on text alone (busy-wait precedent —
// these strings are Basalt's), no provider needed.
const BASEALT_TEXT = /GPU is in use|GpuBusy|another program|queue_timeout|EngineError|EngineDied|EngineStartError|WakeBlocked|KvRoomRefused|context_overflow|context_no_room|context_kv_room/i;
// Generic error TYPE strings Basalt's handler emits (429 rate_limit_error /
// 503 overloaded_error / 503 server_error). Other providers emit similar
// types too, so these are PROVIDER-GATED (busy-wait's deliberate
// rate_limit_exceeded exclusion, same reasoning).
const BASEALT_TYPES = /rate_limit_error|overloaded_error|server_error/i;

const log = (...args) => console.error("[fleet-attrib]", ...args);

// Module-global on purpose: Basalt is a single shared host, so an
// attributed failure labels the host for EVERY session on this box (same
// reasoning as busyUntil in basalt-busy-wait.js / upSince in fleet-wake.js).
let attribUntil = 0;
let lastAttrib = null; // { label, hostDown }

// Provider identity on a retry event: nested Model object is the reliable
// carrier; event.model can be absent on connection-level failures, hence
// the error.providerID fallback (basalt-busy-wait.js / fleet-wake.js).
const providerOf = (event) => {
  const m = event?.model;
  return String((m && m.providerID) || event?.error?.providerID || "");
};

const statusOf = (event) => event?.error?.status ?? event?.error?.statusCode;

// "failed with <status/type>" — HTTP status + error type when present, and
// when a Basalt-unique token matched, the token rides along in parens (the
// status alone hides e.g. KvRoomRefused's specific cause). No status ->
// the matched Basalt token, else the type, else a generic fallback.
const describeFailure = (event, msg) => {
  const status = Number(statusOf(event));
  const type = String(event?.error?.type ?? "").trim();
  const token = msg.match(BASEALT_TEXT)?.[0];
  const hasStatus = Number.isFinite(status) && status > 0;
  if (hasStatus && token) return `HTTP ${status} (${token})`;
  if (hasStatus) return type ? `HTTP ${status} (${type})` : `HTTP ${status}`;
  return token || msg.match(HOST_DOWN)?.[0] || type || "provider failure";
};

// Classify a failure as attributable to the model host. Returns
// {label, hostDown} or null. Text alone suffices for Basalt-unique shapes;
// status / generic-type / connection shapes require an element-win provider
// (no cross-provider scope creep — busy-wait precedent).
const classify = (event) => {
  const msg = `${event?.error?.message ?? ""} ${event?.error?.type ?? ""}`;
  if (BASEALT_TEXT.test(msg))
    return { label: describeFailure(event, msg), hostDown: false };
  const elementWin = ELEMENT_WIN_PROVIDER.test(providerOf(event));
  if (!elementWin) return null;
  const status = Number(statusOf(event));
  if (HOST_DOWN.test(msg))
    return { label: describeFailure(event, msg), hostDown: true };
  if (BASEALT_TYPES.test(msg))
    return { label: describeFailure(event, msg), hostDown: false };
  if (status === 429 || status === 503 || (status >= 500 && status <= 599))
    return { label: describeFailure(event, msg), hostDown: false };
  return null;
};

// Best-effort live health probe: 3s timeout, small TTL cache + single-flight
// (many sessions assemble context concurrently), NEVER throws — an
// unreachable/degraded Basalt answers {ok:false, reason} and the directive
// degrades to the honest "(health precheck failed: ...)" tail.
let healthCache = null; // { at, value }
let healthInflight = null;

async function fetchHealth() {
  const now = Date.now();
  if (healthCache && now - healthCache.at < HEALTH_CACHE_TTL_MS)
    return healthCache.value;
  if (healthInflight) return healthInflight;
  const run = (async () => {
    try {
      const res = await fetch(HEALTH_URL, {
        signal: AbortSignal.timeout(HEALTH_TIMEOUT_MS),
      });
      if (!res.ok) return { ok: false, reason: `HTTP ${res.status}` };
      const body = await res.json();
      const ql = body?.queue_limits ?? {};
      const value = {
        ok: true,
        loaded: body?.loaded,
        loading: body?.loading,
        waiting: ql?.waiting,
        full: ql?.refused?.full,
        timeout: ql?.refused?.timeout,
      };
      healthCache = { at: Date.now(), value };
      return value;
    } catch (err) {
      return { ok: false, reason: err?.message ?? String(err) };
    }
  })();
  healthInflight = run;
  try {
    return await run;
  } finally {
    healthInflight = null;
  }
}

const fmt = (v) => (v === undefined || v === null ? "n/a" : v);

const buildDirective = (attrib, health) => {
  const head =
    `${PREFIX} ${BASEALT_PROVIDER} (Basalt @ element-windows, 192.168.0.222) ` +
    `failed with ${attrib.label}. This is a MODEL-HOST condition — do NOT ` +
    `debug or restart anything on this machine. Precheck: GET ${HEALTH_URL} ` +
    `(no auth): loaded/loading, queue_limits.waiting, refused.full, refused.timeout.`;
  const tail = health.ok
    ? ` Live health: loaded=${fmt(health.loaded)}, loading=${fmt(health.loading)}, waiting=${fmt(health.waiting)}, refused.full=${fmt(health.full)}, refused.timeout=${fmt(health.timeout)}.`
    : ` (health precheck failed: ${health.reason})`;
  const wake = attrib.hostDown
    ? " If the precheck itself is unreachable (connection error), the host may be asleep: run `wake element-windows` and retry — fleet-wake auto-wakes on dispatch."
    : "";
  return head + tail + wake;
};

const setup = async (ctx) => {
  // Observe failures; NEVER set event.decision (busy-wait/fleet-wake own
  // the retry decision — this plugin must not interfere with them).
  await ctx.session.hook("retry", (event) => {
    try {
      const hit = classify(event);
      if (!hit) return;
      const fresh = Date.now() >= attribUntil; // window just expired?
      attribUntil = Date.now() + ATTR_WINDOW_MS;
      lastAttrib = hit;
      if (fresh) log(`attributing to model host: ${hit.label}`);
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
            p && typeof p.text === "string" && p.text.startsWith(PREFIX),
        )
      )
        return;
      const health = await fetchHealth();
      event.system.push({ type: "text", text: buildDirective(lastAttrib, health) });
    } catch {
      /* fail-open: never throw into context assembly */
    }
  });
};

export default { id: "fleet-attrib", setup };