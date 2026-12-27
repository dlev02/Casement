# Dictation and the computer's sound

Part of the project guide; [`CLAUDE.md`](../../CLAUDE.md) has the naming, layout and repo rules this assumes.

**App Audio** is the separate per-window choice, initially off even when Mac Audio is normally
on. `AudioCapture(application:)` includes the owning process on its own ScreenCaptureKit filter.
An unavailable owner fails the request. Never fall back to display audio. Other windows and tabs
of that app can be heard. The guest browser receives no audio. A native window session advertises
no host dictation engines and exposes no saved-password action.

- **Dictation** (`Vantage/Dictation`, `VantageHost/Dictation`, design in
  `docs/research/audio-dictation-files.md` §B/§D): the strip's mic button (hold to talk, tap to
  toggle) opens `DictationPanel` (redrawn 2026-11-29): the words are the card (`.title3`, `.title2`
  on a regular-width iPad), live as recognised with a one-line prompt before the first, editable
  in review; a slim top line (status, the clock, the engine's name once there is text and only
  when it says something, History) and under the words compact round glass buttons: Cancel,
  the microphone, the language, then Undo, Send + Return and Send. On wider cards (iPad, Mac,
  Vision Pro, landscape phones) Send + Return (`Send ⏎`) and Send render as labeled Liquid Glass
  capsule pills matching `RoundButton`'s height; `ViewThatFits` falls back to tighter spacing and
  compact round buttons on a narrow phone or at large text sizes (at 46 + 10 it overflowed an
  upright iPhone and pushed the strip off screen). While dictation is active on iPad, the floating
  viewport minimap hides so it never overlaps the panel. **Send + Return timing**:
  `ScreenSessionModel.deliverDictation` waits `dictationReturnDelay` (150 ms) after `textInput`
  before tapping Return (`0x24`), keeping `.sent(pressedReturn: true)` and disabled Undo intact;
  both hosts (`HostSession`, the Windows host's `InputLane`) also enforce a short settle window (`60 ms` after
  typed text, `150 ms` after pasted text) before injecting a following key down so a HID Return
  cannot overtake CGEvent Unicode text or arrive before an Electron/Chromium app commits a paste.
  The Mac host also holds typed text `60 ms` after a key, for the same reason the other way round (#57).
  A tap on the live words stops listening and opens them for
  editing (also an Edit accessibility action). **Mute** is Pause/Resume as one button where Drew
  drew it: `mic.fill` with a red ring that follows the level while listening (none with Reduce
  Motion), `mic.slash.fill` while paused ("Muted"), `mic` after listening (tap starts again,
  adding to the words); `.muted`/`.unmuted` haptics. **Language** (`DictationLanguage`,
  `vantage.dictationLanguage`, a locale identifier for this device, empty = the device's
  language): the button shows the code ("EN") and opens a popover (`DictationLanguagePicker`,
  `.presentationCompactAdaptation(.popover)`, no system menu): this device's language, its other
  preferred languages the engine takes, then All Languages. The popover is as tall as its rows
  (440 pt once All Languages opens), not a fixed 360–440 pt that left mostly empty glass with the
  dictated words showing through; the badge stays inside its circle at any text size, and the card's
  status line stops growing at accessibility2 ("Listening" broke inside the word beside the clock). Apple's list is
  `SpeechTranscriber.supportedLocales` (`DictationTranscriber`'s where SpeechTranscriber isn't
  offered, as `LiveTranscriber` does); MacWhisper takes Whisper's codes and Parakeet its 25
  (`DictationLanguage.codes(for:)`); an unknown Mac engine says it picks the language itself.
  The choice reaches `LiveTranscriber.make(locale:)`, the Mac's `DictationControl.language` and
  Parakeet's `language`. Changed mid-recording (`DictationController.languageChanged`): nothing
  said yet starts over; otherwise the stretch finishes (its words kept) and listening carries on
  in the new language. Checked in the simulator: FR showed and listening restarted, but the
  French model couldn't download (simulator apps here have no internet), and that failure shows
  the system's raw message ("assistant.fr_FR asset unavailable…"), which predates this change.
  **Sent and Undo**: after Send the card stays (`Phase.sent`, 5 s, 15 with VoiceOver; a click,
  key or typing on the computer closes it at once) saying "Sent to Mac" with the text dimmed and
  Undo, which takes the text back off the computer (`ScreenSessionModel.undoDictation`, rule in
  `DictationUndo`: up to 16 UTF-16 units, typed or pasted, one Backspace per character; longer
  text, always pasted, ⌘Z on a Mac or Ctrl Z on a PC, sent as written through `tapChord`; a
  PC that types long text because another app holds its clipboard undoes that with Ctrl Z too)
  and puts it back in review to fix and send again (`.tookBack` haptic). Undo is dimmed, with the
  reason as its hint, after Send + Return, once anything else reached the computer, and in every
  other phase. When dictation goes idle, the panel stops accepting taps immediately and closes
  without a removal animation so touches reach the computer again. Checked against the PC synthetic host's input log: "Hi there" then Undo arrived as
  8 Backspaces; a 41-character text was pasted (Ctrl V) and undone with Ctrl Z; after Send +
  Return Undo was dimmed. `DictationUndoTests` pins the rule. "On this iPad" runs `SpeechAnalyzer` (`LiveTranscriber`,
  downloads the locale model via `AssetInventory`); "On the Mac (MacWhisper)" streams 16 kHz PCM16
  as `micAudio` (123) between `dictationControl` (64) begin/commit, and the host writes a temp WAV,
  runs `mw transcribe --language xx`, deletes the WAV, and answers `dictationResult` (74), falling
  back to macOS SpeechAnalyzer. All three kinds are capability-gated: the client says
  `Hello.features.dictation`, the host lists `HostCapabilities.dictationEngines`, and the client
  uses the Mac only when that list contains `macwhisper` (older hosts drop the session on unknown
  kinds). Text arrives as `textInput`; the host types up to 16 UTF-16 units and pastes anything
  longer (`ClipboardBridge.paste`: this-Mac-only, transient-marked, ⌘V, the old clipboard back
  after 1.5 s unless something was copied meanwhile, never synced to the client). The V is the key
  that types it on the Mac's current layout (`PasteKey`; tests in `HostInputTests`): a key goes out by
  its place, and until 2026-12-27 a paste was ⌘K on Dvorak and ⌘C on Turkish F. A Mac pastes a
  shorter dictation too (`TextInput.isDictation`, optional): macOS corrects typed text, so its
  capitals, apostrophes, quotes and dashes arrived changed. A PC types it. Never go back to
  typing long text: a burst of Unicode key events drops keys in Chromium and Electron apps (a
  98.7 s dictation lost letters mid-word; a 1,111-character burst kept only 32 in Chrome). Never log transcripts except `.private`.
  **Long recordings** (2026-12-12). `DictationRecording` starts a new clip at a quarter-second
  pause after three minutes of PCM or at four minutes of continuous sound. It uses the existing
  protocol and the original language for every clip. The five-minute host buffer stays bounded,
  including with older clients. Replies can arrive while recording or out of order. Only the
  combined text can be sent, and missing audio or a failed pass leaves it for review. A client
  receiving a result with both text and an error must treat that text as incomplete.
  A local check sent 11 minutes of synthetic speech in 20 ms packets through the client and
  host clip buffers, then transcribed each section with Apple Speech on the Mac and returned
  the four results in reverse. The PCM matched byte for byte. The merged text kept marker
  phrases at 0:02, 5:14 and 10:50 in order. Use the `interrupted` fixture below to see the
  review warning without a microphone. On a landscape iPhone, editing the transcript hides
  the remote toolbar and keeps the local actions above the keyboard. At the largest text
  size, test both Send and the Copy-only state when the computer reports a password field.
  **Startup**. The Mac route opens the mic on permission and sends `begin` with the first audio.
  The on-iPad preview prepares alongside and attaches when ready, fed from the 16 kHz uplink with
  the audio so far replayed (or, without Apple's model, this device's Parakeet previews instead). Never make the Mac route wait for `LiveTranscriber.make` again: its
  first call per launch can take many seconds on a device (the old 20 s "Getting ready…"). `make`
  shares one in-flight preparation per locale, and a cancelled attempt leaves its transcriber as a
  spare. Stage timings log as "dictation start (…)" and "speech transcriber …" (category
  `dictation`). **Clip end**: the mic stays open `captureTail` (400 ms) after stop while the panel
  already says Transcribing; `MicrophoneCapture.stop()` drains the `AudioResampler`s with
  end-of-stream (a 48→16 kHz converter holds ~30 ms); the host appends 0.5 s of silence before any
  engine (`HostTranscriber.paddedForTranscription`). **Route changes and AirPods handoff**
  (`MicrophoneCapture`, 2026-12-01): `AVAudioEngine` stops itself on
  `AVAudioEngineConfigurationChange` (for example when AirPods finish switching from 48 kHz to
  24 kHz HFP right after `setActive(true)`, or bounce back to an iPhone). `MicrophoneCapture`
  creates its engine after session activation, observes `AVAudioEngineConfigurationChange` (before
  `engine.start()`) and `AVAudioSession.routeChangeNotification`, flushes the old resamplers and
  rebuilds a fresh `AVAudioEngine` on the new input format. A 1.5 s startup tap watchdog catches
  silent CoreAudio stalls (0 buffers delivered): it restarts once, falls back to the built-in mic
  if Bluetooth HFP still delivers no audio (resetting `preferredInput` on stop), and otherwise
  surfaces `CaptureError.noAudio` instead of recording 0 bytes. The watchdog keeps checking buffer
  delivery after startup, including after Resume. A stalled tap or an interrupted Apple speech
  stream stops listening and keeps the available text for review. See `Tests/HostDictationTests` (stub `mw`; `VANTAGE_TEST_REAL_MW=1` runs real MacWhisper and Apple on
  `say` speech). Fixtures (`-VantageDictationFixture`) add `sent` (with Undo possible) and
  `sentReturn`.
  **Built-in Parakeet** (optional, off by default): Casement Host → Settings → Dictation toggles
  `ParakeetModel` (`VantageHost/Parakeet`, FluidAudio 0.16.x, Parakeet TDT v3 on Core ML). Turning it on downloads ~490 MB to
  `~/Library/Application Support/Vantage Host/Models/parakeet-tdt-0.6b-v3` (Remove deletes it and
  the ~40 MB Core ML cache); nothing touches the network while it's off, and loading uses
  `AsrModels.loadLocal`. The host advertises `parakeet` only while it's on and downloaded
  (`BuiltInSpeechEngines.shared`), warms it at launch/after download (first-ever load compiles
  for the ANE, ~18 s; later ~0.4 s), and a clip that arrives mid-warm-up waits ≤20 s, then falls
  back. **Which engine is the Mac's choice**: host Settings → Dictation → Engine
  (`dictation.engine`, `HostTranscriber.preferredEngineKey`; empty = Automatic = MacWhisper →
  Parakeet → Apple). `availableEngines()` lists that one first, and the client's only choice is
  "On the Mac" or "On this device" (`DictationEnginePreference`; an old saved `parakeet` decodes
  to the default `.mac`): `DictationRoute` takes the host's first engine whenever it has
  MacWhisper or Parakeet. The host tries the client's `DictationControl.engine`, then Settings'
  choice, then Automatic's order (`HostTranscriber.order(requested:preferred:)`); the result names
  the engine and the panel labels it. Settings rows put values and buttons on the trailing edge
  (the Parakeet model's state, size and Download/Cancel/Remove share one row). `ParakeetRuntime` sits behind
  `BuiltInSpeechEngine`, which the SPM host tests stub (the root package never builds FluidAudio).
  `--open-settings dictation` (DEBUG) opens the host's Settings in a window for screenshots.
  **The panel never shows a system error** (2026-11-29): every failure has a title and one plain
  sentence; the system's text goes to the log (`dictation` category). The speech model's download,
  preparation and start (`LiveTranscriber.readyingModel`) fail as `downloadFailed`: "Couldn't
  Download the Speech Model", "Connect to the internet and try again." plus ", or choose On the Mac
  in Settings → Dictation." only when the computer offers MacWhisper or Parakeet
  (`DictationController.computerTranscribes`; a PC or a synthetic host has none). Anything else that
  stops dictation starting is "Dictation Unavailable: Dictation couldn't start. Try again in a
  moment." (the microphone's own failures keep their plain `CaptureError` words). Before, an
  offline device showed "assistant.en_US asset unavailable after attempted download, final state:
  Not Installing". Microphone and Speech permissions, Parakeet's download and the computer's
  answers (`HostTranscriber` maps its engines' errors) were already plain; deleting the device's
  Parakeet model no longer appends the system's error. Checked on the iPhone simulator (no internet)
  against a synthetic host. Debug: `-VantageDictationFixture listening|paused|review|interrupted|macTranscribing|macReview|failed|download`
  shows the panel without the mic; `-VantageDictationSpeak "text"` sends TTS audio through the whole
  Mac path in the simulator against a real host (a synthetic host has had no dictation since the
  2026-11-07 session split, so there it reports "No Clip Engine"), or through
  this device's Parakeet when the route resolves there (`-vantage.dictationEngine iPad` with its
  model installed).
  **Pause and Resume** (`DictationController.pause()`/`resume()`, `Phase.paused`): Pause freezes
  the clock (`elapsedBeforePause`, `elapsed(at:)`), mutes the microphone after the same
  `captureTail` as Stop (`MicrophoneCapture.setMuted`: the engine runs, its audio goes nowhere)
  and closes it `pauseHold` (15 s) later (then Mac audio comes back and the mic indicator goes
  out). Everything else stays open: the transcript, the uplink stream, the on-device analyzer,
  and on the Mac route the Mac's open clip (no audio arrives, so its five-minute cap doesn't
  run). Resume inside the hold just unmutes; after it, it starts a new `MicrophoneCapture` into
  the same stream and analyzer (`openMicrophone()`; a stopped capture has flushed its converters
  and can't restart). `openMicrophone()` starts the capture off the main actor: activating the
  audio session blocks for a second or more when a Bluetooth headset switches to its microphone,
  and Unmute used to freeze the app for that long (2026-11-30, Drew's report). Checked in the
  iPad simulator with this device's Parakeet: Unmute after 2 s reuses the open mic, after 17 s
  reopens it on a background thread. Stop, Send and Send + Return
  work from Paused; a strip tap or ⌃⌥⌘D while paused resumes; a lost connection treats Paused
  like Listening. Opening the history pauses a live recording. Pause and Resume with a real
  microphone still need a device check (fixtures only so far).
  **Dictation History** (`Model/DictationHistory.swift`, `UI/DictationHistoryView.swift`): the
  last 30 texts sent or copied (`DictationHistory.shared`, added in the model's `deliver`,
  `resendDictation` and `dictationCopied`; a repeat moves to the top), in
  `Application Support/Vantage/dictation-history.json` with complete file protection on iOS,
  left out of backups, never synced, never logged. The panel's clock and the session menu's
  Dictation History… (under Files & Clipboard on a phone; Session menu on the Mac) open the
  sheet: Copy and Send per row (Send types it again and is dimmed while the computer can't take
  typing). Settings → Controls → Save Dictation History (`vantage.dictationHistory`, on by
  default) hides both entry points when off and deletes the file; Clear History… asks first. A
  process without the app's bundle id (the package tests) writes a scratch file instead.
  **Parakeet on this device** (`Vantage/Dictation/OnDeviceParakeet.swift`, iOS, iPadOS and macOS):
  the same Parakeet v3 as the host's, for dictation that stays on the device (a PC, a Mac with
  only Apple's engine, or "On this iPad"). `DictationRoute.resolve(…hasOnDeviceParakeet:)` returns
  `.onDeviceParakeet` in place of `.iPad` while `OnDeviceSpeechEngines.parakeet` is set, which
  `OnDeviceParakeet` does only when the model is installed and Use Parakeet is on. The route
  uses the same recording boundaries as the Mac engine. Its live preview keeps an independent
  rolling window across those boundaries. If a pass fails, the panel keeps available text for
  review and explains the interruption. **Live preview** (2026-11-29, `LiveClipPreview` in
  `Model/Dictation.swift`, `OnDeviceSpeechEngine.preview`): while you speak, Parakeet itself
  re-reads the audio so far and the words appear as it hears them, with no Speech Recognition
  permission. Passes are driven by arriving audio (no timer): one at a time, at most every
  0.8 s, once 0.6 s of new audio is there; a pass due while one runs is skipped, never queued.
  Past 12 s the words that ended more than 4 s before the window's end are settled (shown as
  heard, the rest stays secondary) and the next pass starts where they ended, so a pass never
  reads much over 12 s, inside FluidAudio's 15 s single-chunk limit (`ASRConstants.maxModelSamples`),
  and its time doesn't grow with the clip. `OnDeviceParakeetRuntime` lets one pass use
  `AsrManager` at a time (it suspends inside `transcribe`): a preview pass while the model is
  loading or busy returns nil at once, and the final pass waits for a preview pass to end.
  Stop cancels the preview before the final pass. FluidAudio 0.16.1's own streaming managers
  (`SlidingWindowAsrManager`, EOU, Nemotron) were not used: the sliding one loads a second copy
  of the models and the others need different model downloads. The Mac route uses the same
  Parakeet preview when Apple's isn't available here (Speech not authorized, or its model not
  installed: `attachPreview` falls back, replaying the audio already said), keeping only audio
  from the current window. `DictationClientTests` covers the windowing. Still needing a device:
  how often passes land on an older iPhone, and memory with both the preview and the Mac stream. Settings → Controls → "On This iPad" holds
  one row (size, Download / Cancel / Remove; Download asks first on cellular or a hotspot) and,
  once installed, Use Parakeet (`vantage.onDeviceParakeet`). Nothing touches the network until
  Download (`AsrModels.download`, Hugging Face, resumes from the bytes on disk); the model lives
  in `Application Support/Vantage/Models/parakeet-tdt-0.6b-v3`, left out of backups; Remove
  deletes it and Core ML's compiled cache. After a download it is loaded once (Core ML's
  compile), and from then on `OnDeviceParakeetRuntime` loads it when a dictation starts
  (`prepare()`), waits up to 45 s for a clip, and lets it go two minutes after it was last
  wanted or on a memory warning, so it holds no memory between dictations. The dictation
  controller only knows the `OnDeviceSpeechEngine` protocol: the root package never builds
  FluidAudio, and the visionOS app leaves it out (FluidAudio declares macOS and iOS only, and
  its bundled `NemoTextProcessing` binary has no visionOS slice), so the client's FluidAudio
  build file carries `platformFilters = (ios, macos, )` and everything Parakeet sits behind
  `#if canImport(FluidAudio)`. Keep that filter unless visionOS has been built and tried.
  **The package's default trait is off** (`traits = ( );` on its package reference in the
  project file, which Xcode 26.4 and later read): `NemoTextProcessing` is a text-normalization
  engine for FluidAudio's text-to-speech that speech recognition never calls, and it added
  8.4 MB to the iPhone app (Release binary 26.5 MB with it, 18.1 MB without) and as much to
  Casement Host. Never turn it back on for dictation. What's left of FluidAudio costs the
  client about 4.3 MB of code plus a 1 MB text-to-speech lexicon bundle it copies in, unused.
  A build folder made before the trait went off fails once on a missing
  `CNemoTextProcessing/module.modulemap`: delete that configuration's products and
  intermediates and build again. Checked in
  the iPhone simulator with the host's model files copied in (this Mac's network filter keeps a
  simulator app from Hugging Face, so the download there ended in the "didn't finish" row):
  synthesized speech came back from Parakeet, and Remove deleted the files. The download on a
  device, memory on an older iPhone, and the Mac client's copy are still unchecked.
