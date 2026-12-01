<#
  Downloads the app logos listed in apps.json (IconUrl), picks the largest frame of .ico files
  and stores everything as transparent 128 px PNGs in ..\icons. Sources go to ..\icons\SOURCES.txt.

  Optional "IconFx" per app, so logos stay readable on dark glass without a white tile:
    light     - dark, colourless pixels become white (black wordmarks such as GOG or Ubisoft)
    invert    - colourless pixels are inverted (dark badge with white artwork, e.g. Epic, Steam)
    knockout  - dark background pixels become transparent (logo on a black square, e.g. FACEIT)
    mono      - white background becomes transparent, the dark logo turns white (e.g. Corsair)

  Usage:  powershell -ExecutionPolicy Bypass -File .\tools\Update-Icons.ps1
          powershell -ExecutionPolicy Bypass -File .\tools\Update-Icons.ps1 -Only 'Parsec','Razer Synapse'
#>
param([string[]]$Only)
# with "powershell -File" a list arrives as one comma-separated string
if ($Only) { $Only = @($Only -split ',' | ForEach-Object { $_.Trim(" '`"") } | Where-Object { $_ }) }
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Add-Type -AssemblyName PresentationCore, WindowsBase

$root  = Split-Path $PSScriptRoot -Parent
$icons = Join-Path $root 'icons'
New-Item -ItemType Directory -Force -Path $icons | Out-Null
$apps = @((Get-Content (Join-Path $root 'apps.json') -Raw -Encoding UTF8 | ConvertFrom-Json) | ForEach-Object { $_ })

function Set-IconFx([Windows.Media.Imaging.BitmapSource]$Src, [string]$Fx) {
  $bmp = New-Object Windows.Media.Imaging.FormatConvertedBitmap($Src, [Windows.Media.PixelFormats]::Bgra32, $null, 0)
  $w = $bmp.PixelWidth; $h = $bmp.PixelHeight; $stride = $w * 4
  $px = New-Object byte[] ($stride * $h)
  $bmp.CopyPixels($px, $stride, 0)
  for ($i = 0; $i -lt $px.Length; $i += 4) {
    $b = $px[$i]; $g = $px[$i + 1]; $r = $px[$i + 2]; $a = $px[$i + 3]
    if ($a -eq 0) { continue }
    $max = [Math]::Max($r, [Math]::Max($g, $b)); $min = [Math]::Min($r, [Math]::Min($g, $b))
    $neutral = ($max - $min) -lt 40            # grey / black / white
    $lum = (0.299 * $r + 0.587 * $g + 0.114 * $b)
    switch ($Fx) {
      'light'    { if ($neutral -and $lum -lt 110) { $px[$i] = 245; $px[$i + 1] = 243; $px[$i + 2] = 255 } }
      'invert'   { if ($neutral) { $v = [byte](255 - [int]$lum); $px[$i] = $v; $px[$i + 1] = $v; $px[$i + 2] = $v } }
      'knockout' { if ($neutral -and $lum -lt 60) { $px[$i + 3] = 0 } }
      'mono'     { if ($lum -gt 200) { $px[$i + 3] = 0 } else { $px[$i] = 245; $px[$i + 1] = 243; $px[$i + 2] = 255 } }
    }
  }
  [Windows.Media.Imaging.BitmapSource]::Create($w, $h, 96, 96, [Windows.Media.PixelFormats]::Bgra32, $null, $px, $stride)
}

# "Trim": true cuts away empty transparent space around the logo (store tiles have a wide margin)
function Get-TrimmedIcon([Windows.Media.Imaging.BitmapSource]$Src) {
  $bmp = New-Object Windows.Media.Imaging.FormatConvertedBitmap($Src, [Windows.Media.PixelFormats]::Bgra32, $null, 0)
  $w = $bmp.PixelWidth; $h = $bmp.PixelHeight; $stride = $w * 4
  $px = New-Object byte[] ($stride * $h); $bmp.CopyPixels($px, $stride, 0)
  $x0 = $w; $y0 = $h; $x1 = -1; $y1 = -1
  for ($y = 0; $y -lt $h; $y++) { for ($x = 0; $x -lt $w; $x++) {
    if ($px[$y * $stride + $x * 4 + 3] -gt 10) { if ($x -lt $x0) { $x0 = $x }; if ($x -gt $x1) { $x1 = $x }; if ($y -lt $y0) { $y0 = $y }; if ($y -gt $y1) { $y1 = $y } } } }
  if ($x1 -lt 0) { return $Src }
  $side = [Math]::Max($x1 - $x0 + 1, $y1 - $y0 + 1)          # keep it square and centred
  $cx = [int](($x0 + $x1) / 2); $cy = [int](($y0 + $y1) / 2)
  $x = [Math]::Max(0, [Math]::Min($w - $side, $cx - [int]($side / 2))); $y = [Math]::Max(0, [Math]::Min($h - $side, $cy - [int]($side / 2)))
  New-Object Windows.Media.Imaging.CroppedBitmap($bmp, (New-Object Windows.Int32Rect($x, $y, [Math]::Min($side, $w), [Math]::Min($side, $h))))
}

$sources = New-Object System.Collections.ArrayList
[void]$sources.Add("Logo sources (retrieved $(Get-Date -Format 'yyyy-MM-dd'))")
[void]$sources.Add('All logos are trademarks of their respective owners and are used only to identify the apps.')
[void]$sources.Add('')

$oldSources = @()
$srcFile = Join-Path $icons 'SOURCES.txt'
if ($Only -and (Test-Path $srcFile)) { $oldSources = Get-Content $srcFile -Encoding UTF8 }

foreach ($a in $apps) {
  $file = Join-Path $icons (($a.Id -replace '[^\w\.-]', '_') + '.png')
  if ($Only -and $Only -notcontains $a.Name) {
    # not refreshed this time: keep the logo and its existing source line
    $keep = $oldSources | Where-Object { $_.StartsWith("$($a.Name): ") } | Select-Object -First 1
    if ($keep) { [void]$sources.Add($keep) }
    continue
  }
  if (-not $a.IconUrl) {
    # logos without a download URL (e.g. taken from an installer) are kept as they are
    if ($a.IconNote) { [void]$sources.Add("$($a.Name): $($a.IconNote)"); Write-Host "-  $($a.Name): kept ($($a.IconNote))" }
    else { Write-Host "-  $($a.Name): no source set" }
    continue
  }
  Start-Sleep -Milliseconds 1500   # be polite to Wikimedia & co.
  try {
    $bytes = (Invoke-WebRequest $a.IconUrl -UseBasicParsing -TimeoutSec 20 -Headers @{ 'User-Agent' = 'Baze-IconUpdate/0.3' }).Content
    $ms = New-Object IO.MemoryStream(, [byte[]]$bytes)
    $dec = [Windows.Media.Imaging.BitmapDecoder]::Create($ms, 'PreservePixelFormat', 'OnLoad')
    $frame = $dec.Frames | Sort-Object { $_.PixelWidth } -Descending | Select-Object -First 1
    if ($a.Trim) { $frame = Get-TrimmedIcon $frame }
    $scale = 128.0 / [Math]::Max($frame.PixelWidth, $frame.PixelHeight)
    [Windows.Media.Imaging.BitmapSource]$img = New-Object Windows.Media.Imaging.TransformedBitmap($frame, (New-Object Windows.Media.ScaleTransform($scale, $scale)))
    if ($a.IconFx) { $img = Set-IconFx $img $a.IconFx }
    $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($img))
    $fs = [IO.File]::Create($file); $enc.Save($fs); $fs.Close()
    $fxNote = if ($a.IconFx) { ", adjusted: $($a.IconFx)" } else { '' }
    [void]$sources.Add("$($a.Name): $($a.IconUrl)  (original $($frame.PixelWidth)x$($frame.PixelHeight)$fxNote)")
    Write-Host "OK $($a.Name) ($($frame.PixelWidth)px$fxNote)"
  } catch {
    Write-Host "!! $($a.Name): $($_.Exception.Message)"
  }
}
Remove-Item (Join-Path $icons 'QUELLEN.txt') -ErrorAction SilentlyContinue
[IO.File]::WriteAllLines((Join-Path $icons 'SOURCES.txt'), $sources, (New-Object Text.UTF8Encoding($false)))
