# Casement Host for Windows

Part of the project guide; [`CLAUDE.md`](../../CLAUDE.md) has the naming, layout and repo rules this assumes.

## Windows host

`WindowsHost/` is a Windows host for the same client, in C# on .NET 10 (LTS), speaking the wire
protocol in `docs/research/windows-host-protocol.md` (the Swift code wins where they differ).
`WindowsHost/README.md` has the layout and the remote-PC workflow. The .NET SDK is at `~/.dotnet`,
not on `PATH`: `export DOTNET_ROOT=$HOME/.dotnet PATH=$HOME/.dotnet:$PATH DOTNET_CLI_TELEMETRY_OPTOUT=1`
(always opt out of telemetry: Drew's firewall flags the SDK and test runner calling home).

- `src/Vantage.Protocol` (cross-platform, builds and tests on the Mac): `Wire/`, `Messages/`
  (records with the Swift key names, a source-generated JSON context, converters for
  `DisplaySelection` `_0`, `KeyModifiers` as a number, 2001-based dates, uppercase UUIDs),
  `Transport/FramedConnection` (one writer; control lane, then a video lane, then a bulk lane for
  chunks and clipboard; keepalive 5/2/3. The video lane has two limits: at 2 queued frames or 1 MB
  the pipeline stops encoding (`IsVideoBacklogged`), and past 4 or 2 MB a whole P-frame is refused,
  so the two encodes that can be in flight still fit when they come out; it announces when it has
  drained. `SizeSendBuffer` keeps a screen session's send buffer at 100 ms of the current bitrate,
  never under two round trips or the backlog Windows says TCP needs (`SIO_IDEAL_SEND_BACKLOG_QUERY`),
  between 256 KB and 1 MB; a file channel stays at 1 MB), `Auth/` (NSec Ed25519, the
  111-byte transcript, fingerprints, `PairingCodes`, file-backed trust and identity stores over
  `IProtectedStorage`), `Files/` (`FileTransferEngine`, `FileNames` with the Windows rules,
  `AttachTokenRegistry`), `Video/` (Annex-B ↔ AVCC/HVCC, parameter sets and IDR detection for
  H.264 and HEVC, chosen by `VideoCodec`; the codec-less overloads are H.264), `Adaptive/`,
  `Input/` (`WindowsInputTranslator`: kVK → set-1 scan codes, chords, held state, scroll
  remainder, point → virtual-desktop pixels; only `IInputInjector` calls `SendInput`), and
  `Host/` (`HostListener`, `HostSessionCore`, the session's modules named below, and the platform
  interfaces: `IScreenSource`, `IVideoEncoderFactory`, `IInputSink`, `IClipboard`,
  `IHostStatusSource`, `IPowerControl`, `IPeerDirectory`, `IFileStore`).
- `src/Vantage.SyntheticHost`: the real session logic with a looping pre-encoded clip
  (`assets/test-clip/clip-1600x1000.h264`, IDR every 30 frames; a keyframe request jumps to the
  next one), a JSONL input log (wire events plus the Windows events the translator would inject),
  an in-memory clipboard, and the Mac DEBUG host's flags (`--port`, `--pairing-code`,
  `--exit-after`, `--display-asleep`, `--capture-fails-for`, `--send-file-on-connect`,
  `--receive-folder`, `--log-input-events`) plus `--platform windows|macos`, `--input-log`,
  `--clipboard-text` (sent at stream start), `--state-dir` (trust store; default
  `$TMPDIR/VantageSynthetic/WindowsHostState`), `--pairing-code-rearm <s>`, `--cursor-shapes`, `--admin-apps-blocked`, and `--no-audio`
  (it otherwise offers the Mac synthetic host's −18 dBFS chime as the PC's sound). Loopback is always
  allowed. **A fixed pairing code works like the Mac's: one pairing uses it up** (and five misses
  burn it); `--pairing-code-rearm 3` shows it again 3 s later, which the interop suite needs.

