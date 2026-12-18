# browser-harness-rules — fleet convention

The owner's hard rules for any harness that drives a browser against a live
service. These are **conventions, not suggestions**: a browser harness that
violates them is a defect in the harness, not a judgment call. They generalize
to every app with a browser-based flow (capture, monitoring, automation);
the source pattern was a human-like browser-control harness for a
social-platform stack.

## The five hard rules

1. **No synthetic REST/API calls.** Harness code never calls the service's
   REST endpoints directly (`/api/...` fetches from the page). Drive the
   rendered UI like a user: navigate, expand, scroll, read the DOM. Enforced
   **in code**, not by convention (see the guard layers below) — a rule that
   lives only in a README gets broken on a bad day.
2. **Human-like input, never bot-shaped.** Bezier mouse trajectories,
   Fitts's-law move/click durations, jittered typing rhythm (word/clause/
   sentence pauses, optional typo-and-retype), eased scrolling with
   overshoot-and-correct, think-pauses between actions. All planning pure and
   seed-deterministic so tests can assert exact geometry/delay plans without
   a browser.
3. **Rate-limit discipline.** Every fetch/browse respects the service's rate
   limits: a pacer gates EVERY action (base gap, jittered); every observed
   rate-limit signal — HTTP 429 / `retry-after` on the page's own responses,
   or a "you are being rate limited" notice in the DOM — multiplies the pace
   up to a cap, sleeps out server-requested waits (with safety margin), and
   decays only after a quiet recovery period. **Pacing applies even in
   human-style mode** — humanize is never a license to spam. The harness
   watches the app's OWN traffic passively (read-only); it never fetches.
4. **Fresh-tab lifecycle is mandatory.** Work happens only in NEW tabs
   (browser-level CDP `Target.createTarget`), closed afterwards
   (`Target.closeTarget`). NEVER reuse or navigate pre-existing tabs —
   repeated navigation of live app tabs has wedged renderers before; fresh
   tabs are the fix, not a preference.
5. **Never launch a browser.** The persistent profile + session + any capture
   proxy loop must survive untouched. The harness only ATTACHES to an
   existing managed browser over CDP (`connectOverCDP`). Verified behavior to
   rely on: for a CDP-connected browser, `browser.close()` DISCONNECTS (it
   does not kill the browser) — the managed session survives
   `disconnectCapture`.

## Enforcement layers (rule 1, in code)

- **Lexical guard (default, the sanctioned path).** The harness's only
  sanctioned `page.evaluate` wrapper inlines the caller's function into one
  runtime expression whose scope SHADOWS `fetch`, `XMLHttpRequest`,
  `WebSocket`, `EventSource`, `navigator.sendBeacon`, `globalThis`, `window`,
  `self`, `top`, `parent` with wrappers that:
  - reject service-API-shaped URLs (the service's own API host + any
    `/api/` path, plus generic `/api/v<digits>/` on any host) — throw +
    record the violation on the page;
  - delegate everything else to the real implementations;
  - **fail closed**: a URL the guard cannot classify is blocked, never
    silently allowed.
  The page's own app code keeps the real globals — the fence covers
  harness-injected code only, so the app keeps rendering normally.
  Implementation note: everything stringified into page source must be
  self-contained (the page scope has no access to the harness module); wire
  dependencies via an explicit prelude.
- **Hard guard (opt-in strict mode).** Patches the page's REAL globals so even
  a stray direct `page.evaluate` is rejected on API URLs. WARNING: on a live
  app tab this also blocks the app's own traffic and breaks rendering — use
  only on disposable/utility tabs.

## Fresh-tab hygiene applies to AI layers too (rule 4)

When the harness includes an AI driving layer (e.g. an instruction-driven
agent SDK), AI operations default to the browser's ACTIVE page — which may be
one of the user's pre-existing tabs. The wrapper must refuse to run unless
the target page is one IT opened (fresh-tab gate), the same as every other
operation.

## Harness conventions that fall out of the rules

- **Pinned dependencies**, signatures verified against the installed
  package's type declarations — never guessed.
- **A live smoke test** that: opens ONE fresh tab, reads the DOM with human
  pacing, proves the guard rejects a synthetic API fetch (the attempt never
  reaches the network), does one small scroll, closes the tab, verifies
  pre-existing tabs are untouched, and disconnects. It never hammers and
  never navigates existing tabs. Unit tests + typecheck are the gate; smoke
  results are reported separately.
- **Seeded determinism in tests** (inject the seed; crypto-random in
  production), so trajectory/pace/backoff math is assertable without a
  browser.
- **Machine-local endpoints never in the repo**: the CDP forwarder address
  etc. belongs in local config, not in committed harness code.

## Adaptation points

1. The guard's reject patterns are per-service (the service's API host);
   make them config, not hardcode — but keep fail-closed classification.
2. CDN/media hosts are NOT the API and must pass through; the gateway
   WebSocket is the app's own (untouched) — harness code cannot open sockets.
3. Relative URLs resolve against the page's location; `Request`/`URL`
   objects need unwrapping in the guard.
4. Guarded-evaluate arguments must be JSON-serializable (they are embedded
   as JSON in the expression); never pass functions/DOM nodes.