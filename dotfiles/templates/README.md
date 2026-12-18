# Fleet templates — app-dev tooling patterns

Reusable patterns extracted from real app repos into fleet assets. Every file
here is **Tier-1**: generic, GitHub-safe, zero business identifiers (constitution
Art. 7 — app/repo names, company names, and business platform names never
appear; technical platform/vendor terms are legitimate). Per-app specifics
(routes, flows, selectors, fixture content) live in the app repo, supplied via
each template's config surface.

| Template | What it is |
|---|---|
| `responsive-audit/` | Generified responsive-matrix audit tool (Playwright) + its validation verdict (`VALIDATION.md`). |
| `e2e-skeleton/` | Hermetic e2e harness skeleton (isolated server boot + flow modules + seed script structure). App flows stay per-app. |
| `justfile-docker/` | The justfile docker recipe block + `doctor` preflight convention as a fleet template. |
| `browser-harness-rules/` | The owner hard rules for browser harnesses, as a fleet convention doc. |
| `deploy-from-dev-box/` | Deploy-from-the-dev-box pattern: audit-then-deploy, machine identity out of the repo, ground-truth scope derivation. |

## Adapting a template

1. Copy the template dir (or just its files) into the app repo — the app repo
   is the runtime home; this dir is the source of truth.
2. Fill in the example config (`*.example.json`, `*.example`, `*.env.example`)
   with the app's real values — configs are where app identifiers live, so
   they stay in the app repo, never here.
3. Re-read the template's README for its adaptation points.

## Hygiene rules for anything added here

- Zero business identifiers in any file (gate: the forbidden-terms grep from
  the appdev loop). Technical vocabulary (OS names, toolchains, devices,
  libraries) is legitimate.
- Structural patterns only — never copy app routes, flows, usernames, or
  platform names verbatim from a source repo.
- Every template ships a README explaining usage + adaptation points.