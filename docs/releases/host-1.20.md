# Casement Host 1.20

Host 1.20 is for both Mac and Windows: it brings lower-latency video streaming, smoother 60 fps browser window sharing, snappier pointer and window control, and faster file transfers. It pairs with Casement 1.6 on iPhone, iPad, Mac and Apple Vision Pro ([Casement 1.6 notes](1.6.md)). What came in 1.19 is in the [Host 1.19 notes](host-1.19.md).

## Which file do I need?

| Your computer | Download |
| --- | --- |
| **Mac** (macOS 26 or later) | `Casement-Host-1.20-mac.dmg`: open it and drag Casement Host to Applications |
| **Windows PC** (most PCs: Intel or AMD) | `Casement-Host-Setup-x64.exe` |
| **Windows on Arm** (Snapdragon, Surface Pro X and similar) | `Casement-Host-Setup-arm64.exe` |

Not sure which Windows you have? Settings > System > About > System type says "x64-based" or "ARM-based". The other files (the zips, `appcast.xml`, `windows-update.json` and the checksums) are what Casement Host's own updater uses; you don't need them.

Already have Casement Host? It updates itself (Settings > General > Updates checks at once), and keeps your pairings and settings.

## Browser window sharing up to 60 fps (Mac + Relay)

- **Share a Window…** now streams with hardware H.264 via WebCodecs up to 60 fps with up to 8 frames in flight, cutting bandwidth sharply during motion and scrolling while keeping up to 30 fps pipelined JPEG as a fallback for browsers or frames that need it ([relay setup](../../GuestRelay/README.md)).
- Window checks and icon rendering run off the main thread, so sharing or switching windows never stalls the Mac host menu bar or UI.

## Lower latency and snappier input on Mac

- Fixes capture timestamps on Apple Silicon so frame pacing and adaptive bitrate measure real frame intervals rather than raw clock ticks.
- Tunes VideoToolbox hardware encoding for lower latency and removes extra frame-buffer copies.
- Moves encoding and clipboard sizing off the main session actor and routes hot-path frames inline, so clicks and keystrokes never wait behind video frames.
- Coalesces pointer moves, drops an unnecessary virtual-device click delay, and caches passive window targeting while keeping live verification for clicks, keys, and pastes.

## Higher FPS headroom and smoother pacing on Windows

- Pipelines hardware encoding with two frames in flight and pooled Annex-B framing, paired with 1 MiB socket buffers and coalesced writes to keep 4K and 120 Hz streams steadier under heavy motion.
- Uses sub-millisecond high-resolution waitable timers in place of coarse 15.6 ms sleeps for tighter capture and cursor pacing.
- Replaces the GPU frame-comparison bottleneck on Windows versions before 11 24H2 with a lock-free reduction and non-blocking readbacks.
- Coalesces pointer moves with cached window lookups, moves paste delays off the main session queue, and lowers managed Opus encoding overhead.

## Faster file transfers (Mac and Windows)

- Expands the file-transfer send window to 12 chunks (3 MiB in flight), reads and hashes chunks ahead on a background queue, and lets files-only transfers run at full speed without throttling themselves behind background traffic.

The Mac app and DMG are signed with Developer ID and notarized by Apple.
