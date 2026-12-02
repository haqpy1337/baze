<#
  Baze - set up a freshly installed Windows PC

  Run:        double-click Baze.exe (asks for administrator rights); Start.cmd does the same
  Test mode:  powershell -STA -ExecutionPolicy Bypass -File Baze.ps1 -NoElevate
  Self test:  powershell -STA -ExecutionPolicy Bypass -File Baze.ps1 -SelfTest
#>
param(
  [switch]$NoElevate,   # run without admin rights (installing is disabled)
  [switch]$SelfTest,    # check detection without showing a window
  [string]$Snapshot,    # development: render every page off-screen as PNG into this folder
  [switch]$NoUpdate,    # don't look for a newer version on start
  [string]$UpdatedFrom  # set by the updater when it restarts Baze after an update
)
if ($Snapshot) { $NoElevate = $true }

$ErrorActionPreference = 'Stop'
$Version = '1.4'
$AppRoot = $PSScriptRoot
$UpdateRepo = 'haqpy1337/baze'   # releases are taken from here (GitHub)
# shown in the "Updated" notice after a self-update - keep it short and for users
$WhatsNew = @(
  'New Debloat page: remove preinstalled apps one by one, each with an explanation'
  'Updates for apps already on your PC, right on the Apps page'
  'Drivers and BIOS for MSI boards'
  'ASUS driver installs run silently and can no longer hang'
)

# ---------------------------------------------------------------- admin rights
$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
  [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $IsAdmin -and -not $NoElevate -and -not $SelfTest) {
  try {
    Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -ArgumentList @(
      '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', "`"$PSCommandPath`"")
    exit
  } catch { $NoElevate = $true }
}

# ---------------------------------------------------------------- paths & mode
$InstalledDir    = Join-Path $env:ProgramData 'Baze'
$IsInstalledCopy = $AppRoot.TrimEnd('\') -ieq $InstalledDir
$IsRemovable     = $false
try {
  $drive = Split-Path -Qualifier $AppRoot
  $IsRemovable = ((Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$drive'").DriveType -eq 2)
} catch { }
$WorkDir = Join-Path $env:TEMP 'Baze'
$IconDir = Join-Path $AppRoot 'icons'
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$LogFile = Join-Path $WorkDir 'baze.log'
[Environment]::CurrentDirectory = $env:TEMP

$script:LogBox = $null
$script:ActNow = $null
function Write-FsLog([string]$Text, [switch]$FileOnly) {
  try { Add-Content -Path $LogFile -Value ('[{0:HH:mm:ss}] {1}' -f (Get-Date), $Text) -Encoding UTF8 } catch { }
  if (-not $FileOnly -and $script:LogBox) {
    $script:LogBox.AppendText(('{0:HH:mm:ss}   {1}' -f (Get-Date), $Text) + "`r`n")
    $script:LogBox.ScrollToEnd()
    $script:ActNow.Text = $Text.Trim()
  }
}

# ================================================================= shared library
# Loaded by the main window AND by every background runspace.
$FsLib = {
  $ProgressPreference = 'SilentlyContinue'
  $VendorPci = @{ '1022'='AMD'; '1002'='AMD (Radeon)'; '10DE'='NVIDIA'; '8086'='Intel'; '10EC'='Realtek';
    '14C3'='MediaTek'; '17CB'='Qualcomm'; '168C'='Qualcomm Atheros'; '14E4'='Broadcom'; '1B21'='ASMedia';
    '1D6A'='Marvell (Aquantia)'; '144D'='Samsung'; '15B7'='Western Digital'; '1987'='Phison' }
  $VendorUsb = @{ '0E8D'='MediaTek'; '13D3'='AzureWave module'; '0BDA'='Realtek'; '8087'='Intel';
    '0CF3'='Qualcomm Atheros'; '0489'='Foxconn module'; '04CA'='Lite-On module'; '0B05'='ASUS';
    '046D'='Logitech'; '1532'='Razer'; '1B1C'='Corsair'; '1038'='SteelSeries'; '0951'='HyperX' }
  $VendorAcpi = @{ 'AMDIF'='AMD'; 'AMDI'='AMD'; 'ITE'='ITE Tech'; 'RTK'='Realtek'; 'INTC'='Intel'; 'INT'='Intel';
    'NVDA'='NVIDIA'; 'MSFT'='Microsoft' }
  $ProblemText = @{ 1='Not configured correctly'; 3='Driver is corrupted'; 10='Device cannot start';
    12='Resource conflict'; 14='Restart required'; 18='Reinstall the driver'; 19='Registry entry is corrupted';
    24='Device not ready'; 28='No driver installed'; 31='Driver could not be loaded';
    32='Driver service is disabled'; 37='Driver reported an error'; 39='Driver missing or corrupted';
    43='Device reported a problem (code 43), usually a wrong or missing driver'; 48='Driver is blocked';
    52='Driver signature is invalid' }
  $AsusApi = 'https://rog.asus.com/support/webapi/ProductV2'
  $MsiApi  = 'https://www.msi.com/api/v1/product/support/panel'
  $BoardSources = @('ASUS', 'MSI')   # vendors with direct driver and BIOS downloads

  function Send-Log([string]$Text) { $Q.Enqueue(@{ T = 'log'; Text = $Text }) }

  function Get-FsVendor([string]$InstanceId) {
    if ($InstanceId -match 'VEN_([0-9A-F]{4})') {
      if ($VendorPci.ContainsKey($Matches[1])) { return $VendorPci[$Matches[1]] } ; return "PCI vendor $($Matches[1])" }
    if ($InstanceId -match 'VID_([0-9A-F]{4})') {
      if ($VendorUsb.ContainsKey($Matches[1])) { return $VendorUsb[$Matches[1]] } ; return "USB vendor $($Matches[1])" }
    if ($InstanceId -match '^ACPI\\([A-Z]+)') {
      $p = $Matches[1]
      foreach ($k in ($VendorAcpi.Keys | Sort-Object Length -Descending)) { if ($p.StartsWith($k)) { return $VendorAcpi[$k] } }
      return "ACPI ($p)" }
    return 'Unknown'
  }

  function Get-FsSystemInfo {
    $bb   = Get-CimInstance Win32_BaseBoard
    $bios = Get-CimInstance Win32_BIOS
    $cpu  = @(Get-CimInstance Win32_Processor)[0]
    $mem  = @(Get-CimInstance Win32_PhysicalMemory)
    $os   = Get-CimInstance Win32_OperatingSystem
    $disp = @(Get-PnpDevice -Class Display -PresentOnly -ErrorAction SilentlyContinue)

    $vendor = "$($bb.Manufacturer)".Trim()
    $short = switch -Regex ($vendor) { 'ASUS' { 'ASUS' } 'Micro-Star|MSI' { 'MSI' } 'Gigabyte' { 'Gigabyte' } 'ASRock' { 'ASRock' } default { $vendor } }
    $model = "$($bb.Product)".Trim()
    $msiId = $null
    if ($short -eq 'MSI' -and $model -match '\s*\(MS-([0-9A-Z]{4})\)\s*$') {   # "MAG B650 TOMAHAWK WIFI (MS-7D75)"
      $msiId = $Matches[1]; $model = $model.Substring(0, $model.Length - $Matches[0].Length).Trim() }
    $q = [uri]::EscapeDataString($model)
    $boardUrl = switch ($short) {
      'ASUS'     { "https://www.asus.com/support/search-results/?keyword=$q" }
      'MSI'      { "https://www.msi.com/search/$q" }
      'Gigabyte' { "https://www.gigabyte.com/Search?kw=$q" }
      'ASRock'   { "https://www.asrock.com/search/index.asp?Keyword=$q" }
      default    { 'https://www.bing.com/search?q=' + [uri]::EscapeDataString("$vendor $model drivers") }
    }
    $slug = ($model.ToLower() -replace '[^a-z0-9]+', '-').Trim('-')

    $gpuNames = @($disp | ForEach-Object { $_.FriendlyName })
    $ven = @($disp | ForEach-Object { if ($_.InstanceId -match 'VEN_([0-9A-F]{4})') { $Matches[1] } })
    $gpuVendor = $null; $gpuUrl = $null
    if     ($ven -contains '10DE') { $gpuVendor = 'NVIDIA'; $gpuUrl = 'https://www.nvidia.com/en-us/drivers/' }
    elseif ($ven -contains '1002') { $gpuVendor = 'AMD';    $gpuUrl = 'https://www.amd.com/en/support/download/drivers.html' }
    elseif ($ven -contains '8086') { $gpuVendor = 'Intel';  $gpuUrl = 'https://www.intel.com/content/www/us/en/support/detect.html' }
    $gpuNote = $null
    if (@($gpuNames | Where-Object { $_ -match 'Basic Display|Standardanzeige|Standard-VGA' }).Count) { $gpuNote = 'No proper graphics driver installed yet.' }
    $mainGpu = @($gpuNames | Where-Object { $_ -match 'NVIDIA|Radeon RX|Arc' }) | Select-Object -First 1
    if (-not $mainGpu) { $mainGpu = $gpuNames | Select-Object -First 1 }

    $first = $mem | Select-Object -First 1
    $speed = $first.ConfiguredClockSpeed
    $type  = $first.SMBIOSMemoryType
    $ddr   = switch ($type) { 34 { 'DDR5' } 26 { 'DDR4' } default { '' } }
    $gb    = [math]::Round((($mem | Measure-Object Capacity -Sum).Sum) / 1GB)
    $ramNote = $null
    if (($type -eq 34 -and $speed -le 4800) -or ($type -eq 26 -and $speed -le 2133)) {
      $ramNote = 'Running at stock speed. Enable EXPO/XMP in the BIOS (called DOCP on some ASUS boards).' }

    [pscustomobject]@{
      Board       = "$short $model"
      BoardVendor = $short
      BoardModel  = $model
      BoardSlug   = $slug
      MsiBoardId  = $msiId
      BoardUrl    = $boardUrl
      BiosVersion = "$($bios.SMBIOSBIOSVersion)".Trim()
      Bios        = "$($bios.SMBIOSBIOSVersion), $($bios.ReleaseDate.ToString('yyyy-MM-dd'))"
      Cpu         = ("$($cpu.Name)".Trim() -replace '\s+\d+-Core Processor$', '')
      CpuVendor   = $(if ("$($cpu.Manufacturer)" -match 'AMD') { 'AMD' } elseif ("$($cpu.Manufacturer)" -match 'Intel') { 'Intel' } else { 'Other' })
      Gpu         = ($gpuNames -join "`n")
      MainGpu     = "$mainGpu"
      GpuVendor   = $gpuVendor
      GpuUrl      = $gpuUrl
      GpuNote     = $gpuNote
      RamShort    = "$gb GB $ddr"
      Ram         = "$gb GB $ddr, $speed MT/s, $($mem.Count) modules"
      RamNote     = $ramNote
      Os          = "$($os.Caption -replace '^Microsoft ', '') (build $($os.BuildNumber))"
    }
  }

  # ---------- ASUS support data (public API behind the ASUS support pages)
  function Convert-FsAsusFile($f) {
    if (-not $f) { return $null }
    $path = "$($f.DownloadUrl.Global)"
    [pscustomobject]@{
      Source   = 'ASUS'
      Title    = "$($f.Title)".Trim()
      Version  = "$($f.Version)"
      Size     = "$($f.FileSize)"
      Date     = ("$($f.ReleaseDate)" -replace '/', '-')
      Url      = $(if ($path -match '^https?:') { $path } else { 'https://dlcdnets.asus.com' + $path })
      Sha256   = "$($f.sha256)".Trim().ToUpper()
      FileName = [IO.Path]::GetFileName($path)
    }
  }
  function Get-FsAsusDrivers([string]$Slug) {
    $r = Invoke-RestMethod "$AsusApi/GetPDDrivers?website=global&model=$Slug&osid=52" -TimeoutSec 30
    if ($r.Status -ne 'SUCCESS') { throw "ASUS doesn't know the model '$Slug'." }
    $map = @{}
    foreach ($o in @($r.Result.Obj)) { $map["$($o.Name)"] = @(@($o.Files) | ForEach-Object { Convert-FsAsusFile $_ }) }   # ASUS lists the newest version first
    $map
  }
  function Get-FsAsusBios([string]$Slug) {
    $r = Invoke-RestMethod "$AsusApi/GetPDBIOS?website=global&model=$Slug&pdid=0&m1id=&cpu=&LevelTagId=" -TimeoutSec 30
    if ($r.Status -ne 'SUCCESS') { throw "No BIOS data for '$Slug'." }
    foreach ($o in @($r.Result.Obj)) { foreach ($f in @($o.Files)) { return (Convert-FsAsusFile $f) } }
    $null
  }

  # ---------- MSI support data (public API behind the msi.com support pages)
  # One call per tab: type=driver or type=bios. Every file carries a SHA-256 hash.
  function Get-FsMsiPanel([string]$Slug, [string]$Type) {
    try { $r = Invoke-RestMethod "$MsiApi`?product=$([uri]::EscapeDataString($Slug))&type=$Type" -TimeoutSec 30 }
    catch { throw "MSI lookup for '$Slug' failed: $($_.Exception.Message)" }
    if ("$($r.status.code)" -ne '200' -or -not $r.result.downloads) { throw "MSI doesn't know the model '$Slug'." }
    $dl = $r.result.downloads
    # downloads = { type_title: [names], os: [...], <name>: [files] }
    foreach ($t in @($dl.type_title)) { foreach ($f in @($dl.$t)) { if ($f.download_url) { [pscustomobject]@{ Type = "$t"; File = $f } } } }
  }
  function Convert-FsMsiFile($f) {
    if (-not $f) { return $null }
    $url = "$($f.download_url)"
    $sha = ''
    if ("$($f.download_sha256)" -match '\b([0-9A-Fa-f]{64})\b') { $sha = $Matches[1].ToUpper() }   # "SHA-256:5a7a...<br>"
    $title = "$($f.download_title)".Trim()
    if (-not $title) { $title = "$($f.type_title) $($f.download_version)".Trim() }
    [pscustomobject]@{
      Source   = 'MSI'
      Title    = $title
      Version  = "$($f.download_version)".Trim()
      Size     = $(if ($f.download_size) { '{0:N1} MB' -f ([double]$f.download_size / 1MB) } else { '' })
      Date     = "$($f.download_release)".Trim()
      Url      = $url
      Sha256   = $sha
      FileName = [IO.Path]::GetFileName(([uri]$url).AbsolutePath)
    }
  }
  function Get-FsMsiDrivers([string]$Slug) {
    # MSI groups by its own tabs ("LAN Drivers" holds Ethernet, Wi-Fi and Bluetooth), so sort the
    # files into the same categories the ASUS API uses, which is what the driver plan picks from.
    $map = @{}
    foreach ($e in (Get-FsMsiPanel $Slug 'driver')) {
      $f = $e.File
      if ($f.os -and "$($f.os)" -notmatch 'Win11') { continue }
      $t = "$($f.download_title)"
      $cat = if     ($t -match 'Bluetooth')                  { 'Bluetooth' }
             elseif ($t -match 'Wi-?Fi|WLAN|Wireless')       { 'Wireless' }
             elseif ($e.Type -match 'Audio')                 { 'Audio' }
             elseif ($e.Type -match 'VGA')                   { 'VGA' }
             elseif ($t -match 'UCM|USB-?C|\bITE\b')         { 'USB' }
             elseif ($e.Type -match 'Chipset')               { 'Chipset' }
             elseif ($e.Type -match 'LAN')                   { 'LAN' }
             else                                            { $e.Type }
      if (-not $map.ContainsKey($cat)) { $map[$cat] = New-Object System.Collections.ArrayList }
      [void]$map[$cat].Add((Convert-FsMsiFile $f))
    }
    $out = @{}
    foreach ($k in @($map.Keys)) { $out[$k] = @($map[$k] | Sort-Object Date -Descending) }
    $out
  }
  function Get-FsMsiBios($Sys) {
    $files = @(Get-FsMsiPanel $Sys.BoardSlug 'bios' | ForEach-Object { $_.File } |
      Where-Object { "$($_.download_version) $($_.download_title)" -notmatch 'beta' } |
      Sort-Object download_release -Descending)
    if (-not $files.Count) { throw "No BIOS data for '$($Sys.BoardSlug)'." }
    # MSI BIOS versions start with the board number from the product name: MS-7D75 -> 7D75v1R3.
    # If they don't match, the name lookup found a different board, so offer nothing.
    if ($Sys.MsiBoardId -and "$($files[0].download_version)" -match '^([0-9A-Z]{4})v' -and $Matches[1] -ne $Sys.MsiBoardId) {
      throw "MSI's BIOS for '$($Sys.BoardSlug)' is for board MS-$($Matches[1]), but this board is MS-$($Sys.MsiBoardId). Check the MSI support page by hand." }
    $l = Convert-FsMsiFile $files[0]
    $l | Add-Member -NotePropertyName Versions -NotePropertyValue @($files | ForEach-Object { "$($_.download_version)" })
    $l
  }
  function ConvertTo-FsMsiBiosKey([string]$v) {
    # "7D75v1R3" (download) and "1.R3" (what the board reports) both become "1R3"; "1.A0" and "1A" both "1A".
    $k = ($v -replace '^[0-9A-Z]{4}v', '' -replace '\(.*$', '' -replace '[^0-9A-Za-z]', '').ToUpper()
    if ($k.Length -gt 2) { $k = $k.TrimEnd('0') }
    $k
  }

  # ---------- one entry point per vendor with direct downloads
  function Get-FsBoardDrivers($Sys) {
    if ($Sys.BoardVendor -eq 'ASUS') { return (Get-FsAsusDrivers $Sys.BoardSlug) }
    if ($Sys.BoardVendor -eq 'MSI')  { return (Get-FsMsiDrivers $Sys.BoardSlug) }
    $null
  }
  function Get-FsBoardBios($Sys) {
    if ($Sys.BoardVendor -eq 'ASUS') { return (Get-FsAsusBios $Sys.BoardSlug) }
    if ($Sys.BoardVendor -eq 'MSI')  { return (Get-FsMsiBios $Sys) }
    $null
  }
  function Compare-FsBios($Sys, $Latest) {
    # 'newer' = an update is available, 'same' = up to date, 'unknown' = versions can't be compared
    if (-not $Latest) { return 'unknown' }
    if ($Latest.Source -eq 'MSI') {
      # MSI versions mix digits and letters, so use MSI's own release order instead of guessing.
      $cur = ConvertTo-FsMsiBiosKey $Sys.BiosVersion
      $keys = @($Latest.Versions | ForEach-Object { ConvertTo-FsMsiBiosKey $_ })
      if (-not $cur) { return 'unknown' }
      $at = [array]::IndexOf($keys, $cur)
      if ($at -eq 0) { return 'same' }
      if ($at -gt 0) { return 'newer' }
      return 'unknown'
    }
    $cur = 0; $new = 0
    if ([int]::TryParse($Sys.BiosVersion, [ref]$cur) -and [int]::TryParse($Latest.Version, [ref]$new)) {
      if ($new -gt $cur) { return 'newer' }
      return 'same'
    }
    'unknown'
  }

  # ---------- driver plan: which steps, which state, which package
  function Get-FsDriverPlan($Sys) {
    $all = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue)
    $drv = @{}
    foreach ($d in @(Get-CimInstance Win32_PnPSignedDriver -ErrorAction SilentlyContinue)) { if ($d.DeviceID) { $drv[$d.DeviceID.ToUpper()] = $d } }
    $uninst = @(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                                 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
                Where-Object { $_.DisplayName })
    $pkgs = $null; $src = $null; $srcErr = $null
    if ($BoardSources -contains $Sys.BoardVendor) {
      try { Send-Log "Getting the driver list for $($Sys.BoardModel) from $($Sys.BoardVendor)..."; $pkgs = Get-FsBoardDrivers $Sys; $src = $Sys.BoardVendor }
      catch { $srcErr = $_.Exception.Message; Send-Log "$($Sys.BoardVendor) lookup failed: $srcErr" }
    }

    function Pick([string]$Cat, [string]$Rx, [string]$NotRx) {
      if (-not $pkgs -or -not $pkgs.ContainsKey($Cat)) { return $null }
      foreach ($f in $pkgs[$Cat]) {   # newest version first
        if ("$($f.Title)" -match $Rx -and (-not $NotRx -or "$($f.Title)" -notmatch $NotRx)) { return $f } }
      $null
    }
    function DevInfo($d) {
      $sd = $drv[$d.InstanceId.ToUpper()]
      $code = $null
      if ($d.Status -ne 'OK') { try { $code = (Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName DEVPKEY_Device_ProblemCode -ErrorAction Stop).Data } catch { } }
      [pscustomobject]@{
        Name = $(if ($d.FriendlyName) { $d.FriendlyName } else { 'Unknown device' })
        InstanceId = $d.InstanceId; Code = $code
        Provider = "$($sd.DriverProviderName)"; Version = "$($sd.DriverVersion)"
        Problem = [bool]($code -and $code -ne 22)
      }
    }
    function StepState($devs) {
      $devs = @($devs)
      if (@($devs | Where-Object { $_.Problem }).Count) { return 'missing' }
      if (@($devs | Where-Object { $_.Provider -match '^Microsoft' -or -not $_.Provider }).Count) { return 'generic' }
      'ok'
    }
    function InstalledText($devs) {
      $d = @($devs | Where-Object { -not $_.Problem -and $_.Version }) | Select-Object -First 1
      if ($d) { "Installed: version $($d.Version) ($($d.Provider))" } else { '' }
    }
    $fallbackUrl = $Sys.BoardUrl
    $steps = New-Object System.Collections.ArrayList
    $covered = New-Object System.Collections.ArrayList
    function Add-Step([string]$Key, [string]$Title, [string]$Glyph, [string]$Why, $Devs, [string]$State, [string]$Installed, $Pkgs, [string]$LinkText, [string]$LinkUrl) {
      foreach ($d in @($Devs)) { [void]$covered.Add($d.InstanceId) }
      $p = @($Pkgs | Where-Object { $_ })
      if (-not $LinkUrl -and $p.Count -eq 0 -and $State -ne 'ok') { $LinkText = 'Open driver page'; $LinkUrl = $fallbackUrl }
      [void]$steps.Add([pscustomobject]@{ Key = $Key; Title = $Title; Glyph = $Glyph; Why = $Why
        Devices = @($Devs | ForEach-Object { $_.Name } | Select-Object -Unique); State = $State; Installed = $Installed
        Packages = $p; LinkText = $LinkText; LinkUrl = $LinkUrl })
    }
    $vendorRx = @{ 'MediaTek' = 'MediaTek|MTK|AMD'; 'Qualcomm' = 'QCA|Qualcomm'; 'Intel' = 'Intel'; 'Realtek' = 'Realtek'; 'Marvell' = 'Marvell|Aquantia' }

    # 1) chipset
    $chipDevs = @($all | Where-Object { $_.Status -eq 'Error' -and $_.Class -notin 'Display','Net','Bluetooth','MEDIA','UCM' -and
      ($_.InstanceId -match '^ACPI\\(AMDI|INT)' -or $_.InstanceId -match 'VEN_(1022|8086)') } | ForEach-Object { DevInfo $_ } | Where-Object { $_.Problem })
    if ($Sys.CpuVendor -eq 'AMD') {
      $sw = $uninst | Where-Object { $_.DisplayName -match 'AMD Chipset Software' } | Select-Object -First 1
      $pk = Pick 'Chipset' 'AMD.*Chipset|Chipset.*AMD' 'NPU|RAID'; $brand = 'AMD'
    } else {
      $sw = $uninst | Where-Object { $_.DisplayName -match 'Intel.*Chipset' } | Select-Object -First 1
      $pk = Pick 'Chipset' 'Intel.*(Chipset|INF)' 'RAID|RST'; $brand = 'Intel'
    }
    $st = if ($chipDevs.Count) { 'missing' } elseif ($sw) { 'ok' } else { 'generic' }
    $inst = if ($sw) { "Installed: $($sw.DisplayName) $($sw.DisplayVersion)" } elseif ($chipDevs.Count) { "$($chipDevs.Count) system device(s) without a driver" } else { 'Chipset software not installed' }
    Add-Step 'chipset' "Chipset ($brand)" ([string][char]0xE950) 'The base for everything else: USB, power management and system devices. Install this first.' $chipDevs $st $inst @($pk) '' ''

    # 2) Wi-Fi
    $wl = @($all | Where-Object { $_.InstanceId -match '^PCI\\VEN_(14C3|17CB|168C|8086|10EC)' -and
      "$($_.FriendlyName)" -match 'Wi-?Fi|Wireless|WLAN|802\.11|Netzwerkcontroller|Network Controller' } | ForEach-Object { DevInfo $_ })
    $wlVendor = $null
    if ($wl.Count) {
      $wlVendor = switch -Regex ($wl[0].InstanceId) { 'VEN_14C3' { 'MediaTek' } 'VEN_(17CB|168C)' { 'Qualcomm' } 'VEN_8086' { 'Intel' } 'VEN_10EC' { 'Realtek' } }
      $pk = Pick 'Wireless' $vendorRx[$wlVendor] ''
      Add-Step 'wlan' "Wi-Fi ($wlVendor)" ([string][char]0xE701) "Your board has a $wlVendor chip, so it needs the $wlVendor driver. Many boards ship with chips from different vendors, so the wrong one is easy to pick." $wl (StepState $wl) (InstalledText $wl) @($pk) '' ''
    }

    # 3) Bluetooth
    $bt = @($all | Where-Object { $_.Class -eq 'Bluetooth' -and $_.InstanceId -match '^USB\\VID_' } | ForEach-Object { DevInfo $_ })
    if ($bt.Count) {
      $btVendor = $wlVendor
      if (-not $btVendor) { $btVendor = switch -Regex ($bt[0].InstanceId) { 'VID_0E8D' { 'MediaTek' } 'VID_(0CF3)' { 'Qualcomm' } 'VID_8087' { 'Intel' } 'VID_0BDA' { 'Realtek' } default { $null } } }
      $pk = if ($btVendor) { Pick 'Bluetooth' $vendorRx[$btVendor] '' } else { $null }
      $label = if ($btVendor) { "Bluetooth ($btVendor)" } else { 'Bluetooth' }
      Add-Step 'bluetooth' $label ([string][char]0xE702) 'Usually sits on the same module as Wi-Fi and needs the driver from the same vendor.' $bt (StepState $bt) (InstalledText $bt) @($pk) '' ''
    }

    # 4) Ethernet
    $lan = @($all | Where-Object { $_.Class -eq 'Net' -and $_.InstanceId -match '^PCI\\VEN_(10EC|8086|1D6A)' -and
      "$($_.FriendlyName)" -notmatch 'Wi-?Fi|Wireless|WLAN|802\.11' } | ForEach-Object { DevInfo $_ })
    if ($lan.Count) {
      $lanVendor = switch -Regex ($lan[0].InstanceId) { 'VEN_10EC' { 'Realtek' } 'VEN_8086' { 'Intel' } 'VEN_1D6A' { 'Marvell' } }
      $pk = Pick 'LAN' $vendorRx[$lanVendor] ''
      Add-Step 'lan' "Ethernet ($lanVendor)" ([string][char]0xE839) 'Windows usually brings a working generic driver. The vendor driver tends to be faster and more stable.' $lan (StepState $lan) (InstalledText $lan) @($pk) '' ''
    }

    # 5) audio (Realtek codec on HD Audio, or attached over internal USB on newer boards)
    $aud = @($all | Where-Object { $_.InstanceId -match '^HDAUDIO\\FUNC_01&VEN_10EC' -or
      ($_.Class -eq 'MEDIA' -and $_.InstanceId -match '^USB\\' -and "$($_.FriendlyName)" -match 'Realtek') } | ForEach-Object { DevInfo $_ })
    if ($aud.Count) {
      $pk = Pick 'Audio' 'Realtek' ''
      Add-Step 'audio' 'Audio (Realtek)' ([string][char]0xE767) 'Onboard audio: speakers, headphones and microphone.' $aud (StepState $aud) (InstalledText $aud) @($pk) '' ''
    }

    # 6) USB-C
    $ucm = @($all | Where-Object { $_.InstanceId -match '^ACPI\\(ITE|RTK)' } | ForEach-Object { DevInfo $_ })
    if ($ucm.Count) {
      $pks = @()
      if (@($ucm | Where-Object { $_.InstanceId -match '^ACPI\\ITE' }).Count) { $pks += Pick 'USB' 'ITE' '' }
      if (@($ucm | Where-Object { $_.InstanceId -match '^ACPI\\RTK' }).Count) { $pks += Pick 'USB' 'Realtek.*(UCM|Ucm)' '' }
      $st = if (@($ucm | Where-Object { $_.Problem }).Count) { 'missing' } else { 'ok' }
      $inst = if ($st -eq 'ok') { 'All USB-C controllers are working.' } else { '' }
      Add-Step 'usbc' 'USB-C ports' ([string][char]0xECF0) "Handles charging and display output over USB-C. USB-C usually works without it, but errors aren't reported properly." $ucm $st $inst $pks '' ''
    }

    # 7) graphics
    $gpu = @($all | Where-Object { $_.Class -eq 'Display' } | ForEach-Object { DevInfo $_ })
    if ($gpu.Count) {
      $pks = @()
      $amdIgpu = @($gpu | Where-Object { $_.InstanceId -match 'VEN_1002' -and $_.Name -match 'Radeon\(TM\) Graphics$' })
      if ($amdIgpu.Count) { $pks += Pick 'VGA' 'AMD' '' }
      $lt = ''; $lu = ''
      if ($Sys.GpuVendor -eq 'NVIDIA') { $lt = 'NVIDIA drivers'; $lu = $Sys.GpuUrl }
      elseif ($Sys.GpuUrl -and $pks.Count -eq 0) { $lt = "$($Sys.GpuVendor) drivers"; $lu = $Sys.GpuUrl }
      $st = StepState $gpu
      if (@($gpu | Where-Object { $_.Name -match 'Basic Display|Standardanzeige' }).Count) { $st = 'missing' }
      $inst = (@($gpu | Where-Object { $_.Version } | ForEach-Object { "$($_.Name): $($_.Version)" }) -join ',  ')
      Add-Step 'gpu' 'Graphics' ([string][char]0xE7F4) "Get graphics drivers straight from the GPU vendor; they're the most up to date." $gpu $st $inst $pks $lt $lu
    }

    # remaining problem devices
    $other = @($all | Where-Object { $_.Status -eq 'Error' -and $covered -notcontains $_.InstanceId } | ForEach-Object { DevInfo $_ } | Where-Object { $_.Problem } |
      ForEach-Object {
        $code = [int]$_.Code
        [pscustomobject]@{ Name = $_.Name; Vendor = (Get-FsVendor $_.InstanceId); InstanceId = $_.InstanceId
          Problem = $(if ($ProblemText.ContainsKey($code)) { $ProblemText[$code] } else { "Error code $code" }) } })

    [pscustomobject]@{ Steps = $steps.ToArray(); Other = $other; Source = $src; SourceError = $srcErr }
  }


  function Get-FsWingetPath {
    $c = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $p = Get-ChildItem "$env:ProgramFiles\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe" -ErrorAction SilentlyContinue |
         Sort-Object FullName -Descending | Select-Object -First 1
    if ($p) { return $p.FullName }
    try { Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe -ErrorAction Stop; Start-Sleep -Seconds 3 } catch { }
    $c = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return $null
  }

  function Get-FsInstalledIds([string]$Winget, [string]$Dir) {
    $f = Join-Path $Dir 'installed.json'
    Remove-Item $f -ErrorAction SilentlyContinue
    & $Winget export -o $f --accept-source-agreements --disable-interactivity *> $null
    if (-not (Test-Path $f)) { return , @() }
    $j = Get-Content $f -Raw -Encoding UTF8 | ConvertFrom-Json
    , @(foreach ($s in $j.Sources) { foreach ($p in $s.Packages) { $p.PackageIdentifier } })
  }

  # ---------- app updates: winget has no machine-readable output for "upgrade", so its table is read
  # by column position. The header line above the dashes says where each column starts, which works
  # in every display language (the column names themselves are translated).
  function ConvertTo-FsScreenLine([string]$Line) {
    # progress spinners are redrawn with carriage returns: keep only what was left on screen
    $l = $Line -replace '\x1B\[[0-9;?]*[A-Za-z]', ''
    $seg = @($l -split "`r" | Where-Object { $_.Trim() })
    if ($seg.Count) { $seg[-1].TrimEnd() } else { '' }
  }
  function ConvertFrom-FsUpgradeTable([string[]]$Lines) {
    $rows = @(foreach ($l in $Lines) { ConvertTo-FsScreenLine $l })
    $dash = -1
    for ($i = 1; $i -lt $rows.Count; $i++) { if ($rows[$i] -match '^-{10,}$') { $dash = $i; break } }
    if ($dash -lt 1) { return }   # no table: nothing to update
    # Name, Id, Version, Available and (without --source) Source
    $starts = @([regex]::Matches($rows[$dash - 1], '\S+') | ForEach-Object { $_.Index })
    if ($starts.Count -lt 4 -or $starts.Count -gt 5) { throw "unexpected table layout from winget: '$($rows[$dash - 1])'" }
    $list = New-Object System.Collections.ArrayList
    for ($i = $dash + 1; $i -lt $rows.Count; $i++) {
      $l = $rows[$i]
      if (-not $l.Trim()) { break }   # end of the first table; a second one lists pinned packages, which are skipped
      $c = @(for ($k = 0; $k -lt $starts.Count; $k++) {
        $from = $starts[$k]
        $to = if ($k + 1 -lt $starts.Count) { [math]::Min($starts[$k + 1], $l.Length) } else { $l.Length }
        if ($from -ge $to) { '' } else { $l.Substring($from, $to - $from).Trim() } })
      if (-not $c[1] -or $c[1] -match '\s' -or -not $c[3]) { continue }   # footer such as "3 upgrades available."
      [void]$list.Add([pscustomobject]@{
        Name = $c[0]; Id = $c[1]; Version = $c[2]; Available = $c[3]
        Source = $(if ($c.Count -gt 4) { $c[4] } else { '' })
        Truncated = $c[1].EndsWith([string][char]0x2026)   # winget shortens long IDs with an ellipsis
      })
    }
    $list.ToArray()   # callers wrap the result in @()
  }
  function Get-FsUpgrades([string]$Winget, [string]$Dir) {
    $f = Join-Path $Dir 'winget_upgrade_list.txt'
    Remove-Item $f -ErrorAction SilentlyContinue
    $p = Start-Process -FilePath $Winget -ArgumentList @('upgrade', '--accept-source-agreements', '--disable-interactivity') `
           -Wait -PassThru -NoNewWindow -RedirectStandardOutput $f
    $lines = @(Get-Content $f -Encoding UTF8 -ErrorAction SilentlyContinue)
    # winget itself goes last: updating it replaces the program that runs the other updates
    $raw = ConvertFrom-FsUpgradeTable $lines
    $list = @($raw | Sort-Object @{ Expression = { $_.Id -eq 'Microsoft.AppInstaller' } }, Name)
    $last = @($lines | ForEach-Object { ConvertTo-FsScreenLine $_ } | Where-Object { $_ }) | Select-Object -Last 1
    [pscustomobject]@{ List = $list; Code = $p.ExitCode; Text = "$last"; File = $f }
  }

  function Save-FsVerified($Pkg, [string]$Dir) {
    # Downloads a package, checks its SHA-256 hash and unpacks it. Returns the folder, or $null.
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    $zip = Join-Path $Dir $Pkg.FileName
    Send-Log "   Source: $($Pkg.Url)"
    Invoke-WebRequest -Uri $Pkg.Url -OutFile $zip -UseBasicParsing
    if ($Pkg.Sha256) {
      $h = (Get-FileHash $zip -Algorithm SHA256).Hash.ToUpper()
      Send-Log "   SHA-256 from $($Pkg.Source): $($Pkg.Sha256)"
      Send-Log "   SHA-256 of file:   $h"
      if ($h -ne $Pkg.Sha256) { Remove-Item $zip -Force; Send-Log '   Hash does not match. File deleted, nothing was run.'; return $null }
      Send-Log '   Hash matches, the file is unchanged.'
    } else { Send-Log "   $($Pkg.Source) provides no hash for this file." }
    $out = Join-Path $Dir ([IO.Path]::GetFileNameWithoutExtension($Pkg.FileName))
    if ($zip -match '\.zip$') { Expand-Archive -Path $zip -DestinationPath $out -Force; Send-Log "   Unpacked to $out" } else { $out = $Dir }
    $out
  }

  # ---------- driver installers: run them without hanging forever
  function Stop-FsProcessTree([int]$Id) {
    foreach ($c in @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$Id" -ErrorAction SilentlyContinue)) {
      Stop-FsProcessTree ([int]$c.ProcessId) }
    Stop-Process -Id $Id -Force -ErrorAction SilentlyContinue
  }
  function Format-FsElapsed([TimeSpan]$T) { '{0}:{1:00}' -f [int][Math]::Floor($T.TotalMinutes), $T.Seconds }

  # Waits for this one process only (Start-Process -Wait also waits for every program the installer
  # leaves running in the background, e.g. audio helpers, and then never returns).
  # Returns the exit code, or $null when the time ran out and the installer was stopped.
  function Wait-FsInstaller($Proc, [int]$TimeoutMin, [string]$Text, [scriptblock]$Status) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $lastMin = 0
    while (-not $Proc.WaitForExit(1000)) {
      if ($sw.Elapsed.Seconds % 5 -eq 0) { & $Status "$Text ($(Format-FsElapsed $sw.Elapsed))" }
      $min = [int][Math]::Floor($sw.Elapsed.TotalMinutes)
      if ($min -gt $lastMin) { $lastMin = $min; Send-Log "   Still running after $min min..." }
      if ($TimeoutMin -gt 0 -and $sw.Elapsed.TotalMinutes -ge $TimeoutMin) {
        Send-Log "   No progress after $TimeoutMin minutes. Stopping the installer."
        Stop-FsProcessTree $Proc.Id
        return $null
      }
    }
    $Proc.ExitCode
  }

  # Plan B: hand the .inf files of the package straight to Windows (pnputil), no installer window at all.
  # Returns $true when Windows installed the driver on at least one device.
  function Install-FsInfDrivers([string]$Dir, [scriptblock]$Status) {
    $infs = @(Get-ChildItem $Dir -Recurse -Filter '*.inf' -ErrorAction SilentlyContinue)
    if (-not $infs.Count) { Send-Log '   The package has no .inf files, so Windows cannot install it directly.'; return $false }
    $pnp = Join-Path $env:SystemRoot 'System32\pnputil.exe'
    $log = Join-Path $WorkDir 'pnputil.log'
    Send-Log "   Installing $($infs.Count) driver file(s) directly with Windows (pnputil)..."
    $p = Start-Process -FilePath $pnp -ArgumentList @('/add-driver', "`"$(Join-Path $Dir '*.inf')`"", '/subdirs', '/install') `
           -PassThru -NoNewWindow -RedirectStandardOutput $log
    [void]$p.Handle   # keeps the exit code readable after the process ends
    $code = Wait-FsInstaller $p 10 'Installing directly with Windows' $Status
    foreach ($l in @(Get-Content $log -ErrorAction SilentlyContinue | Where-Object { $_ -match 'Total|Added|Installed|Failed|reboot|restart' } | Select-Object -Last 6)) {
      Send-Log "   pnputil: $($l.Trim())" }
    if ($null -eq $code) { return $false }
    switch ($code) {
      0       { Send-Log '   Windows installed the driver.'; return $true }
      3010    { Send-Log '   Windows installed the driver, a restart finishes it.'; return $true }
      259     { Send-Log '   Windows added the driver, but no device here needed it (already up to date or not matching).'; return $false }
      default { Send-Log "   pnputil ended with code $code."; return $false }
    }
  }

  # Runs a driver package. ASUS packages (AsusSetup.exe) run silently with -s, so nothing has to be
  # clicked and no hidden window can block them; if they hang or fail, the .inf files go to Windows directly.
  function Invoke-FsDriverSetup($Setup, [string]$Dir, [scriptblock]$Status) {
    $silent = $Setup.Name -ieq 'AsusSetup.exe'
    $argv = @(); if ($silent) { $argv = @('-s') }
    $text = $(if ($silent) { 'Installing silently, no clicks needed' } else { 'Installer is running, confirm the steps in its window' })
    Send-Log ("   Running: $($Setup.FullName) $($argv -join ' ')".TrimEnd())
    & $Status "$text..."
    $sp = @{ FilePath = $Setup.FullName; WorkingDirectory = $Setup.DirectoryName; PassThru = $true }
    if ($argv.Count) { $sp.ArgumentList = $argv }
    $p = Start-Process @sp
    [void]$p.Handle
    # silent runs get 10 minutes; a window the user clicks through may take longer, so give it an hour
    $code = Wait-FsInstaller $p $(if ($silent) { 10 } else { 60 }) $text $Status
    if ($null -ne $code) { Send-Log "   Installer finished (exit code $code)." }
    if ($code -in 0, 3010, 1641) { return @{ Ok = $true; Text = "Installer finished (exit code $code)" } }
    $why = $(if ($null -eq $code) { 'Installer hung and was stopped' } else { "Installer ended with code $code" })
    Send-Log "   $why. Trying the direct way instead."
    if (Install-FsInfDrivers $Dir $Status) { return @{ Ok = $true; Text = "$why, installed directly with Windows instead" } }
    # Non-silent installers may use their own exit codes; keep the old behaviour and trust them.
    if ($null -ne $code -and -not $silent) { return @{ Ok = $true; Text = "Installer finished (exit code $code)" } }
    @{ Ok = $false; Text = "$why. Restart the PC and try again, or install it from the folder in the log." }
  }

  # ---------- debloat: preinstalled Store apps (Appx packages)
  function Test-FsMatch([string]$Name, $Match) {
    foreach ($m in @($Match)) { if ($Name -like $m) { return $true } }
    $false
  }
  function Get-FsAppx {
    # every user's packages with admin rights, otherwise only this user's; never frameworks or system parts
    $all = try { @(Get-AppxPackage -AllUsers -ErrorAction Stop) } catch { @(Get-AppxPackage -ErrorAction SilentlyContinue) }
    @($all | Where-Object { -not $_.IsFramework -and -not $_.NonRemovable -and "$($_.SignatureKind)" -ne 'System' })
  }
  function Get-FsBloat($List) {
    # which entries of the debloat list are on this PC: installed packages, and packages in the
    # Windows image that new user accounts get (provisioned; reading those needs admin rights)
    $pk = Get-FsAppx
    $prov = try { @(Get-AppxProvisionedPackage -Online -ErrorAction Stop) } catch { @() }
    $found = @{}
    foreach ($b in @($List)) {
      $names = @($pk | Where-Object { Test-FsMatch $_.Name $b.Match } | ForEach-Object { "$($_.Name)" } | Select-Object -Unique)
      $pn    = @($prov | Where-Object { Test-FsMatch $_.DisplayName $b.Match } | ForEach-Object { "$($_.DisplayName)" } | Select-Object -Unique)
      if ($names.Count -or $pn.Count) { $found[$b.Key] = @{ Packages = $names; Prov = $pn } }
    }
    $found
  }
}

