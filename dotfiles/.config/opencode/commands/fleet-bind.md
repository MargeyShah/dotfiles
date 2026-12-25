---
description: Bind a peer to the machines home, kind-aware: `machine` (host worker via plugin) or `ctr` (container worker via provision.sh + pair.mjs). Ask kind first, infer *-ctr → ctr / bare hostname → machine. Idempotent — read-only check first, never silently overwrites a different home.
---
Bind a peer to the machines home. Read-only check first, then act.

Arguments arrive via $ARGUMENTS: `name` plus an optional kind (`machine` |
`ctr`) and, as given, the home URL if it is not the fleet default.

## 0. Kind first

Ask for the kind before minting anything, unless it is inferable:

| Signal | Kind |
|---|---|
| Name ends in `-ctr` (e.g. `cashew-ctr`) | `ctr` — container worker |
| Bare hostname (e.g. `cashew`, `Pine`) | `machine` — host worker via plugin |
| `OC_CONTAINER_WORKER` intent / container runtime on the parent | `ctr` |
| Anything ambiguous | Ask — never guess |

State the inferred kind in one line, then follow that kind's section.

## Kind: machine (host worker via plugin)

### 1. Read-only check first

On the peer:

```sh
cat ~/.config/opencode/machines.json 2>/dev/null || echo "no machines.json"
python3 -c 'import json,os; print(json.load(open(os.path.expanduser("~/.config/opencode/fleet.json"))).get("role"))' 2>/dev/null || echo "no fleet.json"
opencode machine list 2>/dev/null || echo "opencode machine list unavailable"
```

- If `machines.json` exists, show its `url` and `home` (the home link key —
  print it truncated, it is a secret) plus the `opencode machine list` row
  for this alias. If it is already bound to the same home, say so and ask
  before re-binding; do not mint a new join string unless the owner confirms.
- If it is bound to a **different** home, stop: refuse to silently overwrite
  it. Show both homes and ask which wins.
- If there is no `machines.json`, proceed to mint.

### 2. Mint the join string (on the home, Pistachio)

One-time string — capture it, do not commit it or leave it in a log:

```sh
PW=$(grep -oP '(?<=^OPENCODE_SERVER_PASSWORD=).*' ~/.config/opencode/serve.env)
OPENCODE_SERVER_PASSWORD=$PW ~/.opencode/bin/opencode --server http://127.0.0.1:4096 \
  machine add <alias> --replace --url http://192.168.0.2:4096   # -> ocjoin_…
```

Use `--replace` only when re-binding; a fresh alias needs no flag. If the
password grep finds nothing, stop and say so — do not invent one.

### 3. Bind the peer

On the peer, redeem the join string first (headless: `pair.mjs` per
`docs/opencode-machines.md` §2; desktop app otherwise), then write the
worker config exactly as `configure_opencode_worker` in `setup/lib.sh` does
— `url`/`home` from that file's `OPENCODE_HOME_URL` / `OPENCODE_HOME_KEY`
constants, the single source:

```sh
mkdir -p ~/.config/opencode
printf '{"url":"%s","home":"%s"}\n' "$OPENCODE_HOME_URL" "$OPENCODE_HOME_KEY" \
  > ~/.config/opencode/machines.json
chmod 600 ~/.config/opencode/machines.json
```

Then set `fleet.json` `role=client`, **preserving every other field**
(`home_url`, `wake_api_url`, `aliases`, `features`) — merge, do not rewrite
from scratch; if no `fleet.json` exists, create one with `role: "client"`
and `home_url` set to the same URL, other fields left to the next
`ensure_fleet_config` converge:

```sh
python3 - <<'PY'
import json, os
p = os.path.expanduser("~/.config/opencode/fleet.json")
cfg = {}
try:
    cfg = json.load(open(p))
except Exception:
    pass
cfg["role"] = "client"
with open(p, "w") as f:
    json.dump(cfg, f, indent=2); f.write("\n")
os.chmod(p, 0o600)
PY
```

### 4. Verify

Restart the peer's `opencode serve` so the worker plugin picks up
`machines.json` (`systemctl --user restart opencode-serve.service` on
Linux; the next serve start otherwise), then confirm:

```sh
opencode machine list   # on the home: <alias> online
```

Report: whether it was already bound, the home shown, whether a new join
string was minted, and the final `machine list` row. Re-running this command
on a bound peer must change nothing without confirmation.

## Kind: ctr (container worker)

The worker runs in a container on a **parent host** that is itself already
bound as a machine (provision.sh reads the parent's `machines.json` for the
home `url`/`home`; pass `--home-url`/`--home-key` only if it has none).
Container workers appear only in `opencode machine list` — never in the
wake-api roster. Do **not** add `*-ctr` entries to `fleet.json` `aliases`
(host-only roster; ctrs ride the parent's link).

### 1. Idempotency first — on the parent host

```sh
setup/opencode/container-worker/provision.sh --name <worker> --check
opencode machine list 2>/dev/null || true   # on the home
```

`--check` reports seed / image / unit state and changes nothing (exit 0 =
READY). If it is READY and `machine list` already shows the worker online,
show the row and stop — already paired. If unsure, run `--dry-run` before
provisioning (prints actions, executes nothing).

### 2. Provision (parent host, idempotent)

```sh
setup/opencode/container-worker/provision.sh --name <worker>
```

Seed → image (build-once) → unit, each a no-op when present. Runtime is
auto-detected (`container` | `podman` | `docker`) — pass `--runtime <r>`
only if auto-detection picks wrong. Default seed:
`~/.config/opencode/seeds/<name>` (raw 32 bytes, dir 700 / file 600).
Re-running is safe.

### 3. Pair — back-to-back with provisioning

The join string is single-use / short-TTL, so mint and redeem immediately:

```sh
# on the home (Pistachio), same password line as the machine kind:
OPENCODE_SERVER_PASSWORD=$PW ~/.opencode/bin/opencode --server http://127.0.0.1:4096 \
  machine add <worker> --replace --url http://192.168.0.2:4096   # -> ocjoin_…

# on the parent host (seed must already exist — provision.sh made it):
node setup/opencode/container-worker/pair.mjs <join-string|@file|-> ~/.config/opencode/seeds/<name> [ws-url]
```

`pair.mjs` reads the existing seed (it does not generate one) and prints
`WELCOME <name>` on success; use `-` (stdin) to keep the join string out of
shell history. Pass `[ws-url]` only if the join's reach URLs are unusable.

### 4. Verify

```sh
opencode machine list   # on the home: <worker> online
```

Report the kind, the `--check` result, whether provisioning or pairing ran,
and the final `machine list` row. Re-running on a paired ctr must change
nothing (show the row and stop).
