#!/usr/bin/env bash
# strata-install.sh — STRATA engine install for non-Blackwell LLM hosts
# (owner 2026-12-23 engine-selection rule: Blackwell/RTX 5xxx -> basalt,
# otherwise -> strata; see setup/gpu/select-engine.sh). Deploy shape = BOTH
# (owner decision 2026-12-23):
#
#   1. TERMINAL (the supported headless server path) — install.sh from the
#      project's latest release (-> ~/.local/share/strata; verify the exact
#      layout on-box at L4 deploy), the launch unit wrapping
#      `strata launch --preset <preset> --no-tui`, and the DAILY update
#      timer `strata update --yes --stop-model --start-again --output json`
#      (Ed25519-signed feed, monotonic sequence, exit codes 0/2/5/6/7/8/130;
#      models/presets are NEVER touched by updates).
#
#   2. APPIMAGE + GEARLEVEL (the desktop shell — Bazzite only): Gear Lever
#      ships with Bazzite; the AppImage is integrated + tracks releases via
#      `--set-update-source <appimage> --manager GithubUpdater
#      repo=<user>/<repo> repo_filename=<glob> allow_prereleases=false`
#      (Gear Lever 4.6.2 CLI — verified against its Cli.py + GithubUpdater.py
#      source in the flatpak and proven on-box 2026-12-23; Tauri AppImages
#      carry NO embedded zsync string, so the release-pattern source must be
#      set explicitly — L1 verified). Degrades to no-op where
#      flatpak/gearlever are absent (off-Bazzite).
#
# Idempotent at every step; re-runs only do what is missing. Called by:
#   * the ansible llm_engine lane (engine == strata), and
#   * the Bazzite fresh-install path (lib.sh install_llm_engine -> bazzite_core).
# Config: ~/.config/fleet/gpu-policy.conf (FLEET_GPU_CONF override) for the
# preset id — absent conf: the Terminal engine still installs, the preset
# render + launch unit are SKIPPED with a warning (the conf is rendered from
# fleet_gpu_profiles by the ansible lane; the old path has no YAML reader).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UNIT_SRC_DIR="$SCRIPT_DIR/../systemd/user"
CONF="${FLEET_GPU_CONF:-$HOME/.config/fleet/gpu-policy.conf}"
STRATA_INSTALL_URL="https://github.com/Niko1221/Strata/releases/latest/download/install.sh"
STRATA_APPIMAGE_REPO="Niko1221/Strata"
STRATA_APPIMAGE_PATTERN='Strata-[0-9.]+-linux-x86_64\.AppImage$'
STRATA_APPIMAGE_GEARLEVER_GLOB='Strata-*-x86_64.AppImage'
GEARLEVER_APP="it.mijorus.gearlever"

log() { printf '[strata-install] %s\n' "$*"; }
warn() { printf '[strata-install] WARN: %s\n' "$*" >&2; }

load_conf() {
    [ -f "$CONF" ] || return 1
    # shellcheck disable=SC1090
    . "$CONF"
    return 0
}

strata_bin() {
    if command -v strata >/dev/null 2>&1; then command -v strata; return 0; fi
    for candidate in "$HOME/.local/bin/strata" "$HOME/.local/share/strata/strata"; do
        [ -x "$candidate" ] && { printf '%s' "$candidate"; return 0; }
    done
    return 1
}

# ---- 1. Terminal engine -----------------------------------------------------
install_terminal() {
    local bin tmp
    if bin="$(strata_bin)"; then
        log "strata already installed ($bin) — terminal step done"
        return 0
    fi
    log "installing strata (terminal) via the project install.sh"
    tmp="$(mktemp)" || { warn "mktemp failed"; return 1; }
    if ! curl -fsSL --connect-timeout 15 --max-time 120 "$STRATA_INSTALL_URL" -o "$tmp"; then
        warn "install.sh download failed ($STRATA_INSTALL_URL) — terminal engine NOT installed"
        rm -f "$tmp"
        return 1
    fi
    # install.sh decides the layout (plan: ~/.local/share/strata — verify
    # on-box at L4; strata_bin() probes the likely landing spots).
    if ! sh "$tmp"; then
        warn "strata install.sh failed — see output above"
        rm -f "$tmp"
        return 1
    fi
    rm -f "$tmp"
    if bin="$(strata_bin)"; then
        log "strata installed ($bin)"
        return 0
    fi
    warn "install.sh ran but no strata binary found — check the installer output / STRATA layout"
    return 1
}

# ---- 2. Launch preset + units --------------------------------------------------
render_preset() {
    if ! load_conf; then
        warn "no conf at $CONF — preset render + launch unit SKIPPED (render via the ansible llm_engine lane)"
        return 1
    fi
    if [ -z "${FLEET_GPU_PRESET:-}" ]; then
        warn "conf has no FLEET_GPU_PRESET — preset render skipped"
        return 1
    fi
    # bash <script> convention — lib.sh/ansible/units all invoke the
    # setup/gpu scripts this way (none of them carries an exec bit).
    if ! bash "$SCRIPT_DIR/strata-render-launch.sh" --save; then
        warn "preset render failed — launch unit will not be installed"
        return 1
    fi
    log "preset saved: ${FLEET_GPU_PRESET}"
    return 0
}

