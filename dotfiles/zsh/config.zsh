# ---------- Distrobox ----------
# `box` enters a Distrobox from the host shell. If exactly one container exists
# it enters that one directly; with several it shows an fzf picker.
box() {
    local -a boxes
    local b
    while IFS= read -r b; do
        [ -n "$b" ] && boxes+=("$b")
    done < <(
        distrobox list --no-color 2>/dev/null \
            | awk -F'|' 'NF >= 2 { n = $2; gsub(/^[ \t]+|[ \t]+$/, "", n); if (n != "" && n != "NAME") print n }'
    )

    if [ ${#boxes} -eq 0 ]; then
        echo "box: no Distrobox containers found" >&2
        return 1
    fi

    local choice
    if [ ${#boxes} -eq 1 ]; then
        choice="${boxes[1]}"
    else
        choice="$(printf '%s\n' "${boxes[@]}" | fzf --prompt='box> ')" || return 0
        [ -n "$choice" ] || return 0
    fi

    distrobox enter "$choice"
}

# ---------- Repo helpers ----------
function run()
{
	for var in "$@"
	do
		${HOME}/scripts/$var.sh
	done
}

matrixup() {
  cd $HOME/matrix-docker-ansible-deploy
  git pull && just update
  ansible-playbook -i inventory/hosts setup.yml --tags=setup-all,start --vault-password-file inventory/host_vars/matrix.thegrand.co/pass.txt
  cd -
}

dotfiles() {
  $HOME/.scripts/setup/fresh_install.sh
}

nvimup() {
  bash "$HOME/.scripts/setup/fresh_install.sh" --nvim
}

# Converge this box to the repo: pull, re-link the managed dotfiles, install
# only new deps, refresh the nvim mirror, and clear zinit's snippet cache.
dotfilesup() {
  bash "$HOME/.scripts/setup/fresh_install.sh" --update
}

# ---------- SSH hosts ----------
# Quick connect to other fleet hosts (used by q()). The target list is
# derived at runtime from the ssh config (~/.ssh/config plus the machine-local
# ~/.ssh/config.local that it Includes), so the ssh config is the single
# roster: add a Host block there and it shows up in the picker. Only blocks
# that pin a HostName are fleet hosts — service endpoints that live in the
# same file (github.com and friends: DNS-resolved, no HostName) stay out of
# the picker. Hostnames are
# emitted exactly as spelled in the config (ssh matches the first pass
# case-sensitively) and in the config's order (no sort), so the first Host
# block — Pistachio — is first in the picker. The config lists each capitalised
# host in both cases, so the picker de-dupes case-insensitively (first spelling
# wins). The current machine is filtered out case-insensitively, comparing both
# directions plus the hostname's first segment (so an "element-tunnel" alias is
# still hidden on the "Element-Windows" host).
function q(){
  local -a aliases targets
  local alias a self selfseg
  local -A seen
  self="${(L)$(host_id)}"             # "Pine.localdomain" -> "pine"
  selfseg="${self%%[-.]*}"            # "element-windows" -> "element"
  aliases=(${(f)"$(awk '
      /^Host / {
          if (blk != "" && pinned) print aliases
          blk=1; pinned=0; aliases=""
          for (i=2; i<=NF; i++) aliases = aliases (aliases ? " " : "") $i
          next
      }
      /^[ \t]+HostName[ \t]/ { pinned=1 }
      END { if (blk != "" && pinned) print aliases }
  ' ~/.ssh/config ~/.ssh/config.local 2>/dev/null)"})
  for alias in "${aliases[@]}"; do
    [[ "$alias" == *"*"* ]] && continue  # wildcards aren't dialable
    # Skip entries ssh can't resolve (broken HostName etc.)
    ssh -G "$alias" 2>/dev/null | awk '$1=="user"{found=1; exit} END{exit found?0:1}' || continue
    a="${(L)alias}"
    [[ "$a" == "$self" ]] && continue
    [[ "$self" == "$a".* || "$self" == "$a"-* ]] && continue  # hostname extends alias
    [[ "$a" == "$self"* || "$a" == "$selfseg"* ]] && continue # alias extends hostname
    [[ -n "${seen[$a]:-}" ]] && continue                      # capitalised + lowercase forms -> show once
    seen[$a]=1
    targets+=("$alias")
  done
  [[ ${#targets[@]} -eq 0 ]] && return 0
  ssh $(printf '%s\n' "${targets[@]}" | fzf)
}

# ---------- Process helpers ----------
function run_disowned() {
  "$@" & disown
}

function dos() {
  # run_disowned and silenced
  run_disowned "$@" 1>/dev/null 2>/dev/null
}

function dcexec() {
  sudo docker exec -it "$@"
}
