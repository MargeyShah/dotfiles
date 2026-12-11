# dotfiles/ssh/

## Responsibility
Two SSH facts for the whole fleet: **who exists** (`config` — the single roster
every picker derives from) and **who may dial in** (`authorized_keys` — the
mesh of per-node pubkeys). Both are symlinked/merged onto every host by
setup/lib.sh.

## Design — patterns/abstractions
- **Roster = one file**: `config` is the only place fleet hosts are listed.
  `q()` (dotfiles/zsh/config.zsh:72) parses `Host` aliases at runtime from
  `~/.ssh/config` (+ the `Include ~/.ssh/config.local` at the top for
  machine-local, uncommitted entries) — adding a Host block is the whole
  "add a host" procedure. No static host array anywhere.
- **Entry conventions** (config header comments): each entry lists the
  capitalised and lowercase `Host` forms (ssh's first pattern pass is
  case-sensitive); `HostName` is pinned to an IP (DNS is not reliable);
  `User margey`, `IdentityFile ~/.ssh/id_ed25519` (one ed25519 key per box),
  `IdentitiesOnly yes`. `HostKeyAlias` disambiguates nodes that share a dial
  address — `element` (WSL distro, `Port 2222` in mirrored mode) and
  `Element-Windows` (Windows sshd on :22) both sit at 192.168.0.222.
- **Order is semantic**: q() keeps the config's order (no sort), so the first
  Host block — Pistachio (config:16) — lists first in the picker.
- **Mesh is append-only**: `authorized_keys` holds every fleet node's pubkey
  plus "manual device" keys (trailing comment `manual device, not a fleet
  node` — never GitHub-registered, exempt from key-staleness sweeps; trailing
  comments sync, whole-line comments do not). octopi is a documented gap
  (no key yet, unreachable).

## Flow — data/control in → out
- `config` → symlinked to `~/.ssh/config` by `managed_dotfile_links()`
  (lib.sh:1737); WSL helpers `wsl_inbound_ssh()`/`wsl_outbound_ssh()` stage
  new/updated Host entries into this file uncommitted (lib.sh:1171+ shapes an
  entry to match the networking mode) and print the `known_hosts` line.
- `authorized_keys` → NOT symlinked. `sync_authorized_keys()` (lib.sh:918,
  called from `app_ssh()` every pass) appends each non-comment mesh line into
  the live `~/.ssh/authorized_keys` only if `line_present` says it's missing —
  local-only entries are never touched, gated on `is_known_host`, chmod 600.
  `app_ssh()`/`wsl_outbound_ssh()` also stage a box's own pubkey into this
  repo file when absent (known hosts only) for commit + push.

## Integration — consumers
- `q()` in dotfiles/zsh/config.zsh (runtime roster parsing, described above).
- setup/lib.sh: `app_ssh()`, `wsl_inbound_ssh()`, `wsl_outbound_ssh()`,
  `sync_authorized_keys()`, `managed_dotfile_links()` (config symlink),
  `ssh_allowed_signers()` per-box `allowed_signers` verification.
- Landing paths: `~/.ssh/config` (symlink), `~/.ssh/authorized_keys` (merged),
  `~/.ssh/config.local` (uncommitted, machine-local, Included).