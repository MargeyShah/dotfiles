# AGENTS.md

Guidance for AI agents (and humans) working in this dotfiles repo.

## Layout

- `dotfiles/` — tracked configs, symlinked into place by `setup/lib.sh`
  - `.zshrc` — shell startup. Top block: lazy dotfiles update (5-min throttle,
    prompts only when behind origin *and* fast-forwardable *and* no tracked
    modifications; `y` → ff-only merge + `exec zsh`)
  - `ssh/config` — **the single fleet roster for SSH** (see below); machine-
    specific overrides live in untracked `~/.ssh/config.local` (Included)
  - `ssh/authorized_keys` — fleet mesh of pubkeys. Synced append-only into
    `~/.ssh/authorized_keys` by `sync_authorized_keys()` (`setup/lib.sh`,
    called from `app_ssh()`); local-only entries are never touched
  - `zsh/*.zsh` — snippets loaded via zinit
  - `zsh/env.zsh` — hostname roster (`HOSTS_*` lists); single source of truth
    for "is this one of our machines" (`is_known_host` gates key distribution,
    fleet access, and install extras)
- `setup/` — `fresh_install.sh` (entrypoint, profiles: server|desktop|disney|
  dotfiles) + `lib.sh` (all steps, helpers, app objects)

## The SSH roster — q() / fzf

`dotfiles/ssh/config` is the **only** place fleet hosts are listed. `q()`
(`dotfiles/zsh/config.zsh`) parses `Host` aliases at runtime from
`~/.ssh/config` + `config.local`, resolves each entry's user with `ssh -G`,
and filters the current machine (case-insensitive, including the hostname's
first segment, so `element-tunnel` is hidden on `Element-Windows`).

**Adding a host to q() on every box = add a Host block to `dotfiles/ssh/config`,
commit, push.** Each box picks it up at its next shell start (lazy-pull prompt)
or `git -C ~/.scripts pull`. There is no second list — do not reintroduce a
static host array.

Entry conventions:

- Pin `HostName` (no DNS). Host matching is case-sensitive on the first pass,
  so list both the capitalised and lowercase forms for capitalised names
  (`Host Pistachio pistachio`).
- Every fleet box: `User <user>`, `IdentityFile ~/.ssh/id_ed25519`,
  `IdentitiesOnly yes` (one ed25519 key per box; the mesh of pubkeys lives in
  `dotfiles/ssh/authorized_keys`).
- Use `HostKeyAlias <alias>` when the dial address is not the host's name
  (WSL portproxy, tunnels). Register the host key once per box:
  `<alias> <keytype base64>` in `~/.ssh/known_hosts`.

## WSL fleet boxes — inbound SSH from the LAN

WSL2 is NAT, so the LAN cannot dial a WSL box directly. Inbound SSH goes
through a **netsh portproxy on the Windows host**:

    netsh interface portproxy add v4tov4 listenaddress=0.0.0.0 listenport=2225 \
        connectaddress=<WSL NAT IP> connectport=22
    powershell: New-NetFirewallRule -DisplayName 'WSL ssh inbound <alias>' \
        -Direction Inbound -Protocol TCP -LocalPort 2225 -Action Allow

- `2225` is the fleet convention (`WSL_SSH_PROXY_PORT`, `setup/lib.sh`).
  Rules persist on the Windows side; the WSL NAT IP is stable across restarts
  on WSL 3.x.
- **The install path sets this up automatically**: `wsl_inbound_ssh()`
  (`setup/lib.sh`, called from `app_ssh()`) runs on fleet WSL hosts
  (`is_known_host`). It raises one UAC prompt (netsh + firewall need
  elevation), waits for the result, verifies both rules, stages the Host entry
  (uncommitted) into `dotfiles/ssh/config`, and prints the host-key
  registration line. If the prompt is declined it prints the manual commands
  and continues.
- The ssh config entry for a WSL box carries `Port 2225` +
  `HostKeyAlias <alias>`; `HostName` is the Windows host's LAN IP.
- If `.wslconfig` `networkingMode=mirrored` is ever applied (`wsl --shutdown`),
  the box joins the LAN directly: drop `Port 2225` from its Host entry and
  delete the Windows rules:
    netsh interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport=2225
    powershell: Remove-NetFirewallRule -DisplayName 'WSL ssh inbound <alias>'
  (element's current firewall rule is named `WSL element ssh` — same shape.)

**When asked to add a new host to q()/fzf:**

1. It's a normal LAN box → Host block only (conventions above).
2. It's a WSL box → also: portproxy + firewall rule on its Windows host
   (elevated; or just re-run `bash ~/.scripts/setup/fresh_install.sh
   --profile dotfiles` inside it — `wsl_inbound_ssh()` is idempotent), Host
   block with `Port 2225` + `HostKeyAlias`, register its host key in the
   fleet's `known_hosts`, and append its pubkey to
   `dotfiles/ssh/authorized_keys` (every box syncs it on the next install
   pass, or run the sync loop manually).
3. Commit + push. Boxes converge at their next shell start.

## Git

- Per-box ed25519 signing keys (`gpg.format=ssh`); each box verifies locally
  via its own `~/.ssh/allowed_signers` (`ssh_allowed_signers()`).
- Single branch `main`; boxes auto-converge via the lazy-pull prompt. Push
  from any box; others pick it up on next shell start.
