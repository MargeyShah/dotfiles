---
name: appdev-review
description: >-
  Use when running PR-style review, adversarial review, diff review before
  merge, or code review for app work. Fleet review stage: local-first — never
  GitHub; mechanical pre-gates first, charter-varying read-only reviewers,
  risk-tiered depth, bounded rounds with explicit escalation.
---

# App-dev review stage

Local adversarial PR-style review of a branch diff: mechanical gates first,
charter-varying read-only reviewers, bounded convergence, merge gate. Loop
design: `docs/opencode-appdev.md` ("Review stage", "PR/branch lifecycle",
"Merge gate"); standing preferences: `docs/opencode-appdev-constitution.md`
(cited Art. N / D-N). Security lens: `security-checklist.md` (this dir).

Input from the plan stage (`appdev-plan` handoff): the plan artifact path +
per-lane write scopes. The diff under review is a branch diff in the lane's
worktree (lane = worktree = branch).

## Locality — never GitHub (Art. 9, D13)

- Review, finding disposition, and merge are 100% local. No GitHub review
  comments, no SaaS reviewers, no code or diff sent off-fleet. GitHub is a
  convergence/backup remote only.
- "PR-style" means: review a branch diff locally with PR semantics —
  findings, rounds, verdicts — not a GitHub pull request. Review threads are
  moot locally: findings are addressed in-lane (D6).
- Review outputs stay local (finding reports, nits report, coverage footer).
  Commits, code comments, and any loop-produced content carry zero business
  identifiers — the global forbidden-terms grep gate runs before anything
  leaves the local domain (Art. 7; gate spec: the `gha-ci` skill's
   hygiene-gate section).

## Mechanical pre-gates — before any model sees the diff

Ordering matters: machines verify first. A count mismatch once survived
three LLM review rounds — mechanical gates are the floor, not a courtesy.

| Gate | Command (contract) | Scope |
|---|---|---|
| Language linters/formatters | the repo's own gate (ruff/mypy, cargo clippy `-D warnings`, swift-format, ktlint/detekt, …) | changed files |
| Secrets | `gitleaks detect` (CLI, no license key) | whole repo |
| Breaking API changes | `oasdiff breaking <old> <new>` | OpenAPI repos only |
| Workflows | `zizmor .github/workflows/`, `actionlint` | workflow files |
| Dependencies | the repo's auditor (osv-scanner / cargo audit / pip-audit / …) | lockfiles |
| Diff scoping | reviewdog-style: LLM reviewers see added/changed hunks only | the diff |
| Cleanup | `git status` free of build artifacts (`target/`, `__pycache__/`, `.scratch/`, `node_modules` cache) + lane report lists its cleanup | lane worktree |

- Exit-code gates; severity-filtered failure — minor lint never blocks;
  blocker/major gate failures block the diff from review until fixed.
- Degrade gracefully: when a tool is not installed (fleet installs land in a
  later pass), the commands above remain the contract — record the skip
  honestly in the review report and continue. Never fail the loop on a
  missing tool.

## Reviewer charter protocol

Each reviewer is a subagent with:

- **Clean context** — sees the diff + the plan artifact + targeted repo
  queries only. NEVER the author's conversation history.
- **Read-only** — edit permissions denied; findings are text, not patches.
- **One lens each**: security / simplicity / architect / correctness /
  language-standards / scalability. The security lens works
  `security-checklist.md` against the `security-review` skill's standards;
  high-risk surfaces (tenancy, money, security boundaries, destructive ops)
  also pull in the `security-expert` agent alongside the checklist.
- **Contextual skill routing**: reviewers load the vendored skills matching
  the diff — SwiftUI → `swiftui-patterns` / `swiftui-view-refactor` /
  `building-native-ui` (Expo) / `swiftui-performance-audit`; React/Next →
  `react-best-practices`; shadcn/stripe/supabase/expo families as present;
  shell/ansible → repo docs — and cite the skill as the standard's source in
  findings.
- **Self-refutation pass** — every reviewer ends by trying to refute each of
  its own findings ("could a maintainer legitimately reject this?"); refuted
  findings are dropped before publishing.

**Vary the charter, not the judge.** NO debate panels, NO judge panels, no
critic-agent escalation: homogeneous-model debate is sycophantic (modal
adoption up to 85.5% in debate research) and a judge sharing the author's
blind spots inherits its correlated single-model errors. (Rejected list:
docs/opencode-appdev.md "Rejected".)

