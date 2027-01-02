# TODO

## `q` / `wake` alias case — Pine wakes only as `Pine`

Status: open (verified 2027-01-01)

`q()` lowercases the pick before waking (`wake "${(L)target}"` in
`dotfiles/zsh/config.zsh`), and `wake pine` / `wake-api /status/pine` fail the
same way, because the wake-api registry key is capital `Pine` and
`handle_wake` / `handle_sleep` / `handle_status` in
`~/docker/stacks/wake-api/server.py` do an exact dict lookup.
Live: `POST /wake/pine` -> `{"error": "unknown alias 'pine'"}`; `POST /wake/Pine`
-> `{"status": "already-up"}`. So `q` picks Pine, the probe fails, the wake
404s, and it dials an asleep Pine anyway.

Fix: make the wake-api alias lookup case-insensitive (canonicalize to the
registry key on lookup — single source, covers `wake`, `q()`, `sleepy`,
fleet.js `wakeViaApi` / `/status` probes), and/or drop the lowercasing in
`q()` so the canonical (first) Host spelling is passed through. Prefer the
server-side fix; keep `q()` passing the canonical alias. Verify: `wake pine`
and `wake Pine` both return the same status, `q` wakes an asleep Pine, and
unknown aliases still 404 with `known_aliases`.

## Windows PowerShell `q` fleet SSH helper

Status: done (2096963, 2027-01-01)

Add a PowerShell `q` helper for the Windows node and deploy/update it through the existing Windows provisioning path (Ansible and/or WSL-driven fresh-install convergence). Derive destinations from the Windows SSH config rather than adding a parallel fleet roster. Match the useful behavior of the existing zsh `q()`: list/select other fleet hosts, exclude the current host, wake the selection through the fleet wake app when needed, then SSH using the existing aliases/config semantics. Add fresh-install and idempotency verification.

Optional: include a Windows Terminal Zellij config only if Ctrl-key support is confirmed straightforward; otherwise keep Zellij out of scope.
