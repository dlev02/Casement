# Casement Host 1.12

Host 1.12 goes with Casement 1.3 (build 14), which is on TestFlight and submitted to the App Store.
It's the first PC release since [Host 1.9](host-1.9.md), so a PC also gets what changed in between;
a Mac already had most of it in 1.10 and 1.11.

## A PC left parked by Remote Desktop comes back (PC)

When you unlock a PC through Remote Desktop and then disconnect, Windows leaves your session off the
PC's own screen. Casement Host runs inside that session, so every device saw "The PC is locked" with
no picture until someone signed in at the PC.

With **Control administrator prompts and apps** on, Casement Host Service now puts the session back
on the PC's screen when a device connects. It lands locked: the PC's screen never sits open, and
Windows still asks for the PIN or password. The service leaves the session alone while it's in use
over Remote Desktop or someone else is signed in at the PC.

The host and the service now agree a version, so a service installed by Host 1.8 to 1.11 keeps
working; to get the new step, turn Control administrator prompts and apps off and on once.

## Unlocking a locked PC from your device (PC)

Casement 1.3 (14) can unlock a PC it finds locked: save the PIN or password you sign in with, and
Casement types it at the PC's lock screen. That goes through Casement Host Service, so it needs
Control administrator prompts and apps on.

## Sharper text (PC)

Sharp Text and Balanced keep more detail in still text, as on the Mac since Host 1.11.

## Safety (Mac and PC)

- Removing a device in Settings now also ends a sign-in it still had under way, and the host checks
  the paired list again when the device answers.
- A received file's name is checked character by character, and saving refuses any place outside
  the receive folder (Mac; the PC already split names this way).

## Tailscale recognised (Mac)

On some Macs, Tailscale's command-line tool prints an error instead of its status, so Casement Host
said Tailscale wasn't running although devices connected through it
([#27](https://github.com/dlev02/Casement/issues/27)). The host now falls back to looking for a
Tailscale address on the Mac, and problem reports show what the tool printed.

## Getting the update

With Install Updates Automatically on (the default), Casement Host checks automatically and installs
when idle; Settings > General > Updates checks at once.

- **Mac:** `Casement-Host-1.12-mac.dmg`: open it and drag Casement Host to Applications.
- **Windows:** `Casement-Host-Setup-x64.exe` (most PCs) or `Casement-Host-Setup-arm64.exe`.

Saved pairings and settings stay in place. The Mac app and DMG are signed with Developer ID and
notarized by Apple.
