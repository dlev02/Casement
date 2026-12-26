# Vantage (Casement) — agent guide

**Naming**: the product is **Casement** (a hinged window that swings open). It was Vantage, then
Porthole (2026-09-30), and became Casement on 2026-10-11 because a paid "Porthole: Remote Desktop"
reached the App Store first. The App Store name is "Casement: Remote Desktop" (app id 6821765234);
everywhere else a person sees **Casement** / **Casement Host**: display names
(`INFOPLIST_KEY_CFBundleDisplayName`, the client's `CFBundleName` in `Vantage/en.lproj/InfoPlist.strings`
for the Mac menu bar), the Mac products (`Casement.app`, `Casement Host.app`: `PRODUCT_NAME` with
`PRODUCT_MODULE_NAME` kept at `Vantage`/`VantageHost`), permission prompts, UI text, the FAQ, the
Windows tray app and Start-menu shortcut, and the docs. **Bundle IDs** are `me.drewlevinson.casement…`
(client; `.host`, `.widgets`, `.uitests`, `.macuitests`; App Group `group.me.drewlevinson.casement`;
background tasks `me.drewlevinson.casement.transfers.*`) on team `7BVMD7TA97`: the old
`com.benjaminlevinson.vantage…` IDs belong to a revoked team and can't be registered on the new
one, so the move started every install fresh (saved devices, pairings, host settings). The code
keeps **Vantage**: project, targets, schemes, module and type names, the `vantage://` scheme,
defaults keys (`vantage.*`), Keychain service names and log subsystems (which still read
`com.benjaminlevinson.vantage…` as plain namespaces, as do the widget and control kinds), debug
flags (`-Vantage…`), and on-disk locations (`Application Support/Vantage Host/Models`,
`…/Vantage/catalog.json`, `%LOCALAPPDATA%\Vantage Host`, the Windows Run value, DPAPI entropy,
firewall rule), because renaming those would orphan existing installs. Anything that means the
app's bundle identifier uses the new one. New user-facing text says Casement; this guide still
says Vantage when it means the code. The GitHub repo is `dlev02/Casement`.

Vantage is a native Apple remote-desktop app: an iPadOS client controls a macOS host over
Tailscale, or (opt-in, already-paired devices) the local network ([ADR-0001](docs/adr/0001-tailscale-only.md)). It is a personal, Screens-5-style alternative for Drew, macOS-first. The Xcode
project is `Vantage.xcodeproj` (hand-maintained pbxproj, objectVersion 77, file-system-synchronized
groups). Read this before working here.

## Targets and layout

| Target | Path | Product |
| --- | --- | --- |
| `VantageHost` | `VantageHost/` | `Casement Host.app`: macOS 26+ menu-bar app (LSUIElement), unsandboxed, Developer ID intended |
| `Vantage` | `Vantage/` | `Casement.app`: iPadOS/iOS 26+ client (universal), also native visionOS 26+ and macOS 26+ (`SDKROOT = auto`; sandbox entitlements from `ENABLE_*[sdk=macosx*]` build settings, merged with `Vantage/VantageMac.entitlements`; iOS and visionOS sign with `Vantage/Vantage.entitlements`) |
| `VantageCore` | `Packages/VantageCore/` | Local SPM package shared by both: wire protocol, transport, identity |
| `VantageWidgets` | `VantageWidgets/` | iOS widget extension (`VantageWidgets.entitlements`: the App Group) (WidgetKit + App Intents), embedded in `Vantage` on iOS only (`platformFilters = (ios, )` on the embed file and dependency) |
| `VantageWatch` | `VantageWatch/` | Apple Watch companion app (`me.drewlevinson.casement.watchkitapp`), embedded in `Vantage` on iOS only (`platformFilters = (ios, )`) |
| — | `Shared/` | Synced folder compiled into `Vantage`, `VantageWidgets`, and (for `WatchBridgeProtocol`) `VantageWatch`: `DeviceCatalog`, `MacEntity`, widget views, Watch bridge protocol |

