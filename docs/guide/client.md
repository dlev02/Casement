# The iPad, iPhone and Vision Pro client

Part of the project guide; [`CLAUDE.md`](../../CLAUDE.md) has the naming, layout and repo rules this assumes.

- **App lock** (Face ID, Settings → Privacy & Security): on iOS the view tree stays alive while
  locked and `LockCurtain` (in `ContentView.swift`) raises an opaque window above every sheet and
  cover. Never go back to swapping the root view for the lock screen: that dismissed open sheets
  and threw away half-typed input whenever the user switched apps (e.g. copying a Tailscale
  secret from Safari on iPhone). The same goes for the session's full-screen cover: the screen
  session stays connected under the curtain, as on the Mac, and is there when Face ID clears; never
  swap it for `LockOverlay`, which ended the session. visionOS still swaps views. **How soon it locks**:
  `AppLockDelay` (Settings → Privacy & Security → Lock; iOS and visionOS; `vantage.appLockDelay`,
  default 15 minutes), timed from leaving the app on a `ContinuousClock` so sleep counts and changing
  the clock doesn't; locking the device locks it if the app is still running to hear so
  (`watchProtectedData`; a suspended app isn't, so don't promise it in the UI). While away inside the
  delay `isAway` keeps `LockCurtain` up, showing only `LockGlyph`, so the app switcher's snapshot
  never shows a computer's screen. The lock screen is the glyph and an Unlock button naming the
  biometry; the words are VoiceOver's only. `-VantageLockPreview 1` holds the lock screen without
  asking, for screenshots.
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
- **Device list and Settings**: the list's gear opens Settings as a sheet with Done on every
  device (`DeviceActions.showSettings`; `SettingsSheet` on iOS and visionOS, `MacSettingsSheet`
  on the Mac), never a pushed page: Drew wanted the list to stay where it is. The pages push
  inside the sheet's own stack. An empty list shows `DeviceListEmptyState`: the three setup
  steps (install Casement Host, add the computer, pair) with a link to the download, then Add
  from Tailscale… and Add Manually… as two equal bordered buttons, side by side where they fit.
  It is the setup guide for a two-part product, so the steps stay spelled out; buttons in a
  window's content are bordered, not glass (`CODING_STANDARDS.md`). Its picture is
  `ComputerSearchAnimation` (this device, travelling dots, a computer, rings spreading from the
  device; `TimelineView` at 30 fps only while on screen, still under Reduce Motion, one VoiceOver
  element), which Add from Tailscale also shows while it loads the tailnet and while any computer
  is still being checked for Casement Host. "Get Casement Host" has a Send Link `ShareLink` beside
  it (`GetHostLink`, also in Add from Tailscale's footer), and while the empty list, Add from
  Tailscale or Add Computer is up the app publishes an `NSUserActivityTypeBrowsingWeb` activity for
  the download page (`offersHostDownloadThroughHandoff` in `AddComputerViews.swift`, iOS only), so a Mac on the same iCloud
  account offers it in its Dock; the empty list says so in one line. Handoff itself needs two real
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
  no second decoder. Once any computer has a picture every card and row makes room for one (the
  glyph stands in for the rest), and the grid goes two across on a phone (`minimum: 160`). The
  frame is 16:10; a picture more than 20 % off that (a display fitted to an upright phone) shows
  whole over a blur of itself instead of cropped. Over a picture the platform and time are white
  on a top dim. `LastScreenThumbnail` shows the glyph whenever `scenePhase` isn't active, so the
  app switcher never shows a computer's screen even with App Lock off (checked in the simulator's
  switcher). The Mac client shows it in the selected computer's header. Test:
  `LastScreenStoreTests` (off deletes all and writes nothing more; remove deletes one).
