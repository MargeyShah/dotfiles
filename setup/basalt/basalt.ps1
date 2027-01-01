<#
.SYNOPSIS
    Single manager for the Basalt LLM server on this host: environment
    setup, server lifecycle, game/VRAM guard, GPU power policy, and the
    logon daemon that ties them together.

.DESCRIPTION
    Replaces the ad-hoc pile (setup.ps1, register-basalt-power-tasks.ps1,
    game-guard.ps1, basalt-power-watch.ps1, start_basalt.vbs + its Startup
    shortcut) with one repo-managed script. Deployed next to the server as
    <Basalt>\basalt.ps1.

    Two launch mechanisms, split by privilege (owner decision — Option B):
      * The DAEMON runs UNELEVATED from a Startup-folder lnk ("Basalt
        Monitor.lnk" -> wscript.exe + hidden bin\BasaltDaemonHidden.vbs ->
        bin\BasaltMonitor.exe -Mode daemon; BasaltMonitor.exe is a renamed
        powershell.exe copy so Task Manager shows a friendly name — NOT a
        Basalt-original file). The VBS hop keeps the logon launch windowless:
        a .lnk default WindowStyle=1 would pop a closable console window (the
        0xC000013A trap). It owns the server lifecycle + the game/VRAM guard.
        NO power logic (nvidia-smi -pl needs Administrator, which it does not
        have).
      * The POWER cap runs in ONE elevated scheduled task ("basalt-power",
        registered by `-Mode power-tasks`): BasaltMonitor.exe -Mode power
        applies the 400 W loaded / 600 W idle policy. One UAC click, once.

    `install` (unelevated, never needs admin) creates the exe copies + the
    Startup lnk, removes the interim basalt-game-guard task + Startup
    remnants, configures, and starts the daemon. It does NOT touch the power
    tasks; if the legacy basalt-power-watch / basalt-power-resume tasks still
    exist and the merged basalt-power task is absent, it prints the one-time
    elevated command (`-Mode power-tasks`) and continues.

    Modes:
      install       deploy self + BasaltMonitor.exe/BasaltServer.exe, create
                    the Startup lnk, remove the game-guard task + Startup
                    remnants, configure, start the daemon; warn if the power
                    tasks still need the one-time merge.
      update        fetch the GitHub release (stable only), swap the engine
                    bin exes + serve tree, rebuild .venv, relaunch the daemon.
      configure     set engine.idle-unload (and optionally server.queue-timeout)
                    in bin\basalt_config.json via targeted in-place edits.
      restart       stop the daemon, stop the server, start it, wait for health.
      daemon        resident loop (UNELEVATED): keep the server up (crash-loop
                    guarded) and drain+unload when a watched game / launcher
                    child runs or free VRAM drops below the threshold. No power.
      power         resident loop (ELEVATED, the basalt-power task): the GPU
                    power cap — 400 W loaded / 600 W idle, legacy power-watch
                    semantics. Overridable per GPU via gpu-policy.json next
                    to this script (rendered by the ansible llm_engine lane
                    from fleet_gpu_profiles; absent -> defaults stand), incl.
                    an optional clock lock/restore (-lgc/-rgc, fail-soft).
                    Exits non-zero if not elevated.
      power-tasks   ONE-TIME (elevated): register the merged basalt-power task
                    and remove the legacy basalt-power-watch/resume tasks.
      gamecheck     read-only diagnostic: run the game-detection logic ONCE
                    against live processes (the exact Get-GameActive code
                    path) and print the decision the guard WOULD make —
                    stdout only, no writes, no unload/drain, server optional.
      status        one-shot health/state/power(read-only)/task/daemon report.

    The daemon owns the server lifecycle: nothing else launches or kills
    Basalt. The basalt-power task's action points at THIS script (-Mode power),
    so basalt.ps1 edits affect power behavior on the next task restart. The
    legacy basalt-power-watch.ps1 FILE is left on the host (install never
    deletes it) even though the merged task no longer uses it.

.PARAMETER Mode
    One of install/update/configure/restart/daemon/power/power-tasks/
    gamecheck/status. Default status.

.PARAMETER ThresholdMiB
    Unload the model when engine.vram_free_mib drops below this while a
    model is loaded (default 6000).

.PARAMETER PollSeconds
    Daemon poll interval (default 10).

.PARAMETER GameProcesses
    Explicit process names (no .exe) that count as "a game is running"; when
    any is present and a model is loaded, the daemon drains + unloads.

.PARAMETER Launchers
    Game-launcher process names whose child processes count as games (default
    steam, heronite-rs). Lightweight: launcher children are only enumerated
    while a launcher is actually running.

.PARAMETER LauncherNoise
    Launcher-internal process names/patterns excluded from game detection
    (steam, steamwebhelper*, steamservice*, chime*, gameoverlayui*,
    bootstrapper, crashpad_handler, heronite-rs, conhost*, msedgewebview2*).
    Wildcards allowed. These are launcher-internal SYSTEM helpers — including
    always-running Windows ones (conhost is the console host Windows spawns
    for console children; e2e-proven: an unlisted conhost latches the sticky
    set permanently and never prunes) — never games. -LauncherNoise is the
    owner-tunable knob for launcher-specific helpers discovered later: add
    their names/patterns here instead of touching the detection logic.

.PARAMETER Version
    Basalt release version for `update` (e.g. 0.8.0). Default: latest
    STABLE release — pre-releases are never used.

.PARAMETER QueueTimeoutSeconds
    configure: also set server.queue-timeout to this value (seconds). 0 =
    leave queue-timeout untouched.

.EXAMPLE
    .\basalt.ps1 status
.EXAMPLE
    .\basalt.ps1 install
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\basalt.ps1 -Mode daemon -PollSeconds 10 -GameProcesses gameA,gameB
#>
[CmdletBinding()]
param(
    [ValidateSet('install', 'update', 'configure', 'restart', 'daemon', 'power', 'power-tasks', 'gamecheck', 'status')]
    [string]$Mode = 'status',
    [int]$ThresholdMiB = 6000,
    [int]$PollSeconds = 10,
    [string[]]$GameProcesses = @(),
    [string[]]$Launchers = @('steam', 'heronite-rs'),
    [string[]]$LauncherNoise = @('steam', 'steamwebhelper*', 'steamservice*', 'chime*', 'gameoverlayui*', 'bootstrapper', 'crashpad_handler', 'heronite-rs', 'conhost*', 'msedgewebview2*'),
    [string]$Version = '',
    [int]$QueueTimeoutSeconds = 0
)

$ErrorActionPreference = 'Continue'

# ---- paths (fixed to this host's Basalt install; never script-relative) ----
$B = Join-Path $env:USERPROFILE 'Apps\Personal\Basalt'
$BinDir = Join-Path $B 'bin'
$ConfigPath = Join-Path $BinDir 'basalt_config.json'
$KeyFile = Join-Path $B 'api_key.txt'
$VenvPython = Join-Path $B '.venv\Scripts\python.exe'
$BasaltServerExe = Join-Path $B '.venv\Scripts\BasaltServer.exe'
$EngineExe = Join-Path $BinDir 'basalt.exe'
$ServerLog = Join-Path $BinDir 'basalt.log'
$DaemonLog = Join-Path $env:LOCALAPPDATA 'basalt-daemon.log'
$DaemonState = Join-Path $env:LOCALAPPDATA 'basalt-daemon.state'
$BaseUrl = 'http://127.0.0.1:16394'
$DeployedScript = Join-Path $B 'basalt.ps1'
$DaemonExe = Join-Path $BinDir 'BasaltMonitor.exe'
$StopFile = Join-Path $B 'daemon.stop'
# PID-file identity (gate blocker 1): the daemon writes its own PID here; the
# lifecycle functions match ONLY this process. BasaltMonitor.exe is shared with
# the elevated power task (-Mode power), so "any BasaltMonitor.exe" matching
# would collide — the power process must stay invisible to daemon lifecycle.
$DaemonPidFile = Join-Path $B 'daemon.pid'
$StartupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
$StartupLnk = Join-Path $StartupDir 'Basalt Monitor.lnk'
# Privilege split (owner decision — Option B): the daemon (unelevated startup
# lnk) owns lifecycle + game guard; ONE elevated scheduled task owns the cap.
$GameGuardTask = 'basalt-game-guard'          # interim; install removes it
$PowerTask = 'basalt-power'                    # merged elevated power task
$LegacyPowerTasks = @('basalt-power-watch', 'basalt-power-resume')  # removed by power-tasks
$PowerLog = Join-Path $B 'basalt-power-watch.log'        # legacy name kept for continuity
$PowerStopFile = Join-Path $B 'basalt-power-watch.stop'  # legacy stop-file convention
$GitHubRepo = 'jesdga95/basalt'

# basalt-power-watch.ps1 bug fix, kept: $PSScriptRoot in a param default
# comes up empty when a Scheduled Task runs the script (its working
# directory is System32), which silently pointed resolution at System32.
# $PSCommandPath is set reliably for -File invocation; fall back to
# $PSScriptRoot, then cwd. Only used for the self-deploy path in install.
$ScriptDir = if ($PSCommandPath) { Split-Path -Parent $PSCommandPath }
             elseif ($PSScriptRoot) { $PSScriptRoot }
             else { (Get-Location).Path }

# ---- state classification + power-policy constants ----
# $ActiveStates/$IdleStates gate the daemon's game guard ("model loaded").
# The power constants below are used ONLY by `-Mode power` (the elevated
# basalt-power task); the daemon never calls nvidia-smi -pl (owner decision).
$ActiveStates = @('loading', 'reading', 'generating', 'idle')   # model loaded
$IdleStates = @('asleep', 'unloaded', 'failed')                 # model not loaded
$BusyStates = @($ActiveStates | Where-Object { $_ -ne 'idle' }) # engine-busy (in-flight request; sleep-guard)
$ActiveW = 400          # power cap while a model is loaded
$IdleW = 600            # power cap when unloaded (RTX 5090 card default)
$ConfirmPolls = 2       # consecutive idle polls before dropping the cap
# Fleet GPU policy override (owner 2026-12-23 — extend the power task to the
# per-GPU fleet_gpu_profiles dict): gpu-policy.json next to this script,
# rendered by the ansible llm_engine lane (Windows branch) from
# ansible/group_vars/all.yml. Keys: power_active_w, power_idle_w,
# clock_lock (nvidia-smi -lgc "min,max" MHz), clock_restore (-rgc). ABSENT /
# unparsable -> the defaults above stand (this script alone remains
# complete). The elevated basalt-power task re-reads on its next restart.
$GpuPolicyFile = Join-Path $B 'gpu-policy.json'
$script:ClockLock = $null       # null = no clock policy (skip lock AND restore)
$script:ClockRestore = $null

$script:ApiKey = ''
$script:LastMetricsError = 'no metrics attempt yet'
$script:IntendedPower = $null

# ---- logging ----
function Write-Log {
    param([string]$Tag, [string]$Message)
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Tag, $Message
    Write-Host $line
    try { Add-Content -LiteralPath $DaemonLog -Value $line -ErrorAction Stop } catch { }
}

function Read-ApiKey {
    if (Test-Path -LiteralPath $KeyFile) {
        $script:ApiKey = (Get-Content -LiteralPath $KeyFile -TotalCount 1).Trim()
    } else {
        $script:ApiKey = ''
        Write-Log 'auth' "no api_key.txt at $KeyFile (proceeding unauthenticated; /metrics will 401 and the cap will hold)"
    }
}

# ---- metrics ----
function Get-Metrics {
    # GET /metrics (JSON) with the Bearer key. Returns the parsed object,
    # or $null when unreachable/unparsable ($script:LastMetricsError says why).
    $script:LastMetricsError = ''
    $headers = @{ Accept = 'application/json' }
    if ($script:ApiKey) { $headers['Authorization'] = "Bearer $($script:ApiKey)" }
    try {
        return Invoke-RestMethod -Uri "$BaseUrl/metrics" -Headers $headers -TimeoutSec 10 -ErrorAction Stop
    } catch {
        $script:LastMetricsError = $_.Exception.Message
        return $null
    }
}

