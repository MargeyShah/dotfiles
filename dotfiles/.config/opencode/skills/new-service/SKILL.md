---
name: new-service
description: Use when adding, setting up, importing, or standing up a new service/stack in the media-server docker repo (~/docker on Pistachio) — "add navidrome", "set up X with traefik", "new service on subdomain Y", "new stack", "import this compose example". Covers gathering routing/secrets/datastore decisions (ASK when the user didn't specify), the just ns / composify build path, Docker secrets (native vs wrapper), Postgres/Valkey/SQLite choice, traefik templates + middleware chains, and stand-up + verification.
metadata:
  provenance: fleet-learning
  captured: 2026-12-17
---

# New service — media-server docker repo (~/docker)

One repo, one pattern: stack compose files under `stacks/` (included from the
root `docker-compose.yml`), routing centralized in
`apps/traefik/rules/services.env` (NO labels in compose files), `just`
targets wrapping `composify`. Generated `app-*.yml` rules are never
hand-edited. Worked example on disk: `stacks/music/` + the MUSIC block in
`services.env` (navidrome, 2026-12-14); second: `stacks/infisical/`
(2026-12-17 — the wrapper + `profiles: [all]` pattern for apps with no
native secret-file support).

## 1. Gather first — ask what wasn't given

Don't guess routing/auth/datastore decisions. Ask (question tool) for:

| Question | Default / recommendation |
|---|---|
| Service + stack name, image | Check the image's upstream docs first (secrets support, default paths, user/PUID behavior) |
| Expose via traefik? | Subdomain = service name; `internal-only` template if LAN-only; no routing for workers/cron |
| Auth chain | Web app w/o own login → `chain-authentik` (SSO). Media server w/ own auth + app clients (plex/jellyfin/navidrome) → `chain-no-auth-media` + `ip-bypass` (SSO breaks subsonic/app APIs). Internal tool → `chain-no-auth-internal` |
| Port mapping | Default: NO host `ports:` mapping — traefik reaches the container port on `traefik-net`; put the container port in services.env |
| Volumes | `${DOCKERDIR}/<name>:/data` (app state; dir must exist + be owned by the container user) + `${PLEXDIR}/...` for media (`:ro` when read-only) |
| Database | ASK: Postgres vs SQLite vs none — see §5 |
| Secrets | See §4 — investigate the image first |
| Profiles | None picked = always active; groups like `[music, media-mgmt, all]` gate under `--profile` |
| Base image | Record the stack's base image line — image, tag, and build trigger (GHA workflow or local build): upstream image as declared, or the locally-built base (`<project>-<eco>-deps:<toolchain>-<lockhash>`) and what rebuilds it. Missing = not done |

## 2. Build

Human at a terminal: `just ns` — the form asks exactly the questions above.

Agent (no TTY — the forms need one): use the same composify building blocks
the form calls, then format + stand up (§6):

```python
from composify.compose import Service, add_include, append_service
from composify import traefik

svc = Service(                       # defaults: restart unless-stopped,
    name="...", image="...",         # security_opt no-new-privileges,
    user="${PUID}:${PGID}",          # container_name = name
    networks=["traefik-net"],        # pass profiles=None for always-active
    volumes=["${DOCKERDIR}/...:/data", "${PLEXDIR}/...:/music:ro"],
    environment={"TZ": "${TZ}"},
)
append_service(REPO/"stacks/<stack>/docker-compose.yml", svc, comment="...")
add_include(BASE_COMPOSE, "stacks/<stack>/docker-compose.yml", comment="<stack>")
traefik.append_entry(traefik.SERVICES_ENV, service_name="...", container_name="...",
                     subdomain="...", port=..., middleware_chain="...", template="...")
```

- `user: ${PUID}:${PGID}` ONLY if the image honors it — linuxserver images
  take `PUID`/`PGID` env instead; navidrome ignores both and wants the
  `user:` directive. Check upstream docs.
- Then `just f` (format + repo standard + check; also prunes dangling
  includes). Stack file deleted later? `just fi` prunes the include.
- Mount gotcha: images declaring `VOLUME` (navidrome: `/data`, `/music`)
  + bind mounts at CHILD paths can fail at container create ("read-only
  file system" on mountpoint mkdir) — especially after a recreate over an
  old ro bind. Fix: `docker rm -f <svc>` + fresh `up -d`. Layout changes
  that alter navidrome's library roots: wipe `apps/<name>/navidrome.db*`
  (+ artwork/cache) first — no user data exists pre-wizard.
- Wrapper pattern (images with NO native secret-file support): resume-style
  `stacks/scripts/<stack>-<service>-secrets.sh` mounted `:ro` +
  `entrypoint:` override — the wrapper exports composed values (e.g.
  `DB_CONNECTION_URI` built from discrete secrets) then re-execs the
  image's real command (`exec "$@"` when the image defines a CMD; hardcode
  it otherwise — compose DROPS the image CMD on entrypoint override).
  `composify secrets-migrate` covers 1:1 `ENV=secret` mappings only;
  composed URIs need the hand-written wrapper. Precedent: stacks/infisical.
- Profiles: composify `Service` defaults `profiles: ["all"]`; newer stacks
  (resume, infisical, immich…) keep it, older ones (music) carry none.
  There is NO ambient `COMPOSE_PROFILES` in the repo — if a stack carries
  `profiles: [all]`, every up command needs `--profile all` or the service
  silently doesn't start.
- Stand-up secret generation: inside the staged root script (`umask 077` +
  `[ -f "$f" ] || openssl rand … > "$f"` existence guards) — never in
  user-writable staging, never regenerate key-material (ENCRYPTION_KEY-
  class) files on re-runs, never echo secret values.
- Per-stack `.env`: compose v5 loads the `.env` next to each included
  stack file implicitly for interpolation (works nested) — no `env_file:`
  needed; the ROOT `.env` wins same-name conflicts; stack `.env` vars stay
  scoped to their own file. `env_file:` is separate (injects into the
  container runtime env). Keep stack `.env`s for non-secret config only —
  secrets belong in SECRETSDIR.

## 3. Traefik routing

- `services.env` entry per service: `{PREFIX}_SERVICE_NAME / _CONTAINER_NAME /
  _SUBDOMAIN / _SERVICE_PORT / _MIDDLEWARE_CHAIN / _TEMPLATE` (+ `_SCHEME`,
  API-key/bearer vars for those templates). `just f` sorts/groups it.
- Templates: `simple`, `ip-bypass`, `api-key-bypass` / `ip-and-api-bypass`,
  `bearer-token-bypass`, `internal-only`, `root-domain*` — see
  README_TRAEFIK_SYSTEM.md for the full guide.
- Generate: `just gt` (sudo — inlines secrets into root-owned 0600
  `app-*.yml`). Agent without sudo: render the single service via
  `generate_rules` on a filtered services.env (see /tmp/opencode driver
  pattern in stacks/music history), then `install -o root -g root -m 600`
  via the staged-sudo path (§6). Traefik file provider has `watch: true` —
  new/changed rules are picked up WITHOUT a restart.

## 4. Secrets — investigate the image first

1. **Read the image's docs** for `/run/secrets` / Docker-secret support
   before wiring anything. Native patterns already in this repo: postgres
   `*_FILE`, linuxserver `FILE__*`, gluetun `*_SECRETFILE`, traefik
   `*_FILE`, authentik `file://`.
2. Native → `composify secrets-migrate-file <stack> <service> ENV=secret
   --suffix _FILE|FILE__`.
3. No native support → wrapper: `composify secrets-migrate <stack> <service>
   ENV=secret ...` writes `stacks/scripts/<stack>-<service>-secrets.sh`
   (reads `/run/secrets/*` into env, re-execs), mounts it `:ro`, sets
   `entrypoint:`, moves the env var to a secret. Pass `--exec-target` /
   `--exec-cmd` when the image has its own ENTRYPOINT/CMD (compose DROPS the
   image CMD on entrypoint override — the wrapper must re-append it).
   Worked examples: `stacks/scripts/media-utils-gamdl-secrets.sh` (copies
   the secret into a writable volume first — for apps that rewrite it at
   runtime), `stacks/scripts/kitchen-owl.sh` (env injection + shim +
   re-append default CMD), `stacks/scripts/resume-resume-secrets.sh`.
   Reference from compose as `../scripts/<file>.sh` (stack dir) or
   `scripts/<file>.sh` (flat stack). `stacks/scripts/README.md` is the
   canonical guide.
4. Secret files live in `secrets/` (root-only 0700, gitignored); top-level
   `secrets:` in the root compose (`file: ${SECRETSDIR}/<name>`). Creating
   files needs sudo (`create_secret_files` escalates; agent: stage the value
   and `install` via §6, or have the user run `just csec` — blank value =
   auto-generate).
5. Never leave plaintext secret-looking env values — `just check` warns.

## 5. Datastores — ask, and offer SQLite

- **SQLite** — when the service supports it natively and it's single-user /
  low-concurrency: a file inside the service's `${DOCKERDIR}` volume, zero
  extra containers. (Precedent: vault started sqlite, moved to PSQL when it
  outgrew it — see the commented mount in `stacks/vault.yml`.)
- **Postgres** — multi-user / multi-instance / high-concurrency, or the app
  expects a server DB: `just ndb <stack>` provisions service + secrets +
  per-stack internal `<stack>-db` network (hyphen — code wins over
  README_TRAEFIK_SYSTEM.md's `<stack>_db` wording) + canonical healthcheck
  and wires `POSTGRES_*_FILE` on attach. postgres:18+ images reject a bind
  mount at `/var/lib/postgresql/data` (crash-loop) — the 18+ convention
  mounts the parent `/var/lib/postgresql` (composify emits version-aware
  mounts; precedents: stacks/nextcloud, stacks/infisical).
- **Valkey** — only when a cache/queue is genuinely needed:
  `just nvalkey <stack>`.
- **redis → valkey is automatic**: the format/migrate pass swaps redis
  images for valkey (`datastores.swap_redis_to_valkey`). If the upstream
  example says redis, valkey is fine — don't fight the migration.

## 6. Agent privileges (no interactive sudo)

Agent shells can't do interactive `sudo`, and the docker socket is
root-only. NOPASSWD path: write a script under `/tmp/opencode/root/`,
`chmod +x` it (sudo refuses non-executable), then
`sudo -n /tmp/opencode/root/<script>.sh`. Used for: root-owned rule
installs, `docker compose up/config`, secret file installs, sshd drop-ins.

## 7. Stand up + verify

```sh
mkdir -p ${DOCKERDIR}/<name>           # container user must own it
sudo docker compose config -q          # merged compose parses
sudo docker compose up -d <service>   # + --profile all when the stack carries profiles: [all]
sudo docker logs <service> --tail 20
curl -sk --resolve <sub>.margeyshah.com:443:127.0.0.1 \
  https://<sub>.margeyshah.com/ -o /dev/null -w '%{http_code}\n'
just check                             # clean
```

- Wildcard DNS: `*.margeyshah.com` is Cloudflare-PROXIED — subdomains
  resolve to CF edge IPs (NOT 192.168.0.2) and TLS terminates at the CF
  edge (traefik `trustedIPs` = CF ranges; the host is LAN-only; router-
  side WAN forwarding is unverified). ACME DNS-01 (Cloudflare) issues
  origin certs automatically — no DNS steps for new subdomains.
- Empty library / permission errors in logs → volume ownership or path
  wrong (navidrome: data `/data` rw, library `/music` ro, per its docs).
- Multi-library navidrome: `MusicFolder` seeds ONE default library; extra
  libraries are created in Settings → Libraries with container paths. To
  make two source dirs ONE library, stage them under one container root
  (nested bind mounts) and point `ND_MUSICFOLDER` at the stage root.
- Routing 404 → check `app-<svc>.yml` exists + traefik logs; rules are
  regenerated by `just gt`, never edited by hand.

## 8. Hygiene

- Commits are auto-formatted by `.githooks/pre-commit` (`just f` on staged
  yml/services.env, re-staged; errors block).
- The repo often carries WIP — check `git status`/`git diff` before
  committing; commit only your own files (craft patches for shared files
  like services.env when WIP hunks are mixed in).
- `apps/traefik/rules/` is NOT owned solely by this repo's `services.env`:
  `app-*.yml` files may come from other compose projects or route to
  non-docker/other-host backends (`CONTAINER_NAME=<ip>` external pattern),
  and blocks do get removed from `services.env` while the domain stays live
  off the generated file (e.g. `stream`, `ai`). A file that matches no
  current `SERVICE_NAME` is NOT an orphan — never unlink/`rm` `app-*.yml`
  on name-matching grounds. Generation only ever writes; it never deletes.