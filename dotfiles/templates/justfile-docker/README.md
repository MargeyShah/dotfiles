# justfile-docker — fleet template

The fleet's justfile shape for app repos: language gates + the docker recipe
block + the `doctor` preflight convention. Copy `justfile.example` to the app
repo root and adapt it.

## The docker recipe block (the pattern)

Every `up`-family recipe carries the same three flags, for the same reasons:

- `--build` — rebuild when files changed, so a deploy never runs stale code.
- `--force-recreate` — code/config changes always apply to the running
  container, and no duplicate `-1`-suffixed containers accumulate (compose
  recreates instead of erroring on name collisions).
- `--remove-orphans` — services deleted from the compose file disappear with
  the stack instead of lingering forever.

Profile gating: services declare `profiles:`; `build`/`up`/`down`/`ps` use the
all-inclusive profile, per-service recipes list the service's own profiles
(a bare `up -d <svc>` on a profile-gated service errors "no such service" —
this bit the source stack once; the recipe list is the documentation).

`logs` uses just's default-argument pattern (`logs svc=""`) so
`just logs` tails everything and `just logs <svc>` tails one service.

## The `doctor` preflight convention

`doctor` is the recipe that stands between "I changed something" and "the
stack runs":

- **What it checks:** config present + parseable, credentials/secrets
  resolvable, external deps reachable, required ports free, data dirs
  writable — i.e. everything `up` silently depends on.
- **Contract:** exits nonzero with one ACTIONABLE line per problem (what is
  missing + how to fix). Read-only — it reports, it never repairs.
- **Who runs it:** humans and agents, before `just up`, on every deploy path
  (local, dev-box, CI). A stack whose doctor fails does not get deployed.
- **Why:** the alternative is discovering a missing credential from inside a
  crash-looping container after the deploy window has passed.

## Adaptation points

1. Replace every `<placeholder>`: backend dir, linter/typechecker/test-runner,
   doctor command, profile names, service names.
2. The `e2e`/`audit` recipes assume the sibling templates
   (`../e2e-skeleton/`, `../responsive-audit/`) were adopted; drop them if
   the app uses different tooling.
3. Language gates follow the constitution (project-local toolchains for every
   language; the gates run from the repo root but cd into the project dir).
4. If the compose file lives outside the repo root (docker-repo layout), the
   docker recipes must cd there — see `../deploy-from-dev-box/` for that
   shape.