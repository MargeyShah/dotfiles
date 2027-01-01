#!/usr/bin/env bash
# project-image.sh — per-project dependency images on top of oc-worker-base.
#
# A container worker runs ephemeral (--rm, no mounts); jobs that need
# project dependencies would otherwise install them per job. This script
# bakes the deps into a tagged image instead:
#
#   oc-worker-proj-<slug>:<dep-hash>   (node: FROM oc-worker-base:latest;
#                                       rust/bun: their own base, see below)
#
# dep-hash = sha256 (first 12 hex) over the project's lockfiles — the
# image is keyed to the lockfile STATE, so a job can pick the matching
# image by hash. Rebuild is skipped when the tag exists (build-once per
# hash). Provision a worker on a project image with
# provision.sh --image oc-worker-proj-<slug>:<hash>.
#
# Usage:
#   project-image.sh --project <dir> [--dry-run]   build/ensure the image
#   project-image.sh --list                        list project images
#   project-image.sh --prune --project <dir>...     drop stale project tags
#
# Options:
#   --runtime <r>   container|podman|docker (default: auto-detect, same
#                   probing as provision.sh — ssh PATH gaps included)
#   --dry-run       print actions, execute nothing (existence checks
#                   become informational)
#
# Languages: node (package-lock.json | pnpm-lock.yaml | yarn.lock, FROM
# oc-worker-base), rust (Cargo.lock at the root or the nearest nested
# Cargo.toml+Cargo.lock dir, e.g. backend/ or packages/discord-rs/, FROM
# rust:<toolchain>-bookworm with a cargo-chef cook deps layer), and bun
# (bun.lock, FROM oven/bun). Python projects: clear v1 error (the worker
# base is node-only); the extension point is a python3 apt layer in the
# Dockerfile case. Other ecosystems: extend language_of() + the case below.
#
# PRUNE SAFETY: --prune deletes project tags that are NOT the current
# tag of a listed --project dir (stale hashes / retired projects).
# oc-worker-base is NEVER touched (owner rule: ASK before base — this
# script refuses by construction). Without --project, --prune only
# reports.
set -euo pipefail

PROJECTS=() MODE="" DRYRUN=0 RUNTIME="" RT_BIN="" DEPSRC="" DEPHASH=""

die() { echo "project-image: $*" >&2; exit 1; }
info() { echo "project-image: $*"; }

resolve_rt_bin() {
  local cand resolved
  for cand in "$1" "/opt/homebrew/bin/$1" "/usr/local/bin/$1" "/usr/bin/$1"; do
    if resolved="$(command -v "$cand" 2>/dev/null)"; then echo "$resolved"; return 0; fi
  done
  return 1
}
detect_runtime() {
  if [ -n "$RUNTIME" ]; then
    RT_BIN="$(resolve_rt_bin "$RUNTIME")" || die "--runtime $RUNTIME not resolvable"
    return 0
  fi
  local r
  for r in container podman docker; do
    if RT_BIN="$(resolve_rt_bin "$r")"; then RUNTIME="$r"; return 0; fi
  done
  die "no container runtime found (container/podman/docker)"
}

rt_images() { case "$RUNTIME" in
  container) "$RT_BIN" image ls 2>/dev/null ;;
  # podman/docker normalize unqualified tags under localhost/ in listings
  # (apple container does NOT) — the script's convention is unqualified
  # (oc-worker-base:latest), so strip the prefix or every exact-match check
  # (base-exists, build-once skip, prune matching) misses on podman.
  *) "$RT_BIN" images --format "{{.Repository}}:{{.Tag}}" 2>/dev/null |
       sed -e 's|^localhost/||' -e 's|^docker.io/library/||' ;;
esac; }
rt_image_exists() {  # $1 = repo:tag — container image ls is columnar
  if [ "$RUNTIME" = container ]; then
    "$RT_BIN" image ls 2>/dev/null |
      awk -v r="${1%%:*}" -v t="${1##*:}" '$1==r && $2==t {found=1} END {exit !found}'
  else
    # here-string, not a pipe: grep -q exits early and pipefail would
    # report the producer's SIGPIPE instead of the match.
    grep -qx "$1" <<<"$(rt_images)"
  fi
}
rt_rmi() { case "$RUNTIME" in
  container) "$RT_BIN" image rm "$1" 2>/dev/null || "$RT_BIN" image delete "$1" 2>/dev/null ;;
  *) "$RT_BIN" rmi "$1" ;;
esac; }

