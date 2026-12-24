# Casement Host 1.25 for Mac and Windows

Host 1.25 brings faster **120 Hz Mac encoding** and accurate **macOS 26 colors**, eliminates **Universal Clipboard echo**, adds **one-round-trip-faster video startup** on paired devices, and delivers a major **Windows Host** upgrade covering **virtual display window relocation**, an opt-in **virtual-only monitor toggle**, **resting-finger touch-and-hold menus**, **touch in administrator windows**, and a **dedicated low-latency input lane**. Pairs with **Casement 1.7 (build 25)** on iPhone, iPad, Mac, and Apple Vision Pro.

## Which file do I need?

| Your computer | Download |
| --- | --- |
| **Mac** (macOS 26 or later) | `Casement-Host-1.25-mac.dmg`: open it and drag Casement Host to Applications |
| **Windows PC** (most PCs: Intel or AMD) | `Casement-Host-Setup-x64.exe` |
| **Windows on Arm** (Snapdragon, Surface Pro X and similar) | `Casement-Host-Setup-arm64.exe` |

Already have Casement Host? It updates itself (Settings › General › Updates checks at once) and keeps your pairings and settings. If you use **Control administrator prompts and apps** on Windows, toggle it off and back on once after updating so Casement Host Service updates too.

## Mac Host 1.25 (changes since 1.24)

- **Faster 120 Hz HEVC encoding** (thanks to [@jainnam-1993](https://github.com/dlev02/Casement/pull/85)): Unthrottles VideoToolbox real-time scheduling for full-speed HEVC streams, cutting 95th-percentile frame encode times from ~22 ms to ~8 ms in M3 Max benchmarks and eliminating 120 Hz frame pacing stalls.
- **Accurate colors on macOS 26** (thanks to [@jainnam-1993](https://github.com/dlev02/Casement/pull/82)): Fixes faded or washed-out screen colors when capturing on macOS 26.
- **No Universal Clipboard echo** (thanks to [@jainnam-1993](https://github.com/dlev02/Casement/pull/83)): Stops the Mac host from sending a Universal Clipboard copy back to the device that originated it.
- **Faster first picture & smoother touch/Pencil**: Starts capture and encoder in parallel, starts streaming one round trip sooner when a paired client requests a display with sign-in, skips unnecessary window-refit waits, delivers move-only touch and Apple Pencil updates inline, and switches photo-like screens straight to JPEG.
- **Skydive Helper detection**: Recognizes `Skydive Helper` (`com.openai.sky.dive.agent`) so ⌘Space reaches Skydive instead of Raycast even before Skydive's main window opens.
- **Live Mic lock/unlock recovery**: Refreshes Auto-Start Live Mic detection cleanly when your Mac unlocks and preserves your mute state across automatic restarts.
- **App Mode & Prompt Loupe support**: Tracks front-app focus and window layout cleanly across Stage Manager, Fill Windows, and App Mode transitions.
- **Richer, privacy-safe diagnostics**: Logs capability, input, dictation, and first-picture milestones while stripping personal paths and raw error payloads and bounding steady-state audio log growth.

## Windows Host 1.25 (changes since 1.23)

- **Virtual display reliability & automatic window relocation**: Keeps SudoVDA virtual displays alive with an independent watchdog during setup and rotation, captures the owned virtual target even if Windows shifts primary, automatically moves open (floating, snapped, maximized, and minimized) windows onto the fitted virtual display without stealing foreground focus, and restores them on disconnect.
- **Optional virtual-only mode**: Adds **Turn off PC monitors while using the virtual display** in **Display** settings (off by default), snapshotting and restoring your physical monitor layout cleanly on disconnect or unlock.
- **Resting-finger touch-and-hold & administrator touch** ([#76](https://github.com/dlev02/Casement/issues/76), [#77](https://github.com/dlev02/Casement/issues/77)): Keeps stationary fingers refreshed every 50 ms so touch-and-hold opens context menus reliably, and routes native touch through Casement Host Service so touch works in Task Manager, elevated apps, and UAC prompts.
- **Lower input latency & smoother streaming under load**: Runs clicks, keys, touch, and text on a dedicated ordered input lane with immediate ping responses, stops link congestion from triggering unnecessary IDR keyframes, sizes the socket send buffer to the current bitrate, starts audio and display setup sooner, delivers held burst frames reliably, reduces idle cursor polling, and avoids reusing NV12 textures still held by the encoder.
- **Bounded, privacy-safe log files**: Adds live size-based log rotation, strips window titles/client names/file paths from logs, and logs touch routing and helper queue recovery milestones.

The Mac app and DMG are signed with Developer ID and notarized by Apple.
