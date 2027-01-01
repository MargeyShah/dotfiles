#!/usr/bin/env bash
# fleet-cleanup.sh — fleet disk-hygiene sweeper: the enforcement backstop
# for the AGENTS.md rule that agent/subagent lanes clean up their own
# scratch (one scratch dir per session under /tmp/opencode/<session-id>/,
# removed when the task completes).
#
# Rationale: lanes DO leave scratch behind (observed on Pistachio: stale
# /tmp/opencode session dirs, ~/.local/share/opencode snapshot/shell data
# from dead sessions, deepwork scratch-target dirs — occasionally hundreds
# of GB). This runs daily from the user crontab (setup/cron/margey).
#
# Targets (age = mtime of the ENTRY; find -mindepth 1 — the parent dir is
# never touched; symlinks are never followed; rm removes the entry itself,
# never a link target):
#   /tmp/opencode/*                       > 7d   session scratch root
#                                                 (also sweeps the
#                                                 root-staging scripts
#                                                 under /tmp/opencode/root)
#   ~/.local/share/opencode/snapshot/*    > 14d
#   ~/.local/share/opencode/shell/*       > 14d
#   ~/.local/share/opencode/worktree/*    REPORT ONLY — git worktrees;
#                                         deleting them leaves stale git
#                                         metadata and may hold unmerged
#                                         work (review lines, never remove)
#   ~/.scripts/.slim/scratch-target-*     > 14d  deepwork scratch (the
#                                                 manifest dirs under
#                                                 .slim/deepwork stay)
#   ~/projects/*/*/.scratch                > 14d  project-repo scratch
#   ~/Apps/*/.scratch                      > 14d  Apps scratch
#   ~/projects/*/*/ {target, build, .gradle, node_modules/.cache,
#                     __pycache__, .pytest_cache}  > 14d  regenerable
#                                                 build/cache dirs, searched
#                                                 a few levels deep (workspaces:
#                                                 packages/*/target,
#                                                 frontend/src-tauri/target);
#                                                 REPORT ONLY by default —
#                                                 --projects deletes them.
#                                                 Log lines carry the
#                                                 reclaimable size (du -sm).
#   ~/ regular files (non-dotfile, directly under ~)  > 14d  REPORT ONLY —
#                                                 home strays (name + size;
#                                                 e.g. Pine's
#                                                 monorepo-scratch-backup.bundle)
#   /tmp/ctr-job-*                         > 14d  container-worker sync
#                                                 scratch (ctr-job.sh rsync
#                                                 target on the ctr host;
#                                                 ephemeral per job — the
#                                                 trap cleans it on exit, so
#                                                 only interrupted syncs linger)
# NEVER touched: ~/.scripts/.scratch (durable state by contract), anything
# under a project's .git (no target reaches it), /tmp/oc-worker-build (the
# shared, reused provision.sh staging dir, not per-job scratch).
#
# Usage: fleet-cleanup.sh [--dry-run] [--projects]
#   --dry-run   print what WOULD be removed (one line per entry); remove
#               nothing. The summary is still logged, tagged dry-run.
#   --projects  delete the >14d regenerable build/cache dirs under
#               ~/projects/*/* (default: report them only, with the
#               reclaimable size). Project .scratch dirs are removed
#               either way.
#
# Logging: the summary appends to ~/.local/state/fleet/cleanup.log, kept
# to the last ~256 KB (tail -c 262144). An absent target dir counts as
# "0 entries" silently, not an error. Exit 0 on success.
set -u

DRY_RUN=0
PROJECTS_DELETE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --projects) PROJECTS_DELETE=1 ;;
        *) echo "usage: fleet-cleanup.sh [--dry-run] [--projects]" >&2; exit 2 ;;
    esac
    shift
done

OC_DATA="$HOME/.local/share/opencode"
LOG_DIR="$HOME/.local/state/fleet"
LOG_FILE="$LOG_DIR/cleanup.log"
LOG_MAX_BYTES=262144 # ~256 KB

