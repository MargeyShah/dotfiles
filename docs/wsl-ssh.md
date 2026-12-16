# WSL fleet boxes — SSH both ways (reference)

Deep reference for the WSL/Windows SSH provisioning rules in `AGENTS.md`
("WSL fleet boxes"). Implemented by `wsl_inbound_ssh()`,
`wsl_outbound_ssh()` and `wsl_outbound_opencode()` in `setup/lib.sh`.

There is **no Windows-side installer**: `fresh_install.sh` targets
`mac|ubuntu|wsl|bazzite` (Windows is not a family). The Windows host is
provisioned entirely *from the WSL distro* by `wsl_inbound_ssh()` (distro
inbound + Windows sshd) and `wsl_outbound_ssh()` (Windows `.ssh` + git), both
called from `app_ssh()` on the distro's install (`--profile dotfiles` is
enough). A box that never ran the distro's install — or whose `app_ssh()` was
skipped — leaves Windows unprovisioned; re-run the distro install (or
`dotfilesup`). `wsl_outbound_opencode()` (from `app_opencode_service()`) also
provisions the Windows host as its own opencode node — config + npm CLI + a
local `opencode serve` and the machines worker, each launched by a hidden `.vbs`
loop via a Startup `.lnk`.

## Networking mode decides the inbound shape

`networkingMode` in `.wslconfig` on the Windows host; the install detects it by
comparing the distro's primary IP with the Windows host's LAN IP.

- **mirrored** — the distro sits directly on the LAN at the Windows host's own
  IP, so the two nodes share the IP and cannot share a port: the distro's sshd
  is moved to `WSL_SSH_MIRRORED_PORT` (`2222`) and the Windows host's own
  sshd serves `:22`. The distro's Host entry dials `<IP>` with `Port 2222` +
  `HostKeyAlias <alias>`; the Windows host gets its own entry on the default
  `:22` with `HostKeyAlias <machine name, lowercased>` (the alias disambiguates
  the two nodes' distinct sshd host keys on one IP). **No portproxy rules are
  needed** (a netsh portproxy can only reach the Windows stack, never the
  distro), and any stale NAT-era rules are removed.
- **NAT** — the distro sits behind the Windows host and keeps listening on
  `:22`; inbound goes through a netsh portproxy + firewall allow on the
  Windows host:

      netsh interface portproxy add v4tov4 listenaddress=0.0.0.0 listenport=2225 \
          connectaddress=<distro IP> connectport=22
      powershell: New-NetFirewallRule -DisplayName 'WSL ssh inbound <alias>' \
          -Direction Inbound -Protocol TCP -LocalPort 2225 -Action Allow

  `2225` is the fleet convention (`WSL_SSH_PROXY_PORT`); the Host entry dials
  the Windows host's LAN IP with `Port 2225` + `HostKeyAlias <alias>`. The
  Windows host's sshd also serves its own `:22` entry. The WSL NAT IP is
  stable across restarts on WSL 3.x.

## What the install path does

`wsl_inbound_ssh()` (`setup/lib.sh`, called from `app_ssh()`) runs on fleet WSL
hosts (`is_known_host`). The distro-side port change (sshd drop-in, plus an
`ssh.socket` override when the box uses socket-activated SSH) is local sudo
only. The Windows side — portproxy/firewall rules, the sshd service
(Automatic + running), and removal of the stock `Match Group administrators`
block from `C:\ProgramData\ssh\sshd_config` — raises at most one UAC prompt,
only when the state differs; if declined it prints the manual commands and
continues.

Why the Match block: for local administrators it silently redirects key lookup
to `C:\ProgramData\ssh\administrators_authorized_keys`, which no fleet sync
writes — admin users get a password prompt instead of key login.

The install stages both nodes' Host entries (uncommitted) into
`dotfiles/ssh/config` and prints a `known_hosts` registration line for each:
the distro's key is keyscanned from inside, but the Windows host's key is
copied out by the elevated step
(`C:\ProgramData\ssh\ssh_host_ed25519_key.pub` → user profile) because the
distro cannot reach the Windows stack (hairpin). Mode transitions
(NAT↔mirrored) self-heal: stale rules/drop-ins are removed and the entries are
rewritten.

## The Windows host is a fleet client AND target

`wsl_outbound_ssh()` gives it:

- its own ed25519 identity (one key per node — the distro's key is not shared),
- its pubkey staged into the fleet mesh and registered with GitHub
  (auth + signing),
- the roster config + `config.local` + merged `known_hosts` copied to
  `C:\Users\<user>\.ssh`,
- the fleet mesh merged into its `authorized_keys`,
- its Windows `.gitconfig` set to the fleet signing convention
  (`gpg.format=ssh`, `user.signingkey`, `commit.gpgsign`,
  `gpg.ssh.allowedSignersFile` + `allowed_signers`) — so `git push` and
  signed commits work from PowerShell, and every fleet box can log into the
  Windows host (`<machine name, lowercased>`) on `:22`.

**Known limitation:** the Windows host cannot dial the *distro* at its own
mirrored IP (`ssh element` from Windows times out — hairpin; WSL routes only
*external* traffic to the distro's listeners). Dial the distro from any other
node.

## Lifecycle: idle stop + wsl start

WSL distros **idle-stop** when nothing keeps them alive. A `connection refused`
on a distro alias (`element` → :2222, mirrored) is the **expected down-state**,
not a broken box.

**Never WoL a distro** — the VM has no MAC of its own, and waking the physical
Windows host does not autostart the distro (no autostart task or Startup entry
exists). Start it from any fleet box instead:

    ssh <windows-node> 'wsl.exe -d <distro> -- true'

Any `wsl.exe` invocation boots the VM. With `systemd=true`
(`/etc/wsl.conf [boot]`), sshd listens within seconds; a single connection
reset right after start is sshd initializing — retry after a few seconds.