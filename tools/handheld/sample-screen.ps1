<#
.SYNOPSIS
  Saves a small JPEG of the primary screen every few seconds while the newest
  larp.exe runs, to see where an unattended run is (menu, loading, world).

.EXAMPLE
  powershell -NoProfile -File tools\handheld\sample-screen.ps1 -OutDir $env:TEMP\larp-shots
#>
param(
    [Parameter(Mandatory)] [string]$OutDir,
    [int]$IntervalSec = 20,
    [int]$WaitStartSec = 1200,
    # Width of the saved image; the height keeps the screen's aspect.
    [int]$Width = 960
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

$deadline = (Get-Date).AddSeconds($WaitStartSec)
$p = $null
while (-not $p -and (Get-Date) -lt $deadline) {
    $p = Get-Process -Name larp -ErrorAction SilentlyContinue | Sort-Object StartTime -Descending | Select-Object -First 1
    if (-not $p) { Start-Sleep -Seconds 2 }
}
if (-not $p) { Write-Host 'no larp.exe started'; exit 1 }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$jpeg = [Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }
$quality = New-Object Drawing.Imaging.EncoderParameters 1
$quality.Param[0] = New-Object Drawing.Imaging.EncoderParameter ([Drawing.Imaging.Encoder]::Quality), 70L
while (-not $p.HasExited) {
    $bounds = [Windows.Forms.Screen]::PrimaryScreen.Bounds
    $full = New-Object Drawing.Bitmap $bounds.Width, $bounds.Height
    $g = [Drawing.Graphics]::FromImage($full)
    try { $g.CopyFromScreen($bounds.Location, [Drawing.Point]::Empty, $bounds.Size) } catch { }
    $g.Dispose()
    $height = [int]($bounds.Height * $Width / $bounds.Width)
    $small = New-Object Drawing.Bitmap $full, $Width, $height
    $name = '{0:000000}s.jpg' -f [int]((Get-Date) - $p.StartTime).TotalSeconds
    $small.Save((Join-Path $OutDir $name), $jpeg, $quality)
    $small.Dispose(); $full.Dispose()
    Start-Sleep -Seconds $IntervalSec
}
Write-Host 'larp exited'
