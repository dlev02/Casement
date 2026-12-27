# The iPad, iPhone and Vision Pro client

Part of the project guide; [`CLAUDE.md`](../../CLAUDE.md) has the naming, layout and repo rules this assumes.

**Open a Window…** in a Mac's actions or **Open a Window** in Info uses `RemoteWindowPicker`.
Search filters the authenticated list of icons and titles locally. Refresh invalidates the old
handles. iPhone and iPad present one selection in the normal session surface. Vision Pro opens a
separate window. The window session removes desktop-only controls, the Apps rail and saved-password
actions. **Resize to Fit** asks a resizable source to fit the device. **App Audio** starts off.
A Stage Manager pause offers **Bring Forward**. A disconnected session asks for a new selection
before showing a picture. A browser link opens directly in a browser and needs no paired device.

- **App lock** (Face ID, Settings → Privacy & Security): on iOS the view tree stays alive while
  locked and a window above every sheet and cover hides it (`LockCurtain` in `UI/AppPresence.swift`).
  Never go back to swapping the root view for the lock screen: that dismissed open sheets
  and threw away half-typed input whenever the user switched apps (e.g. copying a Tailscale
  secret from Safari on iPhone). The same goes for the session's full-screen cover: the screen
  session stays connected under the curtain, as on the Mac, and is there when Face ID clears; never
  swap it for `LockOverlay`, which ended the session. visionOS still swaps views. One lock for the
  app (`AppLock.shared`, every platform). **Who hears the app leave** (iPhone and iPad, 2026-11-29):
  `AppPresence`, from UIKit's scene notifications, never a view's `scenePhase`. The session is a
  UIKit full-screen presentation (Session cover, below), which takes the list out of the window, and
  SwiftUI then holds back the list's `onChange` actions and stops applying its state changes until
  the list is back. The list's scene-phase handler used to lock the app, so while a session was up
  it came back unlocked, the app switcher and a connected display showed the computer, a session
  opened at launch was never held (its phase, passed down from the list, stayed `inactive`), files
  stopped when the app left (no background time asked for), and Face ID could leave the app stuck on
  the away glyph. Nothing that must happen when the app leaves or returns may hang off a view's
  `onChange`. `AppPresence` owns App Lock's clock (`appDidEnterBackground` once every window scene is
  in the background, `appWillReturn` on the way back before the curtain lifts, `authenticate` once
  active and at launch), `TransferBackgroundActivity`, a curtain window per window scene,
  `ExternalDisplay.isCovered`, the requests that wait for Face ID (`openRequested`: widget, Siri,
  link, Connect When Casement Opens) and showing a pairing link over whatever is in front (Pairing links in [connection.md](connection.md)). The session's
  own `scenePhase` comes from its window scene (`CoverScenePhase` in `SessionCover.swift`). **How soon
  it locks**: `AppLockDelay` (Settings → Privacy & Security → Lock; iOS and visionOS;
  `vantage.appLockDelay`, default 15 minutes), timed from leaving the app on a `ContinuousClock` so
  sleep counts and changing the clock doesn't; locking the device locks it if the app is still
  running to hear so (`watchProtectedData`; a suspended app isn't, so don't promise it in the UI).
  While a scene is away inside the delay its curtain shows only `LockGlyph`, so the app switcher
  never shows a computer's screen. On iPhone that starts as soon as the app is inactive (the switcher
  opened from inside Casement shows a live card, not a snapshot), except while Casement itself is
  asking for Face ID or a permission (`OwnSystemPrompt`: Type Password, an agent's Always Allow, the
  microphone); on iPad only once the scene is in the background, since a window can stand inactive
  beside another app's. A connected display shows the glyph from the same moment (a display scene in
  the background keeps whatever it last drew). The lock screen is the glyph and an Unlock button
  naming the biometry; the words are VoiceOver's only. `-VantageLockPreview 1` holds the lock screen
  without asking, for screenshots; `-VantageLockPreview session` starts unlocked and then never asks,
  so a test can leave and see the lock come back. Kept test:
  `SessionUITests.testAppLockCoversTheSessionOnReturn` (fails on the code before `AppPresence`).
  Checked on the iPhone 18 Pro simulator, Face ID enrolled and matched with `notifyutil`
  ([testing.md](testing.md)): a session from the list; one opened at launch with 300 MB sending (it
  kept sending for the ~26 s iOS allowed, paused, resumed on return); the switcher opened from a
  session; Trackpad & Keyboard; the pretend display (glyph while away, the picture after Face ID); a
  widget link to another computer while a session was open and locked (that session closes and the
  other opens after Face ID). Needs a device check: real Face ID timing, iPad windows side by side, a
  real display or AirPlay.
- **Clipboard** (iPhone, iPad, Vision Pro; `ClipboardSync` in `Model/ClipboardSync.swift`;
  the wire and host rules are Clipboard in [mac-client.md](mac-client.md)): the computer's copies
  arrive by themselves (`apply`, written `localOnly`). The host sends its clipboard as every session
  starts, after every reconnect, so a payload whose SHA-256 fingerprint matches the last one it sent
  or the last one sent to it (`LastSharedCopy`, both kept across launches; never the content) isn't
  written again. It takes both: a copy sent into a dying connection never arrives, and the computer
  then says the one before it. Until 2026-11-29 that resend overwrote whatever the person had just
  copied on the phone, and Send Clipboard then sent the computer's old text back (checked in the
  simulator against the PC synthetic host's `--clipboard-text` and a cold relaunch).
  **Which clipboard?** (2026-12-12). The strip's Clipboard button and the session's
  Files & Clipboard list use the same `ClipboardCommand` choices. Paste from PC or Mac sends
  only that computer's Paste shortcut. Paste from This iPhone or This iPad reads the local
  copy and sends it before the shortcut. Send Clipboard to PC or Mac transfers it without
  touching the field. The saved strip identifier stays `sendClipboard`. The iOS strip uses
  a popover so presenting these choices does not reopen the software keyboard. A session
  switch, restriction or focus change invalidates a pending paste. An empty or failed read
  never posts a Paste shortcut.
  **Offer to Send What I Copy** (2026-11-29;
  iPhone and iPad; `ClipboardOffer` in `ClipboardSync.swift`, `ClipboardOfferPill` in `SessionNotices.swift`;
  Settings → Connection → Clipboard, `vantage.offerClipboard`, on by default): leaving the app notes
  `UIPasteboard.changeCount`; coming back, within 15 s of the session being live, a count Casement didn't
  write or read itself and hasn't offered is offered once, by the strip (stacked like the dictation panel;
  not while the panel or dictation is up): "Send Link/Text/Picture to Mac" from `hasImages`/`hasURLs`/
  `hasStrings` (no prompt, content unread), and Paste, which sends then taps ⌘V (Ctrl V on a PC) through
  `tapChord`, so the host writes the clipboard before the key. It clears after 6 s (15 with VoiceOver), on
  any click, key or typing, and on leaving. **Allow Paste**: iOS 27's switch is Settings → Apps → Casement →
  Paste from Other Apps (Ask / Deny / Allow; checked in the simulator). A read that waited over 350 ms was
  the prompt: the first time, a one-time `PastePermissionNote` with a Settings button
  (`vantage.clipboard.pasteNoteShown`); a declined read shows the note saying so (in place of the plain
  `notAllowed` notice). Settings → Connection → Paste from Other Apps opens Casement's page
  (`openSettingsURLString`). The automatic offer stays a glass pill. Checked in
  the iPhone simulator against the PC synthetic host's input log: offered after `simctl pbcopy` while away,
  declined while set to Ask (nothing sent, no Ctrl V), then with Allow the text (35 B) and Ctrl V arrived.
  Needs a device check: a real copy from Safari (Link) and Photos (Picture), the prompt's timing. Send Clipboard
  (`payloadForSending`) asks the pasteboard which kinds it holds (`hasStrings`, `hasImages`,
  `hasURLs`, which never prompt), reads only those, skips converting a picture over 40 MP, fits the
  message, and says why when it sends nothing or less (`ClipboardProblem` in `clipboardNotice`:
  empty; Paste from Other Apps declined, iOS's paste prompt; only a file; too large; the picture
  left out). Declined (`notAllowed`) only when the empty read waited past `promptedReadTime` (350
  ms), i.e. on a prompt a person answered; an empty read that came straight back (`unreadable`: Deny,
  or a failed read) offers a system `PasteButton` beside Settings. A deliberate tap supplies
  one item to the pending command without a second pasteboard read or a permission change.
  The retry expires with the notice and is cancelled on input, leaving the app or changing
  targets. With Ask on the iPad simulator the PC's test log showed just Ctrl V for Paste
  from PC, clipboard then Ctrl V for a device paste, and only clipboard for Send. On the iPhone
  27.2 simulator a read after `simctl pbcopy` came back empty in 8 ms with no prompt, from the panel
  and from the offer, even with no XCTest runner attached and Paste from Other Apps on Ask; needs a
  device check that a real iPhone shows "Allow Paste" for both. Checked on an iPad simulator with the PC synthetic host's input log: sent once the
  paste permission was granted, "not allowed" before, "empty" with nothing copied. There is no
  paste-through on iOS: ⌘V from a hardware keyboard pastes the computer's own clipboard. Binding ⌘V
  to UIKit's Paste (whose read never prompts) was tried and dropped: the view takes keys in
  `pressesBegan`, so a plain `paste(_:)` never ran, and a `UIKeyCommand` for it lost one of two ⌘V
  presses in a hardware-key UI test; it needs a real iPad and keyboard to get right.
  **Send Text and Links Automatically** (2026-12-27; iPhone and iPad; Settings → Connection, below
  Clipboard, `vantage.autoSendClipboard`, off by default): the copy the offer would name is sent
  instead (`passOn` in `ScreenSessionModel`), by `sendClipboard(automatically:)`, so the notes and
  notices are Send Clipboard's. On a held connection it goes with the first frame after the return
  (`ClientSession.awaitingResumedFrame`): that connection may have died meanwhile, and what goes
  into it is lost. Otherwise it goes 1 s after the computer can take it
  (`clipboardUnavailableReason`: connected again, the Mac unlocked), within the offer's 15 s: the
  computer's own clipboard comes as a session starts, and before that is known a Mac's copy could go
  back over itself with fewer formats (`sendCopySoon`). If that clipboard is new it replaces the
  device's copy, as without the switch. Still only offered: a picture, which can be large and comes
  back re-encoded from Universal Clipboard, so it can't be told from the Mac's own; a copy with an
  nspasteboard.org concealed or transient marker (`ClipboardSync.isMarkedPrivate`, asked without
  reading it); and anything in a single window, which a clipboard sent there would bring to the
  front of the Mac. **Passwords go too** unless they carry that marker, and nothing else tells them
  apart: Bitwarden, KeePassium and Strongbox don't set it on iPhone and iPad (read in their source,
  2026-12-27). Help says so, and so does the footer, which is why the switch has a group of its own:
  in the Clipboard group the warning was two rows below it. A copy from another of the person's
  devices that Universal Clipboard brought here is sent as well. Text equal to the computer's last
  copy stays here (`LastSharedCopy.isComputers`), because Universal Clipboard brings a Mac's copies
  to the device as if another app had made them. Telling them apart takes a read, so each change of
  the clipboard while away costs one: with Paste from Other Apps on Ask, iOS asks then, and on an
  iPad iPadOS's notice about the read holds a hardware keyboard for about 2.4 s, so keys pressed
  meanwhile don't reach the computer. A copy made beside Casement, without leaving it, isn't
  noticed, as with the offer. It's for a PC, another Apple Account and a computer far away: where
  Universal Clipboard works, a copy sent here replaces the one it brought. Tests:
  `LastSharedCopyTests`; the switch, its footer and Help were looked at in 27.3 simulators. Needs a
  device check: Ask and Allow, a new connection, and Universal Clipboard from the Mac.
