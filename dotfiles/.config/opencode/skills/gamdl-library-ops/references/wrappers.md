# Root wrappers & device lock

All privileged host operations go through `/tmp/opencode/root/*` wrappers —
sudo NOPASSWD scope is `(root) NOPASSWD: /tmp/opencode/root/*` ONLY. Anything
outside that path needs the owner's interactive terminal.

## Key wrappers

| Wrapper | Purpose |
|---|---|
| `dps.sh <docker args>` | docker passthrough as root (`sudo -n dps.sh ps -a`, `compose run`, `run --rm`, `stop`) |
| `r29-cloud.sh <cloudtool.py> [args]` | runs a `library-cleanup/cloudtools/` script inside the gamdl image with Apple auth + artifacts mounts |
| `r31-refetch.sh <urls-file> <codec> <suffix>` | refetch runner (strict codec, overwrite, no sidecars) |
| `gamdl-prune.sh` | DB prune dry-run → yes → info (via compose) |

`r29-cloud.sh` mounts: `library-cleanup` → `/artifacts`, `cloudtools` →
`/tools:ro`, auth + DB from `apps/gamdl/gamdl_conf`. Drop helper scripts in
`cloudtools/` to run them through it (the mount is read-only inside, so write
outputs to `/artifacts`).

## Device lock

One Apple-account container at a time. Symptoms of a stuck lock: new cloud
commands hang or fail auth. Fixes:

```sh
sudo -n /tmp/opencode/root/dps.sh ps -a            # list containers (Exited ones are fine)
sudo -n /tmp/opencode/root/dps.sh stop <name>      # kill a zombie holding the lock
sudo -n /tmp/opencode/root/dps.sh rm <name>        # cleanup exited containers
```

Chains (shell scripts waiting on a previous chain's DONE marker) keep the
serialization honest; logs land in the session scratch dir
(`/tmp/opencode/<session>/`).

## Container patterns

- One-shot: `sudo -n dps.sh run --rm --name gamdl-<task> -u 1000:1000
  --security-opt no-new-privileges:true --memory 3g <mounts> --entrypoint
  gamdl ghcr.io/<gh-owner>/gamdl:latest rip ...`
- Compose service (nightly): `cd ~/docker && sudo -n dps.sh compose run --rm
  gamdl <command>` — HOME=/config, config at `/config/.gamdl/config.yml`.
- Mounts for scratch work: `-v <scratch>:/scratch` (writable), read-only
  inputs with `:ro`.
- Image: `ghcr.io/<gh-owner>/gamdl:latest` (= local `gamdl-local:latest`);
  GitHub billing blocks CI release workflows — rebuild locally when the fork
  changes (`cd ~/projects/<gh-owner>/gamdl && docker build -f docker/Dockerfile ...`).

## Never

- Never leave `docker events`/stream monitors running (`| tail` on a stream
  blocks forever — the pipeline never sees EOF).
- Never run two Apple-API containers concurrently.
- Never `sudo` anything outside `/tmp/opencode/root/*` without asking.