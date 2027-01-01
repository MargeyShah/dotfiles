# Global agent contract

Standing rules for every session on every fleet host. Per-repo rules live in
that repo's AGENTS.md; this file is the small always-on layer — keep it short.

## Workspace and scratch

- One scratch dir per session: `/tmp/opencode/<session-id>/` (create on first
  use); sub-agent lanes get `<workspace>/<lane>/` with disjoint file scopes.
  Ephemeral — remove the session dir when the task completes. Orchestrator
  sessions: the boundary hook blocks code-file writes outside the docs/config
  exception — lane scratch scripts go to `.scratch/<lane>/` (hook-sanctioned,
  gitignored); `/tmp/opencode/` stays for inline-shell output and logs only.
- `/tmp` dies on reboot: anything that must survive goes to `.scratch/` in
  the session cwd (gitignored), also removed when done. Never secrets in
  either.
- Sessions are disposable: durable state (plans, progress, decisions) lives
  in files in the repo, not in the conversation. One task per session;
  restart/resize is fine when the state is on disk.
- Backstop: a daily fleet cleanup cron (`setup/cleanup/fleet-cleanup.sh`,
  installed via `setup/cron/margey`) sweeps `/tmp/opencode/*` older than
  7 days, opencode `snapshot/`/`shell/` data older than 14 days, deepwork
  `scratch-target-*` and project-repo `~/projects/*/*/.scratch` /
  `~/Apps/*/.scratch` older than 14 days, and `/tmp/ctr-job-*` container-worker
  sync scratch older than 14 days. Regenerable build/cache dirs in project
  repos (`target/`, `build/`, `.gradle/`, `node_modules/.cache`,
  `__pycache__/`, `.pytest_cache/`, >14d) and home-dir stray files (>14d)
  are report-only by default (`--projects` deletes the build/cache dirs) —
  lanes still clean up their own; the timer is a backstop, not a license
  to leave scratch. Git worktrees and `.scratch/` are never auto-deleted
  (unmerged work / durable state — review by hand).

## Output contract

- Label lanes `L1..Ln` and tasks `T1..Tn`; IDs come from the plan/progress
  file, never improvised (no A0/T0/B0 drift).
- Use the repo's canonical vocabulary; if a concept has no term, propose a
  new one — don't invent a synonym mid-task.
- Primary sessions schedule, they don't implement: delegate edits to a
  specialist lane; one fresh child per independent deliverable, at most 3
  concurrent; a child's id is reused only for follow-ups on the same
  deliverable.
- Lane briefs MUST mandate the absolute worktree path
  (`<abs>/.slim/worktrees/<slug>/`), the `omos/<slug>` branch, squash-merge
  landing into `main`, and per-lane auto-push (owner 2026-12-28).

## Git

- Primary/orchestrator sessions never auto-push (owner-approved push);
  LANE sessions auto-push `main` per lane after a verified squash-merge
  landing (owner 2026-12-28).

## Self-learning

After a complex verified task, a user correction, or a rediscovery, run the
`self-learning` skill (triage → capture; learned skills carry
`metadata.provenance: fleet-learning` and must pass
`dotfiles/scripts/validate-skills.sh`). When a command/test/tool fails
mid-task, run `self-healing` (diagnose → patch → verify by re-running → file
a HEAL entry; verify before persist, cap 3 attempts, then abandon honestly).
Capture writes to the working tree; committing/pushing learned assets is
user-directed. Check the ledger + heals before big tasks. Windows boxes carry
config copies only — no repo clone; surface lessons/heals to the user for
capture through the distro.

## Fleet machines & capacity

- Allocatable build/work machines + container workers (the RAM-relief
  valve for heavy loops): `~/.scripts/AGENTS.md` §Work allocation is the
  single source; mechanics in `~/.scripts/docs/opencode-machines.md`.
  Verify a worker is online (machine list) before dispatch; wake the
  host first if asleep (`docs/wake.md`). The fleet-guard routing hook
  enforces this offload — Apple work → pine, gradle → cashew, raw-ssh
  fleet work → the machines route — always-redirect with no per-call
  RAM gate (owner decision 2026-12-21). Enforcement lives in the `fleet` plugin
  (roster line + wake-before-dispatch for machine-path
  tools); the prose is policy only. On mac the managed serve owns `:4096` — the installer
  reconciles the desktop app's bundled CLI (docs/opencode-machines.md).
