---
name: strata-linux-deploy
description: >-
  Use when deploying or repairing a Strata model host on a Linux/Bazzite fleet
  box (engine select, unit render, stable API key, AppImage/Gear Lever,
  credential seeding, first-launch measurement). Triggers: "add a Strata
  host", "strata on linux", "model host deploy", "why is strata keyless /
  flapping / port-clashing", seeding cashew-strata or a new Strata provider.
metadata:
  provenance: fleet-learning
  captured: 2026-12-23
---

# Strata model host on Linux — golden path

Deploying a Strata inference host (the fleet's non-Blackwell engine; Blackwell
/ RTX 5xxx → Basalt, everything else → Strata, no GPU → none — derived at
runtime by `setup/gpu/select-engine.sh`). Verified end-to-end on cashew
(2026-12-23): RTX 3080 Ti 12GB, Bazzite, qwen4-35b-a3b Balanced @256K.

Single source for per-host GPU policy: `fleet_gpu_profiles` in
`ansible/group_vars/all.yml` (engine, gpu name/vram, power active/idle W,
clock lock/restore, preset, model dict, `port`). Everything below derives
from it — never hand-edit host state that the ansible lane owns.

## Pre-flight (on the target box)

```sh
free -m | awk '/^Mem:/ {print $4}'        # raw free vs the 8192 MB floor
nvidia-smi --query-gpu=name,memory.total,compute_cap,driver_version --format=csv,noheader
command -v strata                          # already installed?
flatpak list --app | grep -i gear          # Gear Lever (AppImage updates)
df -h ~ | tail -1                          # model packs are 10s of GB
```

Trust nvidia-smi's literal name string over repo notes (cashew reports
"RTX 3080 Ti" — the Ti is real; the vars dict was corrected to match).
Driver ≥ 580 → the cuda13 engine feed. If the box idle-sleeps fast (WSL-
adjacent or aggressive timers), get a sleep inhibitor up BEFORE multi-GB
downloads — and run `systemd-inhibit` in the FOREGROUND (a backgrounded
`& disown` job cannot answer the polkit password prompt). Strata's
downloader resumes, so sleep is survivable but costs wake/reconnect cycles.

## File transfer when the repo work is uncommitted

The target's `~/.scripts` checkout may lag uncommitted work. Stage the
deploy files (install scripts, units, rendered conf) into a tarball, copy
via the machines route (`machine.copy`), extract on the target. Render
`gpu-policy.conf` from `fleet_gpu_profiles` with the ansible template
(`ansible/roles/llm_engine/templates/gpu-policy.conf.j2`) — no ansible
needed: `uv run --with pyyaml --with jinja2` + a few lines of python is
enough. Place it at `~/.config/fleet/gpu-policy.conf` on the target.

## Install

`setup/gpu/strata-install.sh` is the entry: Terminal engine (project
install.sh, checksum + signature verified), the family engine pack
(separate download, sig + test-start), the model pack (resumable), the
AppImage + Gear Lever integration, the key-once step, unit render, and
preset save. Run it with output teed to a log; watch for the preset-save
launch (it downloads the model pack, then fails on a port clash if one
exists — see below — the preset still saves).

## The unit (four verified corrections)

1. **Flag is `--api-key-env`, NOT `--key-env`.** Strata rejects the latter
   ("not a strata launch option") and the unit flap-loops on
   `status=2/INVALIDARGUMENT`.
