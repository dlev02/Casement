# Casement Host 1.15

Host 1.15 brings stability and cleanup fixes to both Mac and Windows, so your Mac's windows return
right away when you disconnect and an unattended Windows PC recovers on its own. What came in 1.14
is in the [Host 1.14 notes](host-1.14.md).

## Which file do I need?

| Your computer | Download |
| --- | --- |
| **Mac** (macOS 26 or later) | `Casement-Host-1.15-mac.dmg`: open it and drag Casement Host to Applications |
| **Windows PC** (most PCs: Intel or AMD) | `Casement-Host-Setup-x64.exe` |
| **Windows on Arm** (Snapdragon, Surface Pro X and similar) | `Casement-Host-Setup-arm64.exe` |

Not sure which Windows you have? Settings > System > About > System type says "x64-based" or
"ARM-based". The other files (the zips, `appcast.xml`, `windows-update.json` and the checksums) are
what Casement Host's own updater uses; you don't need them.

Already have Casement Host? It updates itself (Settings > General > Updates checks at once), and
keeps your pairings and settings.

## Your Mac windows come back right away (Mac)

- Ending a session while actively streaming could occasionally hang macOS screen capture teardown,
  leaving Casement's virtual display stuck as the main display with all your open windows stranded
  on it until you quit Casement Host. Capture and encoder shutdown are now bounded so teardown
  always finishes cleanly.
- Choosing Disconnect now removes Casement's virtual display right away instead of waiting 60
  seconds, so your windows return to your Mac's screen immediately. Unexpected drops and handoffs
  still keep the 60-second grace period so a quick reconnect stays seamless.

## Cleaner reconnects and Curtain (Mac)

- Reconnecting from the same device replaces its older session instead of showing the device twice
  on the Mac, and Curtain no longer stays up after a session ends.
- Raising Curtain no longer flashes the Mac's screen black first.

## Steadier Windows Host and automatic crash recovery (Windows)

- Fixed native crashes that could hit a few seconds after returning from the lock screen or a UAC
  prompt, during update shutdown, or after an audio device timeout.
- Stopped stale audio drain bursts from flooding Casement Host's log file.
- If Casement Host for Windows ever exits unexpectedly in the background, a lightweight watchdog now
  restarts it automatically (backing off and stopping after repeated crashes), so an unattended PC
  doesn't stay offline until you sit down at it. Quitting from the tray or installing an update
  stops the watchdog cleanly.

## Smaller things

- Mac menu: fixed the double "ConnectedConnected" header and made the `⋯` button open its menu.
- Dictation: Send ⏎ now submits messages in apps like T3 Code.

The Mac app and DMG are signed with Developer ID and notarized by Apple.
