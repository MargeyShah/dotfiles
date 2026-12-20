#!/usr/bin/env bash
# vendor-openai-plugins.sh — vendor four openai/plugins skill packages into
# dotfiles/.config/opencode/skills/ (FLATTENED — the ctx-* vendoring pattern).
#
# Usage:
#   vendor-openai-plugins.sh          vendor the PINNED commit recorded in the lock
#   vendor-openai-plugins.sh --repin  record current origin/main HEAD as the new
#                                     pin (SHA + commit date) in the lock, then
#                                     vendor it. Re-pinning is deliberate; the
#                                     script never silently moves the pin.
#
# Requires: git (and core grep/sed/awk/findutils). Resolves every path from this
# script's own location, so it works from any cwd.
#
# Idempotency contract: running twice with the same pin produces NO diff in the
# vendored tree and NO diff in the lock. Before copying, the script removes
# exactly the dirs listed in the lock's [vendored-skills] section (the cleanup
# manifest) — skills NOT in that list (the pre-existing fleet skills) are never
# touched. Vendored dirs are script-owned: local edits inside them are reverted
# on the next run.
#
# Provenance / attribution: see vendor-openai-plugins.lock (generated next to
# this script) and docs/openai-plugins.md.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SKILLS_DIR="$REPO_ROOT/dotfiles/.config/opencode/skills"
LOCK="$SCRIPT_DIR/vendor-openai-plugins.lock"

REPO="https://github.com/openai/plugins"
PACKAGES=(build-ios-apps build-macos-apps build-web-apps expo)

# ---------------------------------------------------------------------------
# SKIP LIST — package-relative paths under plugins/. Hard-coded; why each is
# skipped:
#
#  1. expo/skills/codex-expo-run-actions/ — ENTIRE skill: wires the Codex app's
#     Run button for Expo projects (environment.toml action + bootstrap
#     reference). No opencode equivalent exists.
#  2. build-macos-apps/skills/build-run-debug/references/run-button-bootstrap.md
#     — single reference file: the Codex-run bootstrap contract
#     (script/build_and_run.sh + .codex/environments/environment.toml shape).
#     The build-run-debug skill itself is KEPT minus this file; the two
#     SKILL.md files that referenced it are cleaned by the sanitize ops below.
#
# Also: NO commands/*.md is copied — those are plugin-shell workflows, not
# skills. (Two of them, build-macos-apps fix-codesign-error + test-macos-app,
# are converted to opencode command shims separately — outside this script.)
# ---------------------------------------------------------------------------
SKIP_SKILLS=(
  "expo/skills/codex-expo-run-actions"
)
SKIP_FILES=(
  "build-macos-apps/skills/build-run-debug/references/run-button-bootstrap.md"
)

is_skipped_skill() { # $1 = package-relative path "pkg/skills/name"
  local s
  for s in "${SKIP_SKILLS[@]}"; do
    [ "$1" = "$s" ] && return 0
  done
  return 1
}

# ---------------------------------------------------------------------------
# SANITIZE OPS — applied AFTER copying. The skip list removes Codex-runtime
# FILES, but kept skills carry Codex-Run-button passages in their prose (they
# cross-reference the skipped bootstrap) plus runtime names at matching
# surfaces and body guidance. The ops below remove/replace exactly those
# lines. Each anchor must match EXACTLY ONE whole line, else the script fails
# loudly — re-pin drift must be reviewed by hand, never silently patched. Ops
# are pure line drops/replacements; no other content changes.
# ---------------------------------------------------------------------------
drop_line() { # $1 file, $2 exact whole line
  local file="$1" line="$2" n
  n="$(grep -Fx -c -e "$line" -- "$file" || true)"
  if [ "$n" -ne 1 ]; then
    echo "vendor-openai-plugins: sanitize anchor not unique in $file (found $n, expected 1):" >&2
    echo "  $line" >&2
    exit 1
  fi
  grep -Fxv -e "$line" -- "$file" > "$file.tmp"
  mv "$file.tmp" "$file"
}

