---
name: fleet-crypto
description: >-
  Use when keeping fleet SSH/TLS cryptography current — post-quantum key
  exchange (ML-KEM hybrids), SSH key types + naming, multi-account GitHub SSH
  keys, sshd hardening, traefik TLS options, certificate/key-type audits.
  Triggers: "post quantum", "update ssh keys", "new github account key", "is
  our tls/ssh up to date", "hybrid kex", "enable pqc", "key naming for git
  accounts". Also re-verify fleet crypto when OpenSSH/Traefik/Apple/Windows
  release PQC changes.
---

# Fleet crypto currency — SSH + TLS

Keep the fleet's SSH and TLS crypto current. PQC is today's instance; the
standing job is: **research what's current, assess each host, apply where
safe, verify, document.** Never apply pasted guidance without checking it
against vendor sources (openssh.org/releasenotes, pqc.directory, traefik
docs, Apple/Windows PQC pages) — versions and defaults move.

## Fleet roster — host aliases (read this first; agents get burned)

The ONLY fleet host list is `~/.scripts/dotfiles/ssh/config` — parsed at
runtime by `q()` (`dotfiles/zsh/config.zsh`), first block (Pistachio) lists
first, never re-sort. Conventions (full rules: `~/.scripts/AGENTS.md`
"The SSH roster"):

- Host matching is case-sensitive on first pass: list BOTH capitalised and
  lowercase forms (`Host Pistachio pistachio`).
- Pin `HostName` (no DNS); `HostKeyAlias <alias>` when the dial address
  isn't the host's name (WSL portproxy, tunnels).
- WSL boxes register TWO host keys (distro + Windows) on one IP.
- Adding a host = add the Host block, commit, push; boxes pick it up at
  next shell start (`q()` parses live).
- The OpenCode **machines** tool names peers `cashew`, `element`,
  `element-win`, `pine` — these are ssh aliases, NOT necessarily the
  `hostname` output; when a path/tool rejects a name, check the roster.
- Agent shells reach peers via `ssh <alias>` (mesh keys in
  `dotfiles/ssh/authorized_keys`); sudo on peers is NOT guaranteed
  passwordless — test `ssh <host> 'sudo -n true'` before planning changes.
- This server (Pistachio) has a NOPASSWD rule for staged scripts:
  `sudo -n /tmp/opencode/root/<script>.sh` (chmod +x first). Peers may not.

## Current state (verified 2026-12-14 — re-assess before acting)

| Host | OpenSSH | PQ KEX (mlkem768x25519) | Notes |
|---|---|---|---|
| Pistachio (server) | 10.2p1, Ubuntu 26.04 | ✅ default-on; `sshd -T` shows it first | apt candidate = 10.2p1 — **10.6 hybrid signatures NOT available via Ubuntu 26.04 apt** (source build or next distro needed) |
| Pine | 10.5p1 (LibreSSL) | ✅ | |
| Cashew | — | ? | offline when last checked ("no route to host") |
| Element | — | ? | ssh on :2222 refused when last checked |
| Element-Windows | — | ? | WSL/Windows; check BOTH sshd sides |

Traefik (Pistachio front door): **3.8.2 / Go 1.27.5** — PQ hybrid KEX
capable. `apps/traefik/rules/tls-opts.yml`: `minVersion VersionTLS12` +
`sniStrict true`, deliberately NO `cipherSuites`/`curvePreferences` (see
below).

## PQC reference (verified against release notes / vendor pages)

**SSH key exchange** (the urgent part — harvest-now-decrypt-later):
- `sntrup761x25519-sha512` default since OpenSSH 9.0; `@openssh.com`
  variant since 8.9.
- `mlkem768x25519-sha256` added 9.9 (ML-KEM-768 + X25519, FIPS 203),
  DEFAULT since 10.0. Client warns on non-PQ KEX since 10.1
  (`WarnWeakCrypto`).