function Test-ServerUp {
    # TCP probe of the server port: up = listening (auth state irrelevant).
    $client = New-Object Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect('127.0.0.1', 16394, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne(2000)
        if ($ok -and $client.Connected) { return $true }
        return $false
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Wait-ServerUp {
    param([int]$TimeoutSeconds = 180)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-ServerUp) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

# ---- server lifecycle ----
function Get-ServerProcesses {
    # The Basalt server: whoever listens on :16394, plus any process whose
    # command line launches serve.server or the engine from $B\bin.
    # Returns a hashtable pid -> reason.
    $found = @{}
    try {
        foreach ($c in @(Get-NetTCPConnection -LocalPort 16394 -State Listen -ErrorAction Stop)) {
            $found[[int]$c.OwningProcess] = 'listening on :16394'
        }
    } catch { }
    foreach ($p in @(Get-CimInstance Win32_Process -ErrorAction Stop)) {
        if ($p.ProcessId -eq $PID) { continue }
        $cl = [string]$p.CommandLine
        if (-not $cl) { continue }
        if ($cl -match 'serve\.server') {
            $found[[int]$p.ProcessId] = 'commandline serve.server'
        } elseif ($cl -like "*$EngineExe*" -or $p.ExecutablePath -eq $EngineExe) {
            $found[[int]$p.ProcessId] = 'engine basalt.exe'
        }
    }
    return $found
}

function Stop-Server {
    $procs = Get-ServerProcesses
    if ($procs.Count -eq 0) {
        Write-Log 'stop' 'server not running'
        return $true
    }
    foreach ($procId in $procs.Keys) {
        Write-Log 'stop' ("stopping PID {0} ({1})" -f $procId, $procs[$procId])
        Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
    }
    # Bounded wait for the processes (and :16394) to release.
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline) {
        if ((Get-ServerProcesses).Count -eq 0) { return $true }
        Start-Sleep -Seconds 1
    }
    Write-Log 'stop' 'server processes still present after 15s'
    return $false
}

function Rotate-ServerLog {
    # Rotate the live server log into .prev, preserving any existing .prev as
    # a timestamped crash-evidence copy first (the old Move-Item destroyed the
    # previous crash log). Keep at most a couple of timestamped crash logs.
    if (-not (Test-Path -LiteralPath $ServerLog)) { return }
    $logName = Split-Path -Path $ServerLog -Leaf
    $prev = "$ServerLog.prev"
    if (Test-Path -LiteralPath $prev) {
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        Move-Item -LiteralPath $prev -Destination "$prev-$stamp.log" -Force -ErrorAction SilentlyContinue
    }
    Move-Item -LiteralPath $ServerLog -Destination $prev -Force -ErrorAction SilentlyContinue
    $stale = @(Get-ChildItem -LiteralPath $BinDir -Filter "$logName.prev-*.log" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -Skip 2)
    foreach ($s in $stale) { Remove-Item -LiteralPath $s.FullName -Force -ErrorAction SilentlyContinue }
}

function Start-Server {
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "config not found: $ConfigPath"
    }
    Rotate-ServerLog
    # Same invocation the live process uses: serve.server with the engine bin +
    # config; cwd $B so the relative --api-key-file api_key.txt resolves to
    # $B\api_key.txt. Hidden. stdout -> bin\basalt.log, stderr -> a sibling
    # file (Start-Process cannot share one redirect file between the streams).
    $launchArgs = @(
        '-m', 'serve.server',
        '--engine-bin', $EngineExe,
        '--config', $ConfigPath,
        '--api-key-file', 'api_key.txt'
    )
    # Prefer BasaltServer.exe (a named copy of the venv python, so Task Manager
    # / the daemon show "BasaltServer"); fall back to the venv python directly
    # if it is missing or fails to start (B1) — a lost copy must never strand
    # the daemon. Log which one was used.
    $launcher = $VenvPython
    $which = 'venv python (BasaltServer.exe missing)'
    if (Test-Path -LiteralPath $BasaltServerExe) {
        $launcher = $BasaltServerExe
        $which = 'BasaltServer.exe'
    }
    $ok = $false
    try {
        Start-Process -FilePath $launcher -ArgumentList $launchArgs -WorkingDirectory $B -WindowStyle Hidden `
            -RedirectStandardOutput $ServerLog -RedirectStandardError "$ServerLog.err" -ErrorAction Stop
        $ok = $true
    } catch {
        Write-Log 'start' "$which failed to start ($($_.Exception.Message))"
    }
    if (-not $ok -and $launcher -ne $VenvPython -and (Test-Path -LiteralPath $VenvPython)) {
        Write-Log 'start' 'falling back to the venv python directly'
        $launcher = $VenvPython
        $which = 'venv python (fallback)'
        Start-Process -FilePath $launcher -ArgumentList $launchArgs -WorkingDirectory $B -WindowStyle Hidden `
            -RedirectStandardOutput $ServerLog -RedirectStandardError "$ServerLog.err"
        $ok = $true
    }
    if (-not $ok) {
        throw "could not start the server (tried $BasaltServerExe then $VenvPython)"
    }
    Write-Log 'start' "launched via $which : $launcher -m serve.server --engine-bin $EngineExe --config $ConfigPath --api-key-file api_key.txt (cwd $B; log $ServerLog)"
}

# ---- GPU power state (READ-ONLY; status only) ----
# The daemon NEVER calls nvidia-smi -pl (it runs unelevated); the legacy
# basalt-power-watch tasks own the cap. Querying power.draw/power.limit needs
# no admin, so status can report it and degrade gracefully when nvidia-smi is
# unavailable.
function Get-GpuPower {
    try {
        $raw = & nvidia-smi '--query-gpu=power.draw,power.limit' '--format=csv,noheader,nounits' 2>$null |
            Select-Object -First 1
        if (-not $raw) { return $null }
        $parts = @($raw -split ',')
        $draw = $null; $limit = $null
        $d = 0.0; $l = 0.0
        if ([double]::TryParse($parts[0].Trim(), [ref]$d)) { $draw = $d }
        if ($parts.Count -gt 1 -and [double]::TryParse($parts[1].Trim(), [ref]$l)) { $limit = $l }
        return @{ draw = $draw; limit = $limit }
    } catch { }
    return $null
}

# ---- GPU power policy (ONLY for `-Mode power`, the elevated basalt-power
# task). The daemon never calls these — it runs unelevated. Legacy
# basalt-power-watch.ps1 semantics, folded in. ----
function Write-PowerLog {
    param([string]$Message)
    $line = '{0} [power] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    try { Add-Content -LiteralPath $PowerLog -Value $line -ErrorAction Stop } catch { }
}

function Get-CardLimit {
    param([string]$Field)   # power.limit | power.default_limit | power.min_limit
    try {
        $raw = & nvidia-smi "--query-gpu=$Field" '--format=csv,noheader,nounits' 2>$null |
            Select-Object -First 1
        $v = 0.0
        if ([double]::TryParse(($raw -split ',')[0].Trim(), [ref]$v)) { return $v }
    } catch { }
    return $null
}

function Set-PowerLimit {
    param([int]$Watts, [string]$Why)
    # Only act when the target differs from what we last applied (the legacy
    # watcher tracked $intended the same way).
    if ($null -ne $script:IntendedPower -and [math]::Abs($script:IntendedPower - $Watts) -le 0.5) {
        return $true
    }
    try {
        $raw = & nvidia-smi -pl $Watts 2>&1
        $code = $LASTEXITCODE
        $out = (($raw | ForEach-Object { "$_" }) -join ' ').Trim()
        Write-PowerLog ("nvidia-smi -pl {0} ({1}) -> exit {2} {3}" -f $Watts, $Why, $code, $out)
        if ($code -eq 0) { $script:IntendedPower = $Watts; return $true }
    } catch {
        Write-PowerLog ("nvidia-smi -pl {0} failed: {1}" -f $Watts, $_.Exception.Message)
    }
    return $false
}

# ---- GPU clock policy (ONLY -Mode power, elevated — same scope as -pl) ----
# Fleet gpu-policy.json clock_lock/clock_restore (null = no clock policy:
# these are clean no-ops). GeForce -lgc is community-verified, NOT
# officially documented (Volta+ per the manual) — a failure is LOGGED,
# never fatal, and the power loop keeps running (fail-soft, owner rule:
# the cap is the primary control).
function Set-GpuClock {
    param([string]$Why)
    if (-not $script:ClockLock) { return $true }
    try {
        $raw = & nvidia-smi -lgc $script:ClockLock 2>&1
        $code = $LASTEXITCODE
        $out = (($raw | ForEach-Object { "$_" }) -join ' ').Trim()
        Write-PowerLog ("nvidia-smi -lgc {0} ({1}) -> exit {2} {3}" -f $script:ClockLock, $Why, $code, $out)
        return ($code -eq 0)
    } catch {
        Write-PowerLog ("nvidia-smi -lgc failed: {0}" -f $_.Exception.Message)
    }
    return $false
}

function Reset-GpuClock {
    param([string]$Why)
    if (-not $script:ClockLock) { return $true }   # no policy -> nothing to restore
    $undo = if ($script:ClockRestore) { $script:ClockRestore } else { '-rgc' }
    try {
        $raw = & nvidia-smi $undo 2>&1
        $code = $LASTEXITCODE
        Write-PowerLog ("nvidia-smi {0} ({1}) -> exit {2}" -f $undo, $Why, $code)
        return ($code -eq 0)
    } catch {
        Write-PowerLog ("nvidia-smi {0} failed: {1}" -f $undo, $_.Exception.Message)
    }
    return $false
}

# ---- daemon / process lifecycle (stop-file protocol; owner correction) ----
function Get-DaemonProcesses {
    # PID-FILE identity (gate blocker 1). The daemon writes its own PID to
    # $DaemonPidFile at startup; this function resolves ONLY that process:
    #   * no/unparsable PID file            -> no daemon
    #   * PID gone, or the PID belongs to a process that is NOT a Basalt
    #     monitor running -Mode daemon (PID-reuse guard) -> stale file:
    #     remove it and report no daemon
    #   * otherwise                         -> the one daemon process
    # The elevated power task runs the SAME exe with -Mode power, so a
    # blanket "any BasaltMonitor.exe" match would collide (Stop-DaemonAndWait
    # would wait out / fail to kill the power loop, and Start-DaemonProcess
    # would refuse to start the real daemon). The power process is NEVER
    # visible here: its cmdline says -Mode power, and it never writes the
    # daemon PID file. Returns an array (0 or 1 elements) so the existing
    # callers (Stop-DaemonAndWait, Start-DaemonProcess, Show-Status) keep
    # their @( ... ).Count usage.
    $out = @()
    if (-not (Test-Path -LiteralPath $DaemonPidFile)) { return $out }
    $pidTxt = ''
    try { $pidTxt = ([string](Get-Content -LiteralPath $DaemonPidFile -TotalCount 1 -ErrorAction Stop)).Trim() } catch { }
    if ($pidTxt -notmatch '^\d+$') {
        Write-Log 'daemon' "PID file $DaemonPidFile is unparsable ('$pidTxt'); removing stale file"
        Remove-Item -LiteralPath $DaemonPidFile -Force -ErrorAction SilentlyContinue
        return $out
    }
    $pidNum = [int]$pidTxt
    $p = Get-CimInstance Win32_Process -Filter "ProcessId=$pidNum" -ErrorAction SilentlyContinue
    if (-not $p) {
        Write-Log 'daemon' "PID file names dead PID $pidNum; removing stale file"
        Remove-Item -LiteralPath $DaemonPidFile -Force -ErrorAction SilentlyContinue
        return $out
    }
    # PID-reuse / wrong-mode guard. Accept BasaltMonitor.exe (the renamed
    # powershell copy) or powershell/pwsh running basalt.ps1. When the cmdline
    # IS exposed, require it to reference basalt.ps1 -Mode daemon — a reused
    # PID, or the shared exe running -Mode power, then fails closed. When the
    # cmdline is NOT exposed (query rights), fall back to the process name.
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension([string]$p.Name)
    $nameOk = ($baseName -eq 'BasaltMonitor' -or $baseName -eq 'powershell' -or $baseName -eq 'pwsh')
    if (-not $nameOk) {
        Write-Log 'daemon' "PID $pidNum is '$($p.Name)', not a Basalt monitor; PID file stale — removing"
        Remove-Item -LiteralPath $DaemonPidFile -Force -ErrorAction SilentlyContinue
        return $out
    }
    $cl = [string]$p.CommandLine
    if ($cl -and -not ($cl -match 'basalt\.ps1' -and $cl -match '-Mode\s+daemon')) {
        Write-Log 'daemon' "PID $pidNum runs '$cl' — not the daemon (stale/reused PID file); removing"
        Remove-Item -LiteralPath $DaemonPidFile -Force -ErrorAction SilentlyContinue
        return $out
    }
    $out += $p
    return $out
}

function Stop-DaemonAndWait {
    param([string]$Reason = 'update')
    # B2/1e: signal the daemon to exit via a stop-file, then CONFIRM the daemon
    # process actually exited (bounded ~15s wait) BEFORE the caller stops the
    # server / swaps files. Force-kill by commandline match if it ignores the
    # stop-file. Finally remove the stop-file so the next daemon start is not
    # affected.
    Write-Log $Reason 'requesting daemon stop (writing stop-file)'
    try {
        Set-Content -LiteralPath $StopFile -Value ("stop requested {0} by {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Reason) -ErrorAction Stop
    } catch {
        Write-Log $Reason "could not write stop-file ($($_.Exception.Message)); will force-kill instead"
    }
    $deadline = (Get-Date).AddSeconds(15)
    $exited = $false
    while ((Get-Date) -lt $deadline) {
        if (@(Get-DaemonProcesses).Count -eq 0) { $exited = $true; break }
        Start-Sleep -Seconds 1
    }
    if ($exited) {
        Write-Log $Reason 'daemon exited cleanly'
    } else {
        $d = @(Get-DaemonProcesses)
        Write-Log $Reason ("daemon still running after 15s; force-killing {0} process(es)" -f $d.Count)
        foreach ($p in $d) {
            try { Stop-Process -Id ([int]$p.ProcessId) -Force -ErrorAction SilentlyContinue } catch { }
        }
        Start-Sleep -Seconds 1
    }
    if (Test-Path -LiteralPath $StopFile) {
        Remove-Item -LiteralPath $StopFile -Force -ErrorAction SilentlyContinue
    }
    # A force-killed daemon never reaches its own PID-file cleanup; drop the
    # (now dead) PID file here so the next Get-DaemonProcesses/Start does not
    # have to discover it stale.
    if (Test-Path -LiteralPath $DaemonPidFile) {
        Remove-Item -LiteralPath $DaemonPidFile -Force -ErrorAction SilentlyContinue
    }
}

function Start-DaemonProcess {
    # Launch the daemon via BasaltMonitor.exe (hidden), the same args the
    # Startup lnk uses. The daemon is a startup lnk (not a scheduled task), so
    # install/update/restart relaunch it this way.
    if (-not (Test-Path -LiteralPath $DaemonExe)) {
        Write-Log 'daemon' "BasaltMonitor.exe not found ($DaemonExe); cannot start the daemon (run: basalt.ps1 install)"
        return $false
    }
    if (@(Get-DaemonProcesses).Count -gt 0) {
        Write-Log 'daemon' 'a daemon instance is already running; not starting another'
        return $true
    }
    try {
        Start-Process -FilePath $DaemonExe `
            -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Mode daemon' -f $DeployedScript) `
            -WorkingDirectory $B -WindowStyle Hidden -ErrorAction Stop
        Write-Log 'daemon' "started $DaemonExe -Mode daemon (cwd $B)"
        return $true
    } catch {
        Write-Log 'daemon' "could not start the daemon: $($_.Exception.Message)"
        return $false
    }
}

function New-StartupShortcut {
    # Startup-folder .lnk (owner preference: visible in Task Manager > Startup
    # apps, NOT a scheduled task). Target = wscript.exe + bin\
    # BasaltDaemonHidden.vbs, which launches BasaltMonitor.exe -Mode daemon
    # HIDDEN (window-style 0, no wait) — the .lnk default WindowStyle=1 would
    # pop a VISIBLE, closable console window at logon (the trap that killed
    # the power task once, 0xC000013A). Working dir $B; the script path is
    # quoted inside the VBS. Needs no elevation.
    if (-not (Test-Path -LiteralPath $DaemonExe)) {
        Write-Log 'install' "daemon exe not found ($DaemonExe); cannot create the Startup shortcut"
        return $false
    }
    # Hidden launcher (mirrors bin\BasaltPowerHidden.vbs): written here BEFORE
    # the .lnk references it; rewritten every install (idempotent). One-shot,
    # hidden, no wait — NO restart loop on purpose: logon relaunch is the
    # recovery path.
    $DaemonVbs = Join-Path $BinDir 'BasaltDaemonHidden.vbs'
    @"
' Basalt daemon - hidden launcher (the Startup lnk's wscript target).
' Generated by basalt.ps1 -Mode install; do not edit by hand.
' One-shot, hidden (window-style 0), no wait (False). NO restart loop on
' purpose: Invoke-Daemon has clean exits (stop-file, single-instance mutex)
' that a relaunch loop would fight; logon relaunch is the recovery path.
Set sh = CreateObject("WScript.Shell")
q = Chr(34)
cmd = q & "$DaemonExe" & q & " -NoProfile -ExecutionPolicy Bypass -File " & q & "$DeployedScript" & q & " -Mode daemon"
sh.Run cmd, 0, False
"@ | Set-Content -LiteralPath $DaemonVbs -Encoding ASCII
    Write-Log 'install' "wrote hidden launcher $DaemonVbs"
    $sh = $null
    try { $sh = New-Object -ComObject WScript.Shell } catch {
        Write-Log 'warn' "WScript.Shell COM unavailable; cannot create the Startup shortcut: $($_.Exception.Message)"
        return $false
    }
    try {
        if (-not (Test-Path -LiteralPath $StartupDir)) {
            New-Item -ItemType Directory -Path $StartupDir -Force | Out-Null
        }
        $lnk = $sh.CreateShortcut($StartupLnk)
        $lnk.TargetPath = 'wscript.exe'
        $lnk.Arguments = ('"{0}"' -f $DaemonVbs)
        $lnk.WindowStyle = 0    # belt-and-braces; wscript.exe is windowless anyway
        $lnk.WorkingDirectory = $B
        $lnk.Description = 'Basalt daemon: keeps the LLM server up + game/VRAM guard'
        $lnk.Save()
        Write-Log 'install' "created Startup shortcut '$StartupLnk' -> wscript.exe $DaemonVbs -> $DaemonExe -Mode daemon (hidden)"
        return $true
    } catch {
        Write-Log 'warn' "could not create the Startup shortcut: $($_.Exception.Message)"
        return $false
    }
}