2. **`Type=oneshot` + `RemainAfterExit=yes` + `ExecStop`.**
   `strata launch --no-tui` daemonizes by design ("serve, print the address
   and return") — it exits 0 while the server lives on. A `Type=simple`
   unit with `Restart=` sees every start as a crash and storm-restarts.
   `ExecStop` runs `strata launch --stop --preset <preset>`.
3. **Port may need pinning.** Strata default is 8080; `--access lan` binds
   `0.0.0.0:8080` and collides with anything on that port (cashew: Steam's
   steamwebhelper on `127.0.0.1:8080` → EADDRINUSE). Per-host `port` in
   the profile → `FLEET_GPU_PORT` in the conf → `--port N` on the launch
   command; empty → omit (Strata default).
4. **Key supply is REQUIRED:** `EnvironmentFile=%h/.config/fleet/strata_api_key.env`
   + `--api-key-env STRATA_API_KEY`. The unit must never start keyless —
   see the veto below.

Working ExecStart shape:
`strata launch --preset <preset> --access lan --api-key-env STRATA_API_KEY --port <port> --no-tui`

## Stable key — the owner veto

Strata generates a RANDOM API key on EVERY start when none is set
(`check_access`). The owner vetoed that path: the key is generated ONCE by
the install (`~/.config/fleet/strata_api_key.env`, `STRATA_API_KEY=<64-hex>`,
mode 600, never overwritten) and supplied at every start. Never put the key
in the shared dotfiles config or the Strata preset (config is non-secret by
design; presets would store the key in Strata's private preset file).

Prove the invariant after deploy: `systemctl --user restart strata-launch`
→ same key prefix served, keyed 200 / unkeyed 401.

## API verification (both sides)

- On-box: keyed `/v1/models` → 200 with the expected model id + `loaded`;
  unkeyed → 401; `/health` open (Basalt pattern: health is public, payload
  is not).
- Cross-box (from the orchestrator host): unkeyed → 401, `/health` → the
  loaded-model JSON. A 200 on `/health` from off-box is correct, not a leak.

## Credential seeding (client side, per host)

`opencode auth import` wants the **export array shape** —
`opencode auth export` emits a JSON array of
`{id, integrationID, label, active, value:{type:"key", key}}`. A bare
`{provider: {type, key}}` object errors "Expected array". Set
`integrationID` to the provider id (e.g. `cashew-strata`), `value.type` to
`"key"`. Transfer the key file out-of-band (machines route), build the
array in a mode-600 temp file, import, shred the temp file.

Verify with `opencode auth list` + a REAL run
(`opencode run --model <provider>/<model> "Reply with OK."`) — never curl
alone (the 2026-12-11 incident: curl validates the key, not the
integration). Seed the orchestrator host first, then every dispatching host.
The provider `baseURL` in BOTH configs (repo shared + live server) must
carry the actual port; the server hot-reloads config changes.

## AppImage updates (Bazzite)

Gear Lever 4.6.2 CLI: `--set-update-source <appimage-path> --manager
GithubUpdater repo=<user>/<repo> repo_filename='<glob>'
allow_prereleases=false`. `--manager` takes the CLASS name (`GithubUpdater`,
not the `Github` label — otherwise "Invalid model name"), and ALL THREE
config keys are required (missing any → "Missing or invalid update
configuration"). Tauri AppImages carry no embedded zsync string, hence the
release-pattern source. Verify: `--list-installed` shows `[GithubUpdater]`.

## First-launch measurement (Balanced vs Compact)

The fit rule recommends Compact on small VRAM, but the owner decision for
cashew was: run **Balanced**, measure on first launch, flip to Compact (one
vars value) if slow. Read the engine log
(`~/.local/state/strata/launch/<preset>.engine.log`):

- `prompt N tokens ... (X tok/s), M generated in T ms (Y tok/s)` — the
  decode line. Ignore tiny-M samples (checkpoint overhead dominates; a
  14-token sample read 36 tok/s where a 400-token bench read 100 tok/s).
- Draft acceptance (`drafts accepted A of B`) — dflash2 working ≈ high 90s
  on predictable output.
- Expert placement: `CpuMoeMissPool ... pcie_frac` + `decode expert cache
  hit rate` — a 25.8GB pack on 12GB VRAM keeps experts CPU-resident by
  design; moderate PCIe read fraction is expected, not a fault.
- Prefill path: `W8A8 INT8 Tensor Core path active`.

Benchmark with a ~400-token generation via curl (keyed), then read the
decode line. cashew result: 100.2 tok/s decode, 849.8 tok/s prefill @26K,
90.4% draft acceptance → Balanced kept.

## RAM floor interaction

A resident model with CPU expert pool drops raw free below the 8192 MB
floor on a 64GB box (cashew: 7859 MB free / 24567 available). That is the
model-only state by design — the floor metric is RAW free (`free -m` field
4, HEAL-20261217-v4n); `write-llm-tier-state.sh` reports `in_use` so the
handoff plugin routes work elsewhere while the engine owns the RAM.

## Named failure patterns (this deploy hit all of them)

- `--key-env` flag fiction → unit flap-loop, `status=2/INVALIDARGUMENT`.
- `Type=simple` around a daemonizing launcher → restart storm.
- Port collision with a loopback binder (Steam) → EADDRINUSE at preset save.
- Gear Lever `--manager Github` (label) / missing config keys → traceback.
- `auth import` object shape → "Expected array".
- Keyless-on-LAN (the regenerate-per-start default) → owner veto.
- Backgrounded `systemd-inhibit` → polkit prompt unreachable, no inhibit.

## Verification evidence (cashew, 2026-12-23)

Terminal 0.1.92 + engine 0.1.89 cuda13 + 25.8GB pack; unit active/enabled,
listening 0.0.0.0:8081; stable key proven across restart; keyed 200 /
unkeyed 401 on-box AND cross-box; Pistachio credential stored + real run
OK; AppImage 0.2.40 + GithubUpdater source; strata-update + gearlever
update timers live; VRAM 10856/12288 MiB resident.