# ================================================================= background jobs
$JobScan = {
  try {
    Send-Log 'Reading hardware (motherboard, BIOS, CPU, graphics, memory)...'
    $sys = Get-FsSystemInfo
    $Q.Enqueue(@{ T = 'sysinfo'; Data = $sys })
    if ($BoardSources -contains $sys.BoardVendor) {
      Send-Log "Checking $($sys.BoardVendor) for the latest BIOS..."
      # compared here: Compare-FsBios lives in this library, which the window itself doesn't load
      try { $lb = Get-FsBoardBios $sys; $Q.Enqueue(@{ T = 'bios'; Latest = $lb; State = (Compare-FsBios $sys $lb) }) }
      catch { $Q.Enqueue(@{ T = 'bios'; Latest = $null; Error = $_.Exception.Message }) }
    } else { $Q.Enqueue(@{ T = 'bios'; Latest = $null; Error = 'BIOS check is only available for ASUS and MSI boards so far.' }) }
  } catch { $Q.Enqueue(@{ T = 'error'; Text = "Hardware detection: $($_.Exception.Message)" }) }
}

$JobDrivers = {
  try {
    Send-Log 'Checking every device and its driver...'
    $plan = Get-FsDriverPlan $Arg
    $Q.Enqueue(@{ T = 'drivers'; Plan = $plan })
    $open = @($plan.Steps | Where-Object { $_.State -ne 'ok' }).Count
    Send-Log "Driver check done: $(@($plan.Steps).Count) areas, $open still open."
  } catch { $Q.Enqueue(@{ T = 'error'; Text = "Driver check: $($_.Exception.Message)" }) }
}

$JobDriverInstall = {
  $pk = $Arg.Pkg; $key = $Arg.Key
  function St([string]$t) { $Q.Enqueue(@{ T = 'drv-status'; Key = $key; File = $pk.FileName; Text = $t }) }
  try {
    Send-Log "Driver: $($pk.Title)"
    St "Downloading ($($pk.Size))..."
    $dir = Save-FsVerified $pk (Join-Path $WorkDir 'drivers')
    if (-not $dir) { St 'Hash mismatch, cancelled'; $Q.Enqueue(@{ T = 'drv-done'; Key = $key; File = $pk.FileName; Ok = $false }); return }
    $setup = Get-ChildItem $dir -Recurse -Filter 'AsusSetup.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $setup) { $setup = Get-ChildItem $dir -Recurse -Include 'Setup.exe','Install.exe' -ErrorAction SilentlyContinue | Select-Object -First 1 }
    if (-not $setup) {   # MSI packages often hold a single, differently named installer
      $exes = @(Get-ChildItem $dir -Recurse -Filter '*.exe' -ErrorAction SilentlyContinue)
      if ($exes.Count -eq 1) { $setup = $exes[0] }
    }
    if (-not $setup) {
      St 'No installer found, opening the folder'
      Send-Log "   No installer in the package. Opening $dir"
      Start-Process explorer.exe $dir
      $Q.Enqueue(@{ T = 'drv-done'; Key = $key; File = $pk.FileName; Ok = $false }); return
    }
    $r = Invoke-FsDriverSetup $setup $dir ${function:St}
    if (-not $r.Ok) { Send-Log "   Package folder: $dir" }
    St $r.Text
    $Q.Enqueue(@{ T = 'drv-done'; Key = $key; File = $pk.FileName; Ok = $r.Ok; Title = $pk.Title })
  } catch {
    Send-Log "   Failed: $($_.Exception.Message)"
    St "Failed: $($_.Exception.Message)"
    $Q.Enqueue(@{ T = 'drv-done'; Key = $key; File = $pk.FileName; Ok = $false })
  }
}

$JobBiosDownload = {
  try {
    $pk = $Arg
    $dir = Join-Path $env:USERPROFILE "Downloads\Baze-BIOS-$($pk.Version)"
    Send-Log "Downloading BIOS $($pk.Version) ($($pk.Size)) to $dir..."
    $out = Save-FsVerified $pk $dir
    if (-not $out) { $Q.Enqueue(@{ T = 'bios-dl'; Ok = $false }); return }
    Start-Process explorer.exe $out
    Send-Log 'BIOS file is ready and the folder is open. The steps are on the Overview page.'
    $Q.Enqueue(@{ T = 'bios-dl'; Ok = $true; Dir = $out })
  } catch { Send-Log "BIOS download failed: $($_.Exception.Message)"; $Q.Enqueue(@{ T = 'bios-dl'; Ok = $false }) }
}

$JobWinget = {
  try {
    Send-Log 'Looking for winget...'
    $wg = Get-FsWingetPath
    if (-not $wg) { $Q.Enqueue(@{ T = 'winget'; Ok = $false }); return }
    Send-Log 'Reading installed apps...'
    $known = @(Get-FsInstalledIds $wg $WorkDir)
    $Q.Enqueue(@{ T = 'winget'; Ok = $true; Path = $wg; Installed = $known })
    # winget export misses some apps, so check the rest one by one (no --exact, so that
    # "Google.Chrome" also matches "Google.Chrome.EXE")
    foreach ($a in @($Arg)) {
      if ($known -contains $a.Id) { continue }
      Send-Log "Checking whether $($a.Name) is installed..."
      & $wg list --id $a.Id --accept-source-agreements --disable-interactivity *> $null
      if ($LASTEXITCODE -eq 0) { $Q.Enqueue(@{ T = 'installed'; Id = $a.Id }) }
    }
    Send-Log 'App check done.'
  } catch { $Q.Enqueue(@{ T = 'winget'; Ok = $false; Text = $_.Exception.Message }) }
}

$JobWuSearch = {
  try {
    $Q.Enqueue(@{ T = 'wu-status'; Text = 'Searching... this can take a minute or two.' })
    $s = New-Object -ComObject Microsoft.Update.Session
    $s.ClientApplicationID = 'Baze'
    $r = $s.CreateUpdateSearcher().Search("IsInstalled=0 and Type='Driver' and IsHidden=0")
    $list = @(foreach ($u in $r.Updates) {
      [pscustomobject]@{ Id = $u.Identity.UpdateID; Title = $u.Title; SizeMB = [math]::Round($u.MaxDownloadSize / 1MB, 1) } })
    $Q.Enqueue(@{ T = 'wu-result'; Data = $list })
  } catch { $Q.Enqueue(@{ T = 'wu-result'; Data = @(); Error = "Couldn't reach Windows Update: $($_.Exception.Message)" }) }
}

$JobWuInstall = {
  try {
    $s = New-Object -ComObject Microsoft.Update.Session
    $s.ClientApplicationID = 'Baze'
    $Q.Enqueue(@{ T = 'wu-status'; Text = 'Preparing...' })
    $r = $s.CreateUpdateSearcher().Search("IsInstalled=0 and Type='Driver' and IsHidden=0")
    $coll = New-Object -ComObject Microsoft.Update.UpdateColl
    foreach ($u in $r.Updates) {
      if ($Arg.Ids -contains $u.Identity.UpdateID) { if (-not $u.EulaAccepted) { $u.AcceptEula() }; [void]$coll.Add($u) } }
    if ($coll.Count -eq 0) { $Q.Enqueue(@{ T = 'wu-done'; Ok = 0; Fail = 0; Reboot = $false; Text = 'No matching drivers left.' }); return }
    $Q.Enqueue(@{ T = 'wu-status'; Text = "Downloading $($coll.Count) driver(s) from Microsoft..." })
    $dl = $s.CreateUpdateDownloader(); $dl.Updates = $coll; [void]$dl.Download()
    $Q.Enqueue(@{ T = 'wu-status'; Text = 'Installing...' })
    $in = $s.CreateUpdateInstaller(); $in.Updates = $coll; $res = $in.Install()
    $ok = 0; $fail = 0
    for ($i = 0; $i -lt $coll.Count; $i++) {
      $rc = $res.GetUpdateResult($i).ResultCode
      $good = ($rc -eq 2 -or $rc -eq 3)
      if ($good) { $ok++ } else { $fail++ }
      $Q.Enqueue(@{ T = 'wu-item'; Id = $coll.Item($i).Identity.UpdateID; Ok = $good; Title = $coll.Item($i).Title })
    }
    $Q.Enqueue(@{ T = 'wu-done'; Ok = $ok; Fail = $fail; Reboot = [bool]$res.RebootRequired })
  } catch { $Q.Enqueue(@{ T = 'wu-done'; Ok = 0; Fail = 1; Reboot = $false; Text = "Failed: $($_.Exception.Message)" }) }
}