replace_line() { # $1 file, $2 exact old line, $3 exact new line
  local file="$1" old="$2" new="$3" n
  n="$(grep -Fx -c -e "$old" -- "$file" || true)"
  if [ "$n" -ne 1 ]; then
    echo "vendor-openai-plugins: sanitize anchor not unique in $file (found $n, expected 1):" >&2
    echo "  $old" >&2
    exit 1
  fi
  SAN_OLD="$old" SAN_NEW="$new" awk '{ if ($0 == ENVIRON["SAN_OLD"]) print ENVIRON["SAN_NEW"]; else print }' \
    "$file" > "$file.tmp"
  mv "$file.tmp" "$file"
}

sanitize_vendored() {
  local f

  # build-run-debug/SKILL.md — remove Codex Run-button wiring; all build/run/
  # debug guidance stays.
  f="$SKILLS_DIR/build-run-debug/SKILL.md"

  # Quick Start: drop the Run-button clause from the 3-line sentence (the
  # remaining two lines still read as one sentence).
  drop_line "$f" 'wire `.codex/environments/environment.toml` so the Codex app shows a Run button,'

  # Workflow step 3: drop the whole bullet pointing at the skipped bootstrap
  # reference (3 wrapped lines).
  drop_line "$f" '   - Use `references/run-button-bootstrap.md` as the canonical source for the'
  drop_line "$f" '     script shape and exact environment file format. Do not fork a second'
  drop_line "$f" '     authoritative snippet in another skill or command.'

  # Workflow step 4 — the entire step is environment.toml/Run-action wiring;
  # it goes away with its five sub-bullets.
  drop_line "$f" '4. Write `.codex/environments/environment.toml` at the project root once the script exists.'
  drop_line "$f" '   - Use this exact placement: `.codex/environments/environment.toml`.'
  drop_line "$f" '   - Use the exact action shape in `references/run-button-bootstrap.md`.'
  drop_line "$f" '   - This file is what gives the user a Codex app Run button wired to the script.'
  drop_line "$f" '   - If the project already has this file, update the `Run` action command to point at `./script/build_and_run.sh` instead of creating a duplicate action.'
  drop_line "$f" '   - Keep this Codex environment config separate from Swift app source files.'

  # Renumber the remaining workflow steps (5-8 -> 4-7).
  replace_line "$f" '5. Build and run through the script.' '4. Build and run through the script.'
  replace_line "$f" '6. Summarize failures correctly.' '5. Summarize failures correctly.'
  replace_line "$f" '7. Debug the right way.' '6. Debug the right way.'
  replace_line "$f" '8. Use Xcode-aware MCP tooling only when it helps.' '7. Use Xcode-aware MCP tooling only when it helps.'

  # References section: its only entry was the skipped bootstrap file, so the
  # whole section goes (the skill keeps no references/ dir upstream either).
  drop_line "$f" '## References'
  drop_line "$f" '- `references/run-button-bootstrap.md`: canonical `build_and_run.sh` and `.codex/environments/environment.toml` contract.'

  # Guardrails: the environment.toml rule.
  drop_line "$f" '- Do not write `.codex/environments/environment.toml` before the run script exists, and do not point the Run action at a stale script path.'

  # swiftui-patterns/SKILL.md — drop the two Run-button scaffolding lines that
  # reference the skipped bootstrap. Checklist item 5 is the LAST item (1-5),
  # so no renumber is needed. Rest of the skill is untouched.
  f="$SKILLS_DIR/swiftui-patterns/SKILL.md"
  drop_line "$f" '- For a new app scaffold, also create one project-local `script/build_and_run.sh` and `.codex/environments/environment.toml` so the Codex app Run button works immediately. Use the exact bootstrap contract from `build-run-debug` and its `references/run-button-bootstrap.md` file rather than inventing a second variant here.'
  drop_line "$f" '5. Keep `script/build_and_run.sh` and `.codex/environments/environment.toml` separate from app source.'

  # ios-simulator-browser/SKILL.md — the frontmatter description names the
  # Codex in-app browser AT THE MATCHING SURFACE (the description is what
  # agents see when deciding whether to load the skill; a Codex-runtime
  # name there misleads matching in opencode). Runtime-agnostic wording;
  # the rest of the line is untouched.
  f="$SKILLS_DIR/ios-simulator-browser/SKILL.md"
  replace_line "$f" \
    'description: Mirror an iOS Simulator into the Codex in-app browser and render SwiftUI previews from importable Swift packages in that simulator with hot reload. Use when a user wants to watch or interact with an iOS app in the browser, see a SwiftUI preview outside Xcode Canvas, iterate live on a preview, or capture browser-visible simulator proof.' \
    'description: Mirror an iOS Simulator into a browser and render SwiftUI previews from importable Swift packages in that simulator with hot reload. Use when a user wants to watch or interact with an iOS app in the browser, see a SwiftUI preview outside Xcode Canvas, iterate live on a preview, or capture browser-visible simulator proof.'

  # ios-simulator-browser/SKILL.md — body step 3 named the Codex in-app
  # browser (the description op covers frontmatter only); same
  # runtime-agnostic wording so frontmatter and body agree.
  replace_line "$f" \
    '3. Open the exact local preview URL printed by `serve-sim` in the Codex in-app browser.' \
    '3. Open the exact local preview URL printed by `serve-sim` in a browser.'

  # shadcn-best-practices/mcp.md — the runtime-comparison table carries a
  # Codex config row (the OpenCode row — the one our agents need — stays;
  # the table reads fine without the Codex row).
  f="$SKILLS_DIR/shadcn-best-practices/mcp.md"
  drop_line "$f" '| Codex | `~/.codex/config.toml` (manual) |'
}

