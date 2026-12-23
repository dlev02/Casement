# Logging and Report a Problem

Part of the project guide; [`CLAUDE.md`](../../CLAUDE.md) has the naming, layout and repo rules this assumes.

**Individual windows and links.** Window titles and picker contents, browser URLs and fragments,
publisher keys, per-join proofs and comparison codes stay out of logs and reports. The relay
disables framework logging. Keep request logging, analytics and session recording off at its origin.
Use fictional windows for support pictures. Invalidate the test link before saving any frames.

Casement has no server and its privacy policy promises it collects nothing, so diagnostics are local:
a log on each device, MetricKit's crash reports kept beside it, and a report the person makes and
sends themselves (a file through the share sheet or Finder, and GitHub's bug form prefilled with
versions). Nothing is ever sent by the apps.

## Logging conventions

- **One helper**: `Log` (`Packages/VantageCore/Sources/VantageCore/Diagnostics/Log.swift`), declared
  `private let log = Log(.session)`. Call sites read like `os.Logger`'s (`log.info("…\(x, privacy:
  .public)")`), and `os.Logger` is underneath, so `log stream` and Console work as before under the
  same subsystems (`com.benjaminlevinson.vantage`, `…vantage.host` in Casement Host; `Log.subsystem`
  picks by bundle). Never `Logger(subsystem:…)` or `print` in app code; only `Shared/` (compiled
  into the widget extension, which doesn't link VantageCore) keeps a plain `os.Logger`.
- **Categories** are `LogCategory` constants (`client`, `session`, `channel`, `video`, `files`,
  `dictation`, `audio`, `clipboard`, `permissions`, `diagnostics`, the host's `controller`,
  `listener`, `trust`, `capture`, `encoder`, `input`, `tailscale`, `updates`…). Use the closest one;
  a new area adds a constant, so a typo can't start a category nobody filters for. Connecting and the
  handshake are `client` on the device and `listener`/`controller`/`session` on the host; permission
  states and their changes are `permissions`.
- **Levels**: `debug` (built only while something listens; never written to the file: per-frame
  detail, transcripts), `info` (a decision or a step), `notice` (a milestone a report reader looks
  for: connecting, connected, ended, a permission or Tailscale state changing), `error` (something
  failed; the file is written at once), `fault` (a bug).
- **Privacy** follows `os.Logger`: numbers and Booleans are public, everything else private unless
  marked. Names (computers, devices, apps' documents, people), addresses, file names, folder paths
  under a home, clipboard and dictation text, pairing codes, keys and tokens are never `.public`. Use
  `.private(mask: .hash)` to follow one computer or device through a log without naming it (a short
  `<#a1b2c3>` tag, stable on that device until Clear Logs, salted so it can't be looked up). For an
  address, log its kind: `ReportRedactor.addressKind(host)` gives "Tailscale address", "LAN address",
  "loopback address", "tailnet name", "Bonjour service"… A private value is written `<private>`
  everywhere, Console included (the line reaches `os.Logger` already redacted).
- **Words that name things are private**: a refusal's or an error's words often name the computer
  ("Studio Mac's identity has changed…", "… refused the connection"), and so do a notification's
  title, an agent approval's title and a folder or file path. Log the code public and the words
  `.private` (`ClientSession.loggable` writes a `ProtocolErrorMessage` as "refused (code)"), and don't
  build a thrown error's text from a name when the error gets logged. Under that, the file keeps out
  every name the device knows (`LogFile.keepOut(_:from:)`: the client's computers from `DeviceStore`,
  the host's paired devices from `TrustStore` and this Mac's own name from `HostController`), written
  `<name>` whatever a line marked public. Until 2026-11-29 the client's file held computers' names in
  refusal and reconnect lines, though the FAQ said it didn't; `DiagnosticsTests.logFileKeepsOutNamesItWasGiven`
  pins the cases found.
- **Say what and keep the code**: a line names the thing involved (route, codec, display size,
  permission, attempt number) and interpolates an `Error` directly (`\(error)`) or calls
  `Log.safeError(error)`. Both write only the domain, numeric code, and (for Swift error enums) the
  leading case label without arbitrary localized descriptions or associated payloads
  (`NSPOSIXErrorDomain 61`, `VantageCore.ChannelError.connectionFailed (0)`), keeping names, paths,
  and user text out of persisted and exportable logs.
- **Suppress identical repeats**: use `LogRepeatSuppressor` (Swift) or `RepeatSuppressor` (C#) on
  recurring failure paths. Emit the first failure immediately, suppress identical repeats until
  recovery or reason change, and emit at most one compact reminder per minute with the suppressed
  count while a failure persists.
- **Audio stats stay quiet when healthy**: `MacAudioPlayer` logs the initial stats snapshot, route
  changes, underrun/overflow/skip/drop/trim/repeat/idle-gap deltas, jitter/depth degradation, and
  recovery (at most one reminder per minute while unhealthy), instead of writing every 10 s tick.
- **Where to log**: every boundary and decision that can fail or surprise: connection attempts and
  the route tried, handshake answers and refusals with their codes, negotiated capabilities (one
  compact summary per connect distinguishing `-` omitted, `no` disabled, and `yes` enabled),
  effective client input config transitions (with fallback reason, zero formatting on unchanged
  SwiftUI updates), exceptional local input decisions (traffic-light claim/replay/cancel, edge-hold
  cancel/release, paste input hold flush/drop), dictation triggers/outcomes/dismissal reasons and
  delayed panel mount-mismatch warnings, Mac host `admitsInput` rejection/recovery and touchscreen
  HID error suppression, Windows touch routing/refresh/helper queue diagnostics, first-picture timing
  per stream generation (`connect`, `reconnect`, `resume`, `refit`), reconnects and their cause,
  capture and encoder failures, bitrate changes, sound start and stop, file transfers, permission
  states, and updates. Never log per-move pointer/touch events, stationary-refresh ticks, per-frame
  video events, or per-packet audio events at `info` or above. In files other work is editing often
  (`ClientSession`, `ScreenSessionModel`, `HostSession`, `InputInjector`), add single lines at
  existing decision points.

## The log file

`LogFile` keeps every line at `info` and above, already redacted, in two files of at most 256 KB
(`casement.log` and the one before it, `casement.1.log`), so the log never passes 512 KB; each
launch starts with a line naming the version, the device and the time zone. Lines run through
`ReportRedactor` and are written in batches on a utility queue (at once for errors; within a second
otherwise; on iOS also when the app leaves the screen). Before `LogFile.start` lines wait in memory
(at most 400); the root and VantageCore test runs never start it and write nothing.

| | Folder | Protection |
| --- | --- | --- |
| Casement (iPhone, iPad, Vision Pro, Mac) | `Library/Logs/Casement` in the app's container | excluded from backups, never synced; complete-unless-open file protection on iOS and visionOS |
| Casement Host for Mac | `~/Library/Logs/Casement Host` | 0700 folder, 0600 files |
| A synthetic host | `~/Library/Logs/Casement Host/Synthetic <port>` | so test hosts never write into the real host's log |

`Diagnostics/` beside the log holds MetricKit's diagnostic payloads (`CrashDiagnostics`: crashes,
hangs, CPU and disk-write exceptions, at most 5, each at most 256 KB, deduplicated by a hash of
their JSON, since `pastDiagnosticPayloads` repeats them at every launch). Clear Logs (Casement:
Settings › Privacy & Security; Casement Host: Settings › Help) deletes both files, the payloads and
the tag salt.

Complete-unless-open rather than complete protection is deliberate: a session kept in the
background (Stay Connected After Leaving) or a transfer finishing after the screen locks still
writes to the file it has open, and nothing can open it while the device is locked.

## Windows host log file and sanitization

`FileLoggerProvider` (`WindowsHost/src/Vantage.Host.Windows.Platform/Logging/FileLoggerProvider.cs`)
rotates live on its writer thread whenever `host.log` exceeds `MaxBytes` (10 MB, keeping one
previous segment `.1`), caps each formatted entry at 2048 characters, recovers gracefully from
transient I/O errors, formats exceptions safely through `DiagnosticLog.SafeError` (type name + hex
HRESULT, without raw messages or paths), and logs a compact recovery summary with the dropped count
after queue overflow. Persisted Windows logs omit window titles, process names, client names, file
paths, raw input actions/keys/coordinates, and unrestricted exception messages; elevated-window
notifications to the user stay separate from the log line.

## Report a Problem

`ProblemReport` lays out one text file: the person's words ("What happened?"), then sections, then
`ReportRedactor` over the whole text with the names of this device's computers, their addresses, and
(on a Mac) the computer's and user's names as extra terms. The redactor also takes out IPv4 and IPv6
addresses (keeping their kind: `<ip:tailscale>`, `<ip:lan>`, `<ip:loopback>`…), tailnet and
Bonjour names, emails, Tailscale keys, long hex and base64 keys, home folders and six-digit codes
after "code". `DiagnosticsTests` (VantageCore) pin what it removes and keeps, and the file's size
bound.

- **Casement**: Settings › Report a Problem (`ReportProblemScreen`, a page on Settings' front page; on
  the Mac, Help › Report a Problem… opens it in a window; a failed or ended session's card has
  Report a Problem… under Retry and Close). Sections: App and device (version, model identifier, OS,
  language, Low Power Mode, thermal state), Computers and connections (each saved computer as
  "Computer N": Mac or PC, connection count, the last connection's date and route from
  `ConnectionHistory`, whether its identity and a home address are saved, its quality, fit, sound and
  Curtain choices), Settings (every `vantage.*` default: switches and numbers as they are, short
  choice names, anything else only "(set)"), Crash and hang reports, Log. Show Report lists every
  line. Share Report… hands one file (`ReportFile`, made when the share sheet asks, in tmp/Report)
  to Mail, Messages, Files or AirDrop; Open an Issue opens the bug form with `versions`, `client`,
  `host` and `what` filled in (the field ids in `.github/ISSUE_TEMPLATE/bug_report.yml`), never the log.
- **Casement Host**: Settings › Help (`HelpSettingsTab`: What happened?, what's included, Show
  Report… and Save… beside it, Report a Problem… as the one prominent button, the log's size with Clear Logs, links to help and the
  privacy policy) and the menu's More (Save a Report…, Report a Problem…). Save a Report… asks where
  (the Desktop by default), writes the file and selects it in Finder; Report a Problem… opens the bug
  form with the versions filled in. Sections: App and Mac (version, model, macOS, the listener's
  state and port, local network connections, what each connected device is streaming), Permissions
  (Screen Recording, Accessibility, Notifications, read without prompting), Displays (pixels, points,
  refresh, main, built-in, asleep, mirrored), Video encoder (hardware HEVC and H.264), Tailscale
  (state, whether this Mac is online, peers and how many are online or relayed; names go into the
  redaction terms instead; when `tailscale status --json` can't be read, the CLI's first line and
  whether a utun interface holds a Tailscale address, which is also what `TailscaleCLI.isRunning`
  falls back to: issue #27, where the Mac app's binary printed a message with exit status 0), Paired devices ("Device N": model, paired, last connected and route),
  Settings, Crash and hang reports, Log.

## Debug flags

- Casement: `-VantageOpenScreen report` opens Report a Problem; with `-VantageWriteReport 1` it also
  writes the report it built to the app's `tmp/Report/` (read it with `xcrun simctl
  get_app_container <sim> me.drewlevinson.casement data`). `-VantageTestCrash 1` crashes 3 s after
  launch, to see whether MetricKit hands over a crash report at the next launch.
- Casement Host: `--write-report <path>` writes a report there 2 s after launch, with no window.
- Read a device's log straight from its file: on a simulator, `<data container>/Library/Logs/Casement/casement.log`.

## Still unverified

- MetricKit delivery: in the iOS Simulator it delivered nothing after a deliberate crash (see the
  December diagnostics report); on a real iPhone or iPad and for Casement Host (Developer ID)
  it needs a device check.
- Share Report… through Mail, Messages and AirDrop on a real device; the issue form's prefill of
  its dropdowns (`client`, `host`) on github.com.