$JobApps = {
  $n = 0; $total = @($Arg.Apps).Count
  foreach ($a in $Arg.Apps) {
    $n++
    $src = if ($a.Source -eq 'msstore') { 'Microsoft Store' } else { 'winget' }
    Send-Log "Installing $($a.Name) ($n of $total) via $src..."
    $Q.Enqueue(@{ T = 'app'; Id = $a.Id; State = 'running' })
    $log = Join-Path $WorkDir ('winget_' + ($a.Id -replace '[^\w\.-]', '_') + '.log')
    $wargs = @('install', '--id', $a.Id, '--exact', '--source', $a.Source, '--silent',
               '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
    # some packages (e.g. Battle.net) refuse to install without a target folder
    if ($a.Location) { $wargs += @('--location', ('"{0}"' -f [Environment]::ExpandEnvironmentVariables($a.Location))) }
    Send-Log "   Command: winget $($wargs -join ' ')"
    try {
      $p = Start-Process -FilePath $Arg.Winget -ArgumentList $wargs -Wait -PassThru -NoNewWindow -RedirectStandardOutput $log
      $code = $p.ExitCode
    } catch { $code = -1; Add-Content -Path $log -Value $_.Exception.Message }
    $state = switch ($code) {
      0           { 'ok' }
      3010        { 'ok-reboot' }
      -1978335189 { 'already' }   # 0x8A15002B: no applicable update
      -1978335135 { 'already' }   # 0x8A150061: already installed
      -1978335212 { 'notfound' }  # 0x8A150014: package not found
      # 0x8A15005F (-1978335137): the package needs an install location -> set "Location" in apps.json
      default     { 'fail' }
    }
    $Q.Enqueue(@{ T = 'app'; Id = $a.Id; State = $state; Code = $code; Log = $log })
  }
  Send-Log 'All selected apps processed.'
  $Q.Enqueue(@{ T = 'apps-done' })
}

$JobBloatScan = {
  try {
    Send-Log 'Looking for preinstalled apps...'
    $found = Get-FsBloat $Arg
    $Q.Enqueue(@{ T = 'deb-scan'; Found = $found })
    Send-Log "Preinstalled apps: $($found.Count) of the $(@($Arg).Count) on the debloat list are on this PC."
  } catch { $Q.Enqueue(@{ T = 'deb-scan'; Found = @{}; Error = $_.Exception.Message }) }
}

$JobDebloat = {
  # removes each selected entry: the installed package for every user, then the copy in the Windows
  # image so new user accounts don't get it. Everything can be reinstalled from the Microsoft Store.
  $n = 0; $total = @($Arg.Items).Count
  foreach ($it in $Arg.Items) {
    $n++
    Send-Log "Removing $($it.Title) ($n of $total)..."
    $Q.Enqueue(@{ T = 'deb-item'; Key = $it.Key; State = 'running' })
    $ok = $true; $did = 0
    foreach ($p in @(Get-FsAppx | Where-Object { Test-FsMatch $_.Name $it.Match } | Sort-Object PackageFullName -Unique)) {
      try {
        Remove-AppxPackage -Package $p.PackageFullName -AllUsers -ErrorAction Stop
        Send-Log "   Removed for all users: $($p.PackageFullName)"; $did++
      } catch {
        $err = $_.Exception.Message
        try {
          Remove-AppxPackage -Package $p.PackageFullName -ErrorAction Stop
          Send-Log "   Removed for this user only: $($p.PackageFullName) (for all users it failed: $err)"; $did++
        } catch { $ok = $false; Send-Log "   Could not remove $($p.PackageFullName): $($_.Exception.Message)" }
      }
    }
    $prov = try { @(Get-AppxProvisionedPackage -Online -ErrorAction Stop | Where-Object { Test-FsMatch $_.DisplayName $it.Match }) } catch { @() }
    foreach ($pp in $prov) {
      try {
        Remove-AppxProvisionedPackage -Online -PackageName $pp.PackageName -ErrorAction Stop | Out-Null
        Send-Log "   Removed from the Windows image (new user accounts won't get it): $($pp.PackageName)"; $did++
      } catch { $ok = $false; Send-Log "   Could not remove $($pp.PackageName) from the Windows image: $($_.Exception.Message)" }
    }
    if ($did -eq 0 -and $ok) { Send-Log '   Nothing left to remove, it is already gone.' }
    # check the result instead of trusting the commands
    $left = @(Get-FsAppx | Where-Object { Test-FsMatch $_.Name $it.Match })
    if ($left.Count) { $ok = $false; Send-Log "   Still installed: $(($left | ForEach-Object { $_.Name } | Select-Object -Unique) -join ', ')" }
    $Q.Enqueue(@{ T = 'deb-item'; Key = $it.Key; Title = $it.Title; State = $(if ($ok) { 'ok' } else { 'fail' }) })
  }
  Send-Log 'All selected apps processed.'
  $Q.Enqueue(@{ T = 'deb-done' })
}

$JobUpgradeScan = {
  try {
    Send-Log 'Looking for app updates (winget upgrade)...'
    $r = Get-FsUpgrades $Arg $WorkDir
    $Q.Enqueue(@{ T = 'upg-result'; Data = @($r.List); Code = $r.Code; Text = $r.Text; File = $r.File })
  } catch { $Q.Enqueue(@{ T = 'upg-result'; Data = @(); Error = "Couldn't read the updates from winget: $($_.Exception.Message)" }) }
}

$JobUpgrade = {
  $n = 0; $total = @($Arg.Pkgs).Count
  foreach ($a in $Arg.Pkgs) {
    $n++
    Send-Log "Updating $($a.Name) from $($a.Version) to $($a.Available) ($n of $total)..."
    $Q.Enqueue(@{ T = 'upg'; Id = $a.Id; State = 'running' })
    $log = Join-Path $WorkDir ('winget_upgrade_' + ($a.Id -replace '[^\w\.-]', '_') + '.log')
    $wargs = @('upgrade', '--id', $a.Id, '--exact', '--silent',
               '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
    if ($a.Source) { $wargs += @('--source', $a.Source) }
    Send-Log "   Command: winget $($wargs -join ' ')"
    try {
      $p = Start-Process -FilePath $Arg.Winget -ArgumentList $wargs -Wait -PassThru -NoNewWindow -RedirectStandardOutput $log
      $code = $p.ExitCode
    } catch { $code = -1; Add-Content -Path $log -Value $_.Exception.Message }
    $state = switch ($code) {
      0           { 'ok' }
      3010        { 'ok-reboot' }
      -1978335189 { 'current' }   # 0x8A15002B: no applicable update (already updated in the meantime)
      -1978335212 { 'notfound' }  # 0x8A150014: package not found
      default     { 'fail' }
    }
    $Q.Enqueue(@{ T = 'upg'; Id = $a.Id; State = $state; Code = $code; Log = $log })
  }
  Send-Log 'All selected updates processed.'
  $Q.Enqueue(@{ T = 'upg-done' })
}

$JobSettings = {
  # each setting carries its own Mode: 'apply' (write new values, back up the old ones)
  # or 'revert' (write the backed-up values, or the Windows default)
  foreach ($s in $Arg.Settings) {
    $revert = $s.Mode -eq 'revert'
    Send-Log $(if ($revert) { "Turning off: $($s.Title)" } else { "Turning on: $($s.Title)" })
    $ok = $true
    $backup = @()
    foreach ($it in $s.Items) {
      try {
        $prop = Get-ItemProperty -Path $it.Path -Name $it.Name -ErrorAction SilentlyContinue
        $existed = $null -ne $prop
        $old = if ($existed) { $prop.($it.Name) } else { $null }
        $backup += @{ Path = $it.Path; Name = $it.Name; Old = $old; Existed = $existed; Type = $it.Type }
        $shown = if ($existed) { "$old" } else { 'not set' }
        # -ErrorAction Stop everywhere: otherwise PowerShell only warns and we'd log a false success.
        if ($it['Remove']) {   # careful: $it.Remove would be the Hashtable .Remove() method, which is always truthy
          if ($existed) { Remove-ItemProperty -Path $it.Path -Name $it.Name -ErrorAction Stop }
          Send-Log "   $($it.Path -replace ':', '')\$($it.Name) removed (Windows default)   (was: $shown)"
        } else {
          if (-not (Test-Path $it.Path)) { New-Item -Path $it.Path -Force -ErrorAction Stop | Out-Null }
          $type = if ($it.Type -eq 'String') { 'String' } else { 'DWord' }
          New-ItemProperty -Path $it.Path -Name $it.Name -Value $it.Value -PropertyType $type -Force -ErrorAction Stop | Out-Null
          Send-Log "   $($it.Path -replace ':', '')\$($it.Name) = $($it.Value)   (was: $shown)"
        }
      } catch { $ok = $false; Send-Log "   Failed on $($it.Name): $($_.Exception.Message)" }
    }
    if ($s.Key -eq 'mouse') {
      try {
        Add-Type -Namespace FsNative -Name Spi -MemberDefinition '[DllImport("user32.dll")] public static extern bool SystemParametersInfo(int a, int b, int[] c, int d);' -ErrorAction SilentlyContinue
        $vals = @(foreach ($n in 'MouseThreshold1', 'MouseThreshold2', 'MouseSpeed') { [int](Get-ItemProperty 'HKCU:\Control Panel\Mouse').$n })
        [void][FsNative.Spi]::SystemParametersInfo(4, 0, [int[]]$vals, 3)
        Send-Log '   Mouse setting applied immediately.'
      } catch { }
    }
    $Q.Enqueue(@{ T = 'set-done'; Key = $s.Key; Ok = $ok; Title = $s.Title; Mode = $s.Mode; Backup = $backup })
  }
  $Q.Enqueue(@{ T = 'set-all-done' })
}

# Update check: asks GitHub for the latest release of Baze. If it is newer, the ZIP is downloaded,
# checked against the SHA-256 hash published with the release and unpacked to a staging folder.
# Nothing is replaced here; the window applies it (only while nothing else is running) and restarts.
$JobUpdate = {
  try {
    $hdr = @{ 'User-Agent' = "Baze/$($Arg.Current)"; 'Accept' = 'application/vnd.github+json' }
    $rel = Invoke-RestMethod "https://api.github.com/repos/$($Arg.Repo)/releases/latest" -Headers $hdr -TimeoutSec 8
    $latest = ($rel.tag_name -replace '^v', '')
    if (-not ($latest -match '^\d+(\.\d+)+$') -or [version]$latest -le [version]$Arg.Current) {
      $Q.Enqueue(@{ T = 'update'; State = 'current'; Latest = $latest }); return
    }
    Send-Log "Baze $latest is available (this is $($Arg.Current)). Downloading the update from GitHub..."
    $Q.Enqueue(@{ T = 'update'; State = 'downloading'; Latest = $latest })
    $zipAsset  = $rel.assets | Where-Object { $_.name -eq "Baze-$latest.zip" } | Select-Object -First 1
    $hashAsset = $rel.assets | Where-Object { $_.name -eq "Baze-$latest.zip.sha256" } | Select-Object -First 1
    if (-not $zipAsset -or -not $hashAsset) { throw "release $latest has no Baze-$latest.zip with .sha256" }

    $dir = Join-Path $WorkDir 'update'
    if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $zip = Join-Path $dir $zipAsset.name
    Invoke-WebRequest $zipAsset.browser_download_url -OutFile $zip -UseBasicParsing -Headers $hdr -TimeoutSec 60
    $hashText = (Invoke-WebRequest $hashAsset.browser_download_url -UseBasicParsing -Headers $hdr -TimeoutSec 20).Content
    if ($hashText -is [byte[]]) { $hashText = [Text.Encoding]::ASCII.GetString($hashText) }   # served as binary
    $expected = ([string]$hashText).Trim().Split(' ')[0]
    $actual = (Get-FileHash $zip -Algorithm SHA256).Hash
    if ($actual -ne $expected) { throw "SHA-256 mismatch (expected $expected, got $actual)" }
    Send-Log "   SHA-256 verified: $actual"

    Expand-Archive $zip -DestinationPath (Join-Path $dir 'x') -Force
    $new = Join-Path $dir 'x\Baze'
    $newScript = Join-Path $new 'Baze.ps1'
    if (-not (Test-Path $newScript)) { throw 'the update does not contain Baze.ps1' }
    if (-not (Select-String -Path $newScript -Pattern "^\`$Version = '$([regex]::Escape($latest))'" -Quiet)) { throw "the update's Baze.ps1 is not version $latest" }
    # once releases are code-signed: a signed Baze only accepts updates signed by the same publisher
    $old = Get-AuthenticodeSignature $Arg.Script
    if ($old.Status -eq 'Valid') {
      $sig = Get-AuthenticodeSignature $newScript
      if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -ne $old.SignerCertificate.Subject) {
        throw "the update is not signed by $($old.SignerCertificate.Subject)"
      }
      Send-Log "   Signature verified: $($sig.SignerCertificate.Subject)"
    }
    $Q.Enqueue(@{ T = 'update'; State = 'ready'; Latest = $latest; Dir = $new })
  } catch {
    $Q.Enqueue(@{ T = 'update'; State = 'failed'; Text = $_.Exception.Message })
  }
}

# ================================================================= debloat list
# Preinstalled apps Baze offers to remove. Match = Appx package names (wildcards allowed).
# Default = preselected: only apps nobody misses (sponsored games, apps Microsoft discontinued).
# Caution = shown as a warning tag; the Effect text says what stops working.
# Never listed on purpose: Microsoft Store, App Installer (winget), Edge, Calculator, Photos, Camera,
# Notepad, Paint, Snipping Tool, Terminal, Media Player, and the Xbox sign-in parts games need.
$BloatGroups = @('Sponsored', 'Microsoft extras', 'Xbox')
$BloatList = @(
  @{ Key = 'king'; Group = 'Sponsored'; Title = 'Candy Crush and other King games'; Default = $true; Match = @('king.com.*')
     Desc = 'Candy Crush Saga, Candy Crush Soda Saga, Bubble Witch and similar games that Windows installs as advertising.'
     Effect = 'Only the game is removed. Progress tied to a King account stays online.' }
  @{ Key = 'games'; Group = 'Sponsored'; Title = 'Other sponsored games'; Default = $true
     Match = @('*.Asphalt8Airborne', '*.AsphaltLegends*', '*.MarchofEmpires', '*.HiddenCityMysteryofShadows', '*.FarmVille2CountryEscape',
               '*.DisneyMagicKingdoms', '*.CaesarsSlotsFreeCasino', '*.RoyalRevolt2', '*.BubbleWitch3Saga', '*.Disney*Getaway*')
     Desc = 'Games such as Asphalt, March of Empires or FarmVille that some Windows versions bring along as advertising.'
     Effect = 'Only these games are removed.' }
  @{ Key = 'tiktok'; Group = 'Sponsored'; Title = 'TikTok'; Match = @('BytedancePte.Ltd.TikTok')
     Desc = 'The TikTok app, preinstalled as a promotion.'; Effect = 'TikTok still works in the browser.' }
  @{ Key = 'meta'; Group = 'Sponsored'; Title = 'Facebook, Instagram and Messenger'; Match = @('Facebook.Facebook', 'Facebook.Instagram*', 'FACEBOOK.317180B0BB486')
     Desc = 'The Meta apps, preinstalled as a promotion.'; Effect = 'Your accounts are not touched and still work in the browser.' }
  @{ Key = 'netflix'; Group = 'Sponsored'; Title = 'Netflix'; Match = @('4DF9E0F8.Netflix')
     Desc = 'The Netflix app.'; Effect = 'Downloaded episodes in the app are deleted. Netflix still works in the browser.' }
  @{ Key = 'prime'; Group = 'Sponsored'; Title = 'Prime Video'; Match = @('AmazonVideo.PrimeVideo')
     Desc = 'The Amazon Prime Video app.'; Effect = 'Downloaded videos in the app are deleted. Prime Video still works in the browser.' }
  @{ Key = 'disney'; Group = 'Sponsored'; Title = 'Disney+'; Match = @('Disney.37853FC22B2CE')
     Desc = 'The Disney+ app.'; Effect = 'Downloaded videos in the app are deleted. Disney+ still works in the browser.' }
  @{ Key = 'linkedin'; Group = 'Sponsored'; Title = 'LinkedIn'; Match = @('7EE7776C.LinkedInforWindows')
     Desc = 'The LinkedIn app.'; Effect = 'Your account is not touched and still works in the browser.' }

  @{ Key = 'cortana'; Group = 'Microsoft extras'; Title = 'Cortana'; Default = $true; Match = @('Microsoft.549981C3F5F10')
     Desc = 'The old voice assistant. Microsoft has discontinued it.'; Effect = 'Windows search is not affected.' }
  @{ Key = 'skype'; Group = 'Microsoft extras'; Title = 'Skype'; Default = $true; Match = @('Microsoft.SkypeApp')
     Desc = 'Microsoft shut Skype down in May 2025.'; Effect = 'Nothing else depends on it.' }
  @{ Key = 'mixedreality'; Group = 'Microsoft extras'; Title = 'Mixed Reality Portal'; Default = $true; Match = @('Microsoft.MixedReality.Portal')
     Desc = 'Only for Windows Mixed Reality headsets, which Microsoft has discontinued.'; Effect = 'Other VR headsets (Meta Quest, SteamVR) are not affected.' }
  @{ Key = 'officehub'; Group = 'Microsoft extras'; Title = 'Microsoft 365 (Office) app'; Match = @('Microsoft.MicrosoftOfficeHub')
     Desc = 'A launcher that links to Office on the web and advertises a Microsoft 365 subscription.'
     Effect = 'Word, Excel and other Office programs you install yourself are not affected.' }
  @{ Key = 'copilot'; Group = 'Microsoft extras'; Title = 'Copilot'; Match = @('Microsoft.Copilot')
     Desc = 'The Copilot AI chat app.'; Effect = 'Copilot in Edge and on the web keeps working. A Copilot key on the keyboard may stop doing anything.' }
  @{ Key = 'news'; Group = 'Microsoft extras'; Title = 'News'; Match = @('Microsoft.BingNews')
     Desc = 'The Microsoft Start / MSN news app.'; Effect = 'The news in the Widgets panel is a separate part of Windows and stays.' }
  @{ Key = 'weather'; Group = 'Microsoft extras'; Title = 'Weather'; Match = @('Microsoft.BingWeather')
     Desc = 'The MSN Weather app.'; Effect = 'The weather on the taskbar comes from Widgets and stays.' }
  @{ Key = 'tips'; Group = 'Microsoft extras'; Title = 'Tips'; Match = @('Microsoft.Getstarted')
     Desc = 'Introductions to Windows features.'; Effect = 'Some "learn more" links in Windows then lead nowhere.' }
  @{ Key = 'gethelp'; Group = 'Microsoft extras'; Title = 'Get Help'; Match = @('Microsoft.GetHelp')
     Desc = 'Microsoft support chat and help articles.'; Effect = 'Some Windows troubleshooters open this app and stop working without it.'
     Caution = 'Used by troubleshooters' }
  @{ Key = 'feedback'; Group = 'Microsoft extras'; Title = 'Feedback Hub'; Match = @('Microsoft.WindowsFeedbackHub')
     Desc = 'Sends feedback and bug reports to Microsoft.'; Effect = 'Nothing else depends on it.' }
  @{ Key = 'solitaire'; Group = 'Microsoft extras'; Title = 'Solitaire Collection'; Match = @('Microsoft.MicrosoftSolitaireCollection')
     Desc = 'Card games with ads, unless you pay for them.'; Effect = 'Statistics saved only on this PC are lost.' }
  @{ Key = 'clipchamp'; Group = 'Microsoft extras'; Title = 'Clipchamp'; Match = @('Clipchamp.Clipchamp')
     Desc = "Microsoft's video editor."; Effect = 'Projects saved in your Clipchamp account stay online.' }
  @{ Key = 'mail'; Group = 'Microsoft extras'; Title = 'Mail and Calendar'; Match = @('microsoft.windowscommunicationsapps')
     Desc = 'The old Mail and Calendar apps. Microsoft ended support at the end of 2024 and points to the new Outlook.'
     Effect = 'Mail in online accounts (Outlook.com, Gmail) stays on the server.' }
  @{ Key = 'outlook'; Group = 'Microsoft extras'; Title = 'Outlook (new)'; Match = @('Microsoft.OutlookForWindows')
     Desc = 'The new Outlook app for mail and calendar.'; Effect = 'Mail in online accounts stays on the server. Classic Outlook from Office is not affected.' }
  @{ Key = 'phonelink'; Group = 'Microsoft extras'; Title = 'Phone Link'; Match = @('Microsoft.YourPhone')
     Desc = 'Shows texts, calls and photos from an Android phone or iPhone on the PC.'; Effect = 'Your phone no longer shows up on this PC. The phone itself is not affected.' }
  @{ Key = 'maps'; Group = 'Microsoft extras'; Title = 'Maps'; Match = @('Microsoft.WindowsMaps')
     Desc = 'Offline maps and directions. Microsoft is phasing it out.'; Effect = 'Downloaded offline maps are deleted.' }
  @{ Key = 'movies'; Group = 'Microsoft extras'; Title = 'Movies & TV'; Match = @('Microsoft.ZuneVideo')
     Desc = 'The old video player and film store.'; Effect = 'Videos then open in Media Player, which stays. Films bought there stay in your Microsoft account.' }
  @{ Key = 'viewer3d'; Group = 'Microsoft extras'; Title = '3D Viewer'; Match = @('Microsoft.Microsoft3DViewer')
     Desc = 'Opens 3D model files.'; Effect = '3D files no longer open with a double-click.' }
  @{ Key = 'todo'; Group = 'Microsoft extras'; Title = 'Microsoft To Do'; Match = @('Microsoft.Todos')
     Desc = 'To-do lists, synced with your Microsoft account.'; Effect = 'Your lists stay in your Microsoft account.' }
  @{ Key = 'automate'; Group = 'Microsoft extras'; Title = 'Power Automate'; Match = @('Microsoft.PowerAutomateDesktop')
     Desc = 'Records and runs automated tasks.'; Effect = 'Flows you built in it stop running.' }
  @{ Key = 'devhome'; Group = 'Microsoft extras'; Title = 'Dev Home'; Match = @('Microsoft.Windows.DevHome')
     Desc = 'A dashboard for developers. Microsoft has discontinued it.'; Effect = 'Nothing else depends on it.' }
  @{ Key = 'family'; Group = 'Microsoft extras'; Title = 'Microsoft Family'; Match = @('MicrosoftCorporationII.MicrosoftFamily')
     Desc = 'Parental controls for child accounts.'; Effect = 'Family rules set online stay, but this PC no longer shows the app.'
     Caution = 'Keep it for child accounts' }

  @{ Key = 'xboxapp'; Group = 'Xbox'; Title = 'Xbox app'; Match = @('Microsoft.GamingApp')
     Desc = 'Installs and updates PC Game Pass and Xbox store games.'; Effect = 'Game Pass games can no longer be installed or updated until you reinstall it.'
     Caution = 'Needed for Game Pass' }
  @{ Key = 'xboxold'; Group = 'Xbox'; Title = 'Xbox Console Companion'; Match = @('Microsoft.XboxApp')
     Desc = 'The old Xbox app from Windows 10, replaced by the new Xbox app.'; Effect = 'Nothing else depends on it.' }
  @{ Key = 'gamebar'; Group = 'Xbox'; Title = 'Xbox Game Bar'; Match = @('Microsoft.XboxGamingOverlay')
     Desc = 'The overlay that opens with Win+G: game clips, screenshots, performance and party chat.'
     Effect = 'Win+G, game recording and its screenshots stop working. Game Mode and Xbox sign-in in games are not affected.'
     Caution = 'Win+G stops working' }
)

# ================================================================= user interface
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

# Own taskbar identity: without it Windows groups the window under powershell.exe and shows the
# PowerShell icon. With its own AppUserModelID the taskbar button uses the Baze window icon.
try {
  Add-Type -Namespace FsShell -Name AppId -MemberDefinition @'
[DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
'@
  [void][FsShell.AppId]::SetCurrentProcessExplicitAppUserModelID('haqpy1337.Baze')
} catch { }

$Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="B&#x039B;ZE" Width="1180" Height="800" MinWidth="980" MinHeight="640"
        WindowStartupLocation="CenterScreen" WindowStyle="None" ResizeMode="CanResize"
        Background="Transparent" FontFamily="Segoe UI Variable Text, Segoe UI" Foreground="#F7F5FF"
        UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
  <!-- Rounded corners come from Windows 11 itself (DWM), which clips window and blur together -->
  <WindowChrome.WindowChrome>
    <WindowChrome CaptionHeight="64" ResizeBorderThickness="6" GlassFrameThickness="0" CornerRadius="0" UseAeroCaptionButtons="False"/>
  </WindowChrome.WindowChrome>
  <Window.Resources>
    <FontFamily x:Key="Icons">Segoe Fluent Icons, Segoe MDL2 Assets</FontFamily>
    <SolidColorBrush x:Key="Accent" Color="#7C5CFF"/>
    <SolidColorBrush x:Key="Muted" Color="#D2CCEC"/>
    <SolidColorBrush x:Key="Faint" Color="#A9A2CC"/>
    <SolidColorBrush x:Key="Hair" Color="#2EFFFFFF"/>

    <!-- frosted, slightly violet glass: even fill (no sheen), quiet edge, a soft shadow so it floats -->
    <LinearGradientBrush x:Key="GlassFill" StartPoint="0,0" EndPoint="0,1">
      <GradientStop Color="#36FFFFFF" Offset="0"/>
      <GradientStop Color="#2BE6DAFF" Offset="1"/>
    </LinearGradientBrush>
    <LinearGradientBrush x:Key="GlassFillStrong" StartPoint="0,0" EndPoint="0,1">
      <GradientStop Color="#47FFFFFF" Offset="0"/>
      <GradientStop Color="#3BE6DAFF" Offset="1"/>
    </LinearGradientBrush>
    <SolidColorBrush x:Key="GlassEdge" Color="#3DFFFFFF"/>
    <DropShadowEffect x:Key="GlassShadow" Color="#05010F" BlurRadius="42" ShadowDepth="14" Direction="270" Opacity="0.7"/>

    <Style x:Key="Sheet" TargetType="Border">
      <Setter Property="Background" Value="{StaticResource GlassFill}"/>
      <Setter Property="BorderBrush" Value="{StaticResource GlassEdge}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="8"/>
      <Setter Property="Padding" Value="24,8"/>
      <Setter Property="Margin" Value="0,0,0,18"/>
      <Setter Property="Effect" Value="{StaticResource GlassShadow}"/>
    </Style>

    <Style x:Key="Primary" TargetType="Button">
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="Background" Value="{StaticResource Accent}"/>
      <Setter Property="BorderBrush" Value="#73FFFFFF"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="FontSize" Value="13.5"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="20,8"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.9"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.78"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.38"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Ghost" TargetType="Button" BasedOn="{StaticResource Primary}">
      <Setter Property="Background" Value="#24FFFFFF"/>
      <Setter Property="BorderBrush" Value="#59FFFFFF"/>
      <Setter Property="Foreground" Value="#F7F5FF"/>
      <Setter Property="FontWeight" Value="Normal"/>
    </Style>
    <Style x:Key="Danger" TargetType="Button" BasedOn="{StaticResource Primary}">
      <Setter Property="Background" Value="#D9415E"/>
    </Style>
    <Style x:Key="Link" TargetType="Button">
      <Setter Property="Foreground" Value="#DCD3FF"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <TextBlock x:Name="t" Text="{TemplateBinding Content}" Foreground="{TemplateBinding Foreground}" Background="Transparent" TextDecorations="Underline"/>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="t" Property="Foreground" Value="White"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="t" Property="Opacity" Value="0.4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="WinBtn" TargetType="Button">
      <Setter Property="Width" Value="40"/>
      <Setter Property="Height" Value="32"/>
      <Setter Property="Foreground" Value="#EDEAFF"/>
      <Setter Property="FontFamily" Value="{StaticResource Icons}"/>
      <Setter Property="FontSize" Value="10"/>
      <Setter Property="WindowChrome.IsHitTestVisibleInChrome" Value="True"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="Transparent" CornerRadius="4" Margin="1,0">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="#26FFFFFF"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- step rail at the top: number + label, the active step is filled -->
    <Style x:Key="Step" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#B7B0D8"/>
      <Setter Property="FontSize" Value="13.5"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="WindowChrome.IsHitTestVisibleInChrome" Value="True"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="b" Background="Transparent" CornerRadius="6" Padding="6,5,14,5">
              <StackPanel Orientation="Horizontal">
                <!-- the number is set in code as a shape centred on its real outline (Tag), so it sits exactly in the middle -->
                <Grid Width="22" Height="22" Margin="0,0,9,0">
                  <Ellipse x:Name="num" Stroke="#73FFFFFF" StrokeThickness="1" Fill="Transparent"/>
                  <ContentPresenter Content="{TemplateBinding Tag}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                </Grid>
                <ContentPresenter VerticalAlignment="Center"/>
              </StackPanel>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="#1AFFFFFF"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="b" Property="Background" Value="{StaticResource GlassFill}"/>
                <Setter TargetName="num" Property="Fill" Value="{StaticResource Accent}"/>
                <Setter TargetName="num" Property="Stroke" Value="#99FFFFFF"/>
                <Setter Property="Foreground" Value="White"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- app tile: logo on top, name below, no box until hovered or selected -->
    <Style x:Key="AppTile" TargetType="ToggleButton">
      <Setter Property="Width" Value="126"/>
      <Setter Property="Height" Value="118"/>
      <Setter Property="Margin" Value="0,0,8,8"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Foreground" Value="#F7F5FF"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ToggleButton">
            <Grid>
              <Border x:Name="b" Background="Transparent" BorderBrush="Transparent" BorderThickness="1" CornerRadius="8"/>
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
              <Border x:Name="check" Width="20" Height="20" CornerRadius="10" Background="{StaticResource Accent}" BorderBrush="#99FFFFFF" BorderThickness="1"
                      HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0,8,8,0" Visibility="Collapsed">
                <TextBlock Text="&#xE73E;" FontFamily="{StaticResource Icons}" Foreground="White" FontSize="10" HorizontalAlignment="Center" VerticalAlignment="Center"/>
              </Border>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Background" Value="{StaticResource GlassFill}"/>
                <Setter TargetName="b" Property="BorderBrush" Value="{StaticResource GlassEdge}"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="b" Property="Background" Value="{StaticResource GlassFillStrong}"/>
                <Setter TargetName="b" Property="BorderBrush" Value="#C9B8FF"/>
                <Setter TargetName="b" Property="BorderThickness" Value="1.5"/>
                <Setter TargetName="check" Property="Visibility" Value="Visible"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.55"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Switch" TargetType="CheckBox">
      <Setter Property="Foreground" Value="#F7F5FF"/>
      <Setter Property="FontSize" Value="13.5"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <Grid Background="Transparent">
              <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <ContentPresenter Margin="0,0,16,0" VerticalAlignment="Center"/>
              <Border x:Name="track" Grid.Column="1" Width="42" Height="24" CornerRadius="12" Background="#33FFFFFF" BorderBrush="#73FFFFFF" BorderThickness="1" VerticalAlignment="Center">
                <Ellipse x:Name="thumb" Width="16" Height="16" Fill="#E4DFF8" HorizontalAlignment="Left" Margin="3,0"/>
              </Border>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="track" Property="Background" Value="{StaticResource Accent}"/>
                <Setter TargetName="track" Property="BorderBrush" Value="#99FFFFFF"/>
                <Setter TargetName="thumb" Property="HorizontalAlignment" Value="Right"/>
                <Setter TargetName="thumb" Property="Fill" Value="White"/>
              </Trigger>
              <!-- only the switch fades when locked, the text stays readable -->
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="track" Property="Opacity" Value="0.5"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="8"/>
      <Setter Property="MinWidth" Value="8"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Track x:Name="PART_Track" IsDirectionReversed="True" Orientation="{TemplateBinding Orientation}">
              <Track.Thumb>
                <Thumb>
                  <Thumb.Template>
                    <ControlTemplate TargetType="Thumb"><Border CornerRadius="4" Background="#4DFFFFFF" Margin="1,2"/></ControlTemplate>
                  </Thumb.Template>
                </Thumb>
              </Track.Thumb>
            </Track>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ProgressBar">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ProgressBar">
            <Grid>
              <Border x:Name="PART_Track" CornerRadius="3" Background="#33FFFFFF"/>
              <Border x:Name="PART_Indicator" CornerRadius="3" HorizontalAlignment="Left" Background="{StaticResource Accent}"/>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ToolTip">
      <Setter Property="Background" Value="#F2221A3A"/>
      <Setter Property="Foreground" Value="#F7F5FF"/>
      <Setter Property="BorderBrush" Value="#66FFFFFF"/>
      <Setter Property="Padding" Value="10,8"/>
    </Style>

    <Style x:Key="Display" TargetType="TextBlock">
      <Setter Property="FontSize" Value="34"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="White"/>
      <Setter Property="FontFamily" Value="Segoe UI Variable Display, Segoe UI"/><Setter Property="TextWrapping" Value="Wrap"/>
    </Style>
    <Style x:Key="Lead" TargetType="TextBlock">
      <Setter Property="FontSize" Value="14.5"/><Setter Property="Foreground" Value="{StaticResource Muted}"/><Setter Property="TextWrapping" Value="Wrap"/>
    </Style>
    <Style x:Key="Kicker" TargetType="TextBlock">
      <Setter Property="FontSize" Value="11.5"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="{StaticResource Faint}"/>
    </Style>
    <Style x:Key="Small" TargetType="TextBlock">
      <Setter Property="FontSize" Value="12.5"/><Setter Property="Foreground" Value="{StaticResource Muted}"/><Setter Property="TextWrapping" Value="Wrap"/>
    </Style>
  </Window.Resources>

  <!-- the window: rounded, see-through, with blur behind it (set up in code) -->
  <Border x:Name="Frame" CornerRadius="8" BorderThickness="1">
    <Border.BorderBrush>
      <LinearGradientBrush StartPoint="0,0" EndPoint="0.5,1">
        <GradientStop Color="#CCFFFFFF" Offset="0"/>
        <GradientStop Color="#40FFFFFF" Offset="0.35"/>
        <GradientStop Color="#59FFFFFF" Offset="1"/>
      </LinearGradientBrush>
    </Border.BorderBrush>
    <Grid x:Name="Root" Opacity="0">
      <Grid.RenderTransform><TranslateTransform x:Name="RootShift" Y="10"/></Grid.RenderTransform>
      <Grid.RowDefinitions><RowDefinition Height="64"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>

      <!-- top bar: wordmark, step rail, window buttons -->
      <Grid Margin="26,0,12,0">
        <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Image x:Name="LogoImg" Width="24" Height="24" Margin="0,0,10,0" VerticalAlignment="Center"/>
          <TextBlock Text="B&#x2009;&#x039B;&#x2009;Z&#x2009;E" FontSize="16" FontWeight="SemiBold" VerticalAlignment="Center" FontFamily="Segoe UI Variable Display, Segoe UI"/>
        </StackPanel>
        <StackPanel Grid.Column="1" Orientation="Horizontal" HorizontalAlignment="Center" VerticalAlignment="Center">
          <RadioButton x:Name="NavOverview" GroupName="nav" Style="{StaticResource Step}" Tag="1" IsChecked="True" Content="Overview"/>
          <Rectangle Width="14" Height="1" Fill="#40FFFFFF" VerticalAlignment="Center" Margin="2,0"/>
          <RadioButton x:Name="NavDrivers" GroupName="nav" Style="{StaticResource Step}" Tag="2" Content="Drivers"/>
          <Rectangle Width="14" Height="1" Fill="#40FFFFFF" VerticalAlignment="Center" Margin="2,0"/>
          <RadioButton x:Name="NavApps" GroupName="nav" Style="{StaticResource Step}" Tag="3" Content="Apps"/>
          <Rectangle Width="14" Height="1" Fill="#40FFFFFF" VerticalAlignment="Center" Margin="2,0"/>
          <RadioButton x:Name="NavDebloat" GroupName="nav" Style="{StaticResource Step}" Tag="4" Content="Debloat"/>
          <Rectangle Width="14" Height="1" Fill="#40FFFFFF" VerticalAlignment="Center" Margin="2,0"/>
          <RadioButton x:Name="NavSettings" GroupName="nav" Style="{StaticResource Step}" Tag="5" Content="Settings"/>
          <Rectangle Width="14" Height="1" Fill="#40FFFFFF" VerticalAlignment="Center" Margin="2,0"/>
          <RadioButton x:Name="NavFinish" GroupName="nav" Style="{StaticResource Step}" Tag="6" Content="Finish"/>
        </StackPanel>
        <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="BtnMin" Style="{StaticResource WinBtn}" Content="&#xE921;" ToolTip="Minimise"/>
          <Button x:Name="BtnMax" Style="{StaticResource WinBtn}" Content="&#xE922;" ToolTip="Maximise"/>
          <Button x:Name="BtnX" Style="{StaticResource WinBtn}" Content="&#xE8BB;" ToolTip="Close"/>
        </StackPanel>
      </Grid>
      <Rectangle Height="1" Fill="#26FFFFFF" VerticalAlignment="Bottom" Margin="26,0"/>

      <!-- pages -->
      <Grid Grid.Row="1">
        <!-- row 0: update notice; row 1: the pages (set in code); row 2: the log drawer, which pushes the page up instead of covering it -->
        <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
        <Border x:Name="UpdateBanner" Grid.Row="0" Visibility="Collapsed" Margin="56,14,56,2" Padding="18,13" CornerRadius="8"
                BorderThickness="1" BorderBrush="#73B59CFF" Background="#407B5CFF">
          <Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <TextBlock x:Name="UpdateGlyph" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="20" Foreground="#E2D8FF"
                       VerticalAlignment="Center" Margin="0,0,16,0"/>
            <StackPanel Grid.Column="1" VerticalAlignment="Center">
              <TextBlock x:Name="UpdateTitle" FontSize="14.5" FontWeight="SemiBold"/>
              <TextBlock x:Name="UpdateText" FontSize="12.5" Foreground="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,3,0,0"/>
            </StackPanel>
            <Button x:Name="BtnUpdateClose" Grid.Column="2" Style="{StaticResource Link}" Content="Got it" VerticalAlignment="Center" Margin="16,0,0,0" Visibility="Collapsed"/>
          </Grid>
        </Border>
        <!-- 1 overview -->
        <ScrollViewer x:Name="PageOverview" VerticalScrollBarVisibility="Auto">
          <StackPanel Margin="56,34,56,24" MaxWidth="980">
            <TextBlock x:Name="HeroKicker" Text="THIS PC" Style="{StaticResource Kicker}"/>
            <TextBlock x:Name="HeroTitle" Text="Reading hardware..." Style="{StaticResource Display}" Margin="0,4,0,6"/>
            <TextBlock x:Name="HeroSub" Style="{StaticResource Lead}" Margin="0,0,0,26"/>
            <Border Style="{StaticResource Sheet}">
              <StackPanel x:Name="InfoGrid"/>
            </Border>
            <TextBlock Text="FIRMWARE" Style="{StaticResource Kicker}" Margin="4,8,0,10"/>
            <Border Style="{StaticResource Sheet}">
              <StackPanel>
                <Grid Margin="0,14,0,14">
                  <Grid.ColumnDefinitions><ColumnDefinition Width="170"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                  <TextBlock Text="BIOS" FontSize="14" FontWeight="SemiBold"/>
                  <StackPanel Grid.Column="1" Margin="0,0,16,0">
                    <TextBlock x:Name="BiosState" Text="Checking..." FontSize="14" TextWrapping="Wrap"/>
                    <TextBlock x:Name="BiosDetail" Style="{StaticResource Small}" Margin="0,3,0,0"/>
                    <Button x:Name="BtnBiosHelp" Style="{StaticResource Link}" Content="How to update the BIOS" HorizontalAlignment="Left" Margin="0,8,0,0" Visibility="Collapsed"/>
                    <TextBlock x:Name="BiosHelp" Style="{StaticResource Small}" Margin="0,10,0,0" Visibility="Collapsed" LineHeight="20"/>
                  </StackPanel>
                  <Button x:Name="BtnBiosDownload" Grid.Column="2" Style="{StaticResource Primary}" Content="Download" VerticalAlignment="Top" Visibility="Collapsed"/>
                </Grid>
              </StackPanel>
            </Border>
          </StackPanel>
        </ScrollViewer>

        <!-- 2 drivers -->
        <ScrollViewer x:Name="PageDrivers" Visibility="Collapsed" VerticalScrollBarVisibility="Auto">
          <StackPanel Margin="56,34,56,24" MaxWidth="980">
            <TextBlock Text="DRIVERS" Style="{StaticResource Kicker}"/>
            <TextBlock x:Name="DrvHeadline" Text="Checking devices..." Style="{StaticResource Display}" Margin="0,4,0,6"/>
            <TextBlock x:Name="DrvIntro" Style="{StaticResource Lead}" Margin="0,0,0,26"/>
            <Border Style="{StaticResource Sheet}" Padding="24,10">
              <StackPanel x:Name="DrvSteps"/>
            </Border>
            <StackPanel x:Name="OtherBox" Visibility="Collapsed">
              <TextBlock Text="OTHER DEVICES WITH PROBLEMS" Style="{StaticResource Kicker}" Margin="4,8,0,10"/>
              <Border Style="{StaticResource Sheet}" Padding="24,14">
                <StackPanel x:Name="OtherList"/>
              </Border>
            </StackPanel>
            <TextBlock Text="WINDOWS UPDATE" Style="{StaticResource Kicker}" Margin="4,8,0,10"/>
            <Border Style="{StaticResource Sheet}" Padding="24,16">
              <StackPanel>
                <Grid>
                  <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                  <TextBlock Text="Other matching drivers from Microsoft, for example for your mouse, keyboard or headset." Style="{StaticResource Small}" FontSize="13.5" Foreground="#F7F5FF" VerticalAlignment="Center" Margin="0,0,16,0"/>
                  <StackPanel Grid.Column="1" Orientation="Horizontal">
                    <Button x:Name="BtnWuSearch" Style="{StaticResource Ghost}" Content="Search"/>
                    <Button x:Name="BtnWuInstall" Style="{StaticResource Primary}" Content="Install selected" Margin="10,0,0,0" Visibility="Collapsed"/>
                  </StackPanel>
                </Grid>
                <StackPanel x:Name="WuList" Margin="0,10,0,0"/>
                <TextBlock x:Name="WuStatus" Style="{StaticResource Small}" Margin="0,6,0,0"/>
              </StackPanel>
            </Border>
          </StackPanel>
        </ScrollViewer>

        <!-- 3 apps -->
        <Grid x:Name="PageApps" Visibility="Collapsed">
          <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
          <ScrollViewer x:Name="AppsScroll" VerticalScrollBarVisibility="Auto">
            <StackPanel Margin="56,34,48,10" MaxWidth="1000">
              <TextBlock Text="APPS" Style="{StaticResource Kicker}"/>
              <TextBlock Text="Pick what you need." Style="{StaticResource Display}" Margin="0,4,0,6"/>
              <TextBlock x:Name="AppsSub" Text="Everything comes from the publisher via winget or the Microsoft Store, always in the latest version." Style="{StaticResource Lead}" Margin="0,0,0,10"/>
              <StackPanel x:Name="AppPanel"/>
              <!-- updates for everything already on the PC (winget upgrade), not only the apps above -->
              <TextBlock Text="UPDATES" Style="{StaticResource Kicker}" Margin="6,26,0,10"/>
              <Border Style="{StaticResource Sheet}" Padding="24,16" Margin="0,0,8,18">
                <StackPanel>
                  <Grid>
                    <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                    <TextBlock Text="Newer versions of apps that are already on this PC, including ones Baze didn't install (for example from the PC maker or installed by hand)." Style="{StaticResource Small}" FontSize="13.5" Foreground="#F7F5FF" VerticalAlignment="Center" Margin="0,0,16,0"/>
                    <StackPanel Grid.Column="1" Orientation="Horizontal">
                      <Button x:Name="BtnUpgPick" Style="{StaticResource Link}" Content="Select none" VerticalAlignment="Center" Margin="0,0,18,0" Visibility="Collapsed"/>
                      <Button x:Name="BtnUpgSearch" Style="{StaticResource Ghost}" Content="Search"/>
                      <Button x:Name="BtnUpgInstall" Style="{StaticResource Primary}" Content="Update all" Margin="10,0,0,0" Visibility="Collapsed"/>
                    </StackPanel>
                  </Grid>
                  <ProgressBar x:Name="UpgProgress" Height="5" Margin="0,14,0,0" Visibility="Collapsed"/>
                  <StackPanel x:Name="UpgList" Margin="0,6,0,0"/>
                  <TextBlock x:Name="UpgStatus" Text="Checked automatically as soon as winget is ready." Style="{StaticResource Small}" Margin="0,6,0,0"/>
                </StackPanel>
              </Border>
            </StackPanel>
          </ScrollViewer>
          <Grid Grid.Row="1" Margin="56,6,56,10">
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <TextBlock x:Name="SelCount" Text="Nothing selected" VerticalAlignment="Center" FontSize="13.5" Foreground="{StaticResource Muted}" MinWidth="160"/>
            <ProgressBar x:Name="AppProgress" Grid.Column="1" Height="5" Margin="12,0,24,0" Visibility="Hidden"/>
            <StackPanel Grid.Column="2" Orientation="Horizontal">
              <Button x:Name="BtnSelectNone" Style="{StaticResource Link}" Content="Clear" VerticalAlignment="Center" Margin="0,0,18,0"/>
              <Button x:Name="BtnInstall" Style="{StaticResource Primary}" Content="Install" IsEnabled="False"/>
            </StackPanel>
          </Grid>
        </Grid>

        <!-- 4 debloat -->
        <Grid x:Name="PageDebloat" Visibility="Collapsed">
          <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
          <ScrollViewer VerticalScrollBarVisibility="Auto">
            <StackPanel Margin="56,34,56,10" MaxWidth="980">
              <TextBlock Text="DEBLOAT" Style="{StaticResource Kicker}"/>
              <TextBlock Text="Remove what you don't need." Style="{StaticResource Display}" Margin="0,4,0,6"/>
              <TextBlock x:Name="DebSub" Text="Apps that came with Windows, each one optional. Only apps found on this PC are listed. Anything removed can be reinstalled from the Microsoft Store." Style="{StaticResource Lead}" Margin="0,0,0,10"/>
              <StackPanel x:Name="DebPanel">
                <TextBlock Text="Looking for preinstalled apps..." Style="{StaticResource Small}" Margin="4,16,0,0"/>
              </StackPanel>
              <TextBlock x:Name="DebKept" Style="{StaticResource Small}" Foreground="{StaticResource Faint}" Margin="4,6,0,10" LineHeight="19"/>
            </StackPanel>
          </ScrollViewer>
          <Grid Grid.Row="1" Margin="56,6,56,10">
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <TextBlock x:Name="DebCount" Text="Nothing selected" VerticalAlignment="Center" FontSize="13.5" Foreground="{StaticResource Muted}" MinWidth="160"/>
            <ProgressBar x:Name="DebProgress" Grid.Column="1" Height="5" Margin="12,0,24,0" Visibility="Hidden"/>
            <StackPanel Grid.Column="2" Orientation="Horizontal">
              <Button x:Name="BtnDebNone" Style="{StaticResource Link}" Content="Clear" VerticalAlignment="Center" Margin="0,0,18,0"/>
              <Button x:Name="BtnDebRemove" Style="{StaticResource Primary}" Content="Remove" IsEnabled="False"/>
            </StackPanel>
          </Grid>
        </Grid>

        <!-- 5 settings -->
        <Grid x:Name="PageSettings" Visibility="Collapsed">
          <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
          <ScrollViewer VerticalScrollBarVisibility="Auto">
            <StackPanel Margin="56,34,56,10" MaxWidth="980">
              <TextBlock Text="WINDOWS SETTINGS" Style="{StaticResource Kicker}"/>
              <TextBlock Text="A few sensible defaults." Style="{StaticResource Display}" Margin="0,4,0,6"/>
              <TextBlock Text="All optional and only for your user account. Switch a setting off again and apply to undo it. The exact registry value is listed under each item." Style="{StaticResource Lead}" Margin="0,0,0,26"/>
              <Border Style="{StaticResource Sheet}">
                <StackPanel x:Name="SetList"/>
              </Border>
            </StackPanel>
          </ScrollViewer>
          <Grid Grid.Row="1" Margin="56,6,56,10">
            <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <TextBlock x:Name="SetCount" VerticalAlignment="Center" FontSize="13.5" Foreground="{StaticResource Muted}"/>
            <StackPanel Grid.Column="1" Orientation="Horizontal">
              <Button x:Name="BtnExplorer" Style="{StaticResource Link}" Content="Restart Explorer" VerticalAlignment="Center" Margin="0,0,18,0" Visibility="Collapsed"
                      ToolTip="Restarts the taskbar and File Explorer so the changes show up right away. Open Explorer windows will close."/>
              <Button x:Name="BtnSetApply" Style="{StaticResource Primary}" Content="Apply"/>
            </StackPanel>
          </Grid>
        </Grid>

        <!-- 6 finish -->
        <ScrollViewer x:Name="PageFinish" Visibility="Collapsed" VerticalScrollBarVisibility="Auto">
          <StackPanel Margin="56,34,56,24" MaxWidth="980">
            <TextBlock Text="FINISH" Style="{StaticResource Kicker}"/>
            <TextBlock x:Name="FinishHeadline" Text="Here's what happened." Style="{StaticResource Display}" Margin="0,4,0,26"/>
            <Border Style="{StaticResource Sheet}" Padding="24,16">
              <StackPanel x:Name="FinishList"/>
            </Border>
            <Grid Margin="0,4,0,0">
              <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="18"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
              <Border Style="{StaticResource Sheet}" Padding="24,18">
                <StackPanel>
                  <TextBlock Text="Report" FontSize="15" FontWeight="SemiBold"/>
                  <TextBlock Text="One page with your system, drivers, apps, removed apps, settings and the full log." Style="{StaticResource Small}" Margin="0,4,0,14"/>
                  <Button x:Name="BtnReport" Style="{StaticResource Ghost}" Content="Save to desktop" HorizontalAlignment="Left"/>
                  <TextBlock x:Name="ReportState" Style="{StaticResource Small}" Margin="0,8,0,0"/>
                </StackPanel>
              </Border>
              <Border Grid.Column="2" Style="{StaticResource Sheet}" Padding="24,18">
                <StackPanel>
                  <TextBlock Text="Clean up" FontSize="15" FontWeight="SemiBold"/>
                  <TextBlock x:Name="RemovalInfo" Style="{StaticResource Small}" Margin="0,4,0,10"/>
                  <CheckBox x:Name="ChkDeleteSelf" Style="{StaticResource Switch}" Margin="0,4" Visibility="Collapsed"/>
                  <CheckBox x:Name="ChkReboot" Style="{StaticResource Switch}" Margin="0,4">
                    <TextBlock Text="Restart afterwards" FontSize="13.5"/>
                  </CheckBox>
                  <StackPanel Orientation="Horizontal" Margin="0,14,0,0">
                    <Button x:Name="BtnRemove" Style="{StaticResource Danger}" Content="Remove Baze" Margin="0,0,14,0"/>
                    <Button x:Name="BtnClose" Style="{StaticResource Link}" Content="Just close" VerticalAlignment="Center"/>
                  </StackPanel>
                </StackPanel>
              </Border>
            </Grid>
          </StackPanel>
        </ScrollViewer>

        <!-- log drawer, opens above the status line -->
        <Border x:Name="LogDrawer" Grid.Row="2" Style="{StaticResource Sheet}" Margin="26,4,26,8" Padding="18,12" Height="170" Visibility="Collapsed">
          <TextBox x:Name="LogBox" IsReadOnly="True" Background="Transparent" BorderThickness="0"
                   Foreground="#DCD6F2" FontFamily="Cascadia Mono, Consolas" FontSize="11.5" VerticalScrollBarVisibility="Auto"
                   HorizontalScrollBarVisibility="Disabled" TextWrapping="Wrap"/>
        </Border>
      </Grid>

      <!-- status line -->
      <Grid Grid.Row="2" Margin="28,0,26,14" Height="28">
        <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Ellipse x:Name="ActDot" Width="7" Height="7" Fill="#6EE7A8" Margin="0,0,10,0" VerticalAlignment="Center"/>
          <TextBlock x:Name="ActNow" Text="Ready" FontSize="12.5" Foreground="{StaticResource Muted}" VerticalAlignment="Center" TextTrimming="CharacterEllipsis" MaxWidth="760"/>
        </StackPanel>
        <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
          <TextBlock x:Name="ModeText" FontSize="12" Foreground="{StaticResource Faint}" VerticalAlignment="Center" Margin="0,0,18,0"/>
          <Button x:Name="BtnLogToggle" Style="{StaticResource Link}" Content="Show log"/>
        </StackPanel>
      </Grid>
    </Grid>
  </Border>
</Window>
'@

function New-FsWindow {
  [xml]$x = $Xaml
  $w = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $x))
  $map = @{}
  foreach ($n in $x.SelectNodes("//*[@*[local-name()='Name']]")) {
    $name = $n.Attributes | Where-Object { $_.LocalName -eq 'Name' } | Select-Object -First 1 -ExpandProperty Value
    $map[$name] = $w.FindName($name)
  }
  return @{ Window = $w; Ui = $map }
}

