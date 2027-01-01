# shellcheck shell=bash
# Shared library for the fresh-install scripts.
#
# Sourced by fresh_install.sh. Sourcing applies the shell options and ERR trap
# below, so callers should not redefine them.
#
# Layout is grouped by function TYPE. Keep new helpers in the matching section:
#   1. constants                 2. OS/identity detection
#   3. failure tracking          4. generic shell helpers
#   5. idempotency checks        6. package-manager primitives
#   7. app objects               8. profiles
#   9. dotfiles                 10. snap removal
#  11. Bazzite host steps       12. menu
#
# Family values: mac | ubuntu (wsl normalizes to ubuntu) | bazzite
set -o pipefail
set -eE
# Unmatched globs expand to nothing instead of a literal `*`.
shopt -s nullglob

# ---------- 1. Constants ----------

PYENV_VERSION=3.14.7
KUBECTL_VERSION=v1.37

NVIM_HANDROLL_REPO="https://github.com/joermo/dotfiles"
NVIM_HANDROLL_SRC="${HOME}/.local/share/nvim-handroll"

PROJECT_DIR="${HOME}/.scripts"
TEMP_DIR="${HOME}/install"
BACKUP_DIR="${TEMP_DIR}/backup"
STEP_LOG="${TEMP_DIR}/steps.log"

# Own-machine SSH key distribution (see app_ssh).
PISTACHIO_HOST="pistachio"
PISTACHIO_IP="192.168.0.2"
PISTACHIO_USER="margey"

# Git identity of OUR fleet boxes. Used ONLY when is_known_host — an unknown
# machine never gets these assumed (ssh_git_identity prompts for the commit
# email there instead). The GitHub NO-REPLY address (id+login form): the real
# address must not leak into public commit history, and GitHub still
# attributes + verifies noreply to the account (with the signing key
# registered), so commits show Verified either way.
FLEET_GIT_EMAIL="101950039+MargeyShah@users.noreply.github.com"

# Fleet convention for a fleet WSL box's inbound SSH, per networking mode — see
# wsl_inbound_ssh() and the "Port" entries in dotfiles/ssh/config:
#   * mirrored: the distro's sshd listens on WSL_SSH_MIRRORED_PORT, and the
#     Windows host's own sshd keeps :22 (both stacks share the LAN IP, so they
#     must not share a port).
#   * NAT: a netsh portproxy on the Windows host (WSL_SSH_PROXY_PORT -> WSL NAT
#     IP:22); the Windows host's sshd also keeps :22.
WSL_SSH_MIRRORED_PORT=2222
WSL_SSH_PROXY_PORT=2225

# OpenCode background service + machines mesh (app_opencode_service). The
# server's Basic password is derived from the docker repo secret
# ~/docker/secrets/oc_basic_auth (= base64("opencode:<password>")) so it never
# rotates and always matches Traefik's prefilled Authorization header.
OPENCODE_PORT=4096
# The Windows node and the WSL distro share the mirrored LAN IP (AGENTS.md "WSL
# fleet boxes"), so they cannot share a port; the Windows node uses this one.
OPENCODE_WIN_PORT=4097
OPENCODE_MACHINES_FLAG=machines
OPENCODE_MIN_VERSION=2.6.7
OPENCODE_SECRET_NAME=oc_basic_auth
# Machines home: the link URL a peer worker dials + the home's Ed25519 public key
# (from any ocjoin_). LAN URL; peers dial it directly.
OPENCODE_HOME_URL=ws://192.168.0.2:4096/api/experimental/machine/link
OPENCODE_HOME_KEY=RrFIVnqIFZ9UHl0Ama6nDqq-jd8vN1ZCtHTHBbbz0JA
# wake-api base URL (Pistachio; same default as fleet.js / dotfiles/zsh/wol.zsh).
WAKE_API_URL="http://${PISTACHIO_IP}:8086"
# CORS origins the OpenCode app is served from: the Traefik domain, the fleet's
# LAN servers, and loopback. Every host allows all of them (exact origins only —
# the server does not expand wildcards) so the app can connect to any server as
# a "server" (Settings > Servers) whichever host it was loaded from.
OPENCODE_CORS_ORIGINS=(
    "https://oc.margeyshah.com"
    "http://192.168.0.2:4096"
    "http://192.168.0.166:4096"
    "http://192.168.0.222:4096"
    "http://192.168.0.222:4097"
    "http://192.168.0.141:4096"
    "http://localhost:4096"
    "http://127.0.0.1:4096"
)

# Windows PowerShell for WSL interop. Normally on PATH in a WSL terminal, but an
# ssh session (sshd's minimal env) does not inherit the Windows PATH — so never
# depend on it being on PATH. Fall back to the well-known location; if neither
# resolves, WIN_PS stays empty and the WSL helpers no-op via the guard.
WIN_PS="$(command -v powershell.exe 2>/dev/null || true)"
if [ -z "$WIN_PS" ] \
        && [ -x /mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe ]; then
    WIN_PS=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
fi

# Bazzite: the Ubuntu Distrobox that holds the apt CLI toolchain.
CONTAINER_NAME="bazzite-ubuntu"

# Host-only GUI apps. They are installed on a normal host, but skipped inside a
# Distrobox: there they would duplicate the host's GUIs (on Bazzite the same
# apps are baked into the image as Flatpaks). Everything else in a profile
# still runs in the box, so --profile desktop inside the Distrobox means "all
# the apt CLI tools" without duplicate GUI apps.
GUI_APPS="element vscode"

# Bazzite AppImages (no suitable Flathub package) integrated via Gear Lever.
# Format: "owner/repo|display-name|asset-filename-regex".
# (Playnite is intentionally absent: there is no Linux build.)
APPIMAGE_APPS=(
    "imputnet/helium-linux|Helium|helium-.*-x86_64\.AppImage$"
    "wimpysworld/sidra|Sidra|Sidra-linux-x86_64\.AppImage$"
    "pkgforge-dev/ghostty-appimage|Ghostty|Ghostty-.*-x86_64\.AppImage$"
    # Vesktop's x86_64 asset has no arch suffix (arm64 does: -arm64.AppImage).
    "Vencord/Vesktop|Vesktop|Vesktop-[0-9.]+\.AppImage$"
)

# Decky Loader plugins to install from the Decky store (deckbrew), by store
# display name. Installed into ~/homebrew/plugins by verifying + extracting the
# store zip; no config is synced between machines.
DECKY_PLUGINS=(
    "CSS Loader"
    "SteamGridDB"
    "ProtonDB Badges"
    "HLTB for Deck"
    "TabMaster"
    "PlayCount"
    "IsThereAnyDeal for Deck"
    "Decky LSFG-VK"
    "AutoFlatpaks"
    "Decky Terminal"
    "Audio Loader"
    "Game Theme Music"
    "Quick Launch"
    "Volume Mixer"
    "EmuDecky"
    "MusicControl"
)
DECKY_STORE_URL="https://plugins.deckbrew.xyz/plugins"
DECKY_ARTIFACT_URL="https://cdn.tzatzikiweeb.moe/file/steam-deck-homebrew/versions"

# ---------- 2. OS/identity detection ----------
detect_os() {
    if [[ "$(uname)" == "Darwin" ]]; then
        echo "mac"
    elif [[ -f /etc/wsl.conf ]] || grep -qi microsoft /proc/version 2>/dev/null; then
        echo "wsl"
    elif [ -f /run/ostree-booted ] && grep -qiE 'bazzite' /etc/os-release 2>/dev/null; then
        # Bazzite / Universal Blue: image-based (rpm-ostree) Fedora atomic.
        echo "bazzite"
    else
        echo "ubuntu"
    fi
}
OS="$(detect_os)"
# FAMILY normalizes wsl -> ubuntu (both are apt-based). All install/manager
# logic branches on FAMILY (mac | ubuntu | bazzite) so future distros slot in
# cleanly. Bazzite keeps its own family because its install model is entirely
# different (flatpak on host + an Ubuntu Distrobox for the apt CLI toolchain).
FAMILY="$OS"
[[ "$FAMILY" == "wsl" ]] && FAMILY="ubuntu"

# True when running inside a Distrobox (distrobox-init exports $CONTAINER_ID,
# which needs no binary, so this is safe on hosts without distrobox).
is_distrobox() {
    [ -n "${CONTAINER_ID:-}" ]
}

# Source dotfiles/zsh/env.zsh once. It is the single source of truth for the
# HOSTS_* lists and the is_* predicates used by the dotfiles.
load_host_lists() {
    [ -n "${__HOST_LISTS_LOADED:-}" ] && return 0
    [ -f "$PROJECT_DIR/dotfiles/zsh/env.zsh" ] || return 1
    # shellcheck source=../dotfiles/zsh/env.zsh
    source "$PROJECT_DIR/dotfiles/zsh/env.zsh"
    __HOST_LISTS_LOADED=yes
}

# in_host_list <host> <entry...> — case-insensitive membership test. The caller
# passes an already-normalized host (see host_id in dotfiles/zsh/env.zsh).
in_host_list() {
    local h="$1"; shift
    local entry
    shopt -s nocasematch
    for entry in "$@"; do
        if [ "$entry" = "$h" ]; then shopt -u nocasematch; return 0; fi
    done
    shopt -u nocasematch
    return 1
}

# True if this host appears in any OS-class list (i.e. one of our machines).
is_known_host() {
    load_host_lists || return 1
    in_host_list "$(host_id)" \
        "${HOSTS_WSL[@]}" "${HOSTS_LINUX[@]}" "${HOSTS_MAC[@]}"
}

# True if this host is a TIER-1 always-on LLM host (HOSTS_LLM_PRIMARY in
# env.zsh — membership only; work eligibility adds the RAM floor below).
# Below the floor the Windows-node opencode provisioning skips these (they
# stay ssh-able — wsl_outbound_ssh is separate — and sleepable).
is_llm_primary_host() {
    load_host_lists || return 1
    in_host_list "$(host_id)" "${HOSTS_LLM_PRIMARY[@]}"
}

# True if this host is a TIER-2 backup/on-demand LLM host (HOSTS_LLM_BACKUP
# in env.zsh). Tier-2 hosts are work machines FIRST (machine server always
# configured — the llm_backup ansible group provisions them like any work
# host; they can run an LLM and do work at the same time). They are NOT
# "never-work": the RAM floor below is their only work guard.
is_llm_backup_host() {
    load_host_lists || return 1
    in_host_list "$(host_id)" "${HOSTS_LLM_BACKUP[@]}"
}

# True for ANY LLM-tier host (tier 1 always-on OR tier 2 backup/on-demand) —
# the RAM-floor policy below covers both tiers.
lib_llm_tier_host() {
    is_llm_primary_host || is_llm_backup_host
}

# ---------- LLM-tier RAM floor (owner rule 2026-12-23) ----------
# An LLM-tier host — always-on (HOSTS_LLM_PRIMARY: element-windows' WSL
# distro + its Windows node, cashew) OR backup/on-demand (HOSTS_LLM_BACKUP)
# — may be allocated work ONLY while it has at least LLM_WORK_MIN_FREE_MB of
# RAW FREE memory; below that floor it must not be allocated work and its
# machine services (worker + serve) are stopped. Tier 2 is work-capable
# (NOT "never-work") — its machine server stays configured and the floor is
# the only work guard; at/above the floor it provisions + works like any
# work host. Raw free (the `free -m` free column) is the metric of record —
# HEAL-20261217-v4n: the fleet RAM guards measure raw free, not available
# (a cache-heavy host shows low raw free with high available; the fix is
# drop_caches, not an available-based gate).
# LOCAL copies on purpose: lib.sh sources env.zsh for the host LISTS only —
# it must not silently depend on zsh-side syntax for policy decisions.
LLM_WORK_MIN_FREE_MB="${LLM_WORK_MIN_FREE_MB:-8192}"

# Echo the current host's raw free memory in MB, or nothing when it cannot
# be detected. Linux/WSL: the free column of `free -m` (the
# total/used/free table's THIRD column — awk field $4, because the `Mem:`
# row label occupies field 1; $3 would be USED). macOS: vm_stat free pages
# x page size (built-in-safe). Undetectable => callers degrade to eligible
# (never block work/provisioning on a measurement failure).
lib_llm_tier_free_mb() {
    local pages size
    if [ "$(uname)" = "Darwin" ]; then
        pages="$(vm_stat 2>/dev/null | awk '/^Pages free/ {gsub(/\./, "", $3); print $3}')"
        size="$(sysctl -n hw.pagesize 2>/dev/null)"
        [ -n "$pages" ] && [ -n "$size" ] || return 1
        echo $(( pages * size / 1024 / 1024 ))
    else
        free -m 2>/dev/null | awk '/^Mem:/ {print $4}'
    fi
}

# True when the current host may be allocated work: non-LLM-tier hosts
# always; LLM-tier hosts (BOTH tiers — tier 2 is work-capable, never
# blanket-excluded) only at/above the RAM floor. Undetectable free memory
# degrades to eligible.
lib_llm_tier_work_allowed() {
    lib_llm_tier_host || return 0
    local free_mb
    free_mb="$(lib_llm_tier_free_mb)" || free_mb=""
    case "$free_mb" in ''|*[!0-9]*) return 0 ;; esac
    [ "$free_mb" -ge "$LLM_WORK_MIN_FREE_MB" ]
}

# True when the current host is an LLM-tier host (BOTH tiers) BELOW the floor
# with free memory detectable: its machine services (worker + serve) must be
# stopped. Undetectable free memory: do NOT stop (degrade to eligible).
lib_llm_tier_stop_services() {
    lib_llm_tier_host || return 1
    local free_mb
    free_mb="$(lib_llm_tier_free_mb)" || free_mb=""
    case "$free_mb" in ''|*[!0-9]*) return 1 ;; esac
    [ "$free_mb" -lt "$LLM_WORK_MIN_FREE_MB" ]
}

# ---------- Work handoff (owner rule 2026-12-23) ----------
# A TIER-2 LLM host (HOSTS_LLM_BACKUP) that is ALSO doing machine work must
# be able to hand that work off when it goes below the RAM floor (its
# machine services stop) or is otherwise saturated/LLM-busy: pending work
# goes to the HOSTS_WORK_HANDOFF target list, never dropped. HONEST SCOPE:
# there is NO live scheduler/queue in the repo — predicate + documented
# dispatch rule (docs/opencode-machines.md §Work handoff). The
# "saturated/LLM-busy" signal has no automatic measurement yet:
# WORK_HANDOFF_FORCED=1 in the host env is the manual hook until a real
# saturation component exists. LOCAL copies on purpose (same reason as the
# tier helpers above): lib.sh sources env.zsh for the host LISTS only — it
# must not silently depend on zsh-side syntax for policy decisions.
# Tier-1 and non-LLM hosts never hand off (tier-1 behavior unchanged).

# True when <host> (already normalized, see host_id) is a work-handoff target.
lib_is_work_handoff_target() {
    load_host_lists || return 1
    in_host_list "$1" "${HOSTS_WORK_HANDOFF[@]}"
}

# Echo the work-handoff target list, one hostname per line — the dispatch
# rule's fallback set (docs/opencode-machines.md §Work handoff).
lib_work_handoff_targets() {
    load_host_lists || return 1
    printf '%s\n' "${HOSTS_WORK_HANDOFF[@]}"
}

# True when the current host should hand off its queued/pending work: a
# tier-2 (HOSTS_LLM_BACKUP) host that is below the RAM floor OR has
# WORK_HANDOFF_FORCED set (manual saturation hook). Tier-1 / non-LLM hosts
# never hand off.
lib_should_handoff_work() {
    is_llm_backup_host || return 1
    [ -n "${WORK_HANDOFF_FORCED:-}" ] && return 0
    lib_llm_tier_stop_services
}

# True if this is a Linux desktop host. Delegates to env.zsh's
# is_linux_desktop() so the host-list logic has a single definition.
is_linux_desktop_host() {
    load_host_lists || return 1
    is_linux_desktop
}

# ---------- 3. Granular failure tracking ----------
step() {
    echo "$1" >> "$STEP_LOG"
}

backup_path() {
    local p="$1"
    if [ -e "$p" ]; then
        # A failed backup is LOUD and non-zero (install audit F3): the original
        # is still on disk, so callers that remove it right after must refuse
        # the rm when the copy failed. Bare calls (dotfile_config) trip the ERR
        # trap instead — the install aborts before the remove step runs.
        mkdir -p "$BACKUP_DIR" || {
            echo "WARN: backup_path: cannot create $BACKUP_DIR" >&2
            return 1
        }
        # Plain `cp` (built-in on every OS) so backups work before coreutils is
        # installed on a fresh mac.
        cp -R "$p" "$BACKUP_DIR/" || {
            echo "WARN: backup_path: copying $p into $BACKUP_DIR failed" >&2
            return 1
        }
    fi
}

on_fail() {
    local failed_step
    failed_step="$(tail -n 1 "$STEP_LOG" 2>/dev/null || echo "unknown")"
    echo ""
    echo "=============================================="
    echo "INSTALL FAILED at step: ${failed_step}"
    echo "Backups preserved in: ${BACKUP_DIR}"
    echo "=============================================="
    exit 1
}
trap 'on_fail' ERR

# ---------- 4. Generic shell helpers ----------

# Symlink src -> dst. ln -sfn replaces an existing symlink/file in place, so no
# coreutils/gcp is needed and there is no `cp -s` directory-nesting weirdness.
link() {
    local src=$1
    local dst=$2
    ln -sfn "$src" "$dst"
}

# Normalize whitespace and check if a line exists on stdin. 0=present, 1=absent.
line_present() {
    local line="$1" norm
    norm="$(printf '%s' "$line" | awk '{ $1=$1; print }')"
    awk -v n="$norm" '{ $1=$1; if ($0==n) f=1 } END{ exit f?0:1 }'
}

# Append a line to a root-owned file only if it isn't already present.
append_if_missing() {
    local line="$1" file="$2"
    [ -n "$line" ] || return
    if ! line_present "$line" < <(sudo cat "$file" 2>/dev/null); then
        echo "$line" | sudo tee -a "$file" >/dev/null
    fi
}

# ---------- 5. Idempotency checks ----------
# Each check answers "is this step already done?" so a re-run can skip only the
# work that is actually missing (download vs. integrate vs. install target).

# Generic "is this app installed" check (by command name).
pkg_exists() {
    command -v "$1" >/dev/null 2>&1
}

# Manager-aware existence check. Uses the RESOLVED package name (not the binary),
# so e.g. apt's "fd-find" is checked via dpkg, not `command -v fd`.
installed_by() {
    case "$1" in
        apt)   dpkg -s "$2" >/dev/null 2>&1 ;;
        brew)  brew list "$2" >/dev/null 2>&1 ;;
        cargo) command -v "$2" >/dev/null 2>&1 ;;
    esac
}

# True if an AppImage file is already on disk (and executable-suitable).
appimage_downloaded() {
    [ -f "$1" ]
}

# True if Gear Lever has already integrated this app. Uses Gear Lever's own
# status (`--list-installed --json`) rather than guessing from filenames, and
# matches on the app name so a moved/re-named file still counts.
appimage_integrated() {
    local want="$1" json
    command -v flatpak >/dev/null 2>&1 || return 1
    json="$(flatpak run it.mijorus.gearlever --list-installed --json 2>/dev/null)" || return 1
    [ -n "$json" ] || return 1
    if command -v python3 >/dev/null 2>&1; then
        # Gear Lever appends version/commit to some names ("Ghostty (97eea4)"),
        # so accept an exact match or a "<name> ..." prefix.
        printf '%s' "$json" | python3 -c '
import json, sys
want = sys.argv[1]
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for app in data.get("installed", []):
    name = app.get("name") or ""
    if name == want or name.startswith(want + " "):
        sys.exit(0)
sys.exit(1)
' "$want"
    else
        printf '%s' "$json" | grep -q "\"name\": *\"${want}\""
    fi
}

# True if a ujust recipe reports itself installed (`ujust <recipe> status`).
ujust_installed() {
    command -v ujust >/dev/null 2>&1 || return 1
    ujust "$1" status 2>/dev/null | grep -qxE 'install(-prerelease)?'
}

# True if a Decky plugin with this store display name is already installed.
# Plugin folders are slugs (e.g. SDH-CssLoader), so match the plugin.json name.
decky_plugin_installed() {
    local want="$1"
    command -v python3 >/dev/null 2>&1 || return 1
    python3 - "$HOME/homebrew/plugins" "$want" <<'PY'
import glob, json, sys
for f in glob.glob(sys.argv[1] + "/*/plugin.json"):
    try:
        if json.load(open(f)).get("name") == sys.argv[2]:
            sys.exit(0)
    except Exception:
        pass
sys.exit(1)
PY
}

# ---------- 6. Package-manager primitives ----------

# Repo/tap boilerplate — the "objects" scaffold, OS-branch ready.
# apt_repo writes a deb822 .sources file (modern apt format).
apt_repo() {
    local name="$1" keyring="$2" uri="$3" suite="$4" arch="$5"; shift 5
    sudo mkdir -p /etc/apt/keyrings
    sudo tee "/etc/apt/sources.list.d/${name}.sources" >/dev/null <<EOF
Types: deb
URIs: $uri
Suites: $suite
Components: $*
Architectures: $arch
Signed-By: $keyring
EOF
    sudo apt update
}

# brew_tap <tap> [url]
brew_tap() {
    if [ -n "$2" ]; then
        brew tap "$1" "$2"
    else
        brew tap "$1"
    fi
}

# Put Homebrew on PATH for this script process. Apple Silicon mac (/opt/homebrew)
# and Linuxbrew; the installer only updates shell rc files, not this process.
brew_shellenv() {
    local b
    for b in /opt/homebrew/bin/brew /usr/local/bin/brew /home/linuxbrew/.linuxbrew/bin/brew; do
        if [[ -x "$b" ]]; then eval "$("$b" shellenv)"; return 0; fi
    done
    return 1
}

# Simple-app registry: logical name -> "manager:package" for the current FAMILY.
# Resolved via case statements (bash 3.2-compatible; no associative arrays).
# "Simple" = a direct apt/brew/cargo install with no repo/tap/key prep.
resolve_pkg() {
    local app="$1"
    # Cargo-only apps (same crate regardless of FAMILY).
    case "$app" in
        tree-sitter) echo "cargo:tree-sitter-cli"; return ;;
        procs)       echo "cargo:procs";          return ;;
        dust)        echo "cargo:du-dust";        return ;;
        gping)       echo "cargo:gping";          return ;;
        lsd)         echo "cargo:lsd";            return ;;
    esac
    case "$FAMILY" in
        mac)
            case "$app" in
                duf)      echo "brew:duf";      return ;;
                zoxide)   echo "brew:zoxide";   return ;;
                fd)       echo "brew:fd";       return ;;
                ripgrep)  echo "brew:ripgrep";  return ;;
                rsync)    echo "brew:rsync";    return ;;
                podman)   echo "brew:podman";   return ;;
                luarocks) echo "brew:luarocks"; return ;;
                xh)       echo "brew:xh";       return ;;
                dog)      echo "brew:doggo";    return ;;
            esac
            ;;
        ubuntu)
            case "$app" in
                duf)      echo "apt:duf";      return ;;
                zoxide)   echo "apt:zoxide";   return ;;
                fd)       echo "apt:fd-find";  return ;;
                ripgrep)  echo "apt:ripgrep";  return ;;
                luarocks) echo "apt:luarocks"; return ;;
                rsync)    echo "apt:rsync";    return ;;
                neofetch) echo "apt:neofetch"; return ;;
                nfs)      echo "apt:nfs-common"; return ;;
                busybox)  echo "apt:busybox-static"; return ;;
                xh)       echo "cargo:xh";     return ;;
                dog)      echo "cargo:doggo";  return ;;
            esac
            ;;
    esac
    echo ""
}

