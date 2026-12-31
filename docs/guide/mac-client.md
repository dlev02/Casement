# The native Mac client

Part of the project guide; [`CLAUDE.md`](../../CLAUDE.md) has the naming, layout and repo rules this assumes.

**Open a Window…** is available on a Mac in the device list and Get Info, and in File (⌃⌥⌘O).
`MacWindowLaunch` uses `NSWorkspace` to open another instance of the same signed app for a paired
computer. A short-lived ticket in the app's sandbox names a device UUID and the parent process.
Launch Services hands back the pid that must consume it. The child checks the parent bundle and
expiry. The first unlock precedes any connection. Each such instance owns its keyboard focus,
badged Dock icon, ⌘Tab entry and file transfers. Its saved device list is read-only. The picker
has a different scene ID so its frame doesn't replace the list's. Unpaired Macs and failed launches
use a separate SwiftUI window in the original process. The operating system still names the
application Casement. The picker puts search, Refresh (⌘R) and Open (Return) in the toolbar.
During live single-window viewing the picture fills the local window. Its title bar and
traffic lights belong to the remote app. Move to the bottom edge for session controls.
Drag the computer name there to move the local window. Disconnect leaves the remote app open.
Pausing, locking or leaving live viewing restores the local window controls.

A resizable selection reports the content size when the person finishes a live resize.
Stream-config changes, Actual Size and full screen don't send a resize back. The Mac window
keeps system window and app shortcuts local. ⌘V with a file URL sends a file on the computer's
file channel. App Audio starts off for every window session. See [the window decision](../adr/0008-individual-windows-and-browser-links.md).

Settings → General → Appearance uses one AppKit override for all windows in this process.
Automatic clears it so macOS controls the appearance again.

## macOS client

The `Vantage` target also builds a native, sandboxed Mac app (`Vantage/Mac/`, plus `#if os(macOS)`
branches). `ContentView` is iOS/visionOS only; the Mac starts at `MacRootView`.

- **Windows** (`VantageApp.swift`): `Window("Casement", id: "main")` holds the device list, one
  only, so ⌘N means Add Mac…; `.defaultLaunchBehavior(.presented)` so it's there at every launch
  (stale saved window state once opened the app with no window at all), and it takes every link
  and opened file (`handlesExternalEvents(matching: ["*"])`). Each Mac connects in its own
  `WindowGroup(id: "session", for: UUID.self)` window (`SessionWindow`: `.commandsRemoved()`,
  restoration off, `handlesExternalEvents(matching: [])` so a link never opens an empty one).
  `MacAppDelegate`: closing the last window doesn't quit (sessions and files outlive the list),
  the Dock icon brings the list back, becoming active opens a pending connection and retries
  files, and launch starts `MacTransferActivity`. `Settings { MacSettingsView }` and
  `Window("Casement Help", id: "help")`.
