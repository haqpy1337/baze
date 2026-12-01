<#
  Draws the Baze logo (a "Q" whose tail turns into a base line) and writes
  ..\assets\logo.png (512 px), ..\assets\logo-mark.png (white mark only, transparent)
  and ..\assets\Baze.ico (16-256 px).

  Usage:  powershell -STA -ExecutionPolicy Bypass -File .\tools\Build-Logo.ps1
#>
Add-Type -AssemblyName PresentationCore, PresentationFramework, WindowsBase
$root   = Split-Path $PSScriptRoot -Parent
$assets = Join-Path $root 'assets'
New-Item -ItemType Directory -Force -Path $assets | Out-Null

function New-Mark([Windows.Media.DrawingContext]$dc, [double]$s, [Windows.Media.Brush]$ink) {
  # all coordinates on a 512 grid, scaled by $s
  function P([double]$x, [double]$y) { [Windows.Point]::new($x * $s, $y * $s) }
  $pen = [Windows.Media.Pen]::new($ink, (44 * $s))
  $pen.StartLineCap = 'Round'; $pen.EndLineCap = 'Round'; $pen.LineJoin = 'Round'
  # the ring of the Q
  $dc.DrawEllipse($null, $pen, (P 250 218), (112 * $s), (112 * $s))
  # tail: starts on the ring at 45 degrees, runs down and turns into the base line
  $tail = [Windows.Media.StreamGeometry]::new()
  $ctx = $tail.Open()
  $ctx.BeginFigure((P 329 297), $false, $false)
  $ctx.LineTo((P 384 394), $true, $true)
  $ctx.LineTo((P 136 394), $true, $true)   # the base
  $ctx.Close()
  $dc.DrawGeometry($null, $pen, $tail)
}

function Save-Png([Windows.Media.Imaging.BitmapSource]$bmp, [string]$path) {
  $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
  $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
  $fs = [IO.File]::Create($path); $enc.Save($fs); $fs.Close()
}

function Render-Icon([int]$px, [bool]$withTile) {
  $s = $px / 512.0
  $dv = New-Object Windows.Media.DrawingVisual
  $dc = $dv.RenderOpen()
  if ($withTile) {
    $bg = New-Object Windows.Media.LinearGradientBrush(
      [Windows.Media.Color]::FromRgb(0x86, 0x68, 0xFF), [Windows.Media.Color]::FromRgb(0x4E, 0x33, 0xC8), 50)
    $dc.DrawRoundedRectangle($bg, $null, (New-Object Windows.Rect(0, 0, $px, $px)), 112 * $s, 112 * $s)
  }
  New-Mark $dc $s ([Windows.Media.Brushes]::White)
  $dc.Close()
  $rtb = New-Object Windows.Media.Imaging.RenderTargetBitmap($px, $px, 96, 96, [Windows.Media.PixelFormats]::Pbgra32)
  $rtb.Render($dv)
  $rtb
}

Save-Png (Render-Icon 512 $true)  (Join-Path $assets 'logo.png')
Save-Png (Render-Icon 512 $false) (Join-Path $assets 'logo-mark.png')

# .ico with PNG-compressed frames
$sizes = 16, 24, 32, 48, 64, 128, 256
$frames = foreach ($sz in $sizes) {
  $ms = New-Object IO.MemoryStream
  $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
  $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create((Render-Icon $sz $true)))
  $enc.Save($ms); , $ms.ToArray()
}
$ico = New-Object IO.MemoryStream
$bw = New-Object IO.BinaryWriter($ico)
$bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
  $sz = $sizes[$i]; $data = $frames[$i]
  $dim = if ($sz -ge 256) { 0 } else { $sz }
  $bw.Write([byte]$dim); $bw.Write([byte]$dim); $bw.Write([byte]0); $bw.Write([byte]0)
  $bw.Write([uint16]1); $bw.Write([uint16]32); $bw.Write([uint32]$data.Length); $bw.Write([uint32]$offset)
  $offset += $data.Length
}
foreach ($data in $frames) { $bw.Write([byte[]]$data) }
$bw.Flush()
[IO.File]::WriteAllBytes((Join-Path $assets 'Baze.ico'), $ico.ToArray())
"Logo written to $assets"
