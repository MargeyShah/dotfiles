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
# roster: add a Host block there and it shows up in the picker. Only FLEET
# blocks qualify: a block pins an IP HostName (roster convention "Pin
# HostName (no DNS)"); service endpoints that live in the same file
# (github.com and friends: DNS-resolved) stay out. Each block is ONE machine —
# the picker shows its canonical (first) spelling, exactly as the config
# spells it (ssh matches the first pass case-sensitively), in the config's
# order (no sort), so the first Host block — Pistachio — is first in the
# picker. A block is hidden entirely when ANY of its aliases names the current
# machine (comparing both directions plus the hostname's first segment, so an
# "element-tunnel" alias is hidden on the "Element-Windows" host) — its
# alternate routes (LAN IP, service domains) go with it. An unreachable pick
# is woken first (wake-api on Pistachio: probe-first + capped wait, server-
# side — dotfiles/zsh/wol.zsh) before ssh.
function q(){
  local -a lines targets block
  local alias line a self selfseg bl target is_self
  local -A seen
  self="${(L)$(host_id)}"             # "Pine.localdomain" -> "pine"
  selfseg="${self%%[-.]*}"            # "element-windows" -> "element"
  # One line per FLEET block: its aliases space-joined, in config order.
  # Fleet = the block pins an IP HostName (roster convention: "Pin HostName
  # (no DNS)"); DNS-resolved service endpoints (github.com and friends) stay
  # out of the picker.
  lines=(${(f)"$(awk '
      BEGIN { ip = "^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$" }
      /^Host / {
          if (blk != "" && pinned && hn ~ ip) print aliases
          blk=1; pinned=0; hn=""; aliases=""
          for (i=2; i<=NF; i++) aliases = aliases (aliases ? " " : "") $i
          next
      }
      /^[ \t]+HostName[ \t]/ { pinned=1; hn=$2 }
      END { if (blk != "" && pinned && hn ~ ip) print aliases }
  ' ~/.ssh/config ~/.ssh/config.local 2>/dev/null)"})
  for line in "${lines[@]}"; do
    # A block is ONE machine: its aliases are the case forms plus alternate
    # routes (LAN IP, service domains). ${=line} splits it back into words —
    # the ssh -G probe must see ONE alias per query: "Macadamia macadamia"
    # as a single string matches no Host pattern and would hide the block.
    block=( ${=line} )
    # If ANY alias names the current machine (both directions, plus the
    # hostname's first segment — so an "element-tunnel" alias is hidden on
    # "Element-Windows"), the block IS the current machine: hide it whole,
    # alternate routes included.
    is_self=0
    for bl in "${block[@]}"; do
      bl="${(L)bl}"
      if [[ "$bl" == "$self" || "$self" == "$bl".* || "$self" == "$bl"-* ||
            "$bl" == "$self"* || "$bl" == "$selfseg"* ]]; then
        is_self=1
        break
      fi
    done
    (( is_self )) && continue
    # The picker shows the machine, not its routes: the block's canonical
    # (first) spelling, exactly as the config spells it.
    alias="${block[1]}"
    [[ "$alias" == *"*"* ]] && continue  # wildcards aren't dialable
    # Skip entries ssh can't resolve (broken HostName etc.)
    ssh -G "$alias" 2>/dev/null | awk '$1=="user"{found=1; exit} END{exit found?0:1}' || continue
    a="${(L)alias}"
    [[ -n "${seen[$a]:-}" ]] && continue                      # show once
    seen[$a]=1
    targets+=("$alias")
  done
  [[ ${#targets[@]} -eq 0 ]] && return 0
  # Owner rule: Pistachio (the wake-api/ansible anchor) lists FIRST for every
  # other box, regardless of roster file order. On Pistachio itself the block
  # is already hidden (self), so pi stays 0 and nothing moves.
  local pi=0 i
  for i in {1..${#targets[@]}}; do
    [[ "${(L)targets[$i]}" == "pistachio" ]] && { pi=$i; break }
  done
  if (( pi > 1 )); then
    targets=("${targets[$pi]}" "${(@)targets[1,$pi-1]}" "${(@)targets[$((pi+1)),$[#targets]]}")
  fi
  target="$(printf '%s\n' "${targets[@]}" | fzf)"
  [[ -z "$target" ]] && return 0
  # Wake-first: if the pick doesn't answer, wake it before dialing. The
  # wake-api (Pistachio) probes first and waits server-side (capped ≤300s),
  # so a false "down" (up but password-only) is harmless.
  if ! ssh -o BatchMode=yes -o ConnectTimeout=4 "$target" true 2>/dev/null; then
    if (( $+functions[wake] )); then
      wake "${(L)target}"
    fi
  fi
  ssh "$target"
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
