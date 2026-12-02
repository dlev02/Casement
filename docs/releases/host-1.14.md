# Casement Host 1.14

Host 1.14 goes with Casement 1.4 (build 16), on TestFlight now and on the App Store after review.
The device's side is in the [Casement 1.4 notes](1.4.md); what came in 1.13 is in the
[Host 1.13 notes](host-1.13.md).

## Which file do I need?

| Your computer | Download |
| --- | --- |
| **Mac** (macOS 26 or later) | `Casement-Host-1.14-mac.dmg`: open it and drag Casement Host to Applications |
| **Windows PC** (most PCs: Intel or AMD) | `Casement-Host-Setup-x64.exe` |
| **Windows on Arm** (Snapdragon, Surface Pro X and similar) | `Casement-Host-Setup-arm64.exe` |

Not sure which Windows you have? Settings > System > About > System type says "x64-based" or
"ARM-based". The other files (the zips, `appcast.xml`, `windows-update.json` and the checksums) are
what Casement Host's own updater uses; you don't need them.

Already have Casement Host? It updates itself (Settings > General > Updates checks at once), and
keeps your pairings and settings.

## No more getting stuck on Connecting (Mac)

On a slow or busy connection, video frames could pile up faster than they went out, and the
messages that tell the device the picture is ready waited behind them, so a phone could sit on
Connecting for good. The Mac now holds new frames while six are waiting, as the PC already did.

## Unlocking works the first time (Mac)

When Screen Sharing starts fresh on the Mac, it ignores typed keys for its first two seconds, so a
session that unlocked the Mac straight away lost the start of the password. Casement now waits for
that window to pass.

## Steadier virtual displays (Mac)

- Replacing Casement's virtual display at the same size no longer fails (macOS refuses two identical
  virtual displays, so the old one goes first).
- Restarting the picture on Casement's own virtual display keeps it instead of removing it.
- BetterDisplay is used only on a Mac that can't make its own virtual display, and an existing
  BetterDisplay screen is reused instead of a new one being added on every retry. Before, a passing
  failure could add 10 to 20 seconds to connecting.

## The keyboard follows text fields (Mac)

After a shortcut that moves to a text field (⌘L, ⌘F and the like), Escape or Return, Casement Host
checks where the typing goes and tells the device, so its keyboard opens for a text field and stays
closed when nothing takes typing.

## Smaller things

- Casement Host for Windows: the tray panel shows the PC's status once, in its header, instead of a
  second Connected heading.

The Mac app and DMG are signed with Developer ID and notarized by Apple.
