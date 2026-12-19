# Host change log — enabled state + uninstall paths

Append-only record of host STATE changes made by agent sessions (not repo
content — git commits are the record for those; see the bottom). Purpose:
any agent can be asked to reverse a change — each entry carries the exact
uninstall command. Nothing here is secret; it is operational state.

Convention: one entry per host-state change; uninstall assumes the same
access the change needed (Pistachio: root wrapper `(root) NOPASSWD:
/tmp/opencode/root/*` — stage a script, `sudo -n /tmp/opencode/root/<s>.sh`,
remove after).

## Pistachio (home server — never sleeps; owner note 2026-12-19)

### 2026-12-19 — docker group for margey (TS-5 unblock)
- Change: `usermod -aG docker margey` (via root wrapper).
- Why: container-worker provisioning needs docker.sock access (TS-5).
- Uninstall: `sudo gpasswd -d margey docker` (sessions keep the group
  until restart). Note: the systemd user manager's groups are stale until
  re-login — worker units are sg-wrapped (d8233cc) so they work regardless.

### 2026-12-19 — wake-api private key seeded into the container
- Change: `/data/id_ed25519_wakeapi` inside the `wake-on-lan` container
  (`docker exec -i -u 0`, chown 10001:10001, chmod 600), from
  `~/.ssh/id_ed25519_wakeapi`; fingerprint verified against host + mesh.
- Why: the sleepy endpoint ssh-execs suspend commands; the container
  needs the key (server.py reads it per-request — no restart needed).
- Uninstall: `sudo docker exec wake-on-lan rm /data/id_ed25519_wakeapi`.
  (The host key itself stays — it is in the fleet mesh with a
  `restrict,from=` pin; mesh removal is a separate deliberate act.)

### 2026-12-19 — ufw rule: docker bridge -> home server :4096 (TS-5)
- Change: `ufw allow from 172.17.0.0/24 to any port 4096 proto tcp
  comment 'oc-worker container bridge -> home server (TS-5)'` (rule 26).
- Why: the worker container on the default bridge dials the home server
  on THIS host; ufw INPUT policy DROP had 4096 allowed only from LAN +
  172.23.0.0/24 (rules 24/25) — container->host is local delivery (INPUT,
  source 172.17.0.x) with no rule -> DROP. HEAL-20261219-w9p.
- Uninstall: `sudo ufw status numbered | grep 172.17` then
  `sudo ufw delete <num>`.

### 2026-12-19 — pistachio-ctr container worker (TS-5)
- Change: seed `~/.config/opencode/seeds/pistachio-ctr` (32B, 600);
  docker image `oc-worker-base:latest`; systemd user unit
  `~/.config/systemd/user/oc-worker-pistachio-ctr.service` (enabled +
  started); paired (`machine add` + `pair.mjs`).
- Why: TS-5 — container worker on the home host (job isolation; RAM
  shared with the host, no relief).
- Uninstall:
  ```sh
  systemctl --user disable --now oc-worker-pistachio-ctr
  rm ~/.config/systemd/user/oc-worker-pistachio-ctr.service
  systemctl --user daemon-reload
  rm ~/.config/opencode/seeds/pistachio-ctr
  docker rmi oc-worker-base:latest   # ASK first — other workers may use it
  # home side: opencode machine remove pistachio-ctr
  ```

## Pine (container worker pine-ctr)

### 2026-12-19 — pine-ctr launchd unit (TS-3/TS-4, earlier in batch)
- Change: `~/Library/LaunchAgents/com.margeyshah.opencode-machine-worker-pine-ctr.plist`
  (bootstrapped); seed `~/.config/opencode/seeds/pine-ctr`; kit staged in
  `/tmp/oc-worker-build/`.
- Why: TS-3 backstop wiring + TS-4 dogfood (provision.sh installed its own unit).
- Uninstall:
  ```sh
  launchctl bootout gui/$(id -u)/com.margeyshah.opencode-machine-worker-pine-ctr
  rm ~/Library/LaunchAgents/com.margeyshah.opencode-machine-worker-pine-ctr.plist
  rm ~/.config/opencode/seeds/pine-ctr
  rm -rf /tmp/oc-worker-build
  ```
  (The container is `--rm` and self-removes; the backstop already fired
  once in prod — idle 23min -> exit 0 -> unit ends, no restart.)

## cashew

No agent-made state changes. PENDING owner items (sheet at
`.scratch/owner-prereqs-20261219.md` while the batch lives there): sleepy
sudoers (`NOPASSWD: /usr/bin/systemctl suspend`) + linger. The machine was
WOKE 2026-12-19 for the TS-6 validation window — power state only; it
idle-suspends on its own ~15-min policy, and once the owner's sudoers line
lands, `sleepy cashew` works end-to-end.

## element-windows

TS-11 npm cache cleanup (712MB reclaimed) — caches regenerate on demand;
no uninstall path needed. No config/state changes. (LLM host — never
allocated work; TS-12 stay-awake guard is repo-managed, verified in prod.)

## Repo commits (record = git; reversal = `git revert <sha>`)

dotfiles main, 2026-12-19 batch: `64c3666` WIP skills + backstop kit ·
`c4b5a76` .scratch access · `8d496a5` wake.md audit · `e7930d1` pine
backstop · `864abd6` provision.sh + lib.sh · `3d000c4` per-project images ·
`fdd8040` deploy-key design · `db74cbf` podman tag normalization ·
`d8233cc` Linux unit delay guard + sg wrapper. docker main: `5da69c9`
sibling WIP finish.