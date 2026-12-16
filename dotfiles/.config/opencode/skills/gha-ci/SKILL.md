---
name: gha-ci
description: >-
  Use when touching GitHub Actions workflows, CI triggers, or CI spend in any
  repo: enforcing tag-only (release/pre-release) triggers instead of
  branch-based pushes, bounding PR-review action spend with event scoping and
  concurrency cancellation, and auditing workflow files for burn patterns. Not
  for general git questions.
---

# GHA / CI cost discipline

## The rule

CI runs on **tags only** — `v*` release tags and pre-releases — never on
branch pushes. A push to main (or any branch) triggers nothing. The local
gate is the working gate; tags are the release path. (Fleet-wide policy.)

## Triggers that are allowed

- `on: push: tags: ['v*']` — release builds (images, releases).
- `on: release: types: [published, prerelease, created]` — release assets.
- `workflow_dispatch` — manual, human-initiated.
- PR review actions: event-scoped (`pull_request: types: [opened,
  synchronize, ready_for_review]`) **with** concurrency cancellation
  (`concurrency: { group: ci-${{ github.ref }}, cancel-in-progress: true }`)
  so a superseded push never stacks a second run — review spend is bounded
  per PR, not per commit.

## Triggers that burn — never add

- `on: push:` without a tags filter (every push runs full CI).
- `pull_request:` without types filtering + concurrency (every push stacks
  a full run; queued runs outlive the commits that triggered them).
- `schedule:` intervals tighter than the data actually needs (periodic
  refresh work belongs in the app's own worker loops, not Actions cron).

## Audit checklist (when touching any workflow file)

1. `grep -n "on:" .github/workflows/*.yml` — every trigger accounted for
   against the allowed list above.
2. Push events carry a `tags:` filter (or no push trigger at all).
3. PR-event workflows have `concurrency` + `cancel-in-progress: true`.
4. Cost shape: no full matrix where one target suffices; caching actions
   on (`actions/cache`, language package caches) where the tool supports it.
5. Doc-audit rule: the repo's AGENTS.md/plan records the trigger policy in
   the SAME commit that changes it.

## When CI must run on a branch

Ask first. The default answer is no — run the gate locally (the repo's
documented gate command), push, and let a tag carry CI. A review agent on
a PR event is the sanctioned always-on surface (bounded by rule 3 above).