# ================================================================= self test
if ($SelfTest) {
  $Q = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
  . $FsLib
  $r = New-FsWindow
  "UI:        OK ($($r.Ui.Count) named elements)"
  $apps = @((Get-Content (Join-Path $AppRoot 'apps.json') -Raw -Encoding UTF8 | ConvertFrom-Json) | ForEach-Object { $_ })
  "Apps:      $($apps.Count), logos: $(@(Get-ChildItem $IconDir -Filter *.png -ErrorAction SilentlyContinue).Count)"
  $wg = Get-FsWingetPath
  "winget:    $wg"
  # the update list is read from winget's text table: check the reader on a known sample first
  $fmt = '{0,-22}{1,-26}{2,-10}{3,-11}{4}'
  $sample = @("`r   - `r", ($fmt -f 'Name', 'Id', 'Version', 'Available', 'Source'), ('-' * 74),
    ($fmt -f 'Mozilla Firefox (x64)', 'Mozilla.Firefox', '120.0', '121.0', 'winget'),
    ($fmt -f "Some Very Long App N$([char]0x2026)", "Vendor.SomeVeryLongApp$([char]0x2026)", '1.0', '2.0', 'winget'),
    '2 upgrades available.', '', 'The following packages have an upgrade available, but require explicit targeting for upgrade:')
  $t = @(ConvertFrom-FsUpgradeTable $sample)
  $parseOk = $t.Count -eq 2 -and $t[0].Name -eq 'Mozilla Firefox (x64)' -and $t[0].Id -eq 'Mozilla.Firefox' -and $t[0].Available -eq '121.0' -and $t[0].Source -eq 'winget' -and -not $t[0].Truncated -and $t[1].Truncated
  "Upgrades:  table reader $(if ($parseOk) { 'OK' } else { 'FAILED' })"
  if ($wg) {
    try {
      $u = Get-FsUpgrades $wg $WorkDir
      "           $(@($u.List).Count) update(s) available (winget exit code $($u.Code))"
      foreach ($p in $u.List) { "           $($p.Name) | $($p.Id) | $($p.Version) -> $($p.Available) | $($p.Source)$(if ($p.Truncated) { ' | ID cut off' })" }
    } catch { "           failed: $($_.Exception.Message)" }
  }
  $bloat = Get-FsBloat $BloatList
  "Debloat:   $($bloat.Count) of $($BloatList.Count) on this PC" + $(if ($bloat.Count) { ': ' + (@($BloatList | Where-Object { $bloat.ContainsKey($_.Key) } | ForEach-Object { $_.Title }) -join ', ') } else { '' })
  "Mode:      admin=$IsAdmin  programdata-copy=$IsInstalledCopy  removable=$IsRemovable"
  $sys = Get-FsSystemInfo
  ''; $sys | Format-List Board, BoardSlug, MsiBoardId, BiosVersion, Cpu, CpuVendor, MainGpu, Ram, Os
  if ($BoardSources -contains $sys.BoardVendor) {
    $b = Get-FsBoardBios $sys
    "$($b.Source) BIOS: $($b.Version) from $($b.Date), $($b.Size), SHA-256: $([bool]$b.Sha256), compared with installed: $(Compare-FsBios $sys $b)" }
  $plan = Get-FsDriverPlan $sys
  ''; 'Driver plan:'
  foreach ($s in $plan.Steps) {
    "  [$($s.State)] $($s.Title) - $($s.Installed)"
    foreach ($p in $s.Packages) { "       package: $($p.Title) | $($p.Size) | $($p.Date) | SHA-256: $([bool]$p.Sha256)" }
    if ($s.LinkUrl) { "       link: $($s.LinkText) -> $($s.LinkUrl)" }
  }
  "Other problem devices: $(@($plan.Other).Count)"
  return
}

