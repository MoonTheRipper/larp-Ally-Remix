<#
.SYNOPSIS
  Waits until the running larp has made its queued pipelines, then exits.

.DESCRIPTION
  Every -IntervalSec it takes a scrubbed snapshot of the newest run's log
  (run-game.ps1 -Snapshot) and reads the last "(<n> being made)" count.
  It exits 0 once the count is at or below -Done, or 1 when larp exits
  first. Each check prints the time, the count and the rate since the last.
#>
param(
    [int]$IntervalSec = 300,
    [int]$Done = 50
)
$ErrorActionPreference = 'Stop'
$runner = Join-Path $PSScriptRoot 'run-game.ps1'
$runs = Join-Path $env:LOCALAPPDATA 'larp-ally-dev\runs'
$last = $null
while ($true) {
    Start-Sleep -Seconds $IntervalSec
    if (-not (Get-Process -Name larp -ErrorAction SilentlyContinue)) { Write-Host 'larp exited'; exit 1 }
    & powershell -NoProfile -ExecutionPolicy Bypass -File $runner -Snapshot | Out-Null
    $run = Get-ChildItem -LiteralPath $runs -Directory | Sort-Object Name | Select-Object -Last 1
    $err = Join-Path $run.FullName 'scrubbed\play.snapshot.log.err'
    $count = $null
    # A run from a console has colour codes in its log.
    foreach ($line in [IO.File]::ReadLines($err)) { if (($line -replace '\x1b\[[0-9;]*m', '') -match '\((\d+) being made\)') { $count = [int]$Matches[1] } }
    if ($null -eq $count) { Write-Host ('{0:HH:mm} no count yet' -f (Get-Date)); continue }
    $rate = if ($null -ne $last) { '{0:F1}/s' -f (($last - $count) / $IntervalSec) } else { '' }
    Write-Host ('{0:HH:mm} {1} being made {2}' -f (Get-Date), $count, $rate)
    $last = $count
    if ($count -le $Done) { exit 0 }
}