# --- dep-hash + language ------------------------------------------------------
# Nearest dir at/below $1 (depth <= 3, skipping target/node_modules/.git)
# holding Cargo.toml + Cargo.lock; echoes the dir or returns 1.
rust_root_of() {
  local dir="$1" depth cand
  [ -f "$dir/Cargo.toml" ] && [ -f "$dir/Cargo.lock" ] && { printf '%s\n' "$dir"; return 0; }
  for depth in 2 3; do
    while IFS= read -r cand; do
      case "$cand" in */target/*|*/node_modules/*|*/.git/*) continue ;; esac
      [ -f "${cand%/*}/Cargo.toml" ] && { printf '%s\n' "${cand%/*}"; return 0; }
    done < <(find "$dir" -mindepth "$depth" -maxdepth "$depth" -type f -name Cargo.lock 2>/dev/null | sort)
  done
  return 1
}

# Nearest dir at/below $1 (depth <= 3, skipping target/node_modules/.git)
# holding bun.lock; echoes the dir or returns 1.
bun_root_of() {
  local dir="$1" depth cand
  [ -f "$dir/bun.lock" ] && { printf '%s\n' "$dir"; return 0; }
  for depth in 2 3; do
    while IFS= read -r cand; do
      case "$cand" in */target/*|*/node_modules/*|*/.git/*) continue ;; esac
      printf '%s\n' "${cand%/*}"; return 0
    done < <(find "$dir" -mindepth "$depth" -maxdepth "$depth" -type f -name bun.lock 2>/dev/null | sort)
  done
  return 1
}

# Rust toolchain pin for a rust root: parse channel from
# rust-toolchain.toml (or the bare version in rust-toolchain), else 1.90.
rust_toolchain_version() {
  local root="$1" raw=""
  if [ -f "$root/rust-toolchain.toml" ]; then
    raw="$(sed -n -E 's/^[[:space:]]*channel[[:space:]]*=[[:space:]]*"?([^"'"'"'[:space:]]+)"?.*/\1/p' "$root/rust-toolchain.toml" | head -n 1)"
  elif [ -f "$root/rust-toolchain" ]; then
    raw="$(sed -n 's/^[[:space:]]*//;T;s/^[[:space:]]*//p' "$root/rust-toolchain" | grep -v '^#' | head -n 1 || true)"
    raw="${raw%%[[:space:]]*}"
  fi
  if [[ $raw =~ ^[0-9]+(\.[0-9]+)*$ ]] || [[ $raw =~ ^(stable|nightly|beta)(-[0-9]{4}-[0-9]{2}-[0-9]{2})?$ ]]; then
    printf '%s\n' "$raw"
  else
    printf '%s\n' "1.90"
  fi
}

# Sets DEPSRC (space-separated lockfile paths, relative to $dir) and
# DEPHASH (12-hex hash) in the current shell — call directly, not in
# $(...), or the globals would be lost in the subshell.
dep_hash() {
  local dir="$1" files=() f lang=""
  lang="$(language_of "$dir" 2>/dev/null || true)"
  case "$lang" in
    rust)
      local rr; rr="$(rust_root_of "$dir")" || die "no Cargo.toml+Cargo.lock in $dir (rust)"
      files+=("$rr/Cargo.lock")
      [ -f "$rr/rust-toolchain.toml" ] && files+=("$rr/rust-toolchain.toml")
      [ -f "$rr/rust-toolchain" ] && files+=("$rr/rust-toolchain")
      ;;
    bun)
      local br; br="$(bun_root_of "$dir")" || die "no bun.lock in $dir (bun)"
      files+=("$br/bun.lock")
      ;;
    *)
      for f in package-lock.json pnpm-lock.yaml yarn.lock requirements.txt \
               poetry.lock uv.lock; do
        [ -f "$dir/$f" ] && files+=("$dir/$f")
      done
      ;;
  esac
  [ "${#files[@]}" -gt 0 ] || die "no supported lockfile in $dir (node: package-lock/pnpm-lock/yarn; python: requirements/poetry/uv; rust: Cargo.lock; bun: bun.lock)"
  DEPSRC=""
  for f in "${files[@]}"; do DEPSRC="$DEPSRC ${f#$dir/}"; done
  DEPSRC="${DEPSRC# }"
  DEPHASH="$(cat "${files[@]}" | shasum -a 256 | cut -c1-12)"
}

language_of() {
  local dir="$1"
  # Root bun.lock outranks package.json: bun projects carry both.
  [ -f "$dir/bun.lock" ] && { echo bun; return 0; }
  if [ -f "$dir/Cargo.toml" ] && [ -f "$dir/Cargo.lock" ]; then echo rust; return 0; fi
  if [ -f "$dir/package.json" ]; then echo node; return 0; fi
  if [ -f "$dir/requirements.txt" ] || [ -f "$dir/pyproject.toml" ] \
     || [ -f "$dir/poetry.lock" ] || [ -f "$dir/uv.lock" ]; then echo python; return 0; fi
  # Nested workspaces: backend/ or packages/discord-rs/ (rust), a nested
  # frontend/ with bun.lock. Root markers above keep existing projects
  # (e.g. a node root over a nested crate) on their v1 language.
  if rust_root_of "$dir" >/dev/null 2>&1; then echo rust; return 0; fi
  if bun_root_of "$dir" >/dev/null 2>&1; then echo bun; return 0; fi
  return 1
}

