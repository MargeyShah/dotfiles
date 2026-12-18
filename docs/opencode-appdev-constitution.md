# App-dev constitution (fleet)

Standing preferences for every app the fleet builds. The plan stage **always
reads this file**; per-project `AGENTS.md` sections extend or override articles
(workspace beats global — Kiro steering precedent). This doc is the single
source for shared design goals; per-app docs keep business specifics, and
generified skills read those per-app docs instead of restating them.

**Amendment process** (spec-kit precedent): every change gets a dated entry in
the amendment log with rationale + owner approval. No silent edits.

## Article 1 — Mobile stack

- Shared core logic: **Swift**, via the **Swift SDK for Android** (official
  since Swift 6.3; current: NDK r30 / Swift 6.4). Cross-compiles from
  **macOS or Linux hosts only** — Windows (`element-win`) is never an Android
  build lane.
- UI: two layers — **SwiftUI** (iOS) + **Jetpack Compose** (Android). The
  two-UI trade-off is explicitly accepted. **Tauri is dated** (owner decision
  2026-12-17): no new Tauri work; existing scaffolds get migration tickets,
  not extension.
- Shared-core boundary: Swift stdlib + modern Foundation + C/C++ interop
  **only**. Anything touching Apple-specific frameworks (CoreData, Metal,
  Security/Keychain, UIKit family) lives behind platform abstractions.
  Enforced mechanically: import-scan of shared-core sources (Apple-framework
  imports outside abstractions = blocker finding).
