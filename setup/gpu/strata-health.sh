#!/usr/bin/env bash
# strata-health.sh — watchdog for the detached Strata daemon (cashew pattern).
#
# WHY: strata-launch.service is Type=oneshot + RemainAfterExit because
# `strata launch --no-tui` daemonizes and returns 0 while the server lives
# on. systemd therefore reports the unit "active (exited)" forever and
# cannot notice when the engine daemon itself dies. Live 2026-12-23 ->
# 2026-12-28: engine last served 2026-12-24 00:46, then went quiet; the
# unit still said active/exited (since Dec 23 11:51) and a wake brought
# the host up with no :8081 listener. This script closes that gap: poll
# the loopback /health, restart the launch unit only when it is not
# loaded. Run by strata-health.timer (60 s tick).
#
# Port: FLEET_GPU_PORT from ~/.config/fleet/gpu-policy.conf (rendered by
# the llm_engine lane from fleet_gpu_profiles — single source; cashew
# 8081, Steam owns 8080), STRATA_HEALTH_PORT env override, else 8081.
# No-op (exit 0) on non-Strata hosts: no user systemd, no strata-launch
# unit, or unit not enabled. Fail-open on curl absence (nothing to check).
set -u
CONF="${FLEET_GPU_CONF:-$HOME/.config/fleet/gpu-policy.conf}"
PORT="${STRATA_HEALTH_PORT:-}"
if [ -z "$PORT" ] && [ -f "$CONF" ]; then
    # shellcheck disable=SC1090
    . "$CONF"
    PORT="${FLEET_GPU_PORT:-}"
fi
PORT="${PORT:-8081}"
log() { printf '[strata-health] %s\n' "$*" >&2; }
command -v systemctl >/dev/null 2>&1 || exit 0
systemctl --user show-environment >/dev/null 2>&1 || exit 0
systemctl --user is-enabled --quiet strata-launch.service 2>/dev/null || exit 0
command -v curl >/dev/null 2>&1 || exit 0
body="$(curl -fsS -m 5 "http://127.0.0.1:$PORT/health" 2>/dev/null)" || body=""
if printf '%s' "$body" | grep -Eq '"loaded"[[:space:]]*:[[:space:]]*true'; then
    exit 0
fi
log "strata not loaded on :$PORT — restarting strata-launch.service"
systemctl --user restart strata-launch.service