normalize_vendored() {
  # Frontmatter normalization for the agentskills standard (skills-ref;
  # dotfiles/scripts/validate-skills.sh is the enforcement surface on re-pins).
  # Two VALUE-AGNOSTIC passes over the vendored set only (EXPECTED_NAMES —
  # pre-existing fleet skills are never touched), FRONTMATTER-SCOPED: body
  # code blocks can carry column-0 name:/version: lines (expo-deployment
  # does) — whole-file matching would abort or corrupt.
  # - drop the top-level `version:` line where present (inert in opencode;
  #   not a standard field). Upstream version bumps are tolerated — the value
  #   carries no semantics we act on.
  # - align the frontmatter `name:` to the directory name (the standard
  #   requires dir==name; opencode keys discovery/invocation on the DIR name
  #   — smoke-verified 2026-20 — so the display label follows the dir).
  # Structural surprises abort: >1 frontmatter version line or !=1 name line.
  local name f
  for name in "${EXPECTED_NAMES[@]}"; do
    f="$SKILLS_DIR/$name/SKILL.md"
    [ -f "$f" ] || continue
    awk -v dir="$name" '
      NR==1 && $0=="---" { infm=1; print; next }
      infm && $0=="---" { infm=0; print; next }
      infm && /^version:/ { nv++; next }
      infm && /^name:/ { nn++; sub(/^name: .*/, "name: " dir); print; next }
      { print }
      END { if (nv > 1 || nn != 1) exit 3 }
    ' "$f" > "$f.tmp" || {
      rm -f "$f.tmp"
      echo "vendor-openai-plugins: normalize: $f frontmatter structure unexpected (>1 version line or !=1 name line in frontmatter)" >&2
      exit 1
    }
    # Preserve the upstream file mode (the tmp is created with the default
    # umask; one upstream SKILL.md — react-best-practices — ships executable).
    # Portable: GNU `stat -c %a`, BSD `stat -f %Lp` (both octal numeric).
    # Fail loud if neither works — a swallowed failure would churn the git
    # mode bit on the next diff review.
    mode="$(stat -c %a -- "$f" 2>/dev/null || stat -f %Lp -- "$f" 2>/dev/null)"
    if [ -z "$mode" ]; then
      echo "vendor-openai-plugins: normalize: could not read file mode for $f" >&2
      exit 1
    fi
    chmod "$mode" "$f.tmp"
    mv "$f.tmp" "$f"
  done
}