# ---- 2b. Stable API key (owner 2026-12-23) -------------------------------------
# Strata generates a FRESH random API key on every start when none is set
# (launch/settings.py check_access: "Strata makes one for you") — the fleet
# never uses that path: --access lan exposes the API off-box, so the key
# must be STABLE across restarts (owner: "make sure we don't do that").
# Pattern mirrors Basalt's api-key sharing (docs/opencode-machines.md
# §Basalt provider auth — per-host credential store): server-side key file,
# generated ONCE here (never overwritten), chmod 600, supplied to every
# launch by strata-launch.service (EnvironmentFile + --api-key-env
# STRATA_API_KEY). The preset and the shared dotfiles configs never embed
# the secret.
ensure_strata_api_key() {
    local keydir="$HOME/.config/fleet"
    local keyfile="$keydir/strata_api_key.env"
    local key
    mkdir -p "$keydir" || { warn "cannot create $keydir — strata API key step skipped"; return 1; }
    if [ -f "$keyfile" ]; then
        log "keeping existing strata API key ($keyfile) — never regenerated"
        return 0
    fi
    if command -v openssl >/dev/null 2>&1; then
        key="$(openssl rand -hex 32)"
    else
        key="$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"
    fi
    if [ -z "$key" ] || [ "${#key}" -ne 64 ]; then
        warn "strata API key generation failed (openssl/od unavailable?) — the launch unit would regenerate per start"
        return 1
    fi
    ( umask 077; printf 'STRATA_API_KEY=%s\n' "$key" > "$keyfile" )
    chmod 600 "$keyfile"
    log "generated strata API key (once — never regenerated): $keyfile (600)"
    return 0
}

install_user_units() {
    # strata-launch (rendered preset), strata-health (60 s watchdog timer —
    # supervises the detached daemon the oneshot cannot see), strata-update
    # (daily timer), fleet-gearlever-update (daily timer; Bazzite only).
    command -v systemctl >/dev/null 2>&1 || { warn "no systemctl — units skipped"; return 1; }
    systemctl --user show-environment >/dev/null 2>&1 || {
        warn "user systemd unavailable — units skipped (enable lingering, re-run)"
        return 1
    }
    local preset="${FLEET_GPU_PRESET:-}" port="${FLEET_GPU_PORT:-}" unit
    if [ -n "$preset" ] && [ -f "$UNIT_SRC_DIR/strata-launch.service" ]; then
        # Render the placeholders (install_launch_agent __HOME__ precedent).
        # __STRATA_PORT__: the profile's port renders as `--port <n>`; an
        # empty/absent FLEET_GPU_PORT omits the --port flag ENTIRELY
        # (Strata default 8080) — never a bare `--port `.
        mkdir -p "$HOME/.config/systemd/user"
        local sed_args=(-e "s|__HOME__|$HOME|g" -e "s|__STRATA_PRESET__|$preset|g")
        if [ -n "$port" ]; then
            sed_args+=(-e "s|__STRATA_PORT__|--port $port|g")
        else
            sed_args+=(-e "s| __STRATA_PORT__||g")
        fi
        sed "${sed_args[@]}" \
            "$UNIT_SRC_DIR/strata-launch.service" \
            > "$HOME/.config/systemd/user/strata-launch.service"
        systemctl --user enable --now strata-launch.service 2>/dev/null \
            || log "strata-launch.service enabled (start deferred — no preset loaded yet?)"
        # Watchdog: the oneshot launch unit stays "active (exited)" when the
        # daemonized engine dies, so a health timer supervises it (60 s).
        for unit in strata-health.service strata-health.timer; do
            if [ -f "$UNIT_SRC_DIR/$unit" ]; then
                install -D -m 0644 "$UNIT_SRC_DIR/$unit" "$HOME/.config/systemd/user/$unit"
            fi
        done
    fi
    for unit in strata-update.service strata-update.timer; do
        if [ -f "$UNIT_SRC_DIR/$unit" ]; then
            install -D -m 0644 "$UNIT_SRC_DIR/$unit" "$HOME/.config/systemd/user/$unit"
        fi
    done
    systemctl --user daemon-reload
    systemctl --user enable --now strata-update.timer 2>/dev/null \
        || warn "strata-update.timer could not be enabled"
    if [ -n "$preset" ] && [ -f "$HOME/.config/systemd/user/strata-health.timer" ]; then
        systemctl --user enable --now strata-health.timer 2>/dev/null \
            || warn "strata-health.timer could not be enabled"
    fi
    if command -v flatpak >/dev/null 2>&1 && flatpak info "$GEARLEVER_APP" >/dev/null 2>&1; then
        for unit in fleet-gearlever-update.service fleet-gearlever-update.timer; do
            if [ -f "$UNIT_SRC_DIR/$unit" ]; then
                install -D -m 0644 "$UNIT_SRC_DIR/$unit" "$HOME/.config/systemd/user/$unit"
            fi
        done
        systemctl --user daemon-reload
        systemctl --user enable --now fleet-gearlever-update.timer 2>/dev/null \
            || warn "fleet-gearlever-update.timer could not be enabled"
    fi
    return 0
}

