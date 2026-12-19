---
name: gha-ci
description: >-
  Use when touching GitHub Actions workflows, CI triggers, or CI spend in any
  repo: enforcing tag-only (release/pre-release) triggers instead of
  branch-based pushes, bounding PR-review action spend with event scoping and
  concurrency cancellation, auditing workflow files for burn patterns, or
  running the pre-push forbidden-terms hygiene gate (Art. 7). Not for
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

## Fork repositories

A fork inherits the parent's workflows whether you want them or not.
When adopting or maintaining a fork:

1. **Drop ALL inherited GHA**: delete every workflow the fork picked up
   from the parent except the publish path the fork actually needs (for a
   CLI/library that is usually just the container/image build). Inherited
   test/publish workflows burn release minutes and drift from the fork's
   reality.
2. **One simpler, cleaner action name per container**: the surviving
   workflow gets a plain name (`Container`), not the parent's kitchen-sink
   name; the image path follows the fork owner's namespace.
3. **Release artifacts only when the repo needs them**: proper
   ipa/apk/exe/dmg, brew taps, AppImage — unsigned is acceptable and must
   be labeled unsigned; never fabricate artifact types a repo doesn't ship.
4. Keep the skill itself agentskills.io-compliant (SKILL.md + `name`/
   `description` frontmatter) when editing it.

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

Constitution Art. 7: **all fleet content carries zero business
identifiers — internal and remote-bound alike** (fleet assets never name
apps/repos, even if they never leave the machine); commit messages and code
comments carry technical decisions only, no fluff. The pre-push gate is the
enforcement backstop for anything leaving the local/personal domain
(GitHub remotes AND any shared surface).

- **ONE global forbidden-terms list** (owner decision 2026-12-17 — global
  only, no per-app lists): it contains every business identifier — each
  app's own name, the business platforms/websites it targets or supports,
  company names, repo names, and example specifics. **Technical stack
  vocabulary is NEVER forbidden** — external libraries, devices, and the
  OSes we build for (plus vendor names in that technical context: Android,
  iOS, Apple, Google, Linux, Windows, macOS, toolchain/library names) are
  legitimate technical content (Art. 1) and never go on the list.
- The list lives at `dotfiles/fleet/forbidden-terms` — **gitignored,
  Tier-2, never committed**; this spec names zero terms. Distribute the
  file to every fleet box that pushes (small file; copy from any box
  holding it). **Missing list = the gate FAILS CLOSED** (blocks the push)
  — never silently passes.
- Gate = **`dotfiles/fleet/forbidden-gate.sh --commits <range>`** — a
  case-insensitive scan over the commits being pushed (commit messages AND
  added diff lines; removed lines are exempt, so a scrub never punishes
  itself), run before EVERY push. Term boundaries are alphanumeric ONLY:
  `_` and other punctuation separate, so embedded forms (`github_<account>`
  key names, `<account>_bot` handles) are caught, while a term never fires
  inside a longer word (`docker` ≠ `dockerize`). Missing list = FAIL CLOSED
  (exit 2). Any hit blocks the push until scrubbed; fix the commit, then
  re-run.