- **Mac audio** (design in `docs/research/audio-dictation-files.md` §A/§D): host `AudioCapture`
  (its own SCK stream, not the video one, so resizes don't drop it; audio only, 2×2 video to a
  no-op `.screen` output, own process excluded) → `AudioRepacketizer` (fixed 480-frame/10 ms
  blocks; a timestamp jump starts a new timeline) → `AudioEncoder` (Opus via `AVAudioConverter`,
  `mFramesPerPacket` 480, 128 kbps, own serial queue) → `sendDetached`. Kinds: `audioRequest` (63,
  c→h), `audioConfig` (73, h→c; `unavailable` carries a user-facing reason), `audioPacket` (102,
  `seq u64 | captureNanos u64 | frameCount u16 | opus`). Gated both ways: the client sends
  `audioRequest` only when `HostCapabilities.audio == true`, the host answers only a client with
  `Hello.features.macAudio`, and audio is off until asked. Windows receives the audio request
  before the display request so loopback and mode switching can start together. A Mac receives
  display first for compatibility. Its host opens audio in a separate task so input keeps flowing
  and joins that task before releasing the source. `ClientSession.setMacAudio`
  (re-asks on every reconnect) → `MacAudioPlayer` (decode queue → `AudioJitterBuffer`, a lock-free
  SPSC ring pulled by an `AVAudioSourceNode`; target 40–80 ms, +10 ms per late underrun, −4 ms per
  10 s clean; a host pause (timeline jump) isn't counted; one-frame stretch/squeeze outside target
  ±15 ms; bursts > target+90 ms cut back with a crossfade (a skip); a backlog that size found
  before playback starts begins at the target instead (`startTrims`); fades on dry-out). `.playback` +
  `.mixWithOthers`, coordinated with Picture in Picture and dictation through
  `AudioSessionCoordinator` (`Vantage/Audio/AudioSessionCoordinator.swift`) on one serial queue:
  turning Mac audio off never deactivates the session while PiP is eligible or active, and
  releasing dictation restores `.playback` when playback or PiP still holds a claim (deactivating
  with `.notifyOthersOnDeactivation` only once every claim is false). `DictationController.onMicrophoneActive`
  pauses output before the mic takes `.playAndRecord` and resumes after it lets go.
  `AudioOutputSetup` runs session claim acquisition and engine startup on its own queue; never move
  that back onto the main actor: every packet reaches the player through it, so the 100–200 ms start
  queued the Mac's first audio into a burst that landed just after playback began and was cut back
  with an audible skip. A stop during a start, and the mic taking over, wait for that queue, so the
  session never changes under the mic. A Windows host (1.3+) sends the same kinds; the client names the toggle after the
  host ("PC Audio") and gates it on `HostCapabilities.audio` only. Per Mac or PC: `SavedDevice.playsAudio`,
  on until the person chooses (`playMacAudio` counts once `playMacAudioChosen` is set, by
  `DeviceStore.setPlayMacAudio` or Edit Computer; a window session's App Audio starts off); strip item `macAudio` + session-menu toggle; a failure shows
  `MacAudioNotice` and the toggle retries. `ControlStripLayout.upgradeSavedLayouts` moves layouts
  saved as an older standard (the editor saves the full list even on Reset) to the new one once;
  add to `standardHistory` whenever the standard gains a control. Stats log every 10 s (`audio`
  category, both sides). Debug: `-VantageMacAudio 1|0` overrides the saved choice and adds an
  invisible `session.macAudioStats` element (`latency` is the smoothed depth the buffer steers
  by) for `SessionUITests.testMacAudioToggleStreamsTheMacsSound`;
  the synthetic host streams a −18 dBFS two-note chime (`SyntheticAudioSource`). Some simulators
  can't reach CoreAudio ("there is no system object", engine start −10851); DEBUG simulator builds
  then play into `NullAudioOutput` so the rest of the path still runs. Out of scope on purpose:
  muting the Mac (needs a Core Audio process tap and its own TCC prompt) and UDP. `UIBackgroundModes`
  `audio` is enabled on iOS/iPadOS for Casement Picture in Picture (see [client.md](client.md)).
  Still needs hardware: real SCK audio, AirPods, drift over hours.
- **Live Mic passthrough** (`CasementMic/`, `VantageHost/Audio/{VirtualMicManager,VirtualMicOutput}.swift`,
  `Vantage/Dictation/LiveMicController.swift`): streams low-latency 48 kHz mono PCM16LE (~20 ms /
  960-frame chunks, 1,920 bytes) from a desktop session's foreground device straight into the Mac's
  `Casement Microphone` CoreAudio HAL loopback driver (`me.drewlevinson.casement.mic.driver`, hidden
  feed UID `me.drewlevinson.casement.mic.feed`, public input UID `me.drewlevinson.casement.mic.input`).
  Wire kinds stay on `VantageProtocol.version = 2`: `liveMicControl` (89, JSON), `liveMicStatus`
  (90, JSON), and `liveMicAudio` (127, binary fast-path, max 16,384-byte payload), capability-gated on
  both `ClientFeatures.liveMic` and `HostCapabilities.liveMic` for desktop `.screen` sessions
  (omitted for legacy peers, probes, guest, files-only, input-only, and window sessions). On a Windows
  PC advertising `HostCapabilities.liveMic`, Casement Host routes incoming audio to a virtual audio
  cable (such as VB-Cable or Steam Streaming Microphone) selected in Casement Host Settings. `VirtualMicManager` inspects `/Library/Audio/Plug-Ins/HAL/CasementMic.driver` against
  the embedded bundle in `Casement Host.app/Contents/Resources/CasementMic.driver`, refuses symlinks
  and mismatched bundle IDs, installs via a root-owned `mktemp -d` staging directory with symlink
  rejection, `codesign --verify --deep --strict` against bundle ID
  `me.drewlevinson.casement.mic.driver` and the host's pinned Team ID (`7BVMD7TA97`), `root:wheel`
  ownership, and `u=rwX,go=rX` permissions (stripping group/world write bits), never changes
  system default audio devices itself, and restarts `coreaudiod` only after explicit confirmation in Host Settings
  → Dictation. **HAL loopback trust boundary**: CoreAudio does not enforce per-app ACLs on
  `AudioServerPlugIn` devices, so hiding the feed UID keeps it out of UI pickers rather than acting
  as authentication against local processes running as the same user; `CasementMicDriver.c` enforces
  single-writer isolation per client in `ProcessOutput` via `activeFeedClientID` (plus Hog Mode in
  the host), while `StartIO`/`StopIO` handle device-level transitions without rejecting by client ID.
  `VirtualMicManager.inspect()` checks that both the hidden feed UID and public input UID are
  exposed by `coreaudiod` before reporting `.ready`. `VirtualMicOutput`
  enforces a single writer lease per host (`.busy` for a second session, pushing refreshed
  `.liveMicStatus` to subscribed desktop sessions when the lease is released),
  with a strict SPSC lock-free ring buffer (`LiveMicRingBuffer`: refreshing `lastWriteNanos` only
  when frames actually fit, and discarding stale frames from the consumer side so a ring that filled
  while Core Audio stalled takes new audio again) and immediate silence on underrun, stop, timeout (> 500 ms), screen lock, disconnect, or
  teardown. Non-RT counters (`packetsReceived`, `framesWritten`, `droppedFrames`, `peakLevel`,
  `ioCallbacks`, `underruns`) log once on the first received packet and as a summary on stop with
  zero RT logging. On the client, `LiveMicController` waits for `.liveMicStatus(.active, streamID:)`
  matching its active `streamID` with a 5 s start timeout, stops immediately if the host reports
  `.ready` for the in-flight `streamID` while starting, uses a 6-packet drop-oldest uplink queue
  drained by a single serial completion-driven pump (`ClientSession.sendLiveMicAudio` awaiting
  `.contentProcessed`, failing cleanly after 5 consecutive send failures), tracks session and input
  sample rates separately, re-asserts `.liveMic` audio session activation after interruptions, runs
  a 2 s startup tap watchdog (restarting once before failing if no buffers arrive), enables iOS
  voice processing (`setVoiceProcessingEnabled(true)`) in duplex `.playAndRecord` + `.voiceChat`
  mode via `AudioSessionCoordinator`, logs aggregate chunk/drop counts (first chunk and stop),
  allows retrying from the Session Panel after temporary failures (`.busy`, `.unavailable`,
  `.driverMissing`), is strictly mutually exclusive with active `DictationController` recording
  (without clearing unsent `.review` text), and stops immediately on backgrounding, PiP entry, App
  Lock, or disconnect.
  **Listening** (2026-12-21): `VirtualMicMonitor` (host, one serial queue) watches
  `kAudioDevicePropertyDeviceIsRunningSomewhere` on the public input while a device that can use Live
  Mic is connected, and `LiveMicStatus.hostListening` says so in the first status and on each change
  (nil means "doesn't say" for older hosts, unmatched cables and individual stream replies).
  [Windows](windows-host.md) reports the same flag for recognized VB-CABLE and Steam Streaming
  Microphone pairs using capture session state, leaving the default input alone. On Mac the feed device has its own
  running count, so Casement's writing never reads as listening (checked with a probe against the
  installed driver). A stop counts after 0.5 s, for apps that reopen their input. The client starts
  Live Mic on true and stops it on false only if it started it; Stop, or a refusal other than busy,
  holds until the next false (`suppressedForCurrentListeningBurst`, kept through a reconnect); a
  denied microphone never starts or shows a notice. On Mac unlock the host sends the current Live Mic
  status again, even when the same app kept listening. Automatic restarts in the same session keep
  the person's mute choice. An explicit Start begins unmuted. **Switch Default Input While Connected** (Mac host
  setup once the driver is ready, or Settings → Dictation, `liveMic.autoSwitchDefaultInput`, off): `DefaultInputSwitch` saves the current
  input's UID (`liveMic.previousDefaultInputUID`), switches once per connection, and restores it when
  the last such session ends, the switch goes off, the driver is uninstalled, the host quits, or at
  the next launch after a crash; an input the person picked meanwhile is left alone, and if the saved
  one is gone the built-in microphone is used. With it on, anything that keeps the default input
  open keeps Live Mic on. Changing the toggle refreshes routing in the current session. Reopen
  dictation or recording so the app picks up the new default. Apps with a fixed input must choose
  Casement Microphone directly. The device meter and host packet peak can both move while no app
  listens. Check for the public input's “in use” event separately from the hidden feed starting.
  The [driver loopback](../../CasementMic/README.md) exercises readers that select the input directly.
  It does not check which device a dictation app opens.