## Risk-tiered depth

- **High-risk surfaces** get the full multi-lens review. Blast-radius
  markers (Art. 6 + routing): tenancy, DB choice, HA topology, workers,
  money, persistent state, destructive ops, security boundaries.
- **Low-risk diffs** get a single combined lens (one reviewer, all angles) —
  review cost scales with risk, not diff size.
- **Scalability lens** (default assumption: most software scales) — verify the
  plan's scale-out path is honored: hot paths, N+1 / unbounded queries,
  pagination, cache/queue pressure, data-layer growth. A diff that only works
  at demo load is a `major`.

## Findings protocol

- Severity vocabulary (D3): `blocker` / `major` / `minor` / `nit` / `info`.
- Only `blocker`/`major` iterate back to the author. `minor`/`nit` batch
  into a nits report with owners — they never block a round.
- **Min-finding-confidence floor**: drop sub-threshold findings before
  publishing (PR-Agent mechanics adapted as prompt text — not the service).
- **Persistent finding state**: prior findings are re-stated VERBATIM in
  later rounds; never re-raise the same issue reworded — that reads as a new
  finding and burns the round budget.
- **Coverage footer**: every review report honestly lists the files in the
  diff that were NOT reviewed. Silence is not coverage.

## Enforcement stages — before a verdict

Each stage is a gate, not a suggestion; a miss is a finding, not a nit:

- **(a) E2E test workflow** — lane evidence carries e2e results for the
  changed flows, or a documented N/A (why e2e does not apply). Unit-only
  evidence on a user-facing flow is incomplete.
- **(b) Agent/lane scoping** — diff stays inside the plan artifact's declared
  write scopes; out-of-scope files are findings (fix or re-scope the plan).
- **(c) Docs updated alongside code** — behavior/contract changes carry their
  doc updates in the same lane; docs-only drift is a finding.
- **(d) Consolidation force-run beforehand** — the author lane runs a
  dedup/consolidation pass (merge near-duplicate logic) BEFORE review rounds;
  reviewers flag survivors, they don't do the pass themselves.
- **(e) Comments current** — comments describe what the code now does; stale
  or misleading comments are findings.
- **(f) Repeated hardcoded strings** — values/words repeated across the diff
  are extracted to constants/config where the situation warrants (not every
  literal — repetition + shared meaning).

## Round budget — anti-nitpick

- Default 2 rounds, hard cap 3.
- Same findings twice (verbatim match against the prior round) = **STUCK**
  termination — stop the loop and report STUCK to the orchestrator.
- A clean round emits the terminal token **`NO_ISSUES`**.
- Budget exhausted with findings outstanding emits a distinct **`ESCALATE`**
  status to the owner — never a silent pass.
- Findings go back to the ORIGINAL lane in its own worktree. The
  orchestrator never writes into a lane branch mid-review (branch isolation:
  lane = worktree = branch).

## Large-codebase context strategy

Codebase size never blocks review:

1. **Diff-scoped LLM review** — reviewers see added/changed hunks
   (reviewdog-style added-lines scoping), not the whole repo.
2. **Targeted queries for breadth checks** — ast-grep/grep/ctx_search across
   the whole repo for invariants the diff must not break ("every route's
   authz check present", "no raw SQL outside the data layer").
3. **Repo-wide mechanical gates** — gitleaks/dependency scanners/etc. scan
   everything regardless of diff size; zero LLM tokens.

## Merge gate

All five, in order:

1. Mechanical gates green (severity-filtered).
2. Reviewer verdicts converged — `NO_ISSUES`, or budget-exhausted with the
   escalation resolved (owner decision recorded).
3. Lane evidence attached — test/build results from the lane's worktree,
   incl. e2e evidence or documented N/A (enforcement stage (a)).
4. Base image honored — the diff's build path actually uses the base image
   the plan declares (no fresh `FROM rust:...` rebuild of deps when the
   project declares a base image).
5. Lane auto-push — lanes push `origin/main` themselves once 1–4 converge
   (owner decision 2026-12-28, LRN-20261228-j5f); owner confirmation for
   push REMAINS for orchestrator/primary sessions.

Branch lifecycle touchpoints (Art. 7; LRN-20261228-j5f): lane branches are
transient/local — NEVER pushed; one squash commit per lane into local main,
then auto-push. Supersedes "feature branches push granularly to origin";
delete the lane branch when landed. Never force-push.
