<#
  Builds a release of Baze:
    1. compiles tools\launcher\BazeLauncher.cs into Baze.exe (icon + admin manifest), using the
       C# compiler that ships with Windows (.NET Framework 4) - nothing to install
    2. copies everything a user needs into dist\Baze\
    3. zips it to dist\Baze-<version>.zip and prints its SHA-256 hash

  Usage:  powershell -ExecutionPolicy Bypass -File .\tools\Build-Release.ps1
#>
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$dist = Join-Path $root 'dist'
$out  = Join-Path $dist 'Baze'

# version comes from Baze.ps1, so there is only one place to change it
$m = Select-String -Path (Join-Path $root 'Baze.ps1') -Pattern "^\`$Version = '([\d\.]+)'" | Select-Object -First 1
if (-not $m) { throw 'Could not read $Version from Baze.ps1' }
$version = $m.Matches[0].Groups[1].Value
$parts = @($version.Split('.')); while ($parts.Count -lt 4) { $parts += '0' }
$fileVersion = $parts -join '.'
Write-Host "Building Baze $version"

$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
if (-not (Test-Path $csc)) { throw 'C# compiler (.NET Framework 4) not found' }

if (Test-Path $dist) { Remove-Item $dist -Recurse -Force }
New-Item -ItemType Directory -Force -Path $out | Out-Null

# 1. Baze.exe
$verCs = Join-Path $dist 'Version.cs'
[IO.File]::WriteAllText($verCs, @"
using System.Reflection;
[assembly: AssemblyVersion("$fileVersion")]
[assembly: AssemblyFileVersion("$fileVersion")]
[assembly: AssemblyInformationalVersion("$version")]
"@)
$launcher = Join-Path $PSScriptRoot 'launcher'
& $csc /nologo /target:winexe /optimize+ /platform:anycpu `
  "/out:$(Join-Path $out 'Baze.exe')" `
  "/win32icon:$(Join-Path $root 'assets\Baze.ico')" `
  "/win32manifest:$(Join-Path $launcher 'Baze.manifest')" `
  /reference:System.Windows.Forms.dll `
  (Join-Path $launcher 'BazeLauncher.cs') $verCs
if ($LASTEXITCODE -ne 0) { throw "csc failed ($LASTEXITCODE)" }
Remove-Item $verCs

# 2. files for the user (the tools folder is only needed for development)
foreach ($f in 'Baze.ps1', 'apps.json', 'Start.cmd', 'autounattend.xml', 'README.md', 'LICENSE', 'CODE_SIGNING_POLICY.md') {
  Copy-Item (Join-Path $root $f) $out
}
foreach ($d in 'assets', 'icons') { Copy-Item (Join-Path $root $d) $out -Recurse }

# 3. zip (the folder itself goes into the archive, so it unpacks as "Baze\")
$zip = Join-Path $dist "Baze-$version.zip"
Compress-Archive -Path $out -DestinationPath $zip -CompressionLevel Optimal
$hash = (Get-FileHash $zip -Algorithm SHA256).Hash
[IO.File]::WriteAllText("$zip.sha256", "$hash  Baze-$version.zip`n")
Write-Host "Done: $zip"
Write-Host "SHA-256: $hash"