# ================================================================= main window
$created = New-FsWindow
$window  = $created.Window
$ui      = $created.Ui

$BC = New-Object Windows.Media.BrushConverter
function Br([string]$Hex) { $BC.ConvertFromString($Hex) }
function Th([double]$l, [double]$t, [double]$r, [double]$b) { New-Object Windows.Thickness($l, $t, $r, $b) }
function New-Text([string]$Text, [double]$Size = 13, [string]$Color = '#F7F5FF', [switch]$Bold, [switch]$Wrap) {
  $t = New-Object Windows.Controls.TextBlock
  $t.Text = $Text; $t.FontSize = $Size; $t.Foreground = (Br $Color)
  if ($Bold) { $t.FontWeight = [Windows.FontWeights]::SemiBold }
  if ($Wrap) { $t.TextWrapping = 'Wrap' }
  $t
}
function New-Hair { $r = New-Object Windows.Shapes.Rectangle; $r.Height = 1; $r.Fill = Br '#2EFFFFFF'; $r }
function New-Glyph([string]$Text, [double]$Height, [string]$Font = 'Segoe UI') {
  # Text turned into a shape and centred on its actual outline. Plain text centring is off by a pixel or two
  # in small circles because of the font's built-in spacing above and below the letters.
  $tf = [Windows.Media.Typeface]::new([Windows.Media.FontFamily]::new($Font), [Windows.FontStyles]::Normal, [Windows.FontWeights]::SemiBold, [Windows.FontStretches]::Normal)
  $ft = [Windows.Media.FormattedText]::new($Text, [Globalization.CultureInfo]::InvariantCulture, [Windows.FlowDirection]::LeftToRight, $tf, 64.0, [Windows.Media.Brushes]::White, 1.0)
  $p = New-Object Windows.Shapes.Path
  $p.Data = $ft.BuildGeometry([Windows.Point]::new(0, 0))
  $p.Stretch = 'Uniform'; $p.Height = $Height
  $p.HorizontalAlignment = 'Center'; $p.VerticalAlignment = 'Center'
  $p
}
function New-Btn([string]$Text, [string]$Style = 'Primary') {
  $b = New-Object Windows.Controls.Button
  $b.Content = $Text; $b.Style = $window.FindResource($Style)
  $b
}
function New-Tag([string]$Text, [string]$Fg) {
  # small status label: a coloured dot plus text, no box
  $sp = New-Object Windows.Controls.StackPanel; $sp.Orientation = 'Horizontal'; $sp.Margin = Th 12 0 0 0; $sp.VerticalAlignment = 'Center'
  $d = New-Object Windows.Shapes.Ellipse; $d.Width = 6; $d.Height = 6; $d.Fill = Br $Fg; $d.Margin = Th 0 1 6 0; $d.VerticalAlignment = 'Center'
  [void]$sp.Children.Add($d); [void]$sp.Children.Add((New-Text $Text 12 $Fg))
  $sp
}
function Open-Url([string]$Url) { if ($Url) { Write-FsLog "Opening in browser: $Url"; Start-Process explorer.exe $Url } }

$C_OK = '#6EE7A8'; $C_WARN = '#F6C453'; $C_BAD = '#FF8A9A'; $C_MUTED = '#D2CCEC'; $C_FAINT = '#A9A2CC'

$Queue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
$Jobs  = New-Object System.Collections.ArrayList
$Cards = @{}
$script:WingetPath  = $null
$script:SysInfo     = $null
$script:Plan        = $null
$script:BiosLatest  = $null
$script:BiosState   = $null
$script:AppsRunning = $false
$script:UpgRunning  = $false
$script:UpgScanning = $false
$script:UpgScanned  = $false
$script:UpgUi       = @{}
$script:UpgOrder    = New-Object System.Collections.ArrayList   # IDs in the order of the list
$script:UpgRun      = @{ Ok = 0; Fail = 0 }
$script:DrvRunning  = $false
$script:WuChecks    = @()
$script:PkgUi       = @{}
$script:SetUi       = @{}
$script:Result = @{ AppsOk = (New-Object System.Collections.ArrayList); AppsFail = (New-Object System.Collections.ArrayList)
                    Drivers = (New-Object System.Collections.ArrayList); WuOk = 0; WuFail = 0
                    UpgOk = (New-Object System.Collections.ArrayList); UpgFail = (New-Object System.Collections.ArrayList)
                    Reverted = (New-Object System.Collections.ArrayList); Reboot = $false
                    Removed = (New-Object System.Collections.ArrayList); RemoveFail = (New-Object System.Collections.ArrayList) }
$script:DebFound    = $null   # key -> packages found on this PC (from the last scan)
$script:DebUi       = @{}
$script:DebRemoved  = @{}     # keys removed in this session
$script:DebRunning  = $false

function Show-Log([bool]$Open) {
  $ui.LogDrawer.Visibility = $(if ($Open) { 'Visible' } else { 'Collapsed' })
  $ui.BtnLogToggle.Content = $(if ($Open) { 'Hide log' } else { 'Show log' })
}

function Start-FsJob([string]$Name, [scriptblock]$Code, $Arg) {
  $rs = [runspacefactory]::CreateRunspace()
  $rs.ApartmentState = 'STA'
  $rs.Open()
  $rs.SessionStateProxy.SetVariable('Q', $Queue)
  $rs.SessionStateProxy.SetVariable('Arg', $Arg)
  $rs.SessionStateProxy.SetVariable('WorkDir', $WorkDir)
  $ps = [powershell]::Create()
  $ps.Runspace = $rs
  [void]$ps.AddScript($FsLib.ToString() + "`n" + $Code.ToString())
  [void]$Jobs.Add(@{ Name = $Name; PS = $ps; RS = $rs; Handle = $ps.BeginInvoke() })
  Write-FsLog "Start: $Name" -FileOnly
  # anything that changes the PC opens the log, so every step stays visible
  if ($Name -in 'apps', 'debloat', 'app-upgrade', 'drv-install', 'wu-install', 'settings', 'bios-dl') { Show-Log $true }
}
function Test-FsJob([string]$Name) { @($Jobs | Where-Object { $_.Name -eq $Name }).Count -gt 0 }

# ---------------------------------------------------------------- overview
function Add-SpecRow([string]$Label, [string]$Value, [string]$Note, [bool]$Last) {
  $g = New-Object Windows.Controls.Grid; $g.Margin = Th 0 13 0 13
  $c0 = New-Object Windows.Controls.ColumnDefinition; $c0.Width = New-Object Windows.GridLength(170)
  $c1 = New-Object Windows.Controls.ColumnDefinition
  $g.ColumnDefinitions.Add($c0); $g.ColumnDefinitions.Add($c1)
  [void]$g.Children.Add((New-Text $Label 13.5 $C_FAINT))
  $sp = New-Object Windows.Controls.StackPanel; [Windows.Controls.Grid]::SetColumn($sp, 1)
  [void]$sp.Children.Add((New-Text $Value 14 '#FFFFFF' -Wrap))
  if ($Note) { $n = New-Text $Note 12.5 $C_WARN -Wrap; $n.Margin = Th 0 3 0 0; [void]$sp.Children.Add($n) }
  [void]$g.Children.Add($sp)
  [void]$ui.InfoGrid.Children.Add($g)
  if (-not $Last) { [void]$ui.InfoGrid.Children.Add((New-Hair)) }
}

function Show-SysInfo($i) {
  $script:SysInfo = $i
  $ui.HeroTitle.Text = $i.Board
  $ui.HeroSub.Text = (@($i.Cpu, $i.MainGpu, $i.RamShort) | Where-Object { $_ }) -join '   /   '
  $ui.InfoGrid.Children.Clear()
  Start-FsFade $ui.InfoGrid 0.25 1 300; Start-FsFade $ui.HeroTitle 0.25 1 300; Start-FsFade $ui.HeroSub 0 1 300
  Add-SpecRow 'Motherboard' $i.Board $null $false
  Add-SpecRow 'BIOS' $i.Bios $null $false
  Add-SpecRow 'Processor' $i.Cpu $null $false
  Add-SpecRow 'Graphics' ($i.Gpu -replace "`n", ', ') $i.GpuNote $false
  Add-SpecRow 'Memory' $i.Ram $i.RamNote $false
  Add-SpecRow 'Windows' $i.Os $null $true
  Write-FsLog "System: $($i.Board) | BIOS $($i.Bios) | $($i.Cpu) | $($i.Ram)"
  Start-FsJob 'drivers' $JobDrivers $i
}

$BiosHelpText = @{
  'ASUS' = @'
1.  Format a USB stick as FAT32 (right-click it in File Explorer > Format > FAT32).
2.  Copy the .CAP file from the opened folder to the root of the stick.
3.  Restart the PC and press Delete during start-up to open the BIOS.
4.  Press F7 for Advanced Mode, open the Tool tab, choose ASUS EZ Flash 3 and pick the file on the stick.
5.  Don't turn the PC off during the update. It restarts a few times on its own.
6.  The update resets all BIOS settings, so turn EXPO/DOCP for your memory back on afterwards.
'@
  'MSI' = @'
1.  Format a USB stick as FAT32 (right-click it in File Explorer > Format > FAT32).
2.  Copy the BIOS file from the opened folder to the root of the stick. It's named like E7D75AMS.1R3 (not the .txt file).
3.  Restart the PC and press Delete during start-up to open the BIOS.
4.  Click M-FLASH, confirm the restart into flash mode, then pick the file on the stick.
5.  Don't turn the PC off during the update. It restarts on its own when it's done.
6.  The update resets all BIOS settings, so turn EXPO/XMP for your memory back on afterwards.
'@
}

function Show-Bios($m) {
  $i = $script:SysInfo
  if ($m.Error -or -not $m.Latest) {
    $ui.BiosState.Text = "Version $($i.BiosVersion)"
    $ui.BiosDetail.Text = $(if ($m.Error) { $m.Error } else { 'No data from the manufacturer.' })
    return
  }
  $l = $m.Latest
  $script:BiosLatest = $l
  $script:BiosState = $m.State
  $ui.BiosHelp.Text = $BiosHelpText[$l.Source]
  if ($script:BiosState -eq 'newer') {
    $ui.BiosState.Text = "Update available: $($i.BiosVersion) to $($l.Version)"
    $ui.BiosState.Foreground = Br $C_WARN
    $ui.BiosDetail.Text = "Released $($l.Date), $($l.Size). Usually improves stability and memory compatibility. The file is checked against its SHA-256 hash before it's unpacked."
    $ui.BtnBiosDownload.Visibility = 'Visible'
    $ui.BtnBiosHelp.Visibility = 'Visible'
    Write-FsLog "BIOS: installed $($i.BiosVersion), $($l.Source) has $($l.Version) from $($l.Date)."
  } elseif ($script:BiosState -eq 'same') {
    $ui.BiosState.Text = "Up to date (version $($i.BiosVersion))"
    $ui.BiosState.Foreground = Br $C_OK
    $ui.BiosDetail.Text = "Latest from $($l.Source): $($l.Version), released $($l.Date)."
  } else {
    # can't tell the two versions apart reliably: show both and let the user decide
    $ui.BiosState.Text = "Version $($i.BiosVersion)"
    $ui.BiosDetail.Text = "Latest from $($l.Source): $($l.Version), released $($l.Date), $($l.Size). Baze can't compare this with the installed version, so check which one is newer before updating."
    $ui.BtnBiosDownload.Visibility = 'Visible'
    $ui.BtnBiosHelp.Visibility = 'Visible'
    Write-FsLog "BIOS: installed $($i.BiosVersion), $($l.Source) has $($l.Version) from $($l.Date) (not comparable)."
  }
}

# ---------------------------------------------------------------- drivers (timeline)
function Show-Drivers($plan) {
  $script:Plan = $plan
  $ui.DrvSteps.Children.Clear()
  $script:PkgUi = @{}
  $steps = @($plan.Steps)
  $open = @($steps | Where-Object { $_.State -ne 'ok' }).Count
  $ui.DrvHeadline.Text = if ($open -eq 0) { 'All set.' } elseif ($open -eq 1) { '1 thing left to do.' } else { "$open things left to do." }
  $intro = if ($open -eq 0) { 'Every important driver is installed.' } else { 'Work from top to bottom; the order matters.' }
  if ($plan.Source) { $intro += " Packages come straight from $($plan.Source) and are checked against their SHA-256 hash before they run." }
  elseif ($plan.SourceError) { $intro += " ($($script:SysInfo.BoardVendor) lookup failed: $($plan.SourceError))" }
  else { $intro += " There's no direct download for your board yet, so the buttons open the manufacturer's driver page." }
  $ui.DrvIntro.Text = $intro

  $n = 0
  foreach ($s in $steps) {
    $n++
    $last = $n -eq $steps.Count
    $row = New-Object Windows.Controls.Grid
    $c0 = New-Object Windows.Controls.ColumnDefinition; $c0.Width = New-Object Windows.GridLength(48)
    $c1 = New-Object Windows.Controls.ColumnDefinition
    $c2 = New-Object Windows.Controls.ColumnDefinition; $c2.Width = [Windows.GridLength]::Auto
    $row.ColumnDefinitions.Add($c0); $row.ColumnDefinitions.Add($c1); $row.ColumnDefinitions.Add($c2)

    # timeline: a dot per step, joined by a thin line
    $rail = New-Object Windows.Controls.Grid
    if (-not $last) {
      $line = New-Object Windows.Shapes.Rectangle; $line.Width = 1; $line.Fill = Br '#40FFFFFF'; $line.HorizontalAlignment = 'Left'; $line.Margin = Th 13 51 0 0   # starts below the circle (top 18 + 27 + gap)
      [void]$rail.Children.Add($line)
    }
    $dot = New-Object Windows.Controls.Border
    $dot.Width = 27; $dot.Height = 27; $dot.CornerRadius = New-Object Windows.CornerRadius(14); $dot.VerticalAlignment = 'Top'; $dot.HorizontalAlignment = 'Left'
    $dot.BorderThickness = Th 1 1 1 1; $dot.Margin = Th 0 18 0 0
    if ($s.State -eq 'ok') {
      $dot.Background = Br '#2E6EE7A8'; $dot.BorderBrush = Br '#996EE7A8'
      $t = New-Glyph ([string][char]0xE73E) 8.5 'Segoe Fluent Icons, Segoe MDL2 Assets'; $t.Fill = Br $C_OK
    } else {
      $dot.Background = $window.FindResource('Accent'); $dot.BorderBrush = Br '#99FFFFFF'
      $t = New-Glyph "$n" 9.5; $t.Fill = Br '#FFFFFF'
    }
    $dot.Child = $t
    [void]$rail.Children.Add($dot)
    [void]$row.Children.Add($rail)

    $sp = New-Object Windows.Controls.StackPanel; $sp.Margin = Th 0 18 0 18
    [Windows.Controls.Grid]::SetColumn($sp, 1)
    $head = New-Object Windows.Controls.WrapPanel
    [void]$head.Children.Add((New-Text $s.Title 15.5 '#FFFFFF' -Bold))
    switch ($s.State) {
      'ok'      { [void]$head.Children.Add((New-Tag 'Done' $C_OK)) }
      'generic' { [void]$head.Children.Add((New-Tag 'Generic Windows driver' $C_WARN)) }
      default   { [void]$head.Children.Add((New-Tag 'Driver missing' $C_BAD)) }
    }
    [void]$sp.Children.Add($head)
    $why = New-Text $s.Why 13 $C_MUTED -Wrap; $why.Margin = Th 0 5 0 0; [void]$sp.Children.Add($why)
    $meta = @()
    if (@($s.Devices).Count) { $meta += (@($s.Devices) -join ', ') }
    if ($s.Installed) { $meta += $s.Installed }
    if ($meta.Count) { $mt = New-Text ($meta -join "`n") 12 $C_FAINT -Wrap; $mt.Margin = Th 0 6 0 0; [void]$sp.Children.Add($mt) }

    foreach ($p in @($s.Packages)) {
      $pg = New-Object Windows.Controls.Grid; $pg.Margin = Th 0 12 0 0
      $pc0 = New-Object Windows.Controls.ColumnDefinition; $pc1 = New-Object Windows.Controls.ColumnDefinition; $pc1.Width = [Windows.GridLength]::Auto
      $pg.ColumnDefinitions.Add($pc0); $pg.ColumnDefinitions.Add($pc1)
      $bar = New-Object Windows.Controls.Border; $bar.BorderBrush = Br '#5CFFFFFF'; $bar.BorderThickness = Th 2 0 0 0; $bar.Padding = Th 12 2 0 2
      $bsp = New-Object Windows.Controls.StackPanel
      [void]$bsp.Children.Add((New-Text $p.Title 13 '#FFFFFF' -Wrap))
      $shaTxt = if ($p.Sha256) { 'hash checked before it runs' } else { 'no hash provided' }
      [void]$bsp.Children.Add((New-Text "$($p.Source)  /  version $($p.Version)  /  $($p.Size)  /  $($p.Date)  /  $shaTxt" 11.5 $C_FAINT -Wrap))
      $det = New-Text "Source: $($p.Url)`nSHA-256: $(if ($p.Sha256) { $p.Sha256 } else { '-' })" 11 $C_FAINT -Wrap
      $det.FontFamily = New-Object Windows.Media.FontFamily('Cascadia Mono, Consolas'); $det.Margin = Th 0 6 0 0; $det.Visibility = 'Collapsed'
      $lnk = New-Btn 'Details' 'Link'; $lnk.Margin = Th 0 5 0 0; $lnk.HorizontalAlignment = 'Left'; $lnk.FontSize = 11.5; $lnk.Tag = $det
      $lnk.Add_Click({ $d = $this.Tag; if ($d.Visibility -eq 'Visible') { $d.Visibility = 'Collapsed' } else { $d.Visibility = 'Visible' } })
      [void]$bsp.Children.Add($lnk); [void]$bsp.Children.Add($det)
      $stt = New-Text '' 12 '#DCD3FF' -Wrap; $stt.Margin = Th 0 6 0 0; $stt.Visibility = 'Collapsed'
      [void]$bsp.Children.Add($stt)
      $bar.Child = $bsp
      [void]$pg.Children.Add($bar)
      $btn = if ($s.State -eq 'ok') { New-Btn 'Reinstall' 'Ghost' } else { New-Btn 'Install' 'Primary' }
      $btn.VerticalAlignment = 'Center'; $btn.Margin = Th 16 0 0 0
      [Windows.Controls.Grid]::SetColumn($btn, 1)
      $btn.IsEnabled = $IsAdmin -and -not $script:DrvRunning
      if (-not $IsAdmin) { $btn.ToolTip = 'Start Baze with administrator rights (Baze.exe) to install drivers.' }
      $btn.Tag = @{ Key = $s.Key; Pkg = $p }
      $btn.Add_Click({
        $t = $this.Tag
        $script:DrvRunning = $true
        foreach ($u in $script:PkgUi.Values) { $u.Button.IsEnabled = $false }
        $u = $script:PkgUi["$($t.Key)|$($t.Pkg.FileName)"]; $u.Status.Visibility = 'Visible'; $u.Status.Text = 'Starting...'
        Start-FsJob 'drv-install' $JobDriverInstall @{ Key = $t.Key; Pkg = $t.Pkg }
      })
      [void]$pg.Children.Add($btn)
      [void]$sp.Children.Add($pg)
      $script:PkgUi["$($s.Key)|$($p.FileName)"] = @{ Button = $btn; Status = $stt }
    }
    [void]$row.Children.Add($sp)

    if ($s.LinkUrl) {
      $lb = New-Btn $s.LinkText 'Ghost'; $lb.VerticalAlignment = 'Top'; $lb.Margin = Th 16 18 0 0; $lb.Tag = $s.LinkUrl
      $lb.ToolTip = $s.LinkUrl
      $lb.Add_Click({ Open-Url $this.Tag })
      [Windows.Controls.Grid]::SetColumn($lb, 2)
      [void]$row.Children.Add($lb)
    }
    [void]$ui.DrvSteps.Children.Add($row)
  }

  $ui.OtherList.Children.Clear()
  $other = @($plan.Other)
  $ui.OtherBox.Visibility = $(if ($other.Count) { 'Visible' } else { 'Collapsed' })
  foreach ($d in $other) {
    $sp = New-Object Windows.Controls.StackPanel; $sp.Margin = Th 0 0 0 10
    [void]$sp.Children.Add((New-Text $d.Name 14 '#FFFFFF' -Bold))
    [void]$sp.Children.Add((New-Text "Chip: $($d.Vendor)  /  $($d.Problem)" 12 $C_MUTED -Wrap))
    $sp.ToolTip = $d.InstanceId
    [void]$ui.OtherList.Children.Add($sp)
  }
}

function Show-WuResult($m) {
  $ui.WuList.Children.Clear()
  $script:WuChecks = @()
  $ui.BtnWuSearch.IsEnabled = $true
  $ui.BtnWuSearch.Content = 'Search again'
  if ($m.Error) { $ui.WuStatus.Text = $m.Error; $ui.WuStatus.Foreground = Br $C_BAD; return }
  $list = @($m.Data)
  if ($list.Count -eq 0) {
    $ui.WuStatus.Text = 'Nothing else to install from Windows Update.'
    $ui.WuStatus.Foreground = Br $C_OK
    $ui.BtnWuInstall.Visibility = 'Collapsed'
    return
  }
  foreach ($u in $list) {
    $cb = New-Object Windows.Controls.CheckBox
    $cb.Style = $window.FindResource('Switch'); $cb.Margin = Th 0 6 0 6
    $cb.Content = New-Text "$($u.Title)   ($($u.SizeMB) MB)" 13 '#F7F5FF' -Wrap
    $cb.Tag = $u.Id
    $cb.IsChecked = $true
    [void]$ui.WuList.Children.Add($cb)
    $script:WuChecks += $cb
  }
  $ui.WuStatus.Text = "Found $($list.Count) driver(s)."
  $ui.WuStatus.Foreground = Br $C_MUTED
  $ui.BtnWuInstall.Visibility = 'Visible'
  $ui.BtnWuInstall.IsEnabled = $IsAdmin
  if (-not $IsAdmin) { $ui.WuStatus.Text += ' Installing needs administrator rights.' }
}

# ---------------------------------------------------------------- apps (logo grid)
$CatOrder = @('Browsers', 'Chat', 'Gaming', 'Peripherals', 'Music & video', 'Productivity', 'Tools')