function Ensure-BasaltServerExe {
    # Named copy of the venv python so Task Manager / the daemon show
    # "BasaltServer" (the uv trampoline works renamed in the same dir). Called
    # from install (when the venv exists) and update (after the venv rebuild
    # wipes it). Start-Server falls back to python.exe if this is missing (B1),
    # so a lost copy can never strand the daemon.
    if (-not (Test-Path -LiteralPath $VenvPython)) {
        Write-Log 'install' "venv python not found ($VenvPython); skipping BasaltServer.exe (run: basalt.ps1 update)"
        return $false
    }
    try {
        Copy-Item -LiteralPath $VenvPython -Destination $BasaltServerExe -Force -ErrorAction Stop
        Write-Log 'install' "created $BasaltServerExe (named copy of venv python)"
        return $true
    } catch {
        Write-Log 'warn' "could not create BasaltServer.exe ($($_.Exception.Message)); Start-Server will fall back to python.exe"
        return $false
    }
}

function Ensure-DaemonExe {
    # (i) friendly-named exe copy so Task Manager shows "BasaltMonitor" (a
    # renamed powershell.exe — a Task Manager friendly-name trick, NOT a
    # Basalt-original file). Idempotent; called from BOTH install and update
    # (the power task's action runs it too, and the update swap never deletes
    # it — only the three basalt exes — so this just re-asserts it).
    Copy-Item (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') $DaemonExe -Force
    Write-Log 'daemon-exe' "created $DaemonExe (powershell.exe copy for Task Manager)"

    # Smoke-test the copy: a powershell.exe run outside its native directory
    # may fail to load the engine from sibling DLLs. Warn (don't fail) so the
    # rest of the run still completes and the problem stays visible in the log.
    try {
        & $DaemonExe -NoProfile -NonInteractive -Command 'exit 0' 2>$null
        if ($LASTEXITCODE -ne 0) {
            Write-Log 'warn' "BasaltMonitor.exe exited $LASTEXITCODE - the powershell.exe copy may not run outside System32\WindowsPowerShell\v1.0; the startup lnk may not start the daemon"
        }
    } catch {
        Write-Log 'warn' "BasaltMonitor.exe smoke test failed: $($_.Exception.Message); the startup lnk may not start the daemon"
    }
}

function Write-DaemonState {
    param([bool]$ServerUp, [int]$CrashAttempts, [bool]$GivenUp, $NextRestartIn)
    # H1: persist the crash-loop-guard state so `status` (a SEPARATE process)
    # can surface the give-up / backoff state. One cheap line per poll.
    $upStr = 'no'; if ($ServerUp) { $upStr = 'yes' }
    $guStr = 'no'; if ($GivenUp)  { $guStr = 'yes' }
    $nrStr = '-';  if ($null -ne $NextRestartIn) { $nrStr = ('{0}s' -f $NextRestartIn) }
    $line = 'ts={0} serverUp={1} crashAttempts={2} givenUp={3} nextRestartIn={4}' -f `
        (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $upStr, $CrashAttempts, $guStr, $nrStr
    try { Set-Content -LiteralPath $DaemonState -Value $line -ErrorAction Stop } catch { }
}

# ---- GitHub release fetch (RELEASES ONLY; owner requirement) ----
function Get-BasaltRelease {
    param([string]$Version)
    # /releases/latest excludes pre-releases and drafts BY DESIGN; we still
    # assert prerelease=$false before using any asset URL (belt and braces). An
    # explicit -Version fetches /releases/tags/v<version> and REFUSES if it is a
    # pre-release — never silently falling back to a pre-release. The plain
    # /releases list is never used as a source. Returns @{tag;version;zipUrl;zipName}.
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $headers = @{ 'User-Agent' = 'basalt.ps1' }
    if ($Version) {
        $url = "https://api.github.com/repos/$GitHubRepo/releases/tags/v$Version"
    } else {
        $url = "https://api.github.com/repos/$GitHubRepo/releases/latest"
    }
    try {
        $rel = Invoke-RestMethod -Uri $url -Headers $headers -TimeoutSec 30 -ErrorAction Stop
    } catch {
        throw "could not query the GitHub release ($url): $($_.Exception.Message)"
    }
    if ($rel.prerelease) {
        throw "refusing to use release '$([string]$rel.tag_name)': it is a PRE-release (owner requirement: stable only)."
    }
    $tag = [string]$rel.tag_name
    $zipName = "basalt-$tag-windows-x64.zip"
    $asset = @($rel.assets) | Where-Object { $_.name -eq $zipName } | Select-Object -First 1
    if (-not $asset) {
        $names = ((@($rel.assets) | ForEach-Object { $_.name }) -join ', ')
        throw "asset '$zipName' not found in release '$tag' (available: $names)"
    }
    return @{
        tag     = $tag
        version = ($tag -replace '^v', '')
        zipUrl  = [string]$asset.browser_download_url
        zipName = $zipName
    }
}

function Test-BasaltStagedZip {
    param([string]$Path)
    # Lightweight integrity validation WITHOUT extraction: open the zip
    # read-only and confirm the required entries exist (serve\server.py — the
    # -m serve.server entry point — plus the three engine exes; the zip has a
    # single top folder, so entries are matched by suffix). A corrupt or
    # truncated central directory throws on OpenRead/enumeration -> $false
    # (fail closed). PS 5.1: System.IO.Compression ships in .NET 4.5+; no
    # extraction happens here (that stays in Invoke-Update).
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
        try {
            $entries = @($zip.Entries | ForEach-Object { [string]$_.FullName })
        } finally {
            $zip.Dispose()
        }
    } catch {
        return $false
    }
    $hasServer = @($entries | Where-Object { $_ -match '(?i)/?serve/server\.py$' })
    $hasBasalt = @($entries | Where-Object { $_ -match '/bin/basalt\.exe$' })
    $hasBench = @($entries | Where-Object { $_ -match '/bin/basalt-bench\.exe$' })
    $hasVision = @($entries | Where-Object { $_ -match '/bin/basalt-vision\.exe$' })
    if ($hasServer.Count -lt 1 -or $hasBasalt.Count -lt 1 -or $hasBench.Count -lt 1 -or $hasVision.Count -lt 1) {
        return $false
    }
    return $true
}

function Stage-BasaltZip {
    param([string]$Url, [string]$ZipName)
    # Download the release zip to $env:TEMP unless a VALIDATED copy is already
    # staged there (idempotent re-runs reuse it). A staged zip is reused ONLY
    # when Test-BasaltStagedZip passes (entry presence + central-directory
    # integrity); a staged file that fails validation (e.g. the partial left
    # behind by a killed download) is deleted and re-downloaded. Download
    # prefers curl.exe (measured ~4 MB/s on the release asset vs ~22 KB/s for
    # PS 5.1 Invoke-WebRequest, which crawled on the ~91.5 MB zip); curl's
    # -C - resumes partial files. Invoke-WebRequest remains the fallback for
    # hosts without curl.exe. The downloaded file is validated the same way
    # before returning — a corrupt zip can never be reused or extracted.
    $zipPath = Join-Path $env:TEMP $ZipName
    if (Test-Path -LiteralPath $zipPath) {
        $stagedLen = (Get-Item -LiteralPath $zipPath).Length
        if ($stagedLen -gt 1048576) {
            if (Test-BasaltStagedZip -Path $zipPath) {
                Write-Log 'update' "using already-staged zip $zipPath (integrity validated)"
                return $zipPath
            }
            Write-Log 'update' "staged zip $zipPath failed integrity validation (truncated/corrupt) - removing; re-downloading"
            Remove-Item -LiteralPath $zipPath -Force
        } else {
            Write-Log 'update' "staged zip $zipPath is suspiciously small ($stagedLen bytes) - removing; re-downloading"
            Remove-Item -LiteralPath $zipPath -Force
        }
    }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
        # curl.exe ships with Windows 10+ (C:\Windows\system32\curl.exe).
        # -C - resumes a partial file; --fail turns HTTP errors into a
        # non-zero exit; bounded retries with a connect timeout.
        Write-Log 'update' "downloading $Url (curl.exe)"
        & curl.exe -sS -L --fail --retry 5 --retry-delay 2 --connect-timeout 30 -C - -o $zipPath $Url
        $curlExit = $LASTEXITCODE
        if ($curlExit -ne 0) {
            throw "could not download the release zip ($Url): curl.exe exited with code $curlExit"
        }
    } else {
        # Fallback where curl.exe is absent: PS 5.1 Invoke-WebRequest. The
        # progress bar dominates IWR's runtime on large files, so it is
        # silenced for the call; 600 s timeout for the ~91.5 MB asset.
        Write-Log 'update' "curl.exe not found; downloading $Url (Invoke-WebRequest fallback)"
        $prevProgressPreference = $ProgressPreference
        $ProgressPreference = 'SilentlyContinue'
        try {
            Invoke-WebRequest -Uri $Url -OutFile $zipPath -UseBasicParsing -TimeoutSec 600 -ErrorAction Stop
        } catch {
            throw "could not download the release zip ($Url): $($_.Exception.Message)"
        } finally {
            $ProgressPreference = $prevProgressPreference
        }
    }
    if (-not (Test-Path -LiteralPath $zipPath)) {
        throw "download produced no file at $zipPath"
    }
    $len = (Get-Item -LiteralPath $zipPath).Length
    if ($len -lt 1048576) {
        throw "downloaded zip is suspiciously small ($len bytes) - refusing to extract; remove $zipPath and retry"
    }
    if (-not (Test-BasaltStagedZip -Path $zipPath)) {
        Remove-Item -LiteralPath $zipPath -Force
        throw ("downloaded zip failed integrity validation ({0} bytes) - removed partial file; re-run update" -f $len)
    }
    Write-Log 'update' ("staged zip {0} ({1} bytes, integrity validated)" -f $zipPath, $len)
    return $zipPath
}

# ---- game guard (old game-guard.ps1, folded into the daemon) ----
function Unload-Drain {
    # POST /unload until it stops 409-ing (in-flight generations finish
    # first - the engine exposes no abort). Bounded to ~12 attempts / ~60 s
    # (12 x 5 s) per guard activation so the daemon loop stays responsive
    # (was 60 x 5 s = ~6 min blocking).
    $headers = @{}
    if ($script:ApiKey) { $headers['Authorization'] = "Bearer $($script:ApiKey)" }
    for ($i = 0; $i -lt 12; $i++) {
        try {
            Invoke-RestMethod -Method Post -Uri "$BaseUrl/unload" -Headers $headers `
                -ContentType 'application/json' -TimeoutSec 10 -ErrorAction Stop | Out-Null
            Write-Log 'unload' 'unload ok'
            return $true
        } catch {
            $code = 0
            # 5.1 WebException: .Response.StatusCode; pwsh 7: .StatusCode direct.
            try { $code = [int]$_.Exception.Response.StatusCode } catch {
                try { $code = [int]$_.Exception.StatusCode } catch { $code = 0 }
            }
            if ($code -eq 409) {
                Write-Log 'unload' ("409 - generation in flight, retry {0}/12" -f ($i + 1))
                Start-Sleep -Seconds 5
                continue
            }
            Write-Log 'unload' "unload failed (HTTP $code): $($_.Exception.Message)"
            return $false
        }
    }
    Write-Log 'unload' 'still 409 after 12 bounded retries (~60s); giving up this cycle'
    return $false
}