TOTAL_ENTRIES=0
TOTAL_BYTES=0
SUMMARY=""

# mib <bytes> — MiB with one decimal, for the summary lines.
mib() {
    awk -v b="${1:-0}" 'BEGIN { printf "%.1f", b / 1048576 }'
}

# entry_age_days <path> — whole days since the entry's mtime ("?" if unknown).
entry_age_days() {
    local mt
    mt="$(stat -c %Y -- "$1" 2>/dev/null || stat -f %m -- "$1" 2>/dev/null || true)"
    [ -n "$mt" ] || { echo "?"; return; }
    echo $(( ( $(date +%s) - mt ) / 86400 ))
}

# sweep <dir> <age-days|none> <name-glob> <label>
# Lists entries under <dir> (maxdepth 1, never the dir itself), computes
# bytes per entry with du -sb BEFORE removing, removes them (unless
# --dry-run; age "none" = report-only, never removed), prints per-entry
# lines in dry-run / report-only mode, and accumulates the totals.
sweep() {
    local dir="$1" age="$2" glob="$3" label="$4"
    local -a entries=()
    if [ -d "$dir" ]; then
        if [ "$age" = "none" ]; then
            mapfile -d '' -t entries < <(find "$dir" -mindepth 1 -maxdepth 1 -name "$glob" -print0 2>/dev/null)
        else
            mapfile -d '' -t entries < <(find "$dir" -mindepth 1 -maxdepth 1 -name "$glob" -mtime "+$age" -print0 2>/dev/null)
        fi
    fi
    local n=${#entries[@]}
    local bytes=0 p sz report_only=0
    [ "$age" = "none" ] && report_only=1
    for p in ${entries[@]+"${entries[@]}"}; do
        sz="$(du -sb -- "$p" 2>/dev/null | awk '{print $1}')"
        bytes=$(( bytes + ${sz:-0} ))
        if [ "$report_only" -eq 1 ]; then
            echo "review: $p (age $(entry_age_days "$p") d, $(mib "$sz") MiB) — worktree: not removed"
        elif [ "$DRY_RUN" -eq 1 ]; then
            echo "would remove: $p ($(mib "$sz") MiB)"
        fi
    done
    if [ "$n" -gt 0 ] && [ "$report_only" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
        for p in ${entries[@]+"${entries[@]}"}; do
            rm -rf -- "$p"
        done
    fi
    if [ "$report_only" -eq 1 ]; then
        SUMMARY+="$label: $n entries, skipped (report-only)"$'\n'
        return
    fi
    TOTAL_ENTRIES=$(( TOTAL_ENTRIES + n ))
    TOTAL_BYTES=$(( TOTAL_BYTES + bytes ))
    if [ "$DRY_RUN" -eq 1 ]; then
        SUMMARY+="$label: $n entries, 0 removed / $(mib "$bytes") MiB would be freed (dry-run)"$'\n'
    else
        SUMMARY+="$label: $n entries, $n removed / $(mib "$bytes") MiB freed"$'\n'
    fi
}

# sweep_paths <label> <remove|report> <paths...>
# Like sweep(), but the caller supplies age-filtered paths (project
# .scratch dirs, build/cache dirs) instead of a maxdepth-1 glob. Age is
# the entry's mtime, already applied by the caller's find -mtime.
sweep_paths() {
    local label="$1" mode="$2"; shift 2
    local -a entries=()
    [ $# -gt 0 ] && entries=("$@")
    local n=${#entries[@]}
    local bytes=0 p sz
    for p in ${entries[@]+"${entries[@]}"}; do
        sz="$(du -sb -- "$p" 2>/dev/null | awk '{print $1}')"
        bytes=$(( bytes + ${sz:-0} ))
        if [ "$mode" = report ]; then
            echo "report: $p (age $(entry_age_days "$p") d, $(mib "$sz") MiB) — report-only"
        elif [ "$DRY_RUN" -eq 1 ]; then
            echo "would remove: $p ($(mib "$sz") MiB)"
        fi
    done
    if [ "$n" -gt 0 ] && [ "$mode" = remove ] && [ "$DRY_RUN" -eq 0 ]; then
        for p in ${entries[@]+"${entries[@]}"}; do rm -rf -- "$p"; done
    fi
    if [ "$mode" = report ]; then
        SUMMARY+="$label: $n entries, skipped (report-only)"$'\n'
        return
    fi
    TOTAL_ENTRIES=$(( TOTAL_ENTRIES + n ))
    TOTAL_BYTES=$(( TOTAL_BYTES + bytes ))
    if [ "$DRY_RUN" -eq 1 ]; then
        SUMMARY+="$label: $n entries, 0 removed / $(mib "$bytes") MiB would be freed (dry-run)"$'\n'
    else
        SUMMARY+="$label: $n entries, $n removed / $(mib "$bytes") MiB freed"$'\n'
    fi
}

# sweep_build <label> <paths...> — regenerable build/cache dirs under
# ~/projects/*/*. Report-only unless --projects (then removed, or
# "would remove" under --dry-run). Per-entry lines carry the reclaimable
# size from du -sm; report-only entries do not count toward the totals.
sweep_build() {
    local label="$1"; shift
    local -a entries=()
    [ $# -gt 0 ] && entries=("$@")
    local n=${#entries[@]}
    local bytes=0 p sz sz_mb
    for p in ${entries[@]+"${entries[@]}"}; do
        sz="$(du -sb -- "$p" 2>/dev/null | awk '{print $1}')"
        sz_mb="$(du -sm -- "$p" 2>/dev/null | awk '{print $1}')"
        bytes=$(( bytes + ${sz:-0} ))
        if [ "$PROJECTS_DELETE" -eq 0 ]; then
            echo "report: $p (age $(entry_age_days "$p") d, reclaimable ${sz_mb:-0} MB) — report-only"
        elif [ "$DRY_RUN" -eq 1 ]; then
            echo "would remove: $p (reclaimable ${sz_mb:-0} MB)"
        fi
    done
    if [ "$n" -gt 0 ] && [ "$PROJECTS_DELETE" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
        for p in ${entries[@]+"${entries[@]}"}; do rm -rf -- "$p"; done
    fi
    if [ "$PROJECTS_DELETE" -eq 0 ]; then
        SUMMARY+="$label: $n entries, skipped (report-only, reclaimable sizes above)"$'\n'
        return
    fi
    TOTAL_ENTRIES=$(( TOTAL_ENTRIES + n ))
    TOTAL_BYTES=$(( TOTAL_BYTES + bytes ))
    if [ "$DRY_RUN" -eq 1 ]; then
        SUMMARY+="$label: $n entries, 0 removed / $(mib "$bytes") MiB would be freed (dry-run)"$'\n'
    else
        SUMMARY+="$label: $n entries, $n removed / $(mib "$bytes") MiB freed"$'\n'
    fi
}

# report_home_strays — regular files directly under ~ (not dotfiles, not
# dirs), mtime >14d. Report-only (name + size); never removed.
report_home_strays() {
    local -a entries=()
    if [ -d "$HOME" ]; then
        mapfile -d '' -t entries < <(find "$HOME" -mindepth 1 -maxdepth 1 -type f ! -name '.*' -mtime +14 -print0 2>/dev/null)
    fi
    local n=${#entries[@]} p sz
    for p in ${entries[@]+"${entries[@]}"}; do
        sz="$(du -sb -- "$p" 2>/dev/null | awk '{print $1}')"
        echo "stray: $p (age $(entry_age_days "$p") d, ${sz:-0} bytes, $(mib "$sz") MiB) — report-only"
    done
    SUMMARY+="home strays (>14d): $n entries, report-only"$'\n'
}

sweep /tmp/opencode 7 '*' '/tmp/opencode (>7d)'
sweep "$OC_DATA/snapshot" 14 '*' "$OC_DATA/snapshot (>14d)"
sweep "$OC_DATA/shell" 14 '*' "$OC_DATA/shell (>14d)"
sweep "$OC_DATA/worktree" none '*' "$OC_DATA/worktree"
sweep "$HOME/.scripts/.slim" 14 'scratch-target-*' "$HOME/.scripts/.slim/scratch-target-* (>14d)"

# Project-repo .scratch (>14d): ~/projects/<owner>/<repo>/.scratch and
# ~/Apps/<app>/.scratch — entry mtime, symlinks never followed (find -P).
if [ -d "$HOME/projects" ]; then
    mapfile -d '' -t _project_scratch < <(find "$HOME/projects" -mindepth 3 -maxdepth 3 -type d -name .scratch -mtime +14 -print0 2>/dev/null)
    sweep_paths "$HOME/projects/*/*/.scratch (>14d)" remove ${_project_scratch[@]+"${_project_scratch[@]}"}
fi
if [ -d "$HOME/Apps" ]; then
    mapfile -d '' -t _apps_scratch < <(find "$HOME/Apps" -mindepth 2 -maxdepth 2 -type d -name .scratch -mtime +14 -print0 2>/dev/null)
    sweep_paths "$HOME/Apps/*/.scratch (>14d)" remove ${_apps_scratch[@]+"${_apps_scratch[@]}"}
fi

# Regenerable build/cache dirs inside ~/projects/<owner>/<repo>, a few
# levels deep (workspaces: packages/*/target, frontend/src-tauri/target).
# Never descend into .git; a found dir's children are not re-scanned
# (target/build/.gradle pruned after their own match via the -o chain).
if [ -d "$HOME/projects" ]; then
    mapfile -d '' -t _build_dirs < <(find "$HOME/projects" -mindepth 3 -maxdepth 6 \( -name .git -prune \) -o \( -type d \( -name target -o -name build -o -name .gradle -o -name __pycache__ -o -name .pytest_cache \) -mtime +14 -print0 -prune \) 2>/dev/null)
    mapfile -d '' -t _node_caches < <(find "$HOME/projects" -mindepth 4 -maxdepth 6 -type d -path '*/node_modules/.cache' -mtime +14 -print0 2>/dev/null)
    _build_dirs+=(${_node_caches[@]+"${_node_caches[@]}"})
    sweep_build "$HOME/projects/*/*/ build/cache (>14d)" ${_build_dirs[@]+"${_build_dirs[@]}"}
fi

report_home_strays
sweep /tmp 14 'ctr-job-*' '/tmp/ctr-job-* (>14d)'

MODE="run"
[ "$DRY_RUN" -eq 1 ] && MODE="dry-run"
HEADER="fleet-cleanup summary $(date -u +%Y-%m-%dT%H:%M:%SZ) ($MODE)"
TOTAL_LINE="TOTAL: $TOTAL_ENTRIES entries removed, $(mib "$TOTAL_BYTES") MiB freed"
[ "$DRY_RUN" -eq 1 ] && TOTAL_LINE="TOTAL: $TOTAL_ENTRIES entries planned, $(mib "$TOTAL_BYTES") MiB (dry-run)"

printf '%s\n' "$HEADER"
printf '%s' "$SUMMARY"
printf '%s\n' "$TOTAL_LINE"

# Log the summary (best effort — never fail the sweep over logging), then
# keep the log small: truncate to the last ~256 KB.
mkdir -p "$LOG_DIR" 2>/dev/null || true
if [ -d "$LOG_DIR" ]; then
    {
        printf '%s\n' "$HEADER"
        printf '%s' "$SUMMARY"
        printf '%s\n' "$TOTAL_LINE"
    } >>"$LOG_FILE" 2>/dev/null || true
    if [ -f "$LOG_FILE" ]; then
        log_trim="$LOG_FILE.trim.$$"
        { tail -c "$LOG_MAX_BYTES" "$LOG_FILE" >"$log_trim" && mv -- "$log_trim" "$LOG_FILE"; } 2>/dev/null || rm -f -- "$log_trim" 2>/dev/null || true
    fi
fi

exit 0