function Update-SelCount {
  $n = @($Cards.Values | Where-Object { $_.Toggle.IsChecked -and $_.Toggle.IsEnabled }).Count
  $ui.SelCount.Text = if ($n -eq 0) { 'Nothing selected' } elseif ($n -eq 1) { '1 app selected' } else { "$n apps selected" }
  $ui.BtnInstall.Content = if ($n -gt 1) { "Install $n apps" } else { 'Install' }
  # installs and updates never run at the same time: Windows Installer handles one setup at a time
  $ui.BtnInstall.IsEnabled = ($n -gt 0 -and $script:WingetPath -and $IsAdmin -and -not $script:AppsRunning -and -not $script:UpgRunning)
  $ui.BtnSelectNone.IsEnabled = ($n -gt 0 -and -not $script:AppsRunning)
}

function Set-CardStatus($Card, [string]$Text, [string]$Color) {
  $Card.Status.Text = $Text
  $Card.Status.Foreground = Br $Color
}

function Get-FsIcon([string]$Id) {
  $f = Join-Path $IconDir (($Id -replace '[^\w\.-]', '_') + '.png')
  if (-not (Test-Path $f)) { return $null }
  try {
    $bi = New-Object Windows.Media.Imaging.BitmapImage
    $bi.BeginInit(); $bi.UriSource = New-Object Uri($f); $bi.CacheOption = 'OnLoad'; $bi.EndInit(); $bi.Freeze()
    $bi
  } catch { $null }
}

function Build-AppCards {
  $apps = @((Get-Content (Join-Path $AppRoot 'apps.json') -Raw -Encoding UTF8 | ConvertFrom-Json) | ForEach-Object { $_ })
  $cats = @($CatOrder) + @($apps | ForEach-Object { $_.Category } | Where-Object { $CatOrder -notcontains $_ } | Select-Object -Unique)
  foreach ($cat in $cats) {
    $inCat = @($apps | Where-Object { $_.Category -eq $cat })
    if ($inCat.Count -eq 0) { continue }
    $h = New-Text $cat.ToUpper() 11.5 $C_FAINT -Bold
    $h.Margin = Th 6 22 0 6
    [void]$ui.AppPanel.Children.Add($h)
    $wp = New-Object Windows.Controls.WrapPanel
    foreach ($a in $inCat) {
      $tb = New-Object Windows.Controls.Primitives.ToggleButton
      $tb.Style = $window.FindResource('AppTile')
      $tb.Tag = $a.Id
      $col = New-Object Windows.Controls.StackPanel; $col.HorizontalAlignment = 'Center'
      $icon = Get-FsIcon $a.Id
      if ($icon) {
        $img = New-Object Windows.Controls.Image
        $img.Source = $icon; $img.Width = 44; $img.Height = 44; $img.HorizontalAlignment = 'Center'
        [Windows.Media.RenderOptions]::SetBitmapScalingMode($img, 'HighQuality')
        [void]$col.Children.Add($img)
      } else {
        $mono = New-Text ($a.Name.Substring(0, 2)) 18 '#FFFFFF' -Bold; $mono.HorizontalAlignment = 'Center'; $mono.Height = 44; $mono.Padding = Th 0 10 0 0
        [void]$col.Children.Add($mono)
      }
      $name = New-Text $a.Name 12.5 '#FFFFFF' -Bold
      $name.HorizontalAlignment = 'Center'; $name.TextAlignment = 'Center'; $name.MaxWidth = 112; $name.TextTrimming = 'CharacterEllipsis'; $name.Margin = Th 0 10 0 0
      $initial = if ($a.Sub) { $a.Sub } elseif ($a.Source -eq 'msstore') { 'Microsoft Store' } else { '' }
      $status = New-Text $initial 10.5 $C_FAINT
      $status.HorizontalAlignment = 'Center'; $status.TextAlignment = 'Center'; $status.MaxWidth = 116; $status.TextTrimming = 'CharacterEllipsis'; $status.Margin = Th 0 1 0 0
      [void]$col.Children.Add($name); [void]$col.Children.Add($status)
      $tb.Content = $col
      $srcText = if ($a.Source -eq 'msstore') { 'Microsoft Store' } else { "winget (Microsoft's package repository)" }
      $tip = "$($a.Name)`nSource: $srcText`nPackage ID: $($a.Id)`nAlways installs the latest version from the publisher."
      if ($a.Note) { $tip += "`n`n$($a.Note)" }
      $tb.ToolTip = $tip
      $tb.Add_Checked({ Update-SelCount })
      $tb.Add_Unchecked({ Update-SelCount })
      [void]$wp.Children.Add($tb)
      $Cards[$a.Id] = @{ Toggle = $tb; Status = $status; App = $a }
    }
    [void]$ui.AppPanel.Children.Add($wp)
  }
}

function Set-AppState($m) {
  $c = $Cards[$m.Id]
  if (-not $c) { return }
  $name = $c.App.Name
  switch ($m.State) {
    'running'   { Set-CardStatus $c 'Installing...' '#DCD3FF'; return }
    'ok'        { Set-CardStatus $c 'Installed' $C_OK; [void]$script:Result.AppsOk.Add($name) }
    'ok-reboot' { Set-CardStatus $c 'Restart needed' $C_OK; [void]$script:Result.AppsOk.Add($name); $script:Result.Reboot = $true }
    'already'   { Set-CardStatus $c 'Already installed' $C_OK; [void]$script:Result.AppsOk.Add($name) }
    'notfound'  { Set-CardStatus $c 'Not found' $C_BAD; [void]$script:Result.AppsFail.Add($name) }
    default     { Set-CardStatus $c "Failed ($($m.Code))" $C_BAD; [void]$script:Result.AppsFail.Add($name) }
  }
  Write-FsLog "   Result for $($name): $($c.Status.Text) (exit code $($m.Code))"
  if ($m.State -notin 'ok', 'ok-reboot', 'already') { Write-FsLog "   Full winget output: $($m.Log)" }
  $c.Toggle.IsChecked = $false
  if ($m.State -in 'ok', 'ok-reboot', 'already') { $c.Toggle.IsEnabled = $false } else { $c.Toggle.IsEnabled = $true }
  $ui.AppProgress.Value += 1
}

# ---------------------------------------------------------------- app updates (winget upgrade)
function Update-UpgButtons {
  $open = @($script:UpgUi.Values | Where-Object { $_.Check.IsEnabled })
  $n = @($open | Where-Object { $_.Check.IsChecked }).Count
  $ui.BtnUpgInstall.Content = if ($n -eq 0) { 'Update' } elseif ($n -eq $open.Count) { $(if ($n -eq 1) { 'Update' } else { "Update all $n" }) } else { "Update $n selected" }
  $ui.BtnUpgInstall.IsEnabled = ($n -gt 0 -and $script:WingetPath -and $IsAdmin -and -not $script:AppsRunning -and -not $script:UpgRunning)
  $ui.BtnUpgSearch.IsEnabled = ($script:WingetPath -and -not $script:UpgScanning -and -not $script:UpgRunning)
  $ui.BtnUpgPick.Visibility = $(if ($open.Count -gt 1) { 'Visible' } else { 'Collapsed' })
  $ui.BtnUpgPick.Content = if ($n -eq $open.Count) { 'Select none' } else { 'Select all' }
  $ui.BtnUpgPick.IsEnabled = -not $script:UpgRunning
}

function Start-FsUpgradeScan {
  if (-not $script:WingetPath -or $script:UpgScanning -or $script:UpgRunning) { return }
  $script:UpgScanning = $true; $script:UpgScanned = $true
  $ui.UpgList.Children.Clear(); $script:UpgUi = @{}; $script:UpgOrder.Clear()
  $ui.BtnUpgInstall.Visibility = 'Collapsed'
  $ui.UpgStatus.Text = 'Searching... winget checks every installed app, this can take a minute.'
  $ui.UpgStatus.Foreground = Br $C_MUTED
  Update-UpgButtons
  Start-FsJob 'upg-scan' $JobUpgradeScan $script:WingetPath
}