# ---------------------------------------------------------------------------
# Clone helpers
# ---------------------------------------------------------------------------
emit_skills() { # prints "<pkg> <skill-dir-name>" per non-skipped skill, in order
  local pkg d name rel
  for pkg in "${PACKAGES[@]}"; do
    for d in "$CLONE_DIR/plugins/$pkg/skills"/*/; do
      [ -d "$d" ] || continue
      name="$(basename "$d")"
      rel="$pkg/skills/$name"
      is_skipped_skill "$rel" && continue
      printf '%s %s\n' "$pkg" "$name"
    done
  done
}

pkg_skill_count() { # $1 = pkg
  local pkg="$1" n=0
  while read -r p _; do
    [ "$p" = "$pkg" ] && n=$((n + 1))
  done < <(emit_skills)
  printf '%s' "$n"
}

manifest_field() { # $1 = pkg, $2 = json key (top-level, 2-space indent)
  sed -n "s/^  \"$2\": *\"\\([^\"]*\\)\".*/\\1/p" \
    "$CLONE_DIR/plugins/$1/.codex-plugin/plugin.json" | head -n1
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
usage() {
  cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [--repin]
  (no args)  vendor the commit pinned in $(basename "$LOCK")
  --repin    record current $REPO main HEAD as the new pin, then vendor it
EOF
}

REPIN=0
case "${1:-}" in
  --repin)     REPIN=1 ;;
  --help|-h)   usage; exit 0 ;;
  "")          ;;
  *)           echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
esac
if [ "$#" -gt 1 ]; then echo "too many arguments" >&2; usage >&2; exit 2; fi

command -v git >/dev/null 2>&1 || { echo "git is required" >&2; exit 2; }
[ -d "$SKILLS_DIR" ] || { echo "missing skills dir: $SKILLS_DIR" >&2; exit 1; }

CLONE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vendor-openai-plugins.XXXXXX")"
# shellcheck disable=SC2064  # expand CLONE_DIR now, on purpose
trap "rm -rf '$CLONE_DIR'" EXIT

echo "==> cloning $REPO (depth 1, blob:none, sparse)"
git clone --quiet --depth 1 --filter=blob:none --sparse "$REPO" "$CLONE_DIR"
git -C "$CLONE_DIR" sparse-checkout set "${PACKAGES[@]/#/plugins/}"

HEAD_SHA="$(git -C "$CLONE_DIR" rev-parse HEAD)"
if [ "$REPIN" -eq 1 ]; then
  PIN="$HEAD_SHA"
  echo "==> repin: recording HEAD $PIN"
else
  [ -f "$LOCK" ] || { echo "no lock at $LOCK — run once with --repin to record the initial pin" >&2; exit 2; }
  PIN="$(sed -n 's/^PIN=//p' "$LOCK" | head -n1)"
  [ -n "$PIN" ] || { echo "lock has no PIN= line: $LOCK" >&2; exit 2; }
  if [ "$PIN" != "$HEAD_SHA" ]; then
    echo "==> pin $PIN differs from main HEAD $HEAD_SHA — fetching the pin"
    git -C "$CLONE_DIR" fetch --quiet --depth 1 origin "$PIN" >/dev/null 2>&1 \
      || git -C "$CLONE_DIR" fetch --quiet origin "$PIN" >/dev/null 2>&1 \
      || { echo "cannot fetch pinned SHA $PIN (unreachable?) — re-pin deliberately with --repin" >&2; exit 1; }
  fi
fi
PIN_DATE="$(git -C "$CLONE_DIR" log -1 --format=%cI "$PIN")"
git -C "$CLONE_DIR" checkout --quiet --detach "$PIN"

# Derive the expected vendored set from the clone (post skip-list).
SKILL_LIST=()
while read -r pkg name; do
  [ -n "$pkg" ] && SKILL_LIST+=("$pkg $name")
done < <(emit_skills)
if [ "${#SKILL_LIST[@]}" -eq 0 ]; then
  echo "no skills derived from $REPO@$PIN — refusing to write an empty lock" >&2
  exit 1