# Cargo installs a crate but the resulting binary may differ (du-dust -> dust).
cargo_bin() {
    case "$1" in
        tree-sitter) echo tree-sitter ;;
        procs)       echo procs ;;
        dust)        echo dust ;;
        gping)       echo gping ;;
        lsd)         echo lsd ;;
        xh)          echo xh ;;
        dog)         echo doggo ;;
    esac
}

# install_pkg <logical> — install a simple app via the manager chosen by FAMILY.
install_pkg() {
    local app="$1" spec m pkg bin
    spec="$(resolve_pkg "$app")"
    [ -z "$spec" ] && return
    m="${spec%%:*}"; pkg="${spec#*:}"
    case "$m" in
        apt)   installed_by apt "$pkg" || sudo apt install -y "$pkg" ;;
        brew)  installed_by brew "$pkg" || brew install "$pkg" ;;
        cargo) bin="$(cargo_bin "$app")"; [ -z "$bin" ] && bin="$pkg"; installed_by cargo "$bin" || cargo install "$pkg" ;;
    esac
}

# Dispatcher: run each app function in order. Host-only GUI apps are skipped
# inside a Distrobox (see GUI_APPS); every other app runs wherever it is called.
install_apps() {
    local label="$1"; shift
    local app
    for app in "$@"; do
        if is_distrobox && [[ " ${GUI_APPS} " == *" ${app} "* ]]; then
            echo "skip ${app} (host GUI app; not installed inside a Distrobox)"
            continue
        fi
        "app_$app"
    done
}

# ---------- 7. App objects ----------

# --- Simple registry wrappers (option A: explicit) ---
app_duf()      { step "duf";      install_pkg duf; }
app_zoxide()   { step "zoxide";   install_pkg zoxide; }
app_fd()       { step "fd";       install_pkg fd; }
app_ripgrep()  { step "ripgrep";  install_pkg ripgrep; }
app_luarocks() { step "luarocks"; install_pkg luarocks; }
app_rsync()    { step "rsync";    install_pkg rsync; }
app_neofetch() { step "neofetch"; install_pkg neofetch; }
app_nfs()      { step "nfs-common"; install_pkg nfs; }
app_busybox()  { step "busybox-static"; install_pkg busybox; }
app_procs()    { step "procs";    install_pkg procs; }
app_dust()     { step "dust";     install_pkg dust; }
app_gping()    { step "gping";    install_pkg gping; }
app_lsd()      { step "lsd";      install_pkg lsd; }
app_xh()       { step "xh";       install_pkg xh; }
app_dog()      { step "dog";      install_pkg dog; }
app_tree_sitter() { step "tree-sitter"; install_pkg tree-sitter; }

# --- Bespoke apps ---

app_base() {
    step "base packages"
    if [[ "$FAMILY" != "mac" ]]; then
        sudo apt update -y
        sudo apt upgrade -y
        sudo apt install -y build-essential procps curl file gzip unzip wget cpio \
            ca-certificates zsh apt-transport-https gnupg git gettext ninja-build cmake gpg \
            libclang-dev python3
    fi
}

app_zinit() {
    step "zinit"
    if [ ! -f "$HOME/.local/share/zinit/zinit.git/zinit.zsh" ]; then
        mkdir -p "$HOME/.local/share/zinit"
        git clone https://github.com/zdharma-continuum/zinit "$HOME/.local/share/zinit/zinit.git"
    fi
}

app_brew() {
    step "homebrew"
    brew_shellenv || true                 # installed already, just off PATH?
    if ! pkg_exists brew; then
        NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
        brew_shellenv || true
    fi
}

app_fzf() {
    step "fzf"
    pkg_exists fzf && return
    [ -d "$HOME/.fzf" ] && return
    if [[ "$FAMILY" == "mac" ]]; then
        brew install fzf
        "$(brew --prefix)/opt/fzf/install" --all
    else
        git clone --depth 1 https://github.com/junegunn/fzf.git "$HOME/.fzf"
        "$HOME/.fzf/install"
    fi
}

app_nvim() {
    step "nvim"
    pkg_exists nvim && return
    brew install neovim
}

app_nvim_config() {
    step "nvim config"
    nvim_handroll
}

app_cargo() {
    step "cargo/rust"
    pkg_exists cargo && return
    curl https://sh.rustup.rs -sSf | sh -s -- -y
    source "$HOME/.cargo/env"
}

app_starship() {
    step "starship"
    # Always install on Linux, whether or not this host is in a name list.
    # Pin the install dir to the shared, dotfiles-PATH'd ~/.local/bin (on both
    # host and Distrobox via init_apps.zsh), so starship is reliably on PATH
    # even when a desktop/box-shell flow isn't wired up on this particular host.
    # Without pinning, the upstream installer can pick container-local
    # /usr/local/bin, which is invisible from a host login shell.
    [ -x "$HOME/.local/bin/starship" ] && return
    if [[ "$FAMILY" == "mac" ]]; then
        brew install starship
    else
        mkdir -p "$HOME/.local/bin"
        curl -sSfL https://starship.rs/install.sh \
            | sh -s -- -y --bin-dir "$HOME/.local/bin"
    fi
}

# GNU coreutils (ls/grep/etc.) on macOS; not required by the installer itself.
app_coreutils() {
    step "coreutils"
    [[ "$FAMILY" == "mac" ]] || return 0
    installed_by brew coreutils || brew install coreutils
}

# ORDER: app_cargo must run before app_zellij on ubuntu (cargo install).
app_zellij() {
    step "zellij"
    # Not on the server (interactive multiplexer for desktop/DWM hosts).
    [[ "$PROFILE" == "server" ]] && return
    pkg_exists zellij && return
    if [[ "$FAMILY" == "mac" ]]; then
        brew install zellij
    else
        cargo install zellij
    fi
}

app_pyenv() {
    step "pyenv"
    pkg_exists pyenv && return
    [ -d "$HOME/.pyenv" ] && return
    if [[ "$FAMILY" == "mac" ]]; then
        brew install pyenv pyenv-virtualenv
    else
        sudo apt install -y make libssl-dev zlib1g-dev libbz2-dev libreadline-dev \
            libsqlite3-dev wget curl llvm libncursesw5-dev xz-utils tk-dev \
            libxml2-dev libxmlsec1-dev libffi-dev liblzma-dev
        curl https://pyenv.run | bash
    fi
}

# ORDER: app_pyenv must run before app_pyenv_version.
app_pyenv_version() {
    step "pyenv version + neovim"
    export PYENV_ROOT="${PYENV_ROOT:-$HOME/.pyenv}"
    command -v pyenv >/dev/null 2>&1 || export PATH="$PYENV_ROOT/bin:$PATH"
    if ! command -v pyenv >/dev/null 2>&1; then
        echo "WARN: pyenv not found; skipping Python ${PYENV_VERSION} + pynvim"
        return 0
    fi
    eval "$(pyenv init -)" 2>/dev/null || true

    # Best-effort: never let an unavailable Python version abort the install.
    trap - ERR
    pyenv versions --bare 2>/dev/null | grep -qx "$PYENV_VERSION" \
        || pyenv install "$PYENV_VERSION" 2>/dev/null || true
    pyenv virtualenvs --bare 2>/dev/null | grep -qx "neovim3" \
        || pyenv virtualenv "$PYENV_VERSION" neovim3 2>/dev/null || true
    trap 'on_fail' ERR

    if pyenv versions --bare 2>/dev/null | grep -qx "$PYENV_VERSION"; then
        pyenv global "$PYENV_VERSION" 2>/dev/null || true
    else
        echo "WARN: Python ${PYENV_VERSION} unavailable; skipping pyenv global"
    fi

    local env_py="$PYENV_ROOT/versions/$PYENV_VERSION/envs/neovim3/bin/python3"
    if [ -x "$env_py" ]; then
        "$env_py" -m pip install pynvim || echo "WARN: could not install pynvim"
    else
        echo "WARN: neovim3 virtualenv missing; skipping pynvim"
    fi
}

# Installs the nvm manager AND a default Node (npm). nvm is a shell function,
# not a binary, so we key off ~/.nvm/nvm.sh instead of pkg_exists.
app_nvm() {
    step "nvm + node"
    export NVM_DIR="$HOME/.nvm"
    # nvm's installer aborts when $NVM_DIR is set but absent and doesn't match
    # its computed default (e.g. when XDG_CONFIG_HOME differs); pre-create it.
    mkdir -p "$NVM_DIR"
    if [[ "$FAMILY" == "mac" ]]; then
        installed_by brew nvm || brew install nvm
        # Homebrew keeps nvm.sh under its keg; expose it where .zshrc looks.
        local pfx
        pfx="$(brew --prefix nvm 2>/dev/null || true)"
        if [ -n "$pfx" ] && [ -s "$pfx/nvm.sh" ]; then
            mkdir -p "$NVM_DIR"
            ln -sfn "$pfx/nvm.sh" "$NVM_DIR/nvm.sh"
            [ -s "$pfx/libexec/nvm-exec" ] && ln -sfn "$pfx/libexec/nvm-exec" "$NVM_DIR/nvm-exec"
        fi
    else
        if [ ! -s "$NVM_DIR/nvm.sh" ]; then
            curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash
        fi
    fi

    # nvm internals can fail non-fatally (e.g. probing a missing `default`
    # alias); disable the ERR trap around it like app_pyenv_version does.
    trap - ERR
    [ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh" || true
    if command -v nvm >/dev/null 2>&1 && ! command -v node >/dev/null 2>&1; then
        nvm install --lts || true
        nvm alias default 'lts/*' || true
    fi
    trap 'on_fail' ERR
}

app_nerd_fonts() {
    step "nerd fonts"
    if [[ "$FAMILY" == "mac" ]]; then
        cd "$HOME/Library/Fonts" && {
            curl -fLO https://github.com/ryanoasis/nerd-fonts/releases/latest/download/NerdFontsSymbolsOnly.zip
            unzip -o NerdFontsSymbolsOnly.zip
            rm -f readme.md NerdFontsSymbolsOnly.zip
        }
        cd "$TEMP_DIR"
    else
        mkdir -p "$HOME/.local/share/fonts"
        cd "$HOME/.local/share/fonts"
        curl -fLO https://github.com/ryanoasis/nerd-fonts/releases/latest/download/UbuntuMono.zip
        unzip -o UbuntuMono.zip
        rm -f UbuntuMono.zip
        cd "$TEMP_DIR"
    fi
}

# --- Repo apps (ubuntu-only for now; OOP-ready for future OS) ---
# element and vscode are host GUI apps (see GUI_APPS): install_desktop skips
# them inside a Distrobox.

app_element() {
    step "element-desktop"
    pkg_exists element-desktop && return
    case "$FAMILY" in
        ubuntu)
            wget -qO- https://packages.element.io/debian/element-io-archive-keyring.gpg | sudo tee /usr/share/keyrings/element-io-archive-keyring.gpg > /dev/null
            echo "deb [signed-by=/usr/share/keyrings/element-io-archive-keyring.gpg] https://packages.element.io/debian/ default main" | sudo tee /etc/apt/sources.list.d/element-io.list
            sudo apt update
            sudo apt install element-desktop -y
            ;;
        # Honest no-op (install audit F8b): the brew cask name is unverified
        # here, so say so instead of silently installing nothing.
        mac) echo "skip element-desktop on mac (Linux-only install path for now)" ;;
    esac
}

app_vscode() {
    step "vscode"
    pkg_exists code && return
    case "$FAMILY" in
        ubuntu)
            wget -qO- https://packages.microsoft.com/keys/microsoft.asc \
                | sudo gpg --dearmor -o /usr/share/keyrings/microsoft.gpg
            sudo tee /etc/apt/sources.list.d/vscode.sources <<EOF
Types: deb
URIs: https://packages.microsoft.com/repos/code
Suites: stable
Components: main
Architectures: amd64,arm64,armhf
Signed-By: /usr/share/keyrings/microsoft.gpg
EOF
            sudo apt update
            sudo apt install -y code
            ;;
        # Honest no-op (install audit F8b): the brew cask name is unverified
        # here, so say so instead of silently installing nothing.
        mac) echo "skip vscode on mac (Linux-only install path for now)" ;;
    esac
}

app_docker() {
    step "docker"
    pkg_exists docker && return
    case "$FAMILY" in
        ubuntu)
            sudo install -m 0755 -d /etc/apt/keyrings
            sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
            sudo chmod a+r /etc/apt/keyrings/docker.asc
            sudo tee /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
            sudo apt update
            sudo apt install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin -y
            ;;
        mac) : ;; # TODO: brew install --cask docker
    esac
}

app_gh() {
    step "gh"
    pkg_exists gh && return
    case "$FAMILY" in
        ubuntu)
            sudo mkdir -p -m 755 /etc/apt/keyrings
            out=$(mktemp)
            wget -nv -O"$out" https://cli.github.com/packages/githubcli-archive-keyring.gpg \
                && cat "$out" | sudo tee /etc/apt/keyrings/githubcli-archive-keyring.gpg > /dev/null \
                && sudo chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
                && rm -f "$out"
            echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
                | sudo tee /etc/apt/sources.list.d/github-cli.list > /dev/null
            sudo apt update
            sudo apt install gh -y
            ;;
        mac) brew install gh ;;
    esac
}

app_kubectl() {
    step "kubectl"
    pkg_exists kubectl && return
    case "$FAMILY" in
        ubuntu)
            sudo mkdir -p /etc/apt/keyrings
            curl -fsSL "https://pkgs.k8s.io/core:/stable:/${KUBECTL_VERSION}/deb/Release.key" \
                | sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
            sudo chmod 644 /etc/apt/keyrings/kubernetes-apt-keyring.gpg
            echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${KUBECTL_VERSION}/deb/ /" \
                | sudo tee /etc/apt/sources.list.d/kubernetes.list
            sudo apt update
            sudo apt install kubectl -y
            ;;
        mac) brew install kubectl ;;
    esac
}

app_vbox() {
    step "virtualbox"
    pkg_exists vboxmanage && return
    case "$FAMILY" in
        ubuntu)
            wget -qO- https://www.virtualbox.org/download/oracle_vbox_2016.asc \
                | sudo gpg --yes --output /usr/share/keyrings/oracle-virtualbox-2016.gpg --dearmor
            echo "deb [arch=amd64 signed-by=/usr/share/keyrings/oracle-virtualbox-2016.gpg] https://download.virtualbox.org/virtualbox/debian $(lsb_release -sc) contrib" \
                | sudo tee /etc/apt/sources.list.d/virtualbox.list
            sudo apt update
            sudo apt install -y linux-headers-"$(uname -r)" dkms
            echo "virtualbox virtualbox/module-compilation-allowed boolean true" \
                | sudo debconf-set-selections
            sudo apt install -y virtualbox-7.1
            ;;
        mac) : ;; # TODO: brew install --cask virtualbox
    esac

    if ! sudo VBoxManage list extpacks 2>/dev/null | grep -q "Extension Pack"; then
        cd "$TEMP_DIR"
        VBOX_VERSION="$(VBoxManage --version)"
        VBOX_BUILD="$(echo "$VBOX_VERSION" | sed 's/r.*//')"
        VBOX_REV="$(echo "$VBOX_VERSION" | sed 's/^\([0-9.]*\)r\([0-9]*\).*/\2/')"
        wget "https://download.virtualbox.org/virtualbox/${VBOX_BUILD}/Oracle_VirtualBox_Extension_Pack-${VBOX_BUILD}-${VBOX_REV}.vbox-extpack"
        echo y | sudo VBoxManage extpack install "Oracle_VirtualBox_Extension_Pack-${VBOX_BUILD}-${VBOX_REV}.vbox-extpack"
        cd "$PROJECT_DIR"
    fi
}

app_just() {
    step "just"
    pkg_exists just && return
    case "$FAMILY" in
        ubuntu)
            # apt first (Ubuntu ships it); makedeb/mpr isn't in a bare container
            # and isn't worth the extra repo, so fall back to cargo.
            sudo apt install -y just 2>/dev/null || cargo install just
            ;;
        mac) brew install just ;;
    esac
}

# Android Platform Tools (adb/fastboot). No Flathub package exists. On Bazzite
# this lives in the Ubuntu Distrobox, where /dev is shared with the host for
# device access.
app_android_tools() {
    step "android-platform-tools"
    pkg_exists adb && return
    case "$FAMILY" in
        ubuntu) sudo apt install -y android-tools-adb android-tools-fastboot ;;
        mac) brew install --cask android-platform-tools ;;
    esac
}

# OpenCode CLI. Installed to ~/.opencode/bin (the PATH entry the dotfiles add).
# Tracks latest, but never below OPENCODE_MIN_VERSION (MagnetAPI cloud tool loops
# need >= 2.6.7 with the Responses provider). Reinstalls latest only when missing
# or below the floor.
app_opencode() {
    step "opencode"
    local bin="$HOME/.opencode/bin/opencode" cur
    if [ -x "$bin" ]; then
        cur="$("$bin" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
        if [ -n "$cur" ] && [ "$(printf '%s\n%s\n' "$OPENCODE_MIN_VERSION" "$cur" | sort -V | head -1)" = "$OPENCODE_MIN_VERSION" ]; then
            return
        fi
        echo "opencode ${cur:-unknown} below required ${OPENCODE_MIN_VERSION} — installing latest"
    fi
    curl -fsSL https://opencode.ai/install | bash
}

# Bun runtime. The machines worker runs on bun on linux/mac (Windows uses the
# system node >= 22).
app_bun() {
    step "bun"
    pkg_exists bun && return
    curl -fsSL https://bun.sh/install | bash
}

app_aws() {
    step "awscli"
    pkg_exists aws && return
    case "$FAMILY" in
        ubuntu)
            curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "awscliv2.zip"
            unzip awscliv2.zip
            sudo ./aws/install
            ;;
        mac) brew install awscli ;;
    esac
}

app_speedtest() {
    step "speedtest"
    pkg_exists speedtest && return
    case "$FAMILY" in
        # The tarball below is linux-x86_64 only; on mac use the brew formula
        # (same binary name: speedtest). Install audit F8a.
        mac) brew install speedtest-cli ;;
        *)
            curl -s https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-x86_64.tgz | tar xz
            sudo mv speedtest /usr/local/bin/
            ;;
    esac
}

app_sdkman() {
    step "sdkman"
    pkg_exists sdk && return
    curl -s "https://get.sdkman.io" | bash
}

app_openssh() {
    step "openssh-server + ssh-agent"
    sudo apt install openssh-server -y
    sudo systemctl enable ssh
    sudo systemctl start ssh

    trap - ERR
    chmod 600 "$HOME/.ssh/id_rsa" 2>/dev/null || true
    chmod 600 "$HOME/.ssh/id_rsa.pub" 2>/dev/null || true
    eval "$(ssh-agent -s)"
    ssh-add "$HOME/.ssh/id_rsa" 2>/dev/null || true
    trap 'on_fail' ERR
}

app_cron() {
    step "crontab"
    if ! pkg_exists crontab; then
        sudo apt install cron -y
    fi
    sync_system_config
}

# Install host units (Docker<->mount ordering, HA VM autostart, HW NIC tuning)
# and the AppArmor local override, then bring up the fstab mounts BEFORE Docker.
app_system_host_config() {
    step "system: units/apparmor/mounts"
    sync_system_units
    sudo mount -a 2>/dev/null || true
}

# Fleet opencode background service + machines mesh (see sync_opencode_service).
app_opencode_service() {
    step "opencode service"
    sync_opencode_service
}

# Register a pubkey with GitHub — auth + signing, idempotent (skips whatever
# GitHub already has). Match on key type + blob only: `gh ssh-key list` shows
# no comment (the comment is the key's title), so the full .pub line never
# hits. Needs gh + scopes (admin:public_key / admin:ssh_signing_key); gh is
# never auto-authenticated. Args: <pubkey-file> <title>
gh_register_key() {
    local pub="$1" title="$2" gh_list gh_matches
    # Guard: a missing pubkey would make the match below grep for the EMPTY
    # string — which matches every line of the key list and would silently
    # skip registration while reporting success.
    if [ ! -f "$pub" ]; then
        echo "WARN: no pubkey at $pub — cannot register '$title'."
        return 0
    fi
    gh_list="$(gh ssh-key list 2>/dev/null || true)"
    gh_matches="$(grep -F "$(awk '{print $1, $2}' "$pub")" <<< "$gh_list" || true)"
    if ! grep -q authentication <<< "$gh_matches"; then
        ( cd "$HOME" && gh ssh-key add "$pub" --title "$title" ) 2>/dev/null \
            && echo "GitHub: '$title' registered (auth)." \
            || echo "NOTE: auth registration failed for '$title' — 'gh auth refresh -h github.com -s admin:public_key' and re-run, or add it in GitHub settings."
    fi
    if ! grep -q signing <<< "$gh_matches"; then
        ( cd "$HOME" && gh ssh-key add "$pub" --type signing --title "$title (signing)" ) 2>/dev/null \
            && echo "GitHub: '$title' registered (signing)." \
            || echo "NOTE: signing registration failed for '$title' — 'gh auth refresh -h github.com -s admin:ssh_signing_key' and re-run, or add it as a signing key in GitHub settings."
    fi
}

# Fleet mesh identity naming: id_ed25519_mesh everywhere (one key per box,
# content differs). The legacy generic id_ed25519 is renamed IN PLACE — key
# material is preserved, so the mesh pubkey (and every box's trust in it)
# never changes. Returns 0 when a rename happened, 1 otherwise — callers
# capture it with `&&` or `|| true` (a bare call would trip set -e).
# Args: <ssh-dir>
ssh_migrate_mesh_key() {
    local dir="$1"
    if [ ! -f "$dir/id_ed25519_mesh" ] && [ -f "$dir/id_ed25519" ]; then
        mv "$dir/id_ed25519" "$dir/id_ed25519_mesh"
        mv "$dir/id_ed25519.pub" "$dir/id_ed25519_mesh.pub" 2>/dev/null || true
        echo "Renamed $dir/id_ed25519 -> id_ed25519_mesh (fleet mesh standard; key material unchanged)."
        return 0
    fi
    return 1
}

# Point global commit signing at <pubkey>: gpg.format ssh, the commit email
# (arg 2 — OPTIONAL: only our fleet boxes have a known one, FLEET_GIT_EMAIL;
# empty leaves the existing user.email untouched, so an unknown machine's
# identity is never assumed), the key, gpgsign — plus local signature
# verification via ssh_allowed_signers. The Windows host's config is edited
# separately (wsl_outbound_ssh: --file against the Windows gitconfig + its
# own allowed_signers path — a different target, same convention).
ssh_configure_signing() {
    local pub="$1" email="${2:-}"
    local gc=(git -C "$HOME")
    "${gc[@]}" config --global gpg.format ssh
    [ -z "$email" ] || "${gc[@]}" config --global user.email "$email"
    "${gc[@]}" config --global user.signingkey "$pub"
    "${gc[@]}" config --global commit.gpgsign true
    ssh_allowed_signers "$pub"
}

