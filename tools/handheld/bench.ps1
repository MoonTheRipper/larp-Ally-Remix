<#
.SYNOPSIS
  One unattended benchmark run: starts the game through run-game.ps1, presses
  Space at the title once the pipelines are made, leaves the character where
  the save puts it, measures a fixed stretch of the world from the scrubbed
  log and closes the game.

.DESCRIPTION
  Nothing is touched while it measures, so every run looks at the same place
  of the same save: runs of different builds or variables are comparable,
  which free play is not (the scene moves the frame time more than most
  settings do). Alternate the runs you compare (a, b, a, b, ...).

  The game is started in a window of its own through run-game.ps1 with
  -Seconds as a hard stop, so it ends cleanly even if this script is stopped.
  Only scrubbed copies of the log are read (run-game.ps1 -Snapshot while it
  runs, its scrubbed\ folder after). One line per run is added to
  %LOCALAPPDATA%\larp-ally-dev\bench\results.csv.

  Space reaches the game only while its window is in front and the desktop is
  not locked; the window is brought forward before each press.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\handheld\bench.ps1 -Label base
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\handheld\bench.ps1 -Label x -Set "LARP_SOMETHING=1"
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\handheld\bench.ps1 -Report 20261215-012123 -SettleSeconds 0 -MeasureSeconds 99999
#>
[CmdletBinding()]
param(
    # A name for the run in results.csv.
    [string]$Label = 'run',
    # Variables for this run only, as run-game.ps1 -Set takes them.
    [string]$Set = '',
    # The larp.exe to run (run-game.ps1 -Larp); default: the release build.
    [string]$Larp = '',
    # Seconds in the world before measuring (streaming, the camera settling).
    [int]$SettleSeconds = 60,
    # Seconds measured.
    [int]$MeasureSeconds = 180,
    # Longest wait from the start to the world.
    [int]$MaxLoadSeconds = 1800,
    # Only report on this run folder (its name under runs\): start nothing.
    [string]$Report = '',
    # Walk a fixed route while measuring (out and back on three headings,
    # repeated) instead of standing still: more of the world, still the same
    # input every run.
    [switch]$Walk
)

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'

$here = $PSScriptRoot
$runner = Join-Path $here 'run-game.ps1'
$devRoot = Join-Path $env:LOCALAPPDATA 'larp-ally-dev'
$runsRoot = Join-Path $devRoot 'runs'
$benchRoot = Join-Path $devRoot 'bench'
New-Item -ItemType Directory -Force -Path $benchRoot | Out-Null