- **Device list** (`MacRootView`): `NavigationSplitView`, sidebar `List(selection:)` of
  `MacSidebarRow` (a `Label`, so the symbol turns white on a selected row; `AvailabilityLabel`
  drops its orange on the accent fill via `backgroundProminence`; `DeviceTransferBadge`; drops go
  through `FileDropDelegate`), `.contextMenu(forSelectionType:primaryAction:)` so double-click and
  Return connect. Detail `MacDeviceDetail`: Connect (`.borderedProminent`, default action), Send
  Files…, Transfers…, Edit…, Log In… (with Screen Sharing; the tooltip and VoiceOver say so) as
  `.bordered` buttons of the same large size, Play Mac/PC Audio, Fit Display / Virtual Display, Curtain (`macDetail.curtain`, `DeviceStore.setCurtain`, 2026-11-29), Quality, what's saved; empty, it says only "Select a Computer". Selection is
  `@SceneStorage`. This Mac itself is never listed (`ThisMac.isSavedDevice`: its own tailnet
  address or MagicDNS name, or its computer or local host name, as host, private address or name;
  never loopback, so `-VantageSeedHost 127.0.0.1:…` hosts still show, and never with
  `-VantageAllowSelfControl 1`), though its entry stays in `DeviceStore` and keeps syncing: an
  iPhone or iPad that added it brought it here through iCloud, where it said "Needs pairing" and
  Connect showed the Mac to itself (2026-12-02). The same filter keeps it out of the selection,
  the availability checks, the empty state, where opened files go (`MacWindowRouter`) and Connect
  When Casement Opens. Availability checks run while the list is open (none at all, not "Checking…",
  while Settings › Connection turns them off). `DeviceActions` (in `DeviceListScreen.swift`) holds
  every sheet, picker, and confirmation the list can raise, shared by the iOS list and the Mac
  (`DeviceActions.shared`, so the menu bar reaches it from a session window); `DeviceMenu`,
  `AddDeviceMenu`, `DeviceSortPicker`, `DeviceListEmptyState`, `TailscaleBanner` are shared too.
  The context menu's Get Info opens the shared Info sheet (Send Files and Check Connection as round
  actions; no Connect, which the sidebar and detail do), the detail header shows the computer's
  last screen once it has one and what it is (`SavedDevice.kindName`) instead of its address, and Connect When Casement Opens asks `PendingConnection` once from
  the list's `.task` ([client.md](client.md)). Built unsigned only so far: not yet looked at in a
  signed Mac build.
- **First launch** (`firstRunPresentation` on `MacRootView`): the same greeting, welcome and
  steps as iOS ([client.md](client.md), First launch) in a 560 × 700 sheet on the main window,
  which can't be swiped away (Later closes it); Connect opens the session window through
  `MacWindowRouter`. Help › Set Up a Computer… and the empty detail pane reopen the steps as a
  sheet. Built unsigned only; never run (an unsigned Mac client reads the installed app's
  Keychain), so it still needs a look in a signed build.
- **Routing** (`MacWindowRouter`): holds an `openWindow` from the first window root (the list
  hands it over in its `.task`, before the root's `onAppear`), so Siri/Shortcuts/Spotlight
  (`PendingConnection`), `vantage://` links, and files opened in Vantage reach a session even with
  no window watching. Every Mac window root goes through `macWindowRoot()`: store, Tailscale state
  (`MacApp`; Settings and sessions are scenes of their own and `ConnectionSettings` crashes
  without it), appearance, the lock curtain, and the pending-connection watch.
- **Menu bar** (`MacCommands`): File › Add Mac… ⌘N, Add from Tailscale… ⇧⌘N, Connect to ⟨Mac⟩ ⌘O,
  Send Files…; Session (Send Keyboard Shortcuts to Mac ⌃⌥⌘K, View Only, Mac Audio ⌃⌥⌘A, Curtain ⌃⌥⌘B,
  Fit Display / Virtual Display, Quality ▸, Connection ⌃⌥⌘I, Dictate
  ⌃⌥⌘D (Stop Dictating / Resume Dictating by state), Dictation History…, Send Files… ⌃⌥⌘U, Transfers… ⌃⌥⌘T, Clipboard ▸ (Send Clipboard ⌃⌥⌘V), Type Password ⌃⌥⌘P, Mac ▸
  Spotlight/Mission Control/Application Windows/Show Desktop/App Switcher (⌘Tab)/Sleep Display/Lock
  (PC ▸ Start/Search/Task View/Switch Apps/Show Desktop/Task Manager/… for a PC)
  Screen/Wake Display, Customize Control Strip…, Disconnect ⌃⌥⌘W); View adds Hide/Show Control Strip ⌃⌥⌘C,
  Actual Size ⌃⌥⌘0, Full Screen ⌃⌥⌘F, Sort Macs By; Help › Casement Help, Set Up a Computer…, What's New, Report a Problem…. Session shortcuts all
  hold ⌃⌥⌘, the one chord a capturing session leaves to Vantage. Items read
  `@FocusedValue(\.screenSession)`, the front window's `ScreenSessionModel` (published with
  `focusedSceneValue`, since its AppKit view holds focus; the Session and View items are `View`s
  of their own, `SessionMenuItems` and `SessionViewItems`, so they follow the model's state),
  `\.sessionWindowShape` (Actual Size, Full Screen) and `\.selectedMac` (the list); they're
  dimmed when they don't apply, never hidden. `SidebarCommands`, `ToolbarCommands`.
- **Session window**: `WindowAspectMatcher` (macOS) resets `contentAspectRatio` for the current
  width on every resize, with the toolbar's height added (the ratio covers the content view under
  the toolbar); the first time a display is known it fits the window to the display point for
  point, or as large as `visibleFrame` allows. While Fit Display / Virtual Display is active on a
  host that supports it (`fitsViewport`), `WindowAspectMatcher` leaves the window freely resizable
  (`resizeIncrements = 1×1`) and skips auto-refitting so the user can reshape the window and let
  the host match it (a PC with discrete modes may letterbox in windowed mode; View › Actual Size
  `⌃⌥⌘0` snaps to the chosen mode on demand). Full screen uses
  `.windowToolbarFullScreenVisibility(.onHover)` so the toolbar stays hidden until hovered, the
  picture fills the Mac's screen edge to edge, and a 16:10 MacBook's viewport isn't squeezed toward
  16:9 by a permanent top bar. `SessionWindowShape`
  provides Actual Size and Full Screen. Title = the Mac's name, subtitle "W × H · View Only".
  Toolbar: View Only, Send Keyboard Shortcuts, a Mac menu (the shortcuts including App Switcher
  ⌘Tab, Sleep Display, Lock Mac), Send Files, Disconnect (`session.toolbar.disconnect`). The layout
  publishes its `ScreenSessionModel` and `SessionWindowShape` as focused scene values. It suspends
  on `NSWorkspace.willSleep` and retries on `didWake`, never on scene background.
