<#
.SYNOPSIS
    OpenCode Machine supervisor for the Windows node: keeps the pair
    `opencode serve --service` (the node's own managed server) and the
    machines worker (`machine-worker.mjs`, dials the home) running, hidden,
    with crash-guarded restarts.

.DESCRIPTION
    Runs as OpenCodeMachine.exe (a renamed powershell.exe copy, so Task
    Manager shows an obvious name) behind ONE Startup entry:
    "OpenCode Machine.lnk" -> OpenCodeMachineHidden.vbs (hidden launch,
    wscript window-style 0 — a resident loop must not live in a closable
    console window; 0xC000013A lesson, see basalt.ps1) -> this script.
    It replaces the two independent vbs restart loops (OpenCodeServer.vbs /
    OpenCodeWorker.vbs).

    Shapes mirrored from setup/basalt/basalt.ps1 (e2e-proven):
      * single-instance mutex Global\opencode-machine (Invoke-Daemon shape);
      * per-child consecutive-restart counter + backoff with a loud log on
        the give-up threshold, reset after sustained healthy uptime
        (basalt crash-loop guard, tuned to these lightweight services:
        instead of giving up after 5 attempts the interval stretches to 60s);
      * separate stdout/stderr redirect files per child (Start-Process cannot
        share one redirect target) with one .prev kept per log;
      * timestamped [tag] log lines.

    Windows PowerShell 5.1 ONLY (the host runs 5.1 via the renamed exe copy):
    no ternary/??/PS7-only syntax.

    Child matching is name AND commandline content. The server child adopts
    EITHER binary: opencode.exe (npm) or opencode-cli.exe (desktop-app
    bundled) running 'serve' — the app's own local server is a detached
    `opencode-cli.exe serve --service` on the same :4097, so the supervisor
    adopts it instead of fighting it (whoever bound :4097 first owns it;
    the supervisor keeps exactly one alive). The worker is node.exe running
    'machine-worker.mjs'. The worker's stderr carries its "connected; hello
    sent" line — the connection evidence — preserved in
    opencode-worker.log.err.
#>

$ErrorActionPreference = 'Continue'

# ---- paths (same resolution the old vbs loops used) ----
$CfgDir       = Join-Path $env:USERPROFILE '.config\opencode'
$OpenCodeExe  = Join-Path $env:APPDATA 'npm\node_modules\@opencode\cli\bin\opencode.exe'
$WorkerScript = Join-Path $CfgDir 'machine-worker.mjs'
$LogDir       = $env:LOCALAPPDATA
$MachineLog   = Join-Path $LogDir 'opencode-machine.log'
$ServerLog    = Join-Path $LogDir 'opencode-server.log'
$WorkerLog    = Join-Path $LogDir 'opencode-worker.log'

# ---- tunables ----
$PollSeconds          = 5    # legacy vbs cadence
$GiveUpAfter          = 5    # consecutive rapid restarts before the stretch
$SlowIntervalSeconds  = 60   # stretched restart interval once the guard trips
$StableResetSeconds   = 60   # sustained uptime that resets the guard

# ---- logging (basalt Write-Log shape) ----
function Write-Log {
    param([string]$Tag, [string]$Message)
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Tag, $Message
    Write-Host $line
    try { Add-Content -LiteralPath $MachineLog -Value $line -ErrorAction Stop } catch { }
}

# ---- node resolution: %ProgramFiles%\nodejs\node.exe, else PATH ----
function Resolve-NodeExe {
    $p = Join-Path $env:ProgramFiles 'nodejs\node.exe'
    if (Test-Path -LiteralPath $p) { return $p }
    $c = Get-Command node -ErrorAction SilentlyContinue
    if ($c) { return [string]$c.Source }
    return $null
}

# ---- opencode exe resolution (per start): prefer the desktop app's bundled
# CLI, fallback the npm install. The app auto-updates its bundled CLI, so the
# version always matches the app's "local server" expectation; the npm binary
# only triggers the app's version-mismatch warning.
function Resolve-OpenCodeExe {
    # Candidate 1: the app-bundled CLI at
    # %APPDATA%\rune-opencode\cli\<version-dir>\opencode-cli.exe. The glob is
    # NON-RECURSIVE — the current layout is exactly one level deep. With
    # multiple version dirs, pick the newest by LastWriteTime: version
    # strings like '0.0.0-dev-1441-x64' do NOT name-sort reliably.
    $best = $null
    foreach ($h in @(Get-ChildItem -Path (Join-Path $env:APPDATA 'rune-opencode\cli\*\opencode-cli.exe') -ErrorAction SilentlyContinue)) {
        if (-not $best -or $h.LastWriteTime -gt $best.LastWriteTime) { $best = $h }
    }
    if ($best) { return $best.FullName }
    # Candidate 2 (fallback): the npm install.
    if (Test-Path -LiteralPath $OpenCodeExe) { return $OpenCodeExe }
    return $null
}

# ---- child detection: process name AND commandline content ----
# $ProcNames is an ARRAY: the WQL filter becomes "Name='a' OR Name='b'". The
# server child passes both 'opencode.exe' (npm) and 'opencode-cli.exe'
# (desktop app) so an app-managed local server is adopted, not fought.
function Test-ChildRunning {
    param([string[]]$ProcNames, [string]$CmdMatch)
    try {
        $nameFilter = ($ProcNames | ForEach-Object { "Name='$_'" }) -join ' OR '
        foreach ($p in @(Get-CimInstance Win32_Process -Filter $nameFilter -ErrorAction Stop)) {
            $cl = [string]$p.CommandLine
            if ($cl -and $cl -match $CmdMatch) { return $true }
        }
    } catch { }
    return $false
}

# ---- log rotation before overwrite: keep ONE .prev per log ----
function Rotate-Log {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) {
        Move-Item -LiteralPath $Path -Destination "$Path.prev" -Force -ErrorAction SilentlyContinue
    }
}

