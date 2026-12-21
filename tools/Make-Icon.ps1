<#
.SYNOPSIS
    Draws Disc Ripper's icon: a bright silver disc on a solid copper tile.

.DESCRIPTION
    Writes assets\Disc-Ripper.ico (16, 20, 24, 32, 40, 48, 64 and 256 pixels, each drawn at its own size so
    small ones stay sharp) and assets\Disc-Ripper.png (256 pixels, for the README and About box). The tile
    fills the whole square, so the taskbar icon is full size and solid. Sizes up to 64 px are stored as
    plain 32-bit bitmaps, not PNG (Windows' taskbar can show small PNG entries blank or faint); 256 px is
    PNG. Big sizes show the disc's shine and a down arrow (ripping) on the label; small ones just the disc
    and its hole, with a dark rim so it stands out on the copper.
    The colour is read from $script:AccentColour in src\Disc-Ripper.ps1 unless -Colour is given.

.EXAMPLE
    .\tools\Make-Icon.ps1

.NOTES
    Copyright (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
#>

#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidatePattern('^#[0-9A-Fa-f]{6}$')][string]$Colour,
    [string]$OutDir
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
if (-not $OutDir) { $OutDir = Join-Path $root 'assets' }
if (-not $Colour) {
    $text = [IO.File]::ReadAllText((Join-Path $root 'src\Disc-Ripper.ps1'))
    if ($text -match "AccentColour\s*=\s*'(#[0-9A-Fa-f]{6})'") { $Colour = $Matches[1] } else { $Colour = '#B87333' }
}
Add-Type -AssemblyName System.Drawing

function New-RoundRect([single]$X, [single]$Y, [single]$W, [single]$H, [single]$R) {
    $p = New-Object Drawing.Drawing2D.GraphicsPath
    $d = 2 * $R
    $p.AddArc($X, $Y, $d, $d, 180, 90); $p.AddArc($X + $W - $d, $Y, $d, $d, 270, 90)
    $p.AddArc($X + $W - $d, $Y + $H - $d, $d, $d, 0, 90); $p.AddArc($X, $Y + $H - $d, $d, $d, 90, 90); $p.CloseFigure()
    return $p
}

function New-IconImage([int]$Size) {
    $bmp = New-Object Drawing.Bitmap $Size, $Size, ([Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'; $g.InterpolationMode = 'HighQualityBicubic'; $g.PixelOffsetMode = 'HighQuality'
    $g.Clear([Drawing.Color]::Transparent)
    $s = [single]$Size
    $base = [Drawing.ColorTranslator]::FromHtml($Colour)
    $top  = [Drawing.Color]::FromArgb(255, [Math]::Min(255, $base.R + 30), [Math]::Min(255, $base.G + 26), [Math]::Min(255, $base.B + 20))
    $deep = [Drawing.Color]::FromArgb(255, [int]($base.R * 0.68), [int]($base.G * 0.68), [int]($base.B * 0.68))
    $dark = [Drawing.Color]::FromArgb(255, [int]($base.R * 0.42), [int]($base.G * 0.42), [int]($base.B * 0.42))

    # The tile: the whole square, rounded corners (less rounded when tiny, so the corners stay filled).
    $r = if ($Size -le 24) { $s * 0.14 } else { $s * 0.2 }
    $brush = New-Object Drawing.Drawing2D.LinearGradientBrush (New-Object Drawing.RectangleF 0, 0, $s, $s), $top, $deep, 90.0
    $g.FillPath($brush, (New-RoundRect 0 0 $s $s $r))

    # The disc: nearly as big as the tile, bright silver with a dark rim.
    $c = $s / 2
    $rr = $s * $(if ($Size -le 24) { 0.43 } else { 0.40 })
    $discRect = New-Object Drawing.RectangleF ($c - $rr), ($c - $rr), (2 * $rr), (2 * $rr)
    $silver = New-Object Drawing.Drawing2D.LinearGradientBrush $discRect, ([Drawing.Color]::FromArgb(255, 252, 252, 250)), ([Drawing.Color]::FromArgb(255, 196, 200, 206)), 45.0
    $g.FillEllipse($silver, $discRect)
    $rim = New-Object Drawing.Pen $dark, ([single][Math]::Max(1, $s / 32))
    $g.DrawEllipse($rim, $discRect)
    if ($Size -ge 32) {
        # A soft rainbow-ish shine, as on a real disc.
        $shine = New-Object Drawing.Pen ([Drawing.Color]::FromArgb(150, 255, 196, 140)), ([single]($s * 0.05))
        $q = $rr * 0.7
        $g.DrawArc($shine, $c - $q, $c - $q, 2 * $q, 2 * $q, 200, 60)
        $shine2 = New-Object Drawing.Pen ([Drawing.Color]::FromArgb(120, 150, 200, 255)), ([single]($s * 0.04))
        $g.DrawArc($shine2, $c - $q, $c - $q, 2 * $q, 2 * $q, 20, 60)
    }
    # The middle: a copper label ring and the hole.
    $lr = $rr * $(if ($Size -le 24) { 0.40 } else { 0.36 })
    $g.FillEllipse((New-Object Drawing.SolidBrush $base), $c - $lr, $c - $lr, 2 * $lr, 2 * $lr)
    $hr = [Math]::Max(1.2, $lr * 0.42)
    $g.FillEllipse((New-Object Drawing.SolidBrush $dark), $c - $hr, $c - $hr, 2 * $hr, 2 * $hr)
    if ($Size -ge 48) {
        # A small white down arrow at the bottom right: ripping off the disc.
        $a = $s * 0.30; $ax = $s * 0.70; $ay = $s * 0.68
        $badge = New-Object Drawing.SolidBrush $dark
        $g.FillEllipse($badge, $ax - $a / 2, $ay - $a / 2, $a, $a)
        $g.DrawEllipse((New-Object Drawing.Pen ([Drawing.Color]::White), ([single]($s * 0.018))), $ax - $a / 2, $ay - $a / 2, $a, $a)
        $w = $a * 0.16
        $arrow = New-Object Drawing.Drawing2D.GraphicsPath
        $arrow.AddPolygon([Drawing.PointF[]]@(
                (New-Object Drawing.PointF ($ax - $w / 2), ($ay - $a * 0.28)), (New-Object Drawing.PointF ($ax + $w / 2), ($ay - $a * 0.28)),
                (New-Object Drawing.PointF ($ax + $w / 2), ($ay + $a * 0.02)), (New-Object Drawing.PointF ($ax + $a * 0.22), ($ay + $a * 0.02)),
                (New-Object Drawing.PointF $ax, ($ay + $a * 0.28)), (New-Object Drawing.PointF ($ax - $a * 0.22), ($ay + $a * 0.02)),
                (New-Object Drawing.PointF ($ax - $w / 2), ($ay + $a * 0.02))))
        $g.FillPath([Drawing.Brushes]::White, $arrow)
    }
    $g.Dispose()
    return $bmp
}

function ConvertTo-IconDib([Drawing.Bitmap]$Bmp) {
    <# A plain 32-bit bitmap entry (BITMAPINFOHEADER, rows bottom-up, then an empty AND mask). #>
    $size = $Bmp.Width
    $rect = New-Object Drawing.Rectangle 0, 0, $size, $size
    $data = $Bmp.LockBits($rect, 'ReadOnly', ([Drawing.Imaging.PixelFormat]::Format32bppArgb))
    $stride = $size * 4
    $px = New-Object byte[] ($stride * $size)
    for ($y = 0; $y -lt $size; $y++) { [Runtime.InteropServices.Marshal]::Copy([IntPtr]($data.Scan0.ToInt64() + $y * $data.Stride), $px, $y * $stride, $stride) }
    $Bmp.UnlockBits($data)
    $mask = [int]([Math]::Ceiling($size / 32.0) * 4) * $size
    $ms = New-Object IO.MemoryStream; $w = New-Object IO.BinaryWriter $ms
    $w.Write([uint32]40); $w.Write([int32]$size); $w.Write([int32]($size * 2)); $w.Write([uint16]1); $w.Write([uint16]32)
    $w.Write([uint32]0); $w.Write([uint32]($px.Length + $mask)); $w.Write([int32]0); $w.Write([int32]0); $w.Write([uint32]0); $w.Write([uint32]0)
    for ($y = $size - 1; $y -ge 0; $y--) { $w.Write($px, $y * $stride, $stride) }
    $w.Write((New-Object byte[] $mask))
    $w.Flush()
    return , $ms.ToArray()
}

$sizes = 16, 20, 24, 32, 40, 48, 64, 256
$entries = foreach ($sz in $sizes) {
    $img = New-IconImage $sz
    if ($sz -eq 256) {
        $img.Save((Join-Path $OutDir 'Disc-Ripper.png'), [Drawing.Imaging.ImageFormat]::Png)
        $ms = New-Object IO.MemoryStream
        $img.Save($ms, [Drawing.Imaging.ImageFormat]::Png)
        $bytes = $ms.ToArray()
    } else { $bytes = ConvertTo-IconDib $img }
    $img.Dispose()
    , $bytes
}
$out = New-Object IO.MemoryStream
$bw = New-Object IO.BinaryWriter $out
$bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $sz = $sizes[$i]; $len = $entries[$i].Length
    $bw.Write([byte]($sz % 256)); $bw.Write([byte]($sz % 256)); $bw.Write([byte]0); $bw.Write([byte]0)
    $bw.Write([uint16]1); $bw.Write([uint16]32); $bw.Write([uint32]$len); $bw.Write([uint32]$offset)
    $offset += $len
}
foreach ($e in $entries) { $bw.Write($e) }
$bw.Flush()
[IO.File]::WriteAllBytes((Join-Path $OutDir 'Disc-Ripper.ico'), $out.ToArray())
Write-Output "Disc-Ripper.ico ($($sizes -join ', ') px) and Disc-Ripper.png in $OutDir, colour $Colour"