function Publish-LlmTierInUse {
    param([bool]$InUse)
    # Publish only the authoritative monitor verdict into the existing Linux
    # producer's state contract. WSL may be absent; every failure is fail-open
    # for the consumer (missing/stale/malformed publication means unknown).
    $root = Join-Path $env:LOCALAPPDATA 'fleet'
    $path = Join-Path $root 'llm-tier-in-use.json'
    try {
        New-Item -ItemType Directory -Path $root -Force -ErrorAction Stop | Out-Null
        $payload = @{ generated_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); in_use = $InUse } | ConvertTo-Json -Compress
        $tmp = "$path.$PID.tmp"
        Set-Content -LiteralPath $tmp -Value $payload -Encoding ASCII -NoNewline -ErrorAction Stop
        Move-Item -LiteralPath $tmp -Destination $path -Force -ErrorAction Stop
    } catch {
        try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }
        Write-Log 'state' "could not publish LLM-tier in-use signal: $($_.Exception.Message)"
    }
}

function Get-GameActive {
    # -Detail (optional, diagnostics only; -Mode gamecheck): hashtable filled
    # with the detection view — launcher name/pids, noise-excluded children,
    # game candidates, sticky live/pruned names, explicit match. The daemon
    # never passes it; when it is absent every branch below behaves exactly
    # as before (the detail writes are all `if ($Detail)`-guarded).
    param([hashtable]$Sticky, [hashtable]$Detail)
    # SUPER-LIGHTWEIGHT launcher-aware game detection (owner requirement): at
    # most TWO enumerations per poll — one Get-Process (names only) always,
    # and a single Win32_Process projection (Name/ProcessId/ParentProcessId,
    # NO CommandLine) ONLY while a launcher is running. No resident process,
    # no scheduled task, no ETW/WMI event subscription (Win32_ProcessStartTrace
    # needs admin; the daemon runs unelevated). PS 5.1: Get-Process /
    # Get-CimInstance only — never Get-WmiObject.
    # $Sticky is a daemon-run-lifetime hashtable (name -> $true) of game
    # child-process names seen so far; it survives launcher closure so
    # play-after-closing-the-launcher still counts as active.
    # Returns $true when: an explicit -GameProcesses name runs, a launcher
    # child game process is observed now, or a sticky name still has a
    # running process.
    $procNames = @(Get-Process -ErrorAction SilentlyContinue | ForEach-Object { $_.ProcessName })
    $nameSet = @{}
    foreach ($n in $procNames) { if ($n) { $nameSet[[string]$n] = $true } }

    # (1) explicit -GameProcesses (same matching as before, via the shared
    #     names list rather than a per-name Get-Process — keeps it to <=2 enumerations)
    foreach ($g in $GameProcesses) {
        if ($g -and $nameSet.ContainsKey([string]$g)) {
            if ($Detail) { $Detail.ExplicitMatch = [string]$g }
            return $true
        }
    }

    # (2) launcher presence from the names list already enumerated (no extra call)
    $launcherRunning = $false
    foreach ($ln in $Launchers) {
        if ($ln -and $nameSet.ContainsKey([string]$ln)) { $launcherRunning = $true; break }
    }
    if ($Detail) { $Detail.LauncherRunning = $launcherRunning }

    if ($launcherRunning) {
        # (3) ONE CIM projection while a launcher runs: children of launcher PIDs.
        $all = @(Get-CimInstance Win32_Process -Property Name, ProcessId, ParentProcessId -ErrorAction SilentlyContinue)
        $launcherSet = @{}
        foreach ($pr in $all) {
            $base = [System.IO.Path]::GetFileNameWithoutExtension([string]$pr.Name)
            foreach ($ln in $Launchers) {
                if ($ln -and $base -eq $ln) {
                    $launcherSet[[int]$pr.ProcessId] = $true
                    if ($Detail) { $Detail.LauncherPids += ("{0} pid={1}" -f $base, [int]$pr.ProcessId) }
                    break
                }
            }
        }
        if ($launcherSet.Count -gt 0) {
            $observed = @{}
            foreach ($pr in $all) {
                if (-not $launcherSet.ContainsKey([int]$pr.ParentProcessId)) { continue }
                $nm = [string]$pr.Name
                if (-not $nm) { continue }
                $base = [System.IO.Path]::GetFileNameWithoutExtension($nm)
                # subtract launcher-internal noise (wildcard patterns, base name)
                $noise = $false
                foreach ($np in $LauncherNoise) {
                    if ($np -and ($base -like $np)) { $noise = $true; break }
                }
                if ($noise) {
                    if ($Detail) { $Detail.NoiseExcluded += ("{0} pid={1}" -f $base, [int]$pr.ProcessId) }
                    continue
                }
                $observed[$base] = $true
                $Sticky[$base] = $true   # sticky: remember for the daemon run
                if ($Detail) {
                    $Detail.Candidates += ("{0} pid={1}" -f $base, [int]$pr.ProcessId)
                    $Detail.CandidateNames += $base
                }
            }
            if ($observed.Count -gt 0) { return $true }
        }
    }

    # (4) sticky: active while a sticky game process still runs; prune the rest
    #     (cheap — reuse the names list we already have).
    #     MAINTAINER WARNING: a sticky name that belongs to an ALWAYS-running
    #     system process can NEVER prune — step 4's nameSet check always
    #     matches, so the guard would consider a game active permanently
    #     after one observation. That is exactly why such processes belong
    #     in -LauncherNoise and never reach the sticky set here (conhost was
    #     the e2e-proven proof case: Windows spawns it for console children
    #     of any launcher; it leaked as a candidate and latched).
    foreach ($k in @($Sticky.Keys)) {
        if ($nameSet.ContainsKey([string]$k)) {
            # With -Detail: record EVERY live sticky name and keep scanning
            # (the outcome is identical - $true - but the diagnostic wants
            # the full view; pruning of the rest still happens below).
            if ($Detail) { $Detail.StickyLive += $k; continue }
            return $true
        }
        $Sticky.Remove($k)
        if ($Detail) { $Detail.StickyPruned += $k }
    }
    if ($Detail -and $Detail.StickyLive.Count -gt 0) { return $true }
    return $false
}

# ---- modes ----
function Invoke-Native {
    param([string]$Step, [scriptblock]$Cmd)
    & $Cmd
    if ($LASTEXITCODE -ne 0) { throw "$Step failed (exit code $LASTEXITCODE)" }
}

function Set-JsonNumberInPlace {
    param([string]$Raw, [string]$Key, [string]$Section, [string]$NewValue)
    # Targeted in-place numeric edit of "$Key" in raw JSON text, preserving
    # formatting (the host config is git-tracked; noisy whole-file rewrites are
    # bad). Existing key -> regex-replace just the number. Absent key -> insert
    # it into the "$Section" object as its first member. Returns
    # @{ ok; raw; old }. ok=$false when neither the key nor a "$Section" object
    # to insert into was found — the caller then falls back to a full
    # ConvertFrom/ConvertTo-Json rewrite.
    $res = @{ ok = $false; raw = $Raw; old = '(absent)' }
    $escKey = [regex]::Escape($Key)
    $num = '-?\d+(?:\.\d+)?'
    $m = [regex]::Match($Raw, ('"' + $escKey + '"\s*:\s*(' + $num + ')'))
    if ($m.Success) {
        $res.old = $m.Groups[1].Value
        $res.raw = [regex]::Replace($Raw, ('("' + $escKey + '"\s*:\s*)(' + $num + ')'), ('${1}' + $NewValue), 1)
        $res.ok = $true
        return $res
    }
    $escSec = [regex]::Escape($Section)
    $secBrace = '"' + $escSec + '"\s*:\s*\{'
    if ([regex]::IsMatch($Raw, '(' + $secBrace + ')(\s*\})')) {
        $res.raw = [regex]::Replace($Raw, '(' + $secBrace + ')(\s*\})', ('${1} "' + $Key + '": ' + $NewValue + ' ${2}'), 1)
        $res.ok = $true
        return $res
    }
    if ([regex]::IsMatch($Raw, '(' + $secBrace + ')(?![\s\r\n]*\})')) {
        $res.raw = [regex]::Replace($Raw, '(' + $secBrace + ')(?![\s\r\n]*\})', ('${1} "' + $Key + '": ' + $NewValue + ','), 1)
        $res.ok = $true
        return $res
    }
    return $res
}