Inside them: the client is `Vantage/{Model, UI, Input, Video, Audio, Dictation, Transfer, Net,
Intents, Mac}` (`Mac/` is the macOS-only shell); the host `VantageHost/{Engine, Input, System, UI,
Net, Transfer, Dictation, Parakeet, Sharing, Updates}` (`Engine/` is capture, encode, audio and adaptive bitrate,
`System/` power, lock, restart and virtual display); VantageCore
`Sources/VantageCore/{Wire, Messages, Transport, Identity, ScreenSharing, Transfer}`.

The pbxproj is edited by hand: new targets need a `PBXNativeTarget`, build phases, config list,
product reference, and a `PBXFileSystemSynchronizedBuildFileExceptionSet` for any `Info.plist`
inside a synced folder (otherwise it lands in Copy Bundle Resources and the build fails with
"multiple commands produce Info.plist"). Extensions are embedded through the app's
"Embed Foundation Extensions" copy-files phase plus a target dependency.

Signing: `DEVELOPMENT_TEAM = 7BVMD7TA97` (Drew's paid team), automatic. Bundle ids: client
`me.drewlevinson.casement` (registered UNIVERSAL: App Groups, iCloud), host
`me.drewlevinson.casement.host`, widgets `me.drewlevinson.casement.widgets` (App Groups).
Swift 6, `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, `SWIFT_APPROACHABLE_CONCURRENCY = YES`.

## Architecture

- **Individual windows** follow [ADR-0008](docs/adr/0008-individual-windows-and-browser-links.md).
  Paired devices use a separate signed session purpose. The opt-in browser guest uses the
  standalone `GuestRelay/` .NET 10 project. Changing the host listener or exposing it to the
  internet is outside this decision. Public deployment needs Drew's approval.
- **Transport**: one framed TCP stream per session over the tailnet (`MessageChannel`, an actor
  wrapping `NWConnection`). 8-byte header (magic, kind, flags, length) + payload. Control messages
  are JSON (kind < 100); hot-path video/cursor/input are hand-packed little-endian binary (kind ≥
  100). See `Packages/VantageCore/Sources/VantageCore/Wire` and `Messages`. `MessageChannel` reads
  with `minimumIncompleteLength: 1` and appends until a frame is whole; never ask `NWConnection`
  for a large minimum: on a Mac with a content filter (Little Snitch), non-loopback connections run
  through Network.framework's `ne_filter`, which silently dropped stream chunks whenever a receive
  waited for ≥ 16 KB (4K keyframes from a PC arrived with holes, then `badMagic`). Loopback and
  BSD sockets never showed it, so loopback tests can't catch it. Off the tailnet the channel
  seals every frame after the challenge (`SessionCrypto`; Local network in `docs/guide/connection.md`).
- **Host pipeline**: `ScreenCapture` (ScreenCaptureKit, `'420v'`, sRGB, dirty-rect ratio) →
  `VideoEncoder` (VideoToolbox low-latency, no reordering, event-driven IDRs, BT.709/sRGB colour
  tags) → `MessageChannel`. Incoming input goes to `InputInjector` (CGEvent, releases all held
  keys/buttons on disconnect). `VideoPacer` runs the path from captured frame to wire frames (one
  encode in flight, the latest frame wins, idle suppression, a keyframe request on a still screen
  re-encodes the last frame at once, the encoder's answer to every frame so a dropped frame can't
  freeze the picture) with `AdaptiveController`'s AIMD bitrate + text/motion fps from client
  feedback; `CaptureLifecycle` decides when capture starts, stops and retries (display sleep, the
  watchdog, the status the client hears). `HostSession` (actor) orchestrates one client through a
  `HostEnvironment` (real Mac or synthetic adapters, chosen once in `HostController`, which owns
  the listener); see Host environment and Capture lifecycle in `docs/guide/connection.md`.
- **Client pipeline**: `ClientSession` (handshake, reconnect with backoff) → `VideoStreamController`
  (`AVSampleBufferDisplayLayer.sampleBufferRenderer`, `DisplayImmediately`, flush + keyframe request
  on decode failure, and a keyframe request when the picture on screen is a decoder's blank grey:
  `PictureCheck`). `RemoteInteractionView` captures touch/trackpad/mouse/hardware-keyboard and
  forwards through `InputController`. `ScreenSessionModel` owns one screen session's collaborators,
  choices and actions (see `docs/guide/client.md`). SwiftUI shell: `DeviceListScreen`, `RemoteSessionScreen`,
  `ControlStrip`, Liquid Glass throughout.

## Topic guides

Each area's rules, gotchas, debug flags and tests live in its own guide under `docs/guide/`. Before
changing an area, read its guide; a change that spans areas reads each one.

| When the work touches | Read |
| --- | --- |
| Mac window sessions, browser guests, the HTTPS relay and public access boundary | [ADR-0008](docs/adr/0008-individual-windows-and-browser-links.md), [guest setup](GuestRelay/README.md) |
| Pairing, trust and the auth handshake, the Tailscale API sign-in, the virtual display, display sleep or a missing picture | [`connection.md`](docs/guide/connection.md) |
| The iPhone, iPad or Vision Pro client's UI: app lock, control strip, session menu, iPhone Duo, haptics, Siri and widgets, iCloud sync, visionOS, the iPad app on a Mac | [`client.md`](docs/guide/client.md) |
| Apple Watch companion app (`VantageWatch/`, `WatchBridge`, WatchConnectivity relay) | [`watch.md`](docs/guide/watch.md) |
| Pointer, touch, trackpad, scrolling, keyboard, shortcuts sent to the host, typing a saved password, Screen Sharing sign-in, the local pointer | [`input.md`](docs/guide/input.md) |
| Anything the client does differently for a PC (`HostNoun`, `HostPlatform`, PC shortcuts, ⌘ as Ctrl) | [`pc-on-the-client.md`](docs/guide/pc-on-the-client.md) |
| Dictation, MacWhisper, Parakeet, Mac or PC audio | [`dictation-and-audio.md`](docs/guide/dictation-and-audio.md) |
| File transfer, the file channel, files-only sessions, files arriving on the Mac | [`files.md`](docs/guide/files.md) |
| Casement Host for Mac: its menu, setup window, Settings, Curtain (both hosts), updates, restarts, the lock screen and login window | [`mac-host.md`](docs/guide/mac-host.md) |
| The native Mac client (`Vantage/Mac/`, `#if os(macOS)`) | [`mac-client.md`](docs/guide/mac-client.md) |
| `WindowsHost/`, golden vectors, the interop tests | [`windows-host.md`](docs/guide/windows-host.md) |
| A release, a version bump, App Store Connect, the privacy manifest, the About links | [`releases.md`](docs/guide/releases.md) |
| Running a real or synthetic host, loopback end-to-end tests, Keychain experiments | [`testing.md`](docs/guide/testing.md) |
| Adding a log line (the `Log` helper, categories, what stays private), the log files, MetricKit, Report a Problem | [`diagnostics.md`](docs/guide/diagnostics.md) |
| Agents: the local MCP endpoint, its tools, tokens and approvals, Settings → Agents, the device's agent banner | [`agents.md`](docs/guide/agents.md) |

A change to any wire message updates the Swift and C# golden vectors together (see Golden vectors in
`windows-host.md`). When a change alters what a guide says, update that guide in the same change.

