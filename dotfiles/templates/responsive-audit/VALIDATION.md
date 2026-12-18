# VALIDATION.md — responsive-audit validation verdict

Owner rule behind this pass: *don't necessarily trust the existing responsive
matrix and audit — check yourself* (constitution Art. 1: the audit tool must be
validated against real device classes before trust; the review workflow audits
the audit tool itself). The source tool was assessed three ways: full static
read, a live `--smoke` run against the app it was built for, and an adversarial
probe of its in-page check logic.

## Verdict

**Sound as an outcome-based responsive gate — not a placebo — but app-specific
by construction, with a handful of measured gaps.** The five checks really
measure what their names claim; the boot/teardown machinery is genuinely
hermetic. It was NOT trustworthy as a fleet template in its shipped form:
routes, selectors, boot commands, ports, and thresholds were all hardcoded, and
the validation pass below found one false-negative class in the overlap check.
The generified tool in this directory addresses both.

## Evidence

1. **Live smoke run (source app, hermetic):** `--smoke` (2 viewports × 13
   views) completed in ~2 min: 26 page audits, 30 screenshots, 0 uncaught page
   errors, `RESPONSIVE AUDIT PASSED`, exit 0. Teardown verified: the audit port
   was released afterwards and no server process from the run survived.
   (Full 16-viewport run not executed in this pass — the non-smoke branch
   shares the same loop; recorded as unverified.)
2. **Adversarial probe (extracted `auditInPage`, synthetic pages):** a page
   with seven planted defect classes tripped every corresponding check
   (document overflow 1625px; 1 control outside the viewport; 1 control
   overlap; 1 unwrapped wide table; 1 form without submit; 3 undersized touch
   targets). A clean page produced zero findings — no false positives on
   ordinary markup. Exit 0 for the probe harness itself.
3. **The probe found a real gap** (see below, item G1) — the tool's own check
   logic was tested, not just read.

## What it does well

- **Five orthogonal measured checks** with careful geometry: document-level
  overflow; controls reachable via a *real* scrolling ancestor (a clipping
  `hidden`/`clip` ancestor blocks reachability instead of passing it);
  overlap detection with containment semantics; table-wrap scroll discipline;
  form submit presence + label/control overlap.
- **Touch targets measured on the layout box** (`offsetWidth/Height`), not the
  transformed rect — entrance animations can't masquerade as tap-target
  violations.
- **Genuinely hermetic:** throwaway DB under a run dir, isolated port, ambient
  env overridden for auth/external-service knobs, seed fixtures separated from
  live data, process-group kill so teardown reaches wrapper-spawned children.
- **Complete evidence loop:** PASS/FAIL table, deduplicated finding
  aggregation, full-page screenshot per view (+ interaction states), uncaught
  page-error capture, nonzero exit on any failure.
- **Clean separation:** the in-page audit function is self-contained (no
  closure over module state), which is what made the adversarial probe
  possible — keep that property in any rewrite.

## What's missing / wrong

- **G1 — overlap false negative (found by probe):** the containment exemption
  (`!contains(a,b) && !contains(b,a)`) also exempts *identical or fully
  covered* geometry — a label painted exactly over its input was NOT flagged.
  The generified tool replaces geometric containment with **DOM-relationship
  exclusion** (nested elements are intentional; unrelated overlapping
  elements are defects), which keeps the nested-control exemption and flags
  the identical-geometry case.
- **G2 — overflow is document-level only.** Content clipped inside a
  `overflow:hidden` ancestor is invisible to check 1 unless it's a control;
  vertical overflow is never checked. Outcome-based and defensible, but the
  matrix should not be read as "no content is ever cut off".
- **G3 — touch threshold 32 CSS px** (the source app's documented value) is
  below the common guidance (44 px Apple HIG / 48 dp Material). The generified
  tool defaults to **44**, config-overridable with rationale.
- **G4 — viewport matrix ≠ breakpoint coverage.** The 16 viewports cover
  device classes/aspect families, but no widths bracket the app's actual CSS
  breakpoints, where layouts most often break between named devices. The
  audit is outcome-based at fixed widths (the right approach) — per-app
  configs should add boundary widths around real breakpoints.
- **G5 — app-specific assumptions baked in:** the 900 px off-canvas sidebar
  breakpoint, the checkbox-toggle pattern, `.table-wrap`/`.sidebar`/burger/scrim
  selectors, hardcoded routes (incl. one state that requires driving a flow
  and scraping an entity id out of list HTML), a hardcoded port and its
  adjacency to another tool's port, fixed `waitForTimeout` sleeps (flake risk
  on slow machines — prefer `waitForSelector`/`waitForFunction`).
- **G6 — a disabled submit counted as "submit present"** (an app-specific
  intentional exception). Reasonable when deliberate; as a fleet default it can
  mask a real defect. The generified tool drops the exception.
- **G7 — hardcoded seed/asset coupling:** a 1×1 png written into an assets dir
  named after another script's fixture. Fixture content belongs in the app's
  seed step (see `../e2e-skeleton/`), not the audit tool.

## What the generified tool changes

- Everything app-specific moved to `audit-config.json`: server boot/seed/env,
  port, run/shots dirs, viewport matrix, route list (incl. optional declarative
  `preClick`/`waitFor` for one-click states — multi-step flows stay in e2e),
  phone-class width, touch threshold, table wrapper selector, off-canvas
  config, ignore list, interaction checks.
- Detail routes reference **seeded fixtures with stable ids/slugs** instead of
  scraping list HTML for entity ids (the seed script's convention).
- G1 fix (DOM-relationship overlap exclusion) and G6 fix (no disabled-submit
  exemption) applied; G3 default raised to 44.
- Kept: the five checks' geometry, the self-contained in-page function,
  hermetic boot + process-group teardown, screenshots, page-error capture,
  PASS/FAIL table, nonzero exit, `--smoke` (first N viewports).

## Re-validation obligation

The generified tool must itself be re-validated on first adoption: run it
against a known-defective fixture page (the probe pattern in this file's
history) and a clean page before trusting its verdict on a real app.

**Dogfood already performed on the generified tool** (fixture app: static
server, 3 routes, 2 viewports, one interaction check):

- clean fixture → `RESPONSIVE AUDIT PASSED`, exit 0 (interactions included).
- planted defects (document overflow + identical-geometry label/input
  overlap) → `FAILED`, exit 1, BOTH classes flagged — confirming the G1 fix
  travels with the tool.
- the dogfood caught one real bug in the generalization itself (viewport
  width destructured from the wrong array position → every control
  comparison NaN'd; fixed and re-verified). This is exactly why the
  obligation above exists: the template is validated like everything else,
  including its own rewrite.