# Windows node provisioning — the ansible.windows lane

Deep reference for `roles/windows` (+ `roles/deprovision_windows`). Rules
live in AGENTS.md + `docs/ansible-fleet.md`; this file carries the Windows
mechanics, the owner-present checklist, and the deprovision checklist.

## Scope + topology

The lane converges **Windows nodes** — the `HOSTS_WINDOWS` roster group
(env.zsh; fleet.py maps `HOSTS_<X>` lists to groups, no parallel list).
One physical box carries **three OS identities** (owner 2026-20):

| Identity | Dial | Roster | Lane |
|---|---|---|---|
| Windows node | `:22` (`Element-Windows element-windows` ssh block) | HOSTS_WINDOWS + HOSTS_LLM_PRIMARY | roles/windows |
| WSL distro | `:2222` (`element` ssh block, mirrored mode) | HOSTS_WSL | distro-side lanes + family_wsl |
| Bazzite install | `:22` (same IP, own HostKeyAlias; dormant) | HOSTS_LINUX | family_bazzite |

Dual-boot selection is a physical/BIOS action — out of lane scope.
**Deprovision scopes per OS identity, never per hardware**: removing one
identity's fleet artifacts must not touch the others (separate filesystems;
shared-data partitions + dual-boot config are owner-managed).

**LLM gate**: the only Windows node today IS the always-on LLM host
(Element-Windows — Basalt box; below the RAM floor it is never allocated).
`group_vars/llm_primary.yml` fleet_provision=false
excludes it from every lane; the task-level `'llm_primary' not in group_names`
gate on the opencode-machine section is the belt. A **non-always-on**
Windows box (incl. a tier-2 `HOSTS_LLM_BACKUP` box — it runs an LLM AND does
work) joins as a machine target for offload (owner 2026-20 / two-tier model
2026-12-23) and the lane activates
automatically: HOSTS_WINDOWS entry + ssh-config Host block + mesh key +
known_hosts — the standard wiring procedure (AGENTS.md). When the Bazzite
install becomes the LLM host (in lieu of the current Windows-side Basalt
arrangement), the owner moves the HOSTS_LLM_PRIMARY entry — every gate follows
(DRY: gates ride roster groups, never hostnames).

## Connection shape

- **ssh + `ansible_shell_type: powershell`** (group_vars/windows.yml).
  Official since ansible-core 2.18 (pinned 2.20.1); mesh keys already dial
  the node; one transport for the whole fleet; no WinRM listener/port.
  `win_*` modules (ansible.windows) execute via
  `powershell -EncodedCommand` over this transport. Python-based modules do
  NOT run on Windows targets — the lane is win_* + winget CLI only.
- **DefaultShell bootstrap**: stock sshd DefaultShell = cmd; the lane's
  first tasks `reg query`/`reg add` HKLM\SOFTWARE\OpenSSH\DefaultShell ->
  powershell.exe + `meta: reset_connection`. Idempotent.
