<p align="center"><img src="assets/logo.png" width="128" alt="BΛZE logo"></p>

<h1 align="center">BΛZE</h1>

<p align="center">Base setup for a fresh Windows PC &middot; version 1.3</p>

*Written BΛZE, said and typed "Baze": file names, folders and the repository use the plain spelling.*

Sets up a freshly installed Windows PC: reads the hardware, walks you through the drivers,
installs apps with one click, removes preinstalled bloat you pick, applies a few sensible Windows
settings and removes itself when you're done. Every step is shown in the activity bar and written to a log.

## Download

Get the latest `Baze-<version>.zip` from [Releases](https://github.com/haqpy1337/baze/releases), unpack it and run `Baze.exe`.
From version 1.1 on, Baze updates itself on start: you only download it once.
The `.sha256` file next to it lets you check the download:

```powershell
Get-FileHash .\Baze-1.3.zip -Algorithm SHA256
```

## Files

| File / folder | What it is |
|---|---|
| `Baze.exe` | Starts Baze and asks for administrator rights (in the release ZIP, built by `tools\Build-Release.ps1`) |
| `Start.cmd` | Same as `Baze.exe`, for running Baze straight from the source code |
| `Baze.ps1` | The app itself (PowerShell + WPF, nothing else to install) |
| `apps.json` | App list: winget ID, category, logo source, optional logo adjustment |
| `icons\` | App logos (transparent 128 px PNGs) and `SOURCES.txt` with where each came from |
| `tools\Update-Icons.ps1` | Downloads the logos again from the sources in `apps.json` |
| `assets\` | Baze logo (`logo.png`, `logo-mark.png`) and app icon (`Baze.ico`) |
| `tools\Build-Logo.ps1` | Redraws the Baze logo and icon from code |
| `tools\Build-Release.ps1` | Builds `Baze.exe` (source in `tools\launcher`) and the release ZIP |
| `autounattend.xml` | Optional: starts Baze automatically after Windows setup |

## Pages

1. **Overview** - motherboard, BIOS, CPU, graphics, memory, Windows. BIOS check for ASUS and MSI boards
   (compares with the latest version, downloads it on request and verifies the SHA-256 hash).
2. **Drivers** - a checklist in a sensible order (chipset, Wi-Fi, Bluetooth, Ethernet, audio,
   USB-C, graphics). On ASUS and MSI boards the right package is downloaded from the board maker, checked
   against its SHA-256 hash, unpacked and the vendor's installer is started. Other brands get a link to the driver page.
   Extra drivers can be searched for via Windows Update.
3. **Apps** - pick apps by logo; apps that are already installed are detected. Below the apps,
   **Updates** lists newer versions of everything winget knows on this PC (also apps Baze didn't
   install), checked automatically once winget is ready; update all of them or just the ones you pick.
4. **Debloat** - removes preinstalled apps you don't need, one by one: sponsored games such as
   Candy Crush, promo apps, Microsoft extras and the Xbox apps. Only apps found on this PC are listed,
   each with what it is, what stops working without it and the exact package name. Only sponsored
   games and apps Microsoft discontinued are preselected; anything with a downside is marked.
   Apps are removed for every user and from the Windows image (so new accounts don't get them),
   and can be reinstalled from the Microsoft Store. The Store, winget, Edge, Calculator, Photos,
   Notepad, Paint, Snipping Tool, Terminal, Media Player and the Xbox sign-in for games are never offered.
5. **Windows settings** - each one optional, showing the exact registry value it changes.
   Each switch shows the current state; switching one off restores the Windows default.
6. **Finish** - summary, HTML report on the desktop, self-removal and an optional restart.

## Usage

**By hand:** copy the `Baze` folder to a USB stick and run `Baze.exe` on the new PC.

**Automatically after setup:** put the `Baze` folder and `autounattend.xml` in the root of the
Windows install stick (see the notes inside the XML file if Rufus already created one).

## Development

```powershell
powershell -STA -ExecutionPolicy Bypass -File .\Baze.ps1 -SelfTest            # detection, driver plan and preinstalled apps and app updates, no window
powershell -STA -ExecutionPolicy Bypass -File .\Baze.ps1 -NoElevate           # window without admin rights
powershell -STA -ExecutionPolicy Bypass -File .\Baze.ps1 -NoUpdate            # don't look for a newer release
powershell -STA -ExecutionPolicy Bypass -File .\Baze.ps1 -Snapshot .\shots    # render every page off-screen as PNG
```

Logs are kept in `%TEMP%\Baze` while Baze is in use.

## Limits

- Direct driver and BIOS downloads only work for ASUS and MSI boards so far. They use the web APIs
  behind the ASUS and MSI support pages, which are not officially documented and may change. Every
  download is checked against the SHA-256 hash the board maker publishes, and the installers run
  visibly so you can confirm each step.
- The glass effect needs Windows 10 or 11; otherwise a solid background is used.
- `Baze.exe` is not code-signed yet, so Windows may show a SmartScreen warning when it was downloaded
  from the internet (choose *More info* > *Run anyway*). Started from a USB stick or via `autounattend.xml`,
  there is no warning. Code signing through the SignPath Foundation is planned.
- winget has no machine-readable output for `winget upgrade`, so Baze reads its table by column
  position. Packages whose ID winget shortens in that table (very long IDs) are shown but can't be
  selected; update those with `winget upgrade --name "<name>"`. Pinned packages are left out.
- The Riot Client is installed through the official VALORANT package (there is no standalone one in winget).

## Code signing policy

Releases are built by GitHub Actions from this repository. Signing through the SignPath Foundation
has been applied for; details, team roles and the privacy policy are in
[CODE_SIGNING_POLICY.md](CODE_SIGNING_POLICY.md).

## Privacy

Baze has no telemetry and uploads nothing. It only contacts GitHub (update check), ASUS or MSI (driver and
BIOS lookup on boards from those makers), winget / the Microsoft Store and Windows Update. See the
[privacy policy](CODE_SIGNING_POLICY.md#privacy-policy) for exactly what is sent.

## Trademarks

App names and logos are trademarks of their respective owners. Baze shows them only so you can
recognise the apps, and is not affiliated with or endorsed by any of them. Where each logo came from
is listed in `icons\SOURCES.txt`.

## License

MIT, see `LICENSE`.