function Show-UpgResult($m) {
  $script:UpgScanning = $false
  $ui.UpgList.Children.Clear(); $script:UpgUi = @{}; $script:UpgOrder.Clear()
  $ui.BtnUpgSearch.Content = 'Search again'
  $list = @($m.Data)
  if ($m.Error) {
    $ui.UpgStatus.Text = $m.Error; $ui.UpgStatus.Foreground = Br $C_BAD
    Write-FsLog $m.Error
  } elseif ($list.Count -eq 0) {
    $ui.UpgStatus.Text = 'All apps winget knows about are up to date.'; $ui.UpgStatus.Foreground = Br $C_OK
    Write-FsLog "App updates: none found. winget says: $($m.Text) (exit code $($m.Code))"
  } else {
    $i = 0
    foreach ($u in $list) {
      $i++
      $sp = New-Object Windows.Controls.StackPanel
      $hd = New-Object Windows.Controls.WrapPanel
      [void]$hd.Children.Add((New-Text $u.Name 14 '#FFFFFF' -Bold))
      if ($u.Truncated) { [void]$hd.Children.Add((New-Tag 'Update it in winget' $C_WARN)) }
      [void]$sp.Children.Add($hd)
      $src = if ($u.Source -eq 'msstore') { 'Microsoft Store' } elseif ($u.Source) { $u.Source } else { 'winget' }
      $meta = New-Text "$($u.Version) to $($u.Available)   /   $src   /   $($u.Id)" 11.5 $C_FAINT -Wrap; $meta.Margin = Th 0 3 0 0
      [void]$sp.Children.Add($meta)
      $st = New-Text '' 12 '#DCD3FF' -Wrap; $st.Margin = Th 0 4 0 0; $st.Visibility = 'Collapsed'
      [void]$sp.Children.Add($st)
      $cb = New-Object Windows.Controls.CheckBox
      $cb.Style = $window.FindResource('Switch'); $cb.Content = $sp
      # winget shortens very long IDs in its table; such a package can't be addressed exactly, so it is left out
      $cb.IsChecked = -not $u.Truncated; $cb.IsEnabled = -not $u.Truncated
      if ($u.Truncated) { $cb.ToolTip = "winget shortened the package ID in its list, so Baze can't select it exactly.`nUpdate it in a terminal with: winget upgrade --name `"$($u.Name)`"" }
      $cb.Add_Checked({ Update-UpgButtons }); $cb.Add_Unchecked({ Update-UpgButtons })
      $row = New-Object Windows.Controls.Grid; $row.Margin = Th 0 10 0 10
      [void]$row.Children.Add($cb)
      [void]$ui.UpgList.Children.Add($row)
      if ($i -lt $list.Count) { [void]$ui.UpgList.Children.Add((New-Hair)) }
      $script:UpgUi[$u.Id] = @{ Check = $cb; Status = $st; Pkg = $u; Done = $false }
      [void]$script:UpgOrder.Add($u.Id)
    }
    $ui.UpgStatus.Text = $(if ($list.Count -eq 1) { '1 update available.' } else { "$($list.Count) updates available." })
    if (-not $IsAdmin) { $ui.UpgStatus.Text += ' Updating needs administrator rights.' }
    $ui.UpgStatus.Foreground = Br $C_MUTED
    $ui.BtnUpgInstall.Visibility = 'Visible'
    Write-FsLog "App updates: $($list.Count) available."
    foreach ($u in $list) { Write-FsLog "   $($u.Name) ($($u.Id)): $($u.Version) to $($u.Available)" -FileOnly }
  }
  Update-UpgButtons
}

function Set-UpgState($m) {
  $u = $script:UpgUi[$m.Id]
  if (-not $u) { return }
  $name = $u.Pkg.Name
  $u.Status.Visibility = 'Visible'
  switch ($m.State) {
    'running'   { $u.Status.Text = 'Updating...'; $u.Status.Foreground = Br '#DCD3FF'; return }
    'ok'        { $u.Status.Text = "Updated to $($u.Pkg.Available)"; $u.Status.Foreground = Br $C_OK; [void]$script:Result.UpgOk.Add($name) }
    'ok-reboot' { $u.Status.Text = "Updated to $($u.Pkg.Available), restart needed"; $u.Status.Foreground = Br $C_OK; [void]$script:Result.UpgOk.Add($name); $script:Result.Reboot = $true }
    'current'   { $u.Status.Text = 'Already up to date'; $u.Status.Foreground = Br $C_OK }
    'notfound'  { $u.Status.Text = 'Not found in winget'; $u.Status.Foreground = Br $C_BAD; [void]$script:Result.UpgFail.Add($name) }
    default     { $u.Status.Text = "Failed ($($m.Code))"; $u.Status.Foreground = Br $C_BAD; [void]$script:Result.UpgFail.Add($name) }
  }
  if ($m.State -in 'ok', 'ok-reboot', 'current') { $script:UpgRun.Ok++ } else { $script:UpgRun.Fail++ }
  Write-FsLog "   Result for $($name): $($u.Status.Text) (exit code $($m.Code))"
  if ($m.State -notin 'ok', 'ok-reboot', 'current') { Write-FsLog "   Full winget output: $($m.Log)" }
  $u.Done = $m.State -in 'ok', 'ok-reboot', 'current'
  $u.Check.IsChecked = $false
  $u.Check.IsEnabled = -not $u.Done
  $ui.UpgProgress.Value += 1
}

# ---------------------------------------------------------------- Windows settings (list)
$ExpAdv = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
$Cdm    = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
$WinSettings = @(
  @{ Key = 'ext'; Title = 'Show file extensions'; Default = $true
     Desc = 'Shows endings like .exe or .pdf, which makes disguised files such as invoice.pdf.exe easy to spot.'
     Items = @(@{ Path = $ExpAdv; Name = 'HideFileExt'; Value = 0; WinDefault = 1 }) }
  @{ Key = 'mouse'; Title = 'Turn off mouse acceleration'; Default = $true
     Desc = 'The pointer moves the same distance no matter how fast you move the mouse. Most players prefer this.'
     Items = @(@{ Path = 'HKCU:\Control Panel\Mouse'; Name = 'MouseSpeed'; Value = '0'; Type = 'String'; WinDefault = '1' },
               @{ Path = 'HKCU:\Control Panel\Mouse'; Name = 'MouseThreshold1'; Value = '0'; Type = 'String'; WinDefault = '6' },
               @{ Path = 'HKCU:\Control Panel\Mouse'; Name = 'MouseThreshold2'; Value = '0'; Type = 'String'; WinDefault = '10' }) }
  @{ Key = 'startads'; Title = 'No ads or suggestions in Start'; Default = $true
     Desc = 'Hides app recommendations and promotions in the Start menu.'
     Items = @(@{ Path = $Cdm; Name = 'SystemPaneSuggestionsEnabled'; Value = 0; WinDefault = 1 },
               @{ Path = $Cdm; Name = 'SubscribedContent-338388Enabled'; Value = 0; WinDefault = 1 },
               @{ Path = $ExpAdv; Name = 'Start_IrisRecommendations'; Value = 0; WinDefault = $null }) }
  @{ Key = 'tips'; Title = 'No tips or promo notifications'; Default = $true
     Desc = 'Stops tips, the welcome pages after updates and promotional notifications.'
     Items = @(@{ Path = $Cdm; Name = 'SubscribedContent-338389Enabled'; Value = 0; WinDefault = 1 },
               @{ Path = $Cdm; Name = 'SubscribedContent-310093Enabled'; Value = 0; WinDefault = 1 },
               @{ Path = $Cdm; Name = 'SoftLandingEnabled'; Value = 0; WinDefault = 1 }) }
  @{ Key = 'gamemode'; Title = 'Game Mode on'; Default = $true
     Desc = 'Windows prioritises the running game and holds back things like update installs.'
     Items = @(@{ Path = 'HKCU:\Software\Microsoft\GameBar'; Name = 'AutoGameModeEnabled'; Value = 1; WinDefault = $null }) }
  @{ Key = 'bing'; Title = 'No web results in Windows search'; Default = $false; NeedsAdmin = $true
     Desc = 'Taskbar search only finds files, apps and settings on this PC. Needs administrator rights.'
     Items = @(@{ Path = 'HKCU:\Software\Policies\Microsoft\Windows\Explorer'; Name = 'DisableSearchBoxSuggestions'; Value = 1; WinDefault = $null }) }
  @{ Key = 'hidden'; Title = 'Show hidden files'; Default = $false
     Desc = 'Also shows hidden folders such as AppData in File Explorer.'
     Items = @(@{ Path = $ExpAdv; Name = 'Hidden'; Value = 1; WinDefault = 2 }) }
  @{ Key = 'dark'; Title = 'Dark mode'; Default = $false
     Desc = 'Switches Windows and apps to dark colours.'
     Items = @(@{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'; Name = 'AppsUseLightTheme'; Value = 0; WinDefault = 1 },
               @{ Path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'; Name = 'SystemUsesLightTheme'; Value = 0; WinDefault = 1 }) }
  @{ Key = 'taskleft'; Title = 'Left-aligned taskbar'; Default = $false
     Desc = 'Puts the Start button and taskbar icons on the left, like Windows 10.'
     Items = @(@{ Path = $ExpAdv; Name = 'TaskbarAl'; Value = 0; WinDefault = $null }) }
)
# WinDefault = $null means Windows doesn't set this value by default, so undo removes it.

# backups of the previous values (survive a Baze restart, deleted on clean-up)
$SetBackupFile = Join-Path $WorkDir 'settings-backup.json'
$script:SetBackup = @{}
try {
  if (Test-Path $SetBackupFile) {
    $j = Get-Content $SetBackupFile -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($p in $j.PSObject.Properties) { $script:SetBackup[$p.Name] = @($p.Value) }
  }
} catch { }
function Save-FsSetBackup { try { [IO.File]::WriteAllText($SetBackupFile, ($script:SetBackup | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($true))) } catch { } }
function Get-FsChangedSettings { @($WinSettings | Where-Object { $script:SetBackup.ContainsKey($_.Key) } | ForEach-Object { $_.Title }) }

function Get-FsRegValue($It) {
  $p = Get-ItemProperty -Path $It.Path -Name $It.Name -ErrorAction SilentlyContinue
  if ($null -eq $p) { return $null }
  $p.($It.Name)
}
function Test-FsSetting($Def) {
  foreach ($it in $Def.Items) { if ("$(Get-FsRegValue $it)" -ne "$($it.Value)") { return $false } }
  $true
}
function Test-FsWinDefault($Def) {
  foreach ($it in $Def.Items) {
    $cur = Get-FsRegValue $it
    if ($null -eq $it.WinDefault) { if ($null -ne $cur) { return $false } }
    elseif ("$cur" -ne "$($it.WinDefault)") { return $false }
  }
  $true
}
function Get-FsRevertItems($Def) {
  # prefer the backed-up values, fall back to the Windows default
  $bk = $script:SetBackup[$Def.Key]
  if ($bk) {
    return @(foreach ($b in $bk) {
      if ($b.Existed) { @{ Path = $b.Path; Name = $b.Name; Value = $b.Old; Type = $b.Type } }
      else { @{ Path = $b.Path; Name = $b.Name; Remove = $true } } })
  }
  @(foreach ($it in $Def.Items) {
    if ($null -eq $it.WinDefault) { @{ Path = $it.Path; Name = $it.Name; Remove = $true } }
    else { @{ Path = $it.Path; Name = $it.Name; Value = $it.WinDefault; Type = $it.Type } } })
}

function Build-Settings {
  $ui.SetList.Children.Clear()
  $script:SetUi = @{}
  $i = 0
  foreach ($d in $WinSettings) {
    $i++
    $done = Test-FsSetting $d
    $locked = $d.NeedsAdmin -and -not $IsAdmin

    $sp = New-Object Windows.Controls.StackPanel
    $hd = New-Object Windows.Controls.WrapPanel
    [void]$hd.Children.Add((New-Text $d.Title 14.5 '#FFFFFF' -Bold))
    if ($done) { [void]$hd.Children.Add((New-Tag 'Active' $C_OK)) }
    if ($locked) { [void]$hd.Children.Add((New-Tag 'Needs admin' $C_WARN)) }
    [void]$sp.Children.Add($hd)
    $ds = New-Text $d.Desc 12.5 $C_MUTED -Wrap; $ds.Margin = Th 0 3 0 0; [void]$sp.Children.Add($ds)
    $chg = ($d.Items | ForEach-Object { "$($_.Path -replace ':', '')\$($_.Name) = $($_.Value)" }) -join "`n"
    $ct = New-Text $chg 10.5 $C_FAINT -Wrap
    $ct.FontFamily = New-Object Windows.Media.FontFamily('Cascadia Mono, Consolas'); $ct.Margin = Th 0 6 0 0
    [void]$sp.Children.Add($ct)

    $cb = New-Object Windows.Controls.CheckBox
    $cb.Style = $window.FindResource('Switch')
    $cb.Content = $sp
    # the switch shows the current state; switching an active setting off undoes it on Apply
    $cb.IsChecked = $done -or ($d.Default -and -not $locked)
    $cb.IsEnabled = -not $locked
    if ($done) {
      $cb.ToolTip = $(if ($script:SetBackup[$d.Key]) { 'Switch off and apply to restore the values from before Baze.' } else { 'Switch off and apply to reset this to the Windows default.' })
    }
    $cb.Add_Checked({ Update-SetCount }); $cb.Add_Unchecked({ Update-SetCount })

    $row = New-Object Windows.Controls.Grid; $row.Margin = Th 0 16 0 16
    [void]$row.Children.Add($cb)
    [void]$ui.SetList.Children.Add($row)
    if ($i -lt $WinSettings.Count) { [void]$ui.SetList.Children.Add((New-Hair)) }
    $script:SetUi[$d.Key] = @{ Check = $cb; Def = $d; Done = $done }
  }
  Update-SetCount
}

function Get-FsSettingChanges {
  # every switch whose position differs from the current state: on = apply, off = undo
  @($script:SetUi.Values | Where-Object { $_.Check.IsEnabled -and ([bool]$_.Check.IsChecked -ne [bool]$_.Done) })
}
function Update-SetCount {
  $ch = @(Get-FsSettingChanges)
  $n = $ch.Count
  $off = @($ch | Where-Object { $_.Done }).Count
  $ui.SetCount.Text = if ($n -eq 0) { 'No changes' } elseif ($off -eq 0) { "$n to turn on" } elseif ($off -eq $n) { "$n to turn off" } else { "$($n - $off) to turn on, $off to turn off" }
  $ui.BtnSetApply.Content = if ($n -gt 1) { "Apply $n changes" } else { 'Apply' }
  $ui.BtnSetApply.IsEnabled = ($n -gt 0 -and -not (Test-FsJob 'settings'))
}

# ---------------------------------------------------------------- debloat (list)
$KeptText = 'Always kept: Microsoft Store, App Installer (winget), Edge, Calculator, Photos, Camera, Notepad, Paint, Snipping Tool, Terminal, Media Player and the Xbox sign-in that games need.'

function Build-Debloat {
  # keep what the user already switched, so a rescan doesn't undo their choice
  $prev = @{}
  foreach ($k in $script:DebUi.Keys) { $prev[$k] = [bool]$script:DebUi[$k].Check.IsChecked }
  $ui.DebPanel.Children.Clear()
  $script:DebUi = @{}
  $found = $script:DebFound
  $shown = @($BloatList | Where-Object { $found.ContainsKey($_.Key) -or $script:DebRemoved.ContainsKey($_.Key) })
  if ($shown.Count -eq 0) {
    $t = New-Text "Nothing to remove: none of the $($BloatList.Count) apps on the list is on this PC." 13.5 $C_OK -Wrap; $t.Margin = Th 4 16 0 6
    [void]$ui.DebPanel.Children.Add($t)
  }
  foreach ($g in $BloatGroups) {
    $inGroup = @($shown | Where-Object { $_.Group -eq $g })
    if ($inGroup.Count -eq 0) { continue }
    $h = New-Text $g.ToUpper() 11.5 $C_FAINT -Bold; $h.Margin = Th 4 18 0 10
    [void]$ui.DebPanel.Children.Add($h)
    $sheet = New-Object Windows.Controls.Border; $sheet.Style = $window.FindResource('Sheet')
    $list = New-Object Windows.Controls.StackPanel; $sheet.Child = $list
    $i = 0
    foreach ($d in $inGroup) {
      $i++
      $removed = $script:DebRemoved.ContainsKey($d.Key)
      $f = $found[$d.Key]

      $sp = New-Object Windows.Controls.StackPanel
      $hd = New-Object Windows.Controls.WrapPanel
      [void]$hd.Children.Add((New-Text $d.Title 14.5 '#FFFFFF' -Bold))
      if ($removed) { [void]$hd.Children.Add((New-Tag 'Removed' $C_OK)) }
      elseif ($d.Caution) { [void]$hd.Children.Add((New-Tag $d.Caution $C_WARN)) }
      [void]$sp.Children.Add($hd)
      $ds = New-Text $d.Desc 12.5 $C_MUTED -Wrap; $ds.Margin = Th 0 3 0 0; [void]$sp.Children.Add($ds)
      $ef = New-Text "If removed: $($d.Effect)" 12.5 $C_MUTED -Wrap; $ef.Margin = Th 0 2 0 0; [void]$sp.Children.Add($ef)
      # exactly which packages are removed, like the registry values on the settings page
      $pk = @()
      if ($f -and @($f.Packages).Count) { $pk += 'App package: ' + (@($f.Packages) -join ', ') }
      if ($f -and @($f.Prov).Count) { $pk += 'In the Windows image (new user accounts get it): ' + (@($f.Prov) -join ', ') }
      if ($pk.Count) {
        $ct = New-Text ($pk -join "`n") 10.5 $C_FAINT -Wrap
        $ct.FontFamily = New-Object Windows.Media.FontFamily('Cascadia Mono, Consolas'); $ct.Margin = Th 0 6 0 0
        [void]$sp.Children.Add($ct)
      }
      $st = New-Text '' 12 '#DCD3FF' -Wrap; $st.Margin = Th 0 6 0 0; $st.Visibility = 'Collapsed'
      [void]$sp.Children.Add($st)

      $cb = New-Object Windows.Controls.CheckBox
      $cb.Style = $window.FindResource('Switch')
      $cb.Content = $sp
      $cb.IsChecked = (-not $removed) -and $(if ($prev.ContainsKey($d.Key)) { $prev[$d.Key] } else { [bool]$d.Default })
      $cb.IsEnabled = $IsAdmin -and -not $removed -and -not $script:DebRunning
      if (-not $IsAdmin) { $cb.ToolTip = 'Start Baze with administrator rights (Baze.exe) to remove apps.' }
      $cb.Add_Checked({ Update-DebCount }); $cb.Add_Unchecked({ Update-DebCount })

      $row = New-Object Windows.Controls.StackPanel; $row.Margin = Th 0 16 0 16
      [void]$row.Children.Add($cb)
      if ($removed) {
        # the way back, outside the switch so it stays clickable
        $lnk = New-Btn 'Get it back from the Microsoft Store' 'Link'; $lnk.HorizontalAlignment = 'Left'; $lnk.Margin = Th 0 8 0 0
        $lnk.Tag = 'ms-windows-store://search/?query=' + [uri]::EscapeDataString($d.Title)
        $lnk.Add_Click({ Open-Url $this.Tag })
        [void]$row.Children.Add($lnk)
      }
      [void]$list.Children.Add($row)
      if ($i -lt $inGroup.Count) { [void]$list.Children.Add((New-Hair)) }
      $script:DebUi[$d.Key] = @{ Check = $cb; Status = $st; Def = $d }
    }
    [void]$ui.DebPanel.Children.Add($sheet)
  }
  $missing = @($BloatList | Where-Object { $shown -notcontains $_ } | ForEach-Object { $_.Title })
  $ui.DebKept.Text = $(if ($missing.Count) { "Not on this PC: $($missing -join ', ').`n" } else { '' }) + $KeptText
  if (-not $IsAdmin) {
    $ui.DebSub.Text = 'Apps that came with Windows, each one optional. Removing them needs administrator rights: start Baze with Baze.exe.'
    $ui.DebSub.Foreground = Br $C_WARN
  }
  Update-DebCount
}

function Update-DebCount {
  $n = @($script:DebUi.Values | Where-Object { $_.Check.IsChecked -and $_.Check.IsEnabled }).Count
  $done = $script:Result.Removed.Count
  $ui.DebCount.Text = if ($n -eq 1) { '1 app selected' } elseif ($n -gt 1) { "$n apps selected" } elseif ($done) { "$done removed" } else { 'Nothing selected' }
  $ui.BtnDebRemove.Content = if ($n -gt 1) { "Remove $n apps" } else { 'Remove' }
  $ui.BtnDebRemove.IsEnabled = ($n -gt 0 -and $IsAdmin -and -not $script:DebRunning)
  $ui.BtnDebNone.IsEnabled = ($n -gt 0 -and -not $script:DebRunning)
}

function Set-DebState($m) {
  $u = $script:DebUi[$m.Key]
  if (-not $u) { return }
  $u.Status.Visibility = 'Visible'
  switch ($m.State) {
    'running' { $u.Status.Text = 'Removing...'; $u.Status.Foreground = Br '#DCD3FF'; return }
    'ok'      { $u.Status.Text = 'Removed'; $u.Status.Foreground = Br $C_OK
                [void]$script:Result.Removed.Add($m.Title); $script:DebRemoved[$m.Key] = $true }
    default   { $u.Status.Text = 'Not completely removed, details are in the log'; $u.Status.Foreground = Br $C_BAD
                [void]$script:Result.RemoveFail.Add($m.Title) }
  }
  $u.Check.IsChecked = $false
  $ui.DebProgress.Value += 1
}

# ---------------------------------------------------------------- finish & report
$RemovalText = if ($IsInstalledCopy) {
  "Deletes the program folder and all temporary files and logs. Apps, drivers and settings stay."
} elseif ($IsRemovable) {
  'Deletes all temporary files and logs on this PC. The copy on the USB stick stays for the next PC.'
} else {
  'Deletes all temporary files and logs on this PC. Apps, drivers and settings stay.'
}
$ui.RemovalInfo.Text = $RemovalText
if (-not $IsInstalledCopy -and -not $IsRemovable) {
  $ui.ChkDeleteSelf.Visibility = 'Visible'
  $ui.ChkDeleteSelf.Content = New-Text 'Also delete the Baze folder' 13.5
  $ui.ChkDeleteSelf.ToolTip = $AppRoot
}

function New-SummaryRow([string]$State, [string]$Title, [string]$Status, [string]$Detail, [bool]$Last) {
  $col = switch ($State) { 'ok' { $C_OK } 'warn' { $C_WARN } 'bad' { $C_BAD } default { $C_FAINT } }
  $g = New-Object Windows.Controls.Grid; $g.Margin = Th 0 12 0 12
  $c0 = New-Object Windows.Controls.ColumnDefinition; $c0.Width = New-Object Windows.GridLength(170)
  $c1 = New-Object Windows.Controls.ColumnDefinition
  $g.ColumnDefinitions.Add($c0); $g.ColumnDefinitions.Add($c1)
  [void]$g.Children.Add((New-Text $Title 13.5 $C_FAINT))
  $dp = New-Object Windows.Controls.StackPanel; [Windows.Controls.Grid]::SetColumn($dp, 1)
  $line = New-Object Windows.Controls.StackPanel; $line.Orientation = 'Horizontal'
  $dot = New-Object Windows.Shapes.Ellipse; $dot.Width = 7; $dot.Height = 7; $dot.Fill = Br $col; $dot.Margin = Th 0 1 10 0; $dot.VerticalAlignment = 'Center'
  [void]$line.Children.Add($dot); [void]$line.Children.Add((New-Text $Status 14 '#FFFFFF'))
  [void]$dp.Children.Add($line)
  if ($Detail) { $d = New-Text $Detail 12.5 $C_MUTED -Wrap; $d.Margin = Th 17 3 0 0; [void]$dp.Children.Add($d) }
  [void]$g.Children.Add($dp)
  [void]$ui.FinishList.Children.Add($g)
  if (-not $Last) { [void]$ui.FinishList.Children.Add((New-Hair)) }
}

function Update-FinishSummary {
  $r = $script:Result
  $ui.FinishList.Children.Clear()
  $rows = New-Object System.Collections.ArrayList
  $add = { param($a, $b, $c, $d) [void]$rows.Add(@($a, $b, $c, $d)) }


  if ($script:Plan) {
    $steps = @($script:Plan.Steps)
    $open = @($steps | Where-Object { $_.State -ne 'ok' } | ForEach-Object { $_.Title })
    $det = if ($r.Drivers.Count) { 'Installed: ' + ($r.Drivers -join ', ') } else { '' }
    if ($open.Count) { & $add 'warn' 'Drivers' "$($steps.Count - $open.Count) of $($steps.Count) done" (('Still open: ' + ($open -join ', ') + '.  ' + $det).Trim()) }
    else { & $add 'ok' 'Drivers' "All $($steps.Count) done" $det }
  } else { & $add 'idle' 'Drivers' 'Still checking...' '' }
  if ($r.WuOk -or $r.WuFail) { & $add $(if ($r.WuFail) { 'warn' } else { 'ok' }) 'Windows Update' "$($r.WuOk) driver(s) installed" $(if ($r.WuFail) { "$($r.WuFail) failed" } else { '' }) }

  if ($r.AppsFail.Count) { & $add 'bad' 'Apps' "$($r.AppsOk.Count) installed, $($r.AppsFail.Count) failed" ('Failed: ' + ($r.AppsFail -join ', ') + $(if ($r.AppsOk.Count) { '.  Installed: ' + ($r.AppsOk -join ', ') } else { '' })) }
  elseif ($r.AppsOk.Count) { & $add 'ok' 'Apps' "$($r.AppsOk.Count) installed" ($r.AppsOk -join ', ') }
  else { & $add 'idle' 'Apps' 'None installed' '' }
  if ($r.UpgFail.Count) { & $add 'bad' 'App updates' "$($r.UpgOk.Count) updated, $($r.UpgFail.Count) failed" ('Failed: ' + ($r.UpgFail -join ', ') + $(if ($r.UpgOk.Count) { '.  Updated: ' + ($r.UpgOk -join ', ') } else { '' })) }
  elseif ($r.UpgOk.Count) { & $add 'ok' 'App updates' "$($r.UpgOk.Count) updated" ($r.UpgOk -join ', ') }

  if ($r.RemoveFail.Count) { & $add 'warn' 'Debloat' "$($r.Removed.Count) removed, $($r.RemoveFail.Count) not completely" ('Not completely removed: ' + ($r.RemoveFail -join ', ') + $(if ($r.Removed.Count) { '.  Removed: ' + ($r.Removed -join ', ') } else { '' })) }
  elseif ($r.Removed.Count) { & $add 'ok' 'Debloat' "$($r.Removed.Count) removed" ($r.Removed -join ', ') }
  else { & $add 'idle' 'Debloat' 'Nothing removed' '' }

  $active = @(Get-FsChangedSettings)
  $sd = @()
  if ($active.Count) { $sd += ($active -join ', ') }
  if ($r.Reverted.Count) { $sd += 'Undone: ' + ($r.Reverted -join ', ') }
  if ($active.Count) { & $add 'ok' 'Settings' "$($active.Count) changed" ($sd -join '.  ') }
  elseif ($r.Reverted.Count) { & $add 'idle' 'Settings' 'No changes active' ($sd -join '.  ') }
  else { & $add 'idle' 'Settings' 'Nothing changed' '' }

  if ($script:BiosLatest -and $script:BiosState -eq 'newer') { & $add 'warn' 'BIOS' "Update available ($($script:SysInfo.BiosVersion) to $($script:BiosLatest.Version))" 'Download and steps are on the Overview page.' }
  elseif ($script:BiosLatest -and $script:BiosState -eq 'same') { & $add 'ok' 'BIOS' 'Up to date' "Version $($script:SysInfo.BiosVersion)" }
  elseif ($script:BiosLatest) { & $add 'idle' 'BIOS' "Version $($script:SysInfo.BiosVersion)" "Latest from $($script:BiosLatest.Source): $($script:BiosLatest.Version). Couldn't compare automatically." }

  if ($r.Reboot) { & $add 'warn' 'Restart' 'Recommended' 'Some drivers or apps only finish setting up after a restart.'; $ui.ChkReboot.IsChecked = $true }

  $open = @($rows | Where-Object { $_[0] -in 'warn', 'bad' }).Count
  $ui.FinishHeadline.Text = if ($open -eq 0) { "You're all set." } else { "Almost done." }
  for ($k = 0; $k -lt $rows.Count; $k++) { $x = $rows[$k]; New-SummaryRow $x[0] $x[1] $x[2] $x[3] ($k -eq $rows.Count - 1) }
}

function ConvertTo-Html([string]$s) { [System.Net.WebUtility]::HtmlEncode($s) }

function Export-FsReport {
  $i = $script:SysInfo
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.Append(@'
<!doctype html><html lang="en"><head><meta charset="utf-8"><title>B&#923;ZE report</title>
<style>
body{margin:0;font-family:"Segoe UI",system-ui,sans-serif;background:#f6f5fa;color:#1d1830;padding:40px}
.wrap{max-width:920px;margin:0 auto}
h1{font-size:26px;margin:0 0 4px} h2{font-size:16px;margin:0 0 10px}
.sub{color:#6b6482;margin-bottom:24px}
.card{background:#fff;border:1px solid #e4e1ee;border-radius:12px;padding:18px 22px;margin-bottom:14px}
table{width:100%;border-collapse:collapse;font-size:14px} td,th{text-align:left;padding:7px 8px;border-bottom:1px solid #eeecf4;vertical-align:top}
th{color:#6b6482;font-weight:600;width:28%}
.ok{color:#1f8a52}.warn{color:#a86b00}.bad{color:#c0304a}
pre{white-space:pre-wrap;font-family:"Cascadia Mono",Consolas,monospace;font-size:12px;color:#3d3654;margin:0}
</style></head><body><div class="wrap">
'@)
  [void]$sb.Append("<h1>B&#923;ZE report</h1><div class='sub'>Created $(Get-Date -Format 'yyyy-MM-dd HH:mm') with Baze $Version</div>")
  if ($i) {
    [void]$sb.Append("<div class='card'><h2>System</h2><table>")
    foreach ($row in @(@('Motherboard', $i.Board), @('BIOS', $i.Bios), @('Processor', $i.Cpu), @('Graphics', ($i.Gpu -replace "`n", ', ')), @('Memory', $i.Ram), @('Windows', $i.Os))) {
      [void]$sb.Append("<tr><th>$(ConvertTo-Html $row[0])</th><td>$(ConvertTo-Html $row[1])</td></tr>")
    }
    if ($script:BiosLatest) { [void]$sb.Append("<tr><th>Latest BIOS ($(ConvertTo-Html $script:BiosLatest.Source))</th><td>$(ConvertTo-Html $script:BiosLatest.Version), released $(ConvertTo-Html $script:BiosLatest.Date)</td></tr>") }
    [void]$sb.Append('</table></div>')
  }
  if ($script:Plan) {
    [void]$sb.Append("<div class='card'><h2>Drivers</h2><table>")
    foreach ($s in $script:Plan.Steps) {
      $cls = switch ($s.State) { 'ok' { 'ok' } 'generic' { 'warn' } default { 'bad' } }
      $txt = switch ($s.State) { 'ok' { 'Done' } 'generic' { 'Generic Windows driver' } default { 'Driver missing' } }
      [void]$sb.Append("<tr><th>$(ConvertTo-Html $s.Title)</th><td><span class='$cls'>$txt</span><br>$(ConvertTo-Html (@($s.Devices) -join ', '))<br>$(ConvertTo-Html $s.Installed)</td></tr>")
    }
    [void]$sb.Append('</table></div>')
  }
  $r = $script:Result
  [void]$sb.Append("<div class='card'><h2>What happened</h2><table>")
  $drvTxt = if ($r.Drivers.Count) { $r.Drivers -join ', ' } else { '-' }
  $appTxt = if ($r.AppsOk.Count) { $r.AppsOk -join ', ' } else { '-' }
  $chgSet = @(Get-FsChangedSettings)
  $setTxt = if ($chgSet.Count) { $chgSet -join ', ' } else { '-' }
  [void]$sb.Append("<tr><th>Driver packages</th><td>$(ConvertTo-Html $drvTxt)</td></tr>")
  [void]$sb.Append("<tr><th>Windows Update drivers</th><td>$($r.WuOk) installed, $($r.WuFail) failed</td></tr>")
  [void]$sb.Append("<tr><th>Apps installed</th><td class='ok'>$(ConvertTo-Html $appTxt)</td></tr>")
  if ($r.AppsFail.Count) { [void]$sb.Append("<tr><th>Apps failed</th><td class='bad'>$(ConvertTo-Html ($r.AppsFail -join ', '))</td></tr>") }
  $remTxt = if ($r.Removed.Count) { $r.Removed -join ', ' } else { '-' }
  [void]$sb.Append("<tr><th>Preinstalled apps removed</th><td>$(ConvertTo-Html $remTxt)</td></tr>")
  if ($r.RemoveFail.Count) { [void]$sb.Append("<tr><th>Not completely removed</th><td class='warn'>$(ConvertTo-Html ($r.RemoveFail -join ', '))</td></tr>") }
  if ($r.UpgOk.Count) { [void]$sb.Append("<tr><th>Apps updated</th><td class='ok'>$(ConvertTo-Html ($r.UpgOk -join ', '))</td></tr>") }
  if ($r.UpgFail.Count) { [void]$sb.Append("<tr><th>App updates failed</th><td class='bad'>$(ConvertTo-Html ($r.UpgFail -join ', '))</td></tr>") }
  [void]$sb.Append("<tr><th>Settings changed</th><td>$(ConvertTo-Html $setTxt)</td></tr>")
  [void]$sb.Append('</table></div>')
  $log = ''
  try { $log = Get-Content $LogFile -Raw -Encoding UTF8 } catch { }
  [void]$sb.Append("<div class='card'><h2>Full log</h2><pre>$(ConvertTo-Html $log)</pre></div></div></body></html>")
  $out = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Baze-Report.html'
  [IO.File]::WriteAllText($out, $sb.ToString(), (New-Object Text.UTF8Encoding($true)))
  Write-FsLog "Report saved: $out"
  $ui.ReportState.Text = 'Saved as Baze-Report.html on your desktop.'
  $ui.ReportState.Foreground = Br $C_OK
  Start-Process explorer.exe $out
}

function Invoke-FsSelfRemoval {
  Write-FsLog 'Removing Baze'
  $targets = @($WorkDir)
  if ($IsInstalledCopy -or $ui.ChkDeleteSelf.IsChecked) { $targets += $AppRoot }
  $cmdPath = Join-Path $env:TEMP ('Baze_cleanup_{0}.cmd' -f $PID)
  $lines = @(
    '@echo off',
    ':wait',
    "tasklist /fi `"PID eq $PID`" 2>nul | find `" $PID `" >nul && (timeout /t 1 /nobreak >nul & goto wait)",
    'timeout /t 1 /nobreak >nul')
  foreach ($t in $targets) { $lines += "rmdir /s /q `"$t`" 2>nul" }
  $lines += 'reg delete "HKCU\Software\Microsoft\Windows\CurrentVersion\RunOnce" /v Baze /f >nul 2>&1'
  $lines += 'reg delete "HKLM\Software\Microsoft\Windows\CurrentVersion\RunOnce" /v Baze /f >nul 2>&1'
  if ($ui.ChkReboot.IsChecked) { $lines += 'shutdown /r /t 10 /c "Baze: restarting after setup"' }
  $lines += '(goto) 2>nul & del "%~f0"'
  $oem = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
  [IO.File]::WriteAllLines($cmdPath, $lines, $oem)
  Start-Process cmd.exe -ArgumentList "/c `"$cmdPath`"" -WindowStyle Hidden
  $script:ForceClose = $true
  $window.Close()
}

# ---------------------------------------------------------------- self-update
# notice at the top of the window: what the updater is doing, and afterwards what changed
function Show-UpdateBanner([string]$Title, [string]$Text, [int]$Glyph, [bool]$Closable) {
  $ui.UpdateGlyph.Text = [string][char]$Glyph
  $ui.UpdateTitle.Text = $Title
  $ui.UpdateText.Text = $Text
  $ui.BtnUpdateClose.Visibility = $(if ($Closable) { 'Visible' } else { 'Collapsed' })
  if ($ui.UpdateBanner.Visibility -ne 'Visible') { $ui.UpdateBanner.Visibility = 'Visible'; Start-FsFade $ui.UpdateBanner 0 1 260 }
}

function Install-FsUpdate($m) {
  # never swap files while something is changing the PC
  if ((Test-FsJob 'apps') -or (Test-FsJob 'debloat') -or (Test-FsJob 'app-upgrade') -or (Test-FsJob 'drv-install') -or (Test-FsJob 'wu-install') -or (Test-FsJob 'settings') -or (Test-FsJob 'bios-dl')) {
    Write-FsLog "Update to $($m.Latest) is downloaded but not applied, because an install is running. It is used the next time Baze starts."
    Show-UpdateBanner "B$([char]0x039B)ZE $($m.Latest) is ready" 'It is installed the next time you start Baze, because an install is running right now.' 0xE896 $true
    return
  }
  Write-FsLog "Updating Baze $Version to $($m.Latest)..."
  Show-UpdateBanner "Installing B$([char]0x039B)ZE $($m.Latest)" 'Downloaded from GitHub and verified (SHA-256). Baze restarts in a moment.' 0xE895 $false
  try {
    # robocopy copies the new files over the old ones (also on a USB stick); /XX keeps extra files
    $null = & robocopy.exe $m.Dir $AppRoot /E /XX /R:1 /W:1 /NFL /NDL /NJH /NJS /NP
    if ($LASTEXITCODE -ge 8) { throw "copying the new files failed (robocopy $LASTEXITCODE)" }
  } catch {
    Write-FsLog "Update failed, staying on $($Version): $($_.Exception.Message)"
    Show-UpdateBanner 'Update failed' "Baze keeps running as $Version. Details are in the log." 0xE7BA $true
    return
  }
  Write-FsLog "Update installed. Restarting Baze $($m.Latest)..."
  # a short pause so the notice can actually be read before the window restarts
  $script:RestartTimer = New-Object Windows.Threading.DispatcherTimer
  $script:RestartTimer.Interval = [TimeSpan]::FromMilliseconds(1800)
  $script:RestartTimer.Add_Tick({
    $script:RestartTimer.Stop()
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden',
              '-File', "`"$(Join-Path $AppRoot 'Baze.ps1')`"", '-UpdatedFrom', $Version)
    if ($NoElevate) { $argList += '-NoElevate' }
    Start-Process powershell.exe -ArgumentList $argList -WindowStyle Hidden   # inherits admin rights
    $script:ForceClose = $true
    $window.Close()
  })
  $script:RestartTimer.Start()
}

# ---------------------------------------------------------------- messages from background jobs
function Invoke-FsMessage($m) {
  switch ($m.T) {
    'update'    {
      switch ($m.State) {
        'current'     { Write-FsLog "Baze $Version is up to date." -FileOnly }
        'downloading' { Show-UpdateBanner "Update found: B$([char]0x039B)ZE $($m.Latest)" "You have $Version. Downloading it from GitHub and checking it - Baze restarts on its own when it's ready." 0xE896 $false }
        'ready'       { Install-FsUpdate $m }
        'failed'      {
          Write-FsLog "Update check skipped: $($m.Text)" -FileOnly
          # only worth a notice if a download had started; no internet on a fresh PC is normal
          if ($ui.UpdateBanner.Visibility -eq 'Visible') {
            Write-FsLog "Update failed: $($m.Text)"
            Show-UpdateBanner 'Update failed' "Baze keeps running as $Version. Details are in the log." 0xE7BA $true
          }
        }
      }
    }
    'log'       { Write-FsLog $m.Text }
    'sysinfo'   { Show-SysInfo $m.Data }
    'bios'      { Show-Bios $m }
    'drivers'   { Show-Drivers $m.Plan }
    'drv-status' {
      $u = $script:PkgUi["$($m.Key)|$($m.File)"]
      if ($u) { $u.Status.Visibility = 'Visible'; $u.Status.Text = $m.Text }
    }
    'drv-done'  {
      $script:DrvRunning = $false
      if ($m.Ok) { [void]$script:Result.Drivers.Add($m.Title); $script:Result.Reboot = $true }
      foreach ($u in $script:PkgUi.Values) { $u.Button.IsEnabled = $IsAdmin }
      Write-FsLog 'Checking driver status again...'
      Start-FsJob 'drivers' $JobDrivers $script:SysInfo
    }
    'bios-dl'   {
      $ui.BtnBiosDownload.IsEnabled = $true
      if ($m.Ok) {
        $ui.BtnBiosDownload.Content = 'Download again'; $ui.BiosHelp.Visibility = 'Visible'
        $ui.BiosDetail.Text = "Downloaded, verified and unpacked to $($m.Dir)"
      }
    }
    'installed' {
      $c = $Cards[$m.Id]
      if ($c -and -not $script:AppsRunning) {
        $c.Toggle.IsChecked = $false; $c.Toggle.IsEnabled = $false
        Set-CardStatus $c 'Installed' $C_OK
        Update-SelCount
      }
    }
    'winget'    {
      if ($m.Ok) {
        $script:WingetPath = $m.Path
        foreach ($id in @($m.Installed)) {
          if ($Cards.ContainsKey($id)) {
            $c = $Cards[$id]; $c.Toggle.IsChecked = $false; $c.Toggle.IsEnabled = $false
            Set-CardStatus $c 'Installed' $C_OK
          }
        }
        Write-FsLog "winget found: $($m.Path)"
        if (-not $script:UpgScanned) { Start-FsUpgradeScan }
      } else {
        $ui.AppsSub.Text = "winget (App Installer) isn't ready yet. Windows often sets it up a few minutes after the first sign-in. Open this page again in a moment."
        $ui.AppsSub.Foreground = Br $C_WARN
        Write-FsLog "winget not available $($m.Text)"
      }
      Update-SelCount
      Update-UpgButtons
    }
    'wu-status' { $ui.WuStatus.Text = $m.Text; $ui.WuStatus.Foreground = Br $C_MUTED; Write-FsLog "Windows Update: $($m.Text)" }
    'wu-result' { Show-WuResult $m }
    'wu-item'   {
      foreach ($cb in $script:WuChecks) {
        if ($cb.Tag -eq $m.Id) { $cb.IsEnabled = $false; $cb.Content.Text = $(if ($m.Ok) { 'Installed: ' } else { 'Failed: ' }) + $cb.Content.Text }
      }
      Write-FsLog "   $(if ($m.Ok) { 'Installed' } else { 'Failed' }): $($m.Title)"
    }
    'wu-done'   {
      $script:Result.WuOk += $m.Ok; $script:Result.WuFail += $m.Fail
      if ($m.Reboot) { $script:Result.Reboot = $true }
      $txt = if ($m.Text) { $m.Text } else { "Done: $($m.Ok) installed, $($m.Fail) failed." }
      if ($m.Reboot) { $txt += ' A restart is needed.' }
      $ui.WuStatus.Text = $txt
      $ui.WuStatus.Foreground = Br $(if ($m.Fail) { $C_WARN } else { $C_OK })
      $ui.BtnWuSearch.IsEnabled = $true
      Write-FsLog "Windows Update drivers: $txt"
    }
    'app'       { Set-AppState $m }
    'apps-done' {
      $script:AppsRunning = $false
      $ui.AppProgress.Visibility = 'Hidden'
      $ui.SelCount.Text = "Done: $($script:Result.AppsOk.Count) installed, $($script:Result.AppsFail.Count) failed"
      foreach ($c in $Cards.Values) { if ($c.Status.Foreground.ToString() -ne (Br $C_OK).ToString()) { $c.Toggle.IsEnabled = $true } }
      $ui.BtnInstall.IsEnabled = $false
      Update-UpgButtons
    }
    'upg-result' { Show-UpgResult $m }
    'upg'       { Set-UpgState $m }
    'upg-done'  {
      $script:UpgRunning = $false
      $ui.UpgProgress.Visibility = 'Collapsed'
      foreach ($u in $script:UpgUi.Values) { if (-not $u.Done -and -not $u.Pkg.Truncated) { $u.Check.IsEnabled = $true } }
      $ok = $script:UpgRun.Ok; $fail = $script:UpgRun.Fail
      $ui.UpgStatus.Text = "Done: $ok updated, $fail failed." + $(if ($fail) { ' Details are in the log.' } else { '' })
      $ui.UpgStatus.Foreground = Br $(if ($fail) { $C_WARN } else { $C_OK })
      Write-FsLog "App updates: $ok updated, $fail failed."
      Update-UpgButtons
      Update-SelCount
    }
    'deb-scan'  {
      if ($m.Error) { Write-FsLog "Looking for preinstalled apps failed: $($m.Error)" }
      $script:DebFound = $m.Found
      Build-Debloat
    }
    'deb-item'  { Set-DebState $m }
    'deb-done'  {
      $script:DebRunning = $false
      $ui.DebProgress.Visibility = 'Hidden'
      Write-FsLog 'Checking preinstalled apps again...'
      Start-FsJob 'deb-scan' $JobBloatScan $BloatList
    }
    'set-done'  {
      if ($m.Mode -eq 'revert') {
        if ($m.Ok) { [void]$script:Result.Reverted.Add($m.Title); $script:SetBackup.Remove($m.Key) }
      } else {
        if ($m.Ok) { [void]$script:Result.Reverted.Remove($m.Title) }
        if (-not $script:SetBackup.ContainsKey($m.Key)) { $script:SetBackup[$m.Key] = @($m.Backup) }   # first backup = state before Baze
      }
      Save-FsSetBackup
    }
    'set-all-done' {
      Build-Settings
      $ui.BtnExplorer.Visibility = 'Visible'
      Write-FsLog 'Settings saved. Some only show up after restarting Explorer or signing in again.'
    }
    'error'     { Write-FsLog "Error: $($m.Text)" }
  }
}

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(150)
$pulse = New-Object Windows.Media.Animation.DoubleAnimation(1.0, 0.3, (New-Object Windows.Duration([TimeSpan]::FromMilliseconds(800))))
$pulse.AutoReverse = $true
$pulse.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
$script:Pulsing = $false
$timer.Add_Tick({
  $m = $null
  while ($Queue.TryDequeue([ref]$m)) {
    try { Invoke-FsMessage $m } catch { Write-FsLog "UI error on '$($m.T)': $($_.Exception.Message)" }
  }
  for ($i = $Jobs.Count - 1; $i -ge 0; $i--) {
    $j = $Jobs[$i]
    if ($j.Handle.IsCompleted) {
      try { [void]$j.PS.EndInvoke($j.Handle) } catch { Write-FsLog "Job $($j.Name): $($_.Exception.Message)" }
      foreach ($e in $j.PS.Streams.Error) { Write-FsLog "Job $($j.Name): $e" }
      $j.PS.Dispose(); $j.RS.Dispose()
      $Jobs.RemoveAt($i)
      Write-FsLog "End: $($j.Name)" -FileOnly
    }
  }
  if ($Jobs.Count -gt 0 -and -not $script:Pulsing) {
    $ui.ActDot.Fill = Br '#B9A6FF'; $ui.ActDot.BeginAnimation([Windows.UIElement]::OpacityProperty, $pulse); $script:Pulsing = $true
  } elseif ($Jobs.Count -eq 0 -and $script:Pulsing) {
    $ui.ActDot.BeginAnimation([Windows.UIElement]::OpacityProperty, $null); $ui.ActDot.Opacity = 1
    $ui.ActDot.Fill = Br $C_OK; $ui.ActNow.Text = 'Ready'; $script:Pulsing = $false
    Update-SetCount
  }
})

# ---------------------------------------------------------------- events
$Pages = @{ Overview = $ui.PageOverview; Drivers = $ui.PageDrivers; Apps = $ui.PageApps; Debloat = $ui.PageDebloat; Settings = $ui.PageSettings; Finish = $ui.PageFinish }
foreach ($pg in $Pages.Values) { [Windows.Controls.Grid]::SetRow($pg, 1) }   # row 0 is the update notice
$ui.BtnUpdateClose.Add_Click({ $ui.UpdateBanner.Visibility = 'Collapsed' })
function Show-Page([string]$Page) { foreach ($k in $Pages.Keys) { $Pages[$k].Visibility = $(if ($k -eq $Page) { 'Visible' } else { 'Collapsed' }) } }
$ui.NavOverview.Add_Checked({ Show-Page 'Overview' })
$ui.NavDrivers.Add_Checked({ Show-Page 'Drivers' })
$ui.NavApps.Add_Checked({
  Show-Page 'Apps'
  if (-not $script:WingetPath -and -not (Test-FsJob 'winget')) { Start-FsJob 'winget' $JobWinget @($Cards.Values | ForEach-Object { @{ Id = $_.App.Id; Name = $_.App.Name } }) }
})
$ui.NavDebloat.Add_Checked({
  Show-Page 'Debloat'
  if ($null -eq $script:DebFound -and -not (Test-FsJob 'deb-scan')) { Start-FsJob 'deb-scan' $JobBloatScan $BloatList }
})
$ui.NavSettings.Add_Checked({ Show-Page 'Settings' })
$ui.NavFinish.Add_Checked({ Show-Page 'Finish'; Update-FinishSummary })

$ui.BtnMin.Add_Click({ $window.WindowState = 'Minimized' })
$ui.BtnMax.Add_Click({ $window.WindowState = $(if ($window.WindowState -eq 'Maximized') { 'Normal' } else { 'Maximized' }) })
$ui.BtnX.Add_Click({ $window.Close() })

$ui.BtnBiosHelp.Add_Click({ $ui.BiosHelp.Visibility = $(if ($ui.BiosHelp.Visibility -eq 'Visible') { 'Collapsed' } else { 'Visible' }) })
$ui.BtnBiosDownload.Add_Click({
  if (-not $script:BiosLatest) { return }
  $ui.BtnBiosDownload.IsEnabled = $false
  Start-FsJob 'bios-dl' $JobBiosDownload $script:BiosLatest
})

$ui.BtnWuSearch.Add_Click({
  $ui.BtnWuSearch.IsEnabled = $false
  $ui.BtnWuInstall.Visibility = 'Collapsed'
  $ui.WuList.Children.Clear()
  Start-FsJob 'wu-search' $JobWuSearch $null
})
$ui.BtnWuInstall.Add_Click({
  $ids = @($script:WuChecks | Where-Object { $_.IsChecked -and $_.IsEnabled } | ForEach-Object { [string]$_.Tag })
  if ($ids.Count -eq 0) { return }
  $ui.BtnWuInstall.Visibility = 'Collapsed'
  $ui.BtnWuSearch.IsEnabled = $false
  foreach ($cb in $script:WuChecks) { $cb.IsEnabled = $false }
  Start-FsJob 'wu-install' $JobWuInstall @{ Ids = $ids }
})

$ui.BtnSelectNone.Add_Click({ foreach ($c in $Cards.Values) { if ($c.Toggle.IsEnabled) { $c.Toggle.IsChecked = $false } } })
$ui.BtnInstall.Add_Click({
  $sel = @($Cards.Values | Where-Object { $_.Toggle.IsChecked -and $_.Toggle.IsEnabled } |
    ForEach-Object { @{ Id = $_.App.Id; Source = $_.App.Source; Name = $_.App.Name; Location = $_.App.Location } })
  if ($sel.Count -eq 0) { return }
  $script:AppsRunning = $true
  foreach ($c in $Cards.Values) { $c.Toggle.IsEnabled = $false }
  foreach ($s in $sel) { Set-CardStatus $Cards[$s.Id] 'Waiting...' $C_FAINT }
  $ui.AppProgress.Maximum = $sel.Count
  $ui.AppProgress.Value = 0
  $ui.AppProgress.Visibility = 'Visible'
  $ui.BtnInstall.IsEnabled = $false
  $ui.BtnSelectNone.IsEnabled = $false
  $ui.SelCount.Text = "Installing $($sel.Count) app(s)..."
  Start-FsJob 'apps' $JobApps @{ Winget = $script:WingetPath; Apps = $sel }
  Update-UpgButtons
})

$ui.BtnUpgSearch.Add_Click({ Start-FsUpgradeScan })
$ui.BtnUpgPick.Add_Click({
  $open = @($script:UpgUi.Values | Where-Object { $_.Check.IsEnabled })
  $all = @($open | Where-Object { $_.Check.IsChecked }).Count -eq $open.Count
  foreach ($u in $open) { $u.Check.IsChecked = -not $all }
})
$ui.BtnUpgInstall.Add_Click({
  # keep the order of the list, so winget itself is updated last
  $sel = @(foreach ($id in $script:UpgOrder) {
    $u = $script:UpgUi[$id]
    if ($u -and $u.Check.IsChecked -and $u.Check.IsEnabled) {
      @{ Id = $u.Pkg.Id; Name = $u.Pkg.Name; Version = $u.Pkg.Version; Available = $u.Pkg.Available; Source = $u.Pkg.Source } } })
  if ($sel.Count -eq 0) { return }
  $script:UpgRunning = $true
  $script:UpgRun = @{ Ok = 0; Fail = 0 }
  foreach ($u in $script:UpgUi.Values) { $u.Check.IsEnabled = $false }
  foreach ($s in $sel) { $st = $script:UpgUi[$s.Id].Status; $st.Visibility = 'Visible'; $st.Text = 'Waiting...'; $st.Foreground = Br $C_FAINT }
  $ui.UpgProgress.Maximum = $sel.Count
  $ui.UpgProgress.Value = 0
  $ui.UpgProgress.Visibility = 'Visible'
  $ui.UpgStatus.Text = "Updating $($sel.Count) app(s)..."; $ui.UpgStatus.Foreground = Br $C_MUTED
  Update-UpgButtons
  Update-SelCount
  Start-FsJob 'app-upgrade' $JobUpgrade @{ Winget = $script:WingetPath; Pkgs = $sel }
})

$ui.BtnDebNone.Add_Click({ foreach ($u in $script:DebUi.Values) { if ($u.Check.IsEnabled) { $u.Check.IsChecked = $false } } })
$ui.BtnDebRemove.Add_Click({
  $sel = @($script:DebUi.Values | Where-Object { $_.Check.IsChecked -and $_.Check.IsEnabled } | ForEach-Object { $_.Def })
  if ($sel.Count -eq 0) { return }
  $names = ($sel | ForEach-Object { "   $([char]0x2022) $($_.Title)" }) -join "`n"
  $q = [Windows.MessageBox]::Show("Remove these apps for every user on this PC?`n`n$names`n`nYou can reinstall them from the Microsoft Store at any time.", 'Baze', 'YesNo', 'Question')
  if ($q -ne 'Yes') { return }
  $script:DebRunning = $true
  foreach ($u in $script:DebUi.Values) { $u.Check.IsEnabled = $false }
  foreach ($d in $sel) { $u = $script:DebUi[$d.Key]; $u.Status.Visibility = 'Visible'; $u.Status.Text = 'Waiting...'; $u.Status.Foreground = Br $C_FAINT }
  $ui.DebProgress.Maximum = $sel.Count
  $ui.DebProgress.Value = 0
  $ui.DebProgress.Visibility = 'Visible'
  $ui.BtnDebRemove.IsEnabled = $false
  $ui.BtnDebNone.IsEnabled = $false
  $ui.DebCount.Text = "Removing $($sel.Count) app(s)..."
  Start-FsJob 'debloat' $JobDebloat @{ Items = @($sel | ForEach-Object { @{ Key = $_.Key; Title = $_.Title; Match = $_.Match } }) }
})

$ui.BtnSetApply.Add_Click({
  $sel = @(foreach ($c in (Get-FsSettingChanges)) {
    $d = $c.Def
    if ($c.Done) { @{ Key = $d.Key; Title = $d.Title; Mode = 'revert'; Items = (Get-FsRevertItems $d) } }
    else { @{ Key = $d.Key; Title = $d.Title; Mode = 'apply'; Items = $d.Items } } })
  if ($sel.Count -eq 0) { return }
  $ui.BtnSetApply.IsEnabled = $false
  Start-FsJob 'settings' $JobSettings @{ Settings = $sel }
})
$ui.BtnExplorer.Add_Click({
  Write-FsLog 'Restarting Windows Explorer (taskbar and Explorer windows)...'
  Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
  $ui.BtnExplorer.Visibility = 'Collapsed'
})

$ui.BtnReport.Add_Click({ try { Export-FsReport } catch { Write-FsLog "Report failed: $($_.Exception.Message)" } })
$ui.BtnRemove.Add_Click({
  if ($Jobs.Count -gt 0) {
    [void][Windows.MessageBox]::Show('Baze is still working. Please wait until the status dot turns green.', 'Baze')
    return
  }
  Invoke-FsSelfRemoval
})
$ui.BtnClose.Add_Click({ $window.Close() })
$ui.BtnLogToggle.Add_Click({ Show-Log ($ui.LogDrawer.Visibility -ne 'Visible') })

$script:ForceClose = $false
$window.Add_Closing({
  param($s, $e)
  if (-not $script:ForceClose -and ((Test-FsJob 'apps') -or (Test-FsJob 'debloat') -or (Test-FsJob 'app-upgrade') -or (Test-FsJob 'drv-install') -or (Test-FsJob 'wu-install') -or (Test-FsJob 'settings'))) {
    $r = [Windows.MessageBox]::Show('Installs are still running. Close anyway?', 'Baze', 'YesNo', 'Warning')
    if ($r -ne 'Yes') { $e.Cancel = $true }
  }
})

# ---------------------------------------------------------------- glass window: blur behind it
# The rounded shape itself comes from WindowChrome.CornerRadius (kept up to date by WPF on every move/resize).
Add-Type -Namespace FsNative -Name Win -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)] public struct AccentPolicy { public int AccentState; public int AccentFlags; public uint GradientColor; public int AnimationId; }
[StructLayout(LayoutKind.Sequential)] public struct WinCompAttrData { public int Attribute; public IntPtr Data; public int SizeOfData; }
[DllImport("user32.dll")] public static extern int SetWindowCompositionAttribute(IntPtr hwnd, ref WinCompAttrData data);
[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
[StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
[StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
[StructLayout(LayoutKind.Sequential)] public struct MINMAXINFO { public POINT Reserved, MaxSize, MaxPosition, MinTrackSize, MaxTrackSize; }
[StructLayout(LayoutKind.Sequential)] public struct MONITORINFO { public int Size; public RECT Monitor, Work; public uint Flags; }
[DllImport("user32.dll")] public static extern IntPtr MonitorFromWindow(IntPtr hwnd, uint flags);
[DllImport("user32.dll")] public static extern bool GetMonitorInfo(IntPtr mon, ref MONITORINFO mi);
// WM_GETMINMAXINFO: a maximised borderless window should fill the work area of its monitor, not cover the taskbar
public static IntPtr MaxHook(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled) {
  if (msg == 0x0024) {
    IntPtr mon = MonitorFromWindow(hwnd, 2);
    if (mon != IntPtr.Zero) {
      var mi = new MONITORINFO(); mi.Size = Marshal.SizeOf(typeof(MONITORINFO));
      if (GetMonitorInfo(mon, ref mi)) {
        var mmi = (MINMAXINFO)Marshal.PtrToStructure(lParam, typeof(MINMAXINFO));
        mmi.MaxPosition.X = mi.Work.Left - mi.Monitor.Left; mmi.MaxPosition.Y = mi.Work.Top - mi.Monitor.Top;
        mmi.MaxSize.X = mi.Work.Right - mi.Work.Left;       mmi.MaxSize.Y = mi.Work.Bottom - mi.Work.Top;
        Marshal.StructureToPtr(mmi, lParam, true);
      }
    }
  }
  return IntPtr.Zero;
}
public static int EnableBlur(IntPtr hwnd) {
  // ACCENT_ENABLE_BLURBEHIND: plain gaussian blur of whatever is behind the window (no acrylic noise)
  var p = new AccentPolicy { AccentState = 3, AccentFlags = 0, GradientColor = 0 };
  int size = Marshal.SizeOf(p); IntPtr ptr = Marshal.AllocHGlobal(size); Marshal.StructureToPtr(p, ptr, false);
  var d = new WinCompAttrData { Attribute = 19, Data = ptr, SizeOfData = size };
  int r = SetWindowCompositionAttribute(hwnd, ref d); Marshal.FreeHGlobal(ptr); return r; }
'@
$CornerRadius = 8   # matches the Windows 11 window corner
# strong enough that text stays readable even in front of a white window, still clearly see-through on dark backgrounds
$GlassTint = New-Object Windows.Media.LinearGradientBrush(
  [Windows.Media.Color]::FromArgb(0xA8, 0x2A, 0x18, 0x56), [Windows.Media.Color]::FromArgb(0x9E, 0x12, 0x0A, 0x2A), 45)
$SolidTint = New-Object Windows.Media.LinearGradientBrush(
  [Windows.Media.Color]::FromRgb(0x33, 0x20, 0x66), [Windows.Media.Color]::FromRgb(0x14, 0x0C, 0x2E), 45)
$ui.Frame.Background = $SolidTint

$window.Add_SourceInitialized({
  if ($Snapshot) { return }
  try {
    $hwnd = (New-Object Windows.Interop.WindowInteropHelper($window)).Handle
    [Windows.Interop.HwndSource]::FromHwnd($hwnd).CompositionTarget.BackgroundColor = [Windows.Media.Colors]::Transparent
    $v = 1; [void][FsNative.Win]::DwmSetWindowAttribute($hwnd, 20, [ref]$v, 4)   # dark window frame
    $v = 2; [void][FsNative.Win]::DwmSetWindowAttribute($hwnd, 33, [ref]$v, 4)   # Windows 11 rounded corners
    if ([FsNative.Win]::EnableBlur($hwnd) -ne 0) { $ui.Frame.Background = $GlassTint; Write-FsLog 'Blur behind window enabled.' -FileOnly }
    # maximise to the monitor's work area so the taskbar stays visible
    $script:MaxHookDelegate = [Delegate]::CreateDelegate([Windows.Interop.HwndSourceHook], [FsNative.Win].GetMethod('MaxHook'))
    [Windows.Interop.HwndSource]::FromHwnd($hwnd).AddHook($script:MaxHookDelegate)
  } catch { Write-FsLog "Blur not available: $($_.Exception.Message)" -FileOnly }
})
$window.Add_StateChanged({
  $max = $window.WindowState -eq 'Maximized'
  $ui.Frame.CornerRadius = New-Object Windows.CornerRadius($(if ($max) { 0 } else { $CornerRadius }))
  # the WM_GETMINMAXINFO hook sizes the maximised window to the work area exactly, so no padding is needed
  $ui.Frame.Margin = Th 0 0 0 0
  $ui.Frame.BorderThickness = $(if ($max) { Th 0 0 0 0 } else { Th 1 1 1 1 })
  $ui.BtnMax.Content = $(if ($max) { [string][char]0xE923 } else { [string][char]0xE922 })
})

# Smooth start: the window opens with its glass first, the content fades in once the first frame is drawn,
# and the background checks only start after that, so creating their runspaces cannot stall the animation.
function Start-FsFade($El, [double]$From, [double]$To, [int]$Ms) {
  $a = New-Object Windows.Media.Animation.DoubleAnimation($From, $To, [Windows.Duration]::new([TimeSpan]::FromMilliseconds($Ms)))
  $a.EasingFunction = New-Object Windows.Media.Animation.CubicEase -Property @{ EasingMode = 'EaseOut' }
  $El.BeginAnimation([Windows.UIElement]::OpacityProperty, $a)
}
$script:Started = $false
$window.Add_ContentRendered({
  if ($script:Started) { return }; $script:Started = $true
  if (-not $Snapshot) {
    Start-FsFade $ui.Root 0 1 260
    $sh = New-Object Windows.Media.Animation.DoubleAnimation(10, 0, [Windows.Duration]::new([TimeSpan]::FromMilliseconds(320)))
    $sh.EasingFunction = New-Object Windows.Media.Animation.CubicEase -Property @{ EasingMode = 'EaseOut' }
    $ui.RootShift.BeginAnimation([Windows.Media.TranslateTransform]::YProperty, $sh)
  }
  $kick = New-Object Windows.Threading.DispatcherTimer
  $kick.Interval = [TimeSpan]::FromMilliseconds($(if ($Snapshot) { 0 } else { 340 }))
  $kick.Add_Tick({
    $this.Stop()
    # look for a newer release, except in a git checkout (development), right after an update,
    # when switched off, or without write access to the Baze folder
    $canWrite = $false
    try { $probe = Join-Path $AppRoot '.write-test'; [IO.File]::WriteAllText($probe, ''); Remove-Item $probe -Force; $canWrite = $true } catch { }
    if (-not ($NoUpdate -or $Snapshot -or $UpdatedFrom -or (Test-Path (Join-Path $AppRoot '.git'))) -and $canWrite) {
      Start-FsJob 'update' $JobUpdate @{ Current = $Version; Repo = $UpdateRepo; Script = (Join-Path $AppRoot 'Baze.ps1') }
    }
    Start-FsJob 'scan' $JobScan $null
    Start-FsJob 'deb-scan' $JobBloatScan $BloatList
    Start-FsJob 'winget' $JobWinget @($Cards.Values | ForEach-Object { @{ Id = $_.App.Id; Name = $_.App.Name } })
  })
  $kick.Start()
})

# ---------------------------------------------------------------- start
$mode = if ($IsInstalledCopy) { 'copy on this PC' } elseif ($IsRemovable) { 'USB stick' } else { "folder '$(Split-Path $AppRoot -Leaf)'" }
$ui.ModeText.Text = "v$Version  /  $mode" + $(if ($IsAdmin) { '' } else { '  /  read-only (no admin)' })
$ui.ModeText.ToolTip = $AppRoot

$script:LogBox = $ui.LogBox
$script:ActNow = $ui.ActNow
# step rail numbers as centred shapes, coloured like the step label (white when active, muted otherwise)
foreach ($nav in 'NavOverview', 'NavDrivers', 'NavApps', 'NavDebloat', 'NavSettings', 'NavFinish') {
  $rb = $ui[$nav]
  $g = New-Glyph ([string]$rb.Tag) 9
  $bind = New-Object Windows.Data.Binding('Foreground')
  $bind.RelativeSource = New-Object Windows.Data.RelativeSource([Windows.Data.RelativeSourceMode]::FindAncestor, [Windows.Controls.RadioButton], 1)
  [void]$g.SetBinding([Windows.Shapes.Shape]::FillProperty, $bind)
  $rb.Tag = $g
}
# logo in the title bar and as taskbar icon
foreach ($pair in @(@('logo-mark.png', 'img'), @('Baze.ico', 'icon'))) {
  $lf = Join-Path $AppRoot "assets\$($pair[0])"
  if (Test-Path $lf) {
    try {
      if ($pair[1] -eq 'img') {
        $bi = New-Object Windows.Media.Imaging.BitmapImage
        $bi.BeginInit(); $bi.UriSource = New-Object Uri($lf); $bi.CacheOption = 'OnLoad'; $bi.EndInit(); $bi.Freeze()
        $ui.LogoImg.Source = $bi; [Windows.Media.RenderOptions]::SetBitmapScalingMode($ui.LogoImg, 'HighQuality')
      } else {
        # BitmapFrame keeps every size in the .ico, so Windows can pick the sharp 16/24/32/48 px one
        $window.Icon = [Windows.Media.Imaging.BitmapFrame]::Create((New-Object Uri($lf)), 'None', 'OnLoad')
      }
    } catch { }
  }
}
if ($UpdatedFrom) {
  Write-FsLog "Updated from $UpdatedFrom to $Version."
  Show-UpdateBanner "Updated to B$([char]0x039B)ZE $Version" ("From $UpdatedFrom. What's new: " + ($WhatsNew -join '  /  ')) 0xE73E $true
}
Write-FsLog "Baze $Version started, admin rights: $(if ($IsAdmin) { 'yes' } else { 'no' }), folder: $AppRoot"
Write-FsLog "Log file: $LogFile"
Build-AppCards
Build-Settings
Update-SelCount
Update-UpgButtons
# placeholder rows with the final labels, so the overview keeps its height while the hardware is read
$ix = 0; $labels = 'Motherboard', 'BIOS', 'Processor', 'Graphics', 'Memory', 'Windows'
foreach ($l in $labels) { $ix++; Add-SpecRow $l ([string][char]0x2014) $null ($ix -eq $labels.Count) }
if ($Snapshot) { $ui.Root.Opacity = 1; $ui.RootShift.Y = 0 }
$timer.Start()

if ($Snapshot) {
  New-Item -ItemType Directory -Force -Path $Snapshot | Out-Null
  $window.WindowStartupLocation = 'Manual'; $window.Left = -32000; $window.Top = -32000
  $window.ShowActivated = $false; $window.ShowInTaskbar = $false
  $snap = New-Object Windows.Threading.DispatcherTimer
  $snap.Interval = [TimeSpan]::FromSeconds(50)
  $snap.Add_Tick({
    $snap.Stop()
    foreach ($pg in @(@('NavOverview', 'page1'), @('NavDrivers', 'page2'), @('NavApps', 'page3'), @('NavApps', 'page3-log'), @('NavApps', 'page3-updates'), @('NavDebloat', 'page4'), @('NavSettings', 'page5'), @('NavFinish', 'page6'))) {
      $ui[$pg[0]].IsChecked = $true
      Show-Log ($pg[1] -eq 'page3-log')
      $window.Dispatcher.Invoke([action] {}, [Windows.Threading.DispatcherPriority]::Background)
      $window.UpdateLayout()
      if ($pg[1] -eq 'page3-updates') { $ui.AppsScroll.ScrollToEnd() } else { $ui.AppsScroll.ScrollToTop() }   # the updates sit below the app grid
      $window.UpdateLayout()
      $root = $ui.Frame
      $bmp = New-Object Windows.Media.Imaging.RenderTargetBitmap([int]$root.ActualWidth, [int]$root.ActualHeight, 96, 96, [Windows.Media.PixelFormats]::Pbgra32)
      $bmp.Render($root)
      $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
      $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($bmp))
      $fs = [IO.File]::Create((Join-Path $Snapshot "fs_$($pg[1]).png")); $enc.Save($fs); $fs.Close()
    }
    $script:ForceClose = $true
    $window.Close()
  })
  $snap.Start()
}

try {
  [void]$window.ShowDialog()
} catch {
  Write-FsLog "Crash: $($_.Exception.Message)"
  [void][Windows.MessageBox]::Show("Baze stopped unexpectedly:`n$($_.Exception.Message)", 'Baze')
}
$timer.Stop()
