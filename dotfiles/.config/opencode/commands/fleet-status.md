---
description: Role-aware, read-only fleet status: SERVER section (home only meaningful — wake-api /health, machine list, model-host /health) then CLIENT per-alias (wake-api probe, worker online, LLM-tier floor state on cashew/element-windows), plus *-ctr rows separately.
---
Report fleet status. Read-only: no wake, sleep, ssh, restart, or edits.

Arguments arrive via $ARGUMENTS (all optional): a single alias to probe only
that one; otherwise probe every alias. Aliases / URLs / role come from
`~/.config/opencode/fleet.json` when readable (written by
`ensure_fleet_config` in `setup/lib.sh`), else fall back to: env
`WAKE_API_URL`, then `http://192.168.0.2:8086` (Pistachio); aliases from the
keys of `~/docker/stacks/wake-api/registry.json` if readable on this box,
else the hardcoded list in `dotfiles/.config/opencode/plugins/fleet.js`
(`element-windows`, `cashew`, `Pine`, `element`). Role defaults to `home`
when there is no `fleet.json` (the fleet.js default).

## 1. SERVER section

Print a `SERVER` heading, then:

- **Role**: `role=<home|client>` from `fleet.json`. If `client`, note the
  home is Pistachio and the model-host checks below belong to the home —
  still run them (they are the home's health), labelled as such.
- **wake-api health**: `GET $WAKE_API_URL/health` (short timeout, e.g.
  `curl -sS -m 5`). 200 with `status: "ok"` → `wake-api: ok`; anything else
  → `wake-api: down/unreachable` (once, not per alias).
- **machine list**: if `opencode` is on PATH, run `opencode machine list`
  (plain, no flags) once here and reuse it for §2/§3. Report the row count
  and the online rows. If missing, erroring, or needing a server/password
  this box does not have, report that verbatim — do not invent worker state.
- **Model hosts** (URLs from the attrib section of `fleet.js`):
  `GET http://192.168.0.222:16394/health` (`element-win-strata` / Basalt)
  and `GET http://192.168.0.166:8081/health` (`cashew-strata` / Strata),
  short timeout. Report `ok` / `down` per host with the key fields the
  endpoint exposes (Basalt: loaded/loading, queue waiting/refused; Strata:
  status/loaded/model) when present.

## 2. CLIENT section — per alias

For each alias (or only the argument, case-sensitive against the alias
list), `GET $WAKE_API_URL/status/<alias>` (URL-encoded, `curl -sS -m 5`).
Map exactly as fleet.js does:

- HTTP 200 and `probe.ok` is `true` → `online` (awake)
- HTTP 200 and `probe.ok` is `false` → `asleep`
- non-200, bad JSON, or fetch error → `down`

Print one line per alias, in alias order:

```
<alias>=online|asleep|down  worker=<online|offline|unknown|n/a>  llm=<primary|backup|-> 
```

`worker` comes from the §1 `machine list`: first column matched
case-insensitively; `unknown` when `machine list` did not run.

**LLM hosts are marked, not flagged.** Read `HOSTS_LLM_PRIMARY` /
`HOSTS_LLM_BACKUP` from `dotfiles/zsh/env.zsh` (if readable; else treat
`element-windows`/`cashew` as primary, `element` as primary-LLM-shared
hardware — see below). Append `llm=primary` (or `llm=backup`) to that
host's line so the *why* is visible. A primary LLM host with **no worker
row** in `machine list` shows `worker=n/a (llm-primary)` — expected: its
RAM/VRAM stay with the engine, it is not a machine (Element-Windows
Windows node + WSL distro share one box; cashew is the exception that
runs both engine and worker). Only flag **awake but worker-offline** when
the probe is `online` and a worker is *expected* (non-LLM host, or an
LLM host with a worker row that is not online) — flag each on its own line:

```
⚠ <alias>: awake (wake probe ok) but worker-offline — not in `opencode machine list`
```

**LLM-tier floor state** (only when this box is `cashew` or
`element-windows`): read `~/.local/state/fleet/llm-tier-state.json` once
and, on the local host's own alias line, append
`free_mb=<n> floor_mb=<n> below_floor=<true|false> in_use=<true|false>
tier=<tier> handoff=<targets|none> (generated_at=<ts>)`. If the file is
missing or malformed, say `llm-tier: no state file`. On other hosts, and
for other aliases, no floor state applies — do not fetch it over ssh.

## 3. Container workers (*-ctr)

List `*-ctr` rows from the §1 `machine list` separately (name + online
state as shown), noting the parent host (strip the `-ctr` suffix). Ctrs
appear only here — not in the wake-api roster, not in `fleet.json`
aliases, and a `*-ctr` row is not proof the parent host worker is up. If
there are no `*-ctr` rows, say `no *-ctr workers in machine list`.

## 4. Output

Print the SERVER section, then the CLIENT per-alias lines, then the
`*-ctr` rows, then the ⚠ flags (or `no awake-but-worker-offline hosts`
when the cross-check ran and found none). Suggest `wake <alias>` only for
hosts that are `asleep`; do not run it.
