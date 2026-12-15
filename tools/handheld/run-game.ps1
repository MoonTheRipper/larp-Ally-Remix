<#
.SYNOPSIS
  Runs larp against the title whose paths are kept in the repository's
  game_dir.env, and keeps only copies of its logs in which those paths are
  replaced by their key names.

.DESCRIPTION
  game_dir.env (or .env) at the repository root is gitignored and is read by
  this script only. Its keys (game_dir.env.example):
    LARP_GAME_DIR  the folder holding game_scarlett_master.exe (needed unless GAME_EXE is set)
    GAME_EXE       the title's executable, when it is not <LARP_GAME_DIR>\game_scarlett_master.exe
    PACKAGE_DIR    a FULL release package's Larp folder: FSR and the D3D12 Agility SDK come from it
    any other key  is passed to larp as an environment variable (LARP_CACHE_DIR, LARP_FSR_PATH, ...)

  Unless the file sets them, LARP_CACHE_DIR and LARP_DATA_DIR are
  %LOCALAPPDATA%\larp-ally-dev\cache and \data: test runs never share saves
  or caches with normal play.

  Each run gets its own folder, %LOCALAPPDATA%\larp-ally-dev\runs\<time>\, and
  larp runs from it, so the logs it writes land there. Afterwards every text
  file there is copied to scrubbed\ with each path value from .env replaced by
  <KEY>; the originals are deleted, or moved to raw\ with -KeepRaw. Files that
  cannot be scrubbed (dumps) always go to raw\. Nothing this script prints
  names a value from .env.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\handheld\run-game.ps1 -Check
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\handheld\run-game.ps1 -Seconds 900 -LarpArgs "--card-budget 6144"
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File tools\handheld\run-game.ps1 -Set "LARP_CORES=free"
#>
[CmdletBinding()]
param(
    [ValidateSet('series-s', 'series-x')]
    [string]$Console = 'series-s',
    # The larp.exe to run; default: the package's (-Package), else this
    # repository's release build.
    [string]$Larp,
    # A release package's folder (the one holding bin\, cache\, data\): run as
    # its bin\launch.ps1 runs the game, on copies of its cache\ and data\ made
    # once under %LOCALAPPDATA%\larp-ally-dev\package-<name>\, so its warm
    # shader cache is used and its saves are never written.
    [string]$Package,
    # The file of KEY=VALUE lines; default: game_dir.env at the repository
    # root, else .env there.
    [string]$EnvFile,
    # Stop the run after this many seconds; 0 waits until larp exits.
    [int]$Seconds = 0,
    # Only check .env and the files it names; start nothing.
    [switch]$Check,
    # Start nothing: write scrubbed copies of the newest run's play.log and
    # play.log.err as they stand (scrubbed\*.snapshot.log), while larp may
    # still write them.
    [switch]$Snapshot,
    # Start nothing: write a scrubbed copy of this text file (a package's
    # launcher or options) to %LOCALAPPDATA%\larp-ally-dev\scrubbed-files\.
    [string]$ScrubFile,
    # Keep the unscrubbed logs in raw\ beside the scrubbed ones.
    [switch]$KeepRaw,
    # More arguments for `larp run`, after the executable, space-separated
    # in one string (`powershell -File` hands a list over as one string).
    [string]$LarpArgs = '',
    # Variables for this run only, over .env's: "LARP_CORES=free LARP_UMA=1".
    [string]$Set = ''
)

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'

$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if (-not $EnvFile) {
    $EnvFile = Join-Path $repo 'game_dir.env'
    if (-not (Test-Path -LiteralPath $EnvFile -PathType Leaf)) { $EnvFile = Join-Path $repo '.env' }
}
if ($Package) { $Package = (Resolve-Path -LiteralPath $Package).Path }
if (-not $Larp) { $Larp = if ($Package) { Join-Path $Package 'bin\larp.exe' } else { Join-Path $repo 'target\release\larp.exe' } }

# Keys this script uses itself; they are not passed to larp.
$RunnerKeys = @('GAME_EXE', 'PACKAGE_DIR')
# Extensions of the files that are scrubbed; anything else goes to raw\.
$TextExtensions = @('.log', '.err', '.txt', '.json', '.ini', '.csv', '.md', '.toml', '.cfg')
# How long larp gets to close its window before it is ended.
$GracefulStopMs = 15000

