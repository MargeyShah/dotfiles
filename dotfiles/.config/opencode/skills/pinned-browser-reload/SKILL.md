---
name: pinned-browser-reload
description: >-
  Reload the pinned capture browser's page over CDP to activate a
  freshly-deployed hook.js fix — it keeps the STALE injected hook until
  reloaded. Use after capture-stack deploys touching hook.js (deployed but
  inert, census still hitting a dead endpoint), or for general CDP access.
metadata:
  provenance: fleet-learning
  captured: 2026-12-24
---

# Pinned-browser reload (CDP)

Activate a deployed page-level change (hook.js, injected addon) in the pinned
Chromium capture browser. The browser keeps the STALE injected hook until the
page reloads — a deployed hook.js fix is inert until then.

## When to use

- A capture-stack deploy changed `hook.js` (include_str!-embedded; the
  backend serves `GET /bridge/hook.js`, the addon re-fetches it on page load)
  and the fix isn't taking effect — censuses/fetches still hit the old
  endpoint.
- Any need for CDP access to the pinned capture browser (list tabs, navigate,
  evaluate, reload).

## Architecture (discover, don't hardcode — IPs/ports shift)

- Container `discord` (linuxserver/chromium) runs the owner's session:
  Chromium `--remote-debugging-port=9222` (binds 127.0.0.1 only),
  `--proxy-server=http://<capture-proxy>:8080` (all browser traffic routed
  through the capture proxy), `--load-extension` (the addon that
  injects hook.js into pages).
- `cdp_forward.py` runs inside the container: listens on 0.0.0.0:9223 and pumps
  to 127.0.0.1:9222. Reachable as `discord:9223` from the docker network, or
  `<container-ip>:9223` from the host. Find the IP:
  `docker inspect discord --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}'`
  (2026-12-24 it was 172.16.4.4).
- The backend has NO reload command and hook.js has no reload trigger — CDP
  `Page.reload` is the path.

## Golden path

1. Verify CDP: `curl -s http://<container-ip>:9223/json/version`. If a probe
   from another container returns empty, FIRST check the tool exists there
   (minimal containers often lack wget/curl — a missing binary looks exactly
   like a network failure; see Pattern-Key `container_missing_tool_silent_noop`).
2. List tabs: `GET /json` → find the `page` target on discord.com and its
   `webSocketDebuggerUrl`.
3. Reload via CDP websocket — Node's built-in WebSocket (Node ≥22) is enough,
   no libs needed: connect → `Page.enable` → `Page.reload {}` → wait for
   `Page.loadEventFired`. Prefer `Page.reload` (same URL) over `Page.navigate`
   — it keeps the owner where they are (e.g. inside a DM) instead of yanking
   them to /app.
4. Verify activation: the proxy log shows a fresh `GET /bridge/hook.js` from
   the browser IP within ~1s of the reload; fetch the served hook in-network
   and confirm the fix is present (e.g. zero occurrences of the dead route).
5. Verify session health: `Runtime.evaluate` — app mounted, no login form,
   unread badge intact; post-reload API calls return 200, zero 401/403.

## Named failure patterns

- **Stale-injected-hook**: after deploying a hook.js fix, censuses/fetches keep
  hitting the OLD dead endpoint because the page never reloaded. Cost real
  debugging time once (2 days of null join dates — the fix deployed clean but
  every census ran the 2-day-old hook). Deploying hook.js ≠ live.
- **Missing-probe-tool**: `wget`/`curl` absent in a minimal container → empty
  probe output misread as network failure. Check tool presence before
  concluding anything about reachability.

## Dead ends ruled out

- Host `localhost:9222` — CDP is container-internal, not published to the host.
- A bridge/backend reload command — none exists (checked the Cmd enum + hook.js).
- `Page.navigate` to /app — works but disrupts the owner's current view;
  reload-in-place is the non-disruptive choice.

## Evidence (2026-12-24)

`Page.reload` at 17:24:00.636Z → `loadEventFired`; addon re-fetched hook.js
286 ms later (proxy log: `GET /bridge/hook.js?platform=disc…` from the browser
IP); served hook verified fixed (dead route count 0, fixed route present);
session healthy (app mounted, badge intact, zero post-reload 401/403). Only the
one page tab touched (5 targets before/after, same URL).