# --- build --------------------------------------------------------------------
build_image() {
  local dir="$1"
  [ -d "$dir" ] || die "project dir not found: $dir"
  dir="$(cd "$dir" && pwd)"
  local slug hash lang tag
  slug="$(basename "$dir" | tr -cd 'a-z0-9-_')"
  [ -n "$slug" ] || die "cannot slug-ify project dir: $dir"
  dep_hash "$dir"; hash="$DEPHASH"
  lang="$(language_of "$dir")" || die "unsupported project in $dir (no package.json / python / Cargo.lock / bun.lock markers) — extend language_of() + the Dockerfile case"
  if [ "$lang" = python ]; then
    die "python projects are NOT supported in v1 — the worker base (node:22-slim) carries no python/pip. Extension point: add an apt-get python3 layer to the Dockerfile case below (image grows ~100MB; the worker's node stays intact)."
  fi
  local rust_root="" bun_root="" rust_tag="1.90"
  case "$lang" in
    rust) rust_root="$(rust_root_of "$dir")"; rust_tag="$(rust_toolchain_version "$rust_root")" ;;
    bun)  bun_root="$(bun_root_of "$dir")" ;;
  esac
  tag="oc-worker-proj-$slug:$hash"

  detect_runtime
  # Only node rides oc-worker-base; rust/bun pull their own base image.
  if [ "$lang" = node ]; then
    if [ "$DRYRUN" != 1 ]; then
      rt_image_exists oc-worker-base:latest || die "oc-worker-base:latest missing — build it first (provision.sh)"
    else
      rt_image_exists oc-worker-base:latest || info "(dry-run) base image not visible — build-once chain assumed"
    fi
  fi

  if [ "$DRYRUN" != 1 ] && rt_image_exists "$tag"; then
    info "image present, build-once skip: $tag (deps unchanged)"
    info "tag -> $tag"
    return 0
  fi

  # Stage ONLY the dependency inputs into the build context (the project
  # source itself is NOT baked — jobs bring their own checkout; the image
  # is keyed to the lockfile state via the hash tag).
  local tmp; tmp="$(mktemp -d)"
  local staged=0 f manifest rel
  case "$lang" in
    rust)
      # Stage only the manifests cargo-chef's planner needs: the root
      # Cargo.toml/Cargo.lock (+ toolchain pin) and every member
      # Cargo.toml under the rust root, relative paths preserved. No
      # crate sources — jobs sync those in and reuse the cooked target/.
      cp "$rust_root/Cargo.lock" "$tmp/"; staged=1
      while IFS= read -r -d '' manifest; do
        rel="${manifest#$rust_root/}"
        mkdir -p "$tmp/$(dirname "$rel")"; cp "$manifest" "$tmp/$rel"
      done < <(find "$rust_root" \( -type d \( -name target -o -name node_modules -o -name .git \) -prune \) -o -type f -name Cargo.toml -print0)
      for f in rust-toolchain.toml rust-toolchain; do
        [ -f "$rust_root/$f" ] && cp "$rust_root/$f" "$tmp/"
      done
      ;;
    bun)
      for f in package.json bun.lock; do
        if [ -f "$bun_root/$f" ]; then cp "$bun_root/$f" "$tmp/"; staged=1; fi
      done
      ;;
    *)
      for f in package.json package-lock.json pnpm-lock.yaml yarn.lock \
               requirements.txt pyproject.toml poetry.lock uv.lock; do
        if [ -f "$dir/$f" ]; then cp "$dir/$f" "$tmp/"; staged=1; fi
      done
      ;;
  esac
  [ "$staged" = 1 ] || { rm -rf "$tmp"; die "nothing to stage from $dir"; }

  {
    echo "# Generated by project-image.sh — dependency base for $slug (hash $hash)."
    echo "# deps source: $DEPSRC"
    case "$lang" in
      rust)
        echo "FROM rust:$rust_tag-bookworm"
        echo "WORKDIR /deps"
        echo "RUN apt-get update && apt-get install -y --no-install-recommends libsqlite3-dev pkg-config build-essential ca-certificates && rm -rf /var/lib/apt/lists/*"
        echo "RUN cargo install cargo-chef --locked --version 0.1.71"
        echo "COPY . ./"
        echo "RUN set -e; for m in \$(find . -name Cargo.toml -not -path './target/*'); do if grep -q '^\\[package\\]' \"\$m\"; then d=\$(dirname \"\$m\"); mkdir -p \"\$d/src\"; [ -f \"\$d/src/main.rs\" ] || printf 'fn main() {}\\n' > \"\$d/src/main.rs\"; fi; done; cargo chef prepare --recipe-path recipe.json"
        echo "RUN cargo chef cook --release --tests --recipe-path recipe.json"
        ;;
      bun)
        echo "FROM oven/bun:1"
        echo "WORKDIR /deps"
        echo "COPY . ./"
        echo "RUN bun install --frozen-lockfile && rm -rf /root/.bun/install/cache"
        ;;
      node)
        echo "FROM oc-worker-base:latest"
        echo "WORKDIR /deps"
        echo "COPY . ./"
        cat <<'EOF'