# Write ~/.ssh/allowed_signers and point git at it so SSH signatures verify
# locally. Without it, `git log --show-signature`/`git verify-commit` fail with
# "gpg.ssh.allowedSignersFile needs to be configured". Idempotent. Arg 2
# (optional): the commit email the entry must match — defaults to the global
# user.email; extra accounts pass their own (a GitHub no-reply address, never
# a real one) because the global identity is a different account.
ssh_allowed_signers() {
    local pubkey="$1" email="${2:-}" af="$HOME/.ssh/allowed_signers" em kt kb
    [ -f "$pubkey" ] || return 0
    if [ -n "$email" ]; then
        em="$email"
    else
        em="$(git -C "$HOME" config --global --get user.email 2>/dev/null || true)"
    fi
    [ -n "$em" ] || return 0
    read -r kt kb _ < "$pubkey"
    if grep -qF "$kb" "$af" 2>/dev/null; then
        # Blob already listed — but its email may have drifted (the real ->
        # no-reply switch); repoint the line so local verification keeps
        # matching the new committer email instead of appending a duplicate.
        awk -v blob="$kb" -v em="$em" 'BEGIN{OFS=" "} {if ($3==blob) $1=em; print}' \
            "$af" > "$af.tmp" && mv "$af.tmp" "$af"
    else
        printf '%s %s %s %s\n' "$em" "$kt" "$kb" "$(basename "$pubkey")" >> "$af"
    fi
    chmod 644 "$af" 2>/dev/null || true
    git -C "$HOME" config --global gpg.ssh.allowedSignersFile "$af"
}

# Append the fleet mesh pubkeys (dotfiles/ssh/authorized_keys) to
# ~/.ssh/authorized_keys so every box can reach every other. Append-only:
# local-only entries are never touched. Idempotent. Only on our own listed
# hosts — a random host must not gain fleet access.
sync_authorized_keys() {
    local fleet="$PROJECT_DIR/dotfiles/ssh/authorized_keys"
    [ -f "$fleet" ] || return 0
    is_known_host || return 0
    step "ssh: fleet authorized_keys"
    mkdir -p "$HOME/.ssh"
    local ak="$HOME/.ssh/authorized_keys" line
    touch "$ak"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        case "$line" in \#*) continue ;; esac
        line_present "$line" < "$ak" || printf '%s\n' "$line" >> "$ak"
    done < "$fleet"
    chmod 600 "$ak"
}

# Distribute the gitignored global forbidden-terms list (Art. 7). It can never
# ride git (Tier-2, never committed), so the server holds the canonical copy and
# every fleet box converges to it on dotfilesup. Pull into a temp file and move
# it in, so an unreachable/empty server never leaves a partial or clobbered
# list. Fail-open: a missing list only means the pre-push gate fails closed
# later -- it must never abort the install/converge.
sync_forbidden_terms() {
    local dir="$PROJECT_DIR/dotfiles/fleet"
    local file="$dir/forbidden-terms"
    is_known_host || return 0
    mkdir -p "$dir"
    step "hygiene: forbidden-terms list"
    # Remote path resolves on the SERVER (~ = remote home, expanded there), not
    # the caller's PROJECT_DIR; ~/.scripts is the fleet repo convention.
    if ssh -o ConnectTimeout=8 -o BatchMode=yes "$PISTACHIO_HOST" \
            "cat ~/.scripts/dotfiles/fleet/forbidden-terms" > "$file.tmp" \
            2>/dev/null && [ -s "$file.tmp" ]; then
        mv "$file.tmp" "$file"
        echo "  forbidden-terms: synced from $PISTACHIO_HOST ($(wc -l < "$file") terms)"
    else
        rm -f "$file.tmp"
        if [ -s "$file" ]; then
            echo "  forbidden-terms: $PISTACHIO_HOST unreachable - keeping local copy" >&2
        else
            echo "  forbidden-terms: $PISTACHIO_HOST unreachable - list absent;" \
                "pre-push gate fails closed until synced" >&2
        fi
    fi
}

# Distribute the heal ledger (gitignored; filings happen per host). The
# server (Pistachio) holds the fleet inventory; every box converges at
# dotfilesup — same path as sync_forbidden_terms (ssh pull, tmp+move,
# fail-open). Append-only ledger with unique HEAL ids, so the pull is a
# UNION, not a clobber: local-only entries (filed here, not yet on the
# server) are preserved under a marker; remote entries flow in.
sync_heals_ledger() {
    local dir="$PROJECT_DIR/docs"
    local file="$dir/opencode-heals.md"
    is_known_host || return 0
    mkdir -p "$dir"
    step "hygiene: heal ledger"
    if ssh -o ConnectTimeout=8 -o BatchMode=yes "$PISTACHIO_HOST" \
            "cat ~/.scripts/docs/opencode-heals.md" > "$file.tmp" \
            2>/dev/null && [ -s "$file.tmp" ]; then
        if [ -s "$file" ]; then
            # Preserve local-only entries (union, never clobber filings).
            local missing hdr
            missing="$(comm -23 \
                <(grep '^## \[HEAL-' "$file" | sort) \
                <(grep '^## \[HEAL-' "$file.tmp" | sort))"
            if [ -n "$missing" ]; then
                {
                    echo ""
                    echo "--- local-only entries (filed here, not yet on the server inventory):"
                } >> "$file.tmp"
                while IFS= read -r hdr; do
                    awk -v h="$hdr" '
                        index($0, h) == 1 { p = 1 }
                        p && /^## \[HEAL-/ && index($0, h) != 1 { p = 0 }
                        p { print }
                    ' "$file" >> "$file.tmp"
                done <<< "$missing"
                echo "  heals: preserved $(echo "$missing" | wc -l) local-only entries (not on server)" >&2
            fi
        fi
        mv "$file.tmp" "$file"
        echo "  heals: synced from $PISTACHIO_HOST ($(grep -c '^## \[HEAL-' "$file") entries)"
    else
        rm -f "$file.tmp"
        [ -s "$file" ] && echo "  heals: $PISTACHIO_HOST unreachable - keeping local copy" >&2
    fi
}

# Activate the fleet pre-push hook (Art. 7 gate + convergence trigger,
# setup/hooks/pre-push) in THIS checkout. Idempotent: only writes when the
# value differs. Non-fatal: a failed config write is reported, never aborts
# the install/converge (the gate simply stays inactive until re-run).
ensure_git_hooks() {
    local current
    current="$(git -C "$PROJECT_DIR" config --local core.hooksPath 2>/dev/null || true)"
    if [ "$current" = "setup/hooks" ]; then
        return 0
    fi
    if git -C "$PROJECT_DIR" config --local core.hooksPath setup/hooks; then
        step "hooks: core.hooksPath -> setup/hooks (pre-push gate active)"
    else
        echo "WARNING: could not set core.hooksPath — pre-push gate NOT active" >&2
    fi
}

# Make a fleet WSL box dialable from the LAN -- and so is its Windows host.
# Two networking modes:
#   * mirrored (.wslconfig networkingMode=mirrored): the distro sits directly on
#     the LAN at its own IP (the Windows host's own LAN IP). The distro's sshd
#     is moved to $WSL_SSH_MIRRORED_PORT and the Windows host's own sshd keeps
#     :22, so both nodes are dialable. No portproxy rules are needed -- a netsh
#     portproxy can only reach the Windows stack, never the distro. Any stale
#     NAT-era rules are removed.
#   * NAT: the distro sits behind the Windows host and keeps listening on :22;
#     inbound SSH goes through a netsh portproxy
#     (0.0.0.0:$WSL_SSH_PROXY_PORT -> distro IP:22) plus a firewall allow. The
#     Windows host's sshd also serves :22. All rules persist on the Windows
#     side and survive reboots.
# netsh / New-NetFirewallRule / Set-Service need elevation, so at most one UAC
# prompt is raised -- and only when the Windows-side state actually differs from
# the desired state; if it is declined (or times out) the manual commands are
# printed and the install continues. The distro-side port change is local sudo
# only (no prompt). Both nodes' Host entries are staged (uncommitted) into
# dotfiles/ssh/config in the shape matching the mode so the rest of the fleet
# can dial in after commit + push.
# Idempotent: when the Windows rules and the config entries already match,
# nothing is changed and no prompt is raised.
wsl_inbound_ssh() {
    [[ "$OS" == "wsl" ]] || return 0
    [ -n "$WIN_PS" ] || return 0
    if ! is_known_host; then
        echo "Skipping WSL inbound SSH (host ${HOST:-$(hostname)} is not in env.zsh host lists)"
        return 0
    fi
    step "wsl: inbound ssh"

    local port=$WSL_SSH_PROXY_PORT mport=$WSL_SSH_MIRRORED_PORT
    local nat_ip lan_ip alias win_alias win_pat mode pp_target fw sshd_ok matchblk win_home win_dir ps1 result keyline winkeyline winkey_file dial_ip dial_port i
    nat_ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    if [ -z "$nat_ip" ]; then
        echo "WARN: could not determine the WSL box IP; skipping WSL inbound SSH"
        return 0
    fi
    alias="$(printf '%s' "${HOST:-$(hostname)}" | tr '[:upper:]' '[:lower:]' | cut -d- -f1 | cut -d. -f1)"
    # The Windows host's roster alias is the full (lowercased) machine name --
    # the distro's own alias is only its first segment.
    win_alias="$(printf '%s' "${HOST:-$(hostname)}" | tr '[:upper:]' '[:lower:]' | cut -d. -f1)"
    win_pat="$(printf '%s' "${HOST:-$(hostname)}" | cut -d. -f1)"
    if [ "$win_pat" != "$win_alias" ]; then win_pat="$win_pat $win_alias"; fi
    lan_ip="$("$WIN_PS" -NoProfile -Command 'Get-NetIPAddress -AddressFamily IPv4 | Select-Object -ExpandProperty IPAddress' 2>/dev/null | grep -E '^192\.168\.' | head -1 | tr -d '\r\n')"

    # Mirrored mode: the distro's primary IP is the Windows host's own LAN IP, so it
    # is directly on the LAN. (In NAT mode the distro's IP is a private WSL-NAT
    # address that differs from the host's LAN IP.)
    if [ -n "$lan_ip" ] && [ "$nat_ip" = "$lan_ip" ]; then
        mode="mirrored"
    else
        mode="nat"
    fi

    # Distro side (local sudo only -- no UAC prompt): mirrored mode moves the
    # distro's sshd off :22 (the Windows host keeps it); NAT mode leaves it on
    # :22 and drops the fleet drop-ins that mirrored mode would have added.
    if [ "$mode" = "mirrored" ]; then
        _wsl_distro_ssh_port "$mport"
    else
        _wsl_distro_ssh_port 22
    fi

    # Current Windows-side state (all readable without elevation).
    pp_target="$("$WIN_PS" -NoProfile -Command 'netsh interface portproxy show all' 2>/dev/null | tr -d '\r' | awk -v p="$port" '$2==p {print $3 ":" $4}' || true)"
    fw="$("$WIN_PS" -NoProfile -Command "(Get-NetFirewallRule -DisplayName 'WSL ssh inbound $alias' -ErrorAction SilentlyContinue).Enabled" 2>/dev/null | tr -d '\r\n' || true)"
    sshd_ok="$("$WIN_PS" -NoProfile -Command "\$svc = Get-Service sshd -ErrorAction SilentlyContinue; if (\$svc -and \$svc.Status -eq 'Running' -and \$svc.StartType -eq 'Automatic') { 'True' } else { 'False' }" 2>/dev/null | tr -d '\r\n' || true)"
    # The stock Windows sshd_config redirects key lookup for local administrators
    # to C:\ProgramData\ssh\administrators_authorized_keys, which silently swallows
    # every publickey login by an admin user (password prompt instead). We remove
    # that Match block so the user's ~/.ssh/authorized_keys (the fleet-mesh sync
    # target) is consulted like on every other box.
    matchblk="$("$WIN_PS" -NoProfile -Command "(Select-String -Path \$env:ProgramData\ssh\sshd_config -Pattern 'Match Group administrators' -SimpleMatch -Quiet)" 2>/dev/null | tr -d '\r\n' || true)"

    local need_change="no"
    if [ "$mode" = "mirrored" ] && { [ -n "$pp_target" ] || [ "$fw" = "True" ] || [ "$sshd_ok" != "True" ] || [ "$matchblk" = "True" ]; }; then
        need_change="yes"
    elif [ "$mode" = "nat" ] && { [ "$pp_target" != "$nat_ip:22" ] || [ "$fw" != "True" ] || [ "$sshd_ok" != "True" ] || [ "$matchblk" = "True" ]; }; then
        need_change="yes"
    fi

    if [ "$need_change" = "yes" ]; then
        win_home="$("$WIN_PS" -NoProfile -Command '$HOME' 2>/dev/null | tr -d '\r\n')"
        win_dir="$(printf '%s' "$win_home" | sed 's|\\|/|g; s|^C:/|/mnt/c/|')"
        if [ -z "$win_dir" ] || [ ! -d "$win_dir" ]; then
            echo "WARN: could not resolve the Windows user profile; skipping WSL inbound SSH rules"
            return 0
        fi
        ps1="$win_dir/wsl-inbound-ssh.ps1"
        result="$win_dir/wsl-inbound-ssh-result.txt"
        {
            echo "\$out = Join-Path \$env:USERPROFILE 'wsl-inbound-ssh-result.txt'"
            echo '"start" | Out-File $out'
            echo "netsh interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport=$port 2>\$null | Out-File -Append \$out"
            if [ "$mode" = "nat" ]; then
                echo "netsh interface portproxy add v4tov4 listenaddress=0.0.0.0 listenport=$port connectaddress=$nat_ip connectport=22 2>&1 | Out-File -Append \$out"
            fi
            echo "Remove-NetFirewallRule -DisplayName 'WSL ssh inbound $alias' -ErrorAction SilentlyContinue 2>\$null | Out-File -Append \$out"
            if [ "$mode" = "nat" ]; then
                echo "New-NetFirewallRule -DisplayName 'WSL ssh inbound $alias' -Direction Inbound -Protocol TCP -LocalPort $port -Action Allow 2>&1 | Out-File -Append \$out"
            fi
            # The Windows host is a fleet node too: its own sshd serves :22.
            echo "Set-Service sshd -StartupType Automatic -ErrorAction SilentlyContinue 2>&1 | Out-File -Append \$out"
            echo "Start-Service sshd -ErrorAction SilentlyContinue 2>&1 | Out-File -Append \$out"
            # Drop the stock 'Match Group administrators' block (redirects admin
            # key lookup to a ProgramData file that would never get the mesh).
            echo "\$cfg = Join-Path \$env:ProgramData 'ssh\sshd_config'"
            # Buffer into a variable first: Get-Content $x | Set-Content $x
            # fails on Windows (Set-Content opens the file while Get-Content
            # still holds the read handle).
            echo "if (Select-String -Path \$cfg -Pattern 'Match Group administrators' -SimpleMatch -Quiet) { Stop-Service sshd -ErrorAction SilentlyContinue; Copy-Item \$cfg \"\$cfg.bak\" -Force; \$lines = Get-Content \$cfg | Where-Object { \$_ -notmatch 'Match Group administrators' -and \$_ -notmatch '^[ \t]*AuthorizedKeysFile[ \t]+__PROGRAMDATA__/ssh/administrators_authorized_keys' }; Set-Content \$cfg \$lines; Start-Service sshd -ErrorAction SilentlyContinue 2>&1 | Out-File -Append \$out }"
            # Stash the host pubkey where the distro can read it: the distro cannot
            # keyscan the Windows stack directly (hairpin), and C:\ProgramData\ssh
            # is not user-readable.
            echo "Copy-Item \"\$env:ProgramData\ssh\ssh_host_ed25519_key.pub\" (Join-Path \$env:USERPROFILE 'wsl-inbound-ssh-winkey.txt') -Force -ErrorAction SilentlyContinue"
            echo "if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) { New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH SSH Server (sshd)' -Direction Inbound -Protocol TCP -LocalPort 22 -Action Allow | Out-File -Append \$out }"
            echo '"done" | Out-File $out'
        } > "$ps1"
        rm -f "$result" 2>/dev/null || true
        echo "A UAC prompt will appear on the Windows host (WSL inbound SSH: $mode)..."
        "$WIN_PS" -NoProfile -Command "Start-Process powershell -Verb RunAs -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','${win_home//\\//}/wsl-inbound-ssh.ps1'" 2>/dev/null || true
        for i in $(seq 1 30); do
            [ -s "$result" ] && break
            sleep 3
        done
        rm -f "$ps1" 2>/dev/null || true

        # Re-check the resulting state and report (or print the manual fallback).
        pp_target="$("$WIN_PS" -NoProfile -Command 'netsh interface portproxy show all' 2>/dev/null | tr -d '\r' | awk -v p="$port" '$2==p {print $3 ":" $4}' || true)"
        fw="$("$WIN_PS" -NoProfile -Command "(Get-NetFirewallRule -DisplayName 'WSL ssh inbound $alias' -ErrorAction SilentlyContinue).Enabled" 2>/dev/null | tr -d '\r\n' || true)"
        sshd_ok="$("$WIN_PS" -NoProfile -Command "\$svc = Get-Service sshd -ErrorAction SilentlyContinue; if (\$svc -and \$svc.Status -eq 'Running' -and \$svc.StartType -eq 'Automatic') { 'True' } else { 'False' }" 2>/dev/null | tr -d '\r\n' || true)"
        matchblk="$("$WIN_PS" -NoProfile -Command "(Select-String -Path \$env:ProgramData\ssh\sshd_config -Pattern 'Match Group administrators' -SimpleMatch -Quiet)" 2>/dev/null | tr -d '\r\n' || true)"
        if [ "$mode" = "mirrored" ] && [ -z "$pp_target" ] && [ "$fw" != "True" ] && [ "$sshd_ok" = "True" ] && [ "$matchblk" != "True" ]; then
            echo "WSL inbound SSH: mirrored mode; $alias is dialable at $nat_ip:$mport, the Windows host ($win_alias) at $lan_ip:22 (stale Windows rules removed)."
        elif [ "$mode" = "nat" ] && [ "$pp_target" = "$nat_ip:22" ] && [ "$fw" = "True" ] && [ "$sshd_ok" = "True" ] && [ "$matchblk" != "True" ]; then
            echo "WSL inbound SSH: $alias is now dialable on the Windows host's LAN IP (${lan_ip:-?}) at port $port; the Windows host ($win_alias) at ${lan_ip:-?}:22."
        else
            echo "WARN: WSL inbound SSH not applied as expected (UAC declined or timed out? Log: $result)"
            echo "  Run elevated on the Windows host:"
            if [ "$mode" = "mirrored" ]; then
                echo "    netsh interface portproxy delete v4tov4 listenaddress=0.0.0.0 listenport=$port"
                echo "    powershell: Remove-NetFirewallRule -DisplayName 'WSL ssh inbound $alias'"
            else
                echo "    netsh interface portproxy add v4tov4 listenaddress=0.0.0.0 listenport=$port connectaddress=$nat_ip connectport=22"
                echo "    powershell: New-NetFirewallRule -DisplayName 'WSL ssh inbound $alias' -Direction Inbound -Protocol TCP -LocalPort $port -Action Allow"
            fi
            echo "    powershell: Set-Service sshd -StartupType Automatic; Start-Service sshd"
            echo "    powershell: Stop-Service sshd; \$c = Join-Path \$env:ProgramData 'ssh\sshd_config'; \$l = Get-Content \$c | Where-Object { \$_ -notmatch 'Match Group administrators' -and \$_ -notmatch 'administrators_authorized_keys' }; Set-Content \$c \$l; Start-Service sshd"
        fi

        # Host-key registration lines (the boxes were just (re)applied).
        if [ "$mode" = "mirrored" ]; then dial_ip="$nat_ip"; dial_port="$mport"; else dial_ip="$lan_ip"; dial_port="$port"; fi
        if [ -n "$dial_ip" ]; then
            keyline="$(ssh-keyscan -p "$dial_port" "$dial_ip" 2>/dev/null | grep -v '^#' | head -1 | sed -E 's/^[^,]*,//; s/^[^ ]+ //')"
            if [ -n "$keyline" ]; then
                echo "Register the host key on each fleet box:  echo '$alias $keyline' >> ~/.ssh/known_hosts"
            fi
            # The elevated step above copied the Windows host pubkey (the distro
            # itself cannot reach the Windows stack -- hairpin).
            winkey_file="$win_dir/wsl-inbound-ssh-winkey.txt"
            winkeyline=""
            if [ -f "$winkey_file" ]; then
                winkeyline="$(awk 'NR==1 {print $1, $2}' "$winkey_file" | tr -d '\r')"
            fi
            if [ -n "$winkeyline" ]; then
                echo "Register the Windows host key on each fleet box:  echo '$win_alias $winkeyline' >> ~/.ssh/known_hosts"
            else
                echo "Register the Windows host key on each fleet box -- scan from any OTHER fleet box (the distro cannot reach the Windows stack directly):"
                echo "    ssh-keyscan $lan_ip   # then prepend '$win_alias ' to the key line and append to ~/.ssh/known_hosts"
            fi
        fi
    else
        if [ "$mode" = "mirrored" ]; then
            echo "WSL inbound SSH: mirrored mode; $alias is dialable at $nat_ip:$mport, the Windows host ($win_alias) at $lan_ip:22."
        else
            echo "WSL inbound SSH: portproxy + firewall rule already correct on the Windows host; the Windows host ($win_alias) is dialable at ${lan_ip:-?}:22."
        fi
    fi

    # Stage the roster entries (single source of truth for q(); see AGENTS.md) in
    # the shape matching the mode: mirrored dials the distro at :$mport, NAT via
    # the proxy port; the Windows host is always its LAN IP on the default :22.
    if [ "$mode" = "mirrored" ]; then
        _ensure_ssh_host_entry "$alias" "$nat_ip" "$mport"
    else
        _ensure_ssh_host_entry "$alias" "${lan_ip:-<WINDOWS LAN IP>}" "$port"
    fi
    _ensure_ssh_host_entry "$win_alias" "${lan_ip:-<WINDOWS LAN IP>}" "" "$win_pat"
    return 0
}

# Ensure the WSL distro's sshd listens on $1: mirrored mode moves it to
# $WSL_SSH_MIRRORED_PORT (the Windows host keeps :22); NAT mode passes 22, which
# drops the fleet drop-ins mirrored mode would have added. Both listen styles are
# covered: sshd self-listen (a Port drop-in in sshd_config.d) and Ubuntu's socket
# activation, where ssh.socket's ListenStream wins over sshd_config and needs its
# own drop-in. Local sudo only -- no UAC prompt. Idempotent: services restart only
# when something actually changed.
_wsl_distro_ssh_port() {
    local want="$1" changed="no"
    local dropin="/etc/ssh/sshd_config.d/10-fleet-port.conf"
    local sock="/etc/systemd/system/ssh.socket.d/fleet-port.conf"
    if [ "$want" = "22" ]; then
        if [ -f "$dropin" ] || [ -f "$sock" ]; then
            sudo rm -f "$dropin" "$sock"
            changed="yes"
        fi
    else
        if [ "$(cat "$dropin" 2>/dev/null)" != "Port $want" ]; then
            printf 'Port %s\n' "$want" | sudo tee "$dropin" >/dev/null
            changed="yes"
        fi
        if systemctl is-enabled ssh.socket >/dev/null 2>&1; then
            local want_sock
            want_sock="[Socket]
ListenStream=
ListenStream=0.0.0.0:$want
ListenStream=[::]:$want"
            if [ "$(cat "$sock" 2>/dev/null)" != "$want_sock" ]; then
                printf '%s\n' "$want_sock" | sudo tee "$sock" >/dev/null
                sudo systemctl daemon-reload
                changed="yes"
            fi
        fi
    fi
    if [ "$changed" = "yes" ]; then
        if [ "$want" != "22" ] && systemctl is-active ssh.socket >/dev/null 2>&1; then
            sudo systemctl restart ssh.socket
        fi
        sudo systemctl restart ssh
    fi
    if ! ss -tln 2>/dev/null | grep -qE "[:.]$want( |$)"; then
        echo "WARN: the distro's sshd is not listening on :$want (check 'systemctl status ssh')"
    fi
}