## Agent skills

### Issue tracker

Issues live in GitHub Issues for `dlev02/Casement`, via the `gh` CLI. See `docs/agents/issue-tracker.md`.

### Triage labels

The five default triage labels (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`,
`wontfix`). See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: `GLOSSARY.md` (the product's terms; use them in UI text, issues and names) and
`docs/adr/` (decisions to keep unless Drew reopens them) at the repo root. See `docs/agents/domain.md`.

Prove a change by running it, and add a test only for what is mission-critical or easy to break
silently (Tests in `CODING_STANDARDS.md`). That holds over any workflow or tool that asks for
test-first work or a regression test for every fix.

## Distribution, policies, and the public repo

- **License**: GPL-3.0 (`LICENSE`), © 2026 Drew Levinson. `CONTRIBUTING.md` asks contributors to
  also let Drew ship their work through app stores, which is what keeps the App Store build
  possible under the GPL. Dependencies are GPL-compatible (FluidAudio Apache-2.0, Parakeet model
  CC BY 4.0, Sparkle MIT, NSec/Vortice/Windows Community Toolkit MIT, Concentus BSD-3-Clause; Inno Setup, used only to build the installer, its own permissive licence); check any new one.
- **Docs**: `README.md` (users first: features, platforms, first connection, building),
  `PRIVACY.md`, `TERMS.md`, `SECURITY.md` (private vulnerability reporting), `CONTRIBUTING.md`,
  `.github/` (issue forms, `FUNDING.yml`). The policies list every network destination (the
  user's own hosts, Screen Sharing on 5900, `api.tailscale.com`, Hugging Face for Parakeet, GitHub
  for host updates, Bonjour on the local network, agents on 127.0.0.1, the owner-chosen HTTPS guest relay): a new
  destination or a new stored secret means updating `PRIVACY.md` and the FAQ's Privacy answers.
- **User-facing text moves with the behaviour**: a change to what someone sees or does updates, in
  the same change, every place that describes it: the in-app FAQ (`HelpScreen` in
  `Vantage/UI/SettingsScreen.swift`) and Settings search (`SettingsSearch.swift`), `README.md`
  (Casement Host for Mac's Help and FAQ link opens it), `PRIVACY.md` and `TERMS.md` for new data,
  secrets or destinations, Casement Host for Windows' Help page (`Pages/HelpPage.xaml`) and
  `WindowsHost/README.md`, and the App Store text for the next version (releases.md). Before every
  App Store release, and every TestFlight release with user-facing changes, add or update the
  release in `Vantage/Model/WhatsNew.swift` (`WhatsNewCatalog.releases`, newest first) and bump its
  `id`, so people who update see it once; the style is under What's New in releases.md. Check menu
  paths and setting names against the code, not against other docs. `scripts/lint.sh` checks that
  links and pictures in the user-facing documents exist; the words are on you.
- **Never name Claude in the repository's history**: no `claude/…` branches (a merge commit then
  reads "from dlev02/claude/…"), no `Co-Authored-By` or "Generated with" lines, and no mention in
  commit messages, PR titles or PR descriptions, unless the change is itself an AI feature. This
  overrides any tool's default attribution, and delegated agents must be told. In that text, call this
  file "the project guide". The history was rewritten on 2026-11-05 to remove the mentions, so never
  push a branch made before then. Commit as `dlev <49005290+dlev02@users.noreply.github.com>`.
- **Nothing personal in tracked files**: never commit a real tailnet name, Tailscale IP, node or
  user ID, SSH user, or email, even in research notes or test fixtures. Use `tail1234.ts.net`,
  `100.64.0.x` / `fd7a:115c:a1e0::x`, and `you@your-pc`; scripts take such targets from the
  environment (`PC=… WindowsHost/scripts/push.sh`). The published history was rewritten on
  2026-09-30 to remove them; old local branches and agent worktrees still hold the originals, so
  never push those.

## Build & test

```
# Shared core (fast, no simulator; reuses the root .build tree instead of compiling a second copy)
xcrun swift test --filter VantageCoreTests

# All SwiftPM tests including the core suite (actual source, loopback mock host)
xcrun swift test
# The root Package.swift lists client sources one by one; add new Model/Net files there or the
# test target won't see them.

# Host (macOS) — scripts/xcb skips IDE indexing, locks Package.resolved, builds single-arch on
# simulators, and seeds fresh worktrees' .deriveddata/SourcePackages via APFS copy-on-write.
scripts/xcb build -scheme VantageHost -destination 'platform=macOS'

# Client (iOS Simulator)
scripts/xcb build -scheme Vantage -destination 'generic/platform=iOS Simulator'

# Client (visionOS Simulator; test on the "Vantage Vision Pro" simulator)
scripts/xcb build -scheme Vantage -destination 'generic/platform=visionOS Simulator'

# Client (macOS; same target, sandboxed, one window per session)
scripts/xcb build -scheme Vantage -destination 'platform=macOS'
```

Every pull request runs the rules and guest handshake checks. CI skips platform builds for
known unrelated paths on pull requests. Shared and unknown paths and pushes to main run both.
Keep the path list in the workflow current when introducing cross-platform dependencies.

CI (`.github/workflows/ci.yml`) runs `scripts/check.sh` on GitHub's `xcode-27` runner with Xcode 27.2,
unsigned (`check.sh` skips signing when `CI` is set, and builds into `.deriveddata-unsigned` so a
local `CI=1` run never leaves an unsigned Casement Host where tests launch hosts: an unsigned host
asks for the Keychain), and the Windows host's tests on `windows-latest`.
`scripts/lint.sh` checks the rules a script can (personal details, AI mentions in commit messages,
pointer lock, `minimumIncompleteLength`, `tccutil`, `print`, …); `check.sh` and CI run it, and
`scripts/install-git-hooks.sh` (once per clone) runs it before each commit and push, which also refuses
`claude/…` branches and commits from before the history rewrites. Reviews judge a diff against
`CODING_STANDARDS.md`.

When sharing the Mac with other builds, `CHECK_JOBS=4 scripts/check.sh` caps concurrent build
jobs for SwiftPM and Xcode. Leave it unset for toolchain defaults. Run focused checks while
iterating and have one person run the full check on the integrated changes.

Reuse `.deriveddata`; do not create per-task DerivedData trees. Use regular Xcode 27, not Xcode-beta. Set `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` for shell builds and `xcrun swift` for tests. `scripts/check.sh` runs the combined SwiftPM suite, the host build, and the iOS and macOS client builds. It also builds the visionOS client when its Simulator SDK is available and compiles the Mac UI tests.

## Research

`docs/research/` holds the verified engineering reports that back these decisions (media pipeline,
input, Tailscale, virtual display, product/host lifecycle). They cite SDK headers and are the source
of truth for API specifics and gotchas. Read the relevant one before changing capture, encode,
decode, input, or Tailscale code.

## Known limitations

- Windows virtual display (2026-11-30): Casement Host drives an IddCx driver (SudoVDA's protocol)
  to give a device a display of its own pixels, falling back to monitor modes; built and tested on
  this Mac only. Nothing has run on a PC, and Casement's own signed driver package isn't built yet
  (`WindowsHost/driver/README.md`, `docs/research/windows-virtual-display.md`).

- Client polish of 2026-11-22 (three-finger swipes, dictation Pause/Resume and history, Parakeet
  on the device, Settings as a sheet, the Mac's bordered buttons and empty list): built for iOS,
  visionOS and macOS and checked in the iPhone simulator. Still needing hands: the three-finger
  swipe itself (no simulator input for it), Pause and Resume with a live microphone, Parakeet's
  download and memory on a real iPhone, and every Mac change in a signed Mac build (see
  `mac-client.md`, Settings).

- External display, mouse and touch settings (2026-11-29): checked on the iPhone simulator with its
  pretend display and the synthetic host. Still needing hands: a real cable and AirPlay, iOS 26's
  path, an iPad mirroring and one in Stage Manager, pointer lock and a real mouse on iPad, a mouse
  through AssistiveTouch on iPhone, and the iOS Settings paths on the mouse setup page (see
  `client.md` and `input.md`).

- The published Windows ARM64 packages (1.5, 1.6) probably won't start: they were published with
  `-p:Platform=x64`, so 44 native files, `Microsoft.ui.xaml.dll` among them, were x64. The script now passes the
  real platform and `check-package-arch.ps1` fails a release on the wrong kind of binary; 1.7 (2026-11-20)
  is the first ARM64 package that passed it. ARM64 has still never run on ARM hardware.
- Curtain (2026-11-06) still needs hands and eyes: physical keys and mouse being dropped, ⌃⌥⌘L and
  Windows-L, the guard's lock path, click-through on Windows, and what the PC's panel shows. No real
  iPad has connected with it yet.

- Mac Touchscreen (2026-11-30): fingers in Direct Touch reach a Mac on macOS 27 as real touches
  (`VirtualTouchscreen`, Mac Touchscreen in `input.md`). Checked from the iPad simulator against a
  synthetic host and, over loopback, a profile-signed host on this Mac (taps, pinch, title bar drag,
  edge resize, Finder's menu on a hold). Still needing a real iPad: touches over the tailnet, the
  Pencil and a trackpad beside touch, Home and Control Center swipes (held back, never a tap), Safari's
  hold, the curtain up, and a release-signed host.
- Select Text (2026-11-30): freezes the picture with Live Text over it (`client.md`, Select Text). Checked on
  the iPad and iPhone simulators against a synthetic host only. Still needing a real device: selection beside
  pinch on glass, data detectors, a real hardware keyboard's ⌃⌥⌘S and Escape, VoiceOver, Vision Pro (built, not
  run) and a 5K or 6K Mac's picture.
- Connecting card and handoff (2026-11-30): one centered card with timed steps until the picture
  is live, and one screen session per computer (another device opening it takes it: "Now on
  ⟨device⟩", Use Here). Checked on the iPad simulator against synthetic hosts and a second loopback
  client, and in loopback tests on both hosts; never between two real devices, with a real Mac's
  virtual display or a PC's fitted mode changing hands, or with Face ID during a real unlock before
  the picture (`client.md`, Connecting card; One screen at a time in `connection.md`).

- Unlocking (2026-11-30): a session unlocks a computer it finds locked by itself (`AutoUnlock`,
  `input.md`): a Mac through Screen Sharing, a PC by typing its saved PIN at the lock screen through
  Casement Host Service, which now also brings a session Remote Desktop parked back to the PC's
  screen, locked (`windows-host.md`, `pc-on-the-client.md`, ADR 0006). Checked in the iPhone
  simulator against pretend locks and the synthetic hosts only: never on a real locked Mac, and
  nothing of the PC side (the return to the console, the lock on landing, the lock screen taking
  the typed PIN) has run on a PC. An installed service is updated only by turning Control
  administrator prompts and apps off and on.

- Virtual display (2026-11-29): Casement Host makes its own through `CGVirtualDisplay` in a helper
  process (BetterDisplay only as a fallback); the helper, its 2× modes and its teardown were checked
  on this Mac, but making it main, the mirror guard, a rotation and the 60 s release still need a
  device session (Virtual display in `connection.md`). Real Mac video, pointer, clicks and
  software-keyboard typing are verified on a physical iPad; biometric session recovery still needs
  a device check (the topic guides name what else does).
- Windows host (1.3, 2026-11-04): the lock screen, UAC prompts and administrator apps need the opt-in
  Casement Host Service (2026-11-22, ADR 0006), whose live checks are in `windows-host.md`. HEVC, the PC's
  sound, display fitting and the restart guard were checked on the test PC with the console host and a
  throwaway client, not yet from a real iPad or through a real restart; the transfer UI was only
  compiled.
