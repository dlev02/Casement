# Casement Host 1.21 for Mac

## Fix for connections stuck on “Starting the screen”

You could reach your Mac right away and still wait 20–30 seconds for the picture, even on the same Wi-Fi network. Sometimes the screen never appeared, and reconnecting made the problem worse.

Casement Host now finishes the first frame before it starts encoding the next one. If the encoder stops responding during startup, the host tries a fresh one sooner. Once the picture appears, streaming still supports up to 120 fps.

Update **Casement Host on your Mac**. No iPad update or new pairing is needed. To check now, open **Settings > General > Updates** in Casement Host.

## Downloads

- **Mac running macOS 26 or later** — [Download Casement Host 1.21](https://github.com/dlev02/Casement/releases/download/host-1.21/Casement-Host-1.21-mac.dmg). Open the disk image and drag Casement Host to Applications. The app and disk image are signed with Developer ID and notarized by Apple.
- **Windows** — [Host 1.20](https://github.com/dlev02/Casement/releases/tag/host-1.20) remains current. The Windows downloads below are unchanged.