# ---- child specs ----
# Process is the primary/default name (used for logging and as the detection
# name when Names is absent); Names lists every binary the child is detected
# by. The server child adopts EITHER opencode binary (npm or desktop-app).
$children = @(
    @{ Name = 'opencode-server'; Process = 'opencode.exe';
       Names = @('opencode.exe', 'opencode-cli.exe'); Match = 'serve';
       StdOut = $ServerLog; StdErr = "$ServerLog.err" },
    @{ Name = 'opencode-worker'; Process = 'node.exe'; Match = 'machine-worker\.mjs';
       StdOut = $WorkerLog; StdErr = "$WorkerLog.err" }
)
$state = @{}
foreach ($c in $children) {
    $state[$c.Name] = @{ Consecutive = 0; UpSince = $null; NextAllowed = $null; ExeWarned = $false }
}

# ---- single-instance guard (basalt mutex shape) ----
$mutex = $null; $mutexHeld = $false
try {
    $mutex = New-Object Threading.Mutex($false, 'Global\opencode-machine')
    try { $mutexHeld = $mutex.WaitOne(0) }
    catch [Threading.AbandonedMutexException] { $mutexHeld = $true }
} catch {
    Write-Log 'warn' "mutex unavailable ($($_.Exception.Message)); continuing without guard"
    $mutex = $null; $mutexHeld = $false
}
if ($mutex -and -not $mutexHeld) {
    Write-Log 'machine' 'another OpenCode Machine instance is already running; exiting'
    exit 0
}

