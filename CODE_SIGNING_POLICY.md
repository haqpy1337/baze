# Code signing policy

Baze has applied for free code signing through the SignPath Foundation. Once the application is
approved, release binaries (`Baze.exe` and `Baze.ps1`) carry this signature:

> Free code signing provided by [SignPath.io](https://about.signpath.io), certificate by [SignPath Foundation](https://signpath.org)

Until then, releases are unsigned.

## How releases are built and signed

- Every release is built by GitHub Actions on GitHub-hosted Windows runners from the tagged source
  in this repository ([`.github/workflows/release.yml`](.github/workflows/release.yml),
  [`tools/Build-Release.ps1`](tools/Build-Release.ps1)). Nothing is built or signed on a personal computer.
- `Baze.exe` is compiled from [`tools/launcher/BazeLauncher.cs`](tools/launcher/BazeLauncher.cs).
  `Baze.ps1` is the app itself. Both are signed; all other files are data (JSON, images, text).
- What gets signed is defined in [`.signpath/artifact-configuration.xml`](.signpath/artifact-configuration.xml).
  The product name must be `Baze` and the product version must match the release.
- Every signing request is approved by hand before a release is published.
- Baze contains no third-party binaries.

## Team roles

| Role | Members |
|---|---|
| Committers and reviewers | [haqpy1337](https://github.com/haqpy1337) |
| Approvers | [haqpy1337](https://github.com/haqpy1337) |

Changes by anyone else (pull requests) are reviewed by a committer before they are merged.
All team members use multi-factor authentication for GitHub and SignPath.

## Privacy policy

Baze collects no personal data and has no telemetry, analytics or accounts. It only contacts these
services, all of which are needed for what it does:

| When | Service | What is sent |
|---|---|---|
| On start | GitHub (`api.github.com`, `github.com`) | A request for the latest Baze release; if there is a newer one, its ZIP and `.sha256` file are downloaded |
| On start, ASUS boards only | ASUS support website (`rog.asus.com`) | The motherboard model, to look up the matching drivers and the latest BIOS |
| When you download a driver or BIOS | ASUS download server (`dlcdnets.asus.com`) | A normal file download |
| On start, MSI boards only | MSI support website (`www.msi.com`) | The motherboard model, to look up the matching drivers and the latest BIOS |
| When you download a driver or BIOS | MSI download server (`download.msi.com`) | A normal file download |
| On start, and when you install apps | winget / Microsoft Store (Microsoft) | The IDs of the apps to check or install, as winget always does |
| When you search for drivers via Windows Update | Windows Update (Microsoft) | The standard Windows Update request |
| When you click a link | The manufacturer's website in your browser | A normal page visit |

The privacy policies of those services apply to these requests. Installed apps come from their
publishers and have their own privacy policies.

Baze writes a log and a list of what it did to `%TEMP%\Baze` on your PC, and optionally an HTML
report to your desktop. Nothing is uploaded. "Remove Baze" on the Finish page deletes its files.

## Updates

On start, Baze asks GitHub for the latest release of this repository. If it is newer, Baze downloads
`Baze-<version>.zip`, checks it against the SHA-256 hash published with the release, checks that it
really is that version and, once releases are signed, that it is signed by the same publisher. Only
then are the new files copied over the old ones and Baze restarts. Updates are never applied while
drivers, apps or settings are being installed, and are skipped when Baze runs from a git checkout,
from a read-only folder, or with `-NoUpdate`. Every step is written to the log.

## System changes

Every change Baze makes to Windows is shown before it is applied: drivers and apps are only
installed when you choose them (driver installers run visibly), and the Windows settings page shows
the exact registry value each switch changes. Every setting can be switched back.
