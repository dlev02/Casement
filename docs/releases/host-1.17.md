# Casement Host 1.17

Host 1.17 is for both Mac and Windows. A video encoder that keeps failing no longer brings Casement
Host down with it, and the Mac's menu stops saying it can't accept connections once it can. What
came in 1.16 is in the [Host 1.16 notes](host-1.16.md).

## Which file do I need?

| Your computer | Download |
| --- | --- |
| **Mac** (macOS 26 or later) | `Casement-Host-1.17-mac.dmg`: open it and drag Casement Host to Applications |
| **Windows PC** (most PCs: Intel or AMD) | `Casement-Host-Setup-x64.exe` |
| **Windows on Arm** (Snapdragon, Surface Pro X and similar) | `Casement-Host-Setup-arm64.exe` |

Not sure which Windows you have? Settings > System > About > System type says "x64-based" or
"ARM-based". The other files (the zips, `appcast.xml`, `windows-update.json` and the checksums) are
what Casement Host's own updater uses; you don't need them.

Already have Casement Host? It updates itself (Settings > General > Updates checks at once), and
keeps your pairings and settings.

## A failing video encoder ends the session instead of crashing (Mac)

- On some Macs, Casement Host for Mac could crash over and over during a session. Its crash reports
  all ended inside macOS's video encoder.
- The encoder now runs on a thread of its own with plenty of room, never on the small threads the
  rest of a session shares.
- An encoder that keeps failing is no longer replaced as fast as macOS can refuse it. Casement Host
  waits a little longer before each new one. After the fifth failure in a row it ends the session,
  and the device says "This Mac's video encoder stopped working." instead of reconnecting into the
  same failure.

## The same rule on a PC (Windows)

- On a PC, an encoder that stopped answering was replaced at once, for good. Now it gets a few
  tries, then a growing wait between new encoders. After five in a row the device hears "This PC's
  video encoder stopped working."

## "Can't accept connections" only when it's true (Mac)

- After a restart, the Mac's menu could keep saying "Can't accept connections" even though Casement
  Host was listening and devices could connect.
- If the port really is busy, Casement Host now tries again on its own, waiting a little longer each
  time (up to 30 seconds). The message goes away as soon as it's listening.

The Mac app and DMG are signed with Developer ID and notarized by Apple.
