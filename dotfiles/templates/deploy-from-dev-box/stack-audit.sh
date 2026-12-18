#!/usr/bin/env bash
# stack-audit — one-pass git-state audit across an app's component set
# (fleet template: dotfiles/templates/deploy-from-dev-box). Run BEFORE any
# deploy (audit-then-deploy). Checks: signature coverage, author identities
# vs an allowlist, remote URLs (opt-in), dead SHA citations in docs,
# worktree cleanliness.
#
# Usage: stack-audit.sh [component-dir ...]
#        (default: all sibling dirs with a .git under the current dir)
# Exit:  0 = clean; 1 = at least one FAIL.
#
# Env:
#   STACK_AUDIT_ALLOWED_EMAILS  space/newline-separated allowlist for author
#                               checks. UNSET => the author check is SKIPPED
#                               with a loud note (never silently).
#   STACK_AUDIT_COLLAB_REPOS    regex; repos matching it keep non-allowlist
#                               authors as a NOTE (collaborator history
#                               expected) instead of a FAIL.
#   STACK_AUDIT_BANNED_REMOTE   regex; remotes matching it are flagged
#                               (owner-gated update). Unset => check skipped.
set -u

ALLOWED_EMAILS="${STACK_AUDIT_ALLOWED_EMAILS:-}"
COLLAB_REPOS="${STACK_AUDIT_COLLAB_REPOS:-}"
BANNED_REMOTE_PATTERN="${STACK_AUDIT_BANNED_REMOTE:-}"

component_dirs=()
if [ $# -gt 0 ]; then
  component_dirs=("$@")
else
  for d in */; do
    [ -d "$d/.git" ] && component_dirs+=("${d%/}")
  done
fi
[ ${#component_dirs[@]} -eq 0 ] && { echo "no component repos found"; exit 1; }

fails=0
fail() { echo "  FAIL: $*"; fails=$((fails+1)); }
ok()   { echo "  ok:   $*"; }

for repo in "${component_dirs[@]}"; do
  echo "== $repo =="
  refs=$(git -C "$repo" for-each-ref --format='%(refname:short)' refs/heads refs/tags | grep -v '^$' || true)
  [ -z "$refs" ] && { fail "no local refs"; continue; }

  # 1. signature coverage
  unsigned=$(git -C "$repo" log --format='%G?' $refs | grep -c '^[UN]' || true)
  if [ "$unsigned" -gt 0 ]; then fail "$unsigned unsigned/unverified commits on local refs"; else ok "all commits signed/verified"; fi

  # 2. author identities vs the allowlist
  if [ -z "$ALLOWED_EMAILS" ]; then
    echo "  note: STACK_AUDIT_ALLOWED_EMAILS unset — author check skipped"
  else
    bad_authors=$(git -C "$repo" log --format='%ae' $refs | sort -u | grep -vFf <(printf '%s\n' $ALLOWED_EMAILS) || true)
    if [ -n "$bad_authors" ]; then
      if [ -n "$COLLAB_REPOS" ] && echo "$repo" | grep -q "$COLLAB_REPOS"; then
        echo "  note: non-allowlist authors present (expected — collaborator history):"
        echo "$bad_authors" | sed 's/^/    /'
      else
        fail "author(s) outside allowlist: $(echo $bad_authors)"
      fi
    else
      ok "author identities within allowlist"
    fi
  fi

  # 3. remote URLs (opt-in)
  remotes=$(git -C "$repo" remote -v | awk '{print $2}' | sort -u || true)
  if [ -z "$BANNED_REMOTE_PATTERN" ]; then
    ok "remotes clean (no STACK_AUDIT_BANNED_REMOTE pattern set)"
  elif echo "$remotes" | grep -q "$BANNED_REMOTE_PATTERN"; then
    echo "  note: remote(s) carry the banned pattern (owner-gated update):"
    echo "$remotes" | sed 's/^/    /'
  else
    ok "remotes clean"
  fi

  # 4. dead SHA citations in tracked docs (note-level: asset hashes/base64
  #    tokens are known false positives — verify by hand)
  dead=$(git -C "$repo" grep -hoE '\b[0-9a-f]{7}\b' -- '*.md' 2>/dev/null | sort -u | while read -r s; do
    git -C "$repo" cat-file -e "$s" 2>/dev/null || echo "$s"
  done | head -20)
  if [ -n "$dead" ]; then
    echo "  note: unresolvable 7-hex tokens in docs (verify — asset hashes/base64 are false positives):"
    echo "$dead" | tr '\n' ' ' | sed 's/^/    /'; echo
  else
    ok "no dead SHA citations in docs"
  fi

  # 5. worktree cleanliness
  dirty=$(git -C "$repo" status --short | wc -l)
  [ "$dirty" -gt 0 ] && fail "$dirty dirty worktree entries" || ok "worktree clean"
done

echo
if [ "$fails" -gt 0 ]; then echo "AUDIT: $fails FAIL(s)"; exit 1; else echo "AUDIT: CLEAN"; exit 0; fi