- Hybrid-only enforcement list (keeps 9.x + Win11-era 9.5 clients working
  via sntrup; Win10's 8.6p1 has NO PQ KEX — upgrade it first):
  `KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com`

**SSH signatures** (separate track — no HNDL risk, rotate before CRQC):
- `ssh-mldsa44-ed25519` (ML-DSA-44 + Ed25519 composite): experimental in
  10.4, ENABLED by default in **10.6** (2026-10); keys made with the
  experimental build MUST be regenerated. 10.6p2: allowed as CA signature.
- Generate: `ssh-keygen -t mldsa44-ed25519` (OpenSSH ≥ 10.6).
- known_hosts gotcha: OpenSSH < 10.6 REFUSES files containing
  `ssh-mldsa44-ed25519` lines (`ssh-keygen -R/-H` fail for every host) —
  don't add PQ host-key lines to known_hosts on older clients.

**TLS**: hybrid groups `X25519MLKEM768`, `SecP256r1MLKEM768`,
`SecP384r1MLKEM1024` (RFC 10024); pure `MLKEM1024` only when listed
(CNSA 2.0). Client support (verified 2026-12): Apple iOS/tvOS/macOS **26**
default-on (URLSession/Network); Chrome/Edge 131+, Firefox 132+ default-on;
OpenSSL ≥ 3.5; **Windows Schannel: supported but OFF by default** on Win11
24H2+ (KB5089573+) — enable per box with
`Enable-TlsEccCurve -Name x25519_mlkem768 -Position 0` (browsers don't use
Schannel). Traefik ≥ 3.4.2/Go 1.24 offers hybrids by default; ≥ 3.8.1
accepts PQ names in `curvePreferences` and WARNS when an option lists
classical-only curves.

## SSH key naming + multi-account GitHub

Naming — ONE UNIQUE key per host, never shared (site + account in the name):
- Fleet MESH identity: `~/.ssh/id_ed25519_mesh` on every box (uniform
  filename, content differs; the legacy generic `id_ed25519` was renamed IN
  PLACE — key material preserved, so mesh trust never changed). NEVER
  registered with GitHub.
- GIT identity: `~/.ssh/id_ed25519_<site>_<account>` (e.g.
  `id_ed25519_github_margeyshah`, `id_ed25519_github_thecarrotstick`) —
  clone/push + commit signing. Comment: `-C "<account> <host> <date>"`.
- On OpenSSH ≥ 10.6 the PQ-signature type is `id_mldsa44_ed25519_<site>_<account>`.

Setup is ONE shared path (never hand-roll it): `fresh_install.sh --profile
sshkeys` (asks git site + account; interactive runs choose new-vs-existing
key; non-interactive callers never prompt) or, per box,
`setup/ssh-account-key.sh <site> <account> [email]`. Commit email for extra
accounts: the GitHub NO-REPLY address (`<id>+<login>@users.noreply.github.com`)
— real addresses must never enter public commit history; GitHub still
attributes + verifies noreply to the account.

Multi-account GitHub (ask the user if they want more accounts added):
- GitHub refuses a key already on another account — each (account, host)
  pair gets its own key; the same key never spans accounts.
- Host alias per account in `~/.ssh/config.local` (machine-local, never
  committed — the roster `config` is fleet mesh only):
  ```
  Host github-<account>
      HostName github.com
      User git
      IdentityFile ~/.ssh/id_ed25519_github_<account>
      IdentitiesOnly yes
  ```
  `IdentitiesOnly yes` is MANDATORY — without it the agent offers other
  keys and you silently authenticate as the WRONG account.
- Clone/push via the alias (`git@github-<account>:org/repo.git`), or the
  machinery writes per-account rewrites:
  `git config --global url."git@github-<account>:".insteadOf "https://github.com/<account>/"`.
- Per-account commit identity: `includeIf "gitdir:~/projects/<Handle>/"` →
  `~/.gitconfig-<account>` with that account's noreply email + its signing
  key (`gpg.format=ssh`, `commit.gpgsign=true`); global signing stays on
  the main identity. GOTCHA (seen 2026-12-14): an account repo OUTSIDE
  `~/projects/<Handle>/` with a local `user.*` override falls through to
  the GLOBAL signing key — author email and signature key then belong to
  different accounts and GitHub shows the commit unverified. Keep account
  repos under the convention path (no local `user.*` needed), or the
  mismatch is silent. `ssh_audit_identities` (lib.sh) is the detector:
  report-only audit of every repo under `~/projects` — effective signingkey
  vs the Handle dir's includeIf key, HEAD `verify-commit`, and local
  `user.*` overrides lacking a signingkey. Rides the end of the `sshkeys`
  profile; on demand: `source setup/lib.sh && ssh_audit_identities`.
- Register keys AS that account (web UI, or `gh auth login` as it then
  `gh ssh-key add <pub>` + `--type signing`) — never via the main gh token.
  Verified commits additionally need the key registered as a SIGNING key.
- Verify: `ssh -T git@github-<account>` greets the right username;
  `ssh -G github-<account> | grep identityfile`.

## Traefik TLS rules (~/docker/apps/traefik)

- **NEVER set `curvePreferences` to a classical-only list** — setting it
  REPLACES Go's defaults (which include the PQ hybrids) and silently
  disables PQ. (The repo's old `CurveP521/CurveP384` did exactly this —
  removed 2026-12-14.) Same trap for any TLS hardening guide.
- Current policy (fallback mode): `tls-opts.yml` = `minVersion
  VersionTLS12` + `sniStrict: true`, no cipherSuites/curvePreferences.
  Capable clients negotiate hybrids automatically; incapable ones fall
  back. Zero breakage.
- **Strict PQ-only is a deliberate follow-up**, not a default:
  ```yaml
  tls:
    options:
      tls-opts:
        minVersion: VersionTLS13
        sniStrict: true
        curvePreferences: [X25519MLKEM768, SecP256r1MLKEM768, SecP384r1MLKEM1024]
  ```
  Before flipping: audit (a) Windows boxes' Schannel clients
  (`Enable-TlsEccCurve` or they fall out), (b) Apple device OS ≥ 26,
  (c) in-container API callers that hit `https://*.margeyshah.com` through
  traefik (checked 2026-12-14: fixarr/qb/jellyfin on OpenSSL 3.5.x ✅),
  (d) anything on TLS 1.2-only. Traefik watches `/rules` — edits apply
  without restart.
- Caveats: PQ ClientHello is ~1.2 KB larger — broken middleboxes can choke
  (Apple documents the failure mode); TCP routers with HostSNI can misread
  fragmented ClientHello; SSH passthrough traffic is sshd's problem, not
  traefik's. ACME dns-cloudflare (DNS-01) is unaffected by client KEX.
- Certificates: WebPKI plans to distrust ECDSA P-256 CA chains from
  **March 2027** (Chrome/Edge/Apple) — current Let's Encrypt chains are
  fine now; watch for ML-DSA/Merkle-tree cert rollouts and keep the ACME
  client (traefik) current.

## sshd enforcement rollout (when doing it)

Per host, in order: `ssh -V` (≥ 9.0 for the list below) → drop-in
`/etc/ssh/sshd_config.d/10-pqc.conf` with the hybrid-only `KexAlgorithms`
list → `sudo sshd -t` → `sudo systemctl reload ssh` (reload, NOT restart —
existing sessions survive) → verify a mesh connection still negotiates
hybrid (`ssh -v <peer> true 2>&1 | grep -i kex`). Do NOT enforce on hosts
whose clients you can't verify (offline boxes, Win10 8.6p1, automation
libraries like paramiko/x/crypto-ssh of unknown vintage) — defaults
already prefer hybrid, so enforcement is downgrade-protection, not basic
protection. Pistachio's sshd was left at defaults on purpose (2026-12-14):
peers cashew/element/element-win were unverifiable at the time.

## Verification commands

```sh
ssh -Q kex | head                      # what this build offers
ssh -v <host> true 2>&1 | grep -i "kex:"   # negotiated (want mlkem768x25519-sha256)
openssl s_client -connect HOST:443 -servername NAME -groups X25519MLKEM768 </dev/null 2>&1 \
  | grep -E "Negotiated TLS1.3 group"   # want X25519MLKEM768
openssl s_client -connect HOST:443 -servername NAME -groups X25519 </dev/null 2>&1 \
  | grep -E "Peer Temp Key|alert"       # fallback mode: X25519, no alert
curl -sk --resolve NAME:443:127.0.0.1 https://NAME/ -o /dev/null -w '%{http_code}\n'
```

After any change: re-run the app checks (curl the key subdomains), and for
fleet changes re-check `git status` in `~/.scripts` — commit + push per
AGENTS.md so boxes converge.