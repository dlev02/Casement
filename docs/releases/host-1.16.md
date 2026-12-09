# Casement Host 1.16

Host 1.16 is a Mac release: a session that freezes no longer takes your Mac's screen with it, and
the menu says what's connected once, with a Disconnect button beside it. Casement Host for Windows
stays on 1.15. What came in 1.15 is in the [Host 1.15 notes](host-1.15.md).

## Which file do I need?

| Your computer | Download |
| --- | --- |
| **Mac** (macOS 26 or later) | `Casement-Host-1.16-mac.dmg`: open it and drag Casement Host to Applications |
| **Windows PC** (most PCs: Intel or AMD) | `Casement-Host-Setup-x64.exe` (still 1.15) |
| **Windows on Arm** (Snapdragon, Surface Pro X and similar) | `Casement-Host-Setup-arm64.exe` (still 1.15) |

Not sure which Windows you have? Settings > System > About > System type says "x64-based" or
"ARM-based". The other files (the zip, `appcast.xml`, `windows-update.json` and the checksums) are
what Casement Host's own updater uses; you don't need them.

Already have Casement Host? It updates itself (Settings > General > Updates checks at once), and
keeps your pairings and settings.

## A frozen session lets go of your Mac

- A session could freeze for good when the Mac's displays changed just after a connection began.
  The device's picture stopped, and at the Mac the screen was an empty desktop with every window
  stranded on Casement's virtual display, until Casement Host was quit. Stopping the video encoder
  no longer waits on macOS, which is where the freeze was seen.
- Casement Host now checks every few seconds that each session still answers. One that doesn't is
  ended from outside: the connection closes, held keys are released, the virtual display goes away
  and your windows come back, without quitting anything.
- If that ever happens, Casement Host saves where it was stuck to
  `~/Library/Logs/Casement Host/Diagnostics`, which is what to attach to a bug report.

## A menu that says it once

- The top of the menu reads "Connected to ⟨device⟩" once, in place of the doubled
  "ConnectedConnected".
- Each connected device has a Disconnect button on its row, so you can end a session from the Mac
  without quitting Casement Host.

## Smaller things

- While a password field has the Mac's keyboard focus, the device now says "A password field is
  focused" instead of suggesting typing is blocked.

The Mac app and DMG are signed with Developer ID and notarized by Apple.
