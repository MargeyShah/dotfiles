# Fleet work rules — shared by the root orchestrator and the cloud loop

Single source for both loops. Appended via `orchestrator_append.md` /
`cloud_append.md` symlinks; change once, both loops follow.

## Project directory

- Work assigned to a non-container machine (Pine/cashew route) runs inside
  the SAME project directory as the session: `~/projects/<Owner>/<repo>` on
  Linux/mac hosts, `~/Apps/<repo>` on Windows hosts. Create the path if
  missing (`mkdir -p`); never use `~`.

## Delegation

- Primary orchestrators delegate; they never edit files themselves.
- One fresh child per independent deliverable; reuse a child only for
  follow-ups on the same deliverable. At most 3 concurrent children.
- Children return results via their final response.
- Delegate ONLY with the subagent/task tool. Never create or drive sessions
  with `session.create` / `session.prompt` — that spawns a fresh orchestrator
  session (parentless), not a child, and recurses. This applies to EVERY
  agent, including `cloud-*` and lane subagents: if you cannot take an
  assignment or need a different specialist, report the blocker to your
  parent — never spawn a session for it.
- For NEW work, omit `sessionID` entirely. Never pass your own session id, a
  placeholder, or any id you were not given. Pass `sessionID` only to resume
  one of YOUR OWN children, using the exact id a prior subagent call returned.
- If a subagent call errors, report the error. Do not work around it by
  spawning a new session.

## Cleanup

- Every lane/subagent cleans its own scratch: `/tmp/opencode/<session>/`,
  `.scratch/`, and build artifacts (`target/`, `__pycache__`,
  `node_modules` cache, `.scratch` in project repos).
- The lane report lists what was removed, or `none`.
- `setup/cleanup/fleet-cleanup.sh` is the daily backstop, not a license to
  leave scratch.

## Base image

- Every project declares its base image: ecosystem, tag scheme, builder,
  pull/fallback, and how the build consumes it. A missing base image is a
  plan gap (see the `appdev-plan` / `appdev-review` skills).
- Container-worker reading: `oc-worker-proj-<slug>:<dep-hash>`.
- Host-side reading: `<project>-<eco>-deps:<toolchain>-<lockhash>`,
  change-gated on lockfile + toolchain file.

## Lane workflow

- File-changing lanes work in `.slim/worktrees/<slug>` on `omos/<slug>`,
  with pathspec commits, then squash-merge into local `main` (ONE commit).
- The lane auto-pushes `main`; primary/orchestrator sessions commit locally
  and push only on the owner's explicit word.

## Docs map

- Rules live in `~/.scripts/AGENTS.md`; mechanics live in
  `~/.scripts/docs/`.
