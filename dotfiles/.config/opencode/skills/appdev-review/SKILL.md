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
  language-standards. The security lens works `security-checklist.md`.
- **Platform standards from the vendored skills** (swiftui-performance-audit,
  react-best-practices, shadcn-best-practices, stripe-best-practices,
  supabase-best-practices, signing-entitlements, test-triage, …) are
  legitimate review criteria — cite the skill as the standard's source in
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

All four, in order:

1. Mechanical gates green (severity-filtered).
2. Reviewer verdicts converged — `NO_ISSUES`, or budget-exhausted with the
   escalation resolved (owner decision recorded).
3. Lane evidence attached — test/build results from the lane's worktree.
4. Owner confirmation for push/merge — deliberate-push rule: NEVER auto-push.

Branch lifecycle touchpoints (Art. 7): feature branches push granularly to
origin for convergence/backup; squash commits when going into main (and
feature-into-feature); delete feature branches on origin AND local when
done. Every push is owner-confirmed.