# KEY=VALUE lines; blank lines and # comments skipped, `export ` and one pair
# of surrounding quotes dropped, empty values left out. Errors name the line
# number only, as a malformed line may hold a value.
function Read-DotEnv([string]$path) {
    $vars = [ordered]@{}
    $n = 0
    foreach ($line in [IO.File]::ReadAllLines($path)) {
        $n++
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith('#')) { continue }
        if ($t.StartsWith('export ')) { $t = $t.Substring(7).TrimStart() }
        $eq = $t.IndexOf('=')
        if ($eq -lt 1) { throw "env file line ${n}: expected KEY=VALUE" }
        $key = $t.Substring(0, $eq).Trim()
        if ($key -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw "env file line ${n}: the key is not a variable name" }
        $value = $t.Substring($eq + 1).Trim()
        if ($value.Length -ge 2 -and (($value[0] -eq '"' -and $value[-1] -eq '"') -or ($value[0] -eq "'" -and $value[-1] -eq "'"))) {
            $value = $value.Substring(1, $value.Length - 2)
        }
        if ($value -ne '') { $vars[$key] = $value }
    }
    $vars
}

function Test-PathLike([string]$value) { $value -match '[\\/:]' }

# The spellings a path may take in a log: as written, with either separator,
# and with doubled backslashes (Rust's `{:?}` of a Windows path). Longest
# first, so a file is replaced before the folder that holds it.
function New-ScrubList($vars) {
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($key in $vars.Keys) {
        $value = [string]$vars[$key]
        if (-not (Test-PathLike $value)) { continue }
        $base = $value.TrimEnd('\', '/')
        $back = $base.Replace('/', '\')
        foreach ($form in @($base, $back, $base.Replace('\', '/'), $back.Replace('\', '\\'))) {
            if ($form.Length -ge 3) { $list.Add([pscustomobject]@{ Text = $form; Key = $key }) }
        }
    }
    @($list | Sort-Object -Property @{ Expression = { $_.Text.Length }; Descending = $true } -Unique)
}

function Remove-Secrets([string]$text, $scrub) {
    foreach ($s in $scrub) {
        $text = [regex]::Replace($text, [regex]::Escape($s.Text), "<$($s.Key)>", 'IgnoreCase')
    }
    $text
}

function ConvertTo-Argument([string]$s) { if ($s -match '[\s"]') { '"' + $s.Replace('"', '\"') + '"' } else { $s } }

function Format-ExitCode([int]$code) { '{0} (0x{1:X8})' -f $code, $code }

if (-not (Test-Path -LiteralPath $EnvFile -PathType Leaf)) {
    throw "no env file: create game_dir.env at the repository root from game_dir.env.example"
}
$vars = Read-DotEnv $EnvFile
foreach ($pair in @($Set -split '\s+' | Where-Object { $_ })) {
    $eq = $pair.IndexOf('=')
    if ($eq -lt 1 -or $pair.Substring(0, $eq) -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw "-Set: '$pair' is not KEY=VALUE" }
    $vars[$pair.Substring(0, $eq)] = $pair.Substring($eq + 1)
}

# The title: GAME_EXE, else game_scarlett_master.exe in LARP_GAME_DIR.
$exe = if ($vars.Contains('GAME_EXE')) { $vars['GAME_EXE'] }
       elseif ($vars.Contains('LARP_GAME_DIR')) { Join-Path $vars['LARP_GAME_DIR'] 'game_scarlett_master.exe' }
       else { $null }
if (-not $exe) { throw '.env sets neither GAME_EXE nor LARP_GAME_DIR' }
if (-not $vars.Contains('LARP_GAME_DIR')) { $vars['LARP_GAME_DIR'] = Split-Path -Parent $exe }

# Test runs keep their own caches and saves, so a run never writes over
# normal play's saves and every run of a comparison starts from the same cache.
$devRoot = Join-Path $env:LOCALAPPDATA 'larp-ally-dev'
$copyRoot = $null
$titleArgs = @()
if ($Package) {
    # What the package's bin\launch.ps1 sets (variables and the title's
    # arguments); the frame rate from its options.ini, as there.
    $copyRoot = Join-Path $devRoot ('package-' + (Split-Path -Leaf $Package))
    $frameRate = '60'
    $ini = Join-Path $Package 'options.ini'
    if (Test-Path -LiteralPath $ini) {
        foreach ($line in [IO.File]::ReadAllLines($ini)) {
            if ($line -match '^\s*frame_rate\s*=\s*(30|40|60)\s*(?:[;#].*)?$') { $frameRate = $Matches[1] }
        }
    }
    $launcher = [ordered]@{
        LARP_CACHE_DIR = Join-Path $copyRoot 'cache'
        LARP_DATA_DIR = Join-Path $copyRoot 'data'
        LARP_FRAME_RATE = $frameRate
        LARP_DLSS_PATH = Join-Path $Package 'bin\dlss'
        LARP_FSR_PATH = Join-Path $Package 'bin\fsr'
        LARP_DS_TRIGGERS = '1'
        LARP_PROMPTS = 'auto'
        LARP_TRAINER = '1'
    }
    foreach ($key in $launcher.Keys) { if (-not $vars.Contains($key)) { $vars[$key] = $launcher[$key] } }
    $titleArgs = @('--', '-skipToIIS')
}
if (-not $vars.Contains('LARP_CACHE_DIR')) { $vars['LARP_CACHE_DIR'] = Join-Path $devRoot 'cache' }
if (-not $vars.Contains('LARP_DATA_DIR')) { $vars['LARP_DATA_DIR'] = Join-Path $devRoot 'data' }
foreach ($key in 'LARP_CACHE_DIR', 'LARP_DATA_DIR') { New-Item -ItemType Directory -Force -Path $vars[$key] | Out-Null }
# Frame generation's own picture halfway through the next frame's work on
# the card, not behind all of it: at 12 frames a second on the handheld,
# off put the title's picture 5 ms before the generated one and 75 ms after
# it; on, 26-38 ms each way. Nothing while frame generation is off.
if (-not $vars.Contains('LARP_FG_MIDFRAME')) { $vars['LARP_FG_MIDFRAME'] = '1' }
# The alias pool's targets with memory of their own: UMA shares it by
# default, which makes the layer zero discarded targets (1.7-1.8 ms a frame
# here). Off, alternating runs at the bench spot took 62.9 and 64.0 ms a
# frame against 64.2 and 64.9; the handheld's ~17 GB budget has the room.
if (-not $vars.Contains('LARP_ALIAS_SHARE')) { $vars['LARP_ALIAS_SHARE'] = '0' }

if ($ScrubFile) {
    if (-not (Test-Path -LiteralPath $ScrubFile -PathType Leaf)) { throw "-ScrubFile: no such file" }
    $item = Get-Item -LiteralPath $ScrubFile
    $outDir = Join-Path $devRoot 'scrubbed-files'
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    $dest = Join-Path $outDir ($item.Directory.Name + '_' + $item.Name + '.txt')
    [IO.File]::WriteAllText($dest, (Remove-Secrets ([IO.File]::ReadAllText($item.FullName)) (New-ScrubList $vars)), (New-Object Text.UTF8Encoding $false))
    Write-Host "scrubbed: $dest"
    exit 0
}

if ($Snapshot) {
    $latest = Get-ChildItem -LiteralPath (Join-Path $devRoot 'runs') -Directory -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1
    if (-not $latest -or -not (Test-Path -LiteralPath (Join-Path $latest.FullName 'play.log') -PathType Leaf)) {
        throw 'no running or unscrubbed run with a play.log'
    }
    $scrub = New-ScrubList $vars
    foreach ($name in 'play.log', 'play.log.err') {
        $live = Join-Path $latest.FullName $name
        if (-not (Test-Path -LiteralPath $live -PathType Leaf)) { continue }
        # Shared read and write: larp keeps the file open for writing.
        $stream = New-Object IO.FileStream($live, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try { $text = (New-Object IO.StreamReader($stream, $true)).ReadToEnd() } finally { $stream.Dispose() }
        $dest = Join-Path $latest.FullName ('scrubbed\' + $name.Replace('.log', '.snapshot.log'))
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
        [IO.File]::WriteAllText($dest, (Remove-Secrets $text $scrub), (New-Object Text.UTF8Encoding $false))
        Write-Host "snapshot: $dest ($((Get-Item -LiteralPath $dest).Length) bytes)"
    }
    exit 0
}

$larpDir = Split-Path -Parent $Larp
# (PowerShell's names ignore case: this must not be called $package, the parameter's name.)
$packageDir = if ($vars.Contains('PACKAGE_DIR')) { $vars['PACKAGE_DIR'] } else { $Package }
if ($packageDir -and -not $vars.Contains('LARP_FSR_PATH') -and (Test-Path -LiteralPath (Join-Path $packageDir 'bin\fsr') -PathType Container)) {
    $vars['LARP_FSR_PATH'] = Join-Path $packageDir 'bin\fsr'
}
$agilityHere = Test-Path -LiteralPath (Join-Path $larpDir 'D3D12\D3D12Core.dll')
$agilityInPackage = $packageDir -and (Test-Path -LiteralPath (Join-Path $packageDir 'bin\D3D12\D3D12Core.dll'))

$problems = 0
Write-Host 'env file keys:'
foreach ($key in $vars.Keys) {
    $value = [string]$vars[$key]
    $state = if (Test-PathLike $value) { if (Test-Path -LiteralPath $value) { 'path, exists' } else { $problems++; 'path, MISSING' } } else { 'set' }
    Write-Host ("  {0,-22} {1}" -f $key, $state)
}
$exeFound = Test-Path -LiteralPath $exe -PathType Leaf
if (-not $exeFound) { $problems++ }
Write-Host ('title executable        {0}' -f $(if ($exeFound) { 'found' } else { 'MISSING' }))
Write-Host ('larp.exe                {0}' -f $(if (Test-Path -LiteralPath $Larp -PathType Leaf) { "found ($Larp)" } else { "MISSING ($Larp): cargo build --release -p larp" }))
Write-Host ('D3D12 Agility SDK       {0}' -f $(if ($agilityHere) { 'beside larp.exe' } elseif ($agilityInPackage) { 'in PACKAGE_DIR, copied at start' } else { 'not found: larp falls back to the Windows runtime' }))
Write-Host ('FSR                     {0}' -f $(if ($vars.Contains('LARP_FSR_PATH')) { 'LARP_FSR_PATH set' } elseif (Test-Path -LiteralPath (Join-Path $larpDir 'fsr')) { 'beside larp.exe' } else { 'not found: no FSR upscaling' }))
if ($Package) {
    $copied = @('cache', 'data' | Where-Object { Test-Path -LiteralPath (Join-Path $copyRoot ".copied-$_") })
    Write-Host ('package copies          {0}' -f $(if ($copied.Count -eq 2) { "made ($copyRoot)" } else { 'made at the first run' }))
}
if ($Check) { if ($problems) { exit 1 } else { exit 0 } }
if (-not $exeFound) { throw 'the title executable named in .env does not exist' }

# The package's cache and saves, copied once; a marker says a copy finished.
if ($Package) {
    foreach ($sub in 'cache', 'data') {
        $marker = Join-Path $copyRoot ".copied-$sub"
        if (Test-Path -LiteralPath $marker) { continue }
        Write-Host "copying the package's $sub\ (once)..."
        & robocopy.exe (Join-Path $Package $sub) (Join-Path $copyRoot $sub) /E /MT:8 /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
        if ($LASTEXITCODE -ge 8) { throw "copying the package's $sub\ failed (robocopy exit $LASTEXITCODE)" }
        Set-Content -LiteralPath $marker -Value (Get-Date -Format o)
    }
}
if (-not (Test-Path -LiteralPath $Larp -PathType Leaf)) { throw "no larp.exe at $Larp" }

if (-not $agilityHere -and $agilityInPackage) {
    Copy-Item -Recurse -Force -LiteralPath (Join-Path $packageDir 'bin\D3D12') -Destination $larpDir
}

$scrub = New-ScrubList $vars
$runRoot = Join-Path $devRoot 'runs'
$run = Join-Path $runRoot (Get-Date -Format 'yyyyMMdd-HHmmss')
New-Item -ItemType Directory -Force -Path $run | Out-Null

# The environment larp starts with: .env's keys over this process's, restored after.
$saved = @{}
foreach ($key in $vars.Keys) {
    if ($RunnerKeys -contains $key) { continue }
    $saved[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
    [Environment]::SetEnvironmentVariable($key, [string]$vars[$key], 'Process')
}

$argList = @('run', (ConvertTo-Argument $exe), '--console', $Console, '--execute') + @($LarpArgs -split '\s+' | Where-Object { $_ }) + $titleArgs
$stopped = $false
$clock = [Diagnostics.Stopwatch]::StartNew()
try {
    Write-Host "starting larp ($Console); run folder: $run"
    $p = Start-Process -FilePath $Larp -ArgumentList $argList -WorkingDirectory $run -NoNewWindow -PassThru `
        -RedirectStandardOutput (Join-Path $run 'play.log') -RedirectStandardError (Join-Path $run 'play.log.err')
    $null = $p.Handle  # keeps the exit code readable after the process ends
    if ($Seconds -gt 0) {
        if (-not $p.WaitForExit($Seconds * 1000)) {
            $stopped = $true
            Write-Host "stopping larp after $Seconds s"
            $null = $p.CloseMainWindow()
            # The tree this script started, so no child keeps the logs open.
            if (-not $p.WaitForExit($GracefulStopMs)) { & taskkill.exe /PID $p.Id /T /F | Out-Null }
        }
    }
    $p.WaitForExit()
}
finally {
    foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key], 'Process') }
}
$clock.Stop()

# Scrub what the run left in its folder.
$scrubbedDir = Join-Path $run 'scrubbed'
$rawDir = Join-Path $run 'raw'
$unscrubbed = 0
foreach ($f in @(Get-ChildItem -LiteralPath $run -Recurse -File)) {
    $rel = $f.FullName.Substring($run.Length + 1)
    if ($rel.StartsWith('scrubbed\') -or $rel.StartsWith('raw\')) { continue }
    if ($TextExtensions -contains $f.Extension.ToLowerInvariant()) {
        $dest = Join-Path $scrubbedDir $rel
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
        [IO.File]::WriteAllText($dest, (Remove-Secrets ([IO.File]::ReadAllText($f.FullName)) $scrub), (New-Object Text.UTF8Encoding $false))
        if (-not $KeepRaw) { Remove-Item -LiteralPath $f.FullName -Force; continue }
    } else {
        $unscrubbed++
    }
    $dest = Join-Path $rawDir $rel
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
    Move-Item -LiteralPath $f.FullName -Destination $dest -Force
}
# Empty folders the moves left behind.
Get-ChildItem -LiteralPath $run -Recurse -Directory | Sort-Object { $_.FullName.Length } -Descending |
    Where-Object { $_.FullName -ne $scrubbedDir -and $_.FullName -ne $rawDir -and -not (Get-ChildItem -LiteralPath $_.FullName -Force) } |
    Remove-Item -Force

Write-Host ''
Write-Host ('exit code {0}{1} after {2:hh\:mm\:ss}' -f (Format-ExitCode $p.ExitCode), $(if ($stopped) { ' (stopped by -Seconds)' } else { '' }), $clock.Elapsed)
Write-Host "scrubbed logs: $scrubbedDir"
if (Test-Path -LiteralPath $scrubbedDir) {
    Get-ChildItem -LiteralPath $scrubbedDir -Recurse -File | ForEach-Object { Write-Host ('  {0} ({1:N0} bytes)' -f $_.FullName.Substring($scrubbedDir.Length + 1), $_.Length) }
}
if ($unscrubbed) { Write-Host "$unscrubbed file(s) that cannot be scrubbed are in raw\ (not for sharing)" }
$playLog = Join-Path $scrubbedDir 'play.log'
if (Test-Path -LiteralPath $playLog) {
    Write-Host ''
    Write-Host '--- last 30 lines of play.log (scrubbed) ---'
    Get-Content -LiteralPath $playLog -Tail 30
}
exit $p.ExitCode