Write-Log 'machine' ("starting: pid={0} server-exe=resolved per start (prefer desktop-app bundled CLI, fallback npm {1}) worker={2} node-fallback=PATH logs={3}" -f `
    $PID, $OpenCodeExe, $WorkerScript, $LogDir)

try {
    while ($true) {
        foreach ($c in $children) {
            $st = $state[$c.Name]
            try {
                # (a) child up? track sustained uptime for the guard reset.
                $names = $c.Names
                if (-not $names) { $names = @($c.Process) }
                if (Test-ChildRunning -ProcNames $names -CmdMatch $c.Match) {
                    if ($null -eq $st.UpSince) { $st.UpSince = Get-Date }
                    if ($st.Consecutive -gt 0 -and (Get-Date) -ge $st.UpSince.AddSeconds($StableResetSeconds)) {
                        Write-Log 'machine' ("{0} stable >= {1}s; resetting crash guard (consecutive={2})" -f `
                            $c.Name, $StableResetSeconds, $st.Consecutive)
                        $st.Consecutive = 0
                        $st.NextAllowed = $null
                    }
                    continue
                }

                # (b) child down: honour the backoff window.
                $st.UpSince = $null
                if ($null -ne $st.NextAllowed -and (Get-Date) -lt $st.NextAllowed) { continue }

                # (c) resolve the exe. The server resolves PER START (never
                # cached) so a desktop-app CLI update is picked up at the next
                # child start without restarting the supervisor. A missing exe
                # is a missing dependency: log once and wait (same failure
                # mode as a crash loop — a hot loop on it is not the answer).
                $exe = $null; $argList = $null
                if ($c.Name -eq 'opencode-server') {
                    $exe = Resolve-OpenCodeExe
                    if (-not $exe) {
                        if (-not $st.ExeWarned) {
                            Write-Log 'warn' ("no opencode exe found (app-bundled {0}\rune-opencode\cli\*\opencode-cli.exe, and npm {1}); the server is not managed until one appears" -f $env:APPDATA, $OpenCodeExe)
                            $st.ExeWarned = $true
                        }
                        continue
                    }
                    $argList = 'serve --service'
                } else {
                    $exe = Resolve-NodeExe
                    if (-not $exe) {
                        if (-not $st.ExeWarned) {
                            Write-Log 'warn' ("node.exe not found ({0}\nodejs\node.exe, and not on PATH); the worker is not managed until it appears" -f $env:ProgramFiles)
                            $st.ExeWarned = $true
                        }
                        continue
                    }
                    # Quote the script path (it may contain spaces), like the
                    # old vbs did with Chr(34).
                    $argList = '"{0}"' -f $WorkerScript
                }

                # (d) rotate the logs before overwrite (keep one .prev), then
                # start hidden with separate out/err files.
                Rotate-Log $c.StdOut
                Rotate-Log $c.StdErr
                $ok = $false
                try {
                    Start-Process -FilePath $exe -ArgumentList $argList -WindowStyle Hidden `
                        -RedirectStandardOutput $c.StdOut -RedirectStandardError $c.StdErr -ErrorAction Stop
                    $ok = $true
                } catch {
                    Write-Log 'error' ("could not start {0}: {1}" -f $c.Name, $_.Exception.Message)
                }

                # (e) crash guard: count the attempt; after $GiveUpAfter rapid
                # restarts stretch the interval and log loudly; a successful
                # start below the threshold clears the window.
                $st.Consecutive++
                if ($st.Consecutive -ge $GiveUpAfter) {
                    if ($st.Consecutive -eq $GiveUpAfter) {
                        Write-Log 'guard' ("WARNING: {0} has restarted {1} times in a row - stretching its restart interval to {2}s (evidence: {3})" -f `
                            $c.Name, $st.Consecutive, $SlowIntervalSeconds, $c.StdErr)
                    } else {
                        Write-Log 'guard' ("WARNING: {0} is still failing after {1} consecutive restarts; retrying in {2}s (evidence: {3})" -f `
                            $c.Name, $st.Consecutive, $SlowIntervalSeconds, $c.StdErr)
                    }
                    $st.NextAllowed = (Get-Date).AddSeconds($SlowIntervalSeconds)
                } elseif ($ok) {
                    $st.NextAllowed = $null
                }
                if ($ok) {
                    Write-Log 'machine' ("started {0}: {1} {2} (attempt {3}; log {4})" -f `
                        $c.Name, $exe, $argList, $st.Consecutive, $c.StdOut)
                }
            } catch {
                Write-Log 'error' ("{0}: {1}" -f $c.Name, $_.Exception.Message)
            }
        }
        Start-Sleep -Seconds $PollSeconds
    }
} finally {
    if ($mutex -and $mutexHeld) {
        try { $mutex.ReleaseMutex() } catch { }
        try { $mutex.Dispose() } catch { }
    }
    Write-Log 'machine' 'stopped'
}