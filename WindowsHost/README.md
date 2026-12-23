# Casement Host for Windows

Casement Host is the small app that lets Casement on your iPhone, iPad, Mac, or Apple Vision Pro
see and control a Windows PC, privately, over your own [Tailscale](https://tailscale.com) network.

## Install

You need Windows 10 (version 2004) or Windows 11, and Tailscale signed in to the same tailnet on
the PC and on the device you'll connect from.

1. Download Setup: [Casement-Host-Setup-x64.exe](https://github.com/dlev02/Casement/releases/latest/download/Casement-Host-Setup-x64.exe)
   for most PCs (Intel and AMD), or
   [Casement-Host-Setup-arm64.exe](https://github.com/dlev02/Casement/releases/latest/download/Casement-Host-Setup-arm64.exe)
   for ARM (not yet tested on ARM hardware).
2. Open it. The app isn't code-signed yet, so Windows may say it protected your PC from an unknown
   publisher: choose **More info › Run anyway**.
3. Choose **Install**. It needs no administrator password and installs just for you. Casement Host
   opens when it's done, starts when you sign in, and is in the Start menu.
4. When Windows Defender Firewall asks, choose **Allow access**. Casement Host listens on TCP port
   47820 and only accepts connections from Tailscale addresses. If you dismissed the prompt, allow
   `VantageHost.exe` (Vantage is the project's code name) in Windows Security › Firewall & network
   protection › Allow an app through firewall.

Each release lists SHA-256 checksums for its downloads.

### Updates

From version 1.4, Casement Host keeps itself up to date. About once a day it asks GitHub whether
there's a newer version and downloads it in the background. It installs only when no device has been
connected for five minutes, no files are moving and its window is closed, then starts again by
itself, so a session is never cut off. To install sooner, choose **Restart to update** in the panel
or under Settings › General › Updates.

Every update is signed, and Casement Host refuses anything without that signature. If a new version
doesn't start, the old one comes back by itself and that version is skipped until you choose **Try
again**. Turn off **Install updates automatically** and it won't contact GitHub unless you choose
**Check for updates**. A copy kept somewhere it can't change, such as Program Files, tells you when
there's a new version for you to download instead.

Versions before 1.4 can't update themselves, so run Setup once by hand. It closes the old copy, and
your settings and paired devices carry over. If you had unzipped an older copy somewhere else, you
can delete that folder afterwards.

## Use it

Casement Host lives in the system tray. Windows 11 keeps a new icon behind the **^** next to the
clock: drag it onto the taskbar to keep it in view, or turn on **Show the icon next to the clock**
in Settings › General. Closing its window doesn't quit it (the first time, a notification says
so), and opening Casement Host from the Start menu brings the window back.

- **Click** the icon for a panel with the PC's status, **Show pairing code**, your connected
  devices (Send file, Disconnect), the files moving right now (each with a progress bar and a
  Cancel button, and Show in folder once it has arrived), how many devices are paired, Settings,
  and Quit.
- **Right-click** it for a menu with Show pairing code…, Settings…, and Quit, plus Send File and
  Disconnect for each connected device, and a Files section: each file's progress, Cancel or
  Show in folder, and Open receive folder.
- While files move, the icon turns into a ring that fills as they go, with an arrow pointing down
  (arriving) or up (going to your device); hover over it to read "Receiving Report.pdf, 45%". A
  file cut off by a dropped connection says "Paused at 45% · resumes when Alex's iPad
  reconnects" and carries on from there when that device is back within an hour.

To pair a device, add the PC in Casement (**Add from Tailscale…**, or **Add Manually…** with the
PC's Tailscale name or address), choose **Show pairing code** in the panel, and type the six
digits into Casement. A code lasts 10 minutes and works once; after that the device connects
straight away.

**Settings** opens a window with:

- **General**: the PC's status and Tailscale address, **Start when I sign in** (on from the first
  launch; Windows' Settings › Apps › Startup lists it too), **Show the icon next to the clock**
  (the same choice as Settings › Personalization › Taskbar › Other system tray icons), **Ask
  before restarting** while a device is connected (on by default:
  while a device is connected, signing out, restarting or shutting down the PC, Windows Update's
  restarts included, stops on Windows' restart screen, which names Casement Host and the device,
  so someone at the PC can cancel or go ahead; a forced restart can't be stopped, and when the
  PC does go, the device reconnects by itself once Casement Host is back after sign-in), and **Control administrator prompts and apps**. Windows keeps administrator (UAC) prompts, the
  lock screen and apps that run as administrator, such as Task Manager, out of reach of a normal app,
  so turn this on to use them from Casement. Windows asks for permission once, and only at the PC
  itself, to install Casement Host Service, which runs as SYSTEM, starts with Windows and helps
  Casement Host only while you're signed in (it can't sign in after a restart). Any program running as
  you could also answer administrator prompts through it, so turn this on only if you need it; turning
  it off, or uninstalling Casement Host, removes it. While it's off, Casement Host shows a notification
  on the PC, and the device a banner, when a click lands on such an app.
  Windows or an app can hide a protected window, including some passkey prompts, even
  with the service running. Finish the prompt at the PC or try Esc to cancel it. Casement
  checks for a new picture when you return.
  **Updates** shows the version and **Check for updates**, with **Install updates automatically**
  beside it (on by default).
- **Devices**: **Show pairing code**, who's connected now, and the devices you've paired. Removing
  one (under its **…** button) disconnects it, and it needs a new code to come back.
- **Display**: which display is shared (the main one), whether devices may change its resolution
  to fit their screen (on unless you turn it off), **Virtual display** (Install… once, when your
  copy includes it), and, under Streaming details, how it's captured and the video encoder in use.
  Casement Host for Windows shares the full desktop with your paired devices over Tailscale. Opening
  an individual window and sharing a window link to a browser are available on Mac hosts. A Windows PC can run the separate Casement Relay helper with Tailscale Funnel for a Mac sharing a window.
- **Files**: every file moving now, and for a minute after it's done (Show in folder for one that
  arrived, **Cancel all** when several are moving),
  where files from your devices are saved (Downloads unless you choose another folder),
  and whether to show a notification when they arrive. Received files are marked as downloaded
  from the internet, so Windows checks them like any download.
- **Help & FAQ**: answers about pairing, devices, administrator access, sound, display, files and
  updates, with a search field.
- **About**: the version, Open logs folder (handy for bug reports), links to the source code, the
  privacy policy and Report a problem, and Quit.

Closing the window keeps Casement Host running in the notification area; use **Quit** to stop it.

### Sound

Casement Host can send the PC's sound: everything the PC plays except Casement Host's own sounds
(or, where Windows won't leave those out, everything its output device plays), only after Casement
asks for it, and nothing while the PC is quiet.

For **Live Mic**, choose the cable in **Settings › General › Live microphone**. With VB-CABLE,
choose **CABLE Input** here and **CABLE Output** as the microphone in your calling app. With
Steam Streaming Microphone, choose its **Speakers** here and its **Microphone** in the app.
Windows keeps its default input. While the desktop session is in front, Live Mic starts when
an app uses the matching microphone and stops when the last app releases it. Press **Stop** to
keep it off until the next use, or turn off **Auto-Start Live Mic** in Casement's **Settings ›
Dictation**. For other cables or renamed endpoints, use **Live Mic** in the session panel.

### Unlocking and dictation

On a PC, Casement types a saved PIN or password only at the lock screen, with **Control
administrator prompts and apps** on. Dictation runs on your device.

### Touch and Trackpad & Keyboard

From version 1.23, Casement on iPhone and iPad supports **Native Touch** (multi-touch input with cursor hiding while touching; toggle in Casement's Settings › Controls › Touch › Native Touch), **Trackpad & Keyboard** mode without a screen session, and Mac-matched scrolling speed (override per PC in Edit Computer › Controls › Speeds).

### Fitting the display

When your copy includes the virtual display driver (Settings › Display › Virtual display › Install…, which Windows
asks permission for once), a device set to match its screen gets a display of its own size, edge to
edge. Casement moves most open app windows onto your device and tries to restore their positions when you disconnect.
Administrator apps may stay on the PC. PC monitors stay on by default. To let Windows move
the desktop instead, enable **Turn off PC monitors
while using the virtual display** in Display before connecting. Disconnecting restores the monitors.
Test locally first. If the host crashes and another app keeps the driver active, monitors may stay dark.
Without a driver, the PC's main display switches to
the resolution closest to the device's shape instead (an 11" iPad gets 2048 × 1536 on a 4K monitor,
with narrow bars at the sides) and goes back when the device disconnects, and on its own if Casement
Host stops.

### Shortcuts

Start, Task View, Task Manager, and the other Windows shortcuts are in Casement's control strip, and
⌘ acts as Ctrl unless you turn that off for the PC in Casement.

### Curtain

Turn on **Curtain** in Casement on your device (the session panel or menu, or the computer's settings) and this
PC's own screen goes black and its keyboard and mouse stop working, while your device still sees the
desktop. It stays up after you disconnect, ready for your next connection, because a locked PC can't be
unlocked from your device. To use the PC in person, press **Windows-L**: it locks, the curtain lifts,
and you sign in as usual.

### Update or remove

It updates itself, and running a newer Setup does the same by hand. To remove it, use Windows'
Settings › Apps › Installed apps. It asks whether to remove your settings and paired devices too
(they're in `%LOCALAPPDATA%\Vantage Host`), and Windows asks for permission if **Control administrator
prompts and apps** is on. If that setting is on and the host is running, choose **Quit** first.

The zip attached to each release is what the updater downloads. A copy run from it works the same but
has no entry in Installed apps: quit it and delete its folder to remove it.

Something not working? [Open an issue](https://github.com/dlev02/Casement/issues/new/choose).

---

## For developers

The rest of this page is about building and testing the Windows host. It speaks the same wire
protocol as the Mac host (`VantageHost/`), written in C# on .NET 10 LTS. The byte-level contract is
[`docs/research/windows-host-protocol.md`](../docs/research/windows-host-protocol.md); when it and
the Swift code disagree, the Swift code in `Packages/VantageCore` and `VantageHost` wins.

## Layout

| Path | What | Builds on |
| --- | --- | --- |
| `src/Vantage.Protocol/` | Wire format, messages, auth, transport, file engine, input translation, and the session logic (`Host/`). No Windows APIs. | macOS, Windows |
| `src/Vantage.SyntheticHost/` | Loopback test host: the real session logic with a looping H.264 clip, an input log and an in-memory clipboard. | macOS, Windows |
| `tests/Vantage.Protocol.Tests/` | xUnit v3 tests (Microsoft.Testing.Platform). | macOS, Windows |
| `tests/golden/` | Wire vectors written by both the Swift and the C# side; each decodes the other's. | — |
| `assets/test-clip/` | The pre-encoded clip the synthetic host loops. | — |
| `src/Vantage.Host.Windows.Platform/` | Capture (Windows.Graphics.Capture), encode (Media Foundation), `SendInput`, clipboard, WTS/power, tray. | Windows (compile-only on macOS) |
| `src/Vantage.Host.Windows.Cli/`, `src/Vantage.Host.Windows/` | Console bring-up host and the WinUI 3 app. | Windows |

### Contracts between the protocol library and the platform

`src/Vantage.Protocol/Host/` defines what a platform provides; `HostEnvironment` bundles it and
`HostListener` runs everything else:

- `IScreenSource` (displays, capture start/stop, opaque `ICapturedFrame`s) and
  `IVideoEncoderFactory`/`IVideoEncoder` (frames in, `EncodedFrame` Annex-B or AVCC out through an
  `IEncodedFrameSink`). The core converts to AVCC, builds `videoConfig`, forces IDRs, skips idle
  frames, keeps one frame in flight, and runs the capture watchdog.
- `IInputSink` (wire-level input). On Windows use `Input/WindowsInputTranslator`, which needs only
  an `IInputInjector` (`SendInput`) underneath.
- `IClipboard`, `IHostStatusSource` (`HostConditions`), `IPowerControl`, `IPeerDirectory` (whois),
  `IFileStore` (receive folder, Hidden attribute, Zone.Identifier).
- `IAudioSource` (optional): 10 ms blocks of 48 kHz stereo float with capture timestamps. The core
  gates silence, encodes Opus (Concentus) and sends `audioConfig`/`audioPacket`. On Windows,
  `Audio/WasapiAudioSource` (process loopback, else endpoint loopback); `--audio
  auto|process|endpoint|off` picks one.
- `IProtectedStorage` (DPAPI on Windows) under the library's `ProtectedIdentityStore` and
  `ProtectedTrustStore`; `IEd25519` (NSec by default).

## On the Mac

The .NET 10 SDK lives in `~/.dotnet` and isn't on `PATH`. Always opt out of the SDK's telemetry
(`DOTNET_CLI_TELEMETRY_OPTOUT=1`; the test runner honours it too), on the PC as well:

```sh
export DOTNET_ROOT=$HOME/.dotnet PATH=$HOME/.dotnet:$PATH DOTNET_CLI_TELEMETRY_OPTOUT=1
cd WindowsHost
dotnet build Vantage.Windows.slnx
dotnet test --solution Vantage.Windows.slnx
```

Never run anything on port 47820 on the Mac (the real Mac host); test hosts use 47821 and up.

The synthetic host runs the real session logic with a looping clip, so the iPad app, the Swift
tests and the simulator can talk to it:

```sh
dotnet src/Vantage.SyntheticHost/bin/Debug/net10.0/Vantage.SyntheticHost.dll --port 47862 --pairing-code 246810 \
  [--pairing-code-rearm 3] [--display-asleep] [--capture-fails-for 6] [--send-file-on-connect PATH] \
  [--receive-folder PATH] [--input-log PATH.jsonl] [--clipboard-text TEXT] [--platform windows|macos] \
  [--state-dir PATH] [--exit-after S] [--log-input-events] [--no-audio]
xcrun simctl launch <sim> me.drewlevinson.casement -VantageAutoConnect 127.0.0.1:47862 -VantagePairingCode 246810
```

A fixed `--pairing-code` is used up by one pairing (as on the Mac); `--pairing-code-rearm S` shows
it again S seconds later. The Swift side of the proof (golden vectors, `WindowsHostInteropTests`,
`LiveHostFilesTests`, `SessionUITests`) is described in the repo's [`docs/guide/windows-host.md`](../docs/guide/windows-host.md).

## On the PC

One-time setup (as an administrator): OpenSSH Server, an SSH key in `administrators_authorized_keys`
or `~\.ssh\authorized_keys`, the .NET 10 SDK (`winget install Microsoft.DotNet.SDK.10`),
`dotnet new install Microsoft.WindowsAppSDK.WinUI.CSharp.Templates`, Developer Mode, and the
firewall rule, created **before** the first launch so Windows never makes a block rule:

```powershell
New-NetFirewallRule -DisplayName "Vantage Host (tailnet)" -Direction Inbound -Action Allow -Protocol TCP `
  -LocalPort 47820-47829 -RemoteAddress 100.64.0.0/10,fd7a:115c:a1e0::/48 -Profile Any
```

The remote loop from the Mac, with `PC` set to your SSH target (for example `export PC=you@your-pc`, the
PC's Tailscale name) and `<pc-address>` its Tailscale address:

```sh
# push
tar -czf - WindowsHost | ssh $PC "tar -xzf - -C C:/src/vantage"
# build
ssh $PC "$env:DOTNET_CLI_TELEMETRY_OPTOUT=1; cd C:/src/vantage/WindowsHost; dotnet build -c Debug"
```

Run the host in the signed-in user's **interactive** session, not the SSH one (an SSH process can't see the
console desktop):

```powershell
schtasks /Create /TN VantageDev /TR "<path>\VantageHost.exe --port 47821 --pairing-code 246810 --log-file <path>" /SC ONCE /ST 00:00 /IT /F
schtasks /Run /TN VantageDev
Get-Content $env:LOCALAPPDATA/'Vantage Host'/logs/host.log -Wait -Tail 50
```

Never test while Remote Desktop is connected: it takes the console session (`tscon` gives it back).

From the Mac, `xcrun swift test` reaches `<pc-address>:47821` directly over Tailscale, so the
interop suite runs against the real Windows host. The simulator may not route to the tailnet; tunnel
so the peer is loopback (a DEBUG host accepts it):
`ssh -N -L 47831:127.0.0.1:47821 $PC`.

## Windows host: projects and the PC-side workflow

| Project | Output | What |
| --- | --- | --- |
| `src/Vantage.Host.Windows.Platform/` | library | WGC capture on the monitor's GPU, D3D11 BGRA→NV12, Media Foundation HEVC and H.264 (hardware MFT by adapter LUID; H.264 falls back to software, HEVC to H.264), `SendInput`, Win32 clipboard, WTS/secure-desktop/display-power status, keep-awake, DPAPI storage, receive folder + Mark of the Web, Tailscale CLI, tray icon, start at login, and `WindowsHostRuntime` (the composition root). |
| `src/Vantage.Host.Windows.Cli/` | `VantageHostCli.exe` | The real pipeline with console logging and no UI (bring-up, SSH). Keys: P new pairing code, Q quit. |
| `src/Vantage.Host.Windows/` | `VantageHost.exe` | The WinUI 3 tray app (Windows App SDK 2.5, unpackaged, self-contained). Same flags as the CLI. |
| `tools/InputProbe/` | `InputProbe.exe` | Logs mouse/keyboard events with `injected` and `vantage` marks (the Windows `click-target.swift`). |
| `tests/Vantage.Host.Windows.Tests/` | xUnit | The pure parts (coordinates, dirty regions and the GPU frame compare, display modes, DPI maths, clipboard text/DIB/PNG, tray menu and transfer rows, restart guard, Tailscale JSON, NAL units, flags, receive folder, start at login, Start menu shortcut), plus opt-in live tests (`VANTAGE_LIVE_PC_AUDIO=1`). |

On the Mac, `dotnet build Vantage.Windows.slnx` compiles everything but the WinUI app (the
Windows projects set `EnableWindowsTargeting`), and `dotnet test --solution Vantage.Windows.slnx`
runs the Windows tests too. Export `DOTNET_CLI_TELEMETRY_OPTOUT=1 TESTINGPLATFORM_TELEMETRY_OPTOUT=1`
first; the scripts do. XAML compiles only on Windows: build the app from `Vantage.Windows.PC.slnx`.

Flags (both executables): `--port N`, `--pairing-code NNNNNN` (Debug), `--pairing-code-rearm S` (Debug;
shows the fixed code again S seconds after a pairing uses it, so a test run can pair several
identities without a restart), `--exit-after S`,
`--receive-folder PATH`, `--log-file PATH`, `--dump-h264 PATH` (append the encoded Annex-B stream,
H.264 or HEVC: whichever the session streams),
`--platform windows|macos`, `--synthetic` (Debug; separate `Vantage Host (Synthetic)` data folder, input
logged instead of injected, in-memory clipboard, no power/lock actions), `--encoder
auto|hardware|software`, `--codec h264|hevc` (offer and stream only that codec, whatever the client
prefers; default HEVC when the PC has an HEVC encoder, then H.264; `run-dev.ps1 -Codec`),
`--rate-control cbr|lowdelayvbr`, `--dirty-regions native|compare|none` (what tells the core the
screen changed: Windows 11 24H2's dirty regions by default, else a GPU compare of each frame with the
last; `compare` forces the fallback on a newer PC and `none` turns it off; `run-dev.ps1
-DirtyRegions`), `--send-file-on-connect PATH` and
`--capture-fails-for S` (Debug), `--background`, `--verbose`. Logs default to
`%LOCALAPPDATA%\Vantage Host\logs\host.log`; `run-dev.ps1` uses `dev.log`.

### First bring-up on a PC

```powershell
# 0. Once, elevated, before anything listens (also removes block rules Windows may have made):
powershell -ExecutionPolicy Bypass -File C:\src\vantage\WindowsHost\scripts\firewall.ps1
```

```sh
# 1. From the Mac: copy the tree over (once first: ssh $PC "mkdir C:\src\vantage")
sh WindowsHost/scripts/push.sh
# 2. Build everything and run the Windows tests on the PC
ssh $PC "cd C:\src\vantage\WindowsHost & set DOTNET_CLI_TELEMETRY_OPTOUT=1& set TESTINGPLATFORM_TELEMETRY_OPTOUT=1& dotnet build Vantage.Windows.PC.slnx -c Debug & dotnet test --project tests\Vantage.Host.Windows.Tests"
# 3. Run the console host in the interactive session for a minute, saving the encoded stream
ssh $PC "powershell -ExecutionPolicy Bypass -File C:\src\vantage\WindowsHost\scripts\run-dev.ps1 -DumpH264 C:\temp\vantage.h264 -ExitAfter 60"
# 4. Connect something so it streams: the interop suite, or the simulator through the tunnel above
VANTAGE_INTEROP_HOST=<pc-address>:47821 xcrun swift test --filter WindowsHostInteropTests
# 5. Read the log, then check the stream on the Mac
ssh $PC "powershell -Command Get-Content (Join-Path $env:LOCALAPPDATA 'Vantage Host\logs\dev.log') -Tail 80"
scp $PC:C:/temp/vantage.h264 /tmp/ && ffprobe -v error -show_streams /tmp/vantage.h264 | grep -E "profile|has_b_frames|color_|width|height"
ffprobe -v error -show_frames -select_streams v /tmp/vantage.h264 | grep -c pict_type=I   # IDRs only when asked for
ffplay /tmp/vantage.h264
```

What the log should show, on a PC with an NVIDIA card and an AMD iGPU: `GPU: NVIDIA GeForce …` (the
monitor's adapter, not the iGPU), `capturing … on NVIDIA …; dirty regions native, min interval True` (24H2+; `compare` before 24H2 or
with `-DirtyRegions compare`, which then logs `dirty compare on …: N frames in 10 s, M unchanged, …`
every 10 s, and the session logs `video mode text …` once the screen goes still),
`HEVC encoder found (hardware)`, `encoder: NVIDIA HEVC Encoder MFT (HEVC, hardware, async) …`, then
`…: first frame N bytes, NAL types [35,32,33,34,19,19]` (AUD, VPS, SPS, PPS, two IDR_W_RADL slices).
With `-Codec h264` (or a client that prefers H.264): `encoder: NVIDIA H.264 Encoder MFT (H.264,
hardware, async) …` and `NAL types [9,7,8,5]` (AUD, SPS, PPS, IDR; the core drops the AUD and any SEI).
Pass `-Codec` with `-DumpH264` so the file holds one codec (`ffprobe` reads either). If the NVIDIA MFT
misbehaves, rerun with `-Encoder software` to separate encoder problems from pipeline ones.
`ffprobe` should report High profile, `has_b_frames=0`, `color_primaries=bt709`,
`color_transfer=iec61966-2-1` (or `bt709`) and `color_range=tv`.

Input: start `InputProbe.exe` (`tools\InputProbe\bin\Debug\net10.0-windows\`) at the PC (or
through a scheduled task with its output redirected to a file), then move, click, scroll, type and
send chords from the client; every event the host sends is marked `injected vantage`. Stop the
console host with `run-dev.ps1 -Stop`.

### The app

```powershell
powershell -ExecutionPolicy Bypass -File C:\src\vantage\WindowsHost\scripts\publish.ps1 -Launch
```

publishes `VantageHost.exe` self-contained into `%LOCALAPPDATA%\Programs\Vantage Host\` with a
Start menu shortcut. It listens on 47820 (Release: tailnet peers only, no fixed code). Left-click
the tray icon for the tray panel (`TrayPanel`, like the Mac host's menu-bar popover: status, Show
pairing code with the code right there, connected devices, the paired count, Settings, Quit; acrylic,
placed by `TrayPanelPlacement` from `Shell_NotifyIconGetRect`, gone on Esc or a click elsewhere),
right-click for the native menu. Settings opens the window (General shows the tailnet address);
"Start Casement Host when I sign in" is on from the first Release launch, and the app writes its
own Start menu shortcut, so `publish.ps1`'s is only for Debug builds. Closing the window keeps it
in the tray (a notification says so the first time); Quit is in the tray panel, the tray menu and
on the About page. A device then pairs with `<pc-address>:47820`.
