#!/usr/bin/env bash
# gearlever-update-check.sh — daily AppImage update CHECK for the Gearlevel
# timer (owner 2026-12-23 deploy shape: Terminal + AppImage/Gearlevel BOTH).
#
# Fetches the pending-update report (`--fetch-updates --json`, falling back
# to `--list-updates`) into ~/.local/state/fleet/gearlever-updates.json for
# the operator/orchestrator to read. CHECK ONLY — applying an AppImage
# upgrade stays a manual Gear Lever action (the project's own docs: upgrades
# "will still need to be applied manually"; the release-pattern source is
# set by strata-install.sh --set-update-source because Tauri AppImages carry
# no embedded zsync string — L1 verified).
#
# Clean no-op where Gear Lever is absent (off-Bazzite).
# Unit: setup/systemd/user/fleet-gearlever-update.{service,timer}.
set -u

GEARLEVER_APP="it.mijorus.gearlever"
OUT_DIR="${FLEET_GEARLEVER_STATE_DIR:-$HOME/.local/state/fleet}"
OUT="$OUT_DIR/gearlever-updates.json"

log() { printf '[gearlever-update-check] %s\n' "$*" >&2; }

command -v flatpak >/dev/null 2>&1 || { log "no flatpak — no-op (off-Bazzite)"; exit 0; }
flatpak info "$GEARLEVER_APP" >/dev/null 2>&1 || { log "Gear Lever not installed — no-op"; exit 0; }

mkdir -p "$OUT_DIR"
tmp="$(mktemp "$OUT_DIR/.gearlever-updates.XXXXXX")" || { log "mktemp failed"; exit 1; }

if flatpak run "$GEARLEVER_APP" --fetch-updates --json > "$tmp" 2>/dev/null; then
    :
elif flatpak run "$GEARLEVER_APP" --list-updates > "$tmp" 2>/dev/null; then
    :
else
    log "gearlever update check failed — previous report kept"
    rm -f "$tmp"
    exit 1
fi

mv "$tmp" "$OUT"
log "update report written: $OUT"
exit 0