- **Info** (`DeviceInfoSheet`, a computer's menu → Info; Get Info on the Mac): read-only, with
  the last screen or glyph, the name and a live availability check, then Address, Route or Last
  Route, Paired, Encryption, Identity (fingerprint, Copy), Synced, Platform, Last Connected, and
  Edit opens the usual sheet over it. Route, Paired's date and Encryption come from
  `ConnectionHistory` (`vantage.connectionHistory`, this device's own: first and last connection
  and whether the last went over the local network, written in
  `ScreenSessionModel.connectionStateChanged`); without it, Paired says what the availability
  check shows. Loopback test hosts read as Tailscale there (DEBUG only). **Check Connection**
  (`ConnectionCheck`) tries every way at once and shows each with a tick, cross or warning and the
  time the TCP connection took to open (one round trip): the local route when Local Network is on
  and the computer is advertising under its key, the saved address through the signed
  availability check (`HostAvailabilityProbe.probe(_ route:…)`, which proves the key), and on a
  Mac Screen Sharing's port 5900 at the saved address and at the home address if saved. Then one
  sentence (`ConnectionCheck.summary`), and a row when Tailscale isn't up on this device. No new
  destinations: only the computer's own addresses.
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
- **Screen session model** (`ScreenSessionModel`, `Vantage/Model`): one `@Observable` object per
  screen session owns the connection (`ClientSession`), the picture (`VideoStreamController`),
  `InputController`, `DictationController` and `MacAudioPlayer`, and wires them together once
  (`wire()`). It reads the saved computer's choices through `ScreenSessionStore` (`DeviceStore`
  conforms; sound, Curtain, Fit Display / Virtual Display, Quality, Natural Scrolling, ⌘ as Ctrl, control strip), reacts to the connection
  in one place (`watch`, built on `Observations`: a lost connection resets the first frame,
  dictation and sound; connecting records the platform and host identity; a refused Curtain clears
  the saved choice and says why), owns the notices that clear themselves (`TimedNotice`: received
  file, sound, Wake), the 250 ms feedback loop and the 400 ms viewport debounce, Type Password's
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
  written back on change, never `@AppStorage` (an `@AppStorage` strip can't move during a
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
- **Control strip motion** (`ControlStrip`, `ToolbarPlacement` in `SessionPreferences.swift`): the
  pill and the full strip share one glass surface that resizes; don't go back to two
  `glassEffectID` shapes, which swapped in a single frame instead of morphing. Dragging uses
  plain `@State` offset settled in the same spring as the corner change; the corner is the
  quadrant the strip's centre is thrown into, with a mostly-horizontal (or vertical) throw
  moving only along that axis. The strip moves with the finger, so a drag started on a button
  would also "tap" it on release: every strip button goes through `StripTapGuard`, and the mic
  cancels the dictation it began once the finger travels. Covered by `ToolbarDockTests` and
  `SessionUITests.testToolbarThrowsLandInTheIntendedCorner`.
- **Control strip layout** (`ControlStripLayout.swift`, `ControlStripEditor.swift`): the strip
  renders a `ControlStripLayout` (ordered `StripItem`s; each case carries label, symbol, detail,
  category) followed by the always-present session menu and collapse button. Separators go
  wherever the category changes; narrow widths wrap via `ViewThatFits` into 2–5 rows cut at those
  boundaries (`ControlStripLayout.rows`, most even split). The pill shows Dictate/Keyboard only if
  the layout has them. Default layout: `@AppStorage("vantage.controlStrip")` (JSON array via
  `RawRepresentable`); per Mac: `SavedDevice.controlStrip` (nil = default), set through
  `DeviceStore.setControlStrip`, which bumps `updatedAt` so it syncs with the list. Decoding drops
  unknown raw values and repeats, so a new case needs only its `StripItem` rows and a button in
  `ControlStrip.itemView`. The editor (live scaled preview, reorder, add/remove, reset) opens from
  Settings → Controls → Customize Control Strip (default), the Edit Computer sheet's Controls row (saved
  with the sheet), and the session menu's Customize Control Strip… (writes the store live; the strip
  behind follows). Disconnect (`session.toolbar.disconnect`) is a standard item: immediate, no
  confirmation. VoiceOver reads an editor row as the control's name (label) and what it sends
  (value): the system reorder handle is named after the row's label ("Reorder Escape"), so a
  description folded into the label made it "Reorder Escape, Esc key" on iOS 27. Tests:
  `ControlStripLayoutTests`, `SessionUITests.testDisconnectButtonReturnsToDeviceList`,
  `testCustomizeControlsFromTheSession`, `testControlStripEditorScreens`.