# ---- 3. AppImage + Gearlevel (Bazzite desktop shell) ----------------------------
latest_release_asset_url() {
    # Local mirror of lib.sh resolve_asset_url (this script stays standalone:
    # lib.sh is not source-safe — set -eE/ERR trap — and the ansible lane
    # runs this file directly).
    { curl -fsSL "https://api.github.com/repos/${STRATA_APPIMAGE_REPO}/releases/latest" 2>/dev/null \
        | grep -oE '"browser_download_url": *"[^"]+"' \
        | sed -E 's/.*"(https[^"]+)"/\1/' \
        | grep -E "$STRATA_APPIMAGE_PATTERN" \
        | head -n1; } || true
}

install_appimage() {
    command -v flatpak >/dev/null 2>&1 || { log "no flatpak — AppImage step no-op (off-Bazzite)"; return 0; }
    if ! flatpak info "$GEARLEVER_APP" >/dev/null 2>&1; then
        log "Gear Lever not installed — AppImage step no-op (off-Bazzite)"
        return 0
    fi
    mkdir -p "$HOME/AppImages"
    local stage="$HOME/AppImages/.strata-stage"
    mkdir -p "$stage"
    local src="$stage/Strata.AppImage"
    if [ ! -f "$src" ]; then
        local url
        url="$(latest_release_asset_url)"
        if [ -z "$url" ]; then
            warn "no AppImage asset matching '$STRATA_APPIMAGE_PATTERN' in ${STRATA_APPIMAGE_REPO} — AppImage step skipped (terminal engine unaffected)"
            return 0
        fi
        log "downloading $url"
        curl -fL "$url" -o "$src" || { warn "AppImage download failed"; return 0; }
        chmod +x "$src"
    fi
    # Integrate (gearlever treats a byte-identical file in ~/AppImages as
    # integrated and skips the .desktop entry — stage outside its dir).
    if ! flatpak run "$GEARLEVER_APP" --integrate --yes "$src" 2>/dev/null; then
        warn "Gear Lever could not integrate the Strata AppImage (open Gear Lever manually)"
        return 0
    fi
    # Release-pattern tracking: Tauri AppImages carry no embedded zsync
    # string (L1) — set the GitHub-release source explicitly. Idempotent
    # (re-setting the same source is a no-op in gearlever). Gear Lever
    # 4.6.2 CLI shape (verified against Cli.py + GithubUpdater.py source in
    # the flatpak, proven on-box 2026-12-23):
    #   --manager takes the CLASS name (GithubUpdater — NOT the "Github"
    #   label, which fails "Invalid model name: Github")
    #   --set-update-source takes the AppImage FILE PATH (the same one
    #   --integrate got above)
    #   ALL THREE config keys are required (repo, repo_filename,
    #   allow_prereleases — missing any: "Missing or invalid update
    #   configuration, required keys: ...") and repo must be <user>/<repo>.
    if flatpak run "$GEARLEVER_APP" --set-update-source "$src" --manager GithubUpdater \
        "repo=$STRATA_APPIMAGE_REPO" "repo_filename=$STRATA_APPIMAGE_GEARLEVER_GLOB" allow_prereleases=false 2>/dev/null; then
        log "gearlever update source set: $STRATA_APPIMAGE_REPO ($STRATA_APPIMAGE_GEARLEVER_GLOB)"
    else
        warn "gearlever --set-update-source failed — AppImage updates stay manual"
    fi
    rm -rf "$stage"
    return 0
}

main() {
    case "$(uname)" in
        Darwin)
            log "mac host — strata terminal/AppImage install is a no-op (unified-memory policy lives elsewhere)"
            return 0
            ;;
        Linux) ;;
        *)
            log "non-Linux host — strata-install no-op (Windows LLM hosts run the basalt lane)"
            return 0
            ;;
    esac
    load_conf || warn "no conf at $CONF — continuing without preset policy"
    install_terminal || true
    render_preset || true
    # Key BEFORE the unit install: the rendered strata-launch.service has a
    # REQUIRED EnvironmentFile pointing at it — the unit must never start
    # keyless on --access lan (that is the regenerate-per-start behavior
    # the owner vetoed).
    ensure_strata_api_key || true
    install_user_units || true
    install_appimage || true
    return 0
}

main "$@"