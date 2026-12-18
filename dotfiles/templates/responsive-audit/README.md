# responsive-audit — fleet template

Generified responsive-matrix audit: boots an isolated throwaway server, walks
every configured route across every configured viewport, and gates each page
on five measured checks (overflow, controls+overlap, tables, forms, touch
targets on phone-class widths), with screenshots, page-error capture, and a
nonzero exit on any failure.

**Read `VALIDATION.md` first** — it is the validation verdict on the source
tool (what it does well, what was wrong/missing) and the re-validation
obligation for this template.

## Usage

```sh
# in the app repo, with playwright + chromium installed (project-local):
cp <this-dir>/responsive-audit.js scripts/
cp <this-dir>/audit-config.example.json audit-config.json   # then fill in
node scripts/responsive-audit.js            # full matrix
node scripts/responsive-audit.js --smoke    # first `smokeViewports` viewports
```

Config keys (see `audit-config.example.json` for the annotated shape):
`server` (boot command + cwd + bootEnv + optional seed command + ready probe),
`port`, `runDir`/`shotsDir`, `phoneMaxWidth`, `touchMinPx` (default 44),
`viewports` (rows of `[name, w, h, class, aspect-note]`), `routes`
(`slug`/`label`/`path` + optional `settleMs`/`preClick`/`waitFor`),
`interactions` (phone-class open/close panel checks), `offcanvas`,
`tableWrapSelector`, `ignore`.

## Adaptation points

1. **Routes:** every user-facing route belongs in the matrix — a route missing
   from the config is unaudited. Detail routes reference seeded fixtures with
   stable ids/slugs (the seed script in `../e2e-skeleton/` creates them);
   never scrape list pages for entity ids.
2. **Viewports:** start from the example matrix, then add widths bracketing
   the app's real CSS breakpoints (VALIDATION.md G4) and the aspect-ratio
   families the constitution's form-factor matrix requires.
3. **Hermeticity:** blank out auth/external-service env knobs in `bootEnv`;
   pick a port no other local tool owns; the seed command must create
   throwaway fixtures only.
4. **Touch threshold:** 44 px is the fleet default; override only with
   rationale recorded in the app's docs.
5. **Interactions/offcanvas/table wrapper:** declare what the app actually
   has; omit keys it doesn't.

## Hygiene

App identifiers (routes, selectors, commands, fixture content) live in the
app repo's `audit-config.json` — never in this template dir (Art. 7).