# setup/q.ps1 — Windows PowerShell `q`: quick connect to other fleet hosts.
#
# Windows twin of dotfiles/zsh/config.zsh q(). The target list is derived
# at runtime from the ssh config (~/.ssh/config plus the machine-local
# ~/.ssh/config.local), so the ssh config is the single roster: add a Host
# block there and it shows up in the picker. Both files are parsed directly
# here — no dependence on the `Include ~/.ssh/config.local` line resolving.
#
# Only FLEET blocks qualify: a block pins an IP HostName (roster convention
# "Pin HostName (no DNS)"); service endpoints that live in the same file
# (github.com and friends: DNS-resolved) stay out. Each block is ONE machine
# — the picker shows its canonical (first) spelling, exactly as the config
# spells it (ssh matches the first pass case-sensitively), in config order
# (no sort), so Pistachio is hoisted to first for every other box (owner
# rule — it is the wake-api/ansible anchor). A block is hidden entirely when
# ANY of its aliases names the current machine ($env:COMPUTERNAME,
# case-insensitive, plus the hostname's first segment — so an "element"
# alias is hidden on "Element-Windows") — its alternate routes go with it.
# An unreachable pick is woken first (wake-api on Pistachio: probe-first +
# capped wait, server-side) before ssh dials it.
#
# Usage:
#   . "$env:USERPROFILE\.config\opencode\q.ps1"   # defines q (profile hook)
#   q                                              # pick + connect
#   q -ListOnly                                    # print targets, no prompt
#   powershell -NoProfile -ExecutionPolicy Bypass -File q.ps1 -ListOnly
#   powershell -NoProfile -ExecutionPolicy Bypass -File q.ps1 --selftest
param(
    [switch]$ListOnly,
    [switch]$SelfTest
)

function Get-QTargets {
    # Canonical (first) alias of every fleet block, in config order,
    # current machine hidden, deduplicated case-insensitively, with
    # Pistachio hoisted to first. Returns a string array (possibly empty).
    $sshDir = Join-Path $env:USERPROFILE '.ssh'
    # Read config.local explicitly, before config, so local blocks are
    # available even if OpenSSH Include parsing differs across Windows builds.
    $configFiles = @(
        (Join-Path $sshDir 'config.local'),
        (Join-Path $sshDir 'config')
    )

    # Collect Host blocks from both files, in order: @{ Aliases; HostName }.
    $blocks = @()
    foreach ($configFile in $configFiles) {
        if (-not (Test-Path -LiteralPath $configFile)) { continue }
        $current = $null
        foreach ($line in Get-Content -LiteralPath $configFile) {
            if ($line -match '^\s*Host\s+(.+)$') {
                if ($null -ne $current) { $blocks += $current }
                $current = @{
                    Aliases  = @($Matches[1] -split '\s+' | Where-Object { $_ -ne '' })
                    HostName = $null
                }
            }
            elseif ($null -ne $current -and $line -match '^\s*HostName\s+(\S+)') {
                # First HostName wins (ssh: first obtained value applies).
                if ($null -eq $current.HostName) { $current.HostName = $Matches[1] }
            }
        }
        if ($null -ne $current) { $blocks += $current }
    }

    $self = $env:COMPUTERNAME
    $selfSeg = $null
    if (-not [string]::IsNullOrEmpty($self)) {
        $selfSeg = ($self -split '[-.]')[0]
    }

    $targets = @()
    $seen = @{}
    foreach ($block in $blocks) {
        if ($block.Aliases.Count -eq 0) { continue }

        # Hide the current machine's whole block: any alias naming it
        # (case-insensitive) or its first segment (element on
        # Element-Windows), or an alias that is a prefix segment of it.
        $isSelf = $false
        if (-not [string]::IsNullOrEmpty($self)) {
            foreach ($alias in $block.Aliases) {
                if ($alias -ieq $self -or $alias -ieq $selfSeg -or
                    $self.StartsWith($alias, [System.StringComparison]::OrdinalIgnoreCase) -or
                    $alias.StartsWith($self, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $isSelf = $true
                    break
                }
            }
        }
        if ($isSelf) { continue }

        if ($block.HostName -notmatch '^\d+\.\d+\.\d+\.\d+$') { continue }  # fleet = IP HostName
        if ($block.Aliases -match '[*?]') { continue }        # all aliases must be dialable
        $canonical = $block.Aliases[0]
        if ($seen.ContainsKey($canonical)) { continue }       # dedupe, case-insensitive
        $seen[$canonical] = $true
        $targets += $canonical
    }

    # Owner rule: Pistachio first for every other box. On Pistachio itself
    # its block is already hidden, so nothing moves.
    $pi = -1
    for ($i = 0; $i -lt $targets.Count; $i++) {
        if ($targets[$i] -ieq 'Pistachio') { $pi = $i; break }
    }
    if ($pi -gt 0) {
        $hoisted = $targets[$pi]
        if ($pi -eq $targets.Count - 1) {
            $targets = @($hoisted) + @($targets[0..($pi - 1)])
        }
        else {
            $targets = @($hoisted) + @($targets[0..($pi - 1)]) + @($targets[($pi + 1)..($targets.Count - 1)])
        }
    }

    # Plain return: callers wrap in @() — a comma return would make @()
    # collect one array-of-array and break $targets[$index - 1].
    return $targets
}

function q {
    param(
        [switch]$ListOnly,
        [switch]$SelfTest
    )
    $targets = @(Get-QTargets)
    if ($ListOnly -or $SelfTest) {
        $targets | ForEach-Object { Write-Output $_ }
        return
    }
    if ($targets.Count -eq 0) { return }

    $selected = $null
    if (Get-Command fzf -ErrorAction SilentlyContinue) {
        $picked = @($targets | & fzf)
        if ($picked.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($picked[0])) {
            $selected = $picked[0].Trim()
        }
    }
    else {
        for ($i = 0; $i -lt $targets.Count; $i++) {
            Write-Host "  $($i + 1)) $($targets[$i])"
        }
        $answer = Read-Host 'q: select a host (number, blank to cancel)'
        if ([string]::IsNullOrWhiteSpace($answer)) { return }
        $index = 0
        if (-not [int]::TryParse($answer.Trim(), [ref]$index)) { return }
        if ($index -lt 1 -or $index -gt $targets.Count) { return }
        $selected = $targets[$index - 1]
    }
    if ([string]::IsNullOrWhiteSpace($selected)) { return }

    # Wake-first: if the pick doesn't answer, wake it before dialing. The
    # wake-api (Pistachio) probes first and waits server-side (capped
    # <=300s), so a false "down" (up but password-only) is harmless.
    & ssh -o BatchMode=yes -o ConnectTimeout=4 $selected true 2>$null
    if ($LASTEXITCODE -ne 0) {
        try {
            Invoke-RestMethod -Method Post -Uri "http://192.168.0.2:8086/wake/$selected" -TimeoutSec 330 | Out-Null
        }
        catch {
            # Wake-api unreachable / already up: dial anyway, ssh reports it.
        }
    }
    & ssh $selected
}

# -File (or dot-sourced with an explicit switch): print the target list
# without prompting. Plain dot-sourcing (profile hook) only defines q.
if ($ListOnly -or $SelfTest) {
    @(Get-QTargets) | ForEach-Object { Write-Output $_ }
    return
}