- **Input** (`RemoteInteractionNSView`): hosts `video.displayLayer` (flipped, layer-backed,
  `acceptsFirstMouse` false) and overrides the raw mouse, drag and `scrollWheel` methods on
  purpose: recognizers don't give per-button downs, ups and drags, `clickCount`, or scroll
  phases. Pointing is always absolute through `PointerMapping`; drags that leave the view keep
  arriving and pin to the Mac's edge. Buttons 2/3/4 are middle, back and forward (or the shortcut
  Settings › Controls › Mouse gives them, see Mouse buttons in [input.md](input.md)), and ⌃-click
  stays a left click with ⌃. `mouseMoved` is skipped while the point hit-tests to a SwiftUI
  overlay; the cursor is blank over the picture only while input is on.
  `NSTextInputClient.insertText` types Character Viewer and emoji text; `keyDown` never calls
  `interpretKeyEvents`. `sendsInput` = connected, not View Only, and not `AppLock.shared.isLocked`.
  DEBUG: `-VantagePointerProbe 1` gives `session.pointerProbe`'s value; `-VantageKeyProbe 1` gives
  `session.keyProbe`'s label (macOS doesn't report a plain element's value to UI tests), the last
  8 keys sent ("0xc down command").
- **Keyboard** (`KeyboardCapture`; pure `KeyTranslator`, `KeyCapturePolicy`): a local `NSEvent`
  monitor sees keys before the menu bar. It acts only when the session window is key, the session
  view has focus and input is on; a text field keeps its typing, and host-stamped events are
  swallowed. Policy: with Send Keyboard Shortcuts on (`MacKeyboardSettings.captureShortcutsKey`,
  the default) everything goes to the Mac except ⌃⌥⌘ chords; off, ⌘Q, ⌘W, ⌘H, ⌥⌘H, ⌘M, ⌘,,
  ⌘`/⇧⌘` and ⌃⌘F stay local, judged on the keys as pressed before any swap. `KeyTranslator`
  sends modifiers as keys of their own, left or right from the device bits; each Caps Lock change
  is one tap, Fn/Globe is never sent, a release or repeat without a press is dropped, and Swap ⌘
  and ⌃ is `swapCommandControlKey`. ⌘V first sends `ClipboardSync.changedPayload()` (the host
  writes it before it reads the ⌘V; see Clipboard). Everything held is released on resign-key,
  app deactivate, window close, capture off, View Only, lock and teardown. In full screen while
  capturing, `presentationOptions` swap auto-hide for `.hideDock`, `.hideMenuBar`,
  `.disableProcessSwitching`; AppKit resets them ~0.1 s after `didEnterFullScreen`, so they're
  re-applied at 0.15, 0.4 and 1 s, and restored on resign-key, capture off, lock or exit.
  **Full screen's way out**: AppKit drops a full-screen toolbar only with the menu bar, so with
  `.hideMenuBar` on the `.onHover` toolbar (6ec674a, 2026-11-20) never came down and nothing
  showed how to leave (Drew, connected to a PC). While `KeyboardCapture.capturesFullScreen`, the
  session view feeds pointer moves to `TopEdgeReveal` (pure; `TopEdgeRevealTests`): the pointer
  resting within 2 pt of the top, within 6 pt of where it stopped, for 0.5 s drops
  `FullScreenExitPill` (the computer's name, Exit Full Screen, Disconnect) at the top centre;
  moving along the edge never counts, input keeps going to the computer until the pill shows,
  and it goes once the pointer is more than 84 pt down, or capture or full screen ends. Entering
  full screen while capturing (or turning capture on there) shows "Press ⌃⌥⌘F to leave full
  screen" for 4 s (`fullScreenNotice`). Without capture (Send Keyboard Shortcuts off, View Only)
  the system's own reveal works as before. Only compiled and laid out offscreen: the dwell in a
  real full-screen session needs a signed build. Tests:
  `KeyTranslatorTests`, `KeyCapturePolicyTests`, `SessionInputUITests` (needs Automation Mode).
- **Scrolling** (`ScrollTranslator`): precise deltas go as `-scrollingDelta`, wheel lines as
  `+scrollingDelta`; the host negates continuous deltas only (`InputInjector.postScroll`), so the
  posted event equals the local one, already corrected for this Mac's natural-scrolling setting
  (the per-Mac Natural Scrolling toggle is hidden on macOS). The Windows host posts with the same
  signs (continuous negated), so a PC scrolls the same way; before 2026-11-22 it gave continuous
  deltas the line signs and a Mac's trackpad scrolled a PC backwards. `NSEventPhase` bits aren't wire
  values: may-begin and stationary are dropped, as is an end or cancel without a began; momentum
  passes through; wheels send whole lines with the fraction carried, and a change of direction
  starts from zero. Test: `ScrollTranslatorTests`.
- **Same Mac**: every host-posted event carries `VantageProtocol.injectedEventMarker` in
  `.eventSourceUserData` (`InputInjector.post`) and the client drops those events
  (`NSEvent.isFromVantageHost`). `ThisMac.isHost` (`Mac/ThisMac.swift`; loopback, a local tailnet address, or the
  host's name equal to this Mac's computer name) shows the "You're viewing this Mac from itself"
  banner and starts in View Only, a safety net now that the list leaves this Mac out (Device list); `-VantageAllowSelfControl 1` keeps input on. DEBUG hosts leave
  the client (`AudioCapture.clientBundleIDs`: `me.drewlevinson.casement`, and the old
  `com.benjaminlevinson.vantage`) out of video capture for a loopback peer. Test:
  `InjectedEventMarkerTests`.
- **Settings** (`MacSettingsView`, ⌘,): tabs General (a header with the icon and whether this Mac syncs
  with iCloud, `MacSyncHeader`, then appearance), Controls, Dictation (`DictationSettings`, the same page as the
  iPad's, 2026-11-29), Connection, Privacy &
  Security (`hand.raised`), each a grouped form in its own `NavigationStack`; the last tab is remembered
  (`vantage.mac.settingsTab`, also an argument-domain flag for screenshots). Each tab sizes the
  window to its content (`MacSettingsPage`, 160–620 pt, longer tabs scroll), as Apple's apps do. The
  device list's gear button opens the same five pages as a sheet over the list
  (`MacSettingsSheet`, 2026-11-22: Drew wanted Settings to come up over the window rather than
  as a separate one): a segmented control picks the page, because a Mac `TabView` outside a
  Settings scene puts its tabs in the window's toolbar and a sheet has none; Done or Esc closes
  it. ⌘, and Casement › Settings… still open the Settings window, which works with any window
  in front. Both are the Mac's pages, never the iPad's `SettingsScreen` list (which also hides
  Help & FAQ and About there). The sheet has only been compiled and laid out offscreen: an
  unsigned Mac client can't be run on the development Mac without reading the installed app's Keychain
  identity, so it still needs a look in a signed build. The iPad
  build installed on an Apple silicon Mac ("Designed for iPad", runs from a `Wrapper/` bundle) is
  an iOS app and still shows the iPad screens; `#if os(macOS)` never reaches it. Controls on the Mac:
  Keyboard (`vantage.mac.captureShortcuts`, default on; `vantage.mac.swapCommandControl`, default
  off; `MacKeyboardSettings` has the keys; the switch is "Send Keyboard Shortcuts"), Control Strip (Dictation has its own tab); no touch, trackpad,
  on-screen keyboard, Pencil, or haptics. Privacy & Security says "Require Touch ID", "Require Touch
  ID to Type Passwords" and has the iCloud sync switch (2026-11-22; see iCloud sync in
  [client.md](client.md): a copy without the data protection Keychain keeps secrets on the Mac and
  says so; a signed build syncing real secrets still needs a check). Add Computer hides Natural Scrolling (the Mac's own
  mouse settings apply). Help swaps the touch answers for Mac ones (`HelpScreen.controllingTheMac`).
  About isn't a tab: Casement › About Casement (`CommandGroup(replacing: .appInfo)`) opens
  `Window("About Casement")` (`MacAboutWindow`) showing `AboutScreen`.
- **What's New** (2026-12-21): Help › What's New opens `Window("What's New", id: "whats-new")`
  (`MacWhatsNewWindow`) with the whole update log; Settings has no tab for it. After an update the
  newest release opens once as a sheet on the main window, unless a session window is open (then the
  next launch without one). Return is Continue, Escape closes it. A Mac sheet pushes nothing, so its
  More rows open the What's New, Help and Report a Problem windows. The rest is in
  [client.md](client.md), What's New. Compiled only; not yet looked at in a signed Mac build.
- **Sheets** (`SheetStack`, `UI/SheetStack.swift`, 2026-12-02): a `NavigationStack` in a Mac sheet
  keeps room for a Back button even at its root, which pushed every sheet's title about 18 pt in
  past the form below it. Add Computer, Edit Computer, Add from Tailscale (once signed in; the
  sign-in steps still push), Info, Cover, Transfers, Customize Control Strip, Report a Problem,
  Dictation History, the password prompt and the shortcut editor use `SheetStack` instead: on the
  Mac a header of its own (`MacSheetHeader`, `.title3` semibold, 30 pt in to line up with a grouped
  form's section headers, what acts on the whole sheet such as Refresh or Send Files… on its
  trailing edge, over the cards' edge) and no navigation stack; on iPhone, iPad and Vision Pro the
  same `NavigationStack` as before. Cancel, Done, Save and Clear stay `.cancellationAction`,
  `.confirmationAction` and `.destructiveAction` toolbar items, which macOS puts in the sheet's
  footer; a `.primaryAction` item vanishes from a Mac sheet without a navigation stack, so header
  actions go in the header, never the toolbar. A Mac sheet pushes nothing: Add Computer's Control
  Strip row (Customize…), its Edit Default Layout…, and Report a Problem's Show Report… open
  sheets of their own. Checked by rendering sheets offscreen in a throwaway app; not yet looked at
  in a signed Mac build.
- **Mac look** (HIG pass, 2026-09-30): words that name a gesture use `LocalDevice.tap` ("click" on
  the Mac) and `LocalDevice.this`; "this Mac" always means the local machine, so the remote one is
  named (`device.name`, `HostNoun`). Buttons sitting on a glass card (dictation panel, screen
  note, pairing prompt, connection overlay) use `.onCard`/`.onCardProminent` (`PlatformGlass.swift`:
  bordered on the Mac and visionOS, glass on iOS), never glass on glass. The same goes for
  buttons in a window's own content (2026-11-22, Drew: "a little too much liquid glass"): the
  detail pane's row, the empty list's Add buttons, an empty Transfers sheet’s Send Files…, Try
  Again in the Tailscale sheet and the lock's Unlock are standard bordered push buttons on the
  Mac, one prominent per screen. Glass stays on what floats over the picture (the control
  strip, notices, the dictation panel) and on the system's own toolbar and sidebar. On the Mac the strip's
  buttons are 36 pt with a hover highlight and plain (not interactive) glass; every strip button
  has a `.help` tag. The detail pane has one large prominent button (Connect); the sidebar's
  Tailscale banner is a flat fill, not glass. View has one full-screen item: `VantageApp.init`
  registers `NSFullScreenMenuItemEverywhere = false` (the app delegate is too late) and ours reads
  Enter/Exit Full Screen from `SessionWindowShape.isFullScreen`. ⌫ in the sidebar removes the
  selected Mac (`.onDeleteCommand`, same confirmation as the menu's Remove).
  Accessibility on every platform: the remote picture is one element, "Screen of ⟨name⟩"
  (`.allowsDirectInteraction` on iOS so VoiceOver users' touches reach the host; a group on the
  Mac); banners (host status, Mac audio, password sent, reconnecting, pairing errors) are combined
  and announced; content behind the Mac's lock curtain is hidden from VoiceOver.
- **App lock**: `AppLock.shared` locks on `com.apple.screenIsLocked`, display sleep, system sleep,
  and a fast-user switch away, and asks again when `com.apple.screenIsUnlocked` arrives with Vantage
  in front or when it next becomes active. `appLockCurtain()` lays `LockOverlay` over every Mac
  window root and every device-list sheet (sheets are windows of their own); the views stay
  alive, so sessions stay connected. Never swap a Mac window's view for the lock: that
  disconnects the session. The session's input capture must also ignore input while locked.
- **Control strip**: Hide Control Strip persists for desktop sessions (`vantage.mac.controlsHidden`).
  Individual windows always hide it and leave that preference alone. Settings → Controls → Control Strip
  replaces Start Collapsed with **Collapse Automatically** (default on): Live Mic folds the strip
  once and omits Dictate in the compact pill; stopping leaves it folded. Hardware input
  never folds it on Mac. **Layout** there, and in the Session menu and the strip's right-click menu, runs it
  as rows (the default) or a column (Vertical control strip in `client.md`). Up to two shortcuts marked Keep When Collapsed stay in strip order. The Mac's default is `ControlStripLayout.macStandard`
  (Start, Spotlight, Mission Control, Application Windows, Show Desktop, Task Manager, Type Password, Clipboard,
  Dictate; `platformStandard` picks it). `StripItem.unavailableHere` (`.keyboard` on the Mac) is
  skipped by `visibleItems()`/`hiddenItems()`, never removed: a layout synced from an iPad keeps
  its Keyboard button, and editor changes go through `replacingVisible(with:)`, which puts it
  back after the control it followed. The Mac editor reorders by dragging (grip on each row; no
  edit mode) and lets section footers wrap.
- **Clipboard**: the Mac client's `ClipboardSync` wraps `PasteboardSync(pasteboard:)` (injectable,
  NSPasteboard text/RTF/PNG, TIFF→PNG like the host). In the strip and the Session menu,
  Paste from Remote Mac or PC posts just the remote shortcut. Paste from This Mac sends
  the local copy and then posts that shortcut. Send Clipboard transfers the local copy
  alone and keeps ⌃⌥⌘V. The Mac's physical ⌘V still uses paste-through. Reads are on user action
  (`currentPayload()` for Send Clipboard, `changedPayload()` for ⌘V paste-through, which reads
  nothing unless `changeCount` moved), because macOS 15.4+ asks before other programmatic reads. A
  payload equal to the last one synced is never written again while the pasteboard still holds
  it, nor sent again: client and host on one Mac share the pasteboard and would bounce it forever.
  Tests: `ClipboardSyncTests`. Host: `ClipboardBridge` touches the pasteboard only on the main
  thread (poll timer on `.main`; `currentPayload()` hops there from the session actor) and records
  its own write's change count in the same block. Never bring back a "suppress next change" flag:
  it outlived the write and swallowed the user's next copy. `apply` returns only once the write is
  done and `HostSession` awaits it before reading the next message: ⌘V paste-through sends the
  clipboard and then the key on one stream, and a key posted before a large clipboard was written
  pasted the old one. Tests: `HostClipboardTests` (`applyReturnsOnlyOnceTheClipboardIsWritten`). Both hosts keep what a password manager marks as private on the computer
  (`ClipboardBridge.privateMarkers`, `ClipboardFormats.IsPrivate`): it never reaches a client. Neither does
  what Universal Clipboard brought to a Mac (`remoteMarker`): sent back, it replaced newer copies on the
  device it came from.
  **Paste every time** (2026-11-29, both sides): a copy that crossed the wire is written for this
  machine only (`prepareForNewContents(with: .currentHostOnly)` on a Mac, `localOnly` on iOS), since
  Universal Clipboard would hand it on to the person's other devices, the computer it came from
  among them, as a fresh copy that could land late over a newer one; the host's 1.5 s restore after
  a dictation paste is written the same way. Every message goes through
  `ClipboardPayload.fittingTheWire()` (VantageCore, `ClipboardFitTests`) before it's sent: one over
  `Frame.maxPayloadLength` (a 24 MB PNG is 32 MB of base64) made the receiver close the connection,
  and the host sent the same clipboard again as the next session started, so one big copy could
  drop every reconnect; the image goes first, then the rich text. Its no-encode bound counts base64
twice, since `JSONEncoder` writes base64's `/` as `\/` (until 2026-11-29 it counted base64 at its
plain length and let a 20 MB image of 0xFF bytes through as 53 MB of JSON; real PNGs near 24 MB
could cross the limit the same way). The host sends its clipboard once
  per session (`sentInitialClipboard`), not on every capture restart (a wake, a refit, a quality
  change each overwrote what the person had copied on the device since). Each crossing logs its
  kinds and sizes, never content, under the `clipboard` category on both sides (`copied here`,
  `from the device`, `from the computer`, `send`, `paste-through`), so the next "paste didn't work"
  report says which way it failed. The host side is checked by `HostClipboardTests` only (a
  synthetic host has no clipboard); a real Mac host still needs a look. iPhone and iPad: Clipboard
  in [client.md](client.md). The Windows host follows the same rule: Clipboard size in
[windows-host.md](windows-host.md).
- **Audio and dictation**: the host's `AudioCapture` always leaves the client app
  (`AudioCapture.clientBundleIDs`, the new and the old bundle ID) out of the audio filter, so a Mac connected to itself doesn't
  echo. `MacAudioPlayer` on macOS has no audio session: the engine plays straight to the device,
  `AVAudioEngineConfigurationChange` restarts it on a device change, output latency comes from
  `outputNode.presentationLatency`, and output still pauses while dictation's mic is open. Live
  check (makes sound): `VANTAGE_LIVE_MAC_AUDIO=1 xcrun swift test --filter MacAudioPlayerLiveTests`.
  Dictation on macOS stops with what it heard on `AVAudioEngineConfigurationChange` (no
  interruptions there). `Failure.settings` opens `x-apple.systempreferences:…?Privacy_Microphone` /
  `Privacy_SpeechRecognition`. `LocalDevice.noun`/`.this`/`.symbol`/`.settingsApp` name the local
  device ("this Mac" on macOS); the enum cases keep their `iPad` names.
- **Identity, sandbox, files**: the Mac client names itself with `SCDynamicStoreCopyComputerName`
  and `sysctlbyname("hw.model")` (`MacComputer`, cached); never `Host.current()`, which can block
  on DNS. `DeviceCatalog` writes only Application Support on macOS; `CloudSync` looks for
  `Contents/embedded.provisionprofile` on the Mac. Received files go to `~/Downloads`
  (`URL.downloadsDirectory.resolvingSymlinksInPath()`), or DEBUG `-VantageReceiveFolder <path>`,
  and a test runner without the Vantage bundle id gets `$TMPDIR/VantageReceived`, so tests never
  touch the real Downloads. Show uses `NSWorkspace.activateFileViewerSelecting`. Finder drops
  carrying `public.file-url` are sent in place (`send([url], securityScoped: false)`); folders are
  skipped and other drops are still copied. `MacTransferActivity` holds a `.userInitiated`
  activity (no idle sleep) while files move and a `.userInitiatedAllowingIdleSystemSleep` one (no
  App Nap) while a screen session is up, and calls `FileTransferCenter.retryAll()` on
  `NSWorkspace.didWakeNotification`.
- **Shared container**: every checkout's Debug build has the same bundle id, so they share one
  sandbox container (saved Macs, defaults, window state). Test with argument-domain overrides
  (`-vantage.savedDevices '<hex of the JSON array>'`, `-vantage.availabilityChecks NO`,
  `-ApplePersistenceIgnoreState YES`, and `-VantageReadOnlyDevices 1` so a session's bookkeeping
  never saves the overridden list over the real one) rather than editing it, and quit a build with
  `pkill -f <its path>`: `tell application id … to quit` can quit another checkout's copy.
- **UI tests** (`Tests/VantageMacUITests`, target and shared scheme `VantageMacUITests`, which
  also builds `VantageHost`): `MacShellUITests` (connect opens a window of its own, the Session
  menu follows the key window, ⌘, opens Settings) and `SessionInputUITests` (pointer edges in full
  screen, ⌘Q goes to the Mac). The scheme's test pre-action runs `scripts/mac-ui-test-hosts.sh
  start`: the `VantageHost` built beside the tests, from its executable, synthetic, on 47856 and
  47857 (pairing code 246810); the post-action stops them. The tests can't start hosts
  themselves: the macOS UI test runner is sandboxed, so a host it spawns can't listen, and one it
  opens through LaunchServices (by bundle id or `NSWorkspace.openApplication`) loses its
  arguments, which once left argument-less real hosts fighting the live one on 47820.
  `SyntheticHost.address` waits for the listener; `TEST_RUNNER_VANTAGE_TEST_HOST` /
  `TEST_RUNNER_VANTAGE_INPUT_HOST=127.0.0.1:<port>` point a suite at another host. Tests launch
  with `-ApplePersistenceIgnoreState YES` and argument-domain settings, which pin a setting for
  the launch (a settings tab passed that way can't be changed by clicking). A session window
  covers the device list, so a test checks the list's state before connecting rather than trying
  to bring the list back. Needs Automation Mode, approved once by an admin (`automationmodetool
  enable-automationmode-without-authentication`); `scripts/check.sh` only builds them.
