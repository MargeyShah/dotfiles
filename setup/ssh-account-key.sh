#!/usr/bin/env bash
# Thin wrapper: set up one extra git-account identity on this box. All the
# work lives in lib.sh's ssh_git_identity() — this only makes it callable
# non-interactively (positional args) for fleet scripts / manual use.
# Machine-local only: the key, ~/.ssh/config.local alias, ~/.gitconfig-<acct>
# and includeIf are never committed to a repo.
#
# usage: ssh-account-key.sh <site> <account> [email]
#   e.g. ssh-account-key.sh github.com some-account
#   (no email arg on github.com -> the account's no-reply address is used,
#   so the real one never enters public commit history)
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/lib.sh"
mkdir -p "$TEMP_DIR"   # step() appends to $STEP_LOG inside it
ssh_git_identity "$@"