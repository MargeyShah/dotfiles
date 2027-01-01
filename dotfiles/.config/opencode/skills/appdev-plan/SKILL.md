---
name: appdev-plan
description: >-
  Use when planning an app feature, designing a new app or service, reviewing
  a plan, or making architecture, tenancy, DB, or HA decisions for app work.
  Fleet plan stage: constitution intake, structured interview, plan artifact
  with acceptance criteria, one approval, then autonomous build.
---

# App-dev plan stage

Plan stage of the fleet app-dev loop: intake → routing → plan → ONE approval →
autonomous build. Loop design: `docs/opencode-appdev.md`; standing
preferences: `docs/opencode-appdev-constitution.md` (cited Art. N / D-N).
Nothing this stage writes outside the app repo carries business identifiers
(Art. 7).

## Routing intake (hands-off)

Size by the blast-radius markers the plan itself declares: tenancy, DB choice,
HA topology, workers, money, persistent state, destructive ops, security
boundaries.

- **trivial** — no plan; direct lane.
- **bounded** — plan + auto-verify.
- **risky/large** — plan + adversarial review + worktree lanes; hand the plan
  artifact to the `appdev-review` skill.

Unclear size → ask. Never size down a risky change to skip review.

## Plan-stage procedure

1. **Load context — always:** the constitution + per-project AGENTS.md/docs.
   Tier-2 per-app docs (business specifics; anything naming the app or its
   target platforms) are read by path at runtime, never copied into
   remote-bound content (Art. 7 doc tiers). Platform-specific work
   (iOS/macOS/web/Expo): declare the vendored openai-plugins skills that
   apply (group map: docs/opencode-appdev.md Build stage; the skills tree is
   the source of truth) — lanes load them as needed.
2. **Online research — explorer lane:** dispatch an explorer lane for
   official-docs / OSS-example research on the patterns the plan will use;
   findings + source citations feed the plan artifact. Current-information
   checks run via explorer at plan time — never from memory (toolchain pins,
   API shapes, idiomatic patterns).
3. **Grill-me interview:** structured, relentless. Walk the decision tree;
   explore the code instead of asking when the code answers it; give a
   recommended answer per question; terminate naturally at decision-tree
   exhaustion. ASK-IF-UNSPECIFIED on tenancy, SCIM/OIDC choice, and stack
   deviations (Art. 1/4) — never assume.
4. **Plan artifact:** `<app-repo>/.scratch/plans/<slug>.md` — per-task
   acceptance criteria (incl. e2e evidence requirement) + evidence
   requirement + write scope; tasks sharing files never run in parallel;
   schedule docs-updating and the consolidation force-run; emit the
   form-factor matrix (Art. 1).
5. **ONE human approval at plan handoff** (approve-once-then-autonomous).
   After approval, deepwork autonomy runs; return to the human only for an
   unspecified decision or a plan-breaking finding.

## Consideration checklist — the plan must address every bullet

- **Stack:** Swift + Swift SDK for Android shared core; SwiftUI (iOS) +
  Jetpack Compose (Android); Tauri is dated — no new Tauri work (D1).
- **Platform skills:** the plan declares which vendored openai-plugins
  skills apply (iOS/macOS/web/Expo groups — docs/opencode-appdev.md Build
  stage); platform build/debug guidance loads from them, never restated in
  the plan.
- **Tenancy:** multi-tenant by design when tenanted — security boundaries
  cover workers and all components, not just request paths; hierarchy
  company → workspace; workspaces inherited from company via SSO by user
  role; SCIM + OIDC connectors both offered, JIT fallback (D2). Tenancy status
  unspecified → ASK, never assume either way; overdesigning tenancy for a
  declared single-tenant app is a defect (Art. 4).
- **DB:** selection decision incl. whether multiple DBs are needed (Art. 5).
- **Memory:** optimization + large-data handling addressed in every plan.
- **Observability:** how runs and requests are observed.
- **HA/scale-out (scalability is the default assumption):** every plan states
  its scale-out path — horizontal scaling, worker ramp, and data-layer
  scaling. docker compose only, no k8s (D8) — separate
  frontend/backend/db/valkey containers via composify; backend horizontally
  scalable; workers run on the backend and ramp up as needed.
- **E2E test strategy:** acceptance criteria carry the e2e evidence
  requirement for changed flows (feeds review enforcement stage (a)) —
  documented N/A where e2e does not apply.
- **Agent scoping:** per-task write scopes feed lane briefs as MANDATES
  (per-lane file scope + absolute worktree path, LRN-20261228-j5f);
  reviewers verify adherence (review enforcement stage (b)).
- **Docs + consolidation scheduled:** plans schedule docs-updating alongside
  code changes and a consolidation force-run (dedup near-duplicate logic)
  before review rounds.
- **Language:** Rust for everything possible — backend + tooling; low idle
  overhead (D9).
- **Worker admin page:** every run logged — runs, logs, success/failure, run
  type, schedule for routine workers (Art. 2).
- **Responsive:** form-factor matrix — iPhone/iPad/foldable/Android aspect
  ratios (Art. 1). The matrix + audit tool are validated, not trusted —
  the review workflow audits the audit tool itself (dogfood).
- **Motion:** default to the impeccable skill's motion conventions; merge
  other tooling where it helps.
- **Dependencies:** project-local for every language (D15).
- **Data safety:** copy-don't-delete into scratch; lanes and top level clean
  up scratch/build assets; subagent briefs state the cleanup obligation
  (D14). The lane report must list the cleanup performed — what was removed
  (scratch/build dirs, caches), or `none` — so review can see it happened,
  not assume it.
- **Build-cache hygiene:** no build/cache artifact left in the tree, any
  language (Python `__pycache__`/tool caches, node, rust `target/`, …) —
  clean after every build; Python uses uv + pyproject.toml with cache-file
  generation disabled; sessions clean their own `/tmp` footprint (tmpfs).
- **Base image:** every plan names the project's base image — ecosystem
  (Rust/node/python/bun), tag scheme, builder (GHA workflow or local), and
  pull/fallback behavior (what happens when the image is missing or stale),
  plus how the build consumes it (`FROM <base> AS builder` / cargo-chef deps
  layer). A plan with no base image is a plan gap, not an omission to fill
  in during the build.

## Conformance checklist — mechanical, verify before handoff

- Stack import-scan boundary check: shared core carries no Apple-framework
  imports outside platform abstractions (Art. 1).
- Form-factor matrix present in the artifact.
- Current-information checks run via explorer at plan time — never from
  memory: toolchain pins (Swift/SDK/NDK/swift-java) verified against
  swift.org, pattern/API facts against official docs (Art. 1).
- Tenancy declared-or-asked (Art. 4).
- Plan artifact format correct: acceptance criteria + evidence + write scope
  per task; file-sharing tasks serialized; write scopes are lane-brief
  mandates (absolute worktree paths, LRN-20261228-j5f).
- Scale-out path stated (horizontal / worker ramp / data-layer) and e2e
  evidence requirement present in acceptance criteria.
- Base image declared (ecosystem, tag scheme, builder, pull/fallback
  behavior, consumption: `FROM <base> AS builder` / cargo-chef deps layer);
  missing = plan gap.
- Review rounds bounded; exactly one human approval.

## Handoff

Risky/large plans hand the artifact to `appdev-review` — local adversarial
review, bounded rounds. Interface: the plan artifact path (ABSOLUTE — `.scratch/` does not exist
in fresh lane worktrees) + per-lane write scopes; review mechanics belong to
that skill, not here.