- **Session menu** (`ControlStrip.sessionMenu`): `fullMenu` where both size classes are regular (iPad), `shortMenu` wherever either is compact (a phone), because a phone in landscape shows about seven rows and the full menu has over twenty: Touch, Mac/PC Audio, Curtain, Files & Clipboard ▸ (Dictation History… sits here, after Send Clipboard, while the history is on), Mac/PC ▸ (includes Fit Display / Virtual Display on compact), Controls ▸, Disconnect. The rows are shared (`fullMenu` places Fit Display / Virtual Display and Quality right under Audio and Curtain; compact puts Quality in the Mac/PC submenu).
- **Connection card** (`ConnectionCard`, `ConnectionDetails`/`ConnectionMeter` in
  `Model/ConnectionDetails.swift`, 2026-11-23): the session menu's Connection item
  (`session.menu.connection`; full menu under Quality, the phone's short menu in the Mac/PC
  submenu; the Mac's Session › Connection ⌃⌥⌘I; not in Trackpad & Keyboard) shows a glass card in
  the corner across from the control strip (top right while the strip is hidden, in tabletop and
  on visionOS), and the same item or the card's close button hides it. An iPhone held upright
  (compact width, regular height) gets a short sheet instead (330 pt detent, background
  interaction on). Only what the device measures or knows: round trip (the 250 ms ping loop's
  mean per second, with a 30 s sparkline), route and the address the connection resolved
  (`ClientSession.route`, `remoteAddress`), the decoded picture's pixels
  (`VideoStreamController.pictureSize`), codec, frames and bits received per second, frames this
  device couldn't use, quality and the platform. No host version (`Challenge.hostVersion` is
  always "1.0") and no decode time (`lastDecodeMillis` times the hand-off to the renderer, not
  the decode). The meter runs, and the model publishes, only while the card is open. Checked on
  the iPad simulator against the Windows synthetic host (both strip corners, light and dark); the
  iPhone sheet couldn't be opened by automation (the short menu's submenus dismiss on a synthetic
  tap) and still needs a look.
- **Quality** (`SavedDevice.quality`, nil = Balanced; `QualityPreset.offered`, `label`, `summary` in `StripActions.swift`): Fluid (`motion`), Balanced (`auto`), Sharp Text (`text`), picked in the session menu (`qualityPicker`, `session.menu.quality`), the Mac's Session menu and device pane, and the Edit sheet (whose footer says what the choice trades). A change mid-session applies to the running stream without a restart; what each does on the host is in [connection.md](connection.md). One opening of the full menu on an iPhone ignored every swipe, showing a row highlight and a dimmed menu instead of scrolling (9 of 9 gestures; not reproducible on demand, cause unknown). `SessionUITests` that reach menu rows directly expect `fullMenu`, so run them on an iPad.
- **Trackpad & Keyboard** (`DeviceActions.inputOnlyDevice` → `RemoteSessionScreen(inputOnly:)` →
  `ScreenSessionModel.isInputOnly`): an input-only session laid out as `TabletopDeck` full screen,
  live as soon as it connects (no picture to wait for). Input rules in [input.md](input.md). A deck
  that fills the screen (`TabletopDeck(fillsScreen:)`, here and on an external display) stacks the
  keys in the bottom third under the trackpad on a phone held upright, offers only Trackpad or
  Keyboard (a quick switch) where the vertical size class is compact, hides the keys and the switch
  while a hardware keyboard is connected (`ConnectedInputDevices`, GameController's connect
  notifications), and reads a mouse (`DeckMouse`, see Pointer lock in input.md). Its keys print ⌫
  and ⇪ when narrower than 56 pt.
