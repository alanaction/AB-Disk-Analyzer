# Generates Resources\Icons\ABDiskAnalyzer.ico — original "segmented storage disk" mark.
# Design: dark platter disc with eight coloured arc segments (app purple, ABServers blue,
# success green, warning amber, critical red) around a light spindle hub.
# Multi-resolution: 16, 24, 32, 48, 64, 128, 256 (PNG-compressed entries).

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$root = Split-Path -Parent $PSScriptRoot
$outDir = Join-Path $root 'src\ABDiskAnalyzer\Resources\Icons'
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }
$outFile = Join-Path $outDir 'ABDiskAnalyzer.ico'

$sizes = @(16, 24, 32, 48, 64, 128, 256)
$pngs = New-Object System.Collections.ArrayList

$segmentColors = @(
    @(139, 92, 246),   # 8B5CF6 app purple
    @(59, 130, 246),   # 3B82F6 accent blue
    @(96, 165, 250),   # 60A5FA light blue
    @(34, 197, 94),    # 22C55E success
    @(245, 158, 11),   # F59E0B warning
    @(239, 68, 68),    # EF4444 critical
    @(139, 92, 246),   # purple again
    @(59, 130, 246)    # blue again
)

foreach ($size in $sizes) {
    $bmp = New-Object System.Drawing.Bitmap $size, $size
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)

    $m = [single]($size * 0.08)
    $d = [single]($size - 2 * $m)
    $rect = New-Object System.Drawing.RectangleF $m, $m, $d, $d

    # Platter disc
    $disc = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 17, 24, 39)) # 111827
    $g.FillEllipse($disc, $rect)
    $disc.Dispose()

    # Eight arc segments with gaps
    $penWidth = [single]([Math]::Max(2.0, $size * 0.14))
    $gap = 12.0
    $seg = (360.0 / 8) - $gap
    for ($i = 0; $i -lt 8; $i++) {
        $c = $segmentColors[$i]
        $color = [System.Drawing.Color]::FromArgb(255, $c[0], $c[1], $c[2])
        $pen = New-Object System.Drawing.Pen($color, $penWidth)
        $start = [single](($i * 45.0) + ($gap / 2) - 90)
        $g.DrawArc($pen, $rect, $start, [single]$seg)
        $pen.Dispose()
    }

    # Spindle hub
    $hubR = [single]($size * 0.17)
    $hub = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 248, 250, 252)) # F8FAFC
    $g.FillEllipse($hub, [single]($size / 2 - $hubR), [single]($size / 2 - $hubR), [single](2 * $hubR), [single](2 * $hubR))
    $hub.Dispose()

    $g.Dispose()

    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    [void]$pngs.Add($ms.ToArray())
    $ms.Dispose()
    $bmp.Dispose()
}

# Assemble multi-resolution ICO (ICONDIR + ICONDIRENTRY[] + PNG blobs)
$fs = [System.IO.File]::Create($outFile)
$bw = New-Object System.IO.BinaryWriter $fs
$bw.Write([UInt16]0)                    # reserved
$bw.Write([UInt16]1)                     # type: icon
$bw.Write([UInt16]$pngs.Count)            # count

$offset = 6 + (16 * $pngs.Count)
for ($i = 0; $i -lt $pngs.Count; $i++) {
    $sz = $sizes[$i]
    $b = if ($sz -ge 256) { 0 } else { $sz }
    $bw.Write([Byte]$b)                   # width (0 = 256)
    $bw.Write([Byte]$b)                   # height
    $bw.Write([Byte]0)                    # palette
    $bw.Write([Byte]0)                    # reserved
    $bw.Write([UInt16]1)                  # planes
    $bw.Write([UInt16]32)                 # bpp
    $bw.Write([UInt32]$pngs[$i].Length)  # data size
    $bw.Write([UInt32]$offset)             # data offset
    $offset += $pngs[$i].Length
}
foreach ($png in $pngs) { $bw.Write($png) }
$bw.Flush(); $bw.Dispose(); $fs.Dispose()

Write-Host ("Wrote " + $outFile + " (" + (Get-Item $outFile).Length + " bytes, " + $pngs.Count + " resolutions)")