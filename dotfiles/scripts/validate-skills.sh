#!/usr/bin/env bash
# Validate skills against the agentskills.io standard (skills-ref).
#
# Usage: validate-skills.sh [skill-root ...]
#   Default root: .config/opencode/skills/ (this repo).
#   Pass one or more roots; each immediate subdirectory containing a
#   SKILL.md is validated.
#
# Requires: skills-ref  (npm install -g skills-ref)
set -euo pipefail

if ! command -v skills-ref >/dev/null 2>&1; then
  echo "skills-ref not found — install with: npm install -g skills-ref" >&2
  exit 2
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ "$#" -eq 0 ]; then
  set -- "$HERE/.config/opencode/skills"
fi

fail=0
for root in "$@"; do
  if [ ! -d "$root" ]; then
    echo "skip (no such dir): $root" >&2
    continue
  fi
  for d in "$root"/*/; do
    [ -f "${d}SKILL.md" ] || continue
    n="$(basename "$d")"
    if skills-ref validate "$d" >/dev/null 2>&1; then
      echo "PASS $n"
    else
      echo "FAIL $n"
      skills-ref validate "$d" 2>&1 | sed 's/^/    /'
      fail=1
    fi
  done
done

if [ "$fail" -ne 0 ]; then
  echo "skills validation FAILED" >&2
fi
exit "$fail"