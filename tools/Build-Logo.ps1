<#
  Draws the BΛZE logo (the "B" mark: an open, slanted B with a violet base block) and writes
  ..\assets\logo.png       (512 px app icon: mark on a dark violet tile)
  ..\assets\logo-mark.png  (512 px mark only, transparent - used in the title bar)
  ..\assets\Baze.ico       (16-256 px, from the app icon)

  Usage:  powershell -STA -ExecutionPolicy Bypass -File .\tools\Build-Logo.ps1
#>
Add-Type -AssemblyName PresentationCore, PresentationFramework, WindowsBase
$root   = Split-Path $PSScriptRoot -Parent
$assets = Join-Path $root 'assets'
New-Item -ItemType Directory -Force -Path $assets | Out-Null

function C([string]$hex) { [Windows.Media.ColorConverter]::ConvertFromString($hex) }

# The mark is drawn in its design grid (x 422..798, y 411..752) and then fitted into the target square.
function Get-MarkGeometry {
  function P([double]$x, [double]$y) { [Windows.Point]::new($x, $y) }
  # white "B": top bar, both bowls and the bottom bar; both counters stay open to the left
  $b = [Windows.Media.StreamGeometry]::new(); $c = $b.Open()
  $c.BeginFigure((P 470 411), $true, $true)
  $c.LineTo((P 690 411), $true, $true)
  $c.BezierTo((P 740 411), (P 778 450), (P 778 500), $true, $true)       # upper bowl
  $c.BezierTo((P 778 535), (P 765 560), (P 748 572), $true, $true)       # waist
  $c.BezierTo((P 780 590), (P 798 625), (P 798 665), $true, $true)       # lower bowl
  $c.BezierTo((P 798 715), (P 760 752), (P 705 752), $true, $true)
  $c.LineTo((P 570 752), $true, $true)                                   # bottom edge
  $c.LineTo((P 606 682), $true, $true)                                   # slanted foot, parallel to the blue block
  $c.LineTo((P 680 682), $true, $true)                                   # lower counter
  $c.BezierTo((P 700 682), (P 712 665), (P 712 646), $true, $true)
  $c.BezierTo((P 712 627), (P 700 611), (P 680 611), $true, $true)
  $c.LineTo((P 500 611), $true, $true)                                   # middle bar
  $c.LineTo((P 541 552), $true, $true)
  $c.BezierTo((P 545 546), (P 550 543), (P 557 543), $true, $true)
  $c.LineTo((P 675 542), $true, $true)                                   # upper counter
  $c.BezierTo((P 692 542), (P 705 528), (P 705 511), $true, $true)
  $c.BezierTo((P 705 494), (P 692 481), (P 675 481), $true, $true)
  $c.LineTo((P 521 481), $true, $true)
  $c.BezierTo((P 511 481), (P 504 477), (P 499 469), $true, $true)       # top bar, slanted start
  $c.Close(); $b.Freeze()
  # blue base block (parallelogram)
  $k = [Windows.Media.StreamGeometry]::new(); $c = $k.Open()
  $c.BeginFigure((P 500 650), $true, $true)
  $c.LineTo((P 607 650), $true, $true); $c.LineTo((P 560 752), $true, $true); $c.LineTo((P 422 752), $true, $true)
  $c.LineTo((P 482 659), $true, $true); $c.BezierTo((P 486 653), (P 492 650), (P 500 650), $true, $true)
  $c.Close(); $k.Freeze()
  @{ B = $b; Block = $k }
}
$Mark = Get-MarkGeometry
$White = [Windows.Media.LinearGradientBrush]::new((C '#FFFFFF'), (C '#E4DCFF'), 90)
$Blue  = [Windows.Media.LinearGradientBrush]::new((C '#B59CFF'), (C '#6A44F2'), 35)   # violet, matches the app

function Draw-Mark([Windows.Media.DrawingContext]$dc, [double]$px, [double]$fill) {
  # fit the 376 x 341 design box into $fill of the square, centred
  $s = ($px * $fill) / 376.0
  $ox = ($px - 376 * $s) / 2 - 422 * $s; $oy = ($px - 341 * $s) / 2 - 411 * $s
  $tg = New-Object Windows.Media.TransformGroup
  $tg.Children.Add([Windows.Media.ScaleTransform]::new($s, $s)); $tg.Children.Add([Windows.Media.TranslateTransform]::new($ox, $oy))
  $dc.PushTransform($tg)
  $dc.DrawGeometry($Blue, $null, $Mark.Block)
  $dc.DrawGeometry($White, $null, $Mark.B)
  $dc.Pop()
}

function Save-Png([Windows.Media.Imaging.BitmapSource]$bmp, [string]$path) {
  $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
  $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
  $fs = [IO.File]::Create($path); $enc.Save($fs); $fs.Close()
}

function Render-Icon([int]$px, [bool]$withTile) {
  $dv = New-Object Windows.Media.DrawingVisual
  $dc = $dv.RenderOpen()
  if ($withTile) {
    $r = 112 * $px / 512.0
    $rect = [Windows.Rect]::new(0, 0, $px, $px)
    $dc.DrawRoundedRectangle([Windows.Media.LinearGradientBrush]::new((C '#24164A'), (C '#0A0618'), 60), $null, $rect, $r, $r)
    # soft violet glow from the corner
    $glow = [Windows.Media.RadialGradientBrush]::new((C '#667B5CFF'), (C '#007B5CFF'))
    $glow.Center = [Windows.Point]::new(1.0, 1.0); $glow.GradientOrigin = $glow.Center; $glow.RadiusX = 0.9; $glow.RadiusY = 0.9
    $dc.DrawRoundedRectangle($glow, $null, $rect, $r, $r)
    Draw-Mark $dc $px $(if ($px -le 24) { 0.74 } else { 0.62 })   # a bit larger at tiny sizes
  } else {
    Draw-Mark $dc $px 0.96
  }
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
