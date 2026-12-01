<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="brand/casement-mac-dark.png">
    <img src="brand/casement-mac.png" width="128" alt="Casement app icon">
  </picture>
</p>

<h1 align="center">Casement</h1>

<p align="center">
  <b>A free, private remote desktop for your Mac and PC.</b><br>
  Control them from an iPad, iPhone, Mac, or Apple Vision Pro, over Tailscale, your home network or your own VPN.<br>
  No account, no relay server, no tracking.
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-blue" alt="License: GPL-3.0"></a>
  <img src="https://img.shields.io/badge/iOS%20%7C%20iPadOS%20%7C%20macOS%20%7C%20visionOS-26%2B-black" alt="iOS, iPadOS, macOS, visionOS 26 or later">
  <img src="https://img.shields.io/badge/host-macOS%20%7C%20Windows-black" alt="Hosts: macOS and Windows">
  <a href="https://ko-fi.com/dlev384895"><img src="https://img.shields.io/badge/Ko--fi-support%20Casement-FF5E5B?logo=ko-fi&logoColor=white" alt="Support Casement on Ko-fi"></a>
</p>

<p align="center">
  <img src="docs/images/ipad-session.png" width="820" alt="Casement on iPad controlling a Mac, with the control strip in the corner">
</p>

<table>
  <tr>
    <td width="22%" valign="top"><img src="docs/images/iphone-devices.png" alt="Casement on iPhone listing Macs and a PC"></td>
    <td width="39%" valign="top"><img src="docs/images/mac-client.png" alt="Casement for Mac with its sidebar of computers"></td>
    <td width="39%" valign="top"><img src="docs/images/mac-pc-session.png" alt="Casement for Mac controlling a Windows PC, with Start and Task Manager in the control strip"></td>
  </tr>
  <tr>
    <td align="center">iPhone</td>
    <td align="center">Mac</td>
    <td align="center">A Mac controlling a PC</td>
  </tr>
</table>

<p align="center">
  <img src="docs/images/iphone-duo-laptop.png" width="480" alt="Casement on a half-folded iPhone Duo: a Mac's screen on the upper half and a full keyboard with the control strip on the lower half">
  <br>
  <sub>Half fold an iPhone Duo and it becomes a laptop: your Mac on top, a keyboard or trackpad below.</sub>
</p>

<sub>Screenshots show made-up desktops streamed from a test host.</sub>

## Getting Casement