RUN if [ -f pnpm-lock.yaml ]; then corepack enable pnpm && pnpm install --frozen-lockfile; \
    elif [ -f yarn.lock ]; then corepack enable yarn && yarn install --frozen-lockfile; \
    else npm ci --ignore-scripts; fi && rm -rf /root/.npm /root/.cache
EOF
        ;;
    esac
  } > "$tmp/Dockerfile"

  info "building $tag (lang=$lang deps=$DEPSRC)"
  if [ "$DRYRUN" = 1 ]; then
    info "+ $RT_BIN build -t $tag -f $tmp/Dockerfile $tmp"
  else
    ( cd "$tmp" && "$RT_BIN" build -t "$tag" -f Dockerfile . )
  fi
  rm -rf "$tmp"
  info "tag -> $tag"
}

# --- list / prune --------------------------------------------------------------
rt_proj_tags() {  # project image tags in repo:tag form (container ls is columnar)
  local lines; lines="$(rt_images | grep "^oc-worker-proj-" || true)"
  [ -n "$lines" ] || return 0
  if [ "$RUNTIME" = container ]; then
    printf '%s\n' "$lines" | awk '{print $1":"$2}'
  else
    printf '%s\n' "$lines"
  fi
}

do_list() {
  detect_runtime
  local t; t="$(rt_proj_tags)"
  if [ -n "$t" ]; then printf '%s\n' "$t"; else echo "(no project images)"; fi
}

do_prune() {
  detect_runtime
  local all; all="$(rt_proj_tags)"
  [ -n "$all" ] || { info "no project images — nothing to prune"; return 0; }
  if [ "${#PROJECTS[@]}" -eq 0 ]; then
    info "project tags present (pass --project <dir>... to prune stale ones):"
    printf '%s\n' "$all" | sed 's/^/  /'
    return 0
  fi
  # KEEP set = current tags of the listed project dirs.
  local keep=() dir slug hash tag
  for dir in "${PROJECTS[@]}"; do
    [ -d "$dir" ] || { info "skip (dir not found): $dir"; continue; }
    dir="$(cd "$dir" && pwd)"
    slug="$(basename "$dir" | tr -cd 'a-z0-9-_')"
    dep_hash "$dir"; hash="$DEPHASH"
    keep+=("oc-worker-proj-$slug:$hash")
  done
  local stale
  stale="$(comm -23 <(printf '%s\n' "$all" | LC_ALL=C sort) <(printf '%s\n' "${keep[@]}" | LC_ALL=C sort) || true)"
  [ -n "$stale" ] || { info "no stale project tags (all current or unlisted)"; return 0; }
  printf '%s\n' "$stale" | while read -r t; do
    [ -n "$t" ] || continue
    if [ "$DRYRUN" = 1 ]; then echo "+ would remove stale tag: $t"; else
      info "removing stale project tag: $t"
      rt_rmi "$t" || info "  (remove failed — in use? left in place)"
    fi
  done
  info "prune done — oc-worker-base untouched (owner rule: ASK before base)"
}

# --- args ---------------------------------------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    --project) PROJECTS+=("${2:?}"); shift 2 ;;
    --list) MODE=list; shift ;;
    --prune) MODE=prune; shift ;;
    --dry-run) DRYRUN=1; shift ;;
    --runtime) RUNTIME="${2:?}"; shift 2 ;;
    -h|--help) sed -n '2,39p' "$0"; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

if [ -z "$MODE" ]; then MODE=build; fi   # --project without --list/--prune => build
case "$MODE" in
  build) [ "${#PROJECTS[@]}" -gt 0 ] || die "--project <dir> required for build"; build_image "${PROJECTS[0]}" ;;
  list) do_list ;;
  prune) do_prune ;;
esac