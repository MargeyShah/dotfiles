// Basalt busy-wait: keep OpenCode sessions patient when the self-hosted
// LLM host (element-win-strata / Basalt on Element-Windows) is busy — a
// game or a person is using the GPU (503 "GPU is in use by another
// program", or a queue_timeout), or the box is asleep (connection errors).
// Instead of surfacing a provider failure, override the retry decision:
// poll and wait with a long delay until the host frees up (auto-load
// restores the model when VRAM frees).
//
// Provider scoping (verified against the opencode runtime binary): the
// "retry" hook event carries {sessionID, agent, model, error, attempt,
// decision} — there is NO event.providerID field (that is a hook-
// REGISTRATION option, not an event field). The reliable provider identifier
// is on the nested Model object: event.model.providerID (Model =
// {providerID, id, variant}); event.model can be absent on connection-level
// failures, hence optional chaining. Basalt-specific busy TEXT (GpuBusy /
// "GPU is in use" / queue_timeout / "another program") is matched on its own
// — those strings are Basalt's. Generic connection errors (fetch failed /
// terminated) are ONLY overridden when the provider is known to be Basalt —
// never for arbitrary providers (no cross-provider scope creep).
//
// A GPU-busy signal (503 GpuBusy / queue_timeout — e.g. the daemon's
// game-guard drained the model) also PAUSES sessions for a window: Basalt
// /metrics is auth-protected, so the plugin cannot poll GPU state
// proactively; the retry hook is the signal. Host-down-only (a sleeping
// host) is just a wait, not a pause directive.
const BASEALT_PROVIDER = "element-win-strata";
// Basalt-specific busy text. rate_limit_exceeded is deliberately NOT here:
// other providers emit 429 rate_limit_exceeded too, so that case is caught
// below only when the provider is Basalt.
const GPU_BUSY_TEXT = /GPU is in use|GpuBusy|another program|queue_timeout/i;
// Generic connection/host-down errors. NOT Basalt-specific — only counted
// when the provider is known to be Basalt.
const HOST_DOWN = /ECONNREFUSED|ETIMEDOUT|EHOSTUNREACH|EHOSTDOWN|ENETUNREACH|fetch failed|socket hang up|other side closed|terminated/i;
const BUSY_DELAY_MS = 30_000;
const PAUSE_DIRECTIVE = "Basalt GPU is busy (external use detected). Defer non-urgent work: do not spawn new subagents or fan out; in-flight retries wait with backoff. Resume normal activity once a retry succeeds.";

// Wall-clock deadline of the pause window, set when a GPU-busy retry is seen.
// MODULE-GLOBAL on purpose: Basalt is a single shared GPU host, so when it is
// busy EVERY session on this box should pause — not just the one that saw the
// error. Host-wide single GPU -> all sessions pausing is intended.
let busyUntil = 0;

const setup = async (ctx) => {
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

export default { id: "basalt-busy-wait", setup };