# Ensure the box's Host entry in dotfiles/ssh/config has exactly the given shape, so
# the roster (the single source of truth for q()) always matches the current dial:
#   $1 alias  $2 hostname  $3 port ("" for the default :22)
#   $4 host pattern (optional; defaults to $1 -- pass "Capitalised lowercase"
#      for capitalised names so the roster lists both spelling forms)
# Appends the entry if absent; rewrites it in place if present but a different shape
# (a NAT<->mirrored transition adds or drops the Port line and fixes the HostName).
# Leaves the file untouched when it already matches.
_ensure_ssh_host_entry() {
    local alias="$1" hostname="$2" port="$3" hostpat="${4:-$1}"
    local cfg="$PROJECT_DIR/dotfiles/ssh/config"
    [ -f "$cfg" ] || return 0
    local user tmp
    user="$(id -un)"
    tmp="${cfg}.new"
    if ! awk -v alias="$alias" -v hostpat="$hostpat" -v hostname="$hostname" -v port="$port" -v user="$user" '
        function emit_block() {
            print "Host " hostpat
            print "    HostName " hostname
            if (port != "") print "    Port " port
            print "    User " user
            print "    IdentityFile ~/.ssh/id_ed25519_mesh"
            print "    IdentitiesOnly yes"
            print "    HostKeyAlias " alias
        }
        BEGIN { inside = 0; found = 0 }
        {
            if (inside) {
                if ($0 ~ /^[ \t]/) next
                inside = 0
                emit_block()
            }
            if ($0 ~ /^Host[ \t]/) {
                # The target entry is any Host line listing the alias (a Host line
                # may list several spelling forms of the same box).
                target = 0
                n = split($0, w, /[ \t]+/)
                for (i = 2; i <= n; i++) if (w[i] == alias) target = 1
                if (target) { inside = 1; found = 1; next }
            }
            print $0
        }
        END {
            if (inside) { emit_block() }
            else if (!found) {
                if (NR > 0 && $0 != "") print ""
                emit_block()
            }
        }
    ' "$cfg" > "$tmp"; then
        rm -f "$tmp"
        return 0
    fi
    # cmp (not a command-substitution compare) so trailing-newline structure is
    # preserved byte-for-byte; only move into place when the content truly changed.
    if ! cmp -s "$tmp" "$cfg"; then
        mv "$tmp" "$cfg"
        echo "Updated 'Host $alias' in dotfiles/ssh/config — commit + push so the fleet can dial in."
    else
        rm -f "$tmp"
    fi
    return 0
}

# The Windows user profile as a path usable from the distro (C:\Users\<name> ->
# /mnt/c/Users/<name>); empty if it cannot be resolved.
wsl_win_dir() {
    local h
    h="$("$WIN_PS" -NoProfile -Command '$HOME' 2>/dev/null | tr -d '\r\n')"
    [ -n "$h" ] || return 0
    printf '%s\n' "$h" | sed 's|\\|/|g; s|^C:/|/mnt/c/|'
}

# Make the Windows host itself a fleet ssh client (the WSL distro is just one
# node on it). It gets its own ed25519 identity (one key per node, like every
# box; any pre-existing personal key is left alone), its pubkey staged into the
# shared fleet mesh (dotfiles/ssh/authorized_keys — uncommitted, commit + push
# so the fleet converges and starts accepting it), and the roster config + its
# Include target + merged known_hosts copied over, so PowerShell's ssh dials
# the fleet by name without prompts like the other boxes do. WSL-only and
# local-only (nothing is pushed anywhere; the mesh line takes effect only once
# committed). Idempotent: an existing key/config is left alone and a second run
# changes and prints nothing.
wsl_outbound_ssh() {
    [[ "$OS" == "wsl" ]] || return 0
    [ -n "$WIN_PS" ] || return 0

    local win_dir win_ssh mesh_key git_key mesh cfg cfg_local gh_src gh_dst added changed
    win_dir="$(wsl_win_dir)"
    [ -n "$win_dir" ] && [ -d "$win_dir" ] || return 0
    win_ssh="$win_dir/.ssh"
    mkdir -p "$win_ssh"

    # Own identity for the Windows host: fleet mesh standard name (generated
    # here; ssh-keygen is the only tooling the install guarantees on a WSL
    # box). The legacy generic id_ed25519 is renamed IN PLACE — key material
    # is preserved, so the mesh entry never changes.
    ssh_migrate_mesh_key "$win_ssh" || true
    mesh_key="$win_ssh/id_ed25519_mesh"
    if [ ! -f "$mesh_key" ]; then
        ssh-keygen -t ed25519 -N "" -C "$USER@$(hostname)" -f "$mesh_key" >/dev/null
        echo "Created an ssh identity for the Windows host: $mesh_key"
    fi

    # Register its pubkey in the fleet mesh (staged, like a roster entry).
    mesh="$PROJECT_DIR/dotfiles/ssh/authorized_keys"
    if [ -f "$mesh" ] && ! line_present "$(<"$mesh_key.pub")" < "$mesh"; then
        printf '%s\n' "$(<"$mesh_key.pub")" >> "$mesh"
        echo "Staged the Windows host key in dotfiles/ssh/authorized_keys — commit + push so the fleet accepts it."
    fi

    # GitHub holds GIT keys only (mesh keys are never registered). The Windows
    # host's git identity: id_ed25519_github_margeyshah — generated here like
    # everything else Windows-side. The Windows host is a node in its own
    # right; register auth + signing like every other fleet box. OUR machines
    # only — on an unknown host the account and email are not ours to assume
    # (ssh_git_identity, via --profile sshkeys, asks there); idempotent
    # (skips whatever GitHub already has).
    if is_known_host; then
        git_key="$win_ssh/id_ed25519_github_margeyshah"
        if [ ! -f "$git_key" ]; then
            ssh-keygen -t ed25519 -N "" -C "github:margeyshah@$(hostname)" -f "$git_key" >/dev/null
            echo "Created the Windows host git identity: $git_key"
        fi
        if pkg_exists gh; then
            gh_register_key "$git_key.pub" "$USER@$(hostname) (windows host, git github_margeyshah)"
        fi
    fi

    # Roster config (repo is the single source of truth) + its Include target.
    cfg="$PROJECT_DIR/dotfiles/ssh/config"
    if [ -f "$cfg" ] && ! cmp -s "$cfg" "$win_ssh/config"; then
        cp "$cfg" "$win_ssh/config"
        changed=1
    fi
    cfg_local="$HOME/.ssh/config.local"
    if [ -f "$cfg_local" ] && ! cmp -s "$cfg_local" "$win_ssh/config.local"; then
        cp "$cfg_local" "$win_ssh/config.local"
        changed=1
    fi

    # known_hosts: append the distro's entries the Windows host lacks (a union,
    # so Windows-only entries are never lost) — first dials skip the prompt.
    gh_src="$HOME/.ssh/known_hosts"
    gh_dst="$win_ssh/known_hosts"
    if [ -f "$gh_src" ]; then
        [ -f "$gh_dst" ] || : > "$gh_dst"
        added="$(grep -vxFf "$gh_dst" "$gh_src" 2>/dev/null || true)"
        if [ -n "$added" ]; then
            printf '%s\n' "$added" >> "$gh_dst"
            changed=1
        fi
    fi

    # Reverse mesh: the fleet's pubkeys into the Windows host's authorized_keys,
    # so any fleet box can log into the Windows host too (a union/append-only
    # merge, so Windows-only lines are never lost).
    if [ -f "$mesh" ]; then
        [ -f "$win_ssh/authorized_keys" ] || : > "$win_ssh/authorized_keys"
        added="$(grep -vxFf "$win_ssh/authorized_keys" "$mesh" 2>/dev/null || true)"
        if [ -n "$added" ]; then
            printf '%s\n' "$added" >> "$win_ssh/authorized_keys"
            chmod 600 "$win_ssh/authorized_keys"
            changed=1
        fi
    fi

    # Windows git identity + SSH commit signing — same convention app_ssh()
    # applies on the distro: the GIT identity signs (id_ed25519_github_*), so
    # commits made from PowerShell are signed by the Windows host's own git
    # key (registered with GitHub for signing too). Written with the distro's
    # git via --file, so the Windows global config is edited directly and the
    # distro's own config is never touched. user.name is never set (app_ssh()
    # leaves it alone; neither may this). OUR fleet boxes only: an unknown
    # host has no git key to point at (gpgsign against a missing key would
    # break every commit) and no known commit email.
    if is_known_host; then
        local win_user win_gitconfig win_sign kt kb
        win_user="$(basename "$win_dir")"
        win_gitconfig="$win_dir/.gitconfig"
        win_sign="C:/Users/$win_user/.ssh/id_ed25519_github_margeyshah.pub"
        [ "$(git config --file "$win_gitconfig" --get user.signingkey 2>/dev/null)" = "$win_sign" ] || changed=1
        git config --file "$win_gitconfig" user.email "$FLEET_GIT_EMAIL"
        git config --file "$win_gitconfig" gpg.format ssh
        git config --file "$win_gitconfig" user.signingkey "$win_sign"
        git config --file "$win_gitconfig" commit.gpgsign true
        git config --file "$win_gitconfig" gpg.ssh.allowedSignersFile \
            "C:/Users/$win_user/.ssh/allowed_signers"
        if [ -f "$git_key.pub" ]; then
            read -r kt kb _ < "$git_key.pub"
            grep -qF "$kb" "$win_ssh/allowed_signers" 2>/dev/null \
                || printf '%s %s %s %s\n' "$FLEET_GIT_EMAIL" "$kt" "$kb" "$(basename "$git_key.pub")" \
                    >> "$win_ssh/allowed_signers"
        fi
    fi

    [ -z "$changed" ] || echo "Synced the roster config + known_hosts + fleet mesh + git signing to $win_ssh."
    return 0
}

# Ensure `[experimental] hostAddressLoopback=true` in the Windows host's
# .wslconfig (mirrored networking): without it the Windows host cannot reach the
# distro's listeners (its `opencode serve`, sshd) at the shared LAN IP — the
# "hairpin". Written idempotently; applying it needs a `wsl --shutdown`, which
# the installer does NOT do mid-run, so it only prints a reminder.
wsl_ensure_host_loopback() {
    local win_dir="$1" wslcfg
    wslcfg="$win_dir/.wslconfig"
    if [ -f "$wslcfg" ] && grep -qiE '^[[:space:]]*hostAddressLoopback[[:space:]]*=' "$wslcfg"; then
        return 0
    fi
    if [ -f "$wslcfg" ] && grep -qiE '^\[experimental\]' "$wslcfg"; then
        awk 'BEGIN{done=0} {print} tolower($0) ~ /^\[experimental\]/ && !done {print "hostAddressLoopback=true"; done=1}' \
            "$wslcfg" > "$wslcfg.tmp" && mv "$wslcfg.tmp" "$wslcfg"
    else
        printf '\n[experimental]\nhostAddressLoopback=true\n' >> "$wslcfg"
    fi
    echo "Set hostAddressLoopback=true in .wslconfig — run 'wsl --shutdown' (then reopen the distro) so the Windows host can reach the distro's opencode server."
}

