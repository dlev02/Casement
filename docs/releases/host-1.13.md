# Casement Host 1.13

Host 1.13 goes with Casement 1.4 (build 15), on TestFlight now and on the App Store after review.
The device's side is in the [Casement 1.4 notes](1.4.md).

## Which file do I need?

| Your computer | Download |
| --- | --- |
| **Mac** (macOS 26 or later) | `Casement-Host-1.13-mac.dmg`: open it and drag Casement Host to Applications |
| **Windows PC** (most PCs: Intel or AMD) | `Casement-Host-Setup-x64.exe` |
| **Windows on Arm** (Snapdragon, Surface Pro X and similar) | `Casement-Host-Setup-arm64.exe` |

Not sure which Windows you have? Settings > System > About > System type says "x64-based" or
"ARM-based". The other files (the zips, `appcast.xml`, `windows-update.json` and the checksums) are
what Casement Host's own updater uses; you don't need them.

Already have Casement Host? It updates itself (Settings > General > Updates checks at once), and
keeps your pairings and settings.

## Your fingers on a Mac, as real touches (Mac)

On macOS 27, Casement Host gives the Mac a touchscreen for the display you're streaming, so Direct
Touch on an iPhone or iPad (Casement 1.4) reaches it as real touches: drag windows by the title bar,
resize from an edge, pinch, scroll and touch and hold for the context menu, the way macOS handles a
finger. The curtain lets the touches through. Where fingers touch is kept out of Casement Host's
log. On macOS 26 nothing changes.

## One device on the screen at a time (Mac and PC)

When a second device opens the screen, the first is told where it went ("Now on …") and its
session ends, and the second waits for the first's virtual display or fitted resolution to be put
back before it starts. Before, both could hold the screen and undo each other's display. File
transfers and availability checks don't take the screen.

## The Search button toggles (Mac and PC)

Tapping Search again now closes what it opened: Raycast on a Mac (which ignored the shortcut
Casement sent, so Casement opens and closes it directly) and Windows Search on a PC (Windows-S
doesn't close it, so Casement presses Escape).

## A black screen with the lid closed (Mac)

With a MacBook's lid closed at the lock screen and only virtual displays connected, macOS gave
Casement (and Screen Sharing) no picture at all, and the host kept retrying. After two silent starts
the session now removes its virtual displays and streams the main display, and the next session
tries a virtual display again. A virtual display, or a BetterDisplay screen Casement turned on, is
also now removed after the last session however the session ended.

## A display of the device's own size (PC, early)

With a virtual display driver that speaks SudoVDA's protocol installed (Apollo's SudoVDA works),
fitting a PC's display to your device now adds a display of the device's exact pixels and makes it
the main one, leaving the PC's own monitor as it is, instead of switching the monitor to its closest
mode. It goes away when the device disconnects. Without such a driver, nothing changes. This hasn't
been tried on many PCs yet; Casement's own signed driver comes later.

## Smaller things

- Casement Host for Windows: the page scrolls with the mouse wheel when the pointer is over the
  sidebar, and the PC's restart screen says Casement Host instead of the old name.
- The Help pages and the README describe the newest features, unlocking and display fitting
  correctly.

The Mac app and DMG are signed with Developer ID and notarized by Apple.