function Write-ConfigText {
    param([string]$Text)
    # UTF-8 without BOM: Basalt reads this with Python's json, which chokes on a BOM.
    [System.IO.File]::WriteAllText($ConfigPath, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function Invoke-Configure {
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        throw "config not found: $ConfigPath"
    }
    $raw = Get-Content -LiteralPath $ConfigPath -Raw
    $wantIdle = 300
    $wantQueue = $QueueTimeoutSeconds   # 0 = leave queue-timeout untouched

    # Phase 1: targeted in-place edits (formatting preserved).
    $new = $raw
    $idleOld = '(absent)'
    $queueOld = '(absent)'
    $needFallback = $false

    $r = Set-JsonNumberInPlace -Raw $new -Key 'idle-unload' -Section 'engine' -NewValue ([string]$wantIdle)
    if ($r.ok) { $new = $r.raw; $idleOld = $r.old } else { $needFallback = $true }

    if ($wantQueue -gt 0) {
        $q = Set-JsonNumberInPlace -Raw $new -Key 'queue-timeout' -Section 'server' -NewValue ([string]$wantQueue)
        if ($q.ok) { $new = $q.raw; $queueOld = $q.old } else { $needFallback = $true }
    }

    # Safety net: a targeted edit must still be valid JSON; else fall back.
    if (-not $needFallback) {
        try { $null = $new | ConvertFrom-Json } catch { $needFallback = $true }
    }

    if ($needFallback) {
        # Phase 2 (fallback): full rewrite. Adds missing sections/keys cleanly.
        $cfg = $raw | ConvertFrom-Json
        if (-not $cfg.PSObject.Properties['engine']) {
            $cfg | Add-Member -NotePropertyName engine -NotePropertyValue ([PSCustomObject]@{}) -Force
        }
        $cfg.engine | Add-Member -NotePropertyName 'idle-unload' -NotePropertyValue $wantIdle -Force
        if ($wantQueue -gt 0) {
            if (-not $cfg.PSObject.Properties['server']) {
                $cfg | Add-Member -NotePropertyName server -NotePropertyValue ([PSCustomObject]@{}) -Force
            }
            $cfg.server | Add-Member -NotePropertyName 'queue-timeout' -NotePropertyValue $wantQueue -Force
        }
        $new = ($cfg | ConvertTo-Json -Depth 64) + "`n"
        Write-Log 'configure' 'targeted edit not applicable; used full-rewrite fallback'
    }

    Write-ConfigText $new
    Write-Host ("engine.idle-unload: {0} -> {1}" -f $idleOld, $wantIdle)
    Write-Log 'configure' ("engine.idle-unload: {0} -> {1}" -f $idleOld, $wantIdle)
    if ($wantQueue -gt 0) {
        Write-Host ("server.queue-timeout: {0} -> {1}" -f $queueOld, $wantQueue)
        Write-Log 'configure' ("server.queue-timeout: {0} -> {1}" -f $queueOld, $wantQueue)
    }
}

function Invoke-Update {
    # Fetch the GitHub release (STABLE only), rebuild .venv, swap the engine
    # bin exes + serve tree, and relaunch the daemon. STAGE-VALIDATE-SWAP
    # ordering (gate blocker 2 — fail closed): the zip's required entries are
    # validated BEFORE anything is deleted; the venv rebuild runs BEFORE the
    # file swap (a failure aborts with the old serve files intact); the file
    # swap stages serve.new\ + *.new, validates the staged copies, and only
    # then deletes the old files and moves the staged ones into place. No path
    # deletes without a validated replacement in place. Idempotent: re-running
    # with the same version is safe (the staged zip is reused).
    $PythonVersion = '3.12'
    $Venv = Join-Path $B '.venv'
    $Requirements = Join-Path $B 'requirements.txt'

    if (-not (Get-Command uv -ErrorAction SilentlyContinue)) {
        throw 'uv not found on PATH. Install it with:  winget install astral-sh.uv   (or: irm https://astral.sh/uv/install.ps1 | iex)'
    }
    if (-not (Test-Path -LiteralPath $BinDir)) {
        throw "Basalt bin dir not found: $BinDir - is this a Basalt install?"
    }

    # The three engine exes the zip replaces (verified layout). NEVER touched
    # by this swap: bin\basalt_config.json (+ .bak), bin\models\, api_key.txt,
    # logs, tools\, data\, docs\ — and (owner correction #4) basalt-power-
    # watch.ps1, its log, and the two power tasks. basalt-power-watch.ps1 lives
    # at the install ROOT and is not in the zip; the swap below is scoped to
    # serve\ + the three bin exes only, so it cannot reach the power helper.
    $SwapExes = @('basalt.exe', 'basalt-bench.exe', 'basalt-vision.exe')

    Write-Host "Basalt update: $B"

    # Old engine version (before the swap) for the old->new report.
    $oldVersion = 'unknown'
    try { $oldVersion = ((& $EngineExe --version 2>$null) -join ' ').Trim() } catch { }
    Write-Log 'update' "engine version before: $oldVersion"

    # B2/1e: stop the daemon FIRST (stop-file + confirm exit + force-kill) so it
    # cannot relaunch the server mid-swap, THEN stop the server. A running
    # server also locks .venv / serve files on Windows.
    Stop-DaemonAndWait -Reason 'update'
    $null = Stop-Server

    # Fetch the release (STABLE only — pre-releases are refused) and stage the
    # zip in $env:TEMP (reused if already there).
    $rel = Get-BasaltRelease -Version $Version
    $newVersion = $rel.version
    Write-Log 'update' "release '$($rel.tag)' (version $newVersion); asset $($rel.zipName)"
    $zipPath = Stage-BasaltZip -Url $rel.zipUrl -ZipName $rel.zipName

    # Extract to a fresh temp dir (the zip has a single top folder), then copy
    # ONLY the bin exes + serve tree into $B; everything else is left alone.
    $extractRoot = Join-Path $env:TEMP ('basalt-update-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 8)))
    New-Item -ItemType Directory -Path $extractRoot -Force | Out-Null
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $extractRoot)
        $topDir = Join-Path $extractRoot ('basalt-' + $rel.tag + '-windows-x64')
        if (-not (Test-Path -LiteralPath $topDir)) {
            $cand = @(Get-ChildItem -LiteralPath $extractRoot -Directory | Select-Object -First 1)
            if ($cand.Count -ne 1) { throw "could not locate the zip's single top folder under $extractRoot" }
            $topDir = $cand[0].FullName
        }
        Write-Log 'update' "extracted to $topDir"

        # --- Phase 0 (gate blocker 2, step 1): VALIDATE the zip's required
        #     entries BEFORE anything is deleted. Required (verified layout):
        #     the serve tree with its package entry point (the server is
        #     launched as -m serve.server -> serve\server.py) and all three
        #     engine exes. Anything missing -> fail closed: the host is
        #     untouched (daemon/server are stopped, but every file is intact —
        #     the box still boots the old version). ---
        $zipServe = Join-Path $topDir 'serve'
        $zipServeEntry = Join-Path $zipServe 'server.py'
        $zipBin = Join-Path $topDir 'bin'
        $zipMissing = @()
        if (-not (Test-Path -LiteralPath $zipServe)) { $zipMissing += 'serve\ tree' }
        if (-not (Test-Path -LiteralPath $zipServeEntry)) { $zipMissing += 'serve\server.py (the -m serve.server entry point)' }
        foreach ($exe in $SwapExes) {
            if (-not (Test-Path -LiteralPath (Join-Path $zipBin $exe))) { $zipMissing += "bin\$exe" }
        }
        if ($zipMissing.Count -gt 0) {
            throw ("zip '{0}' is missing required entries: {1} - aborting BEFORE any deletion; the host is untouched. Re-run update once the release/asset is fixed." -f $rel.zipName, ($zipMissing -join '; '))
        }
        Write-Log 'update' "zip validation passed: serve\server.py + all $($SwapExes.Count) engine exes present"

        # H2 diff summary: other top-level zip items (data/, docs/, tools/, ...)
        # are NOT auto-replaced — the host's copies (e.g. data\flags.toml) must
        # not be clobbered blindly. Just report what the operator should review.
        $handled = @('bin', 'serve', 'pyproject.toml', 'uv.lock')
        foreach ($item in @(Get-ChildItem -LiteralPath $topDir)) {
            if ($handled -contains $item.Name) { continue }
            if (Test-Path -LiteralPath (Join-Path $B $item.Name)) {
                Write-Log 'update' ("zip item '{0}' also exists on the host; NOT replaced (operator review)" -f $item.Name)
            }
        }

        # --- Phase 1 (gate blocker 2, step 2): rebuild the venv BEFORE the
        #     file swap. uv sync manages .venv itself (no manual deletion);
        #     a failure here aborts while the OLD serve files are still in
        #     place, so the box still boots the old version. ---
        # H2: prefer the zip-shipped lockfile (pyproject.toml + uv.lock) for the
        # venv rebuild; fall back to the host requirements.txt (legacy 0.7.3).
        $zipPyproject = Join-Path $topDir 'pyproject.toml'
        $zipUvLock = Join-Path $topDir 'uv.lock'
        $useLock = (Test-Path -LiteralPath $zipPyproject) -and (Test-Path -LiteralPath $zipUvLock)
        if (-not $useLock -and -not (Test-Path -LiteralPath $Requirements)) {
            throw 'neither a zip pyproject.toml+uv.lock nor a host requirements.txt - cannot rebuild the venv. Host untouched (old serve + old venv intact); re-run update with a proper release.'
        }

        $VenvNew = Join-Path $B '.venv.new'
        try {
            if ($useLock) {
                Copy-Item -LiteralPath $zipPyproject -Destination (Join-Path $B 'pyproject.toml') -Force
                Copy-Item -LiteralPath $zipUvLock -Destination (Join-Path $B 'uv.lock') -Force
                Write-Log 'update' 'using the zip-shipped pyproject.toml + uv.lock for the venv rebuild'
            } else {
                Write-Log 'update' 'no zip lockfile; falling back to the host requirements.txt'
            }

            Write-Host "uv: $(uv --version)"
            Invoke-Native "uv python install $PythonVersion" { uv python install $PythonVersion }
            if ($useLock) {
                # uv sync installs the LOCKED deps into the project venv
                # ($B\.venv) and manages .venv itself (reconciles to the lock).
                # NO manual .venv deletion: if the sync fails, the abort path
                # below leaves the old serve files intact (host still boots
                # the old version). --frozen: use the shipped uv.lock as-is.
                Push-Location $B
                try { Invoke-Native 'uv sync' { uv sync --frozen --python $PythonVersion } }
                finally { Pop-Location }
            } else {
                # Staged fallback (fail closed): build .venv.new BESIDE the old
                # one, validate it fully, and only then delete the old .venv
                # and move the staged one into place. A build failure leaves
                # the old venv + old serve intact. (--seed: include pip so
                # .venv\Scripts\pip works as in the docs.)
                if (Test-Path -LiteralPath $VenvNew) {
                    Remove-Item -LiteralPath $VenvNew -Recurse -Force -ErrorAction SilentlyContinue
                }
                Invoke-Native 'uv venv (staged)' { uv venv --python $PythonVersion --seed $VenvNew }
                $stagedPython = Join-Path $VenvNew 'Scripts\python.exe'
                Invoke-Native 'uv pip install (staged)' { uv pip install --python $stagedPython -r $Requirements }
                $stagedVersion = ((& $stagedPython --version 2>$null) -join ' ').Trim()
                if ($stagedVersion -notmatch 'Python (\d+\.\d+)\.' -or $Matches[1] -ne $PythonVersion) {
                    throw "staged venv interpreter is '$stagedVersion', expected Python $PythonVersion.x - old .venv left untouched"
                }
                # The old .venv is deleted only once the staged one is
                # validated; then move it into place.
                if (Test-Path -LiteralPath $Venv) {
                    Remove-Item -LiteralPath $Venv -Recurse -Force -ErrorAction SilentlyContinue
                }
                Move-Item -LiteralPath $VenvNew -Destination $Venv
                Write-Log 'update' 'staged .venv.new validated; moved into .venv'
            }

            # Interpreter version + import smoke test. Runs against the NEW
            # deps and the OLD serve tree (the file swap has not happened
            # yet) — a failure here aborts with the host fully intact.
            $versionLine = & $VenvPython --version
            if ($versionLine -notmatch 'Python (\d+\.\d+)\.' -or $Matches[1] -ne $PythonVersion) {
                throw "venv interpreter is '$versionLine', expected Python $PythonVersion.x"
            }
            Write-Host "venv interpreter: $versionLine"

            Invoke-Native 'import smoke test' {
                Push-Location $B
                try {
                    & $VenvPython -c "import numpy, jinja2, yaml, PIL, pypdf, psutil, regex, tqdm; import serve.server; print('imports ok')"
                } finally { Pop-Location }
            }

            # Recreate BasaltServer.exe (the venv rebuild may have wiped it);
            # Start-Server falls back to python.exe if this is ever lost (B1).
            $null = Ensure-BasaltServerExe
        } catch {
            # Gate blocker 2, step 4: every abort path leaves a clear log line
            # + status hint. The file swap has NOT happened: the old serve
            # tree + old engine exes are intact and the box still boots the
            # old version.
            Write-Log 'update' "ABORT before the file swap - venv rebuild failed: $($_.Exception.Message)"
            Write-Log 'update' 'Host state: old serve\ + old engine exes intact; the server still starts on the old version.'
            Write-Log 'update' 'Recovery:'
            Write-Log 'update' ('  1) fix the cause (network / uv / lockfile) and re-run: basalt.ps1 update')
            Write-Log 'update' ('  2) or rebuild the venv manually: cd "{0}"; uv sync --frozen --python {1}' -f $B, $PythonVersion)
            Write-Log 'update' '     (legacy path: uv venv --seed --clear .venv; uv pip install -r requirements.txt)'
            Write-Log 'update' '  3) then relaunch: basalt.ps1 restart'
            if (Test-Path -LiteralPath $VenvNew) {
                Remove-Item -LiteralPath $VenvNew -Recurse -Force -ErrorAction SilentlyContinue
                Write-Log 'update' "cleaned up the staged $VenvNew"
            }
            throw
        }

        # --- Phase 2 (gate blocker 2, step 3): STAGED file swap. ---
        # Stage the new serve tree + exes beside their final names
        # (serve.new\, *.new), validate the STAGED copies (missing = FATAL,
        # not a warning), and only then delete the old files and move the
        # staged ones into place. Nothing is deleted without a validated
        # replacement in hand.
        $oldServe = Join-Path $B 'serve'
        $stageServe = Join-Path $B 'serve.new'
        $stageExes = @{}
        foreach ($exe in $SwapExes) { $stageExes[$exe] = (Join-Path $BinDir ($exe + '.new')) }
        try {
            if (Test-Path -LiteralPath $stageServe) {
                Remove-Item -LiteralPath $stageServe -Recurse -Force -ErrorAction SilentlyContinue
            }
            Copy-Item -LiteralPath $zipServe -Destination $stageServe -Recurse -Force
            foreach ($exe in $SwapExes) {
                Copy-Item -LiteralPath (Join-Path $zipBin $exe) -Destination $stageExes[$exe] -Force
            }

            # Validate the staged required files — missing = FATAL.
            $stageMissing = @()
            if (-not (Test-Path -LiteralPath (Join-Path $stageServe 'server.py'))) { $stageMissing += 'serve.new\server.py' }
            foreach ($exe in $SwapExes) {
                if (-not (Test-Path -LiteralPath $stageExes[$exe])) { $stageMissing += ($exe + '.new') }
            }
            if ($stageMissing.Count -gt 0) {
                throw "staged files missing after copy: {0} - aborting BEFORE any deletion (host untouched)." -f ($stageMissing -join '; ')
            }
            Write-Log 'update' 'staged validation passed: serve.new\server.py + the 3 exes (.new)'

            # Delete the old serve tree (incl any stale __pycache__) + old exes,
            # then move the staged copies into place.
            if (Test-Path -LiteralPath $oldServe) {
                Write-Log 'update' "deleting old serve tree $oldServe (incl any __pycache__)"
                Remove-Item -LiteralPath $oldServe -Recurse -Force -ErrorAction SilentlyContinue
            }
            Move-Item -LiteralPath $stageServe -Destination $oldServe
            Write-Log 'update' "installed serve tree -> $oldServe"
            foreach ($exe in $SwapExes) {
                $p = Join-Path $BinDir $exe
                if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
                Move-Item -LiteralPath $stageExes[$exe] -Destination $p
            }
            Write-Log 'update' "installed engine exes -> $($SwapExes -join ', ')"
        } catch {
            # Abort path: clean up any staging remnants and give the operator
            # the exact state + recovery. (Deletion happens only after staged
            # validation, so a failure here normally leaves the old files in
            # place; if a delete/move failed midway, the hint below covers it.)
            foreach ($left in (@($stageServe) + @($stageExes.Values))) {
                if (Test-Path -LiteralPath $left) { Remove-Item -LiteralPath $left -Recurse -Force -ErrorAction SilentlyContinue }
            }
            Write-Log 'update' "ABORT during the file swap: $($_.Exception.Message)"
            Write-Log 'update' ("Recovery: check `"{0}\serve`" and `"{0}\bin\*.exe`" state, then re-run: basalt.ps1 update (idempotent) - or copy the validated files manually from the staged zip under {1}." -f $B, $env:TEMP)
            throw
        }

        # --- data/ sync (0.8.0 gap): the H2 review list above deliberately
        #     never REPLACES existing host data/ files, but a release may ADD
        #     files the engine needs at startup (0.8.0 shipped
        #     data\flags.toml; the host had none and the server crash-looped
        #     with FileNotFoundError). Copy ONLY files absent on the host,
        #     preserving subdirs — existing files are never touched. Runs
        #     AFTER the Phase-2 swap succeeded; a copy failure throws here
        #     (before the daemon relaunch) so the box is not left
        #     crash-looping on a half-synced data\ tree. ---
        $zipData = Join-Path $topDir 'data'
        if (Test-Path -LiteralPath $zipData) {
            $dataAdded = 0
            $dataPresent = 0
            try {
                foreach ($f in @(Get-ChildItem -LiteralPath $zipData -Recurse -File)) {
                    $rel = $f.FullName.Substring($topDir.Length + 1)
                    $dst = Join-Path $B $rel
                    if (Test-Path -LiteralPath $dst) {
                        $dataPresent++
                        continue
                    }
                    $dstDir = Split-Path -Path $dst -Parent
                    if (-not (Test-Path -LiteralPath $dstDir)) {
                        New-Item -ItemType Directory -Path $dstDir -Force -ErrorAction Stop | Out-Null
                    }
                    Copy-Item -LiteralPath $f.FullName -Destination $dst -ErrorAction Stop
                    $dataAdded++
                    Write-Log 'update' "data file added: $rel"
                }
            } catch {
                throw ("data/ sync failed AFTER the engine swap succeeded ({0} file(s) already added): {1} - the host data\ tree may be incomplete; re-run update once fixed (idempotent)." -f $dataAdded, $_.Exception.Message)
            }
            Write-Log 'update' ("data/ sync: {0} file(s) added, {1} already present (untouched)" -f $dataAdded, $dataPresent)
        }
    } finally {
        if (Test-Path -LiteralPath $extractRoot) {
            Remove-Item -LiteralPath $extractRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # New engine version + the old->new report.
    $newEngineVersion = 'unknown'
    try { $newEngineVersion = ((& $EngineExe --version 2>$null) -join ' ').Trim() } catch { }
    Write-Log 'update' ("engine version: {0} -> {1}" -f $oldVersion, $newEngineVersion)
    Write-Host ("engine: {0} -> {1}" -f $oldVersion, $newEngineVersion)

    # Optional nicety: the 0.8.0 config self-check (best-effort, never fatal).
    try {
        Push-Location $B
        $cfgCheck = ((& $EngineExe config check 'bin\basalt_config.json' 2>$null) -join ' ').Trim()
        if ($cfgCheck) { Write-Log 'update' "config check: $cfgCheck" }
        else { Write-Log 'update' 'config check produced no output (pre-0.8.0 engine?)' }
    } catch {
        Write-Log 'update' "config check unavailable: $($_.Exception.Message)"
    } finally { Pop-Location }

    # Re-assert the friendly-named daemon exe (idempotent; the swap never
    # deletes it, but a first-time update on a host that never ran install
    # would otherwise have no BasaltMonitor.exe for the lnk/power task).
    Ensure-DaemonExe

    # Relaunch the daemon (no scheduled task anymore - owner correction).
    $null = Start-DaemonProcess
    Write-Host ''
    Write-Host "Basalt updated to $newVersion; daemon relaunched."
}

function Invoke-Restart {
    # 1e: stop the running daemon FIRST (stop-file + confirm exit + force-kill)
    # so it cannot race this restart's Start-Server, then restart the server,
    # then hand back to a freshly-launched daemon so the keep-alive resumes.
    Stop-DaemonAndWait -Reason 'restart'
    $null = Stop-Server
    Start-Server
    if (-not (Wait-ServerUp 180)) {
        Write-Log 'restart' 'server did not come up within 180s'
        $null = Start-DaemonProcess
        return 1
    }
    Write-Log 'restart' 'server up'
    $null = Start-DaemonProcess
    return 0
}

function Show-Status {
    # (a) daemon process + server state.
    $daemonRunning = @(Get-DaemonProcesses).Count -gt 0
    Write-Host ("daemon:      {0}" -f $(if ($daemonRunning) { 'running' } else { 'NOT running' }))
    $up = Test-ServerUp
    Write-Host ("server:      {0}" -f $(if ($up) { "up ($BaseUrl)" } else { 'DOWN' }))
    if ($up) {
        $m = Get-Metrics
        if ($m) {
            Write-Host ("model:       {0}" -f [string]$m.engine.model)
            Write-Host ("state:       {0}" -f [string]$m.live.state)
            Write-Host ("vram free:   {0} MiB" -f [string]$m.engine.vram_free_mib)
        } else {
            Write-Host ("metrics:     unreachable ({0})" -f $script:LastMetricsError)
        }
    }
    # (b) power: the merged elevated task (readable unelevated) + the READ-ONLY
    # limit (querying needs no admin; the daemon never calls -pl) + the last
    # line of the legacy-named power log. Degrade gracefully when nvidia-smi
    # is absent.
    if (Test-TaskExists $PowerTask) {
        $t = Get-ScheduledTask -TaskName $PowerTask -ErrorAction SilentlyContinue
        Write-Host ("power task:  {0} (state: {1})" -f $PowerTask, $t.State)
    } else {
        Write-Host ("power task:  {0} not registered (run once elevated: basalt.ps1 -Mode power-tasks)" -f $PowerTask)
    }
    $pw = Get-GpuPower
    if ($null -ne $pw) {
        $drawStr = '?'; if ($null -ne $pw.draw)  { $drawStr = ('{0:N0} W' -f $pw.draw) }
        $limitStr = '?'; if ($null -ne $pw.limit) { $limitStr = ('{0:N0} W' -f $pw.limit) }
        Write-Host ("power:       draw {0} / limit {1} (read-only)" -f $drawStr, $limitStr)
    } else {
        Write-Host 'power:       unknown (nvidia-smi unreadable)'
    }
    if (Test-Path -LiteralPath $PowerLog) {
        $lastLine = Get-Content -LiteralPath $PowerLog -Tail 1 -ErrorAction SilentlyContinue
        if ($lastLine) { Write-Host ("power log:   {0}" -f $lastLine) }
    }
    # (c) crash-loop-guard / backoff state (H1; the daemon writes this each poll).
    if (Test-Path -LiteralPath $DaemonState) {
        $st = [string](Get-Content -LiteralPath $DaemonState -TotalCount 1)
        Write-Host ("crash-guard: {0}" -f $st)
        if ($st -match 'givenUp=yes') {
            $n = 5
            if ($st -match 'crashAttempts=(\d+)') { $n = [int]$Matches[1] }
            Write-Host ("daemon:      GAVE UP after {0} consecutive crashes; manual restart required (basalt.ps1 restart)" -f $n)
        }
    } else {
        Write-Host 'crash-guard: no state file (daemon not running?)'
    }
}

function Invoke-GameCheck {
    # -Mode gamecheck: READ-ONLY diagnostic for verifying the game-detection
    # logic (launcher children + sticky names + noise exclusion + VRAM
    # trigger) WITHOUT running the daemon - e.g. functional testing on the
    # Windows host with fake launcher processes.
    #
    # Reuses the EXACT detection code path: Get-GameActive with the same
    # -Launchers/-LauncherNoise/-GameProcesses parameters (via its -Detail
    # out-params), Get-Metrics, and the daemon loop's guard expression.
    #
    # Standalone-safe: no server required (metrics/VRAM lines degrade to
    # "unreachable"); STDOUT ONLY - no PID file, no stop-file, no log
    # writes; no daemon/power interaction; NEVER triggers unload/drain (the
    # decision is reported, not acted on). Exits 0 on a clean run.
    $detail = @{
        ExplicitMatch   = ''
        LauncherRunning = $false
        LauncherPids    = @()
        NoiseExcluded   = @()
        Candidates      = @()
        CandidateNames  = @()
        StickyLive      = @()
        StickyPruned    = @()
    }
    # Fresh sticky set for this invocation: the daemon's sticky state lives
    # in ITS memory only (a hashtable over the daemon run), so SEQUENTIAL
    # gamecheck runs do NOT share it. The "would-be-sticky" line shows what
    # this poll would ADD to the set, and the sticky-live/pruned lines
    # exercise the same Get-GameActive "sticky name still has a live
    # process" logic the daemon uses - a harness can reason about
    # stickiness across invocations from those two lines.
    $sticky = @{}
    $gameActive = Get-GameActive -Sticky $sticky -Detail $detail

    Write-Host ("launchers-config:  {0}" -f ($Launchers -join ', '))
    Write-Host ("noise-config:      {0}" -f ($LauncherNoise -join ', '))
    $gamesStr = '(none)'; if ($GameProcesses.Count -gt 0) { $gamesStr = $GameProcesses -join ', ' }
    Write-Host ("games-config:      {0}" -f $gamesStr)
    Write-Host ("threshold-mib:     {0}" -f $ThresholdMiB)

    if ($detail.LauncherRunning) {
        if ($detail.LauncherPids.Count -gt 0) {
            foreach ($l in $detail.LauncherPids) { Write-Host ("launcher: {0}" -f $l) }
        } else {
            Write-Host 'launcher: (name-level only; no pid visible via CIM)'
        }
    } else {
        Write-Host 'launcher: none running'
    }
    foreach ($x in $detail.NoiseExcluded) { Write-Host ("child-excluded-noise: {0}" -f $x) }
    foreach ($c in $detail.Candidates) { Write-Host ("game-candidate: {0}" -f $c) }

    $wouldBe = @($sticky.Keys | Sort-Object)
    $wouldStr = '(empty)'; if ($wouldBe.Count -gt 0) { $wouldStr = $wouldBe -join ', ' }
    Write-Host 'sticky: (empty - fresh invocation; the daemon sticky set is in-daemon memory, not shared across gamecheck runs)'
    Write-Host ("would-be-sticky: {0}" -f $wouldStr)
    $liveStr = '(none)'; if ($detail.StickyLive.Count -gt 0) { $liveStr = ($detail.StickyLive | Sort-Object) -join ', ' }
    Write-Host ("sticky-live-process: {0}" -f $liveStr)
    $prunedStr = '(none)'; if ($detail.StickyPruned.Count -gt 0) { $prunedStr = ($detail.StickyPruned | Sort-Object) -join ', ' }
    Write-Host ("sticky-pruned: {0}" -f $prunedStr)

    $explicitStr = 'none'; if ($detail.ExplicitMatch) { $explicitStr = $detail.ExplicitMatch }
    Write-Host ("explicit-match: {0}" -f $explicitStr)
    Write-Host ("game-active: {0}" -f $gameActive)

    # Metrics / VRAM: the same calls + field expressions the daemon loop uses;
    # unreachable degrades gracefully (no server required).
    $m = Get-Metrics
    if ($null -eq $m) {
        Write-Host 'vram-free-mib: unreachable'
        Write-Host 'model-state: unreachable'
        Write-Host ("metrics-error: {0}" -f $script:LastMetricsError)
        Write-Host 'decision: guard-would-fire=false reason=metrics-unreachable (the daemon skips its whole guard section when /metrics does not answer)'
        return 0
    }

    $state = [string]$m.live.state
    $model = [string]$m.engine.model
    $hasFree = $m.engine.PSObject.Properties['vram_free_mib']
    $free = -1
    if ($hasFree) { $free = [int]$m.engine.vram_free_mib }

    $alias = 'unknown'
    if ($ActiveStates -contains $state) { $alias = 'loaded' }
    elseif ($IdleStates -contains $state) { $alias = 'idle' }

    if ($hasFree) { Write-Host ("vram-free-mib: {0}" -f $free) }
    else { Write-Host 'vram-free-mib: unreachable (field absent from /metrics)' }
    Write-Host ("model-state: {0} (alias: {1}; model: {2})" -f $state, $alias, $model)

    # The daemon's EXACT guard expression (Invoke-Daemon section (c)) -
    # reported only, never acted on:
    $vramLow = ($hasFree -and $free -gt 0 -and $free -lt $ThresholdMiB)
    $fire = $false
    $reason = ''
    if ($state -eq 'unloaded') {
        $reason = 'state=unloaded (the daemon guard section only runs while a model is loaded)'
    } else {
        $trig = @()
        if ($detail.ExplicitMatch) { $trig += ('explicit-match:' + $detail.ExplicitMatch) }
        if (@($detail.CandidateNames | Sort-Object -Unique).Count -gt 0) { $trig += 'launcher-child-observed' }
        if ($detail.StickyLive.Count -gt 0) { $trig += ('sticky-live:' + (($detail.StickyLive | Sort-Object) -join ',')) }
        if ($gameActive -and $vramLow) {
            $fire = $true
            $reason = ('game-active ({0}) AND vram-low (free={1}MiB < threshold={2}MiB, free > 0)' -f ($trig -join '; '), $free, $ThresholdMiB)
        } elseif ($gameActive) {
            $fire = $true
            $reason = 'game-active ({0}); vram not low (free={2}MiB vs threshold={1}MiB)' -f ($trig -join '; '), $ThresholdMiB, $free
        } elseif ($vramLow) {
            $fire = $true
            $reason = ('vram-low (free={0}MiB < threshold={1}MiB, free > 0); no game trigger' -f $free, $ThresholdMiB)
        } else {
            $reason = ('no trigger (game-active=false; free={0}MiB vs threshold={1}MiB)' -f $free, $ThresholdMiB)
        }
    }
    Write-Host ("decision: guard-would-fire={0} reason={1}" -f $fire, $reason)
    Write-Host 'note: read-only diagnostic - no unload/drain performed; no files written.'
    return 0
}

function Test-TaskExists {
    param([string]$Name)
    & schtasks.exe /Query /TN $Name *> $null
    return ($LASTEXITCODE -eq 0)
}

function Remove-TaskIfPresent {
    param([string]$Name)
    if (-not (Test-TaskExists $Name)) {
        Write-Log 'install' "task '$Name' not present; skipping"
        return
    }
    Unregister-ScheduledTask -TaskName $Name -Confirm:$false -ErrorAction SilentlyContinue
    if (Test-TaskExists $Name) {
        # B4: an unelevated context cannot delete a task registered Highest.
        # Warn with the exact one-time elevated command and CONTINUE — install
        # never requires admin. (game-guard was registered unelevated, so this
        # should not normally fire for it; the power-task merge warning lives in
        # Invoke-Install's state check.)
        Write-Log 'warn' ("could not remove task '{0}' (needs elevation). One-time fix, run elevated:  schtasks /Delete /TN `"{0}`" /F" -f $Name)
    } else {
        Write-Log 'install' "removed task '$Name'"
    }
}

function Remove-BasaltStartupRemnants {
    # Startup-folder remnants of the old logon automation - shortcuts whose
    # target or name references the legacy pile (the vbs launcher, game guard,
    # idle watcher, the old power-watch lnks). NEVER touched: the OpenCode
    # Server/Worker shortcuts (opencode machine setup, wsl_outbound_opencode)
    # and our own "Basalt Monitor.lnk" (the daemon's startup entry).
    $startup = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
    if (-not (Test-Path -LiteralPath $startup)) { return }
    $legacyPatterns = @('start_basalt.vbs', 'basalt-power-watch', 'basalt-game-guard', 'idle-watch', 'register-basalt-power', 'uninstall-basalt-power')
    $myLnk = Split-Path -Path $StartupLnk -Leaf
    $sh = $null
    try { $sh = New-Object -ComObject WScript.Shell } catch { }
    foreach ($lnk in @(Get-ChildItem -LiteralPath $startup -Filter '*.lnk' -ErrorAction SilentlyContinue)) {
        if ($lnk.Name -eq 'OpenCode Server.lnk' -or $lnk.Name -eq 'OpenCode Worker.lnk' -or $lnk.Name -eq $myLnk) { continue }
        $target = ''
        if ($sh) { try { $target = [string]$sh.CreateShortcut($lnk.FullName).TargetPath } catch { } }
        $hit = @($legacyPatterns | Where-Object { $lnk.Name -like "*$_*" -or $target -like "*$_*" })
        if ($hit.Count -gt 0) {
            Remove-Item -LiteralPath $lnk.FullName -Force -ErrorAction SilentlyContinue
            Write-Log 'install' ("removed Startup remnant '{0}' (legacy pattern: {1})" -f $lnk.Name, ($hit -join ', '))
        }
    }
    # (iv) explicitly: the vbs launcher shortcut, by name (the daemon owns
    # server lifecycle now - nothing launches the vbs at logon anymore).
    $vbsLnk = Join-Path $startup 'start_basalt.vbs - Shortcut.lnk'
    if (Test-Path -LiteralPath $vbsLnk) {
        Remove-Item -LiteralPath $vbsLnk -Force -ErrorAction SilentlyContinue
        Write-Log 'install' "removed Startup shortcut 'start_basalt.vbs - Shortcut.lnk'"
    }
}

function Invoke-Install {
    # Install is UNELEVATED and never requires admin (owner decision): the
    # daemon is a startup lnk + exe copies, none of which need elevation. The
    # ONLY elevated step in the whole design is `-Mode power-tasks` (registering
    # the merged Highest power task) — install does NOT run it; it only warns if
    # the power tasks still need the one-time merge.
    if (-not (Test-Path -LiteralPath $BinDir)) {
        throw "Basalt bin dir not found: $BinDir - is this a Basalt install?"
    }

    # (i) friendly-named exe copy so Task Manager shows "BasaltMonitor". The
    # daemon startup lnk AND the power task both run it.
    Ensure-DaemonExe

    # (ii) named BasaltServer.exe copy (Start-Server falls back to python.exe if
    # this is ever missing — B1). Only when the venv exists; `update` recreates it.
    $null = Ensure-BasaltServerExe

    # Deploy self next to the server so the lnk/task action path always exists
    # (idempotent: no-op when already run from the deployed copy).
    $self = if ($PSCommandPath) { $PSCommandPath }
            elseif ($PSScriptRoot) { Join-Path $PSScriptRoot 'basalt.ps1' }
            else { Join-Path $ScriptDir 'basalt.ps1' }
    if ($self -ne $DeployedScript) {
        Copy-Item -LiteralPath $self -Destination $DeployedScript -Force
        Write-Log 'install' "deployed self to $DeployedScript"
    }

    # H3: one-time rotate of an oversized live log so the first daemon start
    # does not inherit a multi-MB basalt.log as its .prev.
    if ((Test-Path -LiteralPath $ServerLog) -and ((Get-Item -LiteralPath $ServerLog).Length -gt 5MB)) {
        Write-Log 'install' 'bin\basalt.log is >5MB; rotating before the first daemon start'
        Rotate-ServerLog
    }

    # (iii) the daemon startup entry: "Basalt Monitor.lnk" (unelevated).
    $null = New-StartupShortcut

    # (iv) remove the interim game-guard task (best-effort; it was registered
    # unelevated so removal needs no admin) + the old logon-automation Startup
    # remnants. The power tasks are NOT touched here (see the state check below).
    Remove-TaskIfPresent $GameGuardTask
    Remove-BasaltStartupRemnants

    # (v) power-task STATE CHECK (install never requires admin): if the legacy
    # power tasks still exist and the merged basalt-power task is absent, the
    # one-time elevated merge has not run — warn with the exact command and continue.
    $legacyPresent = $false
    foreach ($tn in $LegacyPowerTasks) { if (Test-TaskExists $tn) { $legacyPresent = $true } }
    if ($legacyPresent -and -not (Test-TaskExists $PowerTask)) {
        Write-Log 'warn' ("legacy power tasks present but the merged '{0}' task is not registered. Run ONCE elevated:  {1} -Mode power-tasks" -f $PowerTask, $DeployedScript)
        Write-Log 'warn' 'the legacy basalt-power-watch.ps1 FILE is left in place (the merged task no longer uses it); remove it yourself when ready — install never deletes it.'
    }

    # (vi) configure, then start the daemon immediately.
    Invoke-Configure
    $null = Start-DaemonProcess
}

function Set-SleepGuard {
    param([bool]$Hold)
    # Sleep-guard primitive (owner 2026-20, guard variant): ES_CONTINUOUS
    # (0x80000000) clears the calling thread's previous request; OR in
    # ES_SYSTEM_REQUIRED (0x1) while busy. Thread-scoped — the daemon loop
    # thread owns it; process exit releases implicitly (clean exit logs it).
    # Windows native idle sleep does the sleeping; the daemon only guards.
    $flags = if ($Hold) { 0x80000001 } else { 0x80000000 }
    [void][Basalt.SleepGuard]::SetThreadExecutionState([uint32]$flags)
}

function Invoke-Daemon {
    # UNELEVATED resident loop (startup lnk): server lifecycle + game/VRAM
    # guard ONLY. NO power policy here — the elevated basalt-power task owns
    # nvidia-smi -pl (owner decision). Single-instance guard (named mutex).
    $mutex = $null; $mutexHeld = $false
    try {
        $mutex = New-Object Threading.Mutex($false, 'Global\basalt-daemon')
        try { $mutexHeld = $mutex.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $mutexHeld = $true }
    } catch {
        Write-Log 'warn' "mutex unavailable ($($_.Exception.Message)); continuing without guard"
        $mutex = $null; $mutexHeld = $false
    }
    if ($mutex -and -not $mutexHeld) {
        Write-Log 'daemon' 'another daemon instance is already running; exiting'
        return 0
    }

    # B2: delete a STALE stop-file at entry — a leftover from a crashed window
    # must not make the daemon exit immediately at the next logon.
    if (Test-Path -LiteralPath $StopFile) {
        Write-Log 'daemon' "removing stale stop-file $StopFile (leftover from a previous run)"
        Remove-Item -LiteralPath $StopFile -Force -ErrorAction SilentlyContinue
    }

    # PID-file identity (gate blocker 1): publish THIS process as the daemon so
    # Stop-DaemonAndWait / Start-DaemonProcess / status match exactly it — never
    # "any BasaltMonitor.exe" (the elevated power task runs the same exe).
    try {
        Set-Content -LiteralPath $DaemonPidFile -Value $PID -ErrorAction Stop
    } catch {
        Write-Log 'warn' "could not write PID file $DaemonPidFile ($($_.Exception.Message)); lifecycle matching will fall back to stale-file cleanup"
    }

    $scope = if ($GameProcesses.Count -gt 0) { $GameProcesses -join ', ' } else { '(none)' }
    Write-Log 'daemon' ("starting: pid={0} base={1} poll={2}s threshold={3}MiB games=[{4}] launchers=[{5}]" -f $PID, $B, $PollSeconds, $ThresholdMiB, $scope, ($Launchers -join ', '))

    # Crash-loop guard state (task 1c + H1). The legacy vbs deliberately did NOT
    # relaunch a crashed server in a loop (it would re-lock the PLE table every
    # cycle): back off exponentially and give up after 5 consecutive failures,
    # staying idle until a manual restart. Reset after sustained healthy uptime.
    $crashAttempts = 0           # consecutive start->down cycles
    $crashGivenUp = $false
    $nextRestartAllowed = $null  # do not restart before this time
    $serverUpSince = $null       # when the port last came up (for the >=60s reset)
    $backoffSchedule = @(30, 120, 300, 600)   # seconds; capped at the last value

    $stickyGames = @{}           # game child-process names seen this run (Addition B)
    $gpuFreeStreak = 0           # consecutive polls with GPU free after a drain
    $drained = $false            # did we unload since the last model load?

    # Sleep-guard setup (owner 2026-20): kernel32 SetThreadExecutionState via
    # Add-Type (PS 5.1-safe single-line MemberDefinition); the daemon loop
    # thread owns the request. Held while Basalt is busy (engine-busy state
    # = in-flight request, or a watched game active); released when idle ->
    # Windows native idle sleep may proceed (fleet-wake WoL covers the next
    # request; the roles/basalt lane sets the AC standby timeout so sleep is
    # permitted at all).
    if (-not ('Basalt.SleepGuard' -as [type])) {
        Add-Type -Namespace Basalt -Name SleepGuard -MemberDefinition '[DllImport("kernel32.dll", SetLastError = true)] public static extern uint SetThreadExecutionState(uint esFlags);'
    }
    $SleepGuardHeld = $false
    $poll = 0
    try {
        while ($true) {
            $poll++
            # 1e stop-file protocol: restart/update modes write it; the daemon
            # exits on it (Stop-DaemonAndWait confirms the exit before swapping).
            if (Test-Path -LiteralPath $StopFile) {
                Write-Log 'daemon' "stop-file $StopFile present; exiting"
                break
            }
            try {
                # (a) ensure server running — crash-loop guarded.
                $up = Test-ServerUp
                if ($up) {
                    if ($null -eq $serverUpSince) { $serverUpSince = (Get-Date) }
                    # H1: sustained healthy uptime (>=60s) resets the crash guard
                    # (otherwise 5 crashes spread over weeks would kill it for good).
                    if ((Get-Date) -ge $serverUpSince.AddSeconds(60)) {
                        if ($crashAttempts -gt 0 -or $crashGivenUp) {
                            Write-Log 'daemon' ("server stable >=60s; resetting crash-loop guard (attempts={0} givenUp={1})" -f $crashAttempts, $crashGivenUp)
                        }
                        $crashAttempts = 0
                        $crashGivenUp = $false
                        $nextRestartAllowed = $null
                    }
                } else {
                    $serverUpSince = $null
                    $procs = Get-ServerProcesses
                    if ($procs.Count -eq 0) {
                        if ($crashGivenUp) {
                            Write-Log 'daemon' 'crash-loop guard has given up; staying idle (manual restart required)'
                        } elseif ($crashAttempts -ge 5) {
                            $crashGivenUp = $true
                            Write-Log 'daemon' 'crash-loop guard: giving up after 5 attempts; manual restart required'
                        } elseif ($null -ne $nextRestartAllowed -and (Get-Date) -lt $nextRestartAllowed) {
                            # still inside the backoff window; do nothing this poll
                        } else {
                            Write-Log 'daemon' 'server down (no process); starting'
                            Start-Server
                            $crashAttempts++
                            $idx = [math]::Min($crashAttempts - 1, $backoffSchedule.Count - 1)
                            $nextRestartAllowed = (Get-Date).AddSeconds($backoffSchedule[$idx])
                        }
                    } else {
                        Write-Log 'daemon' 'server process present but port not answering; waiting'
                    }
                }

                # (b) game detection (Addition B; lightweight, <=2 enumerations).
                $gameActive = Get-GameActive -Sticky $stickyGames
                Publish-LlmTierInUse -InUse $gameActive

                # (c) metrics + game guard (NO power policy — the elevated
                # basalt-power task owns the cap).
                $m = Get-Metrics
                if ($null -eq $m) {
                    Write-Log 'state' "metrics unreachable ($script:LastMetricsError)"
                } else {
                    $state = [string]$m.live.state
                    $model = [string]$m.engine.model
                    $hasFree = $m.engine.PSObject.Properties['vram_free_mib']
                    $free = -1
                    if ($hasFree) { $free = [int]$m.engine.vram_free_mib }

                    # Model actively loaded -> clear the post-drain trackers.
                    if ($ActiveStates -contains $state) {
                        $drained = $false
                        $gpuFreeStreak = 0
                    }

                    # Game guard (old game-guard.ps1, folded in). Trigger: a
                    # watched game / launcher child / sticky name is running OR
                    # free VRAM is below the threshold (1d: requires free > 0 so a
                    # present-but-zero reading never fires), while the model is
                    # still loaded (state != unloaded).
                    if ($state -ne 'unloaded') {
                        $vramLow = ($hasFree -and $free -gt 0 -and $free -lt $ThresholdMiB)
                        if ($gameActive -or $vramLow) {
                            Write-Log 'guard' ("busy: state=$state model=$model free=${free}MiB game=$gameActive vramLow=$vramLow - draining + unload")
                            if (Unload-Drain) {
                                $drained = $true
                                $gpuFreeStreak = 0
                            }
                        }
                    }

                    # (d) after a drain, keep a short idle counter: the model
                    # stays unloaded until the GPU frees (the min-free-vram gate
                    # prevents auto-load while a game holds VRAM). We never load
                    # anything; Basalt auto-loads on the next request.
                    if ($drained -and $state -eq 'unloaded' -and $free -ge $ThresholdMiB) {
                        $gpuFreeStreak++
                        if ($gpuFreeStreak -ge 3) {
                            Write-Log 'guard' 'GPU free and model unloaded; Basalt will auto-load on the next request (min-free-vram gate)'
                            $drained = $false
                            $gpuFreeStreak = 0
                        }
                    }

                    # Sleep-guard transition (owner 2026-20): busy = engine-busy
                    # state (in-flight request) OR watched game active. 'idle'
                    # (model loaded, nothing pending) and the IdleStates release
                    # the blocker -> native idle sleep may proceed. Metrics
                    # unreachable = NO transition (keep the current held state —
                    # the state log above says why). Transitions log to the
                    # daemon log — the on-box evidence path (powercfg /requests
                    # shows the holder while busy; docs/basalt.md).
                    $busy = ($BusyStates -contains $state) -or $gameActive
                    if ($busy -and -not $SleepGuardHeld) {
                        Set-SleepGuard $true
                        $SleepGuardHeld = $true
                        Write-Log 'guard' ("sleep-blocker HELD (state=$state model=$model game=$gameActive)")
                    } elseif (-not $busy -and $SleepGuardHeld) {
                        Set-SleepGuard $false
                        $SleepGuardHeld = $false
                        Write-Log 'guard' ("sleep-blocker RELEASED (state=$state model=$model) — native idle sleep permitted")
                    }
                }

                # H1: persist the crash-guard state so `status` can surface it.
                $nextIn = $null
                if ($null -ne $nextRestartAllowed) {
                    $secs = [int][math]::Round(($nextRestartAllowed - (Get-Date)).TotalSeconds)
                    if ($secs -gt 0) { $nextIn = $secs }
                }
                Write-DaemonState -ServerUp $up -CrashAttempts $crashAttempts -GivenUp $crashGivenUp -NextRestartIn $nextIn
            } catch {
                Write-Log 'error' $_.Exception.Message
            }
            Start-Sleep -Seconds $PollSeconds
        }
    } finally {
        # Sleep-guard: release on clean exit (the transition logs are the
        # evidence trail; a crash releases implicitly — the request is
        # thread-scoped and dies with the process).
        if ($SleepGuardHeld) {
            try { Set-SleepGuard $false; Write-Log 'daemon' 'sleep-blocker released (clean exit)' } catch { }
        }
        # Clean exit (stop-file path or any other break): remove the PID file,
        # but ONLY if it still names us (a force-kill leaves it for
        # Stop-DaemonAndWait / stale-file cleanup instead).
        try {
            if (Test-Path -LiteralPath $DaemonPidFile) {
                $cur = ([string](Get-Content -LiteralPath $DaemonPidFile -TotalCount 1 -ErrorAction Stop)).Trim()
                if ($cur -eq [string]$PID) {
                    Remove-Item -LiteralPath $DaemonPidFile -Force -ErrorAction SilentlyContinue
                }
            }
        } catch { }
        if ($mutex -and $mutexHeld) {
            try { $mutex.ReleaseMutex() } catch { }
            try { $mutex.Dispose() } catch { }
        }
        Write-Log 'daemon' 'stopped'
    }
    return 0
}

function Invoke-Power {
    # ELEVATED power-cap loop (the basalt-power task). Legacy basalt-power-watch
    # semantics: 400 W while a model is loaded, 600 W when idle, a ConfirmPolls
    # gate before dropping the cap, entry/exit limit handling, and a 12-poll
    # drift re-assert. Polls /metrics every 5 s (legacy cadence); logs to
    # $PowerLog (legacy name kept for continuity). The task action points at
    # THIS script (-Mode power), so basalt.ps1 edits affect power behavior on
    # the next task restart. The old wake-event resume task is folded in: the
    # drift re-assert covers a wake within ~60 s (the box never sleeps on AC).
    #
    # NEVER spin unelevated: nvidia-smi -pl needs Administrator.
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).
        IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        Write-PowerLog 'power mode requires elevation (run via the basalt-power task); exiting'
        return 1
    }

    # Single-instance guard (named mutex), like the legacy watcher.
    $mutex = $null; $mutexHeld = $false
    try {
        $mutex = New-Object Threading.Mutex($false, 'Global\basalt-power-watch')
        try { $mutexHeld = $mutex.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $mutexHeld = $true }
    } catch {
        Write-PowerLog "mutex unavailable ($($_.Exception.Message)); continuing without guard"
        $mutex = $null; $mutexHeld = $false
    }
    if ($mutex -and -not $mutexHeld) {
        Write-PowerLog 'another power-watch instance is already running; exiting'
        return 0
    }

    # M2: delete a STALE stop-file at entry (legacy semantics — same pattern as
    # the daemon's daemon.stop): a leftover from a previous run must not make
    # the power loop exit immediately at logon.
    if (Test-Path -LiteralPath $PowerStopFile) {
        Write-PowerLog "removing stale stop-file $PowerStopFile (leftover from a previous run)"
        Remove-Item -LiteralPath $PowerStopFile -Force -ErrorAction SilentlyContinue
    }

    # Fleet GPU policy override (gpu-policy.json — ansible llm_engine lane
    # renders it from fleet_gpu_profiles; absent/unparsable -> defaults stand).
    if (Test-Path -LiteralPath $GpuPolicyFile) {
        try {
            $gp = Get-Content -LiteralPath $GpuPolicyFile -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($gp.PSObject.Properties['power_active_w'] -and $gp.power_active_w) { $script:ActiveW = [int]$gp.power_active_w }
            if ($gp.PSObject.Properties['power_idle_w'] -and $gp.power_idle_w) { $script:IdleW = [int]$gp.power_idle_w }
            if ($gp.PSObject.Properties['clock_lock'] -and $gp.clock_lock) { $script:ClockLock = [string]$gp.clock_lock }
            if ($gp.PSObject.Properties['clock_restore'] -and $gp.clock_restore) { $script:ClockRestore = [string]$gp.clock_restore }
            Write-PowerLog ("fleet gpu-policy override: active={0}W idle={1}W clockLock={2}" -f $script:ActiveW, $script:IdleW, ($(if ($script:ClockLock) { $script:ClockLock } else { 'none' })))
        } catch {
            Write-PowerLog ("gpu-policy.json unparsable ({0}); defaults stand" -f $_.Exception.Message)
        }
    }

    Write-PowerLog ("starting: active={0}W idle={1}W confirmPolls={2} poll=5s" -f $ActiveW, $IdleW, $ConfirmPolls)

    # Entry reset: guarantees the default (idle) limit even if the last session
    # died at the cap (legacy watcher semantics). Clocks: -lgc is NOT
    # persistent across reboots/driver reloads — the entry reset restores
    # them (the loop re-locks when a model loads).
    $null = Reset-GpuClock 'entry: clocks unlocked'
    $null = Set-PowerLimit $IdleW 'entry: restore default'

    $idleStreak = 0
    $poll = 0
    try {
        while ($true) {
            $poll++
            # Legacy stop-file convention: a stop-file ends the loop.
            if (Test-Path -LiteralPath $PowerStopFile) {
                Write-PowerLog "stop-file $PowerStopFile present; exiting"
                break
            }
            try {
                $m = Get-Metrics
                if ($null -eq $m) {
                    # Unreachable / unknown state: hold the current limit (never flap).
                    Write-PowerLog "metrics unreachable ($script:LastMetricsError); holding"
                    $idleStreak = 0
                } else {
                    $state = [string]$m.live.state
                    $model = [string]$m.engine.model
                    if ($ActiveStates -contains $state) {
                        $idleStreak = 0
                        $null = Set-PowerLimit $ActiveW "model loaded: $model=$state"
                        $null = Set-GpuClock "model loaded: $model=$state"
                    } elseif ($IdleStates -contains $state) {
                        $idleStreak++
                        if ($idleStreak -ge $ConfirmPolls) {
                            $null = Set-PowerLimit $IdleW "model asleep/unloaded: $model=$state"
                            $null = Reset-GpuClock "model asleep/unloaded: $model=$state"
                        }
                    }
                    # Unknown state(s): hold (default-to-safe).
                }
                # Drift re-assert (legacy watcher): every 12 polls (~60 s at the
                # 5 s cadence), if the card's current limit differs from what we
                # intended, re-apply. This also covers a wake-from-sleep.
                if (($poll % 12) -eq 0 -and $null -ne $script:IntendedPower) {
                    $cur = Get-CardLimit 'power.limit'
                    if ($null -ne $cur -and [math]::Abs($cur - $script:IntendedPower) -gt 0.5) {
                        Write-PowerLog ("drift: current {0}W != intended {1}W" -f $cur, $script:IntendedPower)
                        $intended = $script:IntendedPower
                        $script:IntendedPower = $null
                        $null = Set-PowerLimit $intended 'drift re-assert'
                    }
                }
            } catch {
                Write-PowerLog ("error: {0}" -f $_.Exception.Message)
            }
            Start-Sleep -Seconds 5
        }
    } finally {
        # Graceful exit: restore the default limit + clocks (legacy watcher
        # semantics).
        $null = Reset-GpuClock 'exit: clocks unlocked'
        $null = Set-PowerLimit $IdleW 'exit: restore default'
        if ($mutex -and $mutexHeld) {
            try { $mutex.ReleaseMutex() } catch { }
            try { $mutex.Dispose() } catch { }
        }
        Write-PowerLog 'stopped'
    }
    return 0
}

function Invoke-PowerTasks {
    # ONE-TIME, ELEVATED: register the merged basalt-power task and remove the
    # legacy basalt-power-watch / basalt-power-resume tasks. This is the ONLY
    # elevated step in the whole design (registering/deleting a Highest task
    # needs admin). The merged task is ONLOGON + Highest; its action runs
    # BasaltMonitor.exe -Mode power THROUGH A HIDDEN VBS LAUNCHER (wscript.exe
    # -> BasaltPowerHidden.vbs, window-style 0) — a resident loop must not
    # live in a closable console window. The old wake-event resume task is folded
    # in (the loop's drift re-assert covers a wake within ~60 s). Idempotent:
    # re-running updates/recreates the task (-Force).
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).
        IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        $self = if ($PSCommandPath) { $PSCommandPath }
                elseif ($PSScriptRoot) { Join-Path $PSScriptRoot 'basalt.ps1' }
                else { Join-Path $ScriptDir 'basalt.ps1' }
        Write-Host 'power-tasks requires elevation (registering/deleting a Highest task needs admin).'
        Write-Host 'Run this ONCE, elevated (one UAC click):'
        Write-Host ("  Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','{0}','-Mode','power-tasks'" -f $self)
        return 1
    }

    if (-not (Test-Path -LiteralPath $DaemonExe)) {
        throw "BasaltMonitor.exe not found ($DaemonExe) - run `basalt.ps1 install` first."
    }
    # Ensure the deployed script exists (the task action points at it).
    $selfPath = if ($PSCommandPath) { $PSCommandPath }
                elseif ($PSScriptRoot) { Join-Path $PSScriptRoot 'basalt.ps1' }
                else { Join-Path $ScriptDir 'basalt.ps1' }
    if ($selfPath -ne $DeployedScript -and (Test-Path -LiteralPath $selfPath)) {
        Copy-Item -LiteralPath $selfPath -Destination $DeployedScript -Force
        Write-Log 'power-tasks' "deployed self to $DeployedScript"
    }

    # HIDDEN launcher (e2e-proven 2026-12-16): running BasaltMonitor.exe
    # -Mode power directly with -LogonType Interactive gave the resident
    # elevated loop a VISIBLE console window — the owner closed it and the
    # loop died (lastResult 0xC000013A). A resident loop must not live in a
    # closable window: the task action is now wscript.exe + this VBS, which
    # launches the loop hidden (window-style 0) without waiting. Rewritten
    # every power-tasks run (idempotent).
    $PowerVbs = Join-Path $BinDir 'BasaltPowerHidden.vbs'
    @"
' Basalt power-cap loop - hidden launcher (the basalt-power task action).
' Generated by basalt.ps1 -Mode power-tasks; do not edit by hand.
' One-shot, hidden (window-style 0), no wait (False). NO restart loop on
' purpose: Invoke-Power has clean exits (stop-file, single-instance mutex)
' that a relaunch loop would fight; recovery is the ONLOGON trigger + the
' loop's own drift re-assert.
Set sh = CreateObject("WScript.Shell")
q = Chr(34)
cmd = q & "$DaemonExe" & q & " -NoProfile -ExecutionPolicy Bypass -File " & q & "$DeployedScript" & q & " -Mode power"
sh.Run cmd, 0, False
"@ | Set-Content -LiteralPath $PowerVbs -Encoding ASCII
    Write-Log 'power-tasks' "wrote hidden launcher $PowerVbs"

    $userId = "$env:COMPUTERNAME\$env:USERNAME"
    $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
    $action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"{0}"' -f $PowerVbs) -WorkingDirectory $B
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
    Register-ScheduledTask -TaskName $PowerTask -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings `
        -Description 'Basalt GPU power cap: 400 W loaded / 600 W idle (legacy basalt-power-watch semantics, elevated). HIDDEN: action = wscript.exe -> BasaltPowerHidden.vbs -> BasaltMonitor.exe -Mode power (window-style 0, no wait), so no closable console window can kill the loop. The VBS points at the deployed basalt.ps1, so basalt.ps1 edits affect power on the next task restart.' `
        -Force | Out-Null
    Write-Log 'power-tasks' "registered merged task '$PowerTask' (ONLOGON, $userId, Highest) -> wscript.exe $PowerVbs -> $DaemonExe -Mode power (hidden)"

    # Remove the legacy tasks (the resume/wake-event behavior is folded into the
    # loop's drift re-assert; the box never sleeps on AC).
    foreach ($tn in $LegacyPowerTasks) {
        Remove-TaskIfPresent $tn
    }

    # M1: the OLD legacy watcher PROCESS may still be running and holding the
    # shared mutex 'Global\basalt-power-watch' — the new power instance would
    # exit on the mutex collision until it dies. Stop it (cmdline match on
    # basalt-power-watch.ps1; power-tasks runs elevated, so the kill is
    # permitted), then start the merged task so the new loop is live
    # immediately. Idempotent re-run safe: an already-running task is not
    # restarted (MultipleInstances IgnoreNew), and a re-run just re-registers.
    $legacyWatcherKilled = 0
    foreach ($p in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) {
        if ([int]$p.ProcessId -eq $PID) { continue }
        $cl = [string]$p.CommandLine
        if ($cl -and $cl -match 'basalt-power-watch\.ps1') {
            try {
                Stop-Process -Id ([int]$p.ProcessId) -Force -ErrorAction Stop
                $legacyWatcherKilled++
                Write-Log 'power-tasks' "stopped legacy watcher PID $([int]$p.ProcessId) (was holding the power mutex)"
            } catch {
                Write-Log 'warn' "could not stop legacy watcher PID $([int]$p.ProcessId): $($_.Exception.Message); the new power loop may exit on the mutex until it dies"
            }
        }
    }
    if ($legacyWatcherKilled -gt 0) { Start-Sleep -Seconds 2 }   # let the mutex release

    try {
        Start-ScheduledTask -TaskName $PowerTask -ErrorAction Stop
        Write-Log 'power-tasks' "started '$PowerTask'; the new power loop is live"
    } catch {
        Write-Log 'warn' ("registered '$PowerTask' but could not start it now ({0}); it will run at the next logon, or start it manually: Start-ScheduledTask {1}" -f $_.Exception.Message, $PowerTask)
    }

    Write-Host "Merged power task '$PowerTask' registered and started; legacy tasks removed."
    Write-Host 'The legacy basalt-power-watch.ps1 FILE is left in place - remove it yourself when ready.'
    return 0
}

# ---- dispatch ----
Read-ApiKey
$exitCode = 0
try {
    switch ($Mode) {
        'install'     { Invoke-Install }
        'update'      { Invoke-Update }
        'configure'   { Invoke-Configure }
        'restart'     { $exitCode = Invoke-Restart }
        'daemon'      { $exitCode = Invoke-Daemon }
        'power'       { $exitCode = Invoke-Power }
        'power-tasks' { $exitCode = Invoke-PowerTasks }
        'gamecheck'   { $exitCode = Invoke-GameCheck }
        'status'      { Show-Status }
    }
} catch {
    Write-Log 'error' $_.Exception.Message
    $exitCode = 1
}
exit $exitCode