# Provision the Windows host as its own opencode node in TWO parts (owner
# 2026-12-23, refined the same day): (1) CONFIG/AGENT-DEF ASSET SYNC — copy
# the shared config (the CLI and the desktop client both read
# %USERPROFILE%\.config\opencode), the agent defs/commands/skills/plugins, and
# keep the CLI current via npm — ALWAYS on every WSL fleet host regardless of
# the RAM floor: the Windows node runs the OpenCode desktop app for work and
# the desktop client reads the shared local config; these are files — no
# processes, no RAM residency. (2) MACHINE SERVICES — machines.json (for
# the machines worker plugin inside `opencode serve`) — FLOOR-GATED: below
# the RAM floor it stays stopped (RAM/VRAM dedicated to the inference
# engine). service.json and the "OpenCode Serve" logon task are ALWAYS-RUN
# instead (primary LLM host: serve at startup, no worker). The old Startup-chain
# supervisor (lnk -> vbs -> OpenCodeMachine.exe running
# opencode-machine.ps1, which kept serve + the daemon worker up) is
# retired: the plugin runs inside serve, so no supervisor is needed.
# WSL-only, local-only, idempotent.
wsl_outbound_opencode() {
    [[ "$OS" == "wsl" ]] || return 0
    [ -n "$WIN_PS" ] || return 0

    local win_dir cfg_src cfg startup
    win_dir="$(wsl_win_dir)"
    [ -n "$win_dir" ] && [ -d "$win_dir" ] || return 0
    wsl_ensure_host_loopback "$win_dir"
    cfg_src="$PROJECT_DIR/dotfiles/.config/opencode/opencode.json"
    [ -f "$cfg_src" ] || return 0

    # --- ALWAYS-RUN (floor or no floor): config + agent-def asset sync ------
    # Rationale: the Windows host runs the OpenCode desktop app for work; the
    # desktop client reads the shared local config; agent defs must stay in
    # sync with the fleet single source. These are FILES — no processes, no
    # RAM residency — so the RAM floor (a work-allocation rule) does not gate
    # them.

    # Shared config (both the CLI and the desktop client read it) MINUS the
    # dir policies: Windows' directory layout differs, so the Unix-path
    # permissions block is stripped on copy. Agent definitions and
    # structure (slim json, contract, commands, skills, plugins) are shared as-is.
    mkdir -p "$win_dir/.config/opencode"
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$cfg_src" "$win_dir/.config/opencode/opencode.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d.pop("permissions", None)
with open(sys.argv[2], "w", encoding="utf-8") as f:
    json.dump(d, f, indent=2)
    f.write("\n")
PY
    else
        cp -f "$cfg_src" "$win_dir/.config/opencode/opencode.json"
    fi
    local a
    # Use the Ansible-rendered per-host profile when available; the static
    # repository JSON is only the fresh-install fallback.
    if [ -f "$HOME/.config/opencode/oh-my-opencode-slim.json" ]; then
        cp -f "$HOME/.config/opencode/oh-my-opencode-slim.json" "$win_dir/.config/opencode/oh-my-opencode-slim.json"
    elif [ -f "$PROJECT_DIR/dotfiles/.config/opencode/oh-my-opencode-slim.json" ]; then
        cp -f "$PROJECT_DIR/dotfiles/.config/opencode/oh-my-opencode-slim.json" "$win_dir/.config/opencode/oh-my-opencode-slim.json"
    fi
    for a in AGENTS.md; do
        [ -f "$PROJECT_DIR/dotfiles/.config/opencode/$a" ] &&
            cp -f "$PROJECT_DIR/dotfiles/.config/opencode/$a" "$win_dir/.config/opencode/$a"
    done
    [ -f "$HOME/.config/opencode/oh-my-opencode-slim.local.json" ] &&
        cp -f "$HOME/.config/opencode/oh-my-opencode-slim.local.json" "$win_dir/.config/opencode/oh-my-opencode-slim.local.json" || true
    [ -f "$HOME/.config/opencode/oh-my-opencode-slim.json.fleet" ] &&
        cp -f "$HOME/.config/opencode/oh-my-opencode-slim.json.fleet" "$win_dir/.config/opencode/oh-my-opencode-slim.json.fleet" || true
    [ -f "$PROJECT_DIR/ansible/roles/opencode/files/slim-local-merge.py" ] &&
        cp -f "$PROJECT_DIR/ansible/roles/opencode/files/slim-local-merge.py" "$win_dir/.local/bin/slim-local-merge.py" || true
    local d
    for d in commands skills plugins oh-my-opencode-slim; do
        [ -d "$PROJECT_DIR/dotfiles/.config/opencode/$d" ] && {
            mkdir -p "$win_dir/.config/opencode/$d"
            cp -rL "$PROJECT_DIR/dotfiles/.config/opencode/$d/." "$win_dir/.config/opencode/$d/"
        }
    done

    # Keep the CLI current via npm (how the Windows host already installs it).
    "$WIN_PS" -NoProfile -NonInteractive -Command \
        'if (Get-Command npm -ErrorAction SilentlyContinue) { & npm install -g "@opencode/cli@latest" 2>$null | Out-Null }' \
        2>/dev/null || true

    # --- ALWAYS-RUN: serve at startup (primary LLM host, no worker) ---------
    # The Windows node is a primary LLM host: `opencode serve --service`
    # runs at logon regardless of the RAM floor (RAM/VRAM stay with the
    # inference engine, so no machines worker — that stays floor-gated
    # below). serve --service reads service.json; fleet.json role "llm"
    # (same schema as ensure_fleet_config) tells fleet.js there is no
    # worker here. All files/processes here are the serve itself, not a
    # work allocation, so the floor does not gate them.
    cfg="$win_dir/.config/opencode"
    mkdir -p "$cfg"
    # The Windows node's own managed server config (`serve --service`): bind
    # 0.0.0.0 on OPENCODE_WIN_PORT so it can be added as a server in the app;
    # keep its existing password (never rotate) or generate one on first write.
    local wspw="" cors_json="" o
    [ -f "$cfg/service.json" ] && wspw="$(sed -n 's/.*"password"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$cfg/service.json" | head -1)"
    [ -n "$wspw" ] || wspw="$(head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=\n')"
    for o in "${OPENCODE_CORS_ORIGINS[@]}"; do cors_json="${cors_json:+$cors_json,}\"$o\""; done
    printf '{"hostname":"0.0.0.0","port":%s,"password":"%s","cors":[%s]}\n' "$OPENCODE_WIN_PORT" "$wspw" "$cors_json" > "$cfg/service.json"
    # service.json holds the server password — secret; 600 like the Linux twin
    # (ensure_opencode_service_json), install audit F5.
    chmod 600 "$cfg/service.json"
    # fleet.json: role "llm" (new value alongside home|client — fleet.js
    # treats non-client as no worker); home_url/wake_api_url/aliases mirror
    # ensure_fleet_config verbatim (aliases are registry keys, case matters).
    printf '{"role":"llm","home_url":"%s","wake_api_url":"%s","aliases":["element-windows","cashew","Pine","element"],"features":{"machines":true,"wake":true,"guard":true,"attrib":true,"handoff":true,"busy_wait":true,"docs_guard":true,"worker":false}}\n' \
        "$OPENCODE_HOME_URL" "$WAKE_API_URL" > "$cfg/fleet.json"
    chmod 600 "$cfg/fleet.json"
    # "OpenCode Serve" scheduled task: hidden, restart 3x/1min on failure,
    # AtLogOn for the current user (no admin needed). Prefer the
    # desktop-app-bundled CLI (same CLI the app uses), fallback to the npm
    # `opencode` on PATH. Launch via a hidden .vbs (wscript window-style 0)
    # so no console window stays open; always rewrite the .vbs so the CLI
    # path stays current, and skip re-creating the task when action matches.
    "$WIN_PS" -NoProfile -NonInteractive -Command '
        $cli = "$env:LOCALAPPDATA\Programs\OpenCode Rune\opencode-cli.exe"
        if (-not (Test-Path $cli)) { $cli = (Get-Command opencode -ErrorAction SilentlyContinue).Source }
        if (-not $cli) { return }
        $vbs = "$env:USERPROFILE\.config\opencode\OpenCodeServe.vbs"
        @(
            '\''Set sh = CreateObject("WScript.Shell")'\''
            ('\''sh.Run """'\'' + $cli + '\''"" serve --service", 0, False'\'')
        ) | Set-Content -Path $vbs -Encoding ascii
        $existing = Get-ScheduledTask -TaskName "OpenCode Serve" -ErrorAction SilentlyContinue
        if ($existing -and $existing.Actions.Count -gt 0 -and $existing.Actions[0].Execute -eq "wscript.exe" -and $existing.Actions[0].Arguments -eq "//nologo $vbs") { return }
        $action = New-ScheduledTaskAction -Execute "wscript.exe" -Argument "//nologo $vbs"
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
        $settings = New-ScheduledTaskSettingsSet -Hidden -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName "OpenCode Serve" -Action $action -Trigger $trigger -Settings $settings -Force
    ' 2>/dev/null || true

    # --- FLOOR-GATED: machine services ---------------------------------------
    # Owner rule (2026-12-23, refined): an LLM-tier host (always-on OR backup
    # — both tiers) is work-eligible only at/above the RAM floor (>=
    # $LLM_WORK_MIN_FREE_MB raw free — raw free is the metric of record,
    # HEAL-20261217-v4n). Below it only machines.json stays unwritten
    # (RAM/VRAM dedicated to the inference engine) — the config/agent-def
    # assets, service.json and the "OpenCode Serve" task above DID sync, so
    # serve still starts at logon with no worker; the node stays ssh-able
    # (wsl_outbound_ssh is separate) and sleepable (WoL wake on demand).
    # At/above the floor,
    # provision the services like any other box (tier-2 backup hosts included
    # — they are work machines). (Stopping a live Windows supervisor from
    # here would need a new remote-shutdown path — out of scope; the logged
    # skip is the honest below-floor signal.)
    if ! lib_llm_tier_work_allowed; then
        echo "Skipping Windows opencode machines.json provisioning (${HOST:-$(hostname)} is an LLM-tier host below the ${LLM_WORK_MIN_FREE_MB} MB raw-free floor — no work allocation; no worker, but service.json + the OpenCode Serve logon task DID sync, so serve starts at logon)"
        return 0
    fi

    # Plugin mode: no supervisor chain. The machines worker is the
    # machine-worker.js plugin inside `opencode serve --service` (which
    # reads service.json, written always-run above, and the machines.json
    # written next), so the node needs only the two JSON files + the
    # stay-awake pin. service.json/fleet.json and the "OpenCode Serve"
    # task are NOT here — they are always-run above (serve at startup).
    startup="$win_dir/AppData/Roaming/Microsoft/Windows/Start Menu/Programs/Startup"
    printf '{"url":"%s","home":"%s"}\n' "$OPENCODE_HOME_URL" "$OPENCODE_HOME_KEY" > "$cfg/machines.json"
    # machines.json holds the home link key — secret; match the Linux 600
    # convention (install audit F5).
    chmod 600 "$cfg/machines.json"
    # Migration: the old two-loop / supervisor-chain entries + vbs files.
    # Their CHILD processes are NOT killed here — the orchestrator handles
    # the live switchover on the host.
    rm -f "$startup/opencode-serve.vbs" "$startup/opencode-serve.lnk" "$startup/opencode-serve.cmd" \
        "$startup/opencode-machine-worker.vbs" "$startup/opencode-machine-worker.lnk" "$cfg/opencode-machine-worker.vbs" \
        "$startup/OpenCode Server.lnk" "$startup/OpenCode Worker.lnk" \
        "$startup/OpenCode Machine.lnk" "$cfg/OpenCodeMachineHidden.vbs" "$cfg/OpenCodeMachine.exe" \
        "$cfg/opencode-machine.ps1" "$cfg/machine-worker.mjs" \
        "$cfg/OpenCodeServer.vbs" "$cfg/OpenCodeWorker.vbs"

    # Stay up while on AC.
    "$WIN_PS" -NoProfile -NonInteractive -Command 'powercfg /change standby-timeout-ac 0 2>$null' 2>/dev/null || true

    # Clean up the earlier admin-only scheduled task if present. Only
    # "opencode-serve" — the new "OpenCode Serve" logon task (always-run
    # above) must survive; deleting it here would undo the startup serve.
    "$WIN_PS" -NoProfile -NonInteractive -Command \
        'Get-ScheduledTask -TaskName "opencode-serve" -ErrorAction SilentlyContinue | Unregister-ScheduledTask -Confirm:$false -ErrorAction SilentlyContinue' \
        2>/dev/null || true
}

# SSH identity + git commit signing. Key generation and git signing run
# everywhere; the key push to pistachio + GitHub runs only on our own listed
# hosts (see dotfiles/zsh/env.zsh), and gh is never auto-authenticated.
# OS-agnostic (runs on the host for apt/brew and inside the Bazzite Distrobox,
# which shares $HOME), so the key and git config apply everywhere at once.
app_ssh() {
    step "ssh key + git signing"

    # Fleet membership is independent of the signing method, so these run on
    # every pass — before the GPG/SSH branches below. Both no-op on non-fleet
    # hosts (`is_known_host` / `OS == wsl` gates); keeping them out of the
    # signing branch means a box with GPG signing configured still joins the
    # authorized_keys mesh and gets its WSL inbound path.
    sync_authorized_keys
    wsl_inbound_ssh

    # Use `git -C "$HOME"` everywhere: `git config` dies with "Unable to read
    # current working directory" if the caller's cwd has been removed (e.g. a
    # concurrent run's `rm -rf $TEMP_DIR`), which would otherwise abort the
    # install here.
    local gc=(git -C "$HOME")
    local fmt sign_key
    fmt="$("${gc[@]}" config --global --get gpg.format 2>/dev/null || true)"
    sign_key="$("${gc[@]}" config --global --get user.signingkey 2>/dev/null || true)"

    mkdir -p "$HOME/.ssh"
    chmod 700 "$HOME/.ssh"

    # --- Fleet mesh identity: ~/.ssh/id_ed25519_mesh ------------------------
    # Uniform filename on every box (one key per box, content differs). The
    # legacy rename is handled by ssh_migrate_mesh_key (key material
    # preserved). Mesh keys are never registered with GitHub.
    local mesh_renamed="no"
    ssh_migrate_mesh_key "$HOME/.ssh" && mesh_renamed="yes"
    local mesh_key="$HOME/.ssh/id_ed25519_mesh" k legacy="" generated="no"
    if [ ! -f "$mesh_key" ]; then
        # Reuse any other existing identity rather than silently generating
        # a second key. Site/account git keys (id_ed25519_<site>_<account>)
        # are NOT mesh identities and are skipped.
        for k in "$HOME"/.ssh/id_*; do
            case "$k" in
                *.pub) continue ;;
                *id_ed25519_*) continue ;;
            esac
            # A usable identity needs its .pub alongside (mesh staging reads
            # it); a private key without one is not reusable.
            [ -f "$k" ] && [ -f "$k.pub" ] && { legacy="$k"; break; }
        done
        if [ -n "$legacy" ]; then
            echo "NOTE: using $legacy as the mesh identity — the roster config expects ~/.ssh/id_ed25519_mesh; rename it or add an IdentityFile override in ~/.ssh/config.local."
            mesh_key="$legacy"
        else
            if ! pkg_exists ssh-keygen; then
                case "$FAMILY" in
                    ubuntu|bazzite) sudo apt install -y openssh-client ;;
                esac
            fi
            ssh-keygen -t ed25519 -N "" -C "$USER@$(hostname)" -f "$mesh_key"
            generated="yes"
        fi
    fi
    chmod 600 "$mesh_key" 2>/dev/null || true
    chmod 644 "$mesh_key.pub" 2>/dev/null || true

    # Keep the fleet mesh complete: a known box whose key is missing from it
    # (fresh box, or a returning box with a regenerated key) gets it staged —
    # commit + push converges the fleet. Unknown hosts never touch the repo.
    # (sync_authorized_keys + wsl_inbound_ssh already ran at the top of this
    # function, so the staged line lands in ~/.ssh on the next pass.)
    local mesh="$PROJECT_DIR/dotfiles/ssh/authorized_keys"
    if [ -f "$mesh" ] && is_known_host \
            && ! line_present "$(<"$mesh_key.pub")" < "$mesh"; then
        printf '%s\n' "$(<"$mesh_key.pub")" >> "$mesh"
        echo "Staged this box's key in dotfiles/ssh/authorized_keys — commit + push so the fleet accepts it."
    fi

    # A newly generated mesh key reaches Pistachio directly (fresh-box
    # convenience) — only on our own (listed) machines; a random host must
    # never push its key anywhere. The hostname lists live in
    # dotfiles/zsh/env.zsh; gh is never auto-authenticated.
    if [ "$generated" = "yes" ] && is_known_host; then
        trap - ERR
        grep -qF "$PISTACHIO_IP" "$HOME/.ssh/known_hosts" 2>/dev/null \
            || ssh-keyscan -H "$PISTACHIO_IP" >> "$HOME/.ssh/known_hosts" 2>/dev/null || true
        if ! ssh -o BatchMode=yes -o ConnectTimeout=5 \
                "${PISTACHIO_USER}@${PISTACHIO_IP}" true >/dev/null 2>&1; then
            echo "Copying SSH key to ${PISTACHIO_HOST} (${PISTACHIO_USER}@${PISTACHIO_IP}); may prompt for a password..."
            ssh-copy-id -i "$mesh_key.pub" "${PISTACHIO_USER}@${PISTACHIO_IP}" \
                || echo "WARN: could not copy key to ${PISTACHIO_HOST}"
        fi
        trap 'on_fail' ERR
    fi

    # Fleet WSL boxes: make the Windows host a fleet ssh client in its own
    # right (own key + mesh entry + roster config; no-op elsewhere).
    wsl_outbound_ssh

    # --- Git identity: id_ed25519_<site>_<account> (auth + commit signing) --
    # Respect an existing GPG setup — never replace GPG with SSH signing.
    if [ "$fmt" = "openpgp" ]; then
        echo "GPG commit signing already configured; leaving it alone."
        return 0
    fi

    local git_key="" repointed="no"
    if [ -n "$sign_key" ] && [ -f "${sign_key%.pub}" ]; then
        # Keep the configured signing identity (never switch silently).
        git_key="${sign_key%.pub}"
    elif [ -n "$sign_key" ] && [ "$mesh_renamed" = "yes" ] \
            && [ "$(basename "$sign_key")" = "id_ed25519.pub" ]; then
        # The legacy generic key was JUST renamed to the mesh name, so any
        # signing config still pointing at it would dangle — gpgsign=true +
        # missing key breaks EVERY commit. Repoint at the mesh key (same
        # material, still GitHub-registered from the old pass) so signing
        # keeps working until --profile sshkeys switches to a dedicated git
        # key (the old mesh registration then goes to the hygiene sweep).
        git_key="$HOME/.ssh/id_ed25519_mesh"
        repointed="yes"
        echo "Repointed user.signingkey at id_ed25519_mesh (legacy key was renamed; commits stay signed)."
    fi
    if [ -z "$git_key" ]; then
        echo "NOTE: no git signing identity — run 'fresh_install.sh --profile sshkeys' to create one (asks git site + account)."
        return 0
    fi

    # Register the git key with GitHub (auth + signing) so clone/push works
    # and commits show Verified. Our machines only; gh is never
    # auto-authenticated. Skipped when repointed: a mesh key is never NEW
    # registered — its old registration is already there, and a dedicated
    # git key (sshkeys profile) takes over signing afterwards.
    if [ "$repointed" != "yes" ] && is_known_host && pkg_exists gh; then
        gh_register_key "$git_key.pub" "$USER@$(hostname) ($(basename "$git_key"))"
    fi

    # Configure commit signing with the git identity. The commit email is a
    # fleet fact on OUR boxes only (FLEET_GIT_EMAIL); on an unknown machine
    # pass nothing — keep whatever user.email it already has, never assume.
    local fleet_email=""
    is_known_host && fleet_email="$FLEET_GIT_EMAIL"
    ssh_configure_signing "$git_key.pub" "$fleet_email"
}

# List candidate private keys in ~/.ssh and let the user pick one (echoes the
# chosen path on stdout; the list and prompts go to stderr so the caller can
# capture just the path). Skips public keys, config/known_hosts/authorized_keys
# and the fleet mesh identities (id_ed25519_mesh, and the legacy id_ed25519 —
# git keys and mesh identities are separate things). A candidate must be a
# valid UNENCRYPTED private key (ssh-keygen -y proves it without a passphrase
# prompt); anything else is skipped. Returns 1 when there is nothing to pick.
ssh_pick_existing_key() {
    local -a keys=()
    local k i pick
    for k in "$HOME"/.ssh/*; do
        [ -f "$k" ] || continue
        case "$k" in
            *.pub|*config*|*known_hosts*|*authorized_keys*|*allowed_signers*) continue ;;
            */id_ed25519_mesh|*/id_ed25519) continue ;;
        esac
        # A usable identity needs its .pub alongside (registration + signing
        # wiring read it).
        [ -f "${k}.pub" ] || continue
        ssh-keygen -y -f "$k" -P "" >/dev/null 2>&1 && keys+=("$k")
    done
    if [ "${#keys[@]}" -eq 0 ]; then
        echo "No usable existing keys found in ~/.ssh." >&2
        return 1
    fi
    echo "Existing keys:" >&2
    for i in "${!keys[@]}"; do
        printf '  %d) %s\n' "$((i + 1))" "${keys[$i]}" >&2
    done
    read -rp "Pick a key [1-${#keys[@]}]: " pick
    case "$pick" in
        ''|*[!0-9]*) echo "Invalid choice." >&2; return 1 ;;
    esac
    if [ "$pick" -lt 1 ] || [ "$pick" -gt "${#keys[@]}" ]; then
        echo "Out of range." >&2
        return 1
    fi
    printf '%s' "${keys[$((pick - 1))]}"
}

# Git SSH identity setup ('fresh_install.sh --profile sshkeys'). Asks the git
# site + account username; when the convention key id_ed25519_<site>_<account>
# is missing, an INTERACTIVE run chooses between creating a new key and
# wiring up an existing one (e.g. keys made by hand); every non-interactive
# caller (positional args via setup/ssh-account-key.sh, ASSUME_YES, piped
# stdin, other targets) takes the defaults below and never sees a prompt.
# The MAIN account (github.com/margeyshah) gets GitHub registration via the
# local gh + global commit-signing wiring. Any OTHER account gets
# machine-local wiring instead (~/.ssh/config.local alias +
# ~/.gitconfig-<account> + includeIf for repos under ~/projects/<Handle>/) —
# global signing stays on the main identity, and GitHub registration must
# happen AS that account (web UI or 'gh auth login' as it), never via the
# main gh token. Commit email: known fleet boxes use FLEET_GIT_EMAIL; unknown
# machines are asked (never assumed). Never touches the fleet mesh (git keys
# are not fleet identities and are never added to dotfiles/ssh/authorized_keys).
ssh_git_identity() {
    step "ssh: git identity"
    local site account email account_slug site_slug name key src interactive="no"
    # Optional positional args make this non-interactive (setup/ssh-account-key.sh
    # uses them): ssh_git_identity [site] [account] [email]
    site="${1:-}"; account="${2:-}"; email="${3:-}"
    # Prompts run ONLY interactively: a tty that isn't ASSUME_YES. Nothing
    # here can block a non-interactive install (other profiles, ssh-account-key.sh,
    # piped stdin all fall through to the defaults).
    { [ "${ASSUME_YES:-no}" != "yes" ] && [ -t 0 ]; } && interactive="yes"

    if [ -z "$site" ] && [ "$interactive" = "yes" ]; then
        read -rp "Git site (e.g. github.com) [github.com]: " site
    fi
    site="${site:-github.com}"
    if [ -z "$account" ] && [ "$interactive" = "yes" ]; then
        read -rp "Account username [margeyshah]: " account
    fi
    account="${account:-margeyshah}"

    # File-name slugs: github.com -> github; Some-Handle -> some-handle.
    site_slug="$(printf '%s' "${site%%.*}" | tr -c 'a-zA-Z0-9' '-' | sed 's/--*/-/g; s/^-//; s/-$//')"
    account_slug="$(printf '%s' "$account" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9' '-' | sed 's/--*/-/g; s/^-//; s/-$//')"
    name="id_ed25519_${site_slug}_${account_slug}"
    key="$HOME/.ssh/$name"

    mkdir -p "$HOME/.ssh"
    chmod 700 "$HOME/.ssh"
    if [ -f "$key" ]; then
        echo "Using existing $key."
    elif [ "$interactive" = "yes" ]; then
        echo "No $key yet."
        echo "  1) Create a new key for this account"
        echo "  2) Use an existing key you already have"
        read -rp "Choice [1]: " src
        if [ "${src:-1}" = "2" ]; then
            key="$(ssh_pick_existing_key)" || return 0
            echo "Using $key."
        else
            ssh-keygen -t ed25519 -N "" -C "${account}@$(hostname)" -f "$key"
            echo "Created $key."
        fi
    else
        ssh-keygen -t ed25519 -N "" -C "${account}@$(hostname)" -f "$key"
        echo "Created $key."
    fi
    chmod 600 "$key" 2>/dev/null || true
    chmod 644 "$key.pub" 2>/dev/null || true

    if [ "$site" = "github.com" ] && [ "$account" = "margeyshah" ]; then
        # --- Main account: GitHub registration + global signing wiring ---
        if is_known_host && pkg_exists gh; then
            gh_register_key "$key.pub" "$USER@$(hostname) ($(basename "$key"))"
        else
            echo "NOTE: gh not available here — register $key.pub with GitHub manually (auth + signing)."
        fi
        # Commit email: a fleet fact on our boxes; ask on unknown machines —
        # never assume an identity there (empty keeps the existing user.email).
        if [ -z "$email" ]; then
            if is_known_host; then
                email="$FLEET_GIT_EMAIL"
            elif [ "$interactive" = "yes" ]; then
                read -rp "Commit email for $account: " email
            fi
        fi
        ssh_configure_signing "$key.pub" "$email"
        # Git auth over ssh, not http: https URLs for the site become ssh.
        git -C "$HOME" config --global "url.git@${site}:.insteadOf" "https://${site}/"
        echo "Commit signing -> $(basename "$key") (global)."
        echo "Verify: ssh -T git@github.com"
        return 0
    fi

    # --- Extra account: machine-local wiring (nothing is ever committed) ---
    local alias="${site_slug}-${account_slug}"
    # Commit email: on github.com use the account's NO-REPLY address — the
    # real one must not leak into public commit history (GitHub still
    # attributes and verifies noreply to the account). An explicit arg wins;
    # other sites have no noreply convention, so ask.
    if [ -z "$email" ] && [ "$site" = "github.com" ]; then
        local gid api
        # No-reply needs the numeric account id; the public profile API is
        # unauthenticated. `|| true` keeps pipefail+errexit from killing the
        # function when the account 404s or the network is down — the bare
        # username form is the offline fallback (GitHub still attributes it).
        api="$(curl -fsS --max-time 10 "https://api.github.com/users/${account}" 2>/dev/null || true)"
        gid="$(printf '%s' "$api" | sed -n 's/.*"id": *\([0-9]*\).*/\1/p' | head -1)"
        if [ -n "$gid" ]; then
            email="${gid}+${account}@users.noreply.github.com"
        else
            email="${account}@users.noreply.github.com"
        fi
        echo "Commit email: $email (GitHub no-reply — the real address stays out of commits)."
    elif [ -z "$email" ] && [ "$interactive" = "yes" ]; then
        read -rp "Commit email for $account: " email
    fi
    email="${email:-$account}"
    ssh_allowed_signers "$key.pub" "$email"
    local cl="$HOME/.ssh/config.local"
    touch "$cl"; chmod 600 "$cl"
    grep -q "^Host ${alias}\$" "$cl" \
        || printf 'Host %s\n    HostName %s\n    User git\n    IdentityFile ~/.ssh/%s\n    IdentitiesOnly yes\n' \
            "$alias" "$site" "$(basename "$key")" >> "$cl"
    local cf="$HOME/.gitconfig-${account_slug}"
    printf '[user]\n\tname = %s\n\temail = %s\n\tsigningkey = %s\n[gpg]\n\tformat = ssh\n[commit]\n\tgpgsign = true\n[tag]\n\tgpgSign = true\n' \
        "$account" "$email" "$key.pub" > "$cf"
    chmod 600 "$cf"
    local gi="$HOME/.gitconfig"
    touch "$gi"
    grep -q "gitconfig-${account_slug}" "$gi" \
        || printf '\n[includeIf "gitdir:~/projects/%s/"]\n\tpath = ~/.gitconfig-%s\n' "$account" "$account_slug" >> "$gi"
    echo "Wired: Host $alias in ~/.ssh/config.local, $cf, includeIf ~/projects/$account/."
    # Git auth over ssh, not http: https URLs for this account become the alias.
    git -C "$HOME" config --global "url.git@${alias}:.insteadOf" "https://${site}/${account}/"
    echo "Register $key.pub with GitHub AS $account (web UI, or 'gh auth login' as that account, then gh ssh-key add --type signing)."
    echo "Verify: ssh -T git@${alias} (greets $account)"
}

# Audit repo identity/signing consistency across the project tree. Catch the
# wrong-signing-key class (2026-12-14 infnidysk incident): commits authored as
# an extra account but signed with the global main-account key -> GitHub
# renders "Unverified" (key not associated with the author).
#
# READ-ONLY, non-interactive, report-only (always returns 0 — never blocks an
# install; warnings ARE the output). Checks:
#   1. Handle dirs (~/projects/<Dir> whose slug has a ~/.gitconfig-<slug>
#      includeIf file): each repo's EFFECTIVE user.signingkey must equal the
#      account key that file carries, and HEAD must verify via
#      git verify-commit (empty repos skipped).
#   2. Trap scan (ALL repos under ~/projects): a repo-local user.name/email
#      override WITHOUT a repo-local user.signingkey falls through to the
#      GLOBAL signing key whenever no includeIf key engages — the exact
#      pattern that produced the unverified infnidysk commits (repo sat
#      outside its Handle dir). Warn when the effective key == global key.
# Slug derivation matches ssh_git_identity (lowercase; non-alnum -> '-').
ssh_audit_identities() {
    echo "ssh: identity audit"
    local proj="$HOME/projects"
    [ -d "$proj" ] || { echo "  (no ~/projects — nothing to audit)"; return 0; }

    # Handle dirs + the account key each includeIf file carries.
    local -a handles=() exps=()
    local dir base slug cf exp
    for dir in "$proj"/*/; do
        base="$(basename "$dir")"
        slug="$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9' '-' | sed 's/--*/-/g; s/^-//; s/-$//')"
        cf="$HOME/.gitconfig-${slug}"
        [ -f "$cf" ] || continue
        exp="$(git config --file "$cf" --get user.signingkey 2>/dev/null || true)"
        handles+=("$dir")
        exps+=("$exp")
    done

    # Every repo under ~/projects (direct children + one nesting level).
    local -a repos=()
    while IFS= read -r -d '' g; do repos+=("$(dirname "$g")"); done < \
        <(find "$proj" -maxdepth 3 -type d -name .git -print0 2>/dev/null)

    local glob_key repo eff lsign lname lemail handle warned=0 i
    glob_key="$(git config --global --get user.signingkey 2>/dev/null || true)"
    for repo in "${repos[@]}"; do
        # Trap scan — applies everywhere.
        lname="$(git -C "$repo" config --local --get user.name 2>/dev/null || true)"
        lemail="$(git -C "$repo" config --local --get user.email 2>/dev/null || true)"
        lsign="$(git -C "$repo" config --local --get user.signingkey 2>/dev/null || true)"
        eff="$(git -C "$repo" config --get user.signingkey 2>/dev/null || true)"
        if { [ -n "$lname" ] || [ -n "$lemail" ]; } && [ -z "$lsign" ] \
           && [ -n "$glob_key" ] && [ "$eff" = "$glob_key" ]; then
            echo "  WARN trap: $repo — local identity override, no local signingkey; signs with the GLOBAL key"
            warned=$((warned + 1))
        fi
        # Handle-dir repos: strict identity + signature checks.
        local matched=""
        for i in "${!handles[@]}"; do
            case "$repo" in "${handles[$i]}"*) matched="yes"; handle="${exps[$i]}"; break ;; esac
        done
        [ -n "$matched" ] || continue
        if [ -z "$eff" ]; then
            echo "  WARN key: $repo — no effective user.signingkey (includeIf not engaging?)"
            warned=$((warned + 1))
        elif [ -z "$handle" ]; then
            echo "  WARN key: $repo — Handle dir's includeIf carries NO signingkey (repair ~/.gitconfig-<slug>)"
            warned=$((warned + 1))
        elif [ "$eff" != "$handle" ]; then
            echo "  WARN key: $repo — signs with $(basename "$eff") but the dir expects $(basename "$handle")"
            warned=$((warned + 1))
        fi
        if git -C "$repo" rev-parse --verify -q HEAD >/dev/null 2>&1; then
            if ! git -C "$repo" verify-commit HEAD >/dev/null 2>&1; then
                echo "  WARN sig: $repo — HEAD signature does not verify (key/email mismatch?)"
                warned=$((warned + 1))
            fi
        fi
    done

    echo "  audited ${#repos[@]} repos; $warned warning(s)"
    return 0
}

# --- Disney (work Mac) apps ---

app_poetry() {
    step "poetry"
    pkg_exists poetry && return
    brew install poetry
}

app_devx() {
    step "disney: brew taps + tools"
    brew_tap devproductivity/devx-cli git@github.prod.hulu.com:devproductivity/homebrew-devx-cli.git
    brew_tap ced/homebrew-ced git@github.bamtech.co:ced/homebrew-ced.git
    for p in jfrog-cli kubectl awscli gh devx-cli frogger; do
        pkg_exists "$p" || brew install "$p"
    done
}

app_kitty() {
    step "kitty"
    pkg_exists kitty && return
    curl -L https://sw.kovidgoyal.net/kitty/installer.sh | sh /dev/stdin
}

# --- Review toolchain (appdev loop; server hosts) ---
# Mechanical pre-gates for the review stage (docs/opencode-appdev.md). They run
# on the orchestrator/server host as part of the server profile (install_server
# below) — NOT on the mac build targets (D17). Release downloads reuse
# resolve_asset_url() (latest GitHub release asset matching a regex).

# gitleaks: secret scanning (CLI, no license key). GitHub release tarball ->
# ~/.local/bin, the dir init_apps.zsh puts on PATH.
app_gitleaks() {
    step "gitleaks"
    if pkg_exists gitleaks || [ -x "$HOME/.local/bin/gitleaks" ]; then
        return
    fi
    case "$FAMILY" in
        ubuntu)
            local arch url tmp
            case "$(uname -m)" in
                x86_64)  arch="x64" ;;
                aarch64) arch="arm64" ;;
                *) echo "WARN: gitleaks: no release asset for $(uname -m); skipping"; return 0 ;;
            esac
            url="$(resolve_asset_url gitleaks/gitleaks "gitleaks_[0-9.]+_linux_${arch}\.tar\.gz$")"
            [ -n "$url" ] || { echo "WARN: no gitleaks linux_${arch} asset; skipping"; return 0; }
            tmp="$(mktemp -d)"
            curl -fsSL "$url" | tar xz -C "$tmp"
            mkdir -p "$HOME/.local/bin"
            install -m 0755 "$tmp/gitleaks" "$HOME/.local/bin/gitleaks"
            rm -rf "$tmp"
            ;;
        # Honest no-op (install audit F8b): review tooling is server-host only.
        mac) echo "skip gitleaks on mac (review tooling is server-host only)" ;;
    esac
}

# zizmor: GitHub Actions static analyzer (pipx venv; needs python >= 3.11, the
# system python on Ubuntu satisfies it). Idempotency keys off pipx's own list —
# the injected binary (~/.local/bin) may be off PATH in a non-login shell.
app_zizmor() {
    step "zizmor"
    pkg_exists zizmor && return
    case "$FAMILY" in
        ubuntu)
            pkg_exists pipx || sudo apt install -y pipx
            pipx list --short 2>/dev/null | grep -q '^zizmor ' || pipx install zizmor
            ;;
        mac) echo "skip zizmor on mac (review tooling is server-host only)" ;;
    esac
}

# markdownlint-cli: markdown linting for the doc-audit tooling. npm global
# install — user-writable prefix on both nvm and linuxbrew nodes, so no sudo.
# npm comes from the deps tier (nvm installs node; a brew node also qualifies).
app_markdownlint() {
    step "markdownlint"
    pkg_exists markdownlint && return
    case "$FAMILY" in
        ubuntu)
            if ! pkg_exists npm; then
                [ -s "$HOME/.nvm/nvm.sh" ] && . "$HOME/.nvm/nvm.sh" || true
            fi
            # Re-check after sourcing nvm: its bin dir may now be on PATH.
            pkg_exists markdownlint && return
            pkg_exists npm || { echo "WARN: npm not found; skipping markdownlint"; return 0; }
            npm install -g markdownlint-cli
            ;;
        mac) echo "skip markdownlint on mac (review tooling is server-host only)" ;;
    esac
}

# oasdiff: OpenAPI breaking-change detector. NOT a default profile step — the
# design doc scopes it to repos that actually carry OpenAPI specs, so this is a
# guarded helper: run with OASDIFF_INSTALL=yes to opt in (recipe: brew formula
# on mac, GitHub release tarball on linux — one binary, no config).
app_oasdiff() {
    step "oasdiff (opt-in)"
    if [ "${OASDIFF_INSTALL:-}" != "yes" ]; then
        echo "skip oasdiff (opt-in tool; set OASDIFF_INSTALL=yes to install)"
        return 0
    fi
    pkg_exists oasdiff && return
    case "$FAMILY" in
        mac)
            brew install oasdiff
            ;;
        ubuntu)
            local arch url tmp
            case "$(uname -m)" in
                x86_64)  arch="amd64" ;;
                aarch64) arch="arm64" ;;
                *) echo "WARN: oasdiff: no release asset for $(uname -m); skipping"; return 0 ;;
            esac
            url="$(resolve_asset_url oasdiff/oasdiff "oasdiff_[0-9.]+_linux_${arch}\.tar\.gz$")"
            [ -n "$url" ] || { echo "WARN: no oasdiff linux_${arch} asset; skipping"; return 0; }
            tmp="$(mktemp -d)"
            curl -fsSL "$url" | tar xz -C "$tmp"
            mkdir -p "$HOME/.local/bin"
            install -m 0755 "$tmp/oasdiff" "$HOME/.local/bin/oasdiff"
            rm -rf "$tmp"
            ;;
    esac
}

# Rust toolchain presence for the macOS build hosts (D17: mac boxes are the
# native build/test target; D9: Rust for everything possible). macOS-only
# guard — a no-op elsewhere (Linux hosts get rustup via app_cargo in the same
# deps tier). Idempotent: verifies cargo AND rustc (app_cargo only checks
# cargo), installs via rustup when missing or partial.
app_rust_macos() {
    step "rust toolchain (mac build host)"
    [[ "$FAMILY" == "mac" ]] || return 0
    pkg_exists cargo && pkg_exists rustc && return
    curl https://sh.rustup.rs -sSf | sh -s -- -y
    source "$HOME/.cargo/env"
}

# ---------- 8. Profiles (ordered app lists) ----------

# Shared dependency set for every profile, including dotfiles-only. Ordered so
# brew runs first (it provides git on a fresh mac), then everything the
# dotfiles and the nvim config need. Called once per profile from main() via
# dotfile_setup(), which then writes the config. `nvim_config` is absent because
# dotfile_config calls nvim_handroll() itself.
install_deps() {
    install_apps deps \
        base \
        brew \
        rsync \
        zinit \
        coreutils \
        fzf \
        nvim \
        cargo \
        rust_macos \
        luarocks \
        starship \
        zellij \
        pyenv \
        pyenv_version \
        nvm \
        nerd_fonts \
        gh \
        kubectl \
        just \
        opencode \
        opencode_service \
        bun \
        android_tools \
        ssh \
        duf zoxide fd ripgrep xh dog procs dust gping lsd tree_sitter
}

install_desktop() {
    install_apps desktop \
        element vscode rsync neofetch
}

install_server() {
    # Order matters: nfs-common + fstab (via cron) must be in place, then host
    # units/AppArmor/mounts, BEFORE docker starts (docker.service requires the
    # NFS mount units).
    install_apps server \
        cron nfs busybox just sdkman vbox system_host_config kubectl gh speedtest docker openssh \
        gitleaks zizmor markdownlint
}

# Disney = work Mac profile. Only runs its apps when work-profiled.
install_disney() {
    [[ "$PROFILE" == "disney" ]] || return
    install_apps disney \
        poetry devx kitty aws
}

# ---------- 9. Dotfiles ----------

# The managed (source, destination) dotfile pairs — the single list behind both
# the fresh install (dotfile_config) and the update converge
# (ensure_dotfile_links). One "src<TAB>dst" per line; zsh snippets are
# per-file. zellij is desktop-only (same gate as dotfile_config).
# ~/.config/nvim is not listed: nvim_handroll() owns that link.
managed_dotfile_links() {
    local f
    printf '%s\t%s\n' "$PROJECT_DIR/dotfiles/.config/kitty" "$HOME/.config/kitty"
    if is_linux_desktop_host; then
        printf '%s\t%s\n' "$PROJECT_DIR/dotfiles/.config/zellij" "$HOME/.config/zellij"
    fi
    printf '%s\t%s\n' "$PROJECT_DIR/dotfiles/.config/starship.toml" "$HOME/.config/starship.toml"
    # Shared opencode config (no secrets), FLEET hosts only (is_known_host) so a
    # non-fleet device's config is never touched. The server is authoritative and
    # keeps its own caveman-rich config, so it is excluded. Force-takeover (3rd
    # field "1"): adopting the machines setup means this config must overwrite an
    # existing fleet box's opencode.json (backup + replace), not defer to it.
    if is_known_host && ! is_server; then
        printf '%s\t%s\t%s\n' "$PROJECT_DIR/dotfiles/.config/opencode/opencode.json" "$HOME/.config/opencode/opencode.json" 1
    fi
    # Generalized agent pattern (design authority + security reviewer) —
    # user-level oh-my-opencode-slim config. ALL known hosts INCLUDING the
    # server (the exclusion above is opencode.json's own-caveman-config
    # concern; this is a separate additive file — the server's plugin loads
    # via the projects-scope loader, fleet hosts via the npm plugin in the
    # shared opencode.json).
    if is_known_host; then
        printf '%s\t%s\n' "$PROJECT_DIR/dotfiles/.config/opencode/oh-my-opencode-slim.json" "$HOME/.config/opencode/oh-my-opencode-slim.json"
        # Top-level agent-pattern assets (owner decision 2026-12-11): global
        # commands + user skills + the slim designer-append folder. Force
        # takeover on commands/ and skills/ where fleet boxes carry local
        # copies of the caveman family — the repo copies are the consolidated
        # superset; backups land in BACKUP_DIR.
        printf '%s\t%s\t%s\n' "$PROJECT_DIR/dotfiles/.config/opencode/commands" "$HOME/.config/opencode/commands" 1
        printf '%s\t%s\t%s\n' "$PROJECT_DIR/dotfiles/.config/opencode/skills" "$HOME/.config/opencode/skills" 1
        printf '%s\t%s\n' "$PROJECT_DIR/dotfiles/.config/opencode/oh-my-opencode-slim" "$HOME/.config/opencode/oh-my-opencode-slim"
        # Global agent contract (workspace/scratch + output labels/vocabulary)
        # — small always-on layer every session on every known host reads.
        printf '%s\t%s\n' "$PROJECT_DIR/dotfiles/.config/opencode/AGENTS.md" "$HOME/.config/opencode/AGENTS.md"
        # Plugins dir (auto-loaded by OpenCode; basalt-busy-wait lives
        # there). Force-takeover like commands/skills.
        printf '%s\t%s\t%s\n' "$PROJECT_DIR/dotfiles/.config/opencode/plugins" "$HOME/.config/opencode/plugins" 1
    fi
    for f in "$PROJECT_DIR"/dotfiles/zsh/*; do
        printf '%s\t%s\n' "$f" "$HOME/.local/share/zinit/snippets/${f##*/}"
    done
    printf '%s\t%s\n' "$PROJECT_DIR/dotfiles/.zshrc" "$HOME/.zshrc"
    printf '%s\t%s\n' "$PROJECT_DIR/dotfiles/ssh/config" "$HOME/.ssh/config"
}

# zinit copies + compiles local snippets into sibling cache dirs (named after
# the absolute source path, e.g. home--margey--...--snippets/config.zsh) and
# keeps loading those instead of re-reading edits through the symlinks — a bare
# `git pull` can leave a box running months-old snippet code. Clear them so
# updated snippets take effect on the next shell. (-mindepth 1 keeps the
# snippets dir itself, so the symlinks survive; the cache dirs are real dirs,
# the symlinks are not -type d.)
clear_zinit_snippet_cache() {
    find "$HOME/.local/share/zinit/snippets" -mindepth 1 -maxdepth 1 -type d \
        -exec rm -rf {} + 2>/dev/null || true
}

# Converge the managed dotfiles symlinks without destroying anything (the
# --update path). Per managed pair:
#   - link already correct                  -> silent
#   - link missing (file added to the repo) -> create, report
#   - link dangling (file removed/renamed)  -> re-point, report
#   - link pointing elsewhere (a user's)    -> leave, report
#   - REAL file/dir where the link belongs  -> ask (y/N: back up + convert);
#     without a TTY just report. Never destroyed silently — the full profile
#     (menu 4) stays the take-over path for those.
# A pass with nothing to do prints a single confirmation line.
ensure_dotfile_links() {
    step "dotfiles: converge links"
    local src dst ans force added=0 re=0 kept=0
    mkdir -p "$HOME/.config" "$HOME/.local/share/zinit/snippets" "$HOME/.ssh"

    # A third tab field of "1" marks a link the repo must take over even when a
    # real file (or a foreign link) already exists — backup + replace, no prompt.
    while IFS=$'\t' read -r src dst force; do
        [ -e "$src" ] || continue    # no longer in the repo; the sweep below
        mkdir -p "$(dirname "$dst")" 2>/dev/null || true   # parent-safe for file-level links
        if [ -L "$dst" ]; then
            if [ "$(readlink -f "$dst")" = "$(readlink -f "$src")" ]; then
                continue
            elif [ "${force:-0}" = "1" ]; then
                if backup_path "$dst"; then
                    rm -rf "$dst"; link "$src" "$dst"; kept=$((kept+1))
                    echo "Took over $dst with the managed link (backup in ${BACKUP_DIR})."
                else
                    kept=$((kept+1))
                    echo "WARN: backup failed — kept $dst as-is (no takeover)."
                fi
            elif [ ! -e "$dst" ]; then
                link "$src" "$dst"; re=$((re+1))
                echo "Re-linked $dst (its target moved or was removed from the repo)."
            else
                kept=$((kept+1))
                echo "Kept $dst (a local link pointing elsewhere)."
            fi
        elif [ ! -e "$dst" ]; then
            link "$src" "$dst"; added=$((added+1))
            echo "Linked $dst."
        elif [ "${force:-0}" = "1" ]; then
            if backup_path "$dst"; then
                rm -rf "$dst"
                link "$src" "$dst"; kept=$((kept+1))
                echo "Took over $dst with the managed version (backup in ${BACKUP_DIR})."
            else
                kept=$((kept+1))
                echo "WARN: backup failed — kept $dst as-is (no takeover)."
            fi
        elif [ -t 0 ]; then
            read -r -p "Overwrite local $dst with the managed version? [y/N]: " ans
            if [ "$ans" = "y" ] || [ "$ans" = "Y" ]; then
                if backup_path "$dst"; then
                    rm -rf "$dst"
                    link "$src" "$dst"; kept=$((kept+1))
                    echo "Converted $dst to the managed symlink (backup in ${BACKUP_DIR})."
                else
                    kept=$((kept+1))
                    echo "WARN: backup failed — kept $dst as-is (not converted)."
                fi
            else
                kept=$((kept+1))
                echo "Kept local $dst — run the dotfiles profile (menu 4) to take it over."
            fi
        else
            kept=$((kept+1))
            echo "Kept local $dst (a real file, not the managed symlink) — run the dotfiles profile (menu 4) in a terminal to take it over."
        fi
    done < <(managed_dotfile_links)

    clear_opencode_local_config

    # Dangling links for files the repo no longer has. Derived from
    # managed_dotfile_links — the single source of truth for the managed dst
    # list — so a repo-side removal of ANY managed entry (opencode.json, the
    # commands/skills/plugins/oh-my-opencode-slim/AGENTS.md assets, zshrc, ssh
    # config, ...) is pruned here, not just a hand-picked few. A link is managed
    # only when its target is inside the repo; a dangling user link is left alone.
    local l
    while IFS=$'\t' read -r _lsrc l _lforce; do
        [ -n "$l" ] || continue
        [ -L "$l" ] || continue
        [[ "$(readlink "$l")" == "$PROJECT_DIR"/* ]] || continue
        if [ ! -e "$l" ]; then
            rm -f "$l"
            echo "Pruned dangling link $l (removed from the repo)."
            re=$((re+1))
        fi
    done < <(managed_dotfile_links)
    # Snippet links are per-file: a snippet removed from the repo is no longer
    # emitted by the glob above, so sweep the host snippets dir to prune it too.
    for l in "$HOME"/.local/share/zinit/snippets/*; do
        [ -L "$l" ] || continue
        [[ "$(readlink "$l")" == "$PROJECT_DIR"/* ]] || continue
        if [ ! -e "$l" ]; then
            rm -f "$l"
            echo "Pruned dangling link $l (removed from the repo)."
            re=$((re+1))
        fi
    done

    [ $((added + re + kept)) -gt 0 ] || echo "dotfiles: all managed links OK."
    return 0
}

# The --update converge path for an EXISTING box (fresh_install.sh --update /
# dotfilesup): pull the repo, then make the local state match it without the
# destructive fresh-install dance:
#   1. pull          — fast-forward only, tracked tree must be clean (same
#                      gates as the .zshrc lazy check); otherwise named and
#                      nothing is touched.
#   2. links         — ensure_dotfile_links (new linked, removed pruned,
#                      real files asked about).
#   3. deps          — install_deps is idempotent: only NEW deps install.
#   4. nvim          — nvim_handroll (fetch + hard-reset the joermo mirror).
#   5. snippet cache — clear_zinit_snippet_cache (zinit never re-reads through
#                      the symlinks, so new snippet code needs a clear + restart).
# Prints a short summary; the caller restarts the shell.
dotfiles_update() {
    step "update: pull"
    local before after dirty
    before="$(git -C "$PROJECT_DIR" rev-parse --short HEAD 2>/dev/null || echo '?')"
    dirty="$(git -C "$PROJECT_DIR" status --porcelain --untracked-files=no 2>/dev/null || true)"
    if [ -n "$dirty" ]; then
        echo "dotfiles update: local modifications present — not pulling:"
        printf '%s\n' "$dirty" | sed 's/^/    /'
        echo "  Commit them (or 'git -C $PROJECT_DIR checkout -- <file>'), then run 'dotfilesup' again."
        return 1
    fi
    if git -C "$PROJECT_DIR" fetch origin main --quiet 2>/dev/null; then
        if git -C "$PROJECT_DIR" merge-base --is-ancestor HEAD origin/main 2>/dev/null; then
            git -C "$PROJECT_DIR" merge --ff-only --quiet origin/main
        else
            echo "dotfiles update: local commits diverge from origin — rebase them, then run 'dotfilesup' again."
            return 1
        fi
    else
        echo "dotfiles update: could not fetch origin (offline?) — converging the local state only."
    fi
    after="$(git -C "$PROJECT_DIR" rev-parse --short HEAD 2>/dev/null || echo '?')"

    # The box's own sshd must accept the ZELLIJ var (see sshd_acceptenv_zellij)
    # so an ssh from inside a zellij session never starts a nested one.
    sshd_acceptenv_zellij

    local nv_before nv_after
    ensure_dotfile_links

    # Gitignored Tier-2 hygiene list (Art. 7): converge this box to the
    # server's canonical forbidden-terms so the pre-push gate has it.
    sync_forbidden_terms

    # Heal ledger: same server-inventory path (union-preserving pull).
    sync_heals_ledger

    # ...and activate the hook that RUNS the gate in this checkout.
    ensure_git_hooks

    # The Bazzite HOST is brew-only; the apt toolchain lives in the Distrobox,
    # which converges through the in-box re-run (provision_update), like the
    # profile dispatch does.
    if [[ "$FAMILY" != "bazzite" ]] || is_distrobox; then
        install_deps
    fi

    nv_before="$(git -C "$NVIM_HANDROLL_SRC" rev-parse --short HEAD 2>/dev/null || true)"
    nvim_handroll
    nv_after="$(git -C "$NVIM_HANDROLL_SRC" rev-parse --short HEAD 2>/dev/null || true)"
    clear_zinit_snippet_cache

    echo ""
    echo "dotfiles update:"
    if [ "$before" != "$after" ]; then
        echo "  dotfiles: $before -> $after"
        git -C "$PROJECT_DIR" log --reverse --no-decorate --pretty=format:'    %h %s' "$before..$after"
        echo
    else
        echo "  dotfiles: current at $after"
    fi
    if [ -n "$nv_before" ] && [ "$nv_before" != "$nv_after" ]; then
        echo "  nvim config: $nv_before -> $nv_after (takes effect at the next nvim start)"
    elif [ -n "$nv_after" ]; then
        echo "  nvim config: current at $nv_after"
    fi
    return 0
}

# Make this box's sshd accept the ZELLIJ environment variable from fleet ssh
# clients (the roster's `SendEnv ZELLIJ`, dotfiles/ssh/config): a client inside
# a zellij session sends it (zellij sets ZELLIJ in pane env), and the remote
# shell's auto-start (init_apps.zsh) then skips starting a nested zellij.
# OpenSSH only accepts what its AcceptEnv lists. Drop-in on boxes whose
# sshd_config includes sshd_config.d, extend-or-append in the main config
# otherwise (never a bare second AcceptEnv line — OpenSSH keeps the LAST one,
# so an added line would drop the box's existing accepted vars). Known fleet
# hosts only; best-effort: a box that cannot take it (no sshd, no sudo, reload
# unsupported) degrades to today's nesting behaviour, never worse. Idempotent:
# the service is reloaded only when the config actually changed (SIGHUP reload
# re-reads the config without dropping active sessions).
sshd_acceptenv_zellij() {
    is_known_host || return 0
    local cfg=/etc/ssh/sshd_config
    [ -f "$cfg" ] || return 0
    grep -qE '^[[:space:]]*AcceptEnv[[:space:]].*\bZELLIJ\b' "$cfg" 2>/dev/null && return 0

    local changed="no" dropin=/etc/ssh/sshd_config.d/60-fleet-acceptenv.conf
    if grep -qE '^[[:space:]]*Include[[:space:]].*sshd_config\.d' "$cfg" 2>/dev/null; then
        if [ ! -f "$dropin" ] || [ "$(cat "$dropin" 2>/dev/null)" != "AcceptEnv ZELLIJ" ]; then
            printf 'AcceptEnv ZELLIJ\n' | sudo tee "$dropin" >/dev/null
            changed="yes"
        fi
    else
        local tmp
        tmp="$(mktemp)"
        if grep -qE '^[[:space:]]*AcceptEnv[[:space:]]' "$cfg" 2>/dev/null; then
            # Extend the existing line (cross-platform: no sed -i).
            awk '/^AcceptEnv / && !done { print $0 " ZELLIJ"; done=1; next } { print }' \
                "$cfg" > "$tmp"
        else
            cat "$cfg" > "$tmp"
            printf 'AcceptEnv ZELLIJ\n' >> "$tmp"
        fi
        sudo cp "$tmp" "$cfg"
        rm -f "$tmp"
        changed="yes"
    fi
    if [ "$changed" = "yes" ]; then
        echo "sshd: AcceptEnv ZELLIJ enabled (no nested zellij over ssh)."
        # Best-effort: SIGHUP reload re-reads the config, active sessions survive.
        systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null \
            || echo "NOTE: could not reload sshd — the setting applies at its next restart."
    fi
    return 0
}

# Pull the nvim-handroll config from joermo/dotfiles and symlink it to ~/.config/nvim.
nvim_handroll() {
    if [ ! -d "$NVIM_HANDROLL_SRC/.git" ]; then
        rm -rf "$NVIM_HANDROLL_SRC"
        git clone --depth 1 "$NVIM_HANDROLL_REPO" "$NVIM_HANDROLL_SRC"
    else
        # Fetch + hard reset instead of `git pull`: this is a shallow, read-only
        # mirror of someone else's repo, and `git pull` aborts with "divergent
        # branches" whenever the local shallow clone and origin have both moved
        # (or a plugin bumped lazy-lock.json locally).
        git -C "$NVIM_HANDROLL_SRC" fetch --depth 1 origin
        git -C "$NVIM_HANDROLL_SRC" reset --hard origin/main
        git -C "$NVIM_HANDROLL_SRC" clean -fdq
    fi
    mkdir -p "$HOME/.config"
    rm -rf "$HOME/.config/nvim"
    ln -sfn "$NVIM_HANDROLL_SRC/nvim-handroll" "$HOME/.config/nvim"
}

# Sync the repo-managed fstab lines, deduping existing ones. The family file
# (setup/etc/fstab.<FAMILY>) REPLACES the base file when present: Bazzite's
# ostree / is read-only, so its mounts live under /var/mnt while the base
# file's /mnt paths assume a writable root. Creates missing mount points and
# reloads the generator so the units arm; the actual mount is left to unit
# semantics (boot pull-in, or x-systemd.automount on access) and to callers
# that need an eager mount (app_system_host_config runs mount -a).
sync_fstab() {
    step "system: fstab"
    # Drop deprecated mount lines (renamed mount points) before re-adding.
    if [ -f /etc/fstab ]; then
        sudo sed -i '/\/disks\/pistachio\//d' /etc/fstab
    fi
    local f line mnt
    f="$PROJECT_DIR/setup/etc/fstab.$FAMILY"
    [ -f "$f" ] || f="$PROJECT_DIR/setup/etc/fstab"
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        append_if_missing "$line" /etc/fstab
        # Ensure the mount point exists (field 2; skip device fields like 'none').
        mnt="$(awk '{ print $2 }' <<<"$line")"
        if [[ "$mnt" == /* ]]; then
            sudo mkdir -p "$mnt"
        fi
    done < "$f"
    sudo systemctl daemon-reload
}

# Sync system config (fstab + crontabs) from the repo, deduping existing lines.
sync_system_config() {
    sync_fstab

    step "system: crontab (root)"
    local root_file
    root_file="$(sudo crontab -l -u root 2>/dev/null || true)"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        line_present "$line" <<<"$root_file" || root_file+=$'\n'"$line"
    done < "$PROJECT_DIR/setup/cron/root"
    printf '%s\n' "$root_file" | sudo crontab -u root -

    step "system: crontab (margey)"
    local cur_user
    cur_user="$(id -un)"
    local user_file
    user_file="$(sudo crontab -l -u "$cur_user" 2>/dev/null || true)"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        line_present "$line" <<<"$user_file" || user_file+=$'\n'"$line"
    done < "$PROJECT_DIR/setup/cron/margey"
    printf '%s\n' "$user_file" | sudo crontab -u "$cur_user" -

    step "system: sysctl.d"
    local f
    for f in "$PROJECT_DIR"/setup/etc/sysctl.d/*.conf; do
        [ -e "$f" ] || continue
        install_system_file "$f" "/etc/sysctl.d/$(basename "$f")"
    done
    sudo sysctl --system >/dev/null
}

# install_system_file <src> <dst> — idempotent copy of a repo-managed system file.
install_system_file() {
    local src="$1" dst="$2"
    [ -f "$src" ] || return 0
    sudo install -D -m 0644 "$src" "$dst"
}

# Install and enable host systemd units + the AppArmor fusermount3 local
# override. Gated per host: server units, plus pistachio-only HW tuning.
sync_system_units() {
    load_host_lists || true
    local src="$PROJECT_DIR/setup/systemd"
    if is_server; then
        install_system_file "$src/docker.service.d/override.conf" \
            /etc/systemd/system/docker.service.d/override.conf
        install_system_file "$src/HOMEASSISTANTVM.service" \
            /etc/systemd/system/HOMEASSISTANTVM.service
        sudo systemctl enable HOMEASSISTANTVM.service
        install_system_file "$PROJECT_DIR/setup/apparmor/fusermount3" \
            /etc/apparmor.d/local/fusermount3
        sudo apparmor_parser -r /etc/apparmor.d/fusermount3 2>/dev/null || true
    fi
    if is_pistachio; then
        install_system_file "$src/disable-nic-offload-eno1.service" \
            /etc/systemd/system/disable-nic-offload-eno1.service
        sudo systemctl enable disable-nic-offload-eno1.service
    fi
    sudo systemctl daemon-reload
}

# ---------- OpenCode background service (systemd --user / launchd) ----------
# Runs the fleet's opencode as a kept-alive background service that joins the
# machines mesh. Linux/WSL use a systemd --user unit; macOS a plain launchd
# agent — no caffeinate wrap: worker Macs sleep by design (WoL wake on
# demand); a Distrobox shares $HOME but has no user systemd, so it is
# config-only (a paired box auto-connects when opencode runs there).

install_user_unit() {
    local src=$1 dst=$2
    [ -f "$src" ] || return 0
    install -D -m 0644 "$src" "$dst"
}

# Render __HOME__ in a launchd plist template and install it 0644.
install_launch_agent() {
    local src=$1 dst=$2 tmp
    [ -f "$src" ] || return 0
    mkdir -p "$(dirname "$dst")"
    tmp="$(mktemp)"
    sed "s|__HOME__|${HOME}|g" "$src" > "$tmp"
    install -m 0644 "$tmp" "$dst"
    rm -f "$tmp"
}

# The server's Basic password, from the docker repo secret
# ~/docker/secrets/<OPENCODE_SECRET_NAME> = base64("opencode:<password>").
# Empty when the secret is absent (clients need no password).
opencode_password_from_secret() {
    local path="$HOME/docker/secrets/${OPENCODE_SECRET_NAME}"
    sudo test -f "$path" 2>/dev/null || return 0
    sudo cat "$path" 2>/dev/null | tr -d '\n' | base64 -d 2>/dev/null | sed 's/^opencode://'
}

# Write ~/.config/opencode/serve.env: the machines flag always, the server
# password when derivable. Managed (rewritten only when it differs), so it never
# rotates and stays in sync with the Traefik secret.
# FLEET_WORKER_PLUGIN=1 (machines worker as a plugin inside `serve`, not a
# daemon unit): this function is called only from sync_opencode_service's
# Linux path, after configure_opencode_worker and only past the known-host,
# Distrobox and LLM-tier RAM-floor gates — the same condition that applies
# the worker install — so the flag needs no extra gate here. (macOS serves
# from its launchd plist's own EnvironmentVariables, not serve.env.)
# BACKSTOP_TOUCH (fleet-keep-awake.sh's worker-activity file — rewritten by
# the plugin on every inbound message) rides the same caller condition,
# except is_server hosts (Pistachio, the machines home — no worker, role
# "home"): the below-floor early return never reaches this function either.
ensure_opencode_serve_env() {
    local envf="$HOME/.config/opencode/serve.env" tmp pw
    pw="$(opencode_password_from_secret)"
    tmp="$(mktemp)"
    {
        echo "# Managed by fresh_install.sh -- do not edit."
        echo "OPENCODE_FLAGS=${OPENCODE_MACHINES_FLAG}"
        echo "FLEET_WORKER_PLUGIN=1"
        if ! is_server 2>/dev/null; then
            echo "BACKSTOP_TOUCH=$HOME/.local/state/opencode/worker-activity"
        fi
        [ -n "$pw" ] && echo "OPENCODE_SERVER_PASSWORD=${pw}"
        # Manual, per-host (never committed): keep a MAGNET_API_KEY line
        # from the previous serve.env across managed rewrites.
        if [ -f "$envf" ]; then grep '^MAGNET_API_KEY=' "$envf" || true; fi
    } > "$tmp"
    mkdir -p "$(dirname "$envf")"
    if [ ! -f "$envf" ] || ! cmp -s "$tmp" "$envf"; then
        install -m 600 "$tmp" "$envf"
    fi
    rm -f "$tmp"
}

# Write ~/.config/opencode/service.json, which `serve --service` reads
# (hostname/port/password). Managed (rewritten only when it differs), chmod 600.
# Every fleet host binds 0.0.0.0 so it can be reached as a server: the server on
# OPENCODE_PORT for Traefik + the peers, and each peer on OPENCODE_PORT too so it
# can be added in the OpenCode app (Settings > Servers). Password: the server
# derives it from the docker secret; a peer keeps its existing one (never
# rotates) or gets one generated on first write.
ensure_opencode_service_json() {
    is_known_host || return 0
    local pw f tmp
    f="$HOME/.config/opencode/service.json"
    tmp="$(mktemp)"
    pw="$(opencode_password_from_secret)"
    if [ -z "$pw" ] && [ -f "$f" ]; then
        pw="$(sed -n 's/.*"password"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$f" | head -1)"
    fi
    if [ -z "$pw" ]; then
        pw="$(head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=\n')"
    fi
    [ -n "$pw" ] || return 0
    local cors_json="" o
    for o in "${OPENCODE_CORS_ORIGINS[@]}"; do cors_json="${cors_json:+$cors_json,}\"$o\""; done
    printf '{"hostname":"0.0.0.0","port":%s,"password":"%s","cors":[%s]}\n' "$OPENCODE_PORT" "$pw" "$cors_json" > "$tmp"
    mkdir -p "$(dirname "$f")"
    if [ ! -f "$f" ] || ! cmp -s "$tmp" "$f"; then
        install -m 600 "$tmp" "$f"
    fi
    rm -f "$tmp"
}

# Write ~/.config/opencode/fleet.json: the one managed plugin config file
# fleet.js reads at setup() (env > fleet.json > hardcoded defaults).
# Managed (rewritten only when it differs), chmod 600, like service.json.
# $1 role: "client" when the worker install applies (called right after
# configure_opencode_worker, past the known-host/Distrobox/LLM-floor gates),
# "home" otherwise (serve hosts without a running worker, e.g. the LLM-tier
# below-floor early return). is_server hosts (Pistachio, HOSTS_SERVER) are
# always "home" — the machines home itself. Schema:
#   {role, home_url, wake_api_url, aliases[], features{}}
# features: all true except worker (worker stays env-gated via
# FLEET_WORKER_PLUGIN=1 in serve.env, written by ensure_opencode_serve_env).
# aliases: mirror of ~/docker/stacks/wake-api/registry.json keys, verbatim
# (case matters: "Pine") — static here because Windows hosts get config
# COPIES without ~/docker, so the registry is not read at runtime.
ensure_fleet_config() {
    is_known_host || return 0
    local role="${1:-home}"
    case "$role" in home|client) ;; *) role=home ;; esac
    if is_server 2>/dev/null; then role=home; fi
    local f tmp
    f="$HOME/.config/opencode/fleet.json"
    tmp="$(mktemp)"
    printf '{"role":"%s","home_url":"%s","wake_api_url":"%s","aliases":["element-windows","cashew","Pine","element"],"features":{"machines":true,"wake":true,"guard":true,"attrib":true,"handoff":true,"busy_wait":true,"docs_guard":true,"worker":false}}\n' \
        "$role" "$OPENCODE_HOME_URL" "$WAKE_API_URL" > "$tmp"
    mkdir -p "$(dirname "$f")"
    if [ ! -f "$f" ] || ! cmp -s "$tmp" "$f"; then
        install -m 600 "$tmp" "$f"
    fi
    rm -f "$tmp"
}

# Adopting the shared opencode config means a box must not keep a stale local
# commands/skills/plugins set (e.g. a copy of the server's caveman setup). Back
# them up and remove them; per-box state (service.json/cli.json) is left alone.
# The server is authoritative (and a Distrobox shares the host's $HOME), so both
# are excluded via is_server.
clear_opencode_local_config() {
    is_known_host || return 0
    is_server && return 0
    local oc="$HOME/.config/opencode" d target
    for d in commands skills plugins; do
        [ -e "$oc/$d" ] || continue
        # A managed symlink (target inside the repo) IS the desired state —
        # ensure_dotfile_links just (re)created it. Only clear a stale REAL
        # copy or a foreign link; never the managed link itself.
        if [ -L "$oc/$d" ]; then
            target="$(readlink "$oc/$d")"
            [[ "$target" == "$PROJECT_DIR"/* ]] && continue
        fi
        if backup_path "$oc/$d"; then
            rm -rf "$oc/$d"
            echo "Cleared local $oc/$d (backup in ${BACKUP_DIR})."
        else
            echo "WARN: backup failed — kept local $oc/$d (not cleared)."
        fi
    done
}

# Host-config half (no step). Skipped inside a Distrobox and on hosts without a
# user systemd, so it degrades cleanly where it does not apply.
# Write machines.json for the machines worker plugin (makes a paired peer
# `online`); the Windows twin is written by wsl_outbound_opencode.
# NOTE (owner rule 2026-12-23): a tier-2 LLM+work host BELOW the RAM floor
# never reaches this function — sync_opencode_service stops + disables the
# services and returns early; its queued/pending work is handed off to the
# HOSTS_WORK_HANDOFF targets there (not dropped; see
# docs/opencode-machines.md §Work handoff). At/above the floor it provisions
# like any work host (tier-2 hosts are work machines FIRST).
configure_opencode_worker() {
    # Plugin mode (Pass 2, machines-plugin): the worker is the
    # dotfiles/.config/opencode/plugins/machine-worker.js plugin inside
    # `opencode serve` (FLEET_WORKER_PLUGIN=1 in serve.env, written by
    # ensure_opencode_serve_env), so this function only writes the
    # machines.json the plugin reads. The daemon worker
    # (setup/opencode/machine-worker.mjs, systemd --user / launchd unit)
    # is retired for hosts — the .mjs file itself stays for container
    # workers (setup/opencode/container-worker/entrypoint.sh execs it
    # directly). Pre-existing installed units are left alone here (no
    # stop/disable on converge); stop/disable them once at switchover so
    # daemon + plugin do not flap the one peer key.
    local cfg="$HOME/.config/opencode"
    mkdir -p "$cfg"
    printf '{"url":"%s","home":"%s"}\n' "$OPENCODE_HOME_URL" "$OPENCODE_HOME_KEY" > "$cfg/machines.json"
    # machines.json holds the home link key — secret; 600 like service.json
    # (install audit F5), not the old world-readable 644.
    chmod 600 "$cfg/machines.json"
}

# Container machine worker (opt-in per host): set OC_CONTAINER_WORKER=<name>
# in the target's install env + a container runtime (container/podman/docker)
# must be present. Idempotent provisioning (seed/image/unit/backstop) via
# setup/opencode/container-worker/provision.sh; PAIRING stays a separate
# orchestrator step (short-TTL join string — provision prints the next-step
# commands). Degrades to a clean no-op with no runtime/name (AGENTS.md rule).
configure_opencode_container_worker() {
    [ -n "${OC_CONTAINER_WORKER:-}" ] || return 0
    is_known_host || return 0
    local prov="$PROJECT_DIR/setup/opencode/container-worker/provision.sh"
    if [ ! -f "$prov" ]; then
        echo "WARN: OC_CONTAINER_WORKER=$OC_CONTAINER_WORKER but provision.sh is missing"
        return 0
    fi
    if ! "$prov" --name "$OC_CONTAINER_WORKER"; then
        echo "WARN: container-worker provisioning failed (non-fatal; rerun: provision.sh --name $OC_CONTAINER_WORKER)"
    fi
}

sync_opencode_service() {
    # Fleet-only: never install a background mesh service on a non-fleet device.
    is_known_host || return 0
    if is_distrobox; then
        echo "skip opencode service (inside a Distrobox; config-only, auto-connects when used)"
        return 0
    fi
    # LLM-tier state file (owner 2026-12-23 — the fleet-handoff plugin's
    # seam): the host-side policy writer runs on converge too, for immediacy
    # between the fleet-gpu-policy timer's 60 s ticks. Non-LLM-tier hosts
    # are a clean no-op inside the script (the state file describes the
    # LLM-tier policy surface only).
    if [ -f "$PROJECT_DIR/setup/gpu/write-llm-tier-state.sh" ]; then
        bash "$PROJECT_DIR/setup/gpu/write-llm-tier-state.sh" >/dev/null 2>&1 || true
    fi
    # Fleet WSL boxes: the Windows host is its own opencode node too. Owner
    # 2026-12-23 refinement: the call sits ABOVE the floor gate — the
    # config/agent-def asset sync inside is files-only (the desktop app reads
    # the shared local config) and must run on every fleet host regardless of
    # the RAM floor; only the machine-services half is floor-gated, inside
    # wsl_outbound_opencode. (No-op on non-WSL hosts.)
    wsl_outbound_opencode
    # Owner rule (2026-12-23): an LLM-tier host (always-on OR backup — both
    # tiers) is work-eligible only at/above the RAM floor (>=
    # $LLM_WORK_MIN_FREE_MB raw free). Below it: stop the machine services
    # (worker + serve) and disable them so they stay stopped across reboots —
    # skip the re-enable/restart provisioning below entirely. At/above the
    # floor (or not an LLM-tier host): normal provisioning — cashew
    # (HOSTS_LLM_PRIMARY + HOSTS_LINUX) gets the full machine install once
    # its RAM clears the floor; tier-2 backup hosts are work machines and get
    # the same full install at/above the floor. (systemctl --user is a
    # no-op-safe best effort: hosts without user systemd simply keep no
    # units; no LLM host is a mac today.)
    if lib_llm_tier_stop_services; then
        echo "LLM-tier host below the ${LLM_WORK_MIN_FREE_MB} MB raw-free floor — stopping opencode machine services (worker + serve), skipping re-enable"
        systemctl --user stop opencode-machine-worker.service opencode-serve.service 2>/dev/null || true
        systemctl --user disable opencode-machine-worker.service opencode-serve.service 2>/dev/null || true
        # Owner rule (2026-12-23): a tier-2 LLM+work host below the floor must
        # NOT drop its queued/pending machine work — hand it off to the
        # work-handoff targets. No live queue exists in the repo, so this is
        # the honest signal: the operator/orchestrator dispatches pending work
        # to the target list (docs/opencode-machines.md §Work handoff).
        # Tier-1 hosts never hand off (behavior unchanged: no new work
        # allocation below the floor).
        if lib_should_handoff_work; then
            local handoff_targets
            handoff_targets="$(lib_work_handoff_targets | tr '\n' ' ')"
            echo "tier-2 LLM+work host below floor — hand off queued/pending machine work to: ${handoff_targets:-<no HOSTS_WORK_HANDOFF targets configured>} (not dropped; docs/opencode-machines.md §Work handoff)"
        fi
        # Worker stopped below the floor — fleet.json role is "home" (serve
        # host without a running worker) until the next above-floor converge.
        ensure_fleet_config home
        return 0
    fi
    # Worker plugin config (machines.json; makes a paired peer online) on linux/wsl/mac.
    configure_opencode_worker
    # Managed fleet.json, client role: same condition as configure_opencode_worker.
    ensure_fleet_config client
    # Container worker (opt-in via OC_CONTAINER_WORKER; no-op unset).
    configure_opencode_container_worker
    if [[ "$FAMILY" == "mac" ]]; then
        local plist="$HOME/Library/LaunchAgents/com.margeyshah.opencode-serve.plist"
        install_launch_agent "$PROJECT_DIR/setup/launchd/com.margeyshah.opencode-serve.plist" "$plist"
        ensure_opencode_service_json
        # Desktop-app reconciliation (Pine incident 2026-12-24; class:
        # docs/opencode-heals.md HEAL-20261216-mfh): the OpenCode desktop app
        # spawns its BUNDLED CLI (rune-opencode.stable/cli/<ver>/opencode-cli
        # serve --service) which binds the managed port from service.json; the
        # launchd agent's binary then exits 0 on the busy port and KeepAlive
        # crash-loops every ~10 s (10k+ restarts on Pine before the fix). The
        # MANAGED agent owns the port: stop a holder that is NOT the managed
        # binary before bootstrapping. The desktop app should connect to the
        # managed server (Settings > Servers), not run its own.
        local oc_port oc_pid oc_holder
        oc_port="$(python3 -c 'import json,os; print(json.load(open(os.path.expanduser("~/.config/opencode/service.json"))).get("port", 4096))' 2>/dev/null || echo 4096)"
        oc_pid="$(lsof -nP -tiTCP:"$oc_port" -sTCP:LISTEN 2>/dev/null | head -1)"
        if [[ -n "$oc_pid" ]]; then
            oc_holder="$(ps -o command= -p "$oc_pid" 2>/dev/null)"
            if [[ "$oc_holder" != *"$HOME/.opencode/bin/opencode"* ]]; then
                echo "desktop-app CLI holding :$oc_port ($oc_holder) — stopping it so the managed launchd agent owns the port"
                kill "$oc_pid" 2>/dev/null || true
                sleep 2
            fi
        fi
        launchctl bootout "gui/$(id -u)/com.margeyshah.opencode-serve" 2>/dev/null || true
        launchctl bootstrap "gui/$(id -u)" "$plist" 2>/dev/null || true
        # Worker Macs sleep by design (WoL wake on demand) — no sleep pin:
        # no caffeinate wrap in the plist, no pmset disablesleep. Do not
        # re-add either; the plist comment explains the policy.
        return 0
    fi
    # A lingering user manager is what makes `systemctl --user` usable over ssh.
    sudo loginctl enable-linger "$USER" 2>/dev/null || true
    if ! systemctl --user show-environment >/dev/null 2>&1; then
        echo "WARN: user systemd unavailable; skipping opencode service"
        return 0
    fi
    install_user_unit "$PROJECT_DIR/setup/systemd/user/opencode-serve.service" \
        "$HOME/.config/systemd/user/opencode-serve.service"
    ensure_opencode_serve_env
    ensure_opencode_service_json
    systemctl --user daemon-reload
    systemctl --user enable opencode-serve.service
    systemctl --user restart opencode-serve.service
}

# Config-only half of dotfile_setup(): back up, remove and symlink the dotfiles.
# No package installs happen here, so it is also safe to call on its own.
# (System config — fstab/crontab — belongs to the install side: see app_cron,
# which installs the cron package before calling sync_system_config.)
dotfile_config() {
    if [ -d "$HOME/.oh-my-zsh" ]; then
        echo ""
        echo "WARNING: Found a legacy oh-my-zsh install at $HOME/.oh-my-zsh"
        echo "This setup uses zinit and does not use oh-my-zsh."
        read -rp "Remove the leftover oh-my-zsh directory? [y/N]: " rm_omz
        if [[ "$rm_omz" == "y" || "$rm_omz" == "Y" ]]; then
            rm -rf "$HOME/.oh-my-zsh"
            echo "Removed $HOME/.oh-my-zsh"
        else
            echo "Skipping removal of $HOME/.oh-my-zsh"
        fi
    fi

    # zellij's managed config carries box-shell (its default_shell), which opens
    # every pane inside the Distrobox. That only makes sense on Linux desktops:
    # servers never auto-start zellij, and box-shell is meaningless without
    # distrobox. Gate on the hostname lists (servers are excluded).
    local want_zellij="no"
    if is_linux_desktop_host; then
        want_zellij="yes"
    fi

    step "dotfiles: backup existing config"
    backup_path "$HOME/.zprofile"
    backup_path "$HOME/.zshrc"
    backup_path "$HOME/.config/nvim"
    backup_path "$HOME/.config/kitty"
    [ "$want_zellij" = "yes" ] && backup_path "$HOME/.config/zellij"
    backup_path "$HOME/.config/starship.toml"
    if is_known_host && ! is_server; then
        backup_path "$HOME/.config/opencode/opencode.json"
    fi
    backup_path "$HOME/.local/share/zinit/snippets"
    backup_path "$HOME/.ssh/config"

    step "dotfiles: remove existing config"
    rm -f "$HOME/.zprofile"
    rm -f "$HOME/.zshrc"
    rm -rf "$HOME/.config/kitty"
    [ "$want_zellij" = "yes" ] && rm -rf "$HOME/.config/zellij"
    rm -f "$HOME/.config/starship.toml"
    rm -rf "$HOME/.local/share/zinit/snippets"
    # Stale misnamed file (ssh reads ~/.ssh/config, not .config); superseded by
    # the managed ~/.ssh/config symlink below.
    rm -f "$HOME/.ssh/.config"

    step "dotfiles: create dirs"
    mkdir -p "$HOME/.config"
    mkdir -p "$HOME/.local/share/zinit/snippets"
    mkdir -p "$HOME/.ssh"
    chmod 700 "$HOME/.ssh"

    step "dotfiles: symlink config"
    nvim_handroll
    # Single source of truth: managed_dotfile_links — the SAME list the
    # --update converge (ensure_dotfile_links) uses, so the fresh-install and
    # converge paths can never drift apart again (they did: the four opencode
    # agent assets were missing here). Menu 4 is the take-over path, so every
    # pair with an existing target is backed up + replaced, no prompt.
    clear_opencode_local_config
    local _src _dst _force
    while IFS=$'\t' read -r _src _dst _force; do
        [ -e "$_src" ] || continue
        mkdir -p "$(dirname "$_dst")" 2>/dev/null || true
        if [ -L "$_dst" ] && [ "$(readlink -f "$_dst")" = "$(readlink -f "$_src")" ]; then
            continue
        fi
        if [ -e "$_dst" ] && ! backup_path "$_dst"; then
            echo "WARN: backup failed — kept $_dst as-is (not replaced by the managed link)."
            continue
        fi
        rm -rf "$_dst"
        link "$_src" "$_dst"
    done < <(managed_dotfile_links)
    clear_zinit_snippet_cache
}

# Full dotfiles setup for a normal host: install the shared dependency set,
# then write the config. install_deps must run first because the dotfiles and
# the nvim config depend on it. The dotfiles-only profile is self-contained
# through this call.
dotfile_setup() {
    step "dotfiles: dependencies"
    install_deps
    dotfile_config
    ensure_git_hooks
}

# ---------- 10. Snap removal (ubuntu only) ----------
remove_snap() {
    step "snap: remove"
    # Nothing to do if snap isn't present; never abort the run over it.
    command -v snap >/dev/null 2>&1 || { echo "snap not installed; skipping"; return 0; }
    snap --version || true
    snap list || true
    for svc in snapd.service snapd.socket snapd.seeded.service; do
        sudo systemctl disable "$svc" 2>/dev/null || true
    done
    for pkg in firefox gtk-common-themes gnome-3-38-2004 snapd-desktop-integration \
               snap-store core20 bare snapd; do
        sudo snap remove "$pkg" 2>/dev/null || true
    done
    sudo systemctl stop snapd 2>/dev/null || true
    sudo systemctl disable snapd 2>/dev/null || true
    sudo systemctl mask snapd 2>/dev/null || true
    sudo apt purge snapd -y || true
    sudo apt-mark hold snapd || true
    sudo apt autoremove --purge -y || true
    sudo rm -rf /snap /var/snap /var/lib/snapd /var/cache/snapd/ "$HOME/snap/"
}

# ---------- 11. Bazzite host steps ----------
# Bazzite is image-based (rpm-ostree) with a flatpak-first host and an Ubuntu
# Distrobox for the apt CLI toolchain. Everything declarative (flatpaks, GNOME
# extensions, gsettings) lives in the MargeyShah/bazzite image; these steps are
# the per-user/post-install work that cannot be baked in.

# Grant Flameshot the screenshot portal so its hotkey/portal path works.
# This cannot live in the image: flatpak's permission store is per-user
# (~/.local/share/flatpak/db/<table>, a GVariant DB), with no system-wide
# equivalent, so it has to be written in the user's session.
grant_flameshot_portal() {
    step "bazzite: flameshot portal permission"
    command -v flatpak >/dev/null 2>&1 || { echo "WARN: flatpak missing; skipping Flameshot permission"; return 0; }
    if ! flatpak info org.flameshot.Flameshot >/dev/null 2>&1; then
        echo "WARN: Flameshot flatpak not installed; skipping portal permission"
        return 0
    fi
    # No --user/--system flag exists for permission-set; the store is per-user.
    flatpak permission-set screenshot screenshot org.flameshot.Flameshot yes \
        || echo "WARN: could not grant Flameshot the screenshot portal"
}

# Resolve the download URL of the newest release asset matching a regex.
# Returns an empty string (and status 0) when nothing matches, so the caller can
# warn and skip instead of aborting under `set -o pipefail`.
resolve_asset_url() {
    local repo="$1" pattern="$2"
    { curl -fsSL "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null \
        | grep -oE '"browser_download_url": *"[^"]+"' \
        | sed -E 's/.*"(https[^"]+)"/\1/' \
        | grep -E "$pattern" \
        | head -n1; } || true
}

# Apps without a Flathub package, installed as AppImages and integrated into the
# app menu via Gear Lever (it.mijorus.gearlever).
#
# AppImages live in ~/AppImages (Gear Lever's own directory) and each step is
# checked independently, so a re-run only does what is missing:
#   * already integrated  -> nothing (Gear Lever's --list-installed status)
#   * downloaded, not yet -> integrate only
#   * neither             -> download, then integrate
install_appimages() {
    step "bazzite: appimages"
    [ "${#APPIMAGE_APPS[@]}" -eq 0 ] && return 0
    command -v flatpak >/dev/null 2>&1 || { echo "WARN: flatpak missing; skipping AppImages"; return 0; }

    mkdir -p "$HOME/AppImages"
    # Download + integrate from a staging dir. Gear Lever treats a byte-identical
    # file already sitting in its own ~/AppImages as "already integrated" and
    # then skips creating the .desktop entry, so files must be handed over from
    # somewhere else.
    local stage="$TEMP_DIR/appimages"
    mkdir -p "$stage"

    local entry repo name pattern url managed src
    for entry in "${APPIMAGE_APPS[@]}"; do
        IFS='|' read -r repo name pattern <<<"$entry"
        managed="$HOME/AppImages/${name,,}.appimage"
        src="$stage/${name}.AppImage"

        if appimage_integrated "$name"; then
            echo "AppImage already integrated: $name"
            continue
        fi

        # Step 1: obtain the file (staged, or moved out of Gear Lever's dir).
        if ! appimage_downloaded "$src"; then
            if appimage_downloaded "$managed"; then
                mv "$managed" "$src"
                echo "Re-integrating existing AppImage: $name"
            else
                url="$(resolve_asset_url "$repo" "$pattern")"
                if [ -z "$url" ]; then
                    echo "WARN: no AppImage asset matching '$pattern' in ${repo}; skipping $name"
                    continue
                fi
                echo "Downloading $name from $url"
                curl -fL "$url" -o "$src"
                chmod +x "$src"
            fi
        fi

        # Step 2: integrate into the app menu + update checks with Gear Lever.
        # --yes avoids Gear Lever's interactive "integrate? (y/N)" prompt, which
        # otherwise blocks (and appears to hang) the script.
        if flatpak info it.mijorus.gearlever >/dev/null 2>&1; then
            flatpak run it.mijorus.gearlever --integrate --yes "$src" 2>/dev/null \
                || echo "WARN: Gear Lever could not integrate $name (open Gear Lever manually)"
        else
            echo "WARN: Gear Lever not installed; $name left unintegrated in $HOME/AppImages"
        fi
    done
}

# Gaming extras installed via Bazzite's own `ujust` targets (not flatpaks, not
# baked into the image). Always installed: every Bazzite host this targets is a
# gaming host. (Use --no-gaming to skip.)
#   - EmuDeck  : `ujust get-emudeck install` (installs an AppImage + wizard)
#   - Decky    : `ujust setup-decky install` (Decky Loader; used in Game Mode)
#   - Bazzite Buddy : `ujust get-decky-bazzite-buddy install` (changelog plugin)
# All are interactive-capable but expose a non-interactive action argument.
install_gaming_extras() {
    step "bazzite: gaming extras (emudeck, decky)"
    command -v ujust >/dev/null 2>&1 || { echo "WARN: ujust not found; skipping EmuDeck/Decky"; return 0; }

    # EmuDeck.
    if ujust_installed get-emudeck; then
        echo "EmuDeck already installed."
    else
        ujust get-emudeck install || echo "WARN: EmuDeck install failed (run 'ujust get-emudeck' manually)"
    fi

    # Decky Loader (status may be 'install' or 'install-prerelease').
    if ujust_installed setup-decky; then
        echo "Decky Loader already installed."
    else
        ujust setup-decky install || echo "WARN: Decky install failed (run 'ujust setup-decky' manually)"
    fi

    # EmuDeck cross-device save layout (see setup/emudeck/README.md).
    emudeck_crossdevice_saves

    # Bazzite Buddy (official ublue changelog plugin; not in the deckbrew store,
    # so installed via its own ujust recipe into ~/homebrew/plugins/Bazzite Buddy).
    # It requires Decky Loader, so only install it once Decky is really present.
    if ! ujust_installed setup-decky; then
        echo "WARN: Decky Loader not installed; skipping Bazzite Buddy"
    elif ujust_installed get-decky-bazzite-buddy; then
        echo "Bazzite Buddy already installed."
    else
        ujust get-decky-bazzite-buddy install || echo "WARN: Bazzite Buddy install failed (run 'ujust get-decky-bazzite-buddy' manually)"
    fi
}

# Enforce a cross-device EmuDeck save layout: every emulator's save data
# physically lives under <Emulation>/saves/<emu> on the shared NAS so Windows
# and Linux (and EmuDeck cloud saves) use the same files.
#
# Driven by setup/emudeck/emudeck-crossdevice-saves.sh + emulators.conf
# (generic, data-driven: one line per emulator, see setup/emudeck/README.md).
# Also installs the engine into EmuDeck's custom_scripts hook so it re-runs
# after every EmuDeck Setup — EmuDeck updates overwrite its backend scripts,
# but never custom_scripts/, so the layout survives updates.
emudeck_crossdevice_saves() {
    local emudeck_dir="$SCRIPT_DIR/emudeck"
    local engine="$emudeck_dir/emudeck-crossdevice-saves.sh"
    [ -f "$engine" ] || { echo "WARN: emudeck-crossdevice-saves.sh missing ($engine)"; return 0; }

    # Not needed / possible until EmuDeck has configured its Emulation root.
    [ -f "$HOME/.config/EmuDeck/settings.sh" ] || {
        echo "  EmuDeck not configured yet; skipping cross-device save layout"
        return 0
    }

    # Point the EmuDeck custom_scripts hook at the repo copies via symlinks, so
    # the hook always runs the current engine/conf with no copy step to drift.
    # EmuDeck runs every custom_scripts/*.sh via `bash $entry` (setup.sh) and
    # never rewrites custom_scripts/ (only its own backend/), so the symlinks
    # persist across Setup runs. Run this function again to (re)create them
    # after a fresh EmuDeck install — it is a no-op when they already exist.
    mkdir -p "$HOME/.config/EmuDeck/custom_scripts"
    ln -sfn "$engine" "$HOME/.config/EmuDeck/custom_scripts/emudeck-crossdevice-saves.sh"
    ln -sfn "$emudeck_dir/emulators.conf" "$HOME/.config/EmuDeck/custom_scripts/emulators.conf"
    chmod +x "$engine"   # symlink mode follows the target; keep the repo copy executable

    step "emudeck: cross-device save layout"
    bash "$engine" || echo "WARN: emudeck cross-device save layout reported issues (see setup/emudeck/README.md)"
}

# Install Decky plugins from the Decky store (deckbrew). Each plugin zip is
# hash-verified (sha256 from the store index) and extracted into
# ~/homebrew/plugins; a plugin's top-level folder is a slug (e.g. SDH-CssLoader),
# so "already installed" is detected via the plugin.json "name" field
# (decky_plugin_installed above).
# Fail-soft: any single plugin failing never aborts the run. No config sync.
install_decky_plugins() {
    step "bazzite: decky plugins"
    [ "${#DECKY_PLUGINS[@]}" -eq 0 ] && return 0
    command -v python3 >/dev/null 2>&1 || { echo "WARN: python3 missing; skipping Decky plugins"; return 0; }
    pkg_exists unzip || { echo "WARN: unzip missing; skipping Decky plugins"; return 0; }

    local plugins_dir="$HOME/homebrew/plugins"
    mkdir -p "$plugins_dir"
    # Decky Loader (or a previous run) can leave ~/homebrew/plugins owned by
    # root -- e.g. after the first `ujust setup-decky install` on a device where
    # Decky hoisted the dir as root, while every other decky dir stays user-owned.
    # When that happens both ADDING a new plugin (unzip into the dir) and DELETING
    # an old one (removing a stale plugin folder) fail with "operation not
    # permitted". Normalize ownership to the current user up front so add/remove
    # succeed instead of needing a manual `sudo chown -R`. Only invokes sudo when
    # there actually is a root-owned entry, so an already-fine re-run doesn't
    # prompt.
    if [ -n "$(find "$plugins_dir" -user root -print -quit 2>/dev/null)" ]; then
        if command -v sudo >/dev/null 2>&1; then
            if ! sudo chown -R "$(id -un):$(id -gn)" "$plugins_dir"; then
                echo "WARN: could not chown ${plugins_dir} to $(id -un); plugin add/remove may fail with EPERM"
                echo "      run: sudo chown -R $(id -un):$(id -gn) ${plugins_dir}"
            fi
        else
            echo "WARN: ${plugins_dir} is root-owned but sudo is unavailable; plugin add/remove may fail with EPERM"
        fi
    fi

    local store_json="$TEMP_DIR/decky-store.json"
    if ! curl -fsSL "$DECKY_STORE_URL" -o "$store_json" || [ ! -s "$store_json" ]; then
        echo "WARN: could not fetch Decky store; skipping plugin installs"
        return 0
    fi

    local name hash zip got
    for name in "${DECKY_PLUGINS[@]}"; do
        if decky_plugin_installed "$name"; then
            echo "Decky plugin already installed: $name"
            continue
        fi

        hash="$(python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
print(next((p["versions"][0]["hash"] for p in d if p.get("name")==sys.argv[2]),""))' "$store_json" "$name" 2>/dev/null || true)"
        if [ -z "$hash" ]; then
            echo "WARN: '$name' not found in Decky store; skipping"
            continue
        fi

        zip="$TEMP_DIR/decky-${hash:0:12}.zip"
        if ! curl -fsSL "${DECKY_ARTIFACT_URL}/${hash}.zip" -o "$zip"; then
            echo "WARN: download failed for Decky plugin: $name"; continue
        fi
        got="$(sha256sum "$zip" | awk '{print $1}')"
        if [ "$got" != "$hash" ]; then
            echo "WARN: checksum mismatch for Decky plugin: $name; skipping"
            rm -f "$zip"
            continue
        fi
        unzip -q -o "$zip" -d "$plugins_dir"
        rm -f "$zip"
        echo "Installed Decky plugin: $name"
    done
}

# System extras: hardware/gaming-adjacent tools Bazzite supports, applied via
# Bazzite's own ujust targets plus a couple of Homebrew casks. (Skip with
# --no-extras.) Note: CoolerControl is the one rpm-ostree layer, and it ships
# in the image rather than being installed here.
install_system_extras() {
    step "bazzite: system extras"

    if command -v ujust >/dev/null 2>&1; then
        # Proton Plus (flatpak), Sunshine (flatpak) and CoolerControl (rpm) are
        # baked into the MargeyShah/bazzite image, so they are not installed here.
        # Wake-on-LAN (udev/systemd config; persists across reboots).
        ujust wol enable || echo "WARN: Wake-on-LAN failed (run 'ujust wol enable')"
        # Boot straight to Windows from a Steam launcher entry (dual-boot).
        ujust setup-boot-windows-steam || echo "WARN: boot-to-Windows failed (run 'ujust setup-boot-windows-steam')"
        # Virtualization (virt-manager flatpak + kargs + libvirtd); reboot needed.
        ujust setup-virtualization virt-on || echo "WARN: virtualization failed (run 'ujust setup-virtualization')"
        # Add the user to the 'input' group for controller drivers.
        ujust add-user-to-input-group add || echo "WARN: input group failed (run 'ujust add-user-to-input-group add')"
    else
        echo "WARN: ujust not found; skipping ujust-based system extras"
    fi

    # LM Studio + VSCodium: Bazzite ships them via Homebrew casks in ublue-os/tap.
    # (VSCodium is the CLI-companion editor; the image already provides VS Code
    # as a Flatpak, so both editors are intentionally present.)
    if brew_shellenv; then
        brew trust ublue-os/tap 2>/dev/null || true
        brew tap ublue-os/tap 2>/dev/null || true
        pkg_exists lm-studio || brew install --cask lm-studio-linux \
            || echo "WARN: LM Studio failed (run 'brew install --cask lm-studio-linux')"
        pkg_exists codium || brew install --cask vscodium-linux \
            || echo "WARN: VSCodium failed (run 'brew install --cask vscodium-linux')"
    else
        echo "WARN: Homebrew not found; skipping LM Studio + VSCodium"
    fi
}

# Host zsh: install zsh from Homebrew (never rpm-ostree; Bazzite ships
# Homebrew) but leave the host login shell as bash — a homebrew zsh under
# $HOME/linuxbrew as the login shell breaks non-interactive ssh (see below).
install_host_zsh() {
    step "bazzite: host zsh"
    local brew_bin
    brew_bin="$(command -v brew 2>/dev/null || true)"
    [ -n "$brew_bin" ] || brew_bin="/home/linuxbrew/.linuxbrew/bin/brew"
    if [ ! -x "$brew_bin" ]; then
        echo "WARN: Homebrew not found at ${brew_bin} (Bazzite ships it)."
        echo "      Install/repair Homebrew (via ujust) and re-run; skipping host zsh."
        return 0
    fi

    # Put brew on PATH for this process (it is not in a plain login shell's PATH).
    eval "$("$brew_bin" shellenv)" || true

    if brew list zsh >/dev/null 2>&1; then
        echo "zsh already installed via Homebrew."
    else
        brew install zsh || { echo "WARN: 'brew install zsh' failed"; return 0; }
    fi

    # Deliberately NOT making this the host login shell: the Bazzite zsh is the
    # Homebrew one under $HOME/linuxbrew, and non-interactive ssh sessions exec
    # the login shell in a minimal environment where that home-path zsh (and
    # its dotfiles/PATH) is not usable — it breaks ssh exec/sftp. The bare
    # metal host stays on bash; zsh is reached through the Distrobox toolchain
    # (its Ubuntu zsh, per setup/bazzite/distrobox.ini). zsh is still installed
    # so it stays available for interactive opt-in.
    echo "Host zsh available at $(brew --prefix)/bin/zsh; host login shell left as bash" \
        "(homebrew zsh as login shell breaks non-interactive ssh — see comment)."
}

# Verify the podman-docker shim (baked into the custom image) so `docker` works.
install_podman_docker() {
    step "bazzite: podman-docker"
    if pkg_exists docker; then
        echo "docker CLI present (podman-docker shim)."
        return 0
    fi
    echo "WARN: 'docker' CLI not found. It is baked into the MargeyShah/bazzite image"
    echo "      via podman-docker. To add it manually: sudo rpm-ostree install podman-docker && systemctl reboot"
}

# Create (idempotently) the Ubuntu Distrobox container.
create_container() {
    step "bazzite: distrobox container"
    if distrobox list 2>/dev/null | grep -qw "$CONTAINER_NAME"; then
        echo "distrobox container '$CONTAINER_NAME' already exists."
        return 0
    fi
    local ini="${SCRIPT_DIR}/bazzite/distrobox.ini"
    if [ -f "$ini" ]; then
        distrobox assemble create --file "$ini"
    else
        distrobox create --name "$CONTAINER_NAME" --image ubuntu:24.04 --yes
    fi
}

# Provision the container by running this same script inside it with the given
# profile. The container reuses the exact same OOP app framework as every other
# host (no bespoke provisioning script), and because a Distrobox shares $HOME
# the symlinks it writes are the host's too.
provision_container() {
    local profile="$1"
    step "bazzite: container provision (fresh_install.sh --profile ${profile})"
    distrobox enter "$CONTAINER_NAME" -- \
        bash "$SCRIPT_DIR/fresh_install.sh" --profile "$profile" --yes
}

# LLM-host engine + GPU policy surface — the OLD-PATH entry (the ansible
# llm_engine role is the converge-path counterpart: same artifacts, same
# single sources — fleet_gpu_profiles in ansible/group_vars/all.yml +
# setup/gpu/*.sh). Owner decisions 2026-12-23: deploy shape = BOTH Terminal
# service + AppImage/Gearlevel, mapped into the Bazzite fresh-install path
# (called from bazzite_core below). Gate: LLM-tier host (HOSTS_LLM_PRIMARY /
# HOSTS_LLM_BACKUP); every step degrades to a logged no-op where a control
# does not apply. NOTE: the nvidia-smi sudoers drop-in + the gpu-policy
# conf are the ansible lane's (the old path has no YAML reader — without a
# rendered conf the power applier no-ops with a warning; converge the host
# to get the full policy surface).
install_llm_engine() {
    step "llm-engine: selection + GPU policy"
    lib_llm_tier_host || { echo "not an LLM-tier host — engine/GPU policy skipped"; return 0; }
    # GPU policy unit + timer (state-driven power/clock applier + the
    # LLM-tier state-file writer — the fleet-handoff plugin's seam).
    # User systemd is optional (no-op-safe best effort, same as the
    # opencode units).
    if systemctl --user show-environment >/dev/null 2>&1; then
        install_user_unit "$SCRIPT_DIR/systemd/user/fleet-gpu-policy.service" \
            "$HOME/.config/systemd/user/fleet-gpu-policy.service"
        install_user_unit "$SCRIPT_DIR/systemd/user/fleet-gpu-policy.timer" \
            "$HOME/.config/systemd/user/fleet-gpu-policy.timer"
        systemctl --user daemon-reload
        systemctl --user enable --now fleet-gpu-policy.timer 2>/dev/null || true
    fi
    # Engine selection (owner rule: Blackwell/RTX 5xxx -> basalt, otherwise
    # -> strata; no GPU -> none).
    local engine
    engine="$(bash "$SCRIPT_DIR/gpu/select-engine.sh" 2>/dev/null)" || engine=""
    case "$engine" in
        strata)
            # Terminal engine (install.sh -> headless service) AND the
            # AppImage via Gearlevel (Bazzite; no-op off-Bazzite) — both
            # inside strata-install.sh, idempotent.
            bash "$SCRIPT_DIR/gpu/strata-install.sh" \
                || echo "WARN: strata install reported failures (see above)"
            ;;
        basalt)
            echo "engine: basalt — Windows-only today (the basalt lane manages it);"
            echo "      linux/bazzite Basalt is a documented gap (docs/basalt.md)."
            ;;
        *)
            echo "engine: none — no NVIDIA GPU detected (unified-memory no-op treatment)"
            ;;
    esac
}

# Core host steps: run for every Bazzite profile.
bazzite_core() {
    sync_fstab
    install_podman_docker
    install_host_zsh
    grant_flameshot_portal
    install_llm_engine
    create_container
}

# Desktop extras: the "Unix PC" tier on the image-based host. Skipped by the
# dotfiles-only profile, and individually skippable with --no-gaming/--no-extras.
bazzite_desktop_extras() {
    install_appimages
    if [[ "$GAMING_EXTRAS" == "yes" ]]; then
        install_gaming_extras
        install_decky_plugins
    fi
    if [[ "$SYSTEM_EXTRAS" == "yes" ]]; then
        install_system_extras
    fi
}

# ---------- 12. Menu ----------

# Interactive profile selection. Sets PROFILE to the chosen profile name.
display_menu() {
    local choice
    echo "Detected OS: ${OS}"
    echo "Select a profile:"
    if [[ "$FAMILY" == "bazzite" ]]; then
        echo "1. Unix PC   (Bazzite desktop: host extras + Distrobox toolchain)"
        echo "2. dotfiles only"
        echo "3. SSH keys  (mesh + git keys + commit signing)"
        read -rp "Enter your choice: " choice
        case "$choice" in
            1) PROFILE="desktop" ;;
            2) PROFILE="dotfiles" ;;
            3) PROFILE="sshkeys" ;;
            *) echo "Invalid choice"; exit 1 ;;
        esac
        return
    fi

    echo "1. server    (Linux server)"
    echo "2. Unix PC   (Linux desktop)"
    echo "3. disney    (Mac work)"
    echo "4. dotfiles only"
    echo "5. SSH keys  (mesh + git keys + commit signing)"
    read -rp "Enter your choice: " choice
    case "$choice" in
        1) PROFILE="server" ;;
        2) PROFILE="desktop" ;;
        3) PROFILE="disney" ;;
        4) PROFILE="dotfiles" ;;
        5) PROFILE="sshkeys" ;;
        *) echo "Invalid choice"; exit 1 ;;
    esac
}