function Read-Lines([string[]]$paths) {
    foreach ($p in $paths) {
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { continue }
        $stream = New-Object IO.FileStream($p, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try { $text = (New-Object IO.StreamReader($stream, $true)).ReadToEnd() } finally { $stream.Dispose() }
        foreach ($line in $text -split "`r?`n") { $line -replace '\x1b\[[0-9;]*m', '' }
    }
}

function Get-LogTime([string]$line) {
    if ($line -match '^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?)Z') {
        return [datetime]::ParseExact($Matches[1].Substring(0, 19), 'yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    }
    $null
}

# The first 5 s window with a world on screen (over 1000 draws a frame).
function Get-WorldStart($lines) {
    foreach ($x in $lines) {
        if ($x -match ' [\d.]+ fps, [\d.]+ ms/frame.*? (\d+) draws/frame' -and [int]$Matches[1] -gt 1000) { return Get-LogTime $x }
    }
    $null
}

function Get-Median($values) {
    $s = @($values | Sort-Object)
    if ($s.Count -eq 0) { return [double]::NaN }
    if ($s.Count % 2) { return [double]$s[[int](($s.Count - 1) / 2)] }
    ([double]$s[$s.Count / 2 - 1] + [double]$s[$s.Count / 2]) / 2
}

function Measure-Run($lines, [datetime]$from, [datetime]$to) {
    $fps = New-Object System.Collections.Generic.List[double]
    $draws = New-Object System.Collections.Generic.List[double]
    $gpu = New-Object System.Collections.Generic.List[double]
    $light = New-Object System.Collections.Generic.List[double]
    $phaseSum = @{}
    $phaseFrames = 0
    $whatSum = @{}
    $whatFrames = 0
    foreach ($x in $lines) {
        $t = Get-LogTime $x
        if (-not $t -or $t -lt $from -or $t -gt $to) { continue }
        if ($x -match ' ([\d.]+) fps, [\d.]+ ms/frame.*? (\d+) draws/frame') {
            $fps.Add([double]$Matches[1]); $draws.Add([double]$Matches[2])
        } elseif ($x -match 'by what ran .*?over (\d+) frames: graphics queue ([\d.]+) ms.*?\(stretches a frame, the longest stretch in ms\): (.*)$') {
            $k = [int]$Matches[1]; $gpu.Add([double]$Matches[2]); $whatFrames += $k
            foreach ($m in [regex]::Matches($Matches[3], '(?:^|; )([^;]+?) ([\d.]+) \([\d.]+, [\d.]+\)')) { $whatSum[$m.Groups[1].Value] += $k * [double]$m.Groups[2].Value }
        } elseif ($x -match 'by render phase .*?over (\d+) frames as ms a frame \(stretches a frame, the longest stretch in ms\): (.*)$') {
            $k = [int]$Matches[1]; $body = $Matches[2]; $phaseFrames += $k
            if ($body -match 'phase 1: lighting ([\d.]+)') { $light.Add([double]$Matches[1]) }
            foreach ($m in [regex]::Matches($body, '(phase \d+(?:: [^;(]+?)?|outside render phases) ([\d.]+) \(')) { $phaseSum[$m.Groups[1].Value] += $k * [double]$m.Groups[2].Value }
        }
    }
    [pscustomobject]@{
        Windows = $fps.Count
        Fps = Get-Median $fps
        Draws = Get-Median $draws
        Gpu = Get-Median $gpu
        Lighting = Get-Median $light
        Phases = @($phaseSum.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 8 | ForEach-Object { '{0} {1:F1}' -f $_.Key, ($_.Value / [math]::Max(1, $phaseFrames)) })
        Heaviest = @($whatSum.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 10 | ForEach-Object { '{0} {1:F2}' -f $_.Key, ($_.Value / [math]::Max(1, $whatFrames)) })
    }
}

function Write-Report([string]$runName, $lines, [string]$label, [string]$set) {
    $start = Get-WorldStart $lines
    $errors = @($lines | Where-Object { $_ -match '^\S+Z\s+ERROR' }).Count
    $safe = @($lines | Where-Object { $_ -match 'SAFE MODE' }).Count
    if (-not $start) {
        Write-Host "$runName : the world never came up (errors $errors, safe mode lines $safe)"
        return
    }
    $from = $start.AddSeconds($SettleSeconds)
    $m = Measure-Run $lines $from $from.AddSeconds($MeasureSeconds)
    $line = '{0},{1},"{2}",{3},{4:HH:mm:ss},{5},{6:F1},{7:F0},{8:F1},{9:F1},{10},{11}' -f `
        (Get-Date -Format s), $label, $set, $runName, $start, $m.Windows, $m.Fps, $m.Draws, $m.Gpu, $m.Lighting, $errors, $safe
    $csv = Join-Path $benchRoot 'results.csv'
    if (-not (Test-Path -LiteralPath $csv)) { Set-Content -LiteralPath $csv -Value 'when,label,set,run,world_utc,windows,fps,draws,gpu_ms,lighting_ms,errors,safe_mode' -Encoding UTF8 }
    Add-Content -LiteralPath $csv -Value $line -Encoding UTF8
    Write-Host ("{0} [{1}]: {2} windows; median {3:F1} fps, {4:F0} draws, card {5:F1} ms a frame, lighting {6:F1} ms; errors {7}, safe mode {8}" -f `
        $runName, $label, $m.Windows, $m.Fps, $m.Draws, $m.Gpu, $m.Lighting, $errors, $safe)
    Write-Host ('  phases: ' + ($m.Phases -join '; '))
    Write-Host ('  heaviest: ' + ($m.Heaviest -join '; '))
}

if ($Report) {
    $dir = Join-Path $runsRoot "$Report\scrubbed"
    Write-Report $Report @(Read-Lines @((Join-Path $dir 'play.log'), (Join-Path $dir 'play.log.err'))) $Label $Set
    exit 0
}

Add-Type -Namespace LarpBench -Name Native -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
[DllImport("user32.dll")] public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);
[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);
[DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, int dx, int dy, uint dwData, UIntPtr dwExtraInfo);
'@

# Virtual key and scan code of each movement key (controls.ini's defaults).
$keys = @{ W = @(0x57, 0x11); A = @(0x41, 0x1E); S = @(0x53, 0x1F); D = @(0x44, 0x20) }

function Send-KeyHold([string]$key, [int]$ms) {
    $vk, $scan = $keys[$key]
    [LarpBench.Native]::keybd_event([byte]$vk, [byte]$scan, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds $ms
    [LarpBench.Native]::keybd_event([byte]$vk, [byte]$scan, 2, [UIntPtr]::Zero)
}

# A relative mouse move in small steps, as a hand turning the camera would.
function Send-Turn([int]$dx) {
    $step = if ($dx -lt 0) { -20 } else { 20 }
    for ($i = 0; $i -lt [math]::Abs($dx / $step); $i++) {
        [LarpBench.Native]::mouse_event(1, $step, 0, 0, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds 10
    }
}

# The route for -Walk until $seconds have passed: forward and back on the
# starting heading, then turned right, then turned left, each turn undone.
function Invoke-Walk([IntPtr]$window, [int]$seconds) {
    try { Invoke-WalkLegs $window $seconds } finally { Clear-MovementKeys }
}

# Lets every movement key up. A run stopped while it held one leaves Windows
# reporting it held, and the game then walks on by itself.
function Clear-MovementKeys {
    foreach ($k in $keys.Values) { [LarpBench.Native]::keybd_event([byte]$k[0], [byte]$k[1], 2, [UIntPtr]::Zero) }
}

function Invoke-WalkLegs([IntPtr]$window, [int]$seconds) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $legs = @(0, 600, -600)
    while ($clock.Elapsed.TotalSeconds -lt $seconds) {
        foreach ($turn in $legs) {
            if ($clock.Elapsed.TotalSeconds -ge $seconds) { break }
            if ([LarpBench.Native]::GetForegroundWindow() -ne $window) {
                [LarpBench.Native]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)
                [LarpBench.Native]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)
                $null = [LarpBench.Native]::SetForegroundWindow($window)
                Start-Sleep -Milliseconds 300
            }
            Send-Turn $turn
            Send-KeyHold 'W' 5000
            Send-KeyHold 'S' 5000
            Send-Turn (-$turn)
        }
    }
}