- **Select Text** (2026-11-30; iPhone, iPad, Vision Pro; `ScreenSessionModel.beginSelectText`/`endSelectText`,
  `SelectTextScreen`/`SelectTextView` in `UI/SelectTextView.swift`): freezes the computer's picture and lays
  Apple's Live Text over it, so text the computer won't let you select (a serial number in About This Mac, a
  label, a dialog, a video) can be selected and copied on the device. Ways in: Files & Clipboard in the session
  panel (after `closeThen`, so the upright iPhone's sheet has gone), visionOS's full session menu,
  `StripItem.selectText` (`text.viewfinder`, group `.actions`, in the editor's catalog, not on any standard
  strip) and ⌃⌥⌘S from a hardware keyboard (S is free among the Mac client's ⌃⌥⌘ chords;
  `RemoteInteractionView.isSelectTextChord` matches it by key code and never sends S or its release). Ways out:
  Done, which takes the strip's corner (the strip, App Keys, the Apps rail and the panel step aside; on visionOS
  the ornament hides and Done sits at the bottom), Escape, ⌃⌥⌘S again, or the item. It also closes when the
  picture stops being live (`canSelectText`: a lost connection, the display asleep, the picture moving to a
  connected display), on a switch to another display (`activeConfig.display.id`), and when the app leaves
  (`noteLeaving`). **The picture**: `VideoStreamController.captureDisplayedImage(longSide:)` takes the full-RGB
  still when one is showing (sharper small coloured text), else the renderer's displayed buffer, capped at
  3840 px on its long side (a 6K picture with its UIKit backing was about 160 MB) and converted off the main
  thread and the decode queue; held only while open (`selectTextImage`). It fills the session over black, the
  image view at the live picture's unpanned place (`PointerMapping.videoRect` with the layout's `PictureLayout.area`,
  or the half above the fold), sized to the image's exact aspect so VisionKit's `contentsRect` stays aligned;
  a `UIScrollView` pinches it to 6×. One `ImageAnalyzer` for the app, `[.text, .machineReadableCode]`,
  `.automaticTextOnly`, `isSupplementaryInterfaceHidden`; a spinner of our own while it reads (VisionKit shows
  none) and "No text found" when nothing was. VoiceOver stays inside it (`.isModal`, `accessibilityViewIsModal`;
  the escape gesture closes it). **Nothing reaches the computer**: on the way in the model sends
  `releaseAllInput` (the host lets go of keys, buttons, the Pencil and Mac Touchscreen fingers), clears sticky
  modifiers, stops dictation for review, lowers the keyboard (`keyboardRequest`; it comes back on Done) and then
  drops every message `InputController` sends until it closes (the gate in `wire()`: keys, pointer, scroll,
  Pencil, touches, text, app keys, shortcuts, GCMouse side buttons); `RemoteInteractionView.isFrozen` takes no
  touches and gives up first responder, and `SelectTextView` takes the keyboard (only while a hardware keyboard
  is connected, and again whenever one connects, like the picture) for Escape and ⌃⌥⌘S. A rotation re-lays out
  the frozen picture (zoom back to 1×, the selection kept) and the computer's refit waits until it closes
  (`viewportHeldForSelectText`). **Copy** goes to this device's clipboard (the system's own Copy); on the way
  back a copy made inside it is offered to the computer by the existing pill (`ClipboardOffer.takeCopyMadeHere`,
  "Send Text to Mac" / Paste, under Offer to Send What I Copy; it counts as offered, so returning from another
  app doesn't offer it again), or sent, with Send Text and Links Automatically on. VisionKit runs on the device;
  nothing is stored or sent, no new destination. Not
  on the native Mac client (`StripItem.unavailableHere`): a Mac has its own tools for text in a window. Hidden
  where Live Text isn't supported (`ImageAnalyzer.isSupported`), in Trackpad & Keyboard and while the picture is
  on a connected display. Checked on the iPad Pro 13" and iPhone 18 Pro Max simulators against a synthetic host
  streaming a made-up About This Mac (`--synthetic-image`, `--touch-test`): opened from the panel, the strip item
  and ⌃⌥⌘S; the serial selected and copied (`simctl pbpaste` read it), pinch-zoomed small print selected and
  copied; taps, drags, keys and Return while frozen left the host's key and touch log empty, and both came
  through again after Done, Escape or ⌃⌥⌘S; rotation both ways kept it open and aligned; the offer pill showed
  after Done. Live Text needs `mediaanalysisd`: on a slim simulator keep simslim's `photos` category
  (testing.md). Needs a device check: the feel of selection beside pinch (a pinch that began on an active
  selection's handles moved the selection in the simulator), data detectors' taps, a real Magic Keyboard,
  VoiceOver, Vision Pro (built, not run), a 5K/6K Mac's picture and its memory.
- **Leaving for a moment** (2026-11-29; iPhone and iPad only: `ScreenSessionModel.leave`,
  `ClientSession.holdForBackground`/`resumeFromHold`, `UI/BackgroundTime.swift`): going to the
  background no longer drops the session at once. With Settings → Connection → Stay Connected After
  Leaving on (a switch; `vantage.backgroundGrace` keeps seconds, 0 = Off, default 30, and iOS allows about 25)
  the connection stays `connected` under a UIKit background task: held keys and buttons are let go
  (`hostCommand(releaseAllInput)`), sticky modifiers clear, dictation stops for review and the
  player stops (`macAudio.connectionLost`), exactly as before; a host with `HostCapabilities.streamPause`
  is sent `streamPause(true)` and sends no video or sound; an older host or a PC keeps sending and the
  session drops frames and audio packets (its sound is turned off with `audioRequest(false)`); the
  250 ms loop sends only a ping a second. Viewport and frame-rate changes made meanwhile (the app
  switcher's snapshots rotate the scene; Low Power Mode) are held and sent on return. Back in time:
  `streamPause(false)` (or `requestKeyframe` and sound back on), no handshake, no overlay, the last
  frame shows until the keyframe lands, and `resumedPictureLimit` (4 s) reconnects if no frame
  comes (unless the host says its display is asleep or its picture is missing). The hold ends, as
  `suspend()` always did (socket cancelled at once with `MessageChannel.cancelNow`, since the app
  may be frozen before an awaited close), at the setting's time, 5 s before the system's
  `backgroundTimeRemaining` (polled once a second: it reads as practically infinite when the scene
  first reaches the background, and `Duration.seconds` of that crashed), or on the task's expiry.
  Measured in the iOS 27.2 simulator: iOS froze the app 26 s after it left, before a 30 s timer or
  the expiry handler ran, so in practice the hold lasts about 25 s. A drop or the host ending the
  session while away goes to `suspended`/`failed` with no retries in the background. Unchanged
  around it: App Lock's curtain covers the picture on return until Face ID clears (the session is
  connected underneath); the Mac's Curtain stays up through the hold and its 60 s grace starts only
  when the hold ends; a PC keeps its fitted mode (`DisplayHolds`) through both; files keep their own
  background task (`TransferBackgroundActivity`). The native Mac app and visionOS still suspend
  straight away (they aren't suspended in the background); the iPad app on a Mac holds like an
  iPad. Checked on the iPhone simulator against a Mac synthetic host (paused, resumed with a
  keyframe, no second handshake; after 40 s away it reconnected) and the Windows synthetic host
  (frames dropped, keyframe on return). Needs a device check: a real iPhone on cellular, App Lock
  set to Immediately, Low Power Mode.
- **Picture in Picture** (2026-12-20; iPhone and iPad only: `PictureInPictureController` in
  `Vantage/Video/PictureInPictureController.swift`, `AudioSessionCoordinator` in
  `Vantage/Audio/AudioSessionCoordinator.swift`, `UIBackgroundModes` `audio` in `Vantage/Info.plist`):
  desktop sessions with a live picture (never Trackpad & Keyboard, window sessions, or while the
  picture is on a connected display) can stay live in a floating Picture in Picture window, either
  automatically when leaving Casement (Settings → Connection → Picture in Picture,
  `vantage.pictureInPicture`, on by default) or from **Picture in Picture** in the session panel.
  `AVPictureInPictureController` wraps `VideoStreamController.displayLayer` with
  `requiresLinearPlayback = true`, ignores `didTransitionToRenderSize` (never resizes the Mac's
  virtual display), requests a keyframe on start/restore/resume so an idle desktop is never blank,
  and never dismisses `SessionCover` (restore calls its completion handler once against the live
  inline surface). Coming back to Casement from the background — or letting go of a swipe-up that
  began automatic PiP — ends PiP (`ScreenSessionModel.resume` → `PictureInPictureController.returnedToApp`):
  AVKit ends it only from the floating window's own buttons, and while it lasts the session behind
  it shows an empty picture. Manual PiP started from the session panel stays floating across
  incidental activations (like Control Center) until the person leaves Casement and comes back.
  Because iOS can ignore a stop while the app is still opening, returning from the background
  checks once more after 1 s (longer than AVKit's ~0.55 s close animation), and `handleDidStop`
  requests a keyframe once the layer is back inline. `AudioSessionCoordinator` serializes `AVAudioSession` claims independently across
  Mac audio playback, PiP, and the microphone so turning Mac audio off never deactivates PiP and
  dictation restores `.playback` when it finishes. Leaving the foreground still runs input and
  security cleanup immediately (releasing held keys/buttons, stopping dictation for review, exiting
  Select Text, clearing sticky modifiers). While PiP is starting or active, `ScreenSessionModel`
  keeps the stream live instead of calling `holdForBackground()` or suspending after 30 s; when
  `.background` arrives before AVKit's `willStartPictureInPicture`, automatic PiP gets a 500 ms
  grace window before falling back once to ordinary `holdForBackground()` / `suspend()` (which also
  runs if PiP fails or closes in the background). App Lock stops PiP immediately when locked, on
  `protectedDataWillBecomeUnavailableNotification`, or once a delayed App Lock timeout elapses in
  the background. Needs a device check: real iPhone/iPad PiP controls, background audio mixing,
  and App Lock timeout timing.
- **The iPad app on a Mac** ("Designed for iPad", e.g. a TestFlight install; `MacHostedIPadApp`,
  `ProcessInfo.isiOSAppOnMac`): not the native Mac app, but people do run it. Its scene goes to
  the background whenever the window leaves the screen (another Space, a full-screen app), so
  `AppLock` counts that as leaving under the same delay (with Immediately it asks on every swipe
  back), without the away cover. The device list drops its large title and bar
  background there (`MacHostedListBar`; the window's title bar already says Casement), and
  Casement › Settings… (⌘,) opens Casement's Settings in the same sheet as the list's gear
  (`MacHostedSettingsCommand`, `SettingsSheet`) instead of macOS's generic settings window for
  iOS apps.
  The list's Grid/List is its own toolbar button beside Sort, and Settings → Appearance →
  Computer List.
- **First launch and Set Up a Computer** (`FirstRun` and `SetupMemory`/`SetupProgress` in
  `Model/FirstRun.swift`; `OpeningGreeting`/`CasementMark` in `UI/FirstRunGreeting.swift`;
  `FirstRunFlow`, `WelcomeCard`, `FirstRunPresentation` in `UI/FirstRunFlow.swift`; `SetupGuide` in
  `UI/SetupGuide.swift`; 2026-11-29). A launch with no computers saved and the welcome never seen
  opens, in one full-screen cover on iPhone (a centred card over a lavender wash on iPad; a sheet on
  the Mac and visionOS): **the greeting** (the mark drawn in SwiftUI from the icon's geometry,
  frame in, pane swinging open on its hinge with light behind it, the name rising; about two
  seconds, a tap skips it, still and brief under Reduce Motion), which resolves into **the welcome**
  (the mark moves into the card through `matchedGeometryEffect`; name, one line, four points, one
  Continue), then **the steps**: Install Casement Host (link, Send Link, Handoff; Continue moves on
  and the step waits with a spinner until the computer answers), Tailscale (Open or Get by
  `TailscaleReachability.isAppInstalled`, which needs `tailscale` in `LSApplicationQueriesSchemes`;
  the optional key row pushes `TailscaleAccountScreen`), Add the Computer (Add from Tailscale /
  Add Manually; the first computer saved after setup opened becomes its computer), Pair and
  Connect (where the code is, through `HostNoun.pairingInstruction` and the computer's name; Connect
  closes the flow and opens the session, whose `PairingPrompt` asks for the code). Every state is
  live: Tailscale from reachability (re-read when the app comes back), the host and pairing from an
  availability probe of that computer every 3 s until it answers, then every 10 s, only while setup
  is on screen; a step finishing plays `Haptic.stepDone` (iPhone). Leaving is expected:
  `vantage.firstRun.inSetup` brings a relaunch straight back to the steps, and `SetupMemory`
  (`vantage.setup.memory`: moved past the host step, the computer's id) keeps the place; Connect
  forgets it so the next setup starts fresh. Later closes it. Never shown when computers exist at
  launch (an update, or iCloud's list; `vantage.firstRun.welcomed` is then set), and the greeting or
  welcome steps aside if iCloud's list lands while they're up; a widget, Siri, link, file or
  `-VantageAutoConnect` launch skips the greeting. No research-backed reason for a "your computers
  are here" moment turned up, so a synced device just opens on its list. Reopened by Settings ›
  Help › Set Up a Computer (iOS, visionOS; closes Settings first, one sheet at a time), Help › Set
  Up a Computer… on the Mac, and the empty list, all as a sheet. Debug: `-VantageOpenScreen
  greeting|welcome|setup` opens that screen whatever was seen (writes nothing but the flow's own
  progress; both act once per launch, so a session closing doesn't bring them back), `-VantageFirstLaunch 1` forgets the welcome and setup were seen and starts at the
  greeting, `-VantageTailscaleOff 1` reports Tailscale off until the app has been left once (for
  walks of the Tailscale step). Walked end to end on the iPhone simulator against a synthetic host
  (greeting, welcome, each step turning into a check, leaving mid-flow and returning, pairing, the
  first session, relaunch with none of it, Settings › Help › Set Up a Computer) and checked on a
  13-inch iPad simulator, light and dark, and at the largest accessibility text size. Needs a
  device check: the haptic's feel, Handoff of the download link, Open/Get Tailscale with the real
  app, and the Mac and visionOS sheets (built, not run).
- **What's New** (`Model/WhatsNew.swift`, `UI/WhatsNewView.swift`, 2026-12-21): the newest release in a
  sheet (`WhatsNewSheetView`) once after an update, and every release since 1.4 in Settings › What's New
  (`UpdateLogView`; Help › What's New on the Mac, see [mac-client.md](mac-client.md)). The words and the
  rule for adding a release are in [releases.md](releases.md), What's New. `WhatsNewStore` compares the
  newest release's `id` with `vantage.whatsNew.lastSeenReleaseID`, which stays on this device (never
  iCloud). An install from before the key existed counts as existing if it has a computer or any
  `vantage.` setting a launch doesn't write by itself; `captureLaunchBaseline()` reads those first thing
  in `VantageApp.init`, so **a new key written at every launch belongs in
  `WhatsNewPolicy.launchWrittenKeys`**, or a fresh install looks like an old one. `FirstRun.finish`
  records a fresh install as up to date. The sheet hangs on the device list (`whatsNewPresentation`),
  waits 0.9 s, and never opens over a session, App Lock, the first launch or another sheet; a widget,
  shared file or session asked for meanwhile takes its place. A new device whose list arrives from
  iCloud before any welcome sees it once. Debug: `-VantageWhatsNew` opens it whatever was seen.
  Checked on an 11-inch iPad simulator (updating an older install, light, dark, largest text, search)
  and a clean iPhone 18 Pro one (welcome, quitting mid-setup, no sheet after). Needs a look on Vision
  Pro and in a signed Mac build (built, not run), and with VoiceOver.
- **Report a Problem** (a page of its own on Settings' front page, Help › Report a Problem… on the Mac,
  and a failed or ended session's card, whose button has the ellipsis because it opens a sheet; About
  no longer repeats it): see [diagnostics.md](diagnostics.md). Settings → Privacy & Security → Logs
  shows the log's size and Clear Logs (`LogsPrivacySection`).
- **Device list and Settings**: the list's gear opens Settings as a sheet with Done on every
  device (`DeviceActions.showSettings`; `SettingsSheet` on iOS and visionOS, `MacSettingsSheet`
  on the Mac), never a pushed page: Drew wanted the list to stay where it is. The pages push
  inside the sheet's own stack. An empty list shows `DeviceListEmptyState`: one line on what's needed, Set Up a
  Computer (prominent; opens the same steps as the first launch, rather than a second copy of
  them), then Add from Tailscale… and Add Manually… as two equal bordered buttons, side by side
  where they fit; buttons in a window's content are bordered, not glass (`CODING_STANDARDS.md`).
  Its picture is
  `ComputerSearchAnimation` (this device, travelling dots, a computer, rings spreading from the
  device; `TimelineView` at 30 fps only while on screen, still under Reduce Motion, one VoiceOver
  element), which Add from Tailscale also shows while it loads the tailnet and while any computer
  is still being checked for Casement Host. "Get Casement Host" has a Send Link `ShareLink` beside
  it (`GetHostLink`, also in Add from Tailscale's footer), and while the empty list, Add from
  Tailscale or Add Computer is up the app publishes an `NSUserActivityTypeBrowsingWeb` activity for
  the download page (`offersHostDownloadThroughHandoff` in `AddComputerViews.swift`, iOS only), so a Mac on the same iCloud
  account offers it in its Dock; setup's first step says so in one line. Handoff itself needs two real
  devices and hasn't been seen working yet.
- **Last screen** (`LastScreenStore`, `LastScreenRecorder`, `LastScreenThumbnail`, 2026-11-28):
  each card and row shows a small picture of what the computer showed when this device last saw
  it. Settings → Privacy & Security → Show Last Screen (`vantage.lastScreenPreviews`, on by
  default); off deletes every picture at once, and removing a computer deletes its own
  (`DeviceStore.forgetOnThisDevice`, also when iCloud removes it). Files are
  `Application Support/Vantage/previews/<device id>`: HEIC (JPEG fallback), ≤ 800 px on the long
  side, a few KB to tens of KB, complete file protection on iOS and visionOS, excluded from
  backups, never synced, never in `DeviceCatalog`, never logged. The session model owns a
  recorder while the picture is live (never in Trackpad & Keyboard): it captures in `stop()`,
  on `willResignActive` (before the switcher's snapshot and `suspend()`), and at most once a
  minute. The picture is `AVSampleBufferVideoRenderer.displayedPixelBuffer()` (iOS 17.4+; the
  Swift name of `copyDisplayedPixelBuffer`), copied on the decode queue and encoded off it
  (`VideoStreamController.captureDisplayedPicture`, Core Image Lanczos then ImageIO), so there is
  no second decoder. Once any computer has a picture (a last screen or a cover, `DevicePicture.isShown`) every card and row makes room for one (the
  glyph on a quiet `.fill.tertiary` frame stands in for the rest). The frame is 16:10; a picture more than 20 % off that (a display fitted
  to an upright phone) shows whole over a blur of itself instead of cropped. Nothing is drawn over
  a picture but the status dot. `LastScreenThumbnail` shows the glyph whenever `scenePhase` isn't active, so the
  app switcher never shows a computer's screen even with App Lock off (checked in the simulator's
  switcher). The Mac client shows it in the selected computer's header. Test:
  `LastScreenStoreTests` (off deletes all and writes nothing more; remove deletes one).
- **Covers** (`ComputerCover`, `CoverPreset`, `ComputerCoverStore` in `Model/ComputerCover.swift`;
  `CoverArtwork`, `ComputerCoverPicker`; 2026-11-29): a computer's menu → Choose Cover…, or Edit
  Computer → Appearance → Cover, picks what its card, row and Info show instead of the last screen:
  Last Screen (the default, saved as nil), a photo, or one of six drawn covers (Aurora, Dusk, Atelier,
  Contours, Prism, Minimal), each in its own palette or, with Tint with Accent Color, built from
  `Color.accentColor`. They're drawn in code (`MeshGradient`, gradients, `Canvas` paths at the
  frame's size): no image files, no downloads; the platform glyph sits on them, dark only on
  Minimal in light mode. `SavedDevice.cover` syncs; its Codable never throws (an unknown kind from
  a later build reads as the last screen, a preset this build lacks shows the last screen), so a
  cover can't cost the device list (`ComputerCoverTests`). A photo comes from `PhotosPicker` or
  `fileImporter` (`.image`), is scaled by ImageIO to 800 px with its orientation applied and
  re-encoded by `LastScreenEncoder` (HEIC, JPEG fallback), which drops its metadata (location
  included), off the main actor; it's kept in `Application Support/Vantage/covers/<device id>`
  with the last screen's protections (complete file protection, excluded from backups, never
  synced). Nothing changes until Done. A photo is kept only while it's the cover: Done with another
  cover deletes it, so does removing the computer, and `DeviceStore.pruneCoverPhotos` (at launch and
  after an iCloud merge) deletes any whose computer is gone or now has another cover; a merge
  that moves an entry to another id moves its photo. Another device that hears `.customPhoto`
  without the file shows the last screen. A photo, like a last screen, shows as the glyph while
  the scene isn't active. The picker's photos can't be checked on a slim simulator (its Photos
  service is off, so the system picker says "Unable to Load Photos"); a real device or a stock
  simulator can.
- **Computer cards and rows** (`DeviceRow`, `DeviceCard`, the pieces in `DeviceCardParts.swift`;
  design audit #3, #4, #12, #14, #15, #17, 2026-11-29): the picture or glyph tile with the status as
  a 10 pt dot on its bottom-trailing corner (a 2 pt ring of the card's colour; green ready or online,
  orange needs pairing / permission / an update, red identity changed, grey no answer with the tile
  at 50 %, none before a first check), the name with how it was last reached as a small secondary
  glyph (`ConnectionHistory.Route`: Tailscale `point.3.connected.trianglepath.dotted`, local network
  `wifi`, private address or any other saved address outside Tailscale `network`; loopback test hosts
  read as private), then what the computer is (`SavedDevice.kindName`: the model its host reported,
  shortened to "MacBook Pro (14-inch)" by `shortModel`, else "Mac" or "PC") with words in the status
  colour only when something needs doing (`HostAvailability.actionWords`: Needs pairing, Needs
  permission, Update Casement Host, Identity changed). No address, last-connected time or chevron:
  they're in Info. A card's name takes up to two lines (`DeviceNameLine(maxLines: 2)`), wrapping
  between words ("Studio MacBook Pro" read "Studio MacB…" on a phone), and every card in a grid
  row is as tall as its tallest; a row keeps one line. A narrow card's second line drops the size, then the model, so the words always
  fit (`DeviceKindLine`, `ViewThatFits`). While a new round of checks runs, the last status stays,
  its dot at 50 % (`HostAvailabilityStore.stale`), instead of a spinner per row. At accessibility
  sizes a row stacks (picture full width on top, then name and model wrapping at word boundaries).
  VoiceOver reads one element per computer: "My Mac, MacBook Pro (14-inch), Available, over
  Tailscale" (`DeviceAccessibility.label`); never the address or "Host status". Grid cards sit on
  `secondarySystemGroupedBackground` (glass only on visionOS), with a dashed Add Computer tile last
  (the same two choices as +, hidden while searching): a button with a popover, a confirmation
  dialog on a compact width, never a `Menu`, whose Liquid Glass morph on iPadOS 26 turned the
  tile into a dark circle under its items; a popover row closes it and opens its sheet 0.35 s
  later. Columns (`DeviceListScreen.gridColumn`): an upright phone one full-width card when
  pictures show (two of at least 160 pt without), a sideways phone 220–320 pt, an iPad 340–520 pt
  with one or two computers (as searched) and 280–400 pt with more, visionOS and the Mac
  240–360 pt. An iPad starts on the grid (`DeviceStore.gridByDefault`, until the person picks a
  layout). On an iPad with one or two computers the bar drops the Grid/List button while on the
  grid (it comes back with a third, and always shows in the list); Settings → Appearance →
  Computer List still switches. The list keeps rows to about 920 pt wide (`contentMargins`). With no computers the bar has
  only Settings and +: no layout, sort or search (`SearchableWhen`). The menu reads Connect,
  Trackpad & Keyboard, Send Files… | Info, Check Connection (opens Info running it), Edit, Choose
  Cover…, Log In | Remove (`DeviceMenu`; Connect goes through `DeviceActions.connectDevice`, which the list observes).
- **Info** (`DeviceInfoSheet`, a computer's menu → Info; Get Info on the Mac), the computer's page:
  the last screen or glyph, the name, a combined subtitle line with what it is (the whole model) and live availability (`PC · ● Available`, stacking vertically at accessibility sizes or when one line doesn't fit), then
  a row of 56 pt round actions (`RoundActionButton`: Connect, Trackpad & Keyboard on a Mac on iOS,
  Send Files, Check Connection; Connect is hidden on the Mac client, whose sidebar connects; at
  accessibility sizes they become full-width bordered buttons). An action closes the sheet and then
  acts (`DeviceActions.closeInfo(then:)`, run from the sheet's `onDismiss`). Check Connection's
  results appear right under the actions. The facts follow in groups: Connection (Route or Last
  Route, Address, Private Address, Encryption), Pairing (Paired, Identity), This Computer (Model
  when known, Platform), On This iPhone (Synced, Last Connected), then Remove at the foot. Edit
  opens the usual sheet over it. Route, Paired's date and Encryption come from
  `ConnectionHistory` (`vantage.connectionHistory`, this device's own: first and last connection
  and the last route, `lastRoute`, with `lastRouteWasLocal` kept for older builds, written in
  `ScreenSessionModel.connectionStateChanged`; also how and when this device paired,
  `ClientSession.pairedBy`: "Through your Apple Account" / "With a code" / "With a pairing link",
  then the date; a pairing from before that was kept shows only the date); without it, Paired says
  what the availability check shows. Set Up a Computer's last step says "<computer> pairs through
  your Apple Account." instead of asking for the code when the probe's `pairsThroughAccount` is set
  (Apple Account pairing in [connection.md](connection.md)). A loopback test host reads This Mac there, in the session panel and in Check Connection (DEBUG only; `ConnectionHistory.Route.testHostName`). Route names are one set everywhere: Tailscale, Local Network, Private Address (Route in `GLOSSARY.md`). A saved private address
  is listed under Address. **Check Connection**
  (`ConnectionCheck`) tries every way at once and shows each with a tick, cross or warning and the
  time the TCP connection took to open (one round trip): the local route when Local Network is on
  and the computer is advertising under its key, the private address when one is saved (Private
  Address in connection.md), the saved address through the signed
  availability check (`HostAvailabilityProbe.probe(_ route:…)`, which proves the key), and on a
  Mac Screen Sharing's port 5900 at the saved address and at the home address if saved. Then one
  sentence (`ConnectionCheck.summary`), a header naming the network it ran on ("Checked on Wi-Fi"),
  and a row when Tailscale isn't up on this device (noting when another VPN is active on this device
  and may have disconnected Tailscale; both `Info` and `ConnectingCard` refresh `TailscaleReachability`
  before running the check). No new
  destinations: only the computer's own addresses.
- **Connecting card** (`ConnectingCard`, `ConnectingBackdrop`; audit #1, redesigned 2026-11-30):
  until the picture is live (`ScreenSessionModel.isLive`) the session shows one dark glass card
  (380 pt, 28 pt corners) in the middle of the screen, over the computer's last screen blurred
  30 pt under 40 % black (black without one) until signed in, and **nothing else**: the control
  strip, the lock banner and the "Unlocking…" badge wait for the picture (they had sat at the top
  over the card while it connected and unlocked). Top to bottom: the computer's tile, five dots and
  this device's tile (`ConnectionLinkPicture`: a glow runs from the computer to the device while
  connecting, still and dim once stopped, still under Reduce Motion, hidden from VoiceOver); the
  title ("Connecting to ⟨name⟩…", "Reconnecting to ⟨name⟩…" only once this session had connected
  (`ClientSession.hasConnected`), "⟨name⟩ Isn't Answering" / "Isn't Ready" with an orange dot,
  "Couldn't Connect to ⟨name⟩", "The Screen Didn't Start", "The Mac's Display Is Asleep", "Now on
  ⟨device⟩"); the route with its glyph ("Through Tailscale", "On Your Local Network", "Through Its
  Private Address", "Through Your Local Network or Tailscale" while more than one is tried); the
  reason when something is wrong. While connecting, the **steps** (`ConnectingStages`, from
  `ClientSession.progress` and the model's unlock state; `session.connectingStage.<id>`): Reached
  the Mac, Encrypted, an Unlock step only for a computer found locked ("Waiting for Face ID…",
  "Unlocking…", "Unlocked", or "The Mac is locked" with the lock's Unlock / Save Password… as the
  card's prominent button, `session.unlock`), and Starting the screen (with "The Mac is making a
  screen the size of this iPad." / "Adjusting the PC's display to fit this iPad." while it fits
  the display). Each shows a green check and how long it took, or a turning dashed ring and the
  time so far (0.1 s steps, hidden from VoiceOver, which hears each step and its state once).
  **Buttons**: Cancel (`session.close`, the only way out now that the strip waits; it replaced the
  44 pt X) alone while connecting; for a failure Cancel beside the one prominent action (Try Again
  `session.tryAgain`; Open Tailscale when Tailscale is off on this device; Scan Pairing QR Code for
  a changed identity; Try Again `session.retryScreen` for a screen that didn't start, Wake
  `session.wakeDisplay` for a display asleep before the first picture; Use Here for a handoff), side
  by side and stacked at accessibility sizes; under them **Other Options** (`session.otherOptions`, a
  menu; also after 2.5 s on a first attempt): Try Again when it isn't the prominent one, Check
  Connection (results open inside the card), Log In with Screen Sharing… or Save Password to Log
  In… (where `LogInOffer` offers it; the reason says to log in), Forget Identity…, Report a
  Problem…. As soon as an attempt fails (`ClientSession.lastFailure`: no answer, refused, dropped;
  `HostRoute.connectFirst(…, refused:)` tells a refusal from silence), or 8 s into failing
  reconnects (`failingSince`), it says why in plain words (asleep or off; Casement Host not
  running; Tailscale off on this device, calling out another active VPN) with a small "Still
  trying…"; `.warning` plays once on entering that state. Attempts carry on with the usual backoff
  and the first that gets through takes the card away. A display asleep or a screen that never
  started *before the first picture* is said on the card (with Cancel); `MacScreenNote` is only for
  a live session whose picture went (`testMissingPictureIsExplainedUntilFramesReturn` passes on the
  iPad simulator). **Handoff** (`SessionHandoff`): "Now on ⟨device⟩" with the other device's tile,
  "⟨name⟩ moved to ⟨device⟩. Use it here again whenever you like.", Close and Use Here
  (`session.useHere`, connects again and takes the screen back); "your iPad" when the device's name
  is only its kind (all iOS gives an app). The orange dot is part of the title's text, so a wrapped
  title keeps it beside its first word. Checked on the iPad Air 11" simulator against no host, a
  synthetic host with `--capture-fails-for 8` and `-VantageHostStatus locked` (steps and the
  in-card Save Password…), and a second loopback client taking the screen (handoff card, Use Here
  taking it back, the other client staying on its own card). Needs a device check: Face ID during
  a real auto-unlock before the picture, a real Mac's virtual display caption, and the card at
  accessibility sizes on a phone. **The backdrop never sizes
  the session** (2026-11-29): the blurred last screen is an overlay on black, clipped; as a
  `scaledToFill` image in the session's ZStack it made the stack as wide as the picture, so at
  accessibility sizes the full-width card ran off both sides of the screen (the identity-changed
  card at AX1 and AX5 lost its close button), and the session measured that width as its screen
  (Picture on a phone held upright).
  **Refusals Try Again can't fix** (`ClientSession.refusal`, 2026-11-29): a changed identity leads
  with Scan Pairing QR Code, with Forget Identity… under Other Options (no Try Again or Check Connection); too many wrong
  pairing codes says when pairing opens again ("…opens again at 8:48 AM", from the minutes in the
  host's own words, `SessionAdmission.pausedMinutes`) and its only button counts down, disabled,
  "Try Again in 4:39" (a `TimelineView` while the card is up; the pause covers links and the
  Apple Account too, so there's nothing better to offer); locked keeps Try Again for after Allow
  Pairing Again at the Mac. Checked on the iPhone simulator with three wrong codes against a synthetic host. At accessibility sizes
  the card takes the width it's given (at most 560 pt on a wide screen), is as tall as its words while they fit and scrolls inside the
  height only when they don't (`HuggingScrollView`; on the Mac the glass sits on the card's own
  content at its natural height and a scroll view around the whole card scrolls it only in a window
  shorter than the card, since the hugging scroll view inside the glass made the card shake from
  Connect until it settled, 2026-12-02), and stops growing at accessibility3
  (past it "Check Connection" broke inside the word on an iPhone); Info's actions become words-only
  bordered buttons; the session panel's status line puts the route and Encrypted on lines of their
  own; the dictation panel's review field keeps 3 lines and scrolls. Checked on the iPhone 18 Pro
  simulator at the largest size: the list, setup, the connecting card, the pairing prompt, Info, the
  session panel and the dictation panel.
- **Pairing prompt** (`PairingPrompt`, audit #5): "Pair with ⟨name⟩", the host's instruction, then
  six 44 × 56 boxes the code fills; one clear `TextField` laid over them takes the typing
  (`UIKeyboardType.digits`: the number pad on iPhone, the full keyboard's numbers on iPad, where `.numberPad` became a popover pad over the title and instructions with a hardware keyboard or a floating one, as it did over Add Computer's Pairing Link row from the Port field; `.oneTimeCode`, so AutoFill and Paste work; no suggestions) and is VoiceOver's single element,
  "Pairing code", value "3 of 6 digits". It sends on the sixth digit; Pair stays for VoiceOver and
  a hardware keyboard's Return. A refused code comes back as a fresh prompt with the host's own
  reason (`AuthResult.message`), shakes the boxes (none under Reduce Motion), clears them and plays
  `.error`. Boxes stop growing at accessibility1.
- **Add from Tailscale** (`TailscaleDevicesSheet`, audit #6): each computer's status is one short
  phrase in its dot's colour that never wraps (Checking…, Ready to add, No Casement Host, Seen
  yesterday, Needs permission, Needs an update), with the long form as the row's VoiceOver label;
  the scan's state shows once under the search animation ("Checking 3 computers…"); computers ready
  to add sort first; the footer is just Get Casement Host and Send Link; devices that can't be
  controlled sit in one collapsed row ("2 devices can't be controlled"), a plain row with a turning
  chevron that opens them as rows of the same section (a disclosure group indented its label and
  rows on the Mac, so the icons didn't line up with the computers above; 2026-12-02). On the Mac the
  list is a grouped form like Add Computer and Info, Refresh in the sheet's header.
- **Connect When Casement Opens** (Edit Computer, first section; `ConnectAtLaunch`,
  `vantage.connectAtLaunch`, this device only): on a cold launch `requestOnce()` waits half a
  second and, if no widget, Siri, link or opened file filled `PendingConnection` and no
  `-VantageAutoConnect` is set, puts the computer there, so it opens once App Lock clears, as Siri
  does. Taken once per process, so a failed connection or a Disconnect never tries again;
  choosing a computer replaces the last; removing it clears it. Checked on the iPhone simulator:
  a plain relaunch opened the synthetic host's session.
- **Edit Computer** groups its rows: Computer (name, address, port, Connect When Casement Opens),
  Picture (quality, codec, Virtual Display or Fit Display), While Connected (sound, Curtain),
  Controls (Natural Scrolling, ⌘ Acts as Ctrl on a PC, the control strip), Mac Sign-In, Identity.
  **What was typed stays until Save or Cancel** (2026-11-29): the fields are filled once
  (`filledFrom`); before, `.onAppear` filled them again whenever the sheet came back into the window,
  so a session opened over it (a widget link) and closed put the saved name back. A field not touched
  follows a change made elsewhere meanwhile (`follow(_:)`: the session panel's sound, iCloud), and
  Save writes over the computer as saved now, not the copy the sheet opened with (which dropped an
  identity or platform a session had learned meanwhile). Checked on the iPhone simulator: Edit
  Computer's name, Add Manually's name, address and port, and Settings' Report a Problem text all
  survived a widget link's session and Disconnect.
- **Screen session model** (`ScreenSessionModel`, `Vantage/Model`): one `@Observable` object per
  screen session owns the connection (`ClientSession`), the picture (`VideoStreamController`),
  `InputController`, `DictationController` and `MacAudioPlayer`, and wires them together once
  (`wire()`). It reads the saved computer's choices through `ScreenSessionStore` (`DeviceStore`
  conforms; sound, Curtain, Fit Display / Virtual Display, Quality, Natural Scrolling, ⌘ as Ctrl, control strip), reacts to the connection
  in one place (`watch`, built on `Observations`: a lost connection resets the first frame,
  dictation and sound; connecting records the platform and host identity; a refused Curtain clears
  the saved choice and says why), owns the notices that clear themselves (`TimedNotice`: received
  file, sound, Wake), the 250 ms feedback loop and the adaptive viewport debounce (150 ms, 450 ms during a resize burst), Type Password's
  routing (`TypePasswordDecision`, pure, in `TypePassword.swift`), the Disconnect guard
  (`disconnectWouldStopFiles`), and every action the control strip, session menu, Mac menu bar,
  toolbar and visionOS ornament call. `start(viewport:)` and `stop()` are explicit and idempotent;
  `end()` is Disconnect, which the layout answers by dismissing (`isEnded`). Settings that apply to
  every session (touch mode, trackpad sensitivity, keyboard mode, dictation engine, the default
  strip, Send Keyboard Shortcuts) are read from the defaults and refreshed on
  `UserDefaults.didChangeNotification`, so a change in Settings applies mid-session; only a key
  that changed since the last read is applied, because UI tests and screenshot launches pin keys
  in the argument domain (`-vantage.toolbarDock bottomLeft`), which outranks every write. For the
  same reason the strip's dock and collapsed state are `@State` seeded from the defaults and
  written back on manual changes, never `@AppStorage` (an `@AppStorage` strip can't move during a
  pinned launch, which `testToolbarThrowsLandInTheIntendedCorner` catches). `RemoteSessionScreen` makes the model when it appears (a `@State`
  initialiser can't see `device`, and making one per view init would make a connection per
  re-render) and `RemoteSessionLayout` is layout over it, waiting for the first non-zero layout
  geometry before calling `model.start(viewport:)` (and watching both viewport size and display
  scale): `RemoteSessionScreen+macOS.swift` holds
  the Mac's surface, subtitle and toolbar; `SessionNotices.swift` the banners, haptics and the
  password sheet, which owns its fields so the password never sits in session state; the strip's
  `MacAudioToggle`/`CurtainToggle`/`FitDisplayToggle`/`SendFileAction`/`DictationPress` live in `StripActions.swift`.
  The model compiles in the root package (`xcrun swift test`), so a collaborator it gains must be
  added to `Package.swift`'s client sources. Tests: `ScreenSessionModelTests` (its own loopback
  mock host: the Type Password table, the Disconnect guard, a refused Curtain, a reconnect).
- **Control strip motion** (`ControlStrip`, `ToolbarPlacement` in `SessionPreferences.swift`): when
  expanded, each contiguous category group sits in its own Liquid Glass pill (`GlassEffectContainer`
  with 8 pt spacing; visionOS uses per-pill `.glassBackgroundEffect(in: .capsule)`), collapsing into
  one compact pill anchored at the docked corner. Dragging uses
  plain `@State` offset settled in the same spring as the corner change; the corner is the
  quadrant the strip's centre is thrown into, with a mostly-horizontal (or vertical) throw
  moving only along that axis. The strip moves with the finger, so a drag started on a button
  would also "tap" it on release: every strip button goes through `StripTapGuard`, and the mic
  cancels the dictation it began once the finger travels. On compact layouts (`horizontalSizeClass ==
  .compact || verticalSizeClass == .compact`), one-shot strip actions (`StripItem.collapsesStrip`:
  launchers, desktop switches, Siri, Type Password, Clipboard, Send Files) auto-collapse an
  expanded strip under the same automatic policy so multi-row pills don't linger over what just opened, and the floating strip
  steps aside for the software keyboard's accessory row (`usesCompactKeyboardBar`). On iOS,
  `floatingControls` ignores horizontal container safe areas so `SessionChromeLayout.toolbarMargins`
  can apply `CameraSide.insets` directly — keeping the full Dynamic Island inset on the camera side
  while hugging the open side at 14 pt (`CameraSide.openSideMargin`), with a 12 pt top margin on
  iPhone in both orientations and 44 pt on iPad below iPadOS window-management gestures. Whenever a
  visible top-docked strip would horizontally overlap the centered top banner stack (`HostStatusBanner`,
  `AgentBanner`, notices), `SessionChromeLayout.topBannerClearance` pushes the banners clear below
  the strip rather than overlapping (shifting the strip frame into safe-area coordinates on iOS);
  wide screens where they sit side by side keep zero extra offset. Covered by `ToolbarDockTests` and
  `SessionUITests.testToolbarThrowsLandInTheIntendedCorner`.
- **Control strip layout** (`ControlStripLayout.swift`, `ControlStripEditor.swift`): the strip
  renders a `ControlStripLayout` (ordered `StripItem`s; each case carries label, symbol, detail,
  category: `modifiers`, `keys`, `navigation`, `shortcuts`, `actions`) followed by the always-present session menu and collapse button. Pill breaks go
  wherever the category changes; narrow widths wrap via `ViewThatFits` into 2–5 rows cut at those
  boundaries (`ControlStripLayout.rows`, most even split). The collapsed pill always keeps the session
  menu (`⋯`) and collapse button. Up to two shortcuts marked **Keep When Collapsed** lead in
  strip order, followed by Dictate unless Live Mic is active and Keyboard unless a hardware
  keyboard is connected, each only when present in the layout. The shortcut flag is stored
  only when true. Existing records default to false.
  **Collapse Automatically** on iPhone, iPad and Mac defaults on. On iPhone and iPad, a forwarded
  key, pointer use with a keyboard, or Live Mic going live folds once per session; manual expansion
  vetoes those triggers for the rest of the session. Compact one-shot actions (`afterAction`) also
  fold temporarily while **Collapse Automatically** is on without being blocked by an earlier
  expand. Trackpad & Keyboard, external displays, folded laptop layouts and visionOS skip these
  triggers. Only manual changes write `vantage.toolbarCollapsed`. App Mode temporarily overlays
  that choice until exit or intervention.
  Default layout: `@AppStorage("vantage.controlStrip")` (JSON array via
  `RawRepresentable`); per Mac: `SavedDevice.controlStrip` (nil = default), set through
  `DeviceStore.setControlStrip`, which bumps `updatedAt` so it syncs with the list. Decoding drops
  unknown raw values and repeats, so a new case needs only its `StripItem` rows and a button in
  `ControlStrip.itemView`. The editor (live scaled preview, reorder, add/remove, reset) opens from
  Settings → Controls → Customize Control Strip (default), the Edit Computer sheet's Controls row (saved
  with the sheet), and the session menu's Customize Control Strip… (writes the store live; the strip
  behind follows). **Undo & Redo** (`StripItem.undo`/`redo`, `HostShortcut.undo`/`redo` = ⌘Z/⇧⌘Z on
  a Mac, Ctrl Z/Ctrl Y on a PC) and **Touch Mode** (`StripItem.touchMode`, `session.toolbar.touchMode`,
  flips Trackpad ↔ Direct Touch in one tap; unavailable on the Mac client, visionOS and Trackpad &
  Keyboard) sit on the lean iPad `standard` (`standardHistory`'s 7th entry: `[Start/Spotlight, Mission
  Control, Apps]`, `[Undo, Redo, App Keys]`, `[⌘]`, `[Dictate, Touch Mode, Keyboard, Clipboard,
  ⋯, ‹]` — four pills on one row in portrait or landscape; less frequent keys and actions stay in the
  session panel and Customize Control Strip). Disconnect (`session.toolbar.disconnect`, immediate, no
  confirmation) and **Siri** (`StripItem.siri`, hidden for a PC and hosts without `HostCapabilities.siri`)
  are available in the editor and session panel. VoiceOver reads an editor row as the control's name (label) and what it sends
  (value): the system reorder handle is named after the row's label ("Reorder Escape"), so a
  description folded into the label made it "Reorder Escape, Esc key" on iOS 27. Tests:
  `ControlStripLayoutTests`, `SessionUITests.testDisconnectButtonReturnsToDeviceList`,
  `testCustomizeControlsFromTheSession`, `testControlStripEditorScreens`.
- **Phone strip, shortcuts and App Keys** (2026-11-29): **Standards**: `ControlStripLayout.phoneStandard`
  (⌃⌥⌘⇧ | esc ⇥ | Spotlight, Apps | App Keys | Dictate, Keyboard; two rows upright, one sideways) is
  `platformStandard` on an iPhone; `standard` (iPad) is the leaner grouped layout and `standardHistory`'s
  seventh entry. `upgradeSavedLayouts(current: upgradeTarget)` moves a saved layout that is exactly any
  earlier iPad standard (or, on an iPhone, the current iPad one or an earlier `phoneStandard`) to this device's standard, once; a
  computer's own untouched strip becomes nil so each device shows its own; anything customised stays
  (`CustomShortcutTests.savedStripsMoveToThePhoneStandardOnce`). Disconnect is off the phone's strip
  (the panel has it) and keeps 12 pt of space when added. Escape is an "esc" keycap everywhere
  (`keycapText`), arrows are `arrow.*` (chevrons read as ⌃ and as Collapse). **Your shortcuts on the
  strip**: a layout holds `StripEntry`s, `.item(StripItem)` or `.shortcut(UUID)` stored as
  `shortcut:<uuid>` (older builds drop it as an unknown value); `visibleEntries(excluding:known:)`
  skips a shortcut this device doesn't know without removing it, and `replacingVisible(with:isHidden:)`
  keeps hidden places where they were. The editor lists them under Your Shortcuts (teal tiles, the
  chord as the tile's text when there's no symbol). **App Keys** (`StripItem.appKeys`, iPhone and iPad;
  `AppKeysRow` in `UI/AppKeysRow.swift`; model `AppKeys` in `Model/CustomShortcut.swift`): the strip
  item draws the front app's icon with a ⌘ badge (`AppKeysGlyph`) and toggles
  `ScreenSessionModel.isShowingAppKeys`, a glass row stacked on the strip's inner side (with the
  dictation panel and clipboard offer). It shares that place with the Apps rail and the session
  panel: opening one closes the others. Keys: the front app's built-in set, your shortcuts for that
  app, yours for every app, then + (`addShortcutForFrontApp`); they cross-fade as the front app
  changes. Touch and hold opens the editor straight away (one of yours to edit, a built-in one as a
  copy for this app) and sends nothing: the release after a hold is swallowed (`heldKey`), cleared
  when the next press begins (`AppKeyButtonStyle(onPress:)`), never on a timer (a 1 s timer let a
  longer hold send the key as well: holding Close Tab to change it closed the tab; checked in the
  strip's row, the deck's and the key row above the keyboard against `synthetic key`). VoiceOver has
  the same as an action. On a PC the strip item is `star.square` (no ⌘; the glyph is hidden from
  VoiceOver, which read the Mac's badge as "Command", and the button says App Keys), the row holds only
  your shortcuts and the session never offers apps (`isAppsAvailable` is false for a PC, even one that
  lists them: a pretend PC that did put "For: Safari" in its New Shortcut). `showsAppsList` (the `appList`
  subscription) also counts App Keys on the strip, the open row and the keyboard being up. **Key row**
  (iPhone, keyboard up): `RemoteKeyboardField(accessory:)` hosts `AppKeysRow(style: .keyboard)` as the
  keyboard's accessory (`KeyRowAccessory`, 52 pt, clear): esc, ⌃⌥⇧⌘ (sticky, `model.stickyModifiers`),
  the app keys, Hide Keyboard. While it's up the strip steps aside (`stripStepsAsideForKeyboard`, any
  orientation) and the App Keys row by the strip hides. iPad keeps its own keyboard and the strip. **No
  system menus in an iPhone/iPad session**: any `Menu`/`contextMenu` presented while
  `RemoteInteractionView` was first responder left iOS 27's type-to-select key input
  (`_UITypeSelectKeyInput`) on it, and the software keyboard came up and stayed (design audit #2;
  also a menu-style `Picker` in a sheet over the session). Fixed at the root: the picture is first
  responder only while a hardware keyboard is connected (input.md); the strip's Move Controls and
  Send File context menus are now Mac-only, and app keys use touch and hold, not a menu. Checked on
  the iPhone 18 Pro simulator (upright and sideways, light and dark) and an iPad Pro 13" simulator
  against a synthetic host with `--synthetic-app-cycle`: the row following the front app
  (`~/Developer/release-shots/casement/2026-11-28-app-keys-follow-front-app.mp4`), keys, shortcuts
  from the row and the strip and esc/⌘C from the key row reaching the host (its `synthetic key` log),
  the migration from a saved previous standard. Needs a device check: the feel of touch and hold, a
  real hardware keyboard connecting mid-session (`GCKeyboardDidConnect` makes the picture first
  responder), VoiceOver order in the key row, Dynamic Type at accessibility sizes.
- **Picture on a phone** (`PictureLayout`, `PicturePan` in `Input/PointerMapping.swift`; `CameraSide.pictureInsets`):
  `RemoteSessionLayout.uprightPictureArea` (iPhone, compact width and regular height, not tabletop,
  an external display or input-only) uses the full safe area between the camera (`screenInsets.top`)
  and the home indicator (`min(screenInsets.bottom, 34)`), with the control strip floating over its
  corner as in landscape. Sideways (`landscapePictureArea`), `CameraSide.pictureInsets` keeps the
  full Dynamic Island inset on the camera side, `24 pt` on the open side (`pictureOpenSideMargin`),
  and corner-safe top (`>= 10 pt`) and bottom (`max(min(bottom, 21), 12)`) margins so no corner is
  clipped. On Duo the outer panel reports a one-sided 84 pt inset even upright. The picture
  and full-screen trackpad extend under that side. The floating strip and deck header keep the
  inset at the end with the corner camera (from the active occlusion regions). The picture sits in the middle of its area, as a
  video does, so a wide computer's empty space is shared above and below (2026-11-29; it
  used to sit under the camera with all of it below, where taps clicked the Dock: Outside the picture
  in input.md). While something covers the lower half (the keyboard, the session panel's sheet, the
  dictation panel) it moves up under the camera (`alignsTop`, animated with the layout's 0.3 s
  ease-out); while an agent's banner or approval card is up it moves, and shrinks if it must, to just
  under them (`agentBannerBottom`), so what the agent asks to touch stays in sight. Only the drawing
  moves. `measuredViewport` sends `phonePictureArea`'s size, so Fit Display and Display
  Size fit the area, and it never depends on the keyboard (no refit as it comes and goes). The
  screen's size and insets are read from a `Color.clear` of their own (`screenGeometry`), never
  from the session's stack, which grows with anything wider than the screen inside it (2026-11-29):
  the connecting card's backdrop did, so every connect first asked for the last screen's width and
  then, 64 ms later as the card went, for the right one (two refits per connect on a Mac with
  Virtual Display or a PC), and the width grew each session as the wider pictures were saved
  (1486 → 1724 → 2000 → 2322 at 1340 pixels high, reproduced). Checked on the iPhone simulator
  against a synthetic host: one "streaming display" line per connect at 1280 × 1340, with Virtual
  Display on and with a 2322-wide last screen saved.
  `RemoteInteractionView` draws the display layer in `pointerMapping.videoRect` (area, alignment and
  pan), so touches land where it's drawn, and re-lays out when the display changes shape
  (`InputController.onDisplaySizeChange`). With the keyboard up, `PictureLayout.visible` is what the
  keyboard (and, upright on iPad, a bottom strip) leave: a picture that fits stays put; one that
  doesn't slides up just enough to keep the pointer in sight (on each pointer move,
  `InputController.onPointerMoved`; 0.22 s ease-out, none with Reduce Motion) and a small outline of
  the whole screen in the corner of what's visible shows which part is in view. Tests:
  `CustomShortcutTests.thePictureFollowsThePointerAboveTheKeyboard`.
- **Viewport minimap** (`UI/ViewportMinimap.swift`, iOS; `ViewportPanState` in
  `Input/ViewportPan.swift`; the math in `PicturePan`, 2026-11-29): while the keyboard is up and the
  picture is taller than what it leaves in sight (`PicturePan.isPannable`; a shorter picture that's
  only partly covered still slides up whole with the pointer and keeps the old outline), a live
  thumbnail of the whole screen with the part in sight outlined in white and the rest dimmed
  (black 0.45). Touching or dragging it (`DragGesture(minimumDistance: 0)`) moves the picture at
  once without closing the keyboard: `InputController.scrubPicture(toCenterFraction:)` sets
  `manualPanY` (`PicturePan.panY(forCenterFraction:)`, kept between the picture's own place and its
  bottom edge meeting the keyboard) and the view places it with implicit animations off, dropping a
  pointer pan still in flight, so it tracks the finger exactly; a drag that starts on the outline
  keeps its grip rather than jumping. `PicturePan.resolve` holds that pan through layouts and through
  pointer moves that stay in sight; a move that leaves the pointer out of sight goes back to
  following it from where the picture is, and the keyboard going down forgets it.
  `InputController.updateViewport()` sets `viewport.visibleRange` (0–1, nil when nothing needs
  panning) and `aspectRatio` as the picture is placed, only when they change, and the CALayer
  outline hides while it's set. The thumbnail comes from `VideoStreamController.captureDisplayedThumbnail`
  (the renderer's displayed buffer scaled to the minimap's pixels, `LastScreenEncoder.scaledImage`)
  every 0.75 s in the minimap's own `.task`, so nothing runs while it's hidden. iPhone: in the key
  row before Hide Keyboard (at most 56 × 36 on glass). iPad: a glass pill (at most 64 × 48) at the
  trailing edge just above the keyboard, stepping up above the strip when the strip is under it
  (`floatingMinimapFrame`); it takes no focus, so `RemoteKeyboardField` keeps the keyboard. No
  haptics (scrubbing is scrolling). VoiceOver: "Screen position", valued Top, Bottom or a
  percentage, swipe up or down to move most of a screenful (`stepPicture`). Tests:
  `PointerMappingTests` (pannable, fractions and clamping, the manual pan's rules). Checked on the
  iPad Pro 11" simulator upright (pill above the keyboard, drag to the bottom and back, keyboard
  closed and reopened resets it to Top) and the iPhone 17e simulator sideways (key row, drag to the
  top) against a synthetic host; pictures in `~/Developer/release-shots/casement/2026-11-29-viewport-minimap-*`.
  Needs a device check: the feel of the drag on glass, VoiceOver's adjustable action, Dynamic Type
  in the key row, an iPad with the strip at the trailing bottom corner, a real Mac's picture.
- **Apps rail** (`RemoteApps` in `Model/RemoteApps.swift`, `AppsRail`/`AppsStackGlyph`/
  `AppsRailPlacement` in `UI/AppsRail.swift`; iPhone and iPad, a Mac host with `HostCapabilities.apps`;
  `StripItem.apps` is unavailable on the Mac client, visionOS and for a PC, and hidden until a host
  offers it). The strip's Apps item draws the front three apps' icons fanned like a deck; while the
  rail is open their place shows the stack symbol, tinted. `RemoteApps` subscribes (`appCommand`)
  only while the strip shows Apps or the rail is open, keeps the host's `appList`, asks only for
  icons it lacks, and keeps decoded icons in a shared memory cache (`AppIconCache`, 96 at most,
  nothing on disk). **Placement**: a phone held sideways gets a column just inside the camera's inset
  on the strip's side (on the side away from the camera, 14 pt from the edge: `CameraSide`, under the
  session panel), between the strip and the far end; with the keyboard up and no height left
  there, a column on the far edge; everywhere else a row by the strip on the side facing the picture,
  above it (or below when there's no room, as when the keyboard pushes the strip to the top); in
  tabletop, along the bottom of the upright half. **Motion** (compared frame by frame with Drew's
  reference at 60 fps): the rail is pulled out of the stack like a pill stretching — glass and icons
  start folded on the stack, opaque within 70 ms, and spread along the rail on one spring (0.26 s,
  bounce 0.05; most of the way at 150 ms, settled by about 250), each icon 8 ms behind the last;
  closing folds them back (0.22 s, no bounce). Only icons that land in view fly; the rest appear
  once the rail settles and clips to its rounded shape. Reduce Motion fades in place. **Rules**: tap
  brings the app forward (`.bringForward` haptic) and closes the rail, since the picture is what you
  wanted back; touch and hold offers Hide and Quit; a tap on the picture while it's open only closes
  it (the dismiss layer sits under the strip, which stays usable); VoiceOver reads each icon as the
  app's name with "Front" or "Hidden", Escape closes the rail. Closed, nothing of it is on screen to
  catch touches. Checked on the iPhone 18 Pro simulator against a synthetic host both ways round,
  light and dark, the strip in two corners, with the keyboard up, rotated while open and with Reduce
  Motion; still unchecked: iPad, iPhone Duo tabletop (no Duo simulator in that run), Dynamic Type at
  accessibility sizes, and the feel on a real iPhone.
- **Fill Windows** (`SavedDevice.fillWindows`, `DeviceStore.setFillWindows`, synced like the other
  per-computer choices; iPhone and iPad only): the Edit Computer sheet's Fill Windows (Macs) and the
  session menu (full menu with Audio and Curtain, the phone's short menu in the Mac submenu, beside
  Apps). `ScreenSessionModel` sends `windowOptions` at each connection and on each change to a host
  with `windowFill` or `textFocus`, and nothing when it has never wanted either; the Mac client and
  visionOS send none. Host side: Fill Windows in [mac-host.md](mac-host.md).
- **Session menu** (`ControlStrip.sessionMenu`, the Mac and visionOS; iPhone and iPad open the session panel instead): `fullMenu`, and `shortMenu` wherever either size class is compact (kept for reference; only the panel reaches iOS now): Touch, Mac/PC Audio, Curtain, Files & Clipboard ▸, Mac/PC ▸, Controls ▸, Disconnect. The full menu has Select Text after the file rows where `onSelectText` is set (visionOS).
- **Session panel** (`UI/SessionPanel.swift`, 2026-11-29; iPhone and iPad): the strip's session button (`session.toolbar.sessionPanel`, labelled "Session Panel" ("Session Menu" where it opens the menu)) opens it in place of the system menu (`ControlStrip.onShowSessionPanel`; the Mac and visionOS pass nil and keep the menu, and the phone's long-menu scrolling trouble went with it). An iPhone held upright (compact width, regular height, not tabletop) gets a sheet (`.fraction(0.56)` and `.large`, background interaction up to the first): the header (name, close, status line) stays put and the rest scrolls under it from the top every time it opens (a panel fitted without scrolling was measured against the taller detent, so it stood centred and overflowing, the header cut off and the toggles' names drawn above the sheet over the picture, 2026-11-29); at accessibility sizes the header scrolls too; the strip steps out while the sheet is up (its icons showed through the sheet's glass); everywhere else glass beside the strip (`SessionPanelPlacement`: on a sideways phone a 372 pt column the screen's height on the strip's side, over its end, the side away from the camera only 14 pt from the edge (`CameraSide` in `UI/CameraSide.swift`: iOS gives both long sides the Dynamic Island's ~59 pt inset, so `RemoteSessionLayout.phoneLandscapeInsets` keeps it only on the camera's side, read from the scene's `effectiveGeometry.interfaceOrientation` by KVO, since a half turn changes neither size class nor safe area: `landscapeRight` puts the camera on the left; a full-height panel keeps the Duo's one-sided camera inset), or under a strip in a top corner (it covered the strip's leading half); turning the phone keeps it open, upright as the sheet and sideways as the column, since the sheet's close reads the window's live size classes (`windowUsesPanelSheet`; the copy SwiftUI held still said sheet as the turn began, so the panel closed); on an iPad 372 pt at the strip's corner, above it, or below a strip at the top, sized to its content and scrolling past that), growing out of its own corner on the strip's side (`SessionPanelPlacement.anchor`; scale 0.92 + opacity, spring 0.38 s / bounce 0.12; Reduce Motion fades). The transition sits on the panel, inside a frame that never moves: on the full-screen layer, scaled round the session button, it opened 40–60 pt to the side on a sideways iPhone and slid back over half a second (2026-11-29), with a tap on the picture closing it rather than clicking (the strip stays usable). Contents: the computer's name; one status line (`wifi`/`network` symbol, route, the round trip from `ConnectionMeter`, lock + Encrypted, always true: WireGuard or `SessionCrypto`), which folds the Connection card's figures out in a clipped container directly below it (`ConnectionFactRows`; `model.isShowingConnection` means that on iOS; the toggle runs in one `withAnimation` so the panel's height moves with its contents, the floating panel is one `HuggingScrollView` (as tall as its content, scrolling past the room) rather than `ViewThatFits`, whose swap to a scroll view and back made the details fly up as they closed, and the screen-wide `isShowingConnection` animation is for the Mac and visionOS card only, 2026-11-30; recorded on the iPad Air 11" simulator), and the orange "Picture quality is lower until the connection improves" (`wifi.exclamationmark`) while `isPictureHeldBack` (`PictureHoldback` in `ConnectionDetails.swift`: the host's `streamStats` bitrate under 0.75 of the stream's start, clear again at 0.9; Quality in [connection.md](connection.md)); the meter runs while the panel is open (`measuresConnection`). Then six `PanelToggle`s, tiles three across in a `Grid` (two across for two or four; Disconnect, last, spans what's left of its row; rounded rectangles of 18 pt, at least 66 pt tall, symbol over name, accent-filled when on, each row as tall as its tallest name), edge to edge with the header and Display (round 58 pt circles centred in their columns left wide margins either side, 2026-11-29; at accessibility sizes one column of rows, the circle then its name; two across broke "Disconnect" inside the word): Mac/PC Audio, Microphone (starts dictation and closes the panel), Touch (names the mode and flips Trackpad ↔ Direct Touch; hidden in Trackpad & Keyboard), Curtain, Keyboard (closes the panel, omitted on decks with their own mode switch), Disconnect (red `rectangle.on.rectangle.slash` symbol, red label, and subtle red-tinted fill on both the tile and accessibility row); dimmed with the reason as the hint where the menu dimmed them. On iPadOS, `StripGlyph` and interactive `SessionPanel` controls show `.hoverEffect(.highlight)`. Display (not in Trackpad & Keyboard): Virtual Display / Fit Display with the host's reason in a footnote when it can't, **Display Size** while fitting (below), Quality as a segmented control, Fill Windows. Then Dictation History (a row of its own at the top of the list, with the microphone's work, no longer under Files & Clipboard) and three groups folding out one tap down (no system menus): Files & Clipboard (Send Files…, Transfers…, both Paste choices, Send Clipboard and Select Text. A device read waits for the sheet to close first), Mac/PC (Apps, Siri, the host's shortcuts, Type Password, Sleep Display, Lock), Controls (Move Controls segmented, Customize Control Strip…, Collapse Controls). A row that opens a sheet closes the panel first and waits 0.45 s on an iPhone (a sheet can't open over the panel's sheet). Identifiers kept: `session.menu.macAudio`, `.curtain`, `.fitDisplay`, `.quality`, `.connection`, `.sendFile`, `.transfers`, `.dictationHistory`, `.apps`, `.fillWindows`; new ones are `session.panel.*`. `SessionUITests` open a group (`openPanelGroup`) before its row; `testCustomizeControlsFromTheSession` and `testSleepDisplayShowsAsleepStateAndWakes` pass on the iPhone simulator. Opening the panel or a session sheet lowers the software keyboard and accessory. The request (`wantsKeyboard`) survives until the last sheet closes, including the handoff from the panel to Customize Control Strip. Turning Keyboard off in the panel cancels the request. **Display Size** (`DisplaySize`, `SavedDevice.displaySize`, synced, `DeviceStore.setDisplaySize`; at accessibility sizes the choices stack as rows, picture beside name, and the size goes under the title): Larger Text 0.8, Default, More Space 1.25 on iPad/Mac/Vision Pro (on a phone whose short side is under 560 pt, the three sizes map to 560, 640 and 780 pt on the short side in the phone's exact aspect ratio so all three produce distinct sizes above macOS's 2× floor); `ScreenSessionModel.requestedViewport` asks for the scaled points and reciprocal scale (the same pixels), at connect and on each change (a watcher sends `updateViewport`), shown as three drawn desktops with the size the host answered ("1336 × 700", `activeConfig.display` points). The 2026-11-29 changes were checked on the iPhone 18 Pro simulator upright and sideways at the default and the largest accessibility size, and on an iPad Pro 11" simulator sideways with the keyboard up. Earlier: checked on the iPhone 18 Pro simulator upright (sheet) and sideways (column) and an iPad Air 13" simulator, light and dark, against Mac and PC synthetic hosts: the toggles, More Space refitting the pretend display (874 → 1093 pt tall in the host log; `--synthetic-fits-display`), the status line appearing and clearing with `-VantageReportLoss 8`. Needs a device check: the feel and haptics, Dynamic Type at accessibility sizes, VoiceOver order, a real Mac's virtual display at each size (on an iPhone all three land on its 560 pt floor). **The stray keyboard** reported under the session menu and context menus didn't reproduce on this build (iPhone simulator, sideways and upright, with and without `-VantageIgnoreHardwareKeyboard`, with the old menu put back for the check). The likely cause was the synthetic host's `--synthetic-text-focus`, which reports a focused text field after a click reaches the picture, so the keyboard rule did what it should; the panel uses no system menu and swallows picture taps while open.
- **Connection card** (`ConnectionCard`, `ConnectionDetails`/`ConnectionMeter` in `Model/ConnectionDetails.swift`, 2026-11-23): on the Mac (Session › Connection ⌃⌥⌘I) and visionOS (the session menu's Connection) a glass card in the corner across from the control strip (top right while the strip is hidden and on visionOS); on iPhone and iPad its rows (`ConnectionFactRows`) fold out of the session panel's status line instead. Only what the device measures or knows: round trip (the 250 ms ping loop's mean per second, with a 30 s sparkline), route and the address the connection resolved (`ClientSession.route`, `remoteAddress`), the decoded picture's pixels (`VideoStreamController.pictureSize`), codec, frames and bits received per second, frames this device couldn't use, quality and the platform. No host version (`Challenge.hostVersion` is always "1.0") and no decode time (`lastDecodeMillis` times the hand-off to the renderer, not the decode). The meter runs, and the model publishes, only while the card or the panel is open.
- **Quality** (`SavedDevice.quality`, nil = Balanced; `QualityPreset.offered`, `label`, `summary` in `StripActions.swift`): Fluid (`motion`), Balanced (`auto`), Sharp Text (`text`), picked in the session panel (segmented, `session.menu.quality`) or the Mac's and visionOS's session menu (`qualityPicker`), the Mac's Session menu and device pane, and the Edit sheet (whose footer says what the choice trades). A change mid-session applies to the running stream without a restart; what each does on the host is in [connection.md](connection.md). One opening of the full menu on an iPhone ignored every swipe, showing a row highlight and a dimmed menu instead of scrolling (9 of 9 gestures; not reproducible on demand, cause unknown). `SessionUITests` that reach menu rows directly expect `fullMenu`, so run them on an iPad.
- **Trackpad & Keyboard** (`DeviceActions.inputOnlyDevice` → `RemoteSessionScreen(inputOnly:)` →
  `ScreenSessionModel.isInputOnly`): an input-only session laid out as `TabletopDeck` full screen,
  live as soon as it connects (no picture to wait for). Input rules in [input.md](input.md). A deck
  that fills the screen (`TabletopDeck(fillsScreen:)`, here and on an external display) stacks the
  full-width keys below a full-width trackpad in Both, including landscape iPad and the open Duo.
  The drawn keys take the bottom third on a phone held upright and up to 55% (440 pt maximum)
  on wider decks, never taller than 42% of their width, so a portrait iPad's keys stay near
  square in Both and in Keyboard. Key labels grow with the keys (letters 17 to 25 pt). The deck, its popovers and its session panel use dark glass against black.
  The floating strip over a regular session follows the device appearance. The deck offers only Trackpad or
  Keyboard (a quick switch) where the vertical size class is compact, hides the keys and the switch
  while a hardware keyboard is connected (`ConnectedInputDevices`, GameController's connect
  notifications), and reads a mouse (`DeckMouse`, see Pointer lock in input.md). Its keys print ⌫
  and ⇪ when narrower than 56 pt. On a narrow deck (an upright phone) the strip takes the whole
  width, so it lays out in the session's two rows (beside the switch it wrapped into ragged rows of
  4, 5 and 5), and the Trackpad / Keyboard / Both switch floats side by side in the top corner of
  whatever is under the strip, the keys sitting at the foot of their space. In Trackpad &
  Keyboard, collapsing in Trackpad mode floats just Session Panel, Expand and the available
  modes over the pad, giving it the full working height. **App Keys on the deck**
  (2026-11-29): the row opens under the deck's strip (`deckStrip`): here, with a display connected
  and in tabletop; before, the item lit up and nothing showed. Trackpad & Keyboard's session panel
  leaves out Audio, Touch and Curtain rather than dimming them. On a Mac it knows no front app, so App Keys holds only your shortcuts for every app, and the item stays off the strip while there are none (`appKeysHaveNothing`; it was a row with only +); a PC's keeps it, since + makes an Every App shortcut there.
- **Session cover** (`SessionCover.swift`, 2026-11-29): on iPhone and iPad the screen session and
  Trackpad & Keyboard are presented from UIKit (`.sessionCover(item:)` →
  `SessionHostingController`), not SwiftUI's `fullScreenCover`, because pointer lock is decided by
  the topmost full-screen controller and SwiftUI's cover never asks its content. The controller
  asks for the lock only while `PointerLockRequest` says this device is a trackpad and keyboard with
  nothing to point at. Sheets, alerts and menus inside the session present from it as before;
  `scenePhase` comes from the session's own window scene (`CoverScenePhase`), never from the list,
  which is out of the window and frozen while the cover is up (App lock, above): so a request that
  picks another computer closes the visible cover first (`VisibleSessionCover`) and the list, back
  in the window, presents the new one; `dismiss` doesn't reliably close a
  UIKit-presented controller, so the layout also calls `closeSessionCover` when the session ends. A
  session chosen before the list is on screen (a launch with `-VantageAutoConnect`, a widget) waits
  in `pending` until the anchor appears; presenting clears it, or the stale request re-opened the
  session the moment Disconnect closed it. A request made while another cover is up (Trackpad &
  Keyboard, or the list's own) closes that one at once rather than waiting in `pending` for a later
  Disconnect. **Computers chosen from outside the list** (2026-11-29): `AppPresence` follows
  `PendingConnection.requestedMacID` itself and calls `openRequested` at once when unlocked (after
  the pairing link's sheet has gone, so the cover isn't closed mid-animation); the list's own
  `onChange` for it is held while a session covers the list, which is why Pair in a pairing link's
  sheet mid-session used to do nothing until Disconnect, which then opened the new computer. Pair,
  a widget link, Siri and a shortcut now all end the session on screen and open theirs; a request for
  the computer already on screen does nothing, unless `restartsOpenSession` (a replaced identity)
  asks `VisibleSessionCover.reopenForANewStart()` to start it over. `VisibleSessionCover.deviceID`
  names the computer on screen, so a link's sheet can say "Ends your session with Studio"
  (`navigationSubtitle`) and title its button Pair and Connect. Checked on the iPhone and the iPad
  simulators: the PC's link over the Mac's session, Pair and Connect, the PC's session at once,
  Disconnect back to the list; a widget link to the PC over the Mac's session switched at once. `SessionUITests.testDisconnectButtonReturnsToDeviceList`
  covers the close. **Waiting for the window to settle** (2026-11-29): the cover presents on the
  run loop's next turn, never inside the SwiftUI update that chose it, and only once nothing from
  the window's root up is being presented or dismissed (`controllerInTransition`; it waits on that
  transition's coordinator, else retries every 50 ms, and after 3 s presents anyway); a
  presentation UIKit refuses (no `presentingViewController` straight after `present`) is never
  recorded as up and is tried again, and after 6 s of refusals the choice is dropped rather than
  left to open by surprise. Before this, Pair in a pairing link's sheet on the welcome of a new
  install saved the computer, which closed the welcome (`computersArrived`) in the same moment the
  cover presented: UIKit took neither cleanly, the cover never showed while the coordinator
  believed it up, and the welcome's half-finished `UITransitionView` stayed over the list taking
  every touch until the app was force-quit (3 of 3 clean installs in the final check). A computer
  chosen from outside (a link's Pair, a widget, Siri) while the first-run flow or Set Up a Computer
  is up also finishes it (`FirstRun.finish`, as setup's own Connect does), so the session opens over
  the list, not over setup. `AppPresence.presentPairingLink` waits the same way and retries a
  refused sheet for up to 3 s. Checked on the iPhone simulator on clean installs: a link at the
  greeting, the welcome, setup's steps 1 and 3, a widget link at step 4, a second computer's link
  in setup reopened from Settings; each paired or connected and the list took touches afterwards.
  Kept test: `FirstRunUITests.testPairingLinkOnTheWelcomeConnects` (a clean install and a synthetic
  host's link in `TEST_RUNNER_VANTAGE_PAIRING_LINK`; fails on the code before this).
- **External display** (`ExternalDisplay.swift`, Settings → External Display,
  `vantage.externalDisplay` on by default, `vantage.externalDisplayDeck`): a display connected by
  cable or AirPlay during a screen session shows the computer full screen at the display's own size
  and shape, and this device becomes the deck (`inputOnlyDeck`, which the layout shows whenever
  `externalScreen` is set). iOS 27 hands an app such a display only through a scene accessory a
  view controller registers (`registerSceneAccessory(.externalNonInteractive…)`, in
  `SessionHostingController`, registered only while the setting is on and never for Trackpad &
  Keyboard); without one the display mirrors, so outside a session it mirrors as usual. iOS 26 reads
  the scene manifest in `Vantage/Info.plist` instead (`UIWindowSceneSessionRoleExternalDisplayNonInteractive`
  → `ExternalDisplaySceneDelegate`; the generated manifest is off for the iPhone SDKs only, since it
  would replace ours), which takes the display whenever the app is in front and leaves it black
  outside a session. An iPad extending its desktop (Stage Manager) gets no such scene; the session
  is a window someone drags there. The picture is the session's one `AVSampleBufferDisplayLayer`,
  moved (`addSublayer`) into `ExternalPictureView` and back into a new `RemoteInteractionView`
  when the display goes, so the stream never restarts; a PC's local pointer is drawn there too. The
  viewport becomes the display's points at its scale ([connection.md](connection.md)), so a Mac with
  Virtual Display on (or a PC) refits to it and anything else letterboxes. App Lock covers it:
  `AppPresence` sets `ExternalDisplay.isCovered`, which shows only `LockGlyph` there. Checked on
  the iPhone simulator with its pretend display ([testing.md](testing.md)): picture moves and fits
  1920 × 1080, the deck sends pointer moves and keys, unplugging brings the picture back, App Lock
  covers it. Needs a device: a real cable and AirPlay (latency), iOS 26, an iPad mirroring and one
  in Stage Manager, and a display that changes mode while connected.
- **Settings' front page** (`SettingsScreen`, `SettingsSearch.swift`, 2026-11-29, from the design and copy
  audits): a header row (`SettingsHeaderRow`: the icon, Casement, and "Synced with iCloud", "On this iPhone
  only", "Not signed in to iCloud" or "Passwords sync with iCloud" from `CloudSync`; it opens Privacy &
  Security at Sync with iCloud), then each page as a row with a white symbol on a coloured tile
  (`SettingsPage`, `SettingsIconTile`, 29 pt growing to 40 at most): Appearance, Controls, Dictation (its
  own page since 2026-11-29: Transcribe, Parakeet on this device, Dictation History), External Display |
  Connection, Privacy & Security | Set Up a Computer (accent tile), Help & FAQ, Report a Problem,
  What's New, About Casement (the version is on the About page only). At accessibility sizes the header stacks. **Search**
  (`.searchable`, always shown on iPhone): `SettingsSearchItem.all` lists every setting by page and
  section with other words people use for it ("sensitivity" finds Tracking Speed); every word must match,
  ignoring case and accents. A result pushes its page with `settingsSearchTarget` set; the page's
  `settingsSearchLanding()` scrolls to the row with that `settingsAnchor`, which lights with the accent
  for 1.6 s (no animation under Reduce Motion). Help answers that match follow, opening Help & FAQ already
  searching (`HelpScreen(query:)`). **A new row gets an entry in `SettingsSearchItem.all` and
  `settingsAnchor(title)`**, or search can't find it. What's set per computer or in a session
  (Quality, Codec, Curtain, Mac Audio, Virtual Display, Display Size, Fill Windows, Siri, Mac Password,
  Private Address, Connect When Casement Opens, Disconnect, Sleep Display) is listed too
  (`SettingsSearchItem(_:elsewhere:keywords:)`): the result says where ("In the session panel and Edit
  Computer") and opens the help about it. No search on the Mac (its Settings are tabs). **Largest
  text sizes** (2026-11-29): page rows put their tile above their name (`.labelStyle(.settingsRow)`;
  beside it "Appearance" broke as "Appear-ance"), menu pickers on Settings pages open a list of their
  own (`settingsPickers()`; the row showed "Unic…e Text"), and Connection's rows are `LabeledContent`,
  which stacks. Large navigation titles still truncate at AX5, as the system's do.
  Debug: `-VantageOpenScreen appearance|controls|dictation|externalDisplay|connection|security|help|whatsNew|about|editMac|pairing|pairingPC`.
  Checked on the iPhone 18 Pro simulator light and dark, default and AX5; search for "speed" landed on
  Scrolling Speed. Needs a device check: VoiceOver order through results, iPad and Vision Pro layout.
- **Explanatory pictures** (`ExplanatoryPictures.swift`, 2026-11-29): Curtain, Virtual Display / Fit Display,
  Play Mac/PC Audio (Edit Computer, each above its switch and showing its state), Type Password (Edit
  Computer's Mac Sign-In and the Mac Account sheet), pairing (the pairing prompt: Casement Host's icon in
  the menu bar or by the taskbar clock and the six boxes filling) and the clipboard (Settings → Connection →
  Clipboard and Help's clipboard answer). One language with the touch pictures: `PictureInk` draws the phone,
  iPad, Mac, Vision Pro window, laptop, monitor, the accent-washed desktop (a taskbar for a PC), the pointer,
  finger and links, and `ControlPictures.swift` draws its phones with it too. `PictureCanvas` is one `Canvas`
  on a 30 fps `TimelineView` paused under Reduce Motion, outside the active scene, when scrolled away
  (`onScrollVisibilityChange`) and while its switch is off (a still of the off state). Each is one image
  element whose VoiceOver label says what it shows; the pairing picture is hidden because the line under it
  says it. Recorded on the iPhone simulator; needs a look on iPad, the Mac client and Vision Pro.
- **Tint** (2026-11-29): `AccentColor` (client and widgets) is plum, #7B4A93 light and #9E78C6 dark, from the
  icon's frame and pane (`brand/generate-icons.py`); switches stay green and statuses keep green, orange and
  red. One line to overrule: empty the colour set. Casement Host keeps its slate look. **Filled buttons**
  use `prominentFill()` (`ProminentFill`, #7B4A93 in light and dark, white words 6.5:1): the accent's
  dark variant, right for plum *text* on dark backgrounds, put white words on light lavender (3.5:1)
  on every filled button in dark mode and on the always-dark connecting card. The dictation panel,
  agent banner and dictation history (another workstream's) still use the plain accent.
- **Settings → Controls** (`TouchSettings.swift`, `ControlPictures.swift`): Touch (Direct, the
  default since 2026-12-21, or Trackpad; `TouchModeMigration` moved existing devices over once, and
  a Trackpad chosen since stays), Direct Touch with a Mouse or Trackpad, One-Finger Scroll in Direct Touch (on by
  default; swiping with one finger scrolls in Direct Touch while Touch and Hold and Apple Pencil
  still drag), Three-Finger Swipes, and Touch and Hold (Drag or Secondary Click) are chosen from
  small phone pictures (`PictureChoice`, like the system's Light and Dark) and toggles, each picture
  one `Canvas` on a 30 fps
  `TimelineView` that pauses outside the active scene and shows a still under Reduce Motion; a
  `List` drops off-screen rows, so they cost nothing there. Tracking Speed and Scrolling Speed are
  `SpeedSlider`s (tortoise and hare, no step: a stepped slider draws its stops as ticks); Reset
  Speeds beneath them puts both back (`InputController.defaultTrackpadSensitivity` = 1.8× tracking, `ScrollSpeed.standard`) and is dimmed while
  they already are. Natural
  Scrolling stays per computer; Controls links to `NaturalScrollingSettings`, which edits each saved
  computer's own setting. On iPhone, Mouse has Set Up a Mouse on iPhone (`MouseSetupScreen`): the
  four AssistiveTouch switches with a drawn picture each, Open Settings (only Casement's own page
  can be opened) and `MouseButtonTable`, which reads the current button mapping. The simulator's
  Settings has no AssistiveTouch or Trackpad & Mouse page, so those paths are Apple's published
  ones, unchecked on a device.
- **Local Network** (Settings → Connection; `LocalDiscovery`): see [connection.md](connection.md).
- **iPhone Duo tabletop** (`TabletopDeck.swift`, iOS 27.1): half-folded with the fold running
  across (the inner display in portrait; open flat in landscape the fold runs top to bottom), the
  session splits at the fold. `TabletopLayout` comes from the division reserved region
  (`GeometryProxy.reservedRegions(kind: .division)`, measured on the full-screen black background
  with the geometry reader inside `ignoresSafeArea` and the fold converted to window coordinates).
  Measuring the keyboard-reduced height made the deck disappear below its 160 pt minimum, dismiss
  the keyboard, then reappear and raise it again. Keep the host viewport at the upper half's
  size. Below the division and its system bottom margin the strip and horizontal mode switch share one row in all three modes;
  App Keys and any agent banner sit in a full-width subheader below that row so opening App Keys never shifts the mode switch,
  and the floating session panel stays on the flat lower half (`tabletop.deck.minY` to the trackpad's foot) so it never straddles the hinge or covers the standing picture.
  Both stacks a wide trackpad above five rows of computer keys. When the system keyboard takes
  the entire lower half, the header moves above its accessory, the picture fits locally above
  the header, and Both puts a trackpad alongside the picture. The mode and layout live in
  Settings → Controls → Folded Like a Laptop (`vantage.tabletopLayout`, `vantage.tabletopDeck`).
  `TrackpadSurface` is a
  `RemoteInteractionView` with no display layer (always relative, never sets `viewSize`). On the
  27.1 Duo simulator each half is about 669 × 455 pt; AXe taps don't reach it, the simulator
  tool's tap does.
- **Haptics** (`Model/Haptic.swift` names the moments, `UI/Haptics.swift` plays them; iPhone
  only): call sites name what happened, never how it feels — `.latch`/`.unlatch` (a sticky
  modifier you tapped; one a key press clears stays quiet), `.start`/`.stop` (dictation's mic),
  `.snap` (the strip lands in a corner), `.press` (a long press grabs or clicks), `.secondaryClick`
  (two/three-finger tap), `.bringForward` (an app chosen in the Apps rail), `.switchedOn`/`.switchedOff` (a session panel toggle), `.changeApplied` (a Quality change; the display refitted to a new Display Size), `.muted`/`.unmuted` (dictation's microphone), `.tookBack` (dictated text undone), `.agentNeedsYou` (an agent's approval arrived on the banner, [agents.md](agents.md)), `.success`/`.warning`/`.error` (outcomes out of sight: reconnected, a
  dropped session via `ConnectionHaptics`, password typed through Screen Sharing, rejected
  pairing code, dictation failed). In a view use `.haptic(_:trigger:)` or `.haptic(trigger:) { old,
  new in Haptic? }` (SwiftUI `sensoryFeedback`); from a callback `Haptics.play(_:)` (e.g. a file
  received or sent: `Haptics.play(.success)`, a transfer failing: `.error`); from a UIKit view
  `ViewHaptics` (location-aware, `prepare()` on touch down). Never for pointer motion, scrolling,
  ordinary typing, taps on the picture, or real mouse/trackpad clicks. A one-finger tap to
  click on the dedicated trackpad plays `.trackpadClick` (rigid, intensity 0.4). Settings → Controls → Haptics
  (`vantage.haptics`, on by default, shown on iPhone only); iPhone's System Haptics switch still
  wins. iPad has no Taptic Engine: the modifiers add nothing and no generators are made there;
  visionOS compiles them out. Debug: `-VantageForceHaptics 1` treats an iPad as capable,
  `-VantageHapticProbe 1` lists what played as `session.hapticProbe`'s value. Tests:
  `HapticTests` (connection rules), `HapticsUITests` (its synthetic host must not run
  `--send-file-on-connect`: a file arriving plays `.success`). Feel still needs an iPhone. The one
  exception to "never for typing": `.keyPress`, a light tap for each non-modifier key on the
  on-screen Mac keyboard (`TabletopKeyboard`), which Drew asked for; those keys have no travel, and
  the system keyboard has its own feedback. A held finger set to Secondary Click plays
  `.secondaryClick`.
- **Siri / Shortcuts / Spotlight / widgets**: `ConnectToMacIntent` (+ `VantageShortcuts` phrases
  like "Connect to ⟨Mac⟩ in Casement", from the display name) runs in-app and drops the id into `PendingConnection`;
  `ContentView` opens the session once the app is unlocked. Widgets tap through
  `vantage://connect/<uuid>` (URL scheme declared in `Vantage/Info.plist`, merged into the
  generated plist). Both read `DeviceCatalog`, a small JSON the store rewrites on every save
  (`Application Support/Vantage/catalog.json`, plus the App Group container
  `group.me.drewlevinson.casement`, which both the app and the widget extension are entitled to).
  A copy signed on a team without that group gets no container, and its widget shows "No
  computers yet"; the simulator ignores the entitlement, so verify widgets there with
  `-VantageOpenScreen widgets` (renders every family from the live catalog).
- **iCloud sync** (`CloudSync`): secrets flip between local and `kSecAttrSynchronizable` Keychain
  stores (`KeychainStore(synchronizable:)`), no entitlement needed. The device list goes through
  `NSUbiquitousKeyValueStore` with `updatedAt` last-writer-wins and tombstones, but only when the
  build carries `com.apple.developer.ubiquity-kvstore-identifier`
  (`$(TeamIdentifierPrefix)$(CFBundleIdentifier)`, in both client entitlements files; iCloud is
  enabled on the client's App ID). The Mac reads its own signature (`SecTaskCopyValueForEntitlement`).
  iOS and visionOS read `embedded.mobileprovision` when there is one (a development or ad hoc
  build); App Store and TestFlight builds have none (Apple strips it) and are always signed with the
  App ID's entitlements, so on a real device no profile means entitled. Never treat a missing
  profile as unentitled again: until 2026-11-29 every TestFlight copy said it "isn't signed for
  iCloud storage" and never synced its list. The simulator without a profile is `notEntitled`
  unless `VantageSimulatorAssumesICloud` is in Info.plist, and so is another team's development copy.
  Privacy & Security → iCloud has one footer: the reason sync isn't carrying everything
  (`CloudSync.explanation`) when it's on and something is missing, else what it syncs. Sync is on by default: `DeviceStore.init`
  turns it on once (`CloudSync.shouldTurnOnByDefault`) when the person never chose, the build is
  entitled, an iCloud account is signed in, and iCloud Keychain takes an item
  (`CloudSync.keychainSyncWorks`: always on iOS; a Mac copy needs the data protection Keychain, which
  only a build signed with the App ID's profile gets, so it's probed once with a throwaway item). The
  Mac has the same switch (since 2026-11-22). A synced write the Keychain refuses
  (errSecMissingEntitlement on an unsigned Mac build) lands in the local Keychain instead
  (`CloudSync.storeSecret`) and the switch says so. Turning it on pulls and merges before pushing,
  and an empty list is never pushed over iCloud's. The app lock and other settings stay per device
  on purpose. **One computer, one entry**: the same Mac added separately on two devices used to keep
  two ids, so edits never crossed and passwords kept under the id were never found. `DeviceMerge`
  (pure, `DeviceMergeTests`) folds a remote entry with the same address (lowercased, trailing dot
  dropped) or the same verified host key into the local one under the lower of the two ids, with the
  newer copy's settings, and pushes back when iCloud still holds the other id; both devices choose
  the same id on their own, so one round settles it. **Secrets** (`DeviceSecrets`) live under every
  name the computer goes by, most stable first: `password.key.<host-key fingerprint>`,
  `password.address.<host>:<port>`, and the old `password.<entry id>` (still written, so earlier
  builds on other devices find them); likewise `username.…`. Reads take the first with a value;
  writes and removals touch all of them; `fillInOnce` copies old id-only secrets to the new names
  once per computer, address and key (`vantage.secretsFilledIn`), and `moved(from:to:)` follows an
  edited address or a forgotten key. Removing a computer removes its secrets under all its names,
  which iCloud Keychain carries to the other devices, except while secrets sync but the list can't
  (`notEntitled`): then only the entry's id goes, so another device still keeping that computer keeps
  its password. A failed save throws `DeviceSecrets.SaveError`
  and the Edit sheet and the password sheet stay open with an alert.
- **Live Mic** (iPhone and iPad, desktop Mac sessions where `HostCapabilities.liveMic` is true):
  the expanded control strip’s mic button stays **Dictation**; the session panel adds a **Live Mic** tile
  (showing `"Install Casement Microphone in Casement Host Settings."` if the Mac driver isn't
  installed yet). While starting or live, `LiveMicPill` floats by the Control
  Strip, in whichever corner the strip is (`showsLiveMicByStrip`), with a local level meter, Mute
  button, and Stop button; once live it drops its words unless it's muted or no app is listening.
  A collapsed strip keeps its corner with the live pill 12 pt inward on separate glass (starting at
  420 pt width when live, or 560 pt while starting or muted). It stacks for routing help,
  accessibility sizes, narrower windows and expanded controls.
  With no strip on screen (controls hidden, a compact screen's keyboard up, Select Text, the deck)
  it shows at the top of the session instead, so a live microphone never goes unseen. It isn't at
  the top otherwise: that covered the Mac's menu bar and the panels listening apps hang there. On a Mac, **No app listening**
  opens input selection help when the feed is live and unmuted but the public input has no listener.
  A stream reply without `hostListening` preserves the last explicit report for this connection.
  Older hosts that never report it show no warning. Foreground-only: stops on leaving,
  PiP entry, App Lock, or disconnect. The tile beside it is **Dictate**
  (`session.panel.microphone`). **Auto-Start Live Mic** (Settings → Dictation,
  `vantage.liveMic.autoStart`, on): while the Mac says an app is listening to Casement Microphone,
  `LiveMicController` starts by itself whenever the session is on screen
  (`ScreenSessionModel.allowsAutomaticLiveMic`: not in the background, PiP, App Lock, dictation or a
  locked Mac). Automatic restarts keep Mute in the same session. An explicit Start begins unmuted.
  See [dictation-and-audio.md](dictation-and-audio.md).
- **Enlarged traffic lights bubble** (iPhone and iPad, Direct Touch desktop sessions only):
  `ScreenSessionModel` keeps the latest `windowButtonsSnapshot` and active `trafficLightsBubble`,
  clearing both on disconnect, display change, switching out of Direct Touch, App Lock, Select Text,
  backgrounding, or opening session overlays. `TrafficLightsBubble` floats a Liquid Glass capsule
  (`glassEffect(.regular, in: .capsule)`) over the picture with ≥ 44×44 pt Close, Minimize, and
  Zoom/Exit Full Screen buttons, VoiceOver labels, dimmed disabled states, and Reduce Motion support.
  See [input.md](input.md) for touch ownership and wire gating.
- **visionOS** (native, not "Designed for iPad"): each session opens in its own `WindowGroup(id:
  "session", for: UUID.self)` window (`SessionWindow` in `ContentView.swift`; list and sessions share
  `DeviceStore.shared` / `AppLock.shared`), which `WindowAspectMatcher` reshapes to the Mac's display
  with uniform resizing. The `ControlStrip` lives in a bottom `.ornament`; there is no dock/corner or
  touch mode there. Look and pinch always points absolutely (tap = click, pinch-drag = drag, pinch
  and hold = right-click). Liquid Glass is unavailable: use `platformGlass(in:)`, and `.glass` /
  `.glassProminent` button styles map to bordered styles in `PlatformGlass.swift`. No Pencil
  interaction, haptics, keyboard accessory, Control Center controls, or widgets on visionOS. The
  visionOS app icon is the layered `AppIcon.solidimagestack` (see `brand/README.md`). The session window is
  `.windowStyle(.plain)`: a glass window's big corner radius cut off the Mac's Apple menu and
  clock, and insetting the picture left a glass border. The picture is the Mac's exact aspect with
  16 pt corners (`VisionSessionPicture`), like Mac Virtual Display; glass backs the window only while
  there's no picture (connecting, locked). Plain-style buttons get a capsule gaze highlight hugging
  their label, so rows and cards use `rowButtonStyle(in:)` (a custom style with its own
  `.hoverEffect` shape); device-list rows take zero `listRowInsets`, pad inside the button, and
  shape the highlight like their cell (square, with the section's 32 pt corners on the first and
  last rows), and a card's button spans the card. Both window roots opt into Look to Scroll
  (`scrollInputBehavior(.enabled, for: .look)`). The session menu stays a system `Menu`, which
  doesn't look-scroll: Drew prefers the system menu to a scrolling popover. No Appearance setting
  there (windows are always glass), and the lock says Optic ID. The simulator can't take
  AXe/xcui input, so pinch mapping still needs a headset check.
- **Prompt Loupe, Manual Focus, App Mode, and Pinned Apps** (iOS/iPadOS desktop sessions):
  - **Prompt Loupe** (`PromptLoupe`, `PromptLoupeBar`) watches `promptFocus` snapshots and zooms
    into permission or password prompts after a 300 ms settle (skipped while busy or dismissed, and
    toggleable via Settings → Controls → Auto-Zoom Permission Prompts). It holds an 800 ms grace
    window when a prompt clears so follow-up prompts reframe smoothly without zooming out and back
    in. While zoomed, the control strip and `HostStatusBanner` step aside for a floating Liquid
    Glass bar (capsule horizontally, rounded vertical panel at accessibility Dynamic Type sizes) with
    **Fill Password** (`pressReturnOverride: false`, leaving `Always Allow` easy to tap),
    **Fill & Return** (`pressReturnOverride: true`), an `"N prompts"` badge when several are up,
    and **Zoom Out** (`session.loupe.done`; its symbol alone where an upright iPhone has no room). Password actions appear only when `acceptsPassword == true`, `isSecureInputActive`
    is confirmed, and the Mac is not at the lock screen; loupe fills never fall through to ordinary
    `.type`. Session Panel → More → Controls → **Zoom to Area** enters an explicit local selection
    mode (`isSelectingManualFocus`) that releases held input, suppresses all remote input (including
    Native Touch), consumes the tap/click through release, and zooms ~2× manually. Both focus and
    **Zoom to Area** suspend while an external display owns the picture.
  - **App Mode** follows one Mac app inside a normal desktop screen session once the Mac host
    confirms both `apps` and `appMode` capabilities (`isAppModeActive`, keeping the Mac desktop
    stream, effective `Fill Windows` on, its row hidden, while keeping the saved desktop preference,
    `ignoreStageManager: true`, and adding the cached physical Mac menu-bar height after Display
    Size scaling). Older Mac hosts or Windows PCs clear `requestedAppBundleID`, fall back to Full
    Desktop, and show a notice. In-place App Mode ↔ Full Desktop switches keep the existing fitted
    display and apply/clear `PictureFocus` locally. The control strip auto-collapses once live
    and restores the prior state on exit unless manually changed, without overwriting `vantage.toolbarCollapsed`. Session
    Panel's title becomes the app (the pinned icon when it isn't running) and folds out the other
    pinned and running apps (`session.appMode.switchApp`; in-place via `AppCommand.open`, zero
    reconnect); the computer's name takes the route's place in the status line, whose symbol and
    details still say the route. **Menu Bar** (`togglePeekMenuBar`) and **Full Desktop** are tiles
    with the rest: rows of their own above the tiles made the panel's top four kinds of control
    deep. Empty or missing apps display
    `AppModeStatusCard` with **Reopen** and **Full Desktop**.
  - **Pinned Apps** (`PinnedAppsCatalog` in `Shared/PinnedAppsCatalog.swift`, `PinnedAppsStore`)
    store pins in their own `pinned-apps.json` (<= 1 MB, max 64 pins) and strictly validated
    `pinned-icons/<id>.png` (<= 2 MB, real PNG 16–1024 px, thumbnail decode verified, preserving
    the last valid icon if an upgrade fails) inside the App Group (with local Application Support
    fallback). Pin from the Apps rail or Session Panel only when the host supports `apps` and
    `appMode`. Pins migrate across `DeviceStore` iCloud merges keeping each pin's `id` UUID and are
    never pruned after a failed catalog decode or debug read-only override. Pins appear on iOS/iPadOS
    in a small Dock above the computers, Home Screen Quick Actions (up to 4, cold and warm via
    `MainWindowSceneDelegate`), `PinnedAppWidget` (`.systemSmall` and `.systemMedium`),
    `OpenMacAppIntent` (`VantageShortcuts`), and `AddAppToHomeScreenSheet`. Deep links
    (`vantage://app/<pinUUID>`) only accept already-pinned UUIDs and stay behind App Lock.
    The Dock (`pinnedAppsDock` in `DeviceListScreen`) is icons alone: the name is in the touch-and-hold
    menu, the large content viewer and VoiceOver, a pin without its icon yet shows its first letter,
    and a line parts the pins of different computers. The sheet and the widget name the computer only
    when pins span several (`spanSeveralComputers`), and always for VoiceOver.
    A macOS icon carries a clear margin of about 10% a side, so every view draws pins through
    `MacAppIcon`, whose `MacAppIconArtwork` (both in `Shared/`) finds the tile by its alpha and crops
    to it; a free-form older icon is drawn whole. Save in `AddAppToHomeScreenSheet` exports
    `MacAppIconArtwork.homeScreenPNG`, an opaque 1024 px square with its corners filled, because iOS
    rounds a Home Screen icon itself. The stored PNG stays as the Mac sent it. Opened in a session,
    the sheet asks again for a stored icon under 256 px (`requestSharpPinIcon`) and holds Save for at
    most three seconds.
    DEBUG launch flag: `-VantageAutoConnectApp <bundleID>` launches directly into App Mode.
