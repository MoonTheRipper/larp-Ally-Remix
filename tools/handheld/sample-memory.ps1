<#
.SYNOPSIS
  Samples memory and CPU of the newest larp.exe until it exits, as CSV.

.DESCRIPTION
  Waits for a larp.exe to start (up to -WaitStartSec), then every
  -IntervalSec writes one row: larp's private bytes and working set, the
  system's available and committed memory, larp's GPU memory (dedicated and
  shared, from the GPU Process Memory counters), and CPU busy overall and per
  core group. The groups default to the ROG Xbox Ally X's: logical processors
  0-5 (Zen 5) and 6-15 (Zen 5c).

.EXAMPLE
  powershell -NoProfile -File tools\handheld\sample-memory.ps1 -Out $env:TEMP\larp-mem.csv
#>
param(
    [Parameter(Mandatory)] [string]$Out,
    [int]$IntervalSec = 10,
    [int]$WaitStartSec = 900,
    # Logical processors of the first group; the rest are the second.
    [int[]]$FastGroup = @(0, 1, 2, 3, 4, 5)
)
$ErrorActionPreference = 'Stop'

$deadline = (Get-Date).AddSeconds($WaitStartSec)
$p = $null
while (-not $p -and (Get-Date) -lt $deadline) {
    $p = Get-Process -Name larp -ErrorAction SilentlyContinue | Sort-Object StartTime -Descending | Select-Object -First 1
    if (-not $p) { Start-Sleep -Seconds 2 }
}
if (-not $p) { Write-Host 'no larp.exe started'; exit 1 }

$MiB = 1MB
'time,elapsed_s,private_mb,working_set_mb,sys_available_mb,sys_committed_mb,gpu_dedicated_mb,gpu_shared_mb,cpu_total,cpu_fast_group,cpu_other_group' |
    Set-Content -LiteralPath $Out -Encoding ascii
Write-Host "sampling larp pid $($p.Id) to $Out"
while (-not $p.HasExited) {
    $p.Refresh()
    $gpu = @{ Dedicated = 0.0; Shared = 0.0 }
    try {
        foreach ($s in (Get-Counter '\GPU Process Memory(*)\Dedicated Usage', '\GPU Process Memory(*)\Shared Usage' -ErrorAction Stop).CounterSamples) {
            if ($s.InstanceName -like "pid_$($p.Id)_*") {
                if ($s.Path -like '*dedicated usage') { $gpu.Dedicated += $s.CookedValue } else { $gpu.Shared += $s.CookedValue }
            }
        }
    } catch { }
    $cpu = (Get-Counter '\Processor(*)\% Processor Time' -SampleInterval 1 -MaxSamples 1).CounterSamples
    $cores = @($cpu | Where-Object { $_.InstanceName -match '^\d+$' })
    $fast = @($cores | Where-Object { $FastGroup -contains [int]$_.InstanceName })
    $other = @($cores | Where-Object { $FastGroup -notcontains [int]$_.InstanceName })
    $total = ($cpu | Where-Object { $_.InstanceName -eq '_total' }).CookedValue
    $mem = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory
    if ($p.HasExited) { break }
    $row = [string]::Format([Globalization.CultureInfo]::InvariantCulture,
        '{0:HH:mm:ss},{1:F0},{2:F0},{3:F0},{4},{5:F0},{6:F0},{7:F0},{8:F1},{9:F1},{10:F1}',
        (Get-Date), ((Get-Date) - $p.StartTime).TotalSeconds,
        ($p.PrivateMemorySize64 / $MiB), ($p.WorkingSet64 / $MiB), $mem.AvailableMBytes, ($mem.CommittedBytes / $MiB),
        ($gpu.Dedicated / $MiB), ($gpu.Shared / $MiB), $total,
        (($fast | Measure-Object CookedValue -Average).Average), (($other | Measure-Object CookedValue -Average).Average))
    Add-Content -LiteralPath $Out -Value $row -Encoding ascii
    Start-Sleep -Seconds $IntervalSec
}
Write-Host 'larp exited'