- **Admission** (`Host/SessionAdmission`, the Mac's `HostSession.handshake`): one module turns
  `hello` + trust + pairing code + host identity into the `challenge` (`Challenge(peerTailnetName)`),
  then the `authenticate` into an `AdmissionVerdict` (`Judge`: version, the signature over the
  transcript the device chose, pairing accepted/incorrect/expired with `Delay` for the 1 s pause and
  the five-miss burn in `PairingCodes`, then a `SessionKind`: availability check, files-only, or
  screen, or `Denied` when capture isn't supported or a files-only hello takes no files) and writes
  the `authResult{ok}` for what was admitted (`Accept(kind, token, displays)`: readiness, the
  files-only capabilities, or the full set). `HostSessionCore.HandshakeAsync` only exchanges the
  messages, does the whois and the display wake, and sets itself up as what it was admitted as.
  `tailscale whois` costs a subprocess (2 s at most), so only a device that isn't paired yet waits
  for it, to be trusted under its tailnet name. A paired one gets its `challenge` at once, without
  `peerTailnetName`; the name lands in `ClientName` when it is known, and the file channel waits for
  it.
  Every message is built exactly as before: `GoldenVectorTests` and the interop suite hold it to
  that. Tests: `SessionAdmissionTests` (a code that ran out), with `HostListenerTests` for pairing,
  burning, probes, version mismatches, purpose binding and files-only over loopback. **Differs from the
  Mac**: Casement Host for Mac also pauses pairing for 5 minutes after 3 wrong codes in a row and
  locks it after 10 until Allow Pairing Again (`PairingLockout`, Auth in
  [connection.md](connection.md)); the PC keeps only the per-code rules for now. Porting it means a
  store the user's other programs can't reset (DPAPI beside the trusted keys), the `denied` answers'
  wording, and a tray and Settings state with Allow Pairing Again.
- **Capture lifecycle** (`Host/CaptureSupervisor`, the Mac's rules in `HostSession`): one module
  keeps a picture coming for a screen session. Events go in (`DeviceAsked`, `Started`,
  `StartFailed`, `CaptureStopped`, `FrameArrived`, `StatusChanged`, `SleepAsked`/`WakeAsked`,
  `AdmitsInput`, `Tick`) and `CaptureStep`s come out (`Start` a target, `Stop` a capture that
  never framed, `SendStatus`, `WakeDisplay`, `WakeDisplayAndWait`, `ForceKeyframe`), which
  `HostSessionCore.ApplyAsync` runs in order on the session queue, reporting each start's outcome
  back. It holds what the device wants, one start at a time with a pending takeover, the display's
  sleep state (learned from the events, so it lags a change the session hasn't relayed yet), the
  input-while-asleep rule (releases go through; other input wakes the display at most once a second
  and is dropped, none of it in the 2 s after Sleep Display), the retry schedule (0.5 s doubling to
  5 s while the display is awake, each wait counted from the end of the attempt before it, so a
  start that takes seconds to fail doesn't use the wait up, whether the clock, Wake/Retry (which
  starts the backoff over) or a change of host state began it; `isScreenUnavailable` after 3 s) and
  the 5 s no-frame rule.
  `WantsTicks` asks for a tick every 250 ms. A fitted restart requests the original viewport
  on the current main monitor, keeping the working codec. A fixed selection tries the previous
  display id first. Session reattachment, helper desktop switches, leaving a blocked prompt and
  unlocking rebind capture even after an earlier first frame. This also applies to a manual retry
  on an awake display. Late stops and frames from a replaced generation are ignored.
  `CaptureSupervisorTests` drive this on a
  `FakeTimeProvider` (sleep and wake, the backoff and the notice, started but no frames);
  `HostListenerTests.SleepingDisplayIsReportedAndWakeBringsThePictureBack` and
  `MissingPictureIsExplainedUntilFramesReturn` still prove the wiring over loopback.
- **Video pipeline** (`Host/VideoPipeline`, one per capture): captured frame → `videoConfig` and
  `videoFrame` on the connection's video lane (`IVideoLane`, which `FramedConnection` implements).
  It owns the adaptive controller (frame rate and max QP to the capture and encoder, bitrate from
  `qualityFeedback` and backlog, the input hold), idle suppression (`HostSessionCore.IdleDirtyRatio`,
  never over a due keyframe or a frame that replaced an earlier unobserved parked frame), latest
  frame wins with up to 2 encodes in flight for async hardware encoders (1 for software/sync) paced
  non-blockingly via `IVideoEncoder.CanAcceptInput`/`InputReady`, keyframes when due
  (start, `requestKeyframe`, a P-frame the lane refused, output that didn't parse; dependent P-frames
  arriving while a keyframe is due are dropped and disposed), Annex-B → AVCC/HVCC with the parameter sets pulled out, `videoConfig` before an IDR
  whose sets changed, and no frame before the first `videoConfig`. While the lane is backed up
  nothing new is encoded: the newest frame waits and goes out as an ordinary P-frame once the lane has
  drained, at the cost of one bitrate cut per backlog. Being behind doesn't call for a keyframe, which
  would only add to it; losing an encoded P-frame does. `videoFrame.sequence` carries on across captures (`NextSequence`). The encoder's
  one-callback-per-encode rule is no longer load-bearing: an encode with no word back within 1 s
  (`EncodeStallLimit`, on the session's `TimeProvider`) is given up on and a keyframe forced, so a
  lost callback can't leave one frame "in flight" and the picture frozen for good (the Mac host had
  that bug). Every `EncodeAsync` carries an `encodeId` and the sink call that answers it
  (`OnFrame`, `OnFrameSkipped`) carries it back, so an answer from an encode already given up on
  is dropped without touching the encode that replaced it, its timer or its keyframe (Media
  Foundation reports an abandoned input as skipped about a second later, right when the
  replacement is in flight), and an encode that never answers at all shifts nothing. A stall
  timeout acts only when it was armed for the encode still in flight and that encode's deadline
  has passed; one already queued behind the answer that finished its encode does nothing. A forced
  keyframe that comes back skipped makes the next encode an IDR again. **Encoder failures**
  (issue #48, see `connection.md`). Before the first picture, the pipeline replaces an encoder
  after one second without input readiness or output, or four failed, skipped or undecodable
  encodes in a row. After startup, it tolerates three consecutive stalls or `EncodeAsync` errors.
  On failure the pipeline stops encoding and reports `EncoderFailedException` once, as the
  encoder's own `OnError` does. The
  session tears that capture down and calls `CaptureSupervisor.EncoderFailed`, which makes a new
  one after 0.5, 1, 2, then 4 s; an encoder that can't be made (`Create` throwing anything but an
  `IOException`, wrapped in `EncoderFailedException` and reported as `StartFailed(encoder: true)`)
  counts the same, and only the first frame a new encoder sends (`FirstFrameSent` →
  `EncoderWorked`) resets it. The fifth in a row is `CaptureStep.EndSession`: `disconnect` "This
  PC's video encoder stopped working.", so the device doesn't reconnect by itself.
  `HostListenerTests.AnEncoderThatKeepsFailingEndsTheSessionAfterAFewTries` runs it over loopback.
  The session only makes the encoder and hands it over. **Quality presets** (`selectDisplay.quality`,
  the Mac's numbers in `QualityProfile.For`): Balanced (`auto`) 30/120 fps, max QP 32 text / 44
  motion; Fluid (`motion`) 60/120 fps, 36/44, no idle pass; Sharp Text (`text`) 30/60, 28/38,
  bitrate floor 6 Mbit/s; `maximum` (not offered) 24/34, floor 10 Mbit/s. The stream's ceiling is
  `AdaptiveController.FpsCap`: the device's `targetFPS`, the chosen display's refresh rate after
  fitting, and 120, whichever is lowest (Frame rate in `connection.md`). A `selectDisplay` that
  differs from the running one only in `quality` changes it in place (`CaptureSupervisor.QualityChanged`,
  `VideoPipeline.SetQuality`): no new capture or `streamConfig`. **Idle sharpening**: a still screen
  sends nothing, so the soft frame motion's ceiling left would stay; every encode other than the
  pass itself arms a 300 ms timer (`IdleSharpenDelay`), and when it runs out with nothing in flight
  or pending the last frame is encoded once more as a P-frame under the preset's idle ceiling (24
  Balanced, 20 Sharp Text, 18 `maximum`); the next encode puts the mode's ceiling back first. The
  ceiling now reaches the encoder just before an encode, not when the mode flips. Scrolling re-arms
  it every frame, so it costs nothing while the screen moves; on the Mac a 2560×1600 text refine
  near QP 24 cost ~0.2–0.6 MB once and lifted luma PSNR by 3–9 dB. **NVENC ignores
  `AVEncVideoMaxQP`** (checked on the test PC's RTX 5070 Ti, 2026-11-22, HEVC and H.264, CBR and
  low-delay VBR): every call returns S_OK and changes nothing, even QP 4 for the pass or QP 10 from
  the first frame, so there the pass is a 2–20 KB P-frame that scores the same as the frame before
  (42.6 dB against a screenshot of the text; a forced IDR instead was 182 KB at 31.7 dB, worse).
  Text after scrolling is already as good as NVENC's rate control makes it; a real gain on NVIDIA
  would need another lever (a QP-controlled mode or a brief bitrate boost), untried. Quick Sync and
  AMF are unchecked. Tests: `VideoPipelineTests` (scripted encoder
  that holds chosen encodes, fake clock: a lost answer, a late answer, a timeout queued behind an
  answer, the idle pass), with `HevcSessionTests`, `HostListenerTests.StreamStartsWithStatusConfigThenAnIdr…`
  and `DisplayFittingTests.AQualityChangeAloneDoesNotRestartTheStream` over loopback.
- **Input lane** (`Host/InputLane`, one per session that takes input): pointer, touch, scroll, keys,
  typed text, the device's clipboard and `releaseAllInput` run on a queue of their own, and the
  receive loop answers pings itself, so an encoder taking its time or a capture being replaced delays
  neither (a ping stuck behind an encode used to read as a slow link). The lane owns the input sink,
  merges queued pointer moves, holds a key press back while typed or pasted text settles, and applies
  the display-sleep rule and the secure desktop's. The order the device sent is kept where it matters:
  `selectDisplay` and every other `hostCommand` go through `InputLane.Hold` (what was sent before is
  injected first, what was sent after waits until the work is done, so a click never lands on the old
  layout and a password never beats Lock), and input after a clipboard waits until it is written. Pure
  moves go on past a clipboard or a settle. `releaseAllInput` waits for nothing: it lets go at once and
  cancels the clicks, keys and text still waiting (holds and clipboards keep their place), since the
  device sends it when it leaves. A session's end waits for a clipboard still being written, so it
  can't replace the next session's. A secure desktop blocks new input as soon as the status
  source reports it, not once the device has been told. The session's queue may wait for the lane, never
  the other way round. The loop stops reading at 256 messages in hand. Test:
  `HostListenerTests.InputAndPingsDoNotWaitForTheEncoder`.
- **Scroll signs and scale** (`WindowsInputTranslator.Scroll`): the Mac host's signs. Lines: WHEEL = +deltaY,
  HWHEEL = −deltaX; continuous deltas arrive negated, so WHEEL = −deltaY, HWHEEL = +deltaX, scaled
  at `PointsPerNotch = 96` (120 / 96 = 1.25 wheel units per point, so one wheel notch ≈ 96–100 CSS px
  matches macOS's 1:1 point-to-pixel continuous scroll). Until 2026-11-22 continuous deltas took the line signs and trackpad scrolling ran backwards from every
  client (`MacTrackpadAndWheelScrollTheSameWay`).
- **Native Windows touch & cursor visibility**: `WindowsTouchInjector` (`Platform/Input/TouchInjector.cs`)
  creates a `PT_TOUCH` synthetic pointer device (`CreateSyntheticPointerDevice` / `InjectSyntheticPointerInput`,
  up to 10 contacts) and `SessionAdmission` advertises `HostCapabilities.Touch = true` when available,
  giving native Windows multi-touch scrolling, pinch-to-zoom, touch hold right-click, and automatic
  cursor suppression (`CURSOR_SUPPRESSED`). Each event is a complete snapshot. Lifts use the last
  accepted position, missing IDs cancel, and a full device frees old contacts before adding new
  ones. Windows timestamps injected frames itself. The decoder accepts optional `TouchTiming` but
  the host leaves `touchTimestamps` unset. `SessionAdmission` also advertises `CursorVisibility = true`,
  applying `WindowOptions.ShowsCursor` live to `WgcCaptureStream.SetCursorVisible` and suppressed
  `CursorPosition` updates.
  **Resting fingers** (issue #76): Windows cancels an injected touch that isn't refreshed, and a
  device sends nothing while a finger is still, so the injector sends the last frame again every
  50 ms (`RefreshInterval`) until every finger lifts. **Administrator windows** (issue #77): Windows
  drops a normal process's touch on them without an error, so `RoutedTouchInjector` lets the first
  finger choose the route for the whole gesture: here, through Casement Host Service
  (`HelperTouch`), or, with a service older than pipe version 4, a one-finger tap sent as a click.
  Checked on the test PC (2026-12-22) with a check program: a 1.5 s hold opens the desktop's menu
  (it didn't before), and through an elevated copy of the helper a tap closes Task Manager, a drag
  scrolls its list and a hold opens a row's menu. Not checked: the SYSTEM service itself, a UAC
  prompt or the lock screen by touch, and a real iPad.
- **Scroll momentum**: an iPad flick glides on a PC as on a Mac. `InputLane` wraps the input
  sink in `MomentumInputSink`, which plays `ScrollMomentum` (the Mac's numbers: 1/60 s frames,
  0.998 per ms, ≥ 60 pt/s to start, ends under 10 pt/s or at 3 s) as momentum scrolls through the
  translator's wheel conversion, ticking on the session's `TimeProvider` and the lane's queue (frames due by
  the clock, so Windows' 15.6 ms timer doesn't slow it). The next scroll, a button press,
  `releaseAll` and teardown end it. The synthetic host's input log shows the frames (`momentum`).
  Tests: `ScrollMomentumTests`, `HostListenerTests.FlickGlidesUntilTheSessionEnds`.
- **Search closes on the second tap** (2026-11-30): Win S opens Windows Search but doesn't close it
  (checked on build 26300 with real and injected presses; Win Tab does toggle Task View). So the
  translator sends Escape instead of Win S while SearchHost.exe owns the foreground window
  (`SearchWindow.IsInFront`, passed to `WindowsInputTranslator` as `isSearchOpen`; null on a
  synthetic host), without pressing Win (Win down and up alone opens Start) and dropping that S's
  repeats and release. Checked on the PC: Escape through the host path closes Search and returns
  focus; the translator's sequences were checked here with a throwaway test.
- **Long text is pasted**: a `textInput` over 16 UTF-16 units (dictation, a paste from the iPad)
  goes through the clipboard as on the Mac, since Electron/Chromium apps and some games drop
  `KEYEVENTF_UNICODE` bursts; 16 or fewer are typed. `ClipboardPaster` (one per listener) calls
  `IClipboard.WriteForPaste` (one clipboard open: save every memory-block format,
  `ClipboardFormats.CanSave`, then the text marked out of Win+V history, cloud clipboard and
  clipboard managers), sends `PasteChord` (V with Control: Ctrl 1D, V 2F through the translator),
  and after 1.5 s (the Mac's `pasteRestoreDelay`, on the session's `TimeProvider`) calls
  `RestoreAfterPaste`, which puts the saved formats back only while the sequence number is still
  the paste's (a copy made meanwhile wins). Pastes in a row keep the first one's saved clipboard;
  stopping the listener restores at once. Neither write reaches the client (the window owns the
  clipboard after both; never a "skip the next change" flag). A clipboard another app holds falls
  back to typing, logged once. The synthetic host's input log shows `pasteWrite`, the chord's two
  `key` entries (`key 1D down`, `key 2F down`, …) and `pasteRestore`. Tests: `ClipboardPasteTests`,
  `ClipboardFormatsTests`, `HostListenerTests.LongTextIsPastedAndTheClipboardComesBackUnheard`.
- **Clipboard size** (2026-11-29; the Mac's rule, Clipboard in [mac-client.md](mac-client.md)):
  every clipboard the session sends goes through `ClipboardFit.FittingTheWire`
  (`Protocol/Messages/ClipboardFit.cs`, the port of `ClipboardFit.swift`: the same 32 MiB − 64 KiB
  `MaxEncodedBytes`, the same order, image, then rich text, then text, so nothing is sent; the same
  worst-case estimate before an exact encode) in `HostSessionCore.SendClipboard`, which logs
  `clipboard too large for one message; left out N (1 image, 2 rich text, 4 text)`. Before, any
  clipboard whose JSON passed `Frame.MaxPayloadLength` went out as one frame: huge text or RTF
  (Word's RTF carries its pictures as hex, so a document with photos copies as tens of MB), or a
  PNG within ~48 KB of `Win32Clipboard.MaxImageBytes` (24 MiB, which is 32 MiB of base64; larger
  images were already left out on read). The device closed the connection, and the next session
  sent it again at stream start, so one big copy on the PC dropped every reconnect. The initial
  clipboard now goes once per session (`_sentInitialClipboard`), not on every capture restart (a
  display change, a refit, recovery). `Win32Clipboard` logs kinds and sizes only, under
  `Vantage.Clipboard`: `copied here: text 7 B, rich text 9 B` (or `nothing to send`) and
  `from the device: …` (`ClipboardFit.Summary`). A frame over the limit from an older client still
  closes the connection, as on the Mac. Tests: `ClipboardFitTests`,
  `HostListenerTests.AnOversizedClipboardLosesItsImageAndTheSessionCarriesOn` (fails with "closed
  before a VideoFrame" without the fix). **Needs a real PC** (log:
  `%LOCALAPPDATA%\Vantage Host\logs\host.log`), with an iPad connected: (1) in Word, a document
  with five or more full-size phone photos, Ctrl+A, Ctrl+C: the session stays up, the iPad gets
  the text, the log shows `copied here: text … B, rich text … B` (perhaps an image too) and
  `left out 2` (3 with an image);
  (2) `[IO.File]::WriteAllText("$env:TEMP\big.txt", 'a' * 40MB)` in PowerShell, open it in
  Notepad, Ctrl+A, Ctrl+C: the session stays up, nothing arrives, the log shows `left out 4`;
  (3) with that still copied, disconnect and reconnect twice: each connects at once, with one
  `left out 4` per session; (4) a normal screenshot (Win+Shift+S) still arrives as a picture.
- **Transfers on the PC** (the Mac's menu Files section and ring): `HostTransferList`
  (`Platform/Files/HostTransfers.cs`, UI thread only) keeps a `HostTransfer` per id from the
  listener's `FileSendQueued` (a send waiting its turn), `FileTransfer` and `FileTransferPaused`;
  speed and time left are the Mac's `record` (≥ 0.5 s samples, 0.6 old + 0.4 new), and
  `HostTransferText` words everything as the Mac does ("12.4 MB of 48.0 MB · 6.20 MB/s · 5 sec
  left", "Paused at 45% · resumes when Alex's iPad reconnects", "Received from Alex's iPad · in
  Downloads"; sizes 1,024-based and cut like Explorer's). The listener reports a send's `Finished`
  itself (the engine's is lost when the connection closes under it) and a cut-off send or receive
  as `FileTransferPaused` instead of a failure, so no "Couldn't send" notification; the next
  `Started` with that id carries the row on, and one not back by `ResumesBefore` (1 h) fails then.
  `CancelTransfer` also forgets a paused send and deletes a paused receive's partial. The tray icon
  becomes a ring with an arrow while files move (`TrayGlyph`, drawn per update at the taskbar's
  size into a DIB for `CreateIconFromResourceEx`, 24 steps, cached; down if anything arrives;
  paused files left out), the tooltip and the panel's status say "Receiving Report.pdf, 45%";
  the menu lists the newest 5 (name: detail, Cancel ⟨file⟩, Show ⟨file⟩ in folder) plus Open
  Receive Folder; the panel's Transfers card (newest 4) and Settings › Files (all, Cancel All with
  a confirmation) share `TransferRows`. Finished rows stay 60 s; the app redraws progress at most
  every 250 ms. Tests: `HostTransferListTests`, `TrayGlyphTests`, `TrayMenuModelTests`,
  `HostListenerTests.ACutOffSendIsPausedNotFailed…`, `CancellingAPausedSendForgetsIt`.
- The Windows platform, CLI and WinUI app (`src/Vantage.Host.Windows*`) are built on the PC.
- **Host UI on Windows** (`src/Vantage.Host.Windows`): one design language, Windows 11 Settings' and
  Quick Settings', never a Mac app ported over. **Settings window**: Mica across the whole window
  (NavigationView's rounded content panel is made transparent in `App.xaml`: a card on a panel on a
  window was the box in a box); `PageShell` is every page's frame (a title that stays put above a
  scrolling column, left-aligned, ≤ 1000 wide; a wheel nothing in the window used, such as one
  over the navigation pane after a tap on a page's name, scrolls the page: `MainWindow.OnUnusedWheel`,
  measured on the test PC 2026-11-30 from 0 % to 89 % for a slow two-finger drag); rows are `SettingsCard`/`SettingsExpander`
  (CommunityToolkit, MIT), label and description on the left, control on the trailing edge, 4
  between cards, 24 above a section heading, and `CardStyle` only for free-form content (the code,
  transfer rows). The pane is adaptive (names from 900 wide, icons from 640, overlay below; minimum
  window 560 × 480). Buttons use sentence case; the remote device is "device", never "iPad"; no
  settings search (about ten settings on four pages don't need it). **Tray panel**: one surface,
  flat on the acrylic, with an edge-to-edge footer band; no cards. Show pairing code is the accent
  button only while nothing is paired, then a plain row beside Paired devices; `Fit` measures the
  client area (the window's border isn't part of it) and caps at the screen, with the body
  scrolling above the footer. **Pairing** lives on Devices, with the tray as the fast path;
  `PairingPanel` is shared by both and carries the name to add the PC by; a code that runs out or
  is dismissed with Done is withdrawn (`PairingCodes.Withdraw`), so a dead code never shows. Lists
  are rebuilt only when what they show changes, since `StateChanged` fires several times a second
  while files move and a new row would drop keyboard focus. **Looking at it**: a composed WinUI
  window copies off this PC's screen as black (PrintWindow too, and the build before this one), so
  DEBUG flags render the XAML in-process (no backdrop, frame or flyouts): `--synthetic --capture
  out.png --open-settings general|devices|files|display|about` or `--open-panel`, plus
  `--preview-state empty|one|many|transfers|pairing|problem`, `--window-size WxH`, `--pane-closed`,
  `--expand`, `--theme light|dark` (`PreviewFixtures.cs`: made-up devices and a made-up tailnet).
  `--synthetic` copies register under their own instance key, so they run beside the installed host.
- **Updates** (`Platform/Updates`, `Protocol/Updates`; our own, not Velopack, because the install
  folder must keep its path: the Run value, administrator task, firewall rule, shortcut and tray
  choice all name it). `HostUpdater` fetches `windows-update.json` and `.sig` from
  `releases/latest/download/` (`ReleaseFeed`). A manifest counts only with an Ed25519 signature
  (`UpdateSignature`, domain-separated) from `ReleasePublicKeyHex`, a zip only with the signed SHA-256
  and size, and a staged copy only if its exe says it's the version on offer; only a strictly newer
  version is offered (`UpdateVersion.IsNewer`), and a release without a manifest means nothing's on
  offer. **The private key** is `%USERPROFILE%\.casement\update-signing-key` on the PC, outside the
  repo; lose it and every installed copy needs a manual download. The zip unpacks to `<install>.update`,
  and `UpdateInstaller` swaps: the host starts the staged exe with `--finish-update <pid>` and waits for
  its `swapper-running` file before quitting (`StartSwapAsync`), so a release too broken to run
  leaves the host up; a running exe can't replace itself, so the swapper renames the install to
  `.old`, copies itself in, starts it, and waits ≤ 120 s for the new host to delete `pending`
  (`MarkHealthy`, once it got as far as listening). No word: back to `.old`, and `skip-version` skips
  that version until Try again. The target folder comes from where the swapper is (it must sit in a
  `.update` folder), never from the command line. `UpdatePolicy`: first check 2 min after launch, then
  every 24 h, none while `InstallUpdatesAutomatically` is off; an unattended install needs no
  sessions, file channels, active transfers, pairing code or open window for 5 min (a device that just
  dropped is usually reconnecting). Debug builds don't update unless given a feed. UI: General ›
  Updates (`UpdateRow` has every state's wording) and a Restart row in the tray panel, which sends
  anyone connected to Settings to confirm. Release files: `scripts/make-release.ps1 -Version x.y`
  (zips, checksums, signed manifest; bump the csproj first), uploaded to `host-x.y`; a draft is
  invisible to `releases/latest`. Debug: `--preview-update
  uptodate|checking|downloading|ready|manual|failed|rolledback`; `--update-feed URL --update-key HEX
  --update-soon` runs it for real against a test feed. Tests: `UpdateManifestTests`, `HostUpdaterTests`.
- **Administrator apps**: UIPI drops input a non-elevated process sends to an elevated window, and
  `SendInput` still reports success; Task Manager is always elevated on Windows 11. Before a press,
  `SendInputInjector` checks the target (`ElevatedWindows`: the root window under a click, or the
  foreground one for a key; its process's `TokenElevation`) and raises `ElevatedWindowBlocked`, which
  the app turns into a notification while a screen session is up. The device hears it too:
  `capabilities.canControlAdminApps` says whether input reaches such apps (the host is elevated or
  the desktop helper is connected, asked as each session is admitted; null from synthetic hosts and
  Macs), and `BlockedAppChanged` follows each press (the app's title when it went to an elevated
  window, null once one reaches an ordinary window; moves, scrolls and releases change nothing),
  which `SessionStatusMonitor.SetBlockedAdminApp` turns into `hostStatus.blockedAdminApp` while the
  session is unlocked and no secure desktop is up. The client words the banner and asks before
  sending Task Manager to a host that can't control it. The synthetic host's `--admin-apps-blocked`
  says false and pretends Ctrl+Shift+Esc opened Task Manager (key presses then report it, a click
  clears it). Start at login (the Run value) is turned on once at the first launch of a Release
  build (`StartAtLoginSettled`).
- **Casement Host Service** (ADR 0006; `src/Vantage.Host.Windows.Service` → `CasementHostService.exe`,
  `Platform/DesktopHelper`, `Protocol/DesktopHelper`): General › Control administrator prompts and
  apps runs `CasementHostService.exe install` from the host's folder as administrator
  (`HelperInstall.RunElevatedAsync`; one UAC prompt at the PC). That copies it to
  `%ProgramFiles%\Casement Host Service`, makes an Ed25519 key (seed in `%ProgramData%\Casement Host
  Service\helper.key`, SYSTEM and Administrators only, no inheritance; public half `helper.pub` beside the
  exe), registers the LocalSystem service `CasementHostService` (auto start, restart on failure) with
  `sc.exe`, and deletes the old elevated task. `uninstall` (the switch off, or the Inno uninstaller's
  `RemoveDesktopService`, Windows asking only when the service exists) stops and deletes it and both
  folders. `HostService` keeps one `helper` process (`HelperLauncher`: its own token duplicated with
  `TokenSessionId` set, `CreateProcessAsUser` on `winsta0\default`) in the console session while
  `WTSQueryUserToken` says someone is signed in to it, and none otherwise (so never at the sign-in screen
  after a restart); a helper that exits within 10 s backs off 2× up to 1 min. The helper
  (`SecureDesktopHelper`) serves `\\.\pipe\CasementHostDesktop-<session>`: DACL SYSTEM + the session's
  user (read/write, not create-instance), one instance, `FirstPipeInstance`, and it refuses a client from
  another session or that isn't `VantageHost.exe`/`VantageHostCli.exe`. The host (`HelperClient`,
  retrying every 3 s while the service is installed) sends `HelperHello` with a nonce and trusts only a
  `HelperWelcome` signed over `HelperProof.Transcript(session, nonce)` with `helper.pub`'s key, so
  something squatting on the name gets nothing. Then the helper reports the input desktop (Default,
  Winlogon = secure, Other) on change; input goes to it (`SendInputInjector`: while the secure desktop
  has the input, and from a press aimed at an elevated window until one lands elsewhere; it injects on
  a thread `SetThreadDesktop`'d to the input desktop, through the same `InputBatch` as the host); and
  `WindowsScreenSource` starts `HelperCaptureStream` instead of WGC while the secure desktop is up (a
  change of input desktop, including a change between two non-default desktops, ends the
  running capture). The local desktop revision tells the supervisor to rebind immediately. The
  helper's `DesktopDuplicator` is DXGI desktop duplication on a thread on the input desktop: the whole
  screen first, then dirty and moved rects, copied off one staging texture and cut into ≤ 8 MB messages
  (`HelperFrames.Split`, only the last `IsLastPart`); the host paints them with `UpdateSubresource` onto
  a canvas and hands the encoder a pooled copy. The pointer isn't in those frames (devices that draw
  their own still show it). The helper queues at most three frames and reconnects if it cannot
  report a desktop change. Reopening DXGI only counts as recovery after a frame. A failed
  pipe writer cancels its reader. With the service connected, `hostStatus.controlsSecureDesktop`
  lets the device offer Unlock. Every 500 ms while watched, `SessionStatusMonitor` checks the
  input desktop and whether the foreground window on the regular desktop has a display
  affinity restriction. For the latter the host sends an explanation without a window title,
  sets `isSecureInputActive` and accepts only releases and an unmodified Escape. The optional
  `canSendEscape` lets the device put an Esc key on that banner. It is absent on an inaccessible
  secure desktop, on the lock screen and from older hosts. An Esc from the banner sends the
  same key as a hardware keyboard. It cannot approve the prompt or reveal protected content.
  Windows can mask content without reporting affinity. The two sides negotiate
  `HelperPipe.Version` (Pipe versions, below). Updating an installed service requires turning
  the switch off and on at the PC. Logs: `%ProgramData%\Casement Host Service\{install,service,helper}.log`.
  **A session parked by Remote Desktop** (found on the test PC, 2026-11-30; ADR 0006): an RDP
  connection takes the signed-in session off the console, and when it disconnects the session stays
  disconnected (`query session`: the user's session `Disc`, a new console session at the sign-in
  screen with nobody in it). The host, inside the parked session, logs `locked` at each RDP
  disconnect and "capture didn't start: no displays to capture", and a device saw "The PC is locked"
  with no picture until someone signed in at the PC; the helper only ran for a session on the
  console, so the service installed there on 2026-11-29 never connected. Now
  (`Platform/DesktopHelper/SessionPlacement.cs`): `SessionPlacements.Of(session)` is `OnConsole`,
  `Parked` (not the console session and `WTSConnectState` disconnected) or `Remote`;
  `HostService` serves `SessionToServe()`, the console session with a signed-in user as before,
  else a parked session that `VantageHost`/`VantageHostCli` runs in. `SessionStatusMonitor`'s
  one-second poll (running while a device watches) sees its own session parked and sends
  `HelperBringToConsole` through `HelperClient.BringToConsole()`, again every 15 s while it stays
  parked; the helper (`SessionPlacements.BringToConsole`) leaves it alone when it isn't parked (in
  use over RDP) or someone else is signed in on the console, else `WTSConnectSession(session,
  console, "", wait)` and then `LockWorkStation`, logging a refusal once per reason. While parked the
  host reports the lock without `controlsSecureDesktop` (the helper is connected but has no screen),
  and when the session lands within 10 s of asking it reads the lock again and locks it itself if
  Windows handed it back open: the lock screen is the decision, not a detail. From there the
  existing path shows the lock screen and the device types the saved PIN (Unlocking in
  [pc-on-the-client.md](pc-on-the-client.md)). **Pipe versions**: `HelperPipe.Version` 2 added
  `HelperBringToConsole` (kind 5, no payload, no answer). The host says the newest version it
  speaks, the helper answers `HelperPipe.Agreed` (the lower of the two) and each keeps to it; a
  version 1 helper (Host 1.8 to 1.11's service) answers 1 and hangs up on a newer hello, so the
  host connects again at once saying 1, logs that the installed service is older, and never sends
  it the new kind. Version 4 added `HelperTouch` (kind 6, a complete snapshot of the fingers); the
  helper refreshes resting fingers itself, makes its touch device again when the input desktop
  changes, and cancels every finger when the host goes away or its queue fills. The return to the
  console: built and its tests run on the Mac; **never run on a PC**: whether a SYSTEM
  reattach arrives locked, whether `LockWorkStation` works from the helper, how fast capture comes
  back, and the whole path from a real device need the test PC with someone to approve the
  service's reinstall (turn the switch off and on).
  Published single-file, self-contained and partially trimmed (~13 MB) by `scripts/publish-service.ps1`,
  which `publish.ps1` and `make-release.ps1` call, into the host's folder. Users of the old task
  (`HostSettings.ControlAdminApps`, `AdminLaunch`, `Program.ShouldRelaunchElevated`) keep it until they
  turn the switch off and on; the relaunch is skipped once the service is installed. Test:
  `HelperPipeTests` (the pipe format). On the test PC (2026-11-22) the PC solution, WinUI app included,
  builds clean, 561/565 tests pass (4 opt-in skips) and the trimmed service publishes (13.4 MB), but it
  has **never been installed or run**: nobody was at the PC to approve the install prompt. Still to
  check there, with someone ready to click Yes twice (install, then uninstall): the service starts a
  helper in the console session; the trimmed exe runs; a `VantageHostCli`-named check program connects
  and verifies; Alt+F4 through the helper closes Task Manager where plain `SendInput` can't; a UAC
  prompt (`PromptOnSecureDesktop=1` there) is captured to a PNG and Escape through the helper dismisses
  it; the lock screen takes a PIN from a real iPad; uninstall leaves no service, files or key.
- **Installer** (`installer/CasementHost.iss`, Inno Setup 6.6+; `scripts/make-installer.ps1`, called by
  `make-release.ps1`): `Casement-Host-Setup-x64.exe`/`-arm64.exe` keep the same names every release so the
  READMEs can link `releases/latest/download/`; the zips stay, because the signed manifest points the
  updater at them. Per-user, no UAC, always `%LOCALAPPDATA%\Programs\Casement Host` (a folder the updater
  can replace). The uninstaller lives in `Casement Host Uninstall` beside it, since a swap replaces the
  whole install folder and would delete one inside, and uninstall removes the folder as a whole
  because it can hold files Setup never recorded. Setup stops a running copy (`taskkill`; one running as
  administrator can't be, so it says to Quit) and repoints an existing Run value, but never creates one:
  the host's first launch does. The last page lists the steps to connect and offers Tailscale's download
  only if it isn't installed. `InstallRegistration.SyncVersion` keeps Installed apps' version right after a
  self-update. Never change the script's `AppGuid`: it's how a new Setup finds the old copy, and
  `InstallRegistration.KeyPath` names it too. `-TestInstall` builds a copy with its own name, shortcut and Run
  value, so the script can be tried on a PC with the real host. Tests: `InstallRegistrationTests`.
- **Finding the host again** (a copy from the zip has no Start menu entry otherwise): a Release launch writes `Casement Host.lnk`
  into the user's Start menu Programs folder (`StartMenuShortcut`, `IShellLinkW` through built-in
  COM interop; rewritten when the folder moved, so Start › "Casement" opens the running copy's
  window through the single-instance redirect). The first time the settings window is closed, a
  notification says the host is still running and where its icon is (`AppController.OnWindowHidden`,
  `HostSettings.TrayHintShown`). Windows 11 hides a new tray icon behind the ^ and offers no API
  to promote it; Explorer keeps that choice per executable in `HKCU\Control Panel\NotifyIconSettings\<id>`
  (`ExecutablePath`, `IsPromoted`) and applies a change at once, so General › Show the icon next to
  the clock reads and writes that value (`TrayIconVisibility`; undocumented, so no entry means the
  switch is disabled, never an error). The app's version in logs and About is
  `WindowsHostRuntime.AppVersion` (the informational version), not the protocol's `HostVersion`.
- **Restart guard** (the Mac's `RestartGuard`; `Desktop/RestartGuard.cs`, pure `RestartGuardPolicy`):
  Windows has no veto, so while a screen session is up the guard registers a block reason
  (`ShutdownBlockReasonCreate` on `MessageWindow`, a hidden top-level window: message-only ones
  never get `WM_QUERYENDSESSION`) naming the device ("Alex's iPad is connected through Casement
  Host. …", or "2 devices …") and answers `WM_QUERYENDSESSION` FALSE, so an interactive sign-out,
  restart or shutdown (Windows Update's too) stops on Windows' "This app is preventing restart"
  screen, where the person at the PC cancels or goes ahead. `ENDSESSION_CRITICAL` (`shutdown /f`)
  and `ENDSESSION_CLOSEAPP` (an installer) are never held. `SetProcessShutdownParameters(0x3FF)` asks
  the host first. On `WM_ENDSESSION` TRUE the runtime logs the kind (restart, sign-out
  for `ENDSESSION_LOGOFF`, close-app), stops the listener (waiting ≤ 4 s of Windows' ~5) and the
  app quits. Never send `disconnect` there: connections just drop, as on the Mac, so the iPad keeps
  retrying and reconnects once the host is back after sign-in. The runtime wires it (`Listener.Changed` →
  `Update`), so the console host has it too; synthetic runs never make one. General › Ask before
  restarting while a device is connected (`HostSettings.AskBeforeRestart`, on by default). Settings
  with a non-false default (`AskBeforeRestart`, `NotifyOnArrival`, `AfterArrival`) are `set`, not
  `init`: the source-generated reader gives an `init` property the file lacks `default`. Tests:
  `RestartGuardTests` (incl. `SettingsMissingFromTheFileKeepTheirDefaults`). The real messages and the restart screen still need a check on the PC.
- **HEVC** (the Mac's `preferredCodec ?? .hevc`): `MfVideoEncoder` (was `MfH264Encoder`) encodes
  H.264 or HEVC with the same MFT plumbing and low-latency settings; HEVC is `MFVideoFormat_HEVC`,
  Main 8-bit 4:2:0 (`eAVEncH265VProfile_Main_420_8`), no CABAC switch. `MediaFoundationEncoderFactory`
  probes once (`MFTEnum2`, any adapter; `WindowsHostRuntime.StartAsync` asks in the background, so
  the first session finds the answer ready) and advertises `[hevc, h264]` when the PC has an HEVC
  encoder, else `[h264]`; Windows ships no software HEVC encoder, so a failure on the capture GPU
  makes `Create` throw, `HostSessionCore` falls back to H.264 for that stream, and the factory stops
  offering HEVC. `HostSessionCore.ChooseCodec`: the client's `preferredCodec` if the host has it
  (and the client's `supportedCodecs` lists it), else the host's first; `streamConfig` and
  `videoConfig` name what was chosen, HEVC's `parameterSets` are `[VPS, SPS, PPS]` from the IDR (or
  `MF_MT_MPEG_SEQUENCE_HEADER`), and IRAP slices (16–21) count as keyframes. `--codec h264|hevc`
  offers and streams only that codec; About shows "NVIDIA HEVC Encoder MFT (hardware)". The
  synthetic host stays H.264. Checked on the RTX 5070 Ti at 3840 × 2160, 40 Mbps CBR: in-band
  AUD/VPS/SPS/PPS on every IDR, two IDR_W_RADL slices, TRAIL_R P-frames, Main profile, High tier,
  level 5.1 (NVIDIA ignores the ICodecAPI profile and B-frame keys, as for H.264; the media type
  sets them). Tests: `HevcVideoTests`, `HevcSessionTests`, `NalUnitsTests`, `EncoderNameTests`. An
  iPad decoding the PC's HEVC still needs a device check.
- **Frames that come too early**: WGC before 24H2 has no minimum interval, so in 30 fps text mode
  `WgcCaptureStream` turns some frames away. It keeps the newest of them (WGC's own buffer, no copy)
  and `_heldTimer` delivers it 8 ms after its turn (each held frame has its own deadline, checked
  when the timer runs) if nothing newer came, so the last change of a
  burst always arrives; native dirty rectangles of skipped frames add up until one is delivered.
- **NV12 textures**: `Nv12Converter` starts with 4 (12 MB each at 4K) and adds up to 6 only when the
  encoder still has all of them: `MfVideoEncoder.IsInUse` counts a frame that hasn't come out (also
  one reported skipped) and COM references a driver keeps on the sample, buffer or texture. With none
  free (6 in use, or no memory for more) `CanAcceptInput` is false and the newest frame waits in the
  pipeline; a texture in use is never written. A reference kept 250 ms after its frame came out counts
  as the driver's own cache: the texture gets a new sample and is used again. An encoder whose frames
  never come out runs into `VideoPipeline`'s readiness limit and is replaced. The log says when the
  pool grows and when references are given up on.
- **Dirty regions before 24H2** (the Mac's SCK dirty rects): WGC reports dirty rectangles only
  from Windows 11 24H2 (build 26100, `DirtyRegionMode.ReportOnly`); older Windows used to say 1.0
  for every frame, so `AdaptiveController` never chose text mode and idle frames were never skipped.
  There `WgcCaptureStream` runs `FrameComparer` instead: a compute shader (`Gpu/FrameCompare.hlsl`,
  embedded, compiled once at runtime with Vortice.D3DCompiler, `cs_5_0`, ahead of time by
  `WindowsScreenSource.WarmUpAsync` with the borderless-capture request) compares each delivered
  frame with the last in 32 × 32 blocks, writes the changed pixels into its own R32_UINT copy of
  the previous frame (no extra full-frame copy) and one byte per block (8 KB at 4K) to a ring of 8
  staging textures. The capture thread only queues the compute pass and staging copy without
  flushing; `CapturedTexture.DirtyRatio` tries the frame's own staging slot non-blockingly
  (`DO_NOT_WAIT`) and returns `0` only when that own slot resolved unchanged. If the frame's own
  pass isn't ready yet, it reads the previous frame's slot (`DO_NOT_WAIT`) to update
  `_lastKnownRatio` for text-vs-motion adaptation and returns at least `FrameChange.MinChangedRatio`
  (or the last non-zero fallback / `1` if slots were reused), so a previous unchanged frame never
  suppresses a newer changed frame. Pure rules in `FrameChange`: no changed block = exactly 0 (the core skips it), else
  the changed share but at least 0.0005 (a caret blink at 4K–8K stays above `IdleDirtyRatio`);
  alpha is ignored; the first frame is 1. Every sequence on the shared context holds
  `GpuDevice.LockContext()`. `--dirty-regions native|compare|none` (default native, which falls
  back to compare; `run-dev.ps1 -DirtyRegions`); the log says `dirty regions compare`, then
  `dirty compare on …` every 10 s, and the session logs each `video mode text|motion` change; the
  Display page shows the source. Checked on the RTX 5070 Ti at 3840 × 2160 with compare forced: a
  window repainting the same pixels at 10 Hz sent no frames (76 identical frames skipped; `none`
  sent all of them), a 10 Hz counter went to text mode at ~18 KB/s with ratios 0.0005–0.003,
  readback 0.2 ms mean; WGC here sends nothing at all for a truly still screen. Tests:
  `FrameChangeTests`, `FrameComparerGpuTests` (skipped without a D3D11 device; prints the 4K cost,
  ~0.65 ms per frame with a synchronous readback). A real 22H2/23H2 or Windows 10 PC is unchecked.
- **Virtual display** (2026-11-30, the Mac's virtual display ported; decision and sources in
  [`docs/research/windows-virtual-display.md`](../research/windows-virtual-display.md)):
  `HostEnvironment.DisplayFitter` is `Capture/VirtualDisplay/VirtualDisplayFitter`, in front of the
  monitor-mode `DisplayFitter` below. When an IddCx driver speaking SudoVDA's protocol answers
  (Casement Virtual Display, interface `{225780ba-…}`, else an installed SudoVDA), a fit adds a
  monitor of the device's own pixels (`VirtualDisplayPlan`: points × scale, even, long side ≤ 5120,
  short side ≥ 720, 120 Hz, scale from `DisplayScales.Choose`, a GUID hashed from the shape), waits
  ≤ 5 s for Windows to turn it on, sets its mode (`CDS_FULLSCREEN`) and scale, and makes it main by
  moving every source so the virtual display is at 0, 0. Never use `SDC_SAVE_TO_DATABASE`.
  The first one-second watchdog timer starts immediately after Add. A ping runs outside the fit
  lock because initial setup and rotation can each take longer than SudoVDA's default three seconds.
  The same shape is reused. Rotation adds the replacement before removing the old monitor.
  After settling, `DisplayChoice` resolves the owner's adapter LUID and target ID to the current
  GDI source, even if another monitor became primary. A missing held target retries capture.
  No driver or a refused initial fit falls back to the monitor's own modes.

  **Extended mode** (default) keeps PC monitors on. Before Add in either mode,
  `VirtualDisplayWindowMover` records visible app windows' workspace placements, monitor names,
  origins and scales in memory. Snapped windows use their visible tile in workspace coordinates
  when user32 exports `IsWindowArranged`. This preserves geometry, not Windows snap groups.
  After scaling, the host fits normal rectangles to the virtual work area. It posts the placement
  twice with `WPF_ASYNCWINDOWPLACEMENT` so the second request reapplies the intended rectangle
  after a cross-monitor DPI change, or maximizes on the destination. Windows minimized during
  the session stay minimized on return, with their original restore rectangle.

  A hidden owner doesn't exclude an app. Visible dialogs follow their owners. Tool, no-activate,
  shell, cloaked and host windows are skipped. Borderless full-screen windows without a caption
  or resize frame (some F11 browsers and games) stay on the PC. Elevated apps may refuse moves.
  The existing 500 ms desktop poll checks newly foregrounded windows, including apps restored
  from the taskbar, and retries transient monitor or window lookup misses.
  Rotation and replacement keep original placements. After removal, the host replays them for
  surviving visible windows on the same desktop whose process, thread and source monitor still
  match. A handoff within one second reuses those records while queued moves finish. A crash
  loses them. Check snapped, maximized and minimized windows at mixed DPI on Windows.

  **Turn off PC monitors while using the virtual display** (opt-in, read on a new fit) leaves
  window migration to Windows. Snapshot and validate active paths and modes before Add. Set the
  virtual mode, apply only its path at the origin in one topology change (skip extended MakeMain),
  then scale the resulting source. Discard unused window placements when it is the only monitor.
  If the snapshot or switch fails, make the virtual display primary in extended mode and move
  windows when the PC monitors remain active.
  Rotation retains the original snapshot. Try a strict restore before removal. On failure (including
  error 31), remove the virtual monitor and check for automatic restoration for up to 300 ms before
  an `SDC_ALLOW_CHANGES` fallback. Two further attempts, spaced 300 ms apart, each check
  for automatic recovery first. Check target identities, rotation, resolution, position and
  reported refresh within 0.5 Hz. Access denied retries every two seconds and on reconnect.
  Stop a replacement fit if the original layout remains unverified.

  The first live virtual-only test recovered 4K, 240 Hz, HDR and scaling despite two strict restore
  failures. The revised switch and recovery still need live verification. A crash loses the snapshot.
  Recovery relies on Windows and driver removal. A disabled watchdog or another application pinging
  SudoVDA can leave PC screens dark. Check forced exit, lock/UAC, sleep and hotplug locally.

  Install: Settings › Display ›
  Virtual display (shown when Setup put a package in `VirtualDisplay\` beside the host, or it is
  installed) runs `CasementHostService.exe install-display` elevated (`DisplayDriverInstaller`:
  trusts the package's `.cer` if any, `SetupCopyOEMInf`, a root device `Root\Casement\VirtualDisplay`,
  `UpdateDriverForPlugAndPlayDevices`); `uninstall-display` and Casement Host's uninstaller remove
  the device, the store package and the certificates (`HKLM\SOFTWARE\Casement\VirtualDisplay`).
  The package is built and signed on the PC from the fork recipe in `WindowsHost/driver/README.md`
  into `driver/dist/<arch>/` (ignored), which `copy-virtual-display.ps1` puts in a build. Tests:
  `VirtualDisplayTests` (the plan, the driver's bytes, the fitter with a fake driver and clock).
  **Needs the PC**: with Apollo's SudoVDA installed, an 11"
  iPad fills edge to edge at 2420 × 1668 and 200 % while the PG32UCDM stays at its 240 Hz mode; a
  rotation; disconnect makes the monitor main again; killing `VantageHost.exe` mid-session removes the
  display within ~3 s; whether Memory Integrity blocks a non-Microsoft driver signature on x64; then
  the Casement build installed and removed from Settings. ARM64 needs Microsoft attestation signing.
- **Display fitting** (no virtual display driver): `selectDisplay{fitViewport, useVirtualDisplay: true}`
  switches the main display's mode and scale. **Scale** (`DisplayScales`): Windows App (RDP) makes its own session at the device's pixels
  and scale (`RdpCoreTS` event 168 on the test PC: an iPad at 2420×1570; a Mac session running at 192 DPI),
  which is why its taskbar looks right on an iPad; a mode alone gave 2560×1600 at 100%, far smaller.
  `DisplayScales.Choose` picks the step giving the desktop about the device's own points (floor 1024×720
  points), through the undocumented `DisplayConfigSetDeviceInfo` type -4. The value is relative to the
  mode's recommended scale; the registry keeps one per monitor and mode, but the live value carries
  across a mode change, so restore sets it before the mode (the other order flashed 225% in the user's
  own mode for ~95 ms), checks it after, and `display-restore.txt` lets the next launch undo a crash
  (`FailFast` left the 4K mode at 225%; recovery took 158 ms). Checked on the PG32UCDM with a throwaway
  client: an 11" iPad's 1210×834@2 gets 2048×1536 at 175% (1170×878 points, taskbar 84 px; a 13" gets
  150%), frames keep coming across the scale change, and mode and scale come back. Other windows can
  move across the change, as with any mode switch. The mode rule below now floors at the viewport in
  points. A portrait tablet can also use a squarer mode on a wide monitor. `HostEnvironment.DisplayFitter` (`IDisplayFitter`, null on synthetic hosts)
  is `Capture/DisplayFitter.cs`: `ChangeDisplaySettingsEx(name, mode, CDS_FULLSCREEN)` (temporary,
  never in the registry; Windows put the mode back by itself when the host was killed), restore =
  `ChangeDisplaySettingsEx(name, null, 0)`; one session holds a display, a second streams what's there
  (`Busy`). `DisplayModes.Choose` (pure, `DisplayModesTests`): candidates ≥ 1280×720, ≤ the native
  mode, and ≥ viewport points. Keep the current mode when its shape is within
  1% of the viewport's; else the best coverage (letterboxed fraction), ties by pixel count nearest
  viewport × device scale. Switch only for ≥ 5% more coverage. Below 720 points wide, a
  portrait viewport is only matched to a portrait or square mode. A custom resolution of the device's exact shape added by hand (NVIDIA Control Panel, AMD
  Software, CRU; impossible on NVIDIA while DSC is on) wins at its own refresh rate, so 2420 × 1668
  at 60 Hz beats 2048 × 1536 on the 240 Hz monitor. `DisplayScales.Choose` reads its 1024 × 720-point
  floor as long × short side (portrait virtual displays). `Host/DisplayChoice` (one per session) owns display choice and fitting: `Wanted(select)`
  remembers whether the device wants the display fitted, `ChooseAsync(select)` (with capture
  stopped) reuses a nonempty handshake list once within one second on the same desktop revision
  (refreshes, missing selections and retries list again), fits or restores the mode as wanted, waits ≤ 1 s for the new size
  and picks the display (explicit id, held virtual target, otherwise main). After a change it `IsSettling`: windows and the
  taskbar need `LayoutSettle` (1200 ms) more to redraw at the new mode and scale, which the device
  must never watch. `HostSessionCore.StartStreamingAsync` opens the capture and the encoder in that
  time (`TryOpenEarlyAsync`; `HoldFrames` keeps only the newest captured frame), then
  `SettleAsync` lists the display again. If it still has the same pixels and refresh rate and the
  capture is running with a frame to show (`StillFits`), the stream goes on: the frame held at
  `RedrawDone` (1400 ms after the change: the redraw was measured ending at 1.24–1.33 s, and this
  capture was already running) is the first one sent, and `streamConfig` goes out then. Otherwise,
  or when the early setup failed, everything is opened again as before, after the full wait. The
  early try is `VideoEncoderSettings.Tentative`: a failure then never marks the hardware encoder or
  HEVC as broken, and there is no H.264 fallback until the real one. Never send a frame from before
  the settle is over. `CaptureSizedForOldMode` drives the retry below; `StopFitting`/`RestoreNow` serve
  `restoreDisplays` and `RestoreAtEnd` teardown; `HostListener.StopAsync` calls `RestoreAll`.
  **Holds belong to the device** (`Host/DisplayHolds`, one per listener in front of the fitter, which
  sees one owner per client key fingerprint): a session of the same device takes the hold over
  (the same viewport is `Unchanged`, no switch; no `Busy` while the old session hasn't noticed its
  connection died), and a session that ends without a goodbye (no `disconnect` from the device, not
  ended by the host) lets go after `ReconnectGrace` (10 s) unless the device fits it again, so a
  dropped connection's reconnect doesn't switch the PC back and forth. A goodbye, `restoreDisplays`
  and listener stop restore at once; another device asking during a grace ends it first. A screen
  session from another device takes the screen (`HostListener.TakeOverScreenAsync`, One screen at a
  time in [connection.md](connection.md)). Screen admissions run one at a time and wait for closing
  owners too. The displaced session's goodbye restores its mode before the new device fits its
  own, so `Busy` no longer comes up between two devices. Casement
  closes the screen with `disconnect` (`ClientSession.disconnect(endingSession: true)`), so a
  deliberate close restores at once (~15 ms, the mode back ~1 s later) while a drop or the app going
  to the background holds it. A restore Windows refuses (`DISP_CHANGE_FAILED` while a UAC prompt or
  the secure desktop is up; seen on the test PC) used to be forgotten, leaving the PC in the fitted mode
  until the host exited; `DisplayFitter` now keeps it and tries again every 2 s, and a fit on that
  display meanwhile retains the original mode and scale even if the next fit fails or changes
  nothing. A virtual monitor of the same shape is checked against the actual main display
  and reused for scale-only changes. A
  refit comes from the `selectDisplay` Casement resends when its viewport changes
  (`ClientSession.updateViewport`); **`viewportChanged` only forces a keyframe**, as on the Mac (no
  client sends it; the 500 ms `ScheduleRefit` path and `IDisplayFitter.WouldChange` are gone).
  Right after a change WGC can still size a new capture for the old mode: the start retries until
  the size matches (≤ 2 s; the early try gives up when the settle time is over), and a capture's stop callback carries its start's generation so a
  replaced one's late stop is ignored. `canManageVirtualDisplay` follows
  `HostSettings.AllowDisplayFitting` (Display page switch, default on). Checked on the 4K PG32UCDM: a
  1376×1032@2 viewport got 2560×1600 (2048×1536 is listed but too small at 150%), Windows dropped the
  scale to 100% in that mode (2560×1600 points), frames arrived at 2560×1600 within ~0.9 s, and
  `restoreDisplays` brought back 3840×2160 at 150%. Tests: `DisplayFittingTests` (fake fitter; the
  grace on a `FakeTimeProvider`). Measured on the test PC (2026-11-22, 1366×1024@2 → 2048×1536 at
  150%): the taskbar finishes redrawing ~1.24–1.33 s after Windows reports the new scale; with a
  600 ms settle the first frame showed it mid-redraw 3 of 3 times, with 1200 ms it was final 3 of 3
  (request → first frame ~2.3–2.5 s). A dropped connection reconnecting at 2.5 s kept the mode with no
  switch; one that didn't come back restored at 10.04 s. During a restore the PC's own monitor
  shows the fitted mode at 100% for ~1 s (the scale goes back first). Open: on that run the monitor
  came back at 59 Hz instead of its saved 240 Hz after the host woke it, before any fitting.
- **The PC's sound** (the Mac's Mac audio, same wire: `audioRequest` 63 → `audioConfig` 73, then
  `audioPacket` 102 every 10 ms; Opus 48 kHz stereo, 480-frame packets, 128 kbps). `HostEnvironment.Audio`
  (`IAudioSource`, null = none) delivers 10 ms `AudioBlock`s; `HostSessionCore` advertises
  `capabilities.audio` only while `UnavailableReason` is null (to every client, like the Mac), answers
  `audioRequest` only from a client with `features.macAudio`. A per-session audio queue serializes
  starts and stops independently of video, and shutdown cancels a pending start and drains
  this queue. The host posts `audioConfig` and starts capture
  on the first `enabled: true` (a failed start adds `audioConfig.unavailable` with the source's
  reason), stops on `enabled: false`, teardown, or the source's `onStopped` (then `unavailable`).
  `Protocol/Audio`: `AudioRepacketizer` (the Mac's rules: the sample count is the clock, a buffer more than
  15 ms off it or flagged discontinuous pads the partial block with silence and starts a new
  timeline), `SilenceGate` (process loopback keeps delivering digital silence where SCK and endpoint
  loopback deliver nothing: after 500 ms of blocks under −90 dBFS it holds blocks back, so
  `captureNanos` jumps and the client sees a pause, not endless quiet packets), `PcmConverter` (any
  WASAPI layout to 48 kHz stereo float; −3 dB fold-down, linear resampling as a fallback only),
  `AudioStreamEncoder` (Concentus, the managed libopus port, on its own loop; a bounded queue of 50
  blocks so the capture thread never waits; sequence continuous across pauses; stats every 10 s in
  `Vantage.Audio`: packets/s, kbps, bytes/packet, ms/encode, silent blocks held back, timeline
  restarts), `SyntheticAudioSource`/`ChimeSynth` (the Mac's chime). Packets go on the control lane
  through `FramedConnection.PostAudio` (~180 B each: never behind a P-frame or a 256 KiB chunk, and
  refused past 50 queued so a stalled socket drops sound instead of delaying it). Platform
  `Audio/`: `WasapiAudioSource` probes once (30 s retry after a failure) and opens process loopback
  (`ActivateAudioInterfaceAsync` on `VAD\Process_Loopback`, `EXCLUDE_TARGET_PROCESS_TREE` for the
  host's PID, 48 kHz float asked for), else the default render endpoint's loopback (48 kHz float
  through `AUTOCONVERTPCM`, else the mix format through `PcmConverter`); `WasapiLoopbackCapture` is
  one MTA thread on the WASAPI event (20 ms timeout), `qpcPosition` × 100 as `captureNanos` (now
  minus the packet when flagged or missing), and reopens on an `IMMNotificationClient` default-device
  change or an invalidated device (backing off to 4 s, ~8 s in all, then `onStopped`). All COM is by
  vtable (`WasapiInterop.cs`, callbacks through `NativeCallbackObject`). `--audio auto|process|endpoint|off`
  (`run-dev.ps1 -Audio`). Checked on Desk PC (default output a SteelSeries Sonar virtual device)
  with SAPI speech: `audioConfig` 13 ms after the request, 100.3 packets/s, 159 bytes a packet
  (3–261), every step 10 ms except two 250 ms jumps at sentence breaks (the gate), 0 packets in the
  2.5 s of silence before speech, decoded RMS ~0.02 while speaking, 0.1–0.3 ms per encode; process
  loopback's timestamps jump 25–50 ms as a render stream starts or stops (logged as a timeline
  restart, inside the gate's silence). Tests: `AudioRepacketizerTests`, `SilenceGateTests`,
  `PcmConverterTests`, `AudioEncodingTests` (layout bytes, JSON keys, Opus round trip),
  `FramedConnectionAudioTests`, `AudioSessionTests` (gated both ways, config/unavailable, restarts
  from 0, stops on disconnect); opt-in `AudioLiveTests` (`VANTAGE_LIVE_PC_AUDIO=1`; the PC speaks).
  An iPad hearing a PC still needs a device check (and the client to show Mac Audio for a PC).

```
cd WindowsHost && dotnet test --solution Vantage.Windows.slnx     # 470+ tests, incl. listener end to end; 3 opt-in live ones skip
dotnet WindowsHost/src/Vantage.SyntheticHost/bin/Debug/net10.0/Vantage.SyntheticHost.dll --port 47862 \
  --pairing-code 246810 --pairing-code-rearm 3 --display-asleep --clipboard-text "from the PC" \
  --input-log /tmp/in.jsonl --state-dir "$(mktemp -d)"
VANTAGE_INTEROP_HOST=127.0.0.1:47862 VANTAGE_INTEROP_INPUT_LOG=/tmp/in.jsonl \
  VANTAGE_INTEROP_CLIPBOARD_TEXT="from the PC" xcrun swift test --filter WindowsHostInteropTests
```

**Apps rail, Fill Windows and text focus** (`appCommand` 67, `windowOptions` 68, `appList` 76,
`appIcon` 77, `textFocus` 78; `Messages/AppMessages.cs`): the PC host knows the types and has their
golden vectors, so the wire stays in step, but implements none of it and never advertises
`HostCapabilities.apps`, `windowFill` or `textFocus`; a device therefore never sends it those kinds,
hides Apps for a PC, and leaves Fill Windows out of a PC's menus. Doing it on Windows would mean the
top-level windows of `EnumWindows` (or the taskbar's), `SetForegroundWindow` with the foreground lock
(the host would need to be the foreground process or hold `AllowSetForegroundWindow`), and UI
Automation focus events for text fields.
The codec also understands `promptFocus` (91), `appFocus` (92), opening by bundle ID and
sized icons. Windows omits both `promptFocus` and `appMode` from admission. The shared vectors
cover populated and empty prompts, a ready window and a launch without geometry.
**Trackpad & Keyboard & Live Mic on Windows**: the iOS client shows **Trackpad & Keyboard**
in a PC's menu and Info sheet just as it does for a Mac, gated on
`HostCapabilities.inputOnlySessions`. **Live Mic** in the session panel is capability-gated on
`HostCapabilities.liveMic`; on Windows, a host streams incoming 48 kHz mono PCM into a virtual
audio cable selected in General → Live microphone. `LiveMicMonitor` matches a unique active VB-CABLE
(CABLE Input → CABLE Output) or Steam Streaming Microphone (Speakers → Microphone) pair by full
friendly names. On an MTA it checks a fresh `IAudioSessionManager2` session snapshot on the capture
endpoint every 250 ms while subscribed, with 500 ms of inactivity before stopping. It checks
pairing again every three seconds. The first status includes existing capture activity. Unknown
or ambiguous pairs are manual only (`hostListening` omitted, with a final false if previously true).
No audio is read and the Windows default input never changes. Only the render thread discards
stale frames. Rejected writes leave the last accepted timestamp alone. The session logs the first
packet and aggregate counts on stop, outside the render loop. A silent WASAPI probe on Windows
verified Steam capture start, an already-open input on join, debounced stop and no self-trigger
from rendering. VB-CABLE and calls in conferencing apps still need a live check.
**Window sessions** use purpose byte 3. The Windows codec mirrors the optional negotiation
fields, `windowRequest` (85), `windowList` (86), stream flags and pause state for wire parity.
Windows admission refuses this hello before authentication. No Windows host advertises the
capability, exposes its task list, or offers the browser share.

**The stream asked for with the sign-in**: `Authenticate.SelectDisplay` from a paired device is
answered with `AuthResult.DisplaySelected` and handled at the start of `ReceiveLoopAsync` like a
`selectDisplay` that arrived first (see The first request in [connection.md](connection.md)).
`audioRequest` is taken by the receive loop itself, so sound still opens while the display is fitted.

**Golden vectors**: `WindowsHost/tests/golden/{swift,csharp}/<name>.frame`, the same 114 messages
defined in `Packages/VantageCore/Tests/VantageCoreTests/WireGoldenVectorTests.swift` and
`WindowsHost/tests/Vantage.Protocol.Tests/GoldenVectorTests.cs` (including `authenticateSelectDisplay`, `authResultDisplaySelected`, `authResultCursorVisibility`, `windowOptionsHideCursor`, `authResultStillFrame`, `helloStillFrame`, `stillFramePNG`, `stillFrameJPEG`, `authResultTouch`, `touchEvent`, `touchEventEmpty`, `windowListWithApps`, `windowLaunch`, `windowIcons`, `authResultSearch`, `hostCommandOpenSearch`). `TouchEvent` (kind 126, fingers as real touches) is decoded and injected via `WindowsTouchInjector` (`PT_TOUCH`) when `HostCapabilities.Touch` is advertised. Each side decodes the other's
(JSON compared key for key after canonicalising, binary byte for byte);
`VANTAGE_WRITE_GOLDEN=1` rewrites a side's files (the Swift wire encoder sorts JSON keys, so only
messages that changed show up in the diff). A change to any message must update both lists.
**Interop harness**: `Tests/ClientSessionTests/WindowsHostInteropTests.swift` (opt-in,
`.serialized`) drives the real `ClientSession` and raw channels against a running Windows host:
pairing, burning, probe, version mismatch, the stream decoded with VideoToolbox (a PNG is written,
`VANTAGE_INTEROP_PNG`), keyframe requests answered < 100 ms, exact pong, input and clipboard in the
input log, sleep/wake status, attach tokens (single use, same address: ::1 ≠ 127.0.0.1), and
files resuming after a cut both ways (`VANTAGE_INTEROP_FILE_BYTES`; host → client needs a second
host with `--send-file-on-connect` named by `VANTAGE_INTEROP_FILES_HOST` and
`VANTAGE_INTEROP_SEND_FILE`: the listener re-offers an interrupted send under the same id when that
device reattaches). The unchanged `LiveHostFilesTests` and `SessionUITests` (hosts via
`TEST_RUNNER_VANTAGE_TEST_HOST` with `--send-file-on-connect`, `…_SYNTHETIC_HOST` with
`--display-asleep`, `…_UNAVAILABLE_HOST` with `--capture-fails-for 6`) also run against it; the
Mac-audio UI test runs against it with either `--platform` (the toggle reads "PC Audio" for a PC;
unchecked on the Mac so far). Use ports ≥ 47860 and never 47820.
**Who may connect** (2026-11-29): `PeerPolicy.IsAllowed(remote, local, ownTailscaleAddresses,
allowLoopback)` takes a peer only when the connection reached one of this PC's own Tailscale
addresses (`PeerPolicy.LocalTailscaleAddresses`, read per connection through
`HostListenerOptions.TailscaleAddresses`); 100.64.0.0/10 alone no longer counts (carrier-grade NAT,
other VPNs). `GreetingGate` caps connections waiting for their first message (16, 2 per address,
loopback only in the total) and `HelloTimeout` gives them 5 s; the Mac's 64 KB pre-sign-in frame cap
isn't ported (`FramedConnection` still buffers up to 32 MB). **Pairing links** (the Mac's QR code):
`Hello.PairingLink` and `Authenticate.PairingProof` decode and are ignored, so a device that scanned
a Mac's link and reaches a PC falls back to the six-digit code; `PairingLinkProof.Compute` matches the
Swift proof (`PairingProofMatchesSwift`). Showing links, `SessionCrypto` and a private-network mode
on Windows are a workstream of their own. Needs a PC check: the own-address rule on Windows 11 with
Tailscale (`socket.LocalEndPoint` against the adapter's addresses).
**Stream stats, Siri, and Search** (2026-11-29; Search 2026-12-26): `VideoPipeline.BitrateChanged` posts `StreamStats` (kind 22)
whenever the bitrate moves (see Quality in [connection.md](connection.md)); `HostCommand.OpenSiri`
and `HostCommand.OpenSearch` are in the codec and vectors (`hostCommandOpenSiri`, `authResultSiri`,
`hostCommandOpenSearch`, `authResultSearch`), never advertised, and ignored.
**Stream pause** (`StreamPause`, kind 66, 2026-11-29): in the codec and the golden vectors
(`streamPause`, `authResultStreamPause`) only. The PC never advertises `HostCapabilities.streamPause`,
so a device leaving for a moment keeps the connection and drops what the PC still sends, then asks
for a keyframe on return (checked against the synthetic host); `HostSessionCore` would ignore the
kind. Pausing `VideoPipeline` and the audio source like the Mac's `VideoPacer` is left for later.
**Crash supervision and GPU/COM lifetime** (2026-12-07): `HostWatchdog` (`Startup/HostWatchdog.cs`,
launched as `VantageHost.exe --watchdog <pid> <event> <stateRoot>`) watches the host process and
restarts it with `--background` after unexpected non-zero exits (backing off 2→30 s, capped at 5
restarts per 5 minutes, logged to `logs/watchdog.log`). Deliberate exits (`AppController.QuitAsync`,
sign-out, and `UpdateInstaller` swaps) signal the clean-exit event and wait for the watchdog to exit
first so it never restarts a quit and never holds a file handle in the install folder during a swap;
`--synthetic`, `--capture`, and `--no-watchdog` skip it. `GpuDevice` references are held by every
resource that touches the D3D11 device (`TexturePool`, `CapturedTexture`, `FrameComparer`,
`Nv12Converter`, `MfVideoEncoder`), `WgcCaptureStream.Teardown` re-acquires `_gate` after disposing
WGC objects before freeing GPU resources, `MfVideoEncoder.DisposeAsync` waits for in-flight
encode/ICodecAPI calls and the event thread before releasing COM pointers, `WasapiAudioSource` uses
a `TaskCompletionSource` (never a disposed `ManualResetEventSlim`) across `[UnmanagedCallersOnly]`,
`WasapiLoopbackCapture` advances stale-QPC drain bursts monotonically and rate-limits timeline
restart logs, and `AppController.RunOnUi`/`Refresh` stop dispatching once `_quitting` is set.
