# deploy-from-dev-box — fleet convention

Deploying an app from the dev box (rather than a CI pipeline) without leaking
machine identity into the repo, without committing anything to the shared
docker repo, and without trusting "Started" as success. Extracted from a real
stack that runs ~70 other services on the same docker repo.

## The pattern, in pieces

### 1. Audit-then-deploy

Before any deploy, run the git-state audit (`stack-audit.sh`) across the
app's component set: signature coverage, author identities vs the allowlist,
remote URLs (opt-in banned pattern), dead SHA citations in tracked docs,
worktree cleanliness. A dirty or unsigned stack is not deployable; the audit
exits nonzero on any FAIL.

### 2. Machine identity never enters the repo

- The deploy scripts carry **zero machine identity** (host, home paths, run
  user, docker repo root). All of it comes from a machine-local env file.
- `deploy.env.example` (placeholders only) ships in the repo; the real file
  is copied to a machine-local dir and filled in. The repo never learns the
  real values.
- Scripts use **absolute paths only** — root's `~` is not the owner's home
  (the env file supplies it).

### 3. Path-scoped execution, canonical copies in the repo

The scripts live canonically in the app repo's `scripts/deploy/` (versioned,
so a `/tmp` wipe costs one `cp`), and are *executed* from a machine-local dir
the owner's sudoers rule is scoped to (path-scoped NOPASSWD; everything else
prompts — including bare `docker`). Running as root via that rule is the
whole trick: the scripts call `docker` directly without sudo inside.
After a wipe: restore the sudoers rule if lost, `mkdir` the dir, copy the
scripts + env template from the repo, fill the env, `chmod +x`.

### 4. Build discipline

- The owner-owned parts (e.g. a frontend bundle whose `node_modules`/`dist`
  must stay user-owned) build **as the repo owner** via a `runuser` drop with
  an explicit PATH (the drop does not inherit the owner's toolchain dir).
- Build-time identity injection (e.g. the live API URL baked into a bundle)
  comes from the deploy env at build time — the repo's tracked env file
  carries a placeholder, shell env beats it.
- **Warn-and-reuse** on non-critical build failures (e.g. a frontend build
  blip): keep the existing bundle and proceed with the backend deploy, but
  make the staleness visible as a WARNING; FATAL only when nothing shippable
  exists at all.

### 5. Verify after every deploy — never trust "Started"

A deploy went "healthy" once while the boot backfill was failing on a missing
column; only logs + a live probe caught it. Standing verification:

```sh
. <machine-local>/deploy.env
docker logs <container> --tail 15        # no boot/migrate errors
curl -sf "https://$APP_HOST/<probe-1>"   # the app's live endpoints
```

### 6. Rollback is an image id, not a redeploy guess

`docker inspect` the container for its image BEFORE upgrading; the previous
`:local` image stays dangling but runnable — rollback = redeploy that id.

### 7. Zero commits to the shared docker repo

The docker repo tracks nothing about this app: the service's compose file,
proxy rules, data dirs, and secrets all live **untracked**, kept out of
`git status` via the repo's local-only `.git/info/exclude`. No commit can
ever mention the app or what it does. If a tracked docker-repo file must
ever change, run the repo's own format/check recipes on exactly those files
before leaving them.

### 8. Scope derivation from ground truth (the channel-scope pattern)

When the app's runtime scope (an allowlist of resources it may touch) must
match what actually exists, **derive it from the ground-truth data tree,
read-only**, and emit a versioned artifact the app's config consumes
(`derive-allowlist.example.py`):

- walk the tree, collect the distinct (parent, child) id pairs from the data
  files — a directory may hold files of more than one child, so count
  distinct pairs across ALL files, not per directory;
- skip non-data files (manifests) that carry no ids — they never add a pair;
- fail LOUDLY on corruption or a child id appearing under two parents (the
  derivation is malformed — never guess);
- emit `{version, source, items}` — the version + provenance travel with the
  artifact;
- never write into the tree.

## Files

| File | Role |
|---|---|
| `stack-audit.sh` | The git-state audit (five checks; see header). |
| `deploy.env.example` | Machine-local env template (placeholders only). |
| `derive-allowlist.example.py` | Ground-truth scope derivation skeleton. |

## Hygiene

App/repo names, real hosts, real users, and platform names never appear in
the template dir (Art. 7) — they live in the app repo's `scripts/deploy/` and
the machine-local env file.