function Send-Space([IntPtr]$window) {
    if ([LarpBench.Native]::GetForegroundWindow() -ne $window) {
        # An Alt press lets this process bring another window forward.
        [LarpBench.Native]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)
        [LarpBench.Native]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)
        $null = [LarpBench.Native]::ShowWindow($window, 9)
        $null = [LarpBench.Native]::SetForegroundWindow($window)
        Start-Sleep -Milliseconds 300
    }
    [LarpBench.Native]::keybd_event(0x20, 0x39, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 120
    [LarpBench.Native]::keybd_event(0x20, 0x39, 2, [UIntPtr]::Zero)
}

# The game's window: the first larp process that has one, else zero. A
# process may be starting or ending as it is read.
function Get-GameWindow {
    foreach ($p in [Diagnostics.Process]::GetProcessesByName('larp')) {
        try { $p.Refresh(); if ($p.MainWindowHandle -ne [IntPtr]::Zero) { return $p.MainWindowHandle } } catch { }
    }
    [IntPtr]::Zero
}

function Close-Game {
    foreach ($p in [Diagnostics.Process]::GetProcessesByName('larp')) {
        try {
            $p.Refresh()
            if ($p.MainWindowHandle -ne [IntPtr]::Zero) {
                $null = $p.CloseMainWindow()
                if (-not $p.WaitForExit(30000)) { Write-Host 'larp did not close in 30 s; the runner ends it at its hard stop' }
            }
        } catch { }
    }
}

if ([Diagnostics.Process]::GetProcessesByName('larp').Count) { throw 'larp is already running' }
Clear-MovementKeys
$marker = Join-Path $devRoot 'cache\safe-mode.marker'
if (Test-Path -LiteralPath $marker) {
    # A crash left it: the next start would be Safe Mode, which measures nothing comparable.
    Remove-Item -LiteralPath $marker -Force
    Write-Host 'removed a safe-mode marker a crash had left'
}

# Keep the display and the system awake while this runs.
$null = [LarpBench.Native]::SetThreadExecutionState([uint32]'0x80000003')