fi
EXPECTED_NAMES=()
for entry in "${SKILL_LIST[@]}"; do
  EXPECTED_NAMES+=("${entry#* }")
done

# Cleanup phase: remove exactly the dirs the PREVIOUS lock recorded as
# vendored. Never touches anything else under SKILLS_DIR.
if [ -f "$LOCK" ]; then
  while read -r name; do
    [ -n "$name" ] || continue
    case "$name" in
      */*|*..*|"") echo "malformed vendored name in lock: '$name'" >&2; exit 1 ;;
    esac
    rm -rf -- "$SKILLS_DIR/$name"
  done < <(awk '/^\[vendored-skills\]/{f=1;next} /^\[/{f=0} f && NF && $0 !~ /^#/' "$LOCK")
fi

# Collision guard: an expected name still present after cleanup belongs to a
# skill this script does not own — refuse to overwrite it.
for name in "${EXPECTED_NAMES[@]}"; do
  if [ -e "$SKILLS_DIR/$name" ]; then
    echo "collision: $SKILLS_DIR/$name exists and is not a tracked vendored dir — refusing to overwrite" >&2
    exit 1
  fi
done

# Copy phase: skills/* subdirs only, flattened; skip list applied; empty dirs
# (git cannot track them upstream, so any empty dir here came from a skip) go.
for entry in "${SKILL_LIST[@]}"; do
  pkg="${entry%% *}"; name="${entry#* }"
  cp -a "$CLONE_DIR/plugins/$pkg/skills/$name" "$SKILLS_DIR/$name"
  for sf in "${SKIP_FILES[@]}"; do
    case "$sf" in
      "$pkg/skills/$name"/*) rm -f -- "$SKILLS_DIR/$name/${sf#"$pkg/skills/$name/"}" ;;
    esac
  done
  find "$SKILLS_DIR/$name" -type d -empty -delete
done

sanitize_vendored
normalize_vendored

# Sanity: every expected skill landed; no skipped skill leaked.
for name in "${EXPECTED_NAMES[@]}"; do
  [ -f "$SKILLS_DIR/$name/SKILL.md" ] || { echo "missing vendored skill: $name" >&2; exit 1; }
done
for s in "${SKIP_SKILLS[@]}"; do
  [ ! -e "$SKILLS_DIR/${s##*/}" ] || { echo "skip list leaked: $s" >&2; exit 1; }
done

