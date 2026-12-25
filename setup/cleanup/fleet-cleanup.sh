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
# NEVER touched: ~/.scripts/.scratch (durable state by contract), anything
# under a project's .git (no target reaches it).
#
# Usage: fleet-cleanup.sh [--dry-run]
#   --dry-run   print what WOULD be removed (one line per entry); remove
#               nothing. The summary is still logged, tagged dry-run.
#
# Logging: the summary appends to ~/.local/state/fleet/cleanup.log, kept
# to the last ~256 KB (tail -c 262144). An absent target dir counts as
# "0 entries" silently, not an error. Exit 0 on success.
set -u

DRY_RUN=0
case "${1:-}" in
    --dry-run) DRY_RUN=1 ;;
    "") ;;
    *) echo "usage: fleet-cleanup.sh [--dry-run]" >&2; exit 2 ;;
esac
if [ $# -gt 1 ]; then
    echo "usage: fleet-cleanup.sh [--dry-run]" >&2
    exit 2
fi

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

sweep /tmp/opencode 7 '*' '/tmp/opencode (>7d)'
sweep "$OC_DATA/snapshot" 14 '*' "$OC_DATA/snapshot (>14d)"
sweep "$OC_DATA/shell" 14 '*' "$OC_DATA/shell (>14d)"
sweep "$OC_DATA/worktree" none '*' "$OC_DATA/worktree"
sweep "$HOME/.scripts/.slim" 14 'scratch-target-*' "$HOME/.scripts/.slim/scratch-target-* (>14d)"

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