- Toolchain pins: Swift / SDK / NDK / swift-java versions pinned per app and
  verified current **at plan time** (the SDK moved materially 3x in 14 months —
  verify against swift.org, don't trust the doc). swift-java interop is
  pre-1.0: pin exactly, keep the bridge a narrow versioned module, JNI
  discipline (small interfaces, few larger calls).
- 16 KB page-size compliance; check Swift Package Index Android compatibility
  before depending on a package.
- Responsive design is mandatory: form-factor matrix (iPhones, iPads, iPhone
  Duo foldable, Android aspect ratios) emitted in every app plan; verification
  is machine-gated, not eyeballed. The audit tool (`responsive-audit.js`
  pattern) must be **validated against real device classes before trust** —
  and the review workflow audits the audit tool itself (dogfood).
- Motion/animation: apps ship intentional motion; conventions from the
  impeccable skill + owner-curated online examples (reference links: TBD, see
  open items in docs/opencode-appdev.md).

## Article 2 — Backend, workers, tooling

- **Rust for everything possible** (owner decision 2026-12-17): backend
  services and all tooling prefer Rust; existing apps are being redone in Rust.
  Exceptions (e.g., an existing Python web tier) must be declared in the app
  plan with rationale.
- Low idle backend overhead is a hard goal: short-lived workers, no per-task
  state held idle.
- Workers run **on the backend** and ramp up usage as needed (not separate
  always-on pods).
- Worker-run observability is a fleet pattern: every app exposes an **admin
  page** listing worker runs — run logs, success/failure, run type (e.g.,
  "fetch data for <x>"), and schedule for routine workers.

## Article 3 — Infrastructure

- **Docker compose only** (owner decision 2026-12-17) — no k8s. Frontend /
  backend as separate containers, separate DB container, Valkey if needed.
  Networking per the `composify` approach (~/docker repo, `new-service` skill).
- HA/scale-out story: horizontally scalable backend containers; workers
  embedded per Article 2; compose-level replication. Single-host compose is
  the standard until an app outgrows it (then the plan declares the step-up,
  not this doc).
- **~/docker comment hygiene (leak prevention)**: a new service gets exactly
  ONE single-line comment above it — the application name (hyphenated) + a
  small blurb of what it does. No reasoning/comment blocks in compose files or
  `services.env` (they leak what the app is). Reasoning lives in the app repo
  (compose example in the project, or its docs/AGENTS). The `new-service`
  skill is updated to enforce this.

## Article 4 — Multi-tenancy & access

- Tenancy is **declared or asked — never assumed** (owner anti-overdesign
  rule): if an app's multi-tenant status is unspecified, the plan stage ASKS.
  Overdesigning tenancy boundaries for a single-tenant app is a defect.
- When multi-tenant: hierarchy is **company (or a domain-appropriate term per
  the app's domain) → workspace → resources**; actor-derived ownership;
  workspaces can be inherited from a company via SSO based on user role.
- **SCIM and OIDC connectors are both offered** (owner decision 2026-12-17).
  OIDC = authentication + role claims (carries the company→workspace
  inheritance); SCIM = lifecycle provisioning (create/update/deactivate, group
  sync). The plan asks which the tenant's IdP supports and declares the
  choice; JIT provisioning from OIDC claims is the lightweight fallback when
  SCIM is absent. Require-both is never the default.
- Security boundaries cover workers and all components, not just request
  paths.

## Article 5 — Data, memory, host discipline

- DB selection is a plan-stage decision, including whether multiple databases
  are needed. SQLite at family/self-host scale (idempotent DDL/migrations,
  single-writer discipline); multi-user/multi-instance → Postgres; cache/queue
  only when genuinely needed (Valkey).
- Memory optimization and large-data handling must be addressed in every plan.
- Host resource discipline: RAM-aware builds (free-vs-available, max-workers
  caps, build-only-at-≥4 GB rule), gradle `--stop`, project-local
  `GRADLE_USER_HOME`.
- **Project-local dependencies for every language** (owner decision
  2026-12-17): Python venvs, project-local GRADLE_USER_HOME, node_modules,
  .build, cargo target dirs — never system-level installs.

## Article 6 — Security baseline

Consolidated from the app audit (per-app patterns, fleet-ized):

- Fail-closed route policy; CSRF protection; per-login token rotation; secrets
  via vault/age envelopes + `*_FILE` patterns; bearer tokens never in
  localStorage; no secrets in plaintext env.
- No secrets/PII in logs, analytics, crash reports, or network calls (push
  payloads use a leak-safe allow-list).
- Endpoint authz coverage: every route has an authz check — verified by a
  grep-shaped mechanical check, not by reading.
- Trusted-host checks: CORS, deep links, ATS.
- OIDC/SSO gate pattern: DB settings override env, UI-managed, secret
  write-only.
- Private-content handling: any app with owner-private data needs push-gating
  + a sanitization plan before remote creation (a prior app's D4 residual is
  the cautionary case).

## Article 7 — Hygiene

- **Commit messages, code comments, and ALL fleet content: zero business
  identifiers** — no company names, **business** platform names, **app/repo
  names**, or example specifics. **The ban is absolute for fleet assets
  (dotfiles docs, skills, templates, configs): app/repo names never appear
  in fleet content — internal or remote-bound alike** (owner ruling
  2026-12-17). The pre-push gate is the enforcement backstop for anything
  leaving the local/personal domain (GitHub remotes, chat servers, any
  shared surface). Per-app Tier-2 docs/repos are the by-design exception —
  that is where app names live. Technical decisions on implementation only,
  no fluff. Enforced by a pre-push forbidden-terms grep gate against **ONE
  global list** — `dotfiles/fleet/forbidden-terms`, gitignored Tier-2, no
  per-app lists (owner decision 2026-12-17): the list holds every business
  identifier; **external libraries, devices, and the OSes we build for —
  plus vendor names in that technical context (Android, iOS, Apple, Google,
  toolchain/library names) — are legitimate technical vocabulary per Art. 1
  and never forbidden**. Missing list = the gate fails closed.
  (Owner decisions 2026-12-17; platform-term + internal-scope + global-list
  rulings same day.)
- **Docs tiers** (settled): **Tier 1** = generic fleet docs (this
  constitution, the loop design, AGENTS.md) — GitHub-safe, versioned in
  dotfiles, propagated to every box; they carry NO app/repo/business-platform names (technical platform/vendor terms are legitimate vocabulary — see the hygiene ruling above).
  **Tier 2** = per-app docs (business specifics, game/domain design,
  device-sideload procedures, anything naming the app or its **business**
  platforms) — versioned but NEVER on a GitHub remote: the app repo pushes
  to a personal remote only, or the docs are gitignored. Fleet skills READ
  Tier-2 docs by path at runtime (resolved locally — never inside
  GitHub-bound content). Per-app mechanism (personal remote vs gitignored)
  is chosen at consolidation time. (Owner decision 2026-12-17.)
- **Codemaps are never committed**: gitignored, considered stale, removed
  after PR changes; used as needed then cleaned up. (Owner decision
  2026-12-17; a per-app codemap contradiction is fixed accordingly.)
- **Data-loss safety**: never delete a file you only needed to read — create
  a copy and work in scratch space (`.scratch/` in the repo, or
  `/tmp/opencode/<session>/worktree`). Lanes AND the top-level session clean
  up scratch/build assets when done; subagent briefs always state the cleanup
  obligation. (Owner decision 2026-12-17.)
- Branch lifecycle: feature branches push granularly to origin; **squash
  commits when going into main** (feature-into-feature PRs squash too); old
  branches deleted on origin and local once done. (Owner decision 2026-12-17.)
- Git identity: fleet convention (per-account includeIf, SSH signing, never
  rely on gh/home defaults; stale remote/dead SHA = STOP and flag).

## Article 8 — Verification & docs

- TDD + language gates: Python (ruff/mypy/pytest, coverage floor), Rust
  (cargo test + clippy `-D warnings`), web (browser-verification workflow:
  zero unexpected console errors, quirk backlog).
- Doc-audit-same-commit rule: stale docs are defects; docs are audited in the
  same commit as the code changes.
- Code-truth convention: docs cite code (file:line) so they can be audited
  against reality.
- Evidence before "done": every plan task carries acceptance criteria + named
  evidence (test output, screenshots, curl).
- Responsive verification machine-gated (Article 1).

## Article 9 — Review locality

- **All code-review tooling and skills run 100% locally** (owner hard rule
  2026-12-17): no external AI services, no code sent off-fleet, no GitHub
  review comments. GitHub is a convergence/backup remote only.
- Reviewers are **clean-context and read-only**: diff + plan/spec + targeted
  read-only repo queries; no author conversation history; edit permissions
  denied during review.
- Review discussion happens locally; the loop addresses findings and merges
  locally.

## Amendment log

- 2026-12-17: initial constitution (owner decisions from the plan/review-loop
  research fold-together; decisions D1–D16 of docs/opencode-appdev.md).
- 2026-12-17: Art. 7 — forbidden identifiers are business names only
  (company, business platforms, app/repo names, example specifics);
  technical platform/vendor terms (Android, iOS, Apple, Google, OS names)
  are legitimate vocabulary per Art. 1 and never forbidden. Rationale:
  Art. 1 mandates platform-technical content (manifests, CI configs,
  toolchain paths); a gate forbidding it would block legitimate pushes.
  Owner ruling.
- 2026-12-17: Art. 7 — internal-scope ruling: app/repo names (and the
  business-identifier class) are blocked in ALL fleet content — internal
  docs, skills, templates, configs, commits, comments — not just
  remote-bound content. The pre-push gate remains the enforcement surface
  for content leaving the local/personal domain; Tier-2 per-app docs/repos
  remain the by-design exception. Owner ruling.
- 2026-12-17: Art. 7 — exemption-class clarification (owner): the
  never-forbidden technical vocabulary is specifically external libraries,
  devices, and the OSes we build for — plus vendor names in that technical
  context. Business identifiers remain blocked in all fleet content.
- 2026-12-17: Art. 7 — forbidden-terms list is ONE global list
  (`dotfiles/fleet/forbidden-terms`, gitignored Tier-2), not per-app:
  owner decision (per-app/project-level lists explicitly declined the
  same day). Missing list = gate fails closed. Technical-stack exemption
  unchanged.