// fleet-wake: keep the fleet's default model provider reachable — auto-wake
// element-windows (the Basalt LLM host, 192.168.0.222, server :16394) BEFORE
// model dispatch, and rescue connection-type retries, through the Pistachio
// wake-api container.
//
// v4 design (owner-approved): the wake-api container on Pistachio
// (192.168.0.2:8086, network_mode host) is the single wake brain — it owns
// the registry (MACs), the probe-first logic, and the capped wait
// (server-side, ≤300s). This plugin NEVER broadcasts WoL itself and never
// falls back to a local broadcast; it only calls the API. API contract:
//   POST /wake/<alias>     → 200 {status:"already-up"|"up",elapsed_s} |
//                            504 {status:"timeout"} | 404 unknown alias
//   GET  /status/<alias>   → {alias, probe, last_wake, last_use}
//   GET  /health           → 200
// WAKE_API_URL overrides the base URL (same convention as dotfiles/zsh/
// wol.zsh; default http://192.168.0.2:8086).
//
// CRITICAL PATH: the fleet's default model provider IS element-win-strata
// (Basalt on Element-Windows). When that box sleeps, model dispatch fails —
// the model.request hook below wakes it before dispatch, and the retry hook
// rescues connection-type failures.
//
// Runtime verification (opencode v2.5.1 binary + basalt-busy-wait.js
// precedent, 2026-12-17) — the shapes this file relies on:
//   - Plugin shape: `export default { id, setup }`; setup registers via
//     `await ctx.session.hook(name, callback, options)`.
//   - Async hook callbacks ARE awaited: the SDK surface bridges them through
//     Promise.resolve, the core PluginHooks dispatcher runs them with
//     `yield* R.callback(x)`, and async context/generate hooks (this dir's
//     basalt-busy-wait.js) plus context-mode's post-await output rewriting
//     demonstrably work through the same surface. So wake-before-dispatch
//     lands on model.request — NOT the context-hook fallback.
//   - The {providerID} registration option filters on event.model.providerID
//     (core dispatcher). The model.request event carries model (the request's
//     model ref), so scoping works there. The retry event's model CAN be
//     absent on connection-level failures (basalt-busy-wait.js, verified) —
//     a scoped retry hook would silently skip exactly the sleeping-host
//     case, so the retry hook registers UNSCOPED and matches the provider
//     internally (model.providerID, then error.providerID) instead. No
//     cross-provider scope creep: the internal match gates every action.
//   - Retry event: {sessionID, agent, model, error, attempt, decision}.
//     decision={retry:true, delay:N} retries after N ms (N finite ≥0);
//     attempt is the attempt about to run (first retry = 2 — matches the
//     runtime's own 2000*2**(attempt-2) backoff formula).
//   - /wake command: NOT registered — the installed v2.5.1 plugin API has no
//     command-registration surface (no Plugin.define in the binary; the
//     docs' command API belongs to a newer plugin system; session.command
//     EXECUTES commands, it does not register them). The fleet's existing
//     `wake <host>` zsh function (wol.zsh) already covers that UX.
//   - Machine-tool execute.before hook: deliberately NOT implemented
//     (deferred to v2 by owner decision).

const PROVIDER = "element-win-strata";
const ALIAS = "element-windows"; // wake-api registry alias (v1) for Element-Windows
const DEFAULT_WAKE_API = "http://192.168.0.2:8086"; // Pistachio; same default as wol.zsh
const UP_CACHE_TTL_MS = 60_000; // just-confirmed-up stays "up" 60s → per-request overhead ~zero
const CLIENT_TIMEOUT_MS = 330_000; // server waits ≤300s; client gives it a 30s cushion
const RETRY_DELAY_MS = 15_000;
// Retry cap (physical attempts): retries are granted while event.attempt <=
// RETRY_CAP. First retry = attempt 2, so the last retry runs as physical
// attempt 6 → 5 retries past the initial failure. Past the cap a genuinely
// dead host (or a down wake-api) surfaces the error instead of looping:
// each capped cycle can burn up to the server's 300s wait, so a high cap
// would pin sessions for tens of minutes before the error shows.
const RETRY_CAP = 6;

// Connection-type failures that mean "host may be asleep" — the same
// pattern basalt-busy-wait.js uses for host-down detection (a sleeping
// fleet box answers with no route / timeout / undici fetch-failed, not a
// clean HTTP error).
const HOST_DOWN = /ECONNREFUSED|ETIMEDOUT|EHOSTUNREACH|EHOSTDOWN|ENETUNREACH|fetch failed|socket hang up|other side closed|terminated/i;

// Read at call time (a service env change takes effect without re-import);
// trailing slashes stripped so base + "/wake/..." composes cleanly.
const wakeBase = () =>
  (process.env.WAKE_API_URL || DEFAULT_WAKE_API).replace(/\/+$/, "");