Casement is free and open source. The native Mac client is [on the Mac App Store](https://apps.apple.com/app/id6821765234). Try beta builds for iPhone, iPad, Mac, and Apple Vision Pro through [TestFlight](https://testflight.apple.com/join/mctmTwrV). [What’s new in 1.3](docs/releases/1.3.md).

**Casement Host** is the small app that runs on the computer you want to control. Download it from [Releases](https://github.com/dlev02/Casement/releases/latest). [What’s new in Host 1.12](docs/releases/host-1.12.md):

| Computer | Download | Install |
| --- | --- | --- |
| Mac (macOS 26 or later) | `Casement-Host-…-mac.dmg` | Open the DMG and drag Casement Host to Applications, then open it. A setup window walks you through Screen Recording, Accessibility, starting at login, and pairing. It updates itself (from version 1.4). Signed and notarized by Apple. |
| Windows PC (most PCs: Intel or AMD) | [`Casement-Host-Setup-x64.exe`](https://github.com/dlev02/Casement/releases/latest/download/Casement-Host-Setup-x64.exe) | Open it and choose **Install**. No administrator password needed. It starts when you sign in, is in the Start menu, and updates itself. |
| Windows PC (ARM) | [`Casement-Host-Setup-arm64.exe`](https://github.com/dlev02/Casement/releases/latest/download/Casement-Host-Setup-arm64.exe) | The same; not yet tested on ARM hardware. |

The Windows app isn't code-signed yet, so Windows may say it protected your PC from an unknown publisher: choose **More info › Run anyway**. Allow it through Windows Firewall when asked. Each release lists SHA-256 checksums. The Windows zips on a release are what the updater downloads; you don't need them.

You can also [build everything from source](#building-from-source).

Casement will stay free, with no ads, subscriptions, or in-app purchases. Publishing does cost money: Apple's developer program is $99 a year, and signing the Windows host costs extra. If Casement is useful to you, [a coffee on Ko-fi](https://ko-fi.com/dlev384895) helps keep it on the store.

## What it does

**See your screen, sharp and fast.** Hardware HEVC or H.264 encoding with low-latency settings, colour-accurate from end to end. Bitrate and frame rate adapt to your connection; text stays crisp and motion stays smooth. Optionally, a Mac can make a virtual display shaped exactly like your iPad or iPhone, and a PC can switch its display to the resolution closest to your screen's shape while you're connected.

**Control it naturally.**
- *iPad and iPhone:* Trackpad or Direct Touch, two- and three-finger clicks, three-finger swipes for Spaces and Mission Control, scrolling with momentum, Apple Pencil, and a hardware keyboard, mouse, or trackpad. Move the pointer into a screen edge or corner and the Mac's Dock, menu bar, and hot corners respond. On a Mac with macOS 27 and the newest Casement Host, Mac Touchscreen hands your fingers to the Mac as real touches.
- *Mac:* each computer opens in its own window. Your keyboard shortcuts go through, and full screen really is full screen.
- *Apple Vision Pro:* look and pinch, in windows that keep the computer's shape.
- A **control strip** you can customize per computer, with Mission Control, Spotlight, Show Desktop, and the modifier keys (or Start, Task View, and Task Manager on a PC). Drag it to any corner or collapse it.

**Move files both ways.** Drop files onto the screen, send them from another app, or send them from the device list without opening the screen at all. Big transfers resume where they stopped after a dropped connection and keep going after you disconnect.

**Hear your Mac or PC.** Stream the computer's sound to your device with low latency (Opus).

**Dictate.** Speak and Casement types for you, transcribed on your device or on the Mac with [MacWhisper](https://goodsnooze.gumroad.com/l/macwhisper) or a built-in Parakeet model. Pause and resume mid-sentence, and copy or resend anything from your last 30 dictations. An optional Parakeet download brings the same accuracy to your iPhone, iPad, or Mac when you dictate to a PC.

**Share the clipboard.** Text, rich text, and images. What you copy on the computer arrives on your device, except what a password manager marks as private; your device's clipboard is sent only when you ask.

**Keep the screen to yourself.** Curtain blacks out the computer's own screen and ignores its keyboard and mouse while you work from afar, on a Mac or a PC.

**Get into a locked computer.** Type your saved password even where macOS blocks typing (the lock screen, password fields), through the Mac's own Screen Sharing. A locked PC unlocks the same way with its saved PIN or password, once Control administrator prompts and apps is on in Casement Host. Connect to a computer that's locked and Casement unlocks it by itself. Casement Host can also stop an accidental restart while you're connected, and **Restart Safely** gets past FileVault for a planned restart.

**Fit right in.** Siri and Shortcuts ("Connect to Studio in Casement"), Spotlight, Home Screen widgets, a Control Center control, a Face ID, Touch ID, or Optic ID app lock, and iCloud Keychain sync for saved passwords.

**Keep it private.** Everything travels directly between your devices, inside Tailscale's encrypted tunnel or, on your home network or your own VPN, encrypted by Casement itself. Each device has its own key and pairs once, by scanning the pairing QR code Casement Host for Mac shows, typing its six-digit pairing code over Tailscale, or, with a Mac signed in to your Apple Account, by itself. See the [privacy policy](PRIVACY.md).

## Platforms

| | Requirement | Notes |
| --- | --- | --- |
| **Casement** for iPad and iPhone | iPadOS or iOS 26 | Universal app with widgets and Siri |
| **Casement** for Mac | macOS 26 | Native, sandboxed, one window per computer |
| **Casement** for Apple Vision Pro | visionOS 26 | Native, one window per computer |
| **Casement Host** for Mac | macOS 26 | Menu-bar app. Needs Screen Recording and Accessibility |
| **Casement Host** for Windows | Windows 10 (2004) or Windows 11 | Tray app. Sends sound and fits its display to your device from version 1.3 |

Both devices need [Tailscale](https://tailscale.com), signed in to the same tailnet, unless you connect on your home network or over your own VPN (Local and VPN Connections in Casement Host for Mac). Casement Host listens on TCP port 47820, to Tailscale addresses and, with that setting on, private ones; never the internet. Casement has its own protocol: it doesn't connect to VNC, Microsoft Remote Desktop, or Apple's Screen Sharing (apart from typing passwords).

## First connection

The first time Casement opens, it walks you through these steps and checks each one off as it happens; Settings › **Set Up a Computer** (Help › Set Up a Computer… on a Mac) brings the steps back any time.

1. **Install Tailscale** on the computer and on your iPad, iPhone, Mac, or Vision Pro, and sign in to the same tailnet on both.
2. **Start Casement Host** on the computer.
   - *Mac:* it lives in the menu bar. Choose **Allow Screen Recording** and **Allow Accessibility** in its menu, approve Casement Host in System Settings › Privacy & Security, and reopen it if macOS asks.
   - *Windows:* it lives in the system tray (behind the **^** next to the clock until you drag it out) and in the Start menu. Click its icon for a panel with your devices and **Show Pairing Code**. See [`WindowsHost/README.md`](WindowsHost/README.md) for details.
3. **Add the computer** in Casement with **+**.
   - **Add from Tailscale…** lists your tailnet's Macs and PCs, with a live check for Casement Host. It needs a read-only key from the Tailscale admin console: an API access token, or an OAuth client with the `devices:core:read` scope. The key stays in your Keychain.
   - **Add Manually…** takes the computer's Tailscale IP address or MagicDNS name.
4. **Pair.** Choose **Pair a Device** in Casement Host’s menu on a Mac and scan its pairing QR code with your iPhone or iPad (or, on a Mac or Vision Pro, Copy Link and paste it in Add Computer); or type the six digits into Casement over Tailscale (on Windows, **Show Pairing Code** in its panel). A code lasts 10 minutes and works once. After that, the device connects straight away.

The in-app **Help & FAQ** (Settings › Help & FAQ, or Help › Casement Help on a Mac) covers controls, files, dictation, locked Macs, and restarts in more detail.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| Can't connect, or keeps reconnecting | Tailscale is connected on both devices, Casement Host is running, and your tailnet's access rules allow TCP port 47820. |
| The pairing code is rejected | Show a fresh code on the computer. Codes expire after 10 minutes and after 5 wrong tries. On a Mac, 3 wrong codes in a row pause pairing for 5 minutes, and 10 lock it until you choose Allow Pairing Again in Casement Host's menu. |
| The Mac shows Needs permission | Approve Casement Host in System Settings › Privacy & Security › Screen & System Audio Recording and Accessibility, reopen it, then connect again. |
| Video works but clicks and typing don't | Approve Accessibility for Casement Host. If only typing fails, the Mac is locked or a password field has focus: use Type Password. |
| "Waiting for the Mac's screen…" | The display is asleep or reconfiguring. Choose Wake, or wait: Casement keeps trying. |
| The computer restarted and is unreachable | Tailscale starts only after someone logs in. See "Restarts & Locked Macs" in the in-app FAQ for Restart Safely, subnet routers, and Log In with Screen Sharing. |
| Virtual display isn't created | Update Casement Host on the Mac: Casement Host 1.9 and earlier need BetterDisplay and its command-line tool for it. Without one, Casement streams the main display. |

## Building from source

You need a Mac with **Xcode 27** (the regular release, not a beta) and, to run on a device, your own Apple development team.

1. Open `Vantage.xcodeproj` (the project keeps the app's original code name). For each target, choose your team under Signing & Capabilities, and change the bundle identifiers (`me.drewlevinson.casement…`) and the App Group (`group.me.drewlevinson.casement`, in `Vantage/Vantage.entitlements` and `VantageWidgets/VantageWidgets.entitlements`) to your own. If your team doesn't have iCloud or App Groups, remove those entitlements: widgets and iCloud sync of the device list are the only things that need them.
2. Run the **VantageHost** scheme (it builds Casement Host) on the Mac you want to control.
3. Run the **Vantage** scheme (it builds Casement) on your iPad, iPhone, Mac, or Vision Pro.

From the command line:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild build -project Vantage.xcodeproj -scheme VantageHost -destination 'platform=macOS' -derivedDataPath .deriveddata
xcodebuild build -project Vantage.xcodeproj -scheme Vantage -destination 'generic/platform=iOS Simulator' -derivedDataPath .deriveddata
xcodebuild build -project Vantage.xcodeproj -scheme Vantage -destination 'platform=macOS' -derivedDataPath .deriveddata
```

The Windows host is C# on .NET 10. It builds and tests on a Mac, while the tray app itself builds on Windows. See [`WindowsHost/README.md`](WindowsHost/README.md).

### Tests

```sh
scripts/check.sh    # both Swift test suites, the host, and the iOS and macOS clients
```

Or run the pieces: `xcrun swift test --package-path Packages/VantageCore` (protocol, identity, transport, file transfer), `xcrun swift test` (the real client session code against a loopback host), and `cd WindowsHost && dotnet test --solution Vantage.Windows.slnx`. Golden wire vectors keep the Swift and C# sides byte-compatible.

To try the whole video path without granting any permissions, start a synthetic host (debug builds only). It streams a test pattern and never touches your real screen, input, or clipboard:

```sh
open -n ".deriveddata/Build/Products/Debug/Casement Host.app" --args --synthetic-capture --port 47821 --pairing-code 246810
xcrun simctl launch booted me.drewlevinson.casement -VantageAutoConnect 127.0.0.1:47821 -VantagePairingCode 246810
```

Quit the synthetic host afterwards, and leave port 47820 to the real host.

## How it works

```text
Mac host:      ScreenCaptureKit ─→ VideoToolbox (HEVC/H.264) ─────┐
Windows host:  Graphics Capture ─→ Media Foundation (HEVC/H.264) ─┤
                                                                  │  one framed TCP stream per session,
                                                                  │  plus a second one for files,
                                                                  ▼  inside Tailscale's WireGuard tunnel
Client:        AVSampleBufferDisplayLayer ←── VantageCore ←───────┘
               touch, pointer, keyboard, clipboard, mic ──→ CGEvent / SendInput on the host
```

| Path | What's there |
| --- | --- |
| [`Vantage/`](Vantage) | The client for iPhone, iPad, Mac, and Vision Pro (SwiftUI, plus AppKit and UIKit for input) |
| [`VantageHost/`](VantageHost) | The Mac host: capture, encoding, input, audio, dictation, files, and the menu-bar app |
| [`Packages/VantageCore/`](Packages/VantageCore) | Shared Swift package: wire protocol, transport, identity, file transfer |
| [`WindowsHost/`](WindowsHost) | The Windows host in C#, with a synthetic host for testing from a Mac |
| [`VantageWidgets/`](VantageWidgets), [`Shared/`](Shared) | Widgets and the code they share with the app |
| [`docs/research/`](docs/research/README.md) | Engineering notes behind the harder decisions, with sources |
| [`CLAUDE.md`](CLAUDE.md), [`docs/guide/`](docs/guide) | The engineering guide: architecture, conventions, debug flags, and gotchas, one guide per area |

## Privacy and security

Casement collects nothing. There are no Casement servers, and the developer never sees your screen, files, or keys. Over Tailscale it relies on Tailscale's encryption; on your home network or a VPN it encrypts every connection itself. Either way it adds per-device Ed25519 keys and pairing on top. Casement Host refuses anything from the internet; with Local and VPN Connections on (Mac) it also takes your home network or your own VPN, encrypted by Casement itself. It hasn't had an independent security audit.

- [Privacy Policy](PRIVACY.md)
- [Terms of Use](TERMS.md)
- [Security policy and reporting](SECURITY.md)

## Limits

- The computer has to be on, awake enough to reach, and logged in. Tailscale can't wake a sleeping Mac, and Casement can't get past FileVault's pre-boot screen (Restart Safely avoids it for planned restarts, and the in-app FAQ covers unlocking it over SSH).
- On a PC, a saved PIN or password is typed only at its lock screen, with Control administrator prompts and apps on. A PC fits your device by switching its own display mode (Casement Host 1.3 or later); a virtual display of your device's own size needs a driver that isn't published yet.
- Casement streams one display: the main display, or a virtual one sized to your iPad. There's no switching between several displays yet.

## Support Casement

Casement is a personal project, built to be the remote desktop I wanted. If it's useful to you, you can [buy me a coffee on Ko-fi](https://ko-fi.com/dlev384895). It helps cover the App Store and code-signing fees. Stars, bug reports, and ideas help too.

## Why "Casement"?

A casement is a window on hinges that swings open, the kind you push out to lean through. That's
the app: a window onto a computer that's somewhere else, which opens when you want it to and
only onto your own private network.

The project started life as **Vantage**, and was briefly called Porthole. Vantage still lives on
in the code (the Xcode project, targets, and the `VantageCore` package). Everything you see in the
apps says Casement.

## Contributing

Issues and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

Casement is free software under the [GNU General Public License v3.0](LICENSE). Copyright © 2026 Drew Levinson.

It builds on [FluidAudio](https://github.com/FluidInference/FluidAudio) (Apache 2.0) and NVIDIA's Parakeet TDT 0.6B v3 model (CC BY 4.0) for optional dictation on the Mac host and on your own device, [Sparkle](https://sparkle-project.org) (MIT) for the Mac host's updates, and, in the Windows host, [NSec](https://nsec.rocks), [Vortice.Windows](https://github.com/amerkoleci/Vortice.Windows) and the [Windows Community Toolkit](https://github.com/CommunityToolkit/Windows) (MIT) and [Concentus](https://github.com/lostromb/concentus) (BSD 3-Clause, a C# port of Opus). Casement isn't affiliated with Apple, Microsoft, or Tailscale.