- **Session cover** (`SessionCover.swift`, 2026-11-29): on iPhone and iPad the screen session and
  Trackpad & Keyboard are presented from UIKit (`.sessionCover(item:)` →
  `SessionHostingController`), not SwiftUI's `fullScreenCover`, because pointer lock is decided by
  the topmost full-screen controller and SwiftUI's cover never asks its content. The controller
  asks for the lock only while `PointerLockRequest` says this device is a trackpad and keyboard with
  nothing to point at. Sheets, alerts and menus inside the session present from it as before;
  `scenePhase` is passed in from the list's scene; `dismiss` doesn't reliably close a
  UIKit-presented controller, so the layout also calls `closeSessionCover` when the session ends. A
  session chosen before the list is on screen (a launch with `-VantageAutoConnect`, a widget) waits
  in `pending` until the anchor appears; presenting clears it, or the stale request re-opened the
  session the moment Disconnect closed it. `SessionUITests.testDisconnectButtonReturnsToDeviceList`
  covers the close.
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
  `LockCurtain` sets `ExternalDisplay.isCovered`, which shows only `LockGlyph` there. Checked on
  the iPhone simulator with its pretend display ([testing.md](testing.md)): picture moves and fits
  1920 × 1080, the deck sends pointer moves and keys, unplugging brings the picture back, App Lock
  covers it. Needs a device: a real cable and AirPlay (latency), iOS 26, an iPad mirroring and one
  in Stage Manager, and a display that changes mode while connected.
- **Settings → Controls** (`TouchSettings.swift`, `ControlPictures.swift`): Touch (Direct or
  Trackpad) and Touch and Hold (Drag or Secondary Click) are chosen from small phone pictures
  (`PictureChoice`, like the system's Light and Dark), each one `Canvas` on a 30 fps
  `TimelineView` that pauses outside the active scene and shows a still under Reduce Motion; a
  `List` drops off-screen rows, so they cost nothing there. Tracking Speed and Scrolling Speed are
  `SpeedSlider`s (tortoise and hare, no step: a stepped slider draws its stops as ticks). Natural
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
  (`GeometryProxy.reservedRegions(kind: .division)`, measured on the full-screen black background;
  the geometry callback fires on fold, so no hinge is read): the picture above, the strip plus
  `TabletopDeckMode` (trackpad, default; keyboard; both) below, a switch beside the strip, and
  Settings → Controls → Folded Like a Laptop (`vantage.tabletopLayout`, `vantage.tabletopDeck`).
  The viewport becomes the upper half, so a Virtual Display Mac fills it. `TrackpadSurface` is a
  `RemoteInteractionView` with no display layer (always relative, never sets `viewSize`). On the
  27.1 Duo simulator each half is about 669 × 455 pt; AXe taps don't reach it, the simulator
  tool's tap does.
- **Haptics** (`Model/Haptic.swift` names the moments, `UI/Haptics.swift` plays them; iPhone
  only): call sites name what happened, never how it feels — `.latch`/`.unlatch` (a sticky
  modifier you tapped; one a key press clears stays quiet), `.start`/`.stop` (dictation's mic),
  `.snap` (the strip lands in a corner), `.press` (a long press grabs or clicks), `.secondaryClick`
  (two/three-finger tap), `.success`/`.warning`/`.error` (outcomes out of sight: reconnected, a
  dropped session via `ConnectionHaptics`, password typed through Screen Sharing, rejected
  pairing code, dictation failed). In a view use `.haptic(_:trigger:)` or `.haptic(trigger:) { old,
  new in Haptic? }` (SwiftUI `sensoryFeedback`); from a callback `Haptics.play(_:)` (e.g. a file
  received or sent: `Haptics.play(.success)`, a transfer failing: `.error`); from a UIKit view
  `ViewHaptics` (location-aware, `prepare()` on touch down). Never for pointer motion, scrolling,
  typing, plain taps/clicks, or real mouse/trackpad clicks. Settings → Controls → Haptics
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
  embedded provisioning profile carries `com.apple.developer.ubiquity-kvstore-identifier`
  (`$(TeamIdentifierPrefix)$(CFBundleIdentifier)`, in both client entitlements files; iCloud is
  enabled on the client's App ID). A build without a profile (the simulator, or another team's
  copy) reports `notEntitled` and keeps the list local. Sync is on by default: `DeviceStore.init`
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
