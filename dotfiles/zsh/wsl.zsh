# ---------- WSL ----------
if is_env wsl; then
    # LS_COLORS fix for WSL2 folder coloring. Can't move to another file.
    LS_COLORS="ow=01;36;40" && export LS_COLORS

    # WSL pbcopy (copy to Windows clipboard)
    pbcopy() {
        printf '\033]52;c;%s\a' "$(base64 -w0)"
    }
fi