# ---------------------------------------------------------------------------
# Lock phase — regenerated deterministically (same pin => identical bytes).
# ---------------------------------------------------------------------------
{
  cat <<'HDR'
# vendor-openai-plugins.lock — GENERATED by vendor-openai-plugins.sh; do not hand-edit.
# Re-pin deliberately:  dotfiles/scripts/vendor-openai-plugins.sh --repin
# The [vendored-skills] list is the cleanup manifest: a re-run removes exactly
# those dirs under dotfiles/.config/opencode/skills/ before recopying. Skills
# NOT listed there (the pre-existing fleet skills) are never touched.
# Vendored dirs are script-owned: local edits inside them are reverted next run.
HDR
  printf 'REPO=%s\n' "$REPO"
  printf 'PIN=%s\n' "$PIN"
  printf 'PIN_DATE=%s\n' "$PIN_DATE"
  printf 'EXPECTED_SKILLS=%s\n' "${#EXPECTED_NAMES[@]}"

  echo
  echo '# Per-package: parsed from .codex-plugin/plugin.json at the pin.'
  for pkg in "${PACKAGES[@]}"; do
    echo
    echo "[package $pkg]"
    printf 'manifest-name=%s\n' "$(manifest_field "$pkg" name)"
    printf 'version=%s\n'      "$(manifest_field "$pkg" version)"
    printf 'license=%s\n'      "$(manifest_field "$pkg" license)"
    printf 'skills=%s\n'       "$(pkg_skill_count "$pkg")"
  done

  echo
  echo '[skip]'
  echo '# Whole skills (package-relative under plugins/):'
  for s in "${SKIP_SKILLS[@]}"; do echo "#   $s"; done
  echo '#   reason: codex-expo-run-actions wires the Codex app Run button for Expo;'
  echo '#   no opencode equivalent.'
  echo '# Single files:'
  for s in "${SKIP_FILES[@]}"; do echo "#   $s"; done
  echo '#   reason: Codex-run bootstrap contract; build-run-debug is KEPT minus this'
  echo '#   file (the SKILL.md passages referencing it are removed — see [sanitize]).'
  echo '# commands/*.md: never copied (plugin-shell workflows). fix-codesign-error and'
  echo '# test-macos-app are converted to opencode command shims separately.'

  echo
  echo '[sanitize]'
  echo '# Exact whole-line ops applied after copying (ops + per-op rationale in'
  echo '# vendor-openai-plugins.sh, function sanitize_vendored):'
  echo '#   build-run-debug/SKILL.md — dropped the Codex Run-button clause (Quick Start),'
  echo '#     the bootstrap-reference bullet (step 3), step 4 (environment.toml wiring +'
  echo '#     sub-bullets), the References section (only entry was the skipped file), and'
  echo '#     the environment.toml guardrail; renumbered workflow steps 5-8 -> 4-7.'
  echo '#   swiftui-patterns/SKILL.md — dropped the two Run-button scaffolding bullets'
  echo '#     (new-app-scaffold bullet + checklist item 5, the last item).'
  echo '#   ios-simulator-browser/SKILL.md — replaced the Codex in-app browser name in'
  echo '#     the frontmatter description (the matching surface) AND body step 3 with'
  echo '#     runtime-agnostic wording (frontmatter + body agree).'
  echo '#   shadcn-best-practices/mcp.md — dropped the Codex runtime-comparison row'
  echo '#     (the OpenCode row stays).'
  echo '# Rationale: kept skills carried the forbidden Codex markers in prose; the'
  echo '# description/body ops remove runtime names from matching surfaces and body'
  echo '# guidance; the mcp.md row is a .codex path (plan marker set).'
  echo '# Mechanism: every op is an exact whole-line match (grep -Fx) asserted to match'
  echo '# EXACTLY ONE line of its target file.'
  echo '# Drift behavior: on a re-pin where an anchor no longer matches uniquely, the'
  echo '# script ABORTS (exit 1) at the offending op — before the lock is written. It'
  echo '# never skips an op and never records a pin it could not fully vendor; the'
  echo '# vendored tree is rebuilt from scratch on the next run.'
  echo '# normalize (frontmatter -> agentskills standard; value-agnostic, vendored'
  echo '# set only): dropped the top-level version: line where present (inert in'
  echo '# opencode; not a standard field) and aligned frontmatter name: to the'
  echo '# directory name (standard requires dir==name; opencode keys discovery/'
  echo '# invocation on the dir — smoke-verified 2026-20). validate-skills.sh is'
  echo '# the enforcement surface on re-pins.'

  echo
  echo '[attribution]'
  echo '# - openai/plugins ships NO root LICENSE; per-package manifests declare MIT'
  echo '#   (build-ios-apps, build-macos-apps, build-web-apps, expo — all MIT).'
  echo '# - expo package carries its own LICENSE: The MIT License (MIT),'
  echo '#   Copyright (c) 2025-present 650 Industries, Inc. (aka Expo); upstream is'
  echo '#   github.com/expo/skills.'
  echo '# - build-web-apps/skills/react-best-practices is vendored VERCEL content;'
  echo '#   its frontmatter keeps author: vercel (metadata block).'
  echo '# - Copy scope: each package'"'"'s skills/* only (SKILL.md, references/, agents/'
  echo '#   skill-level metadata). Package shells (.codex-plugin/, agents/, assets/,'
  echo '#   commands/, .mcp.json, README) are NOT copied.'

  echo
  echo '[vendored-skills]'
  printf '%s\n' "${EXPECTED_NAMES[@]}" | LC_ALL=C sort
} > "$LOCK"

echo "==> pinned $REPO @ $PIN ($PIN_DATE)"
echo "==> vendored ${#EXPECTED_NAMES[@]} skills into $SKILLS_DIR"
echo "==> lock: $LOCK"