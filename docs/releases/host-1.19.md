# Casement Host 1.19

Host 1.19 is a Mac release: Mac windows resize quickly and reliably when you rotate an iPhone with
Fit Display and Fill Windows turned on, and **Share a Window…** adds Quick Setup for running your
own browser sharing server. Casement Host for Windows stays on 1.18. It pairs with Casement 1.6
(build 19) on iPhone, iPad, Mac and Apple Vision Pro ([Casement 1.6 notes](1.6.md)). What came in
1.18 is in the [Host 1.18 notes](host-1.18.md).

## Which file do I need?

| Your computer | Download |
| --- | --- |
| **Mac** (macOS 26 or later) | `Casement-Host-1.19-mac.dmg`: open it and drag Casement Host to Applications |
| **Windows PC** (most PCs: Intel or AMD) | `Casement-Host-Setup-x64.exe` (still 1.18) |
| **Windows on Arm** (Snapdragon, Surface Pro X and similar) | `Casement-Host-Setup-arm64.exe` (still 1.18) |

Not sure which Windows you have? Settings > System > About > System type says "x64-based" or
"ARM-based". The other files (the zip, `appcast.xml`, `windows-update.json` and the checksums) are
what Casement Host's own updater uses; you don't need them.

Already have Casement Host? It updates itself (Settings > General > Updates checks at once), and
keeps your pairings and settings.

## Mac windows keep up when you rotate your iPhone

- Rotating an iPhone between portrait and landscape with Fit Display and Fill Windows enabled could
  leave the front Mac window tall and narrow for several seconds—or stuck until you nudged it.
- Small 1–2 pt iOS safe-area fluctuations no longer trigger back-to-back virtual display rebuilds,
  portrait virtual displays retry switching to 2× HiDPI mode as soon as macOS exposes it, and
  trailing display notifications no longer restart capture when the live display hasn't changed.
- Fill Windows now waits for the virtual display swap to finish, resizes the focused window first
  before capture streams the new frame, retries once when macOS or Electron clamps a cross-shape
  resize, and never falls back to the built-in display mid-swap.

## Quick Setup for browser window sharing

- **Share a Window…** adds a guided **Quick Setup** path for the separate Casement Relay preview
  over Tailscale Funnel, with a private setup code and link duration picker
  ([setup](../../GuestRelay/README.md)).

The Mac app and DMG are signed with Developer ID and notarized by Apple.