$hardStop = $MaxLoadSeconds + $SettleSeconds + $MeasureSeconds + 120
$before = @(Get-ChildItem -LiteralPath $runsRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object Name)
$setAll = ("LARP_CARD_TIMES=1 $Set").Trim()
$runnerArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$runner`"", '-Seconds', $hardStop,
    '-LarpArgs', '"-- -skipToIIS"', '-Set', "`"$setAll`"")
if ($Larp) { $runnerArgs += @('-Larp', "`"$Larp`"") }
$runnerProc = Start-Process -FilePath 'powershell.exe' -ArgumentList $runnerArgs -WindowStyle Minimized -PassThru
Write-Host "[$Label] started (hard stop after $hardStop s): $setAll"

$clock = [Diagnostics.Stopwatch]::StartNew()
$runName = $null
$worldAt = $null
$warm = $false
$lastPress = -100
$gaveUp = $null
while ($clock.Elapsed.TotalSeconds -lt $MaxLoadSeconds) {
    Start-Sleep -Seconds 5
    if ($runnerProc.HasExited) { break }
    if (-not $runName) {
        $runName = @(Get-ChildItem -LiteralPath $runsRoot -Directory | ForEach-Object Name | Where-Object { $before -notcontains $_ } | Sort-Object) | Select-Object -Last 1
        # The runner makes the folder within seconds of starting; a runner
        # that has not by now is stuck before larp starts.
        if (-not $runName -and $clock.Elapsed.TotalSeconds -ge 120) { $gaveUp = 'the runner made no run folder in 120 s'; break }
        if (-not $runName) { continue }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $runsRoot "$runName\play.log"))) { continue }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $runner -Snapshot | Out-Null
    $snap = Join-Path $runsRoot "$runName\scrubbed"
    $lines = @(Read-Lines @((Join-Path $snap 'play.snapshot.log'), (Join-Path $snap 'play.snapshot.log.err')))
    if (Get-WorldStart $lines) { $worldAt = $clock.Elapsed.TotalSeconds; break }
    # A removed device or a stop at startup never reaches the world.
    if (@($lines | Where-Object { $_ -match 'device removal|device removed|so larp stops here' }).Count) { $gaveUp = 'the GPU device was lost or never made'; break }
    if (-not $warm) { $warm = [bool](@($lines | Where-Object { $_ -match 'startup warmup complete' }).Count) }
    if ($warm -and $clock.Elapsed.TotalSeconds - $lastPress -ge 10) {
        $window = Get-GameWindow
        if ($window -ne [IntPtr]::Zero) {
            Send-Space $window
            $lastPress = $clock.Elapsed.TotalSeconds
        }
    }
}

if ($null -ne $worldAt) {
    Write-Host ("[$Label] in the world after {0:F0} s; measuring{1}" -f $worldAt, $(if ($Walk) { ' while walking' } else { '' }))
    # The world was seen within the last poll: settle and measure, with a margin.
    if ($Walk) {
        Start-Sleep -Seconds $SettleSeconds
        Invoke-Walk (Get-GameWindow) ($MeasureSeconds + 15)
    } else {
        Start-Sleep -Seconds ($SettleSeconds + $MeasureSeconds + 15)
    }
} elseif ($gaveUp) {
    Write-Host "[$Label] gave up: $gaveUp"
} else {
    Write-Host "[$Label] no world within $MaxLoadSeconds s"
}
Close-Game
if ($null -ne $worldAt) {
    $null = $runnerProc.WaitForExit(($hardStop + 60) * 1000)
} elseif (-not $runnerProc.WaitForExit(90000)) {
    # No world: a hung larp or runner would otherwise hold the run until the
    # hard stop. The runner then scrubs nothing, so the last snapshot stands in.
    if ($runName) { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $runner -Snapshot | Out-Null }
    & taskkill.exe /PID $runnerProc.Id /T /F | Out-Null
    Write-Host "[$Label] ended the runner and what it started"
}
$null = [LarpBench.Native]::SetThreadExecutionState([uint32]'0x80000000')

if (-not $runName) { throw 'no run folder appeared' }
$dir = Join-Path $runsRoot "$runName\scrubbed"
$base = if (Test-Path -LiteralPath (Join-Path $dir 'play.log')) { 'play' } else { 'play.snapshot' }
Write-Report $runName @(Read-Lines @((Join-Path $dir "$base.log"), (Join-Path $dir "$base.log.err"))) $Label $Set
# A run with no world fails, so a series can stop rather than run on a lost device.
if ($null -eq $worldAt) { exit 2 }
