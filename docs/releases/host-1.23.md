# Casement Host 1.23 for Mac and Windows

Host 1.23 brings **Auto-Start Live Mic** and stall recovery to both Mac and Windows, faster and steadier **Direct Touch** on Mac, and full **Windows Host** parity with native multi-touch, Live Mic over virtual audio cables, Trackpad & Keyboard mode, and faster startup. Pairs with **Casement 1.7 (build 22)** on iPhone, iPad, Mac, and Apple Vision Pro.

## Which file do I need?

| Your computer | Download |
| --- | --- |
| **Mac** (macOS 26 or later) | `Casement-Host-1.23-mac.dmg`: open it and drag Casement Host to Applications |
| **Windows PC** (most PCs: Intel or AMD) | `Casement-Host-Setup-x64.exe` |
| **Windows on Arm** (Snapdragon, Surface Pro X and similar) | `Casement-Host-Setup-arm64.exe` |

Already have Casement Host? It updates itself (Settings › General › Updates checks at once) and keeps your pairings and settings.

## Mac Host 1.23 (changes since 1.22)

- **Auto-Start Live Mic & simpler setup**: Detects when a Mac app starts or stops listening to **Casement Microphone** (for example OpenAI Skydive, Zoom, or Discord) so Casement on iPhone and iPad can start and stop Live Mic automatically. Adds an optional **Casement Microphone** step to first-run setup and an optional **Switch Default Input While Connected** toggle in **Settings › Dictation** that restores your previous Mac mic on disconnect.
- **Live Mic stall recovery**: Recovers cleanly after Core Audio stalls or interruptions instead of going silent until restarted.
- **Faster Direct Touch & stability** (thanks to [@Jingyan-Hsu](https://github.com/dlev02/Casement/issues/66)): Tightens Direct Touch scrolling and drag timing, reduces lag, and fixes long-press crashes in Mac apps.
- **Menu bar alert wrapping**: **Needs Attention** alerts (such as "Virtual display is still active" beside **Restore Display**) now wrap cleanly instead of cutting off.
- **Keychain & updater fixes**: Stops repeated macOS Keychain access prompts and updates Sparkle to **2.11.0**.

## Windows Host 1.23 (changes since 1.20)

- **Native multi-touch & cursor hiding**: In Direct Touch (**Settings › Controls › Touch › Native Touch**), fingers reach Windows as native multi-touch (`PT_TOUCH`) and the cursor hides cleanly while touching.
- **Live Mic & Auto-Start over virtual audio cables**: Pick a virtual cable in **General › Live microphone** (such as `VB-CABLE` or `Steam Streaming Microphone`). When a Windows app opens the paired cable output, **Auto-Start Live Mic** starts and stops your iPhone or iPad mic automatically, with stall recovery after audio interruptions. Windows keeps its own default input.
- **Trackpad & Keyboard mode**: Use your iPhone or iPad as your PC's trackpad and keyboard without opening a screen session.
- **Mac-matched scrolling speed**: Aligns Windows scrolling speed with Mac, alongside per-computer overrides in Casement (**Edit Computer › Controls › Speeds**).
- **Faster startup & cleaner handoffs**: Connections start sooner and hand off cleanly between devices.

The Mac app and DMG are signed with Developer ID and notarized by Apple.