- **Elevation**: Windows sshd grants admin accounts an **elevated token**
  automatically over ssh (UAC consent UI cannot run over SSH —
  Win32-OpenSSH#84). Non-admin users get a standard token and cannot
  elevate. **No UAC prompt can display unattended** — owner-present
  scenarios only (the checklist below).
- **Network-logon limits**: no credential delegation to network resources,
  DPAPI store locked, interactive-session apps fail. The winget
  user-scope/MSIX fragility (winget-cli #256/#513/#1474/#6334/#6579) is why
  interactive-scope apps ride `fleet_windows_interactive` (owner-present).

## Lane structure (`roles/windows/tasks/`)

| File | Converges |
|---|---|
| main.yml | DefaultShell bootstrap + reset_connection; USERPROFILE fact; imports |
| sshd.yml | OpenSSH.Server feature + service; stock `Match Group administrators` split REMOVED (fleet convention — mirrors wsl_inbound_ssh, backup + buffered rewrite + service restart); mesh keys -> `~/.ssh/authorized_keys` (repo source, append-only) |
| git.yml | mesh + GIT keys (ssh-keygen, creates guards); fleet signing config (user.email/gpg.format/user.signingkey/commit.gpgsign/gpg.ssh.allowedSignersFile — user.name NEVER set, old-path rationale); allowed_signers; GitHub registration (auth + signing, gh on control node, fingerprint guard, `fleet_windows_github_register`) |
| apps.yml | winget table (headless machine-scope: Steam/EA/Ubisoft/Firefox/Ludusavi/Helium; interactive user-scope: Plexamp/Discord/osu/Bitwarden/Apple Music msstore — flag-gated); release-asset apps (Heronite, WizardChat, OpenCode desktop — latest-API/feed discovery, URL-marker idempotency, loud fail on no asset match) |
| smb.yml | cmdkey pre-seed (no_log, vault) + `win_mapped_drive` table (persistent, reboot-stable, drift-safe; letter conflicts error loudly) |
| emudeck.yml | fix.ps1 -Install + check.ps1 report — gated `fleet_windows_emudeck_installed` (owner-present install) |
| opencode-machine.yml | non-LLM gate; legacy chain cleanup; config copies + supervisor payload; npm CLI; service.json (password kept-never-rotated or generated, no_log); **win_scheduled_task "OpenCode Machine"** |

### The replacement map (owner principle 2026-20: better patterns replace)

The legacy Startup `.lnk` -> hidden `.vbs` -> `OpenCodeMachine.exe`
(renamed powershell) supervisor chain existed ONLY to compensate for
Startup-folder fragility, a closable console window (0xC000013A lesson) and
Task Manager visibility. `win_scheduled_task` solves all three natively:
one named task, logon trigger, `-WindowStyle Hidden`. `opencode-machine.ps1`'s
crash-guarded pair-keeping loop (serve + machines worker) STAYS as the task
payload — owner-tested logic, not replaced. The renamed-exe trick is gone by
design: the task is visible in Task Scheduler under its name; the process is
honestly powershell.exe. Tradeoff accepted by the owner's directive.

Also replaced/kept: netsh portproxy (NAT-mode inbound) — no module exists;
mirrored-mode boxes (today's shape) need none. NAT-mode boxes: manual bridge
(old path `wsl_inbound_ssh` or docs/wsl-ssh.md commands). EmuDeck fix/check
ps1 scripts STAY (owner-tested fixes) — the lane orchestrates via the
script's own switches.

## App table (verified 2026-12-20 — full winget-pkgs tree clone)

| App | Channel | ID / pattern | Scope | Headless-safe |
|---|---|---|---|---|
| Steam | winget | `Valve.Steam` | machine | yes |
| EA app | winget | `ElectronicArts.EADesktop` | machine | yes |
| Ubisoft Connect | winget | `Ubisoft.Connect` | machine | yes |
| Firefox | winget | `Mozilla.Firefox` | machine | yes |
| Ludusavi | winget | `mtkennerly.ludusavi` | portable | yes |
| Helium browser | winget | `ImputNet.Helium` | undeclared | yes |
| Plexamp | winget | `Plex.Plexamp` | user | interactive session |
| Discord | winget | `Discord.Discord` | user | interactive session |
| osu! (lazer) | winget | `ppy.osu` (tracks -lazer) | user | interactive session |
| Bitwarden | winget | `Bitwarden.Bitwarden` | user (MSIX) | interactive session |
| Apple Music | winget msstore | `9PFHDD62MXS1 --source msstore` | user | interactive session |
| Heronite | GitHub releases | `Heronite-Portable-x86_64.zip` (releases/latest API) | portable | yes |
| WizardChat | GitLab releases | `WizardChat.*x64.*setup.exe` (releases.atom feed) — **VERIFY asset at first run** | installer (/S) | yes* |
| OpenCode desktop | opencode.ai | update API -> `opencode-desktop-win-x64.zip` | portable | yes |
| EmuDeck | official installer | interactive Easy/Custom — **owner-present** | user | no (checklist) |

Self-distributed apps (Heronite: github.com/RafaelGoulartB/Heronite;
WizardChat: gitlab.com/wizardchat/wizardchat) are NOT on winget-pkgs — the
lane discovers latest releases via their APIs/feeds and fails loudly on an
asset-pattern miss (never guesses). Release-app idempotency = a `.fleet-source`
marker file holding the resolved URL: re-runs only when the version moves.
Portable apps land in `%LOCALAPPDATA%\Programs\<name>` (no elevation).

## Owner-present checklist (first run on a new node)

1. **Wiring**: ssh-config Host block + mesh key + known_hosts + HOSTS_WINDOWS
   entry (standard procedure — AGENTS.md). Commit + push.
2. **App Installer**: winget must be on PATH for the connecting user
   (Microsoft Store). System-context alternative: Microsoft.WinGet.Client
   module (winget CLI is not supported in SYSTEM context — official
   troubleshooting doc).
3. **DefaultShell**: the lane bootstraps it; verify once
   (`reg query HKLM\SOFTWARE\OpenSSH /v DefaultShell` -> powershell.exe).
4. **Interactive apps**: set `fleet_windows_interactive: true` for a
   present session (user-scope/MSIX installs are fragile headless).
5. **EmuDeck**: run the official installer (emudeck.com — interactive),
   then set `fleet_windows_emudeck_installed: true`; the lane applies the
   fixes + runs the verification checker (22 OK / 3 LIMITATION criteria).
   SMB mappings run FIRST (the fix reuses the mapped drive).
6. **SMB credentials**: vault-store `fleet_windows_smb_credentials`
   (server/user/password); the lane pre-seeds cmdkey once (no_log), then
   maps credential-less. Mappings table: `fleet_windows_smb_mappings`
   (host_vars; today: Z: -> \192.168.0.3\myPlex — setup/emudeck/README.md
   is the human narrative).
7. **VERIFY-at-first-run items** (loud-fail by design): WizardChat asset
   name; OpenCode desktop update-API shape; the scheduled-task trigger
   schema ("run only when user is logged on" principal).
8. **Converge**: `setup/converge --tags windows` (or the umbrella
   `provisioning`). Idempotent re-runs: winget list pre-checks, marker
   files, CHANGED/NOCHANGE echoes.

## Deprovision checklist (`--tags deprovision`)

Automated (`roles/deprovision_windows` — entry needs
`ansible_shell_type: powershell`; the target joins the windows group so the
lane tables resolve):

- scheduled task + legacy chain artifacts removed;
- opencode config copies + service.json removed (exactly the lane's list);
  CLI removal gated `fleet_deprovision_packages`;
- winget apps uninstalled (gated `fleet_deprovision_packages`; rc != 0 =
  already gone, not a failure); release-app portable dirs + staging removed;
- SMB mappings removed (letter-only — drift-safe), cmdkey entries deleted;
- emudeck fix reverted (-Uninstall) BEFORE staging removal (ordering);
- git signing config unset + key material/allowed_signers/authorized_keys
  mesh lines removed (gated `fleet_deprovision_keys`);
- sshd_config restored from the lane's `.bak` (if present).

Never automated (owner steps):

- **EmuDeck app uninstall** (the lane never installed it) + WizardChat's
  registry uninstall string — Settings > Apps when repurposing a node;
- **sshd disable / firewall rule removal** — the deprovision connection IS
  ssh :22; the built-in firewall rule is never removed (the lane created
  none); disabling sshd is a repurposing decision, not a decommission step
  (mirrors the unix deprovision: keys gated, service stays);
- shared-data partitions + dual-boot config (owner-managed, out of scope).

## WSL version posture (family_wsl)

- **Report-by-default**: the distro version is compared against
  `fleet_latest_ubuntu` (group_vars/all.yml — single declared constant;
  AGENTS.md convention) — drift prints an "upgrade available" note, never
  acts. Detection needs no config: `ansible_distribution`/
  `ansible_distribution_version` are facts from inside the distro; HOSTS_WSL
  already lists the boxes (DRY).
- **In-place upgrade — opt-in** (`fleet_wsl_upgrade: true` or
  `--tags wsl_upgrade`): noninteractive `do-release-upgrade`. Mid-flight
  failure risk is why it is gated. Command shape verified against
  `--help` in an ubuntu container; a real cross-release upgrade is not
  container-tested (risky-class precedent).
- **Fresh distro + re-provision** (`wsl --install -d Ubuntu-26.04` + lane
  rebuild) is the clean-end-state alternative — $HOME data migration is a
  per-host owner call.

## Verification status (honest)

- **Container-tested**: lane structure/tags/gates, table resolution,
  family-facts windows branch, deprovision role split + add_host
  shell-type/groups passthrough, do-release-upgrade flag shape.
- **Review-only** (no Windows test target exists in the fleet; Windows is
  not containerizable; element-windows is never allocated): win_* module
  behavior, winget execution, scheduled-task schema, SMB mapping runtime,
  ps1 orchestration. First run on a real node follows the checklist above.
