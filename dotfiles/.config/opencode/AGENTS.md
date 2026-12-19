# Global agent contract

Standing rules for every session on every fleet host. Per-repo rules live in
that repo's AGENTS.md; this file is the small always-on layer — keep it short.

## Workspace and scratch

- One scratch dir per session: `/tmp/opencode/<session-id>/` (create on first
  use); sub-agent lanes get `<workspace>/<lane>/` with disjoint file scopes.
  Ephemeral — remove the session dir when the task completes.
- `/tmp` dies on reboot: anything that must survive goes to `.scratch/` in
  the session cwd (gitignored), also removed when done. Never secrets in
  either.
- Sessions are disposable: durable state (plans, progress, decisions) lives
  in files in the repo, not in the conversation. One task per session;
  restart/resize is fine when the state is on disk.

## Output contract

- Label lanes `L1..Ln` and tasks `T1..Tn`; IDs come from the plan/progress
  file, never improvised (no A0/T0/B0 drift).
- Use the repo's canonical vocabulary; if a concept has no term, propose a
  new one — don't invent a synonym mid-task.
- Primary sessions schedule, they don't implement: delegate edits to a
  specialist lane; one fresh child per independent deliverable, at most 3
  concurrent; a child's id is reused only for follow-ups on the same
  deliverable.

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
  host first if asleep (`docs/wake.md`).
