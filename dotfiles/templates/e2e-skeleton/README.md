# e2e-skeleton — fleet template

Hermetic end-to-end harness skeleton: the harness owns the isolated boot +
flow execution + reporting; **app flows are explicitly out of scope here** —
they stay per-app as flow modules in the app repo.

## Pieces

| File | Role |
|---|---|
| `e2e.js` | The harness: seeds + boots an isolated server from config, loads every flow module from `flowsDir`, runs them in order with per-flow isolation (a throwing flow is recorded, the next still runs), captures uncaught page errors per flow, prints ok/FAIL + summary, exits nonzero on failure, kills the server's whole process group on teardown. |
| `e2e-config.example.json` | Config shape: port, run dir, viewport, server boot/seed/env, flows dir. |
| `flows/example-flow.js` | The flow-module contract + four reusable patterns (seeded-fixture reference, real-form driving with server-as-boundary probe, edge-level deterministic stubbing, in-page confirm discipline). Replace with the app's real flows. |
| `e2e_seed.example.py` | Seed-script skeleton + the six seed conventions (fixture-only content, stable ids, determinism, hermeticity, sufficiency, read-only). |

## Usage

```sh
# in the app repo, with playwright + chromium installed (project-local):
cp <this-dir>/e2e.js scripts/
cp <this-dir>/e2e-config.example.json e2e-config.json    # then fill in
cp <this-dir>/e2e_seed.example.py scripts/e2e_seed.py    # then fill in
mkdir -p scripts/e2e-flows                                # app flows live here
node scripts/e2e.js
```

## Adaptation points

1. **Flow modules** are the app's: one file per flow area, each exporting
   `{ name, run }`. Keep them granular — a granular flow isolates failures
   and keeps the report readable.
2. **Fixtures:** the seed script creates throwaway rows with STABLE
   slugs/ids; flows reference them literally. Never scrape list pages for
   entity ids (that pattern belonged to the pre-skeleton audit tool).
3. **Hermetic env:** blank the auth/external-service knobs in `bootEnv` —
   the suite must never be able to reach a live service.
4. **Port:** pick one no other local tool owns (the responsive audit in
   `../responsive-audit/` usually claims an adjacent port).
5. **Server-as-boundary:** UI gates are UX, not security — every
   destructive/restricted action gets a direct-request probe proving the
   server refuses what the UI allows (see example-flow pattern 2).
6. **Determinism:** stub only at the network edge, restore immediately
   (pattern 3); pin every variable knob in the seed (convention 3).

## Hygiene

App identifiers (commands, routes, fixture slugs, flow content) live in the
app repo's config + flows — never in this template dir (Art. 7).