const log = (...args) => console.error("[fleet-wake]", ...args);

// Module-global on purpose: host up/down state is host-wide, so every
// session on this box shares it (same reasoning as busyUntil in
// basalt-busy-wait.js).
const upSince = new Map(); // alias -> epoch ms last confirmed up
const inflight = new Map(); // alias -> in-flight ensureAwake promise

/**
 * Ensure `alias` is awake via the wake-api (probe-first + capped wait are
 * server-side). NEVER throws: an unreachable API or a 404/504 answer is an
 * honest logged false — never an exception into the session, never a retry
 * loop (one POST per call), never a local WoL fallback. A 60s up-cache
 * skips the round-trip when the host was just confirmed up, and concurrent
 * calls for the same alias share one in-flight request (single-flight).
 */
async function ensureAwake(alias) {
  const cached = upSince.get(alias);
  if (cached !== undefined && Date.now() - cached < UP_CACHE_TTL_MS) return true;
  const existing = inflight.get(alias);
  if (existing) return existing; // single-flight: join the in-flight wake
  const run = (async () => {
    const t0 = Date.now();
    try {
      const res = await fetch(`${wakeBase()}/wake/${encodeURIComponent(alias)}`, {
        method: "POST",
        signal: AbortSignal.timeout(CLIENT_TIMEOUT_MS),
      });
      let body = null;
      try {
        body = await res.json();
      } catch {
        /* non-JSON body is fine — status code is the contract */
      }
      if (res.ok) {
        upSince.set(alias, Date.now());
        log(
          `wake ${alias}: ${body?.status ?? "ok"} (${Math.round((Date.now() - t0) / 1000)}s)`,
        );
        return true;
      }
      log(
        `wake ${alias}: wake-api answered HTTP ${res.status} (${body?.status ?? "no body"}) — proceeding without a confirmed wake`,
      );
      return false;
    } catch (err) {
      log(
        `wake ${alias}: wake-api unreachable or failed (${err?.message ?? err}) — proceeding without a confirmed wake`,
      );
      return false;
    }
  })();
  inflight.set(alias, run);
  try {
    return await run;
  } finally {
    inflight.delete(alias);
  }
}

// Provider identity on a retry event: the nested Model object is the
// reliable carrier (event.providerID does not exist); event.model can be
// absent on connection-level failures, hence the error.providerID fallback
// (basalt-busy-wait.js pattern).
const providerOf = (event) => {
  const m = event?.model;
  return String((m && m.providerID) || event?.error?.providerID || "");
};

const setup = async (ctx) => {
  // 1) Wake-before-dispatch. Scoped {providerID}: verified the model.request
  //    event carries model (so the option filter fires) and that async
  //    callbacks are awaited (so this blocks dispatch until the host is up —
  //    or ensureAwake honestly gives up, the request proceeds, fails, and
  //    lands in the retry hook below). Up-cache keeps warm requests at ~zero
  //    overhead; single-flight collapses concurrent ensures into one wake.
  await ctx.session.hook(
    "model.request",
    async () => {
      await ensureAwake(ALIAS);
    },
    { providerID: PROVIDER },
  );

  // 2) Retry rescue — connection-type failures on the critical-path
  //    provider. Registered UNSCOPED on purpose: the {providerID} option
  //    filters on event.model.providerID, which can be absent on
  //    connection-level failures — the exact case this hook must catch — so
  //    the provider is matched internally instead (see header).
  await ctx.session.hook("retry", (event) => {
    if (!providerOf(event).includes(PROVIDER)) return;
    const msg = `${event?.error?.message ?? ""} ${event?.error?.type ?? ""}`;
    if (!HOST_DOWN.test(msg)) return;
    const attempt = event?.attempt ?? 0;
    if (attempt > RETRY_CAP) {
      // Genuinely dead host (or wake-api down): stop looping so the error
      // surfaces — see RETRY_CAP comment.
      log(
        `retry ${ALIAS}: still unreachable at attempt ${attempt} (cap ${RETRY_CAP}) — surfacing the error instead of looping`,
      );
      event.decision = { retry: false };
      return;
    }
    // Fire the wake unawaited (the decision must be set synchronously): the
    // next attempt's model.request hook joins the same in-flight wake via
    // single-flight and blocks dispatch until the host confirms up.
    void ensureAwake(ALIAS).then((ok) => {
      if (!ok)
        log(
          `retry ${ALIAS}: wake did not confirm up (attempt ${attempt}) — retrying anyway in ${RETRY_DELAY_MS / 1000}s`,
        );
    });
    event.decision = { retry: true, delay: RETRY_DELAY_MS };
  });
};

export default { id: "fleet-wake", setup };