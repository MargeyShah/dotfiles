---
name: gha-ci
description: >-
  Use when touching GitHub Actions workflows, CI triggers, or CI spend in any
  repo: enforcing tag-only (release/pre-release) triggers instead of
  branch-based pushes, bounding PR-review action spend with event scoping and
  concurrency cancellation, auditing workflow files for burn patterns, or
  running the per-app pre-push forbidden-terms hygiene gate (Art. 7). Not for
  general git questions.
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

## Commit identity & release attribution

Ownership of a repo's commits belongs to the account that owns its
`~/projects/<Handle>/` directory. Before committing — and before any
release, tag, or package publish — verify, never assume:

1. **Read the effective identity from gitconfig**, don't hardcode accounts:
   `git config user.email` and `git config user.signingkey` resolve through
   the global `includeIf "gitdir:~/projects/<Handle>/"` mappings, each
   pointing at a `~/.gitconfig-<Handle>` with that account's noreply email
   and SSH signing key.
2. **Check prior commit authors**: `git shortlog -sne HEAD` — if the top
   author emails don't belong to the Handle account the directory names,
   stop and reconcile before the first commit of the session.
3. **If the project dir was moved into the relevant `~/projects/<Handle>/`
   directory** (or repo ownership moved accounts), correct the authorship:
   - Future commits: the includeIf identity applies automatically — verify
     with `git log -1 --format="%an <%ae> %G?"` after committing.
   - Prior authors: rewrite ONLY with explicit owner direction. Recipe:
     backup bundle first (`git bundle create <repo>-pre-rewrite.bundle --all`),
     `git-filter-repo --mailmap` (old email(s) → the account's noreply
     email; filter-repo maps author AND committer), re-sign the rewritten
     range with the account key (`git rebase --exec 'git commit --amend
     --no-edit -S' <unchanged-base>`), force-push the branch, and re-point
     any tags that landed on rewritten commits.
   - A repo OUTSIDE `~/projects/<Handle>/` falls through to the GLOBAL
     signing key — author email and signing key then belong to different
     accounts and GitHub shows the commit unverified (fleet-crypto gotcha,
     seen 2026-12-14). Keep account repos under the convention path;
     `ssh_audit_identities` detects drift.

## Hygiene gate (forbidden terms)

Constitution Art. 7: anything remote-bound carries **zero business
identifiers** — commit messages and code comments carry technical decisions
only, no fluff. Scope is everything that leaves the local/personal domain
(GitHub remotes AND any shared surface), not just git pushes.

- Every app repo keeps a **forbidden-terms list**: the app's own name and its
  target platforms are ALWAYS in it, plus company names, platform names, repo
  names, and example specifics.
- Gate = **case-insensitive word-boundary grep over the commits being
  pushed** — commit messages AND diffs — run before EVERY push. Any hit
  blocks the push until scrubbed; fix the commit, then re-run.
- The list is per-app and Tier-2 (personal remote / gitignored) — never
  committed, never a specific app named here.
