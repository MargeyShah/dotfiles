---
description: Wire a new host into the fleet (AGENTS.md "Wiring a new host into the fleet"): mesh key, wake-api registry entry, ssh roster block + known_hosts, GitHub keys, then converge. Idempotent — check existing entries before adding any.
---
Wire a new host into the fleet. Follow AGENTS.md §"Wiring a new host into
the fleet" and §"The SSH roster — q() / fzf" as the source of truth; the
checklist below is that section made executable.

Arguments arrive via $ARGUMENTS: `alias` (canonical spelling) plus, as
given, LAN IP, user, OS class (`linux` | `mac` | `wsl` + its Windows
host), MAC address, and SSH port if not 22. Ask for anything missing
before editing — never guess an IP, user, or MAC. A WSL box is two
nodes (distro + Windows host): wire both, each with its own key.

## Idempotency first

Before adding anything, grep for the alias (both cases) in each target:
`dotfiles/ssh/config`, `dotfiles/ssh/authorized_keys`,
`dotfiles/zsh/env.zsh` (`HOSTS_*`), `~/docker/stacks/wake-api/registry.json`
(on Pistachio), and `~/.ssh/known_hosts`. Skip steps already done and
say which. Re-running this command on a wired host must change nothing.

## Checklist

1. **Key** — one ed25519 MESH identity per node,
   `~/.ssh/id_ed25519_mesh` on the new node, comment `$USER@<node>`.
   `app_ssh()` renames a legacy `id_ed25519` in place and generates when
   absent, never overwrites. Do not share a key between nodes.
2. **Mesh** — append the node's pubkey to `dotfiles/ssh/authorized_keys`
   (`app_ssh()` stages it on the next install pass for known hosts).
3. **Wake-api registry** — on Pistachio, add a key to
   `~/docker/stacks/wake-api/registry.json` (hot-reloaded on mtime, no
   restart). Entry shape, mirroring existing keys:

   ```json
   "<alias>": {
     "mac_env": "WAKE_MAC_<UPPER_SNAKE_ALIAS>",
     "probe": { "type": "tcp", "host": "<LAN IP>", "port": 22 },
     "sleep": { "type": "ssh", "user": "<user>", "host": "<LAN IP>",
                "cmd": "<host-appropriate sleep command>" }
   }
   ```

   Rules: the MAC itself goes in Pistachio's gitignored `~/docker/.env`
   as `$WAKE_MAC_<UPPER_SNAKE_ALIAS>`, never in the registry. Omit
   `mac_env` only for a node with no MAC (a WSL distro — WoL cannot
   reach it). Use a `tcp` probe on the ssh port (2222 for a mirrored-mode
   distro, per `WSL_SSH_MIRRORED_PORT`); use an `http` probe
   (`url` + `expect_status` + `expect_json`) only when the host exposes a
   health endpoint, as `element-windows` does. Keep the `sleep` spec
   host-appropriate (`systemctl suspend` on Linux, `pmset sleepnow` on
   macOS, `wsl.exe --shutdown` for a distro) and live-test it.
4. **OS-class list** — add the hostname to the right list in
   `dotfiles/zsh/env.zsh` (`HOSTS_LINUX` / `HOSTS_MAC` / `HOSTS_WSL` /
   `HOSTS_WINDOWS`). Only add it to `HOSTS_LLM_PRIMARY` /
   `HOSTS_LLM_BACKUP` if the owner designates it an LLM host; never
   assume tier. The ansible inventory derives its groups from these.
5. **SSH roster** — add a `Host` block to `dotfiles/ssh/config` (WSL
   boxes: `wsl_inbound_ssh()` stages theirs on install — let it, then
   verify). Conventions, no exceptions:
   - list both the capitalised and lowercase forms for capitalised names
     (`Host Pine pine`), in roster order;
   - pin `HostName` to the LAN IP — never DNS;
   - `User <user>`, `IdentityFile ~/.ssh/id_ed25519_mesh`,
     `IdentitiesOnly yes`;
   - add `HostKeyAlias <alias>` whenever the dial address is not the
     host's name (mirrored WSL distro `:2222`, NAT portproxy `:2225`,
     tunnels, dual-boot same-IP boxes); WSL boxes get two blocks, one
     per node, same IP, distinct `HostKeyAlias`.
6. **known_hosts** — register the host key on each fleet box
   (`ssh-keyscan` or the line the install prints). Register under **both**
   the capitalised and lowercase alias. WSL boxes register **two** keys
   — distro and Windows host.
7. **GitHub** — the GIT key (`id_ed25519_<site>_<account>`, never the
   mesh key): `gh ssh-key add <key.pub>` (auth) and
   `gh ssh-key add <key.pub> --type signing` (Verified commits).
   `app_ssh()` does this every pass on known hosts via `gh_register_key()`;
   extra accounts are registered as that account (web UI or `gh auth
   login` as it), commit email = the GitHub no-reply address.

## Converge

Run the install on the new node — `bash ~/.scripts/setup/fresh_install.sh
--profile dotfiles --yes` (or the owner's `dotfilesup` converge path) —
then verify: `ssh <alias>` from another fleet box, `q()` lists it,
`GET $WAKE_API_URL/status/<alias>` probes ok, and `opencode machine list`
shows the worker once paired. Commit locally; do not push until the
owner says so (a push triggers fleet convergence).

Report which steps were added, which were already present, and any
step left for the owner (e.g. a first-run scheduled-task check).
