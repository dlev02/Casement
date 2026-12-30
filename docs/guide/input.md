# Input: pointer, touch, keyboard and passwords

On iPhone and iPad, **Collapse Automatically** responds to the first mapped non-modifier key
forwarded from the picture or indirect pointer activity with a connected keyboard. Modifier
downs alone can precede a local shortcut such as Select Text. Connecting devices, finger taps
and Pencil hover never count. The [session rules](client.md) also cover Live Mic and manual expansion.

Part of the project guide; [`CLAUDE.md`](../../CLAUDE.md) has the naming, layout and repo rules this assumes.

**A selected window** uses `WindowInputTarget`. Match one unambiguous live Accessibility window
to its process and capture bounds. Verify focus for keys and check the hit window for pointer
events, then post to that process. The desktop injector and virtual HID are off this path. Failure
to match leaves the picture View Only. App switching and closing the local Mac window stay local.
Browser guests have no native input protocol. The Mac may authorize Accessibility presses on
enabled buttons, links, checkboxes and radio buttons inside the chosen foreground window. Recheck
the grant and target after any Accessibility call that can block.

- **Software keyboard**: `SoftwareKeyboardMode` (Unicode Text or Keystrokes). Keystrokes maps
  characters through `CharacterKeyMap` (US layout) to real key events; unmapped characters fall
  back to Unicode text. Held ⌘/⌥/⌃ from the control strip always route through keystrokes.
  `RemoteKeyboardView` conforms to `UITextInput` over a sentinel-prefixed UTF-16 buffer
  (`SoftwareKeyboardBuffer`, `SoftwareKeyboardBufferTests`) so multistage IME composition
  (Japanese, Chinese, Korean, dead keys) and third-party keyboards compose locally and forward
  committed text once confirmed while Backspace still reaches the computer on an empty buffer.
  Edits go out once per main-thread turn as their net change (`emit`,
  `SoftwareKeyboardBuffer.endTurn`). A third-party keyboard may type its kana as plain text and convert
  by deleting them and inserting the candidate in one go; on a custom `UITextInput` view (not a
  `UITextView`) UIKit then plays each delete as "select two characters, delete, type the first one
  back", and the last one takes the sentinel and types *it* back. Sent as they came, those calls
  typed a real space and mixed Backspaces with text (#57, Simeji's 「き 今日」). A returning sentinel
  is dropped (`sentinelOwed`, only in the turn that deleted it), and a character deleted and typed
  back is never sent: the computer's caret may have moved to another field since. Known gap: the sentinel is in
  `documentContextBeforeInput`, so a keyboard that deletes that many characters sends one Backspace too
  many, and one that types the whole context back types a space.
- **Input routing** (`RemoteInteractionView`): finger and Pencil gestures go through gesture
  recognizers restricted by `allowedTouchTypes`; trackpad/mouse input goes through
  `touchesBegan/Moved/Ended`, diffing `UIEvent.buttonMask` so right- and middle-button drags work.
  Indirect pointers and the Pencil always position absolutely regardless of the touch mode; the
  touch mode only governs fingers. Wheel/trackpad scrolling uses two dedicated pan recognizers
  (continuous vs discrete) — never put `allowedScrollTypesMask` back on the movement pan, it turns
  scrolling into pointer motion. A flick's momentum is the host's job (`ScrollMomentum`): the
  iPad ends a scroll with `ended` + momentum `began` + velocity; the host posts `ended` alone, then
  momentum began/continue/end frames decaying 0.998 per ms (UIScrollView's rate) in whole pixels,
  one for each refresh of the display when the device asks for more than 60 fps (also in Sharp Text,
  which sends at most 60) or there is no stream (an input-only session), and 60 a second otherwise
  (`InputSink.setGlideRate`). Not the stream's own rate: capture takes whole refreshes, so 90 steps a
  second on a 120 Hz display would move one picture by one step and the next by two. More steps are
  smaller, but the path and the time stay those of 60.
  It needs ≥ 60 pt/s, stops under 10 pt/s or after 3 s, and the next scroll, a click or
  `releaseAll` ends it (`ScrollMomentumTests`). **Natural Scrolling** stays one per-computer toggle, the
  only inversion the client applies (`SavedDevice.naturalScroll`), but until the person changes it in
  Edit Computer (`naturalScrollChosen`) each connection copies the computer's own setting: a Mac
  host reads `com.apple.swipescrolldirection` (absent = on) per session and sends it as
  `HostCapabilities.naturalScroll` (`DeviceStore.adoptHostNaturalScroll`). A PC sends nothing.
  Whether the iPad's own Trackpad & Mouse setting stacks with it still needs a device check.
  Pencil squeeze/double-tap map to `PencilAction` (Settings → Controls).
  **Mouse buttons** (Settings → Controls → Mouse, 2026-11-23): middle, back and forward each do
  their own click (the default) or send a host shortcut once on the press and nothing on the
  release (`MouseButtonAction`, `vantage.mouseMiddleButton`/`…BackButton`/`…ForwardButton`; pure
  `MouseButtonMapping`, `MouseButtonMappingTests`; `InputController.sendsShortcut(for:isDown:)`
  remembers which presses went out as shortcuts, so a setting changed mid-press can't leave a
  button down). Shortcuts are strip slots resolved per host (Mission Control → Task View, App
  Switcher → Switch Apps on a PC; Start keeps the click on a Mac). Left and right are never
  remapped, nor the three-finger tap's middle click. What each platform delivers: the Mac client
  gets buttons 2, 3, 4 (middle, back, forward) and horizontal wheel deltas; iPadOS gives apps the
  middle button through `buttonMask` but never 4 and 5, which only GameController reports
  (`GCMouse.mouseInput.auxiliaryButtons`, watched by `MouseSideButtons` in
  `RemoteInteractionView` while a session view is on screen; the first is taken as back, the
  second as forward, unverified with a real mouse). A thumb wheel arrives as horizontal scroll
  deltas, which both clients already send. Logitech Options+ remaps only its own Mac's mouse, so
  through Casement the computer always sees a plain middle click unless this setting says otherwise.
  **Three-finger swipes** (iPhone and iPad, where fingers act as a trackpad: Trackpad mode and the
  iPhone Duo's `TrackpadSurface`; never Direct Touch or visionOS): a three-finger pan recognizer
  that `gestureRecognizerShouldBegin` only lets start there and while Settings → Controls →
  Three-Finger Swipes is on (`vantage.threeFingerSwipes`, default on, read by
  `ScreenSessionModel` into `InputController.threeFingerSwipes`). `TrackpadSwipeTracker` (pure,
  `Input/TrackpadSwipe.swift`) turns one drag into at most one swipe: 60 pt along an axis that
  leads the other by 1.6×, so a three-finger tap that slides (still a middle-click: the pan
  beginning is what fails the tap) or a diagonal drag sends nothing. `HostShortcut.forSwipe`
  maps it the way each platform's own trackpad does, the picture following the fingers: left =
  the next Space (⌃→ with Fn, hot key 81) or desktop (Ctrl Win →), right = the previous one (⌃←,
  hot key 79; Ctrl Win ←), up = Mission Control / Task View, down = the app's windows / Show
  Desktop (Win D, what three fingers down does on a Windows touchpad). `InputController.swipe`
  sends it as a chord for `hostPlatform`, which the model keeps current. The view returns
  `editingInteractionConfiguration = .none`, or iPadOS's own three-finger undo, redo and copy
  gestures take the fingers. The recognizer needs real fingers: the simulator has no three-finger
  input, so the gesture itself is unverified until tried on a device.
  **Outside the picture** (2026-11-29; a new install starts in Trackpad, where the whole view is the trackpad and a tap anywhere clicks at the pointer, which is why the final check saw the first session's first tap outside the picture click: in Direct Touch it doesn't, on that build or this one): in Direct Touch (and for the Pencil, and fingers beside a
  connected mouse) a finger that *lands* more than `PointerMapping.touchMargin` (22 pt, about a
  fingertip) outside the drawn picture does nothing: the finger and Pencil recognizers' delegate
  (`gestureRecognizer(_:shouldReceive:)`, `takesTouch(at:)`) refuses the touch, two-finger taps and
  scrolls included. On an upright iPhone the empty area under the picture was a third of the screen
  and every stray tap there clicked the computer's bottom edge, where the Dock is (integration test
  2, bug 1). A drag that began on the picture still follows the finger past the edge, and within the
  margin a touch still lands on the edge (letterbox bars beside an iPad's picture). Trackpad mode, a
  mouse or trackpad pointer, and the Pencil canvas keep the whole view. Checked on the iPhone
  simulator against `--synthetic-text-focus` (taps above, below and beside the picture toggled
  nothing; on it and within the margin they did) upright, with the keyboard up, and on an iPad
  simulator sideways with letterbox bars. Tests: `PointerMappingTests.uprightPhoneIgnoresTouchesAwayFromThePicture`,
  `letterboxBarsKeepAFingertipOfEdge`.
  **Edges**: every absolute position goes through `PointerMapping` (pure, `PointerMappingTests`):
  past or within `edgeSnap` (2 pt) of the picture's edge lands on the Mac's outermost row/column,
  and an edge position within `cornerSnap` (16 pt) of a corner lands in the corner. macOS reveals
  a hidden Dock/menu bar or fires a hot corner only there (one move onto the bottom row shows the
  Dock in ~0.16 s; 3 pt short never does — `LiveDockEdgeTests`, opt-in, real host), and the iPad
  pointer stops 1 pt short of the screen edge. The hover handler uses only `.began`/`.changed`:
  iPadOS ends the hover when the pointer leaves the view or is pushed into a screen edge (it takes
  it for its own Dock/menu bar), and the end reports (0, 0) — following it threw the Mac's pointer
  to the top-left, which is why a Bluetooth mouse couldn't show the Dock. The mapping is computed
  from `InputController.viewSize` + `displayPointSize` on every use (a rect stored at layout time
  kept the default display's shape). Cancelled pans/long presses release in place. UI test:
  `PointerEdgeUITests` (`hover()` to each edge; `-VantagePointerProbe 1` exposes the last Mac
  position as `session.pointerProbe`'s value). **Pointer lock is on only where nothing is under the
  pointer** (2026-11-29): while this device's screen is just the deck (the picture on an external
  display, or Trackpad & Keyboard) `PointerLockRequest` asks, and `SessionHostingController` (the
  session presented from UIKit, see Session cover in [client.md](client.md); SwiftUI's own cover
  never consulted a child's `prefersPointerLocked`) answers `prefersPointerLocked`. iPadOS grants it
  only to a full-screen app, so a Stage Manager window or Slide Over stays unlocked. Never ask for
  it in an ordinary session where the picture is under the pointer: there the hover handler moves
  the computer's pointer to where the iPad's is, and with the lock UIKit stops hovering, so no
  mouse would move it. `scripts/lint.sh` still refuses a literal `prefersPointerLocked = true`.
  While the scene's `pointerLockState.isLocked` (`UIPointerLockState.didChangeNotification`) the
  deck's `TrackpadSurface(readsMouse:)` runs `DeckMouse` → `GameControllerMouse`: `GCMouse` motion
  (`InputController.mouseMoved(by:)`, y turned over by `screenDelta`, accelerated with
  `acceleratedGain`; `moveBy` without a picture, the tracked pointer on the streamed display with
  one, so clicks land where the picture shows it and a PC's local pointer follows), the left, right,
  middle and first two side buttons (`mouseButton`, through `MouseButtonMapping`; every button still
  down is released when reading stops) and the wheel as lines (`mouseScrolled`, Natural Scrolling
  applied); the surface's own wheel recognizers stand down meanwhile (`mouseReadElsewhere`). iPhone
  has no pointer lock: a mouse pairs through AssistiveTouch, and with Perform Touch Gestures off its
  clicks stop being taps, so there the reader runs whenever the deck is on screen (Settings →
  Controls → Mouse → Set Up a Mouse on iPhone). Pure parts: `MouseInputTests`. Unverified without
  hardware: whether iPadOS grants the lock to this presentation, the sign of `GCMouse` deltas and
  wheel values, notch size, and what an iPhone app receives from an AssistiveTouch mouse.
- **System swipes never click** (2026-11-29): swiping up for Home or the app switcher, or down for
  Control Center, starts as an ordinary touch that iOS cancels once it claims it. In Direct touch a
  drag pressed the button as it began and let go on the cancel, so the computer got a click where the
  swipe started (the integration test saw a text field focus). A drag that begins within the top or
  bottom safe-area inset (at least 20 pt) plus 12 pt now holds its press for 250 ms
  (`pendingEdgePress` in `RemoteInteractionView.handlePan`): cancelled before then, nothing is sent;
  a drag that lasts presses where it began and carries on; one that ends sooner presses and lets go
  as a drag. Taps were never affected (a cancelled tap recognizer doesn't fire), nor Trackpad mode
  (a pan presses nothing). `preferredScreenEdgesDeferringSystemGestures` on the session's view
  controller has no effect: the session's UIKit cover never asks its children, so iOS's swipes keep
  priority, which is what's wanted. The simulator can't perform Home by touch (AXe's HID swipe from
  the bottom stays in the app), so the cancel was checked with a throwaway hook that cancelled the
  pan 80 ms in: three swipes from the bottom edge, no click on the synthetic host; an uncancelled
  edge drag and a tap still arrived. Needs a device check on a real iPhone's home swipe.
- **Native Touch (Mac & Windows Touchscreen)**: fingers as real touches (`HostCapabilities.touch`; Settings → Controls → Native Touch,
  `vantage.macTouch`, on; iPhone and iPad only). A Mac host on macOS 27 that can make virtual HID
  devices, or a Windows host with `WindowsTouchInjector` (`CreateSyntheticPointerDevice(PT_TOUCH)` /
  `InjectSyntheticPointerInput`), offers `HostCapabilities.touch`; then, in Direct Touch (or fingers beside a connected
  pointer), fingers skip every finger recognizer (`gestureRecognizer(_:shouldReceive:)` refuses
  `.direct` touches; the Pencil, a mouse and a trackpad keep their paths) and `RemoteInteractionView`
  sends them raw from `touchesBegan`/`Moved`/`Ended`/`Cancelled` as `touchEvent` (kind 126):
  every finger the host has, each with id 0…9 (`FingerTouches`, lowest free id) and phase
  down/move/up/cancel, in display points, plus the held modifiers. On Windows, real `PT_TOUCH`
  injection gives native Windows touch scrolling, inertia, pinch-to-zoom, touch selection handles,
  press-and-hold right-click, and automatic cursor suppression (`CURSOR_SUPPRESSED`). On macOS, the host feeds them to a
  `VirtualTouchscreen` tied to the streamed display (`displayUUID`; made again only when the display
  id changes, with a generation so a late one is dropped; on `InputInjector`'s queue; its event
  service joins the senders the curtain lets through), so macOS's own touch handling applies:
  title bar drags, edge resizing, touch scrolling, pinch, taps on window controls, and **touch and
  hold opens the context menu** (Finder, checked on this Mac: macOS gives a held finger the
  secondary click where nothing in the app claims it, so there's no client-side right-click and
  Touch and Hold, One-Finger Scroll and Scrolling Speed don't apply; Settings → Controls says so
  under the first two while Native Touch is on). The pointer never moves.
  A lifted finger is listed once with its tip clear (never just dropped, or macOS keeps it down);
  a cancelled one also with HID's confidence bit clear, which macOS 27.2 ignores (a cancelled tap
  still clicked in the experiment), so cancels lean on the client: a finger landing in the
  system-swipe strip at the top or bottom is held back 250 ms like `pendingEdgePress` (cancelled
  in that time: nothing sent; lifted sooner: down and up at once), and fingers still down are
  cancelled when the view leaves its window, something comes in front (`somethingCameInFront`) or
  the host stops offering touch. The outside-the-picture rule still applies. `ScreenSessionModel.inputSent`
  treats a finger landing as a press (text-field keyboard, Dictation Undo, the clipboard offer) and
  `InputController.touch` moves the pointer's place there for `PicturePan`. Modifiers on a
  `touchEvent` are held on the virtual keyboard while any finger is down (a sticky ⌘ from the strip).
  The host offers `touch` only where `VirtualTouchscreen.isAvailable` (macOS 27 and the entitlement;
  probed once without activating, so nothing appears), never with `--input-path cgevent`, never for
  input-only sessions or a device on the same Mac (DEBUG `--touch-test` allows loopback; on a
  synthetic host it offers touch and logs `synthetic touch [id:phase@x,y …]`). Not on visionOS, not
  the iPhone Duo trackpad surface, never for a PC. The very first tap after a window appears is
  sometimes ignored by macOS, and window controls don't grow under a finger
  (`authenticated: NO` touchscreen); see virtual-hid.md. Checked: simulator against a synthetic
  host (taps, one-finger drags, pinch, two-finger pan and tap with stable ids, an edge tap held
  then sent, an edge drag iOS took sending nothing, the strip sending nothing, Trackpad mode and the
  switch off unchanged), and simulator over loopback to a profile-signed host on this Mac (tap,
  pinch, title bar drag, edge resize, a tap on Finder's close button, Finder's context menu on a
  hold, the touchscreen made again when the streamed display changed). Not yet: a real iPad, the
  Pencil beside touch, Safari's hold, the curtain up.
- **Touch and Hold** (Settings → Controls, `TouchAndHold`, `vantage.touchAndHold`): a finger held
  0.35 s either picks up (`.drag`, the default and what it always did: Direct Touch presses at the
  finger and follows it; Trackpad, and the deck's trackpad, presses where the pointer is, moves it
  with the finger and lets go on lift, so a hold that never moves is still a click) or right-clicks
  once where the pointer is (`.secondaryClick`). Before 2026-11-29 a hold in Trackpad mode was only
  a click; there was no secondary click on a held finger except on visionOS (pinch and hold, which
  is unchanged). **Direct Touch with a Mouse or Trackpad** (`vantage.directTouchWithPointer`, on):
  while `ConnectedInputDevices.hasPointer` (any `GCMouse`, which includes a Magic Keyboard's
  trackpad), fingers on the picture point directly whatever the touch mode; the deck's trackpad is
  always relative. **One-Finger Scroll in Direct Touch** (`vantage.directTouchOneFingerScroll`, on;
  iPhone and iPad only, never visionOS): in Direct Touch (and for fingers beside a connected
  pointer) a one-finger swipe moves the pointer once to the touch and emits continuous phased scroll
  events + momentum through `InputController.touchScroll(..., directManipulation: true)` instead of dragging with the left button
  (which highlighted items and drew selection boxes in Finder and browsers); `Touch and Hold`
  (`.drag`), Apple Pencil, and turning the switch off still drag, and two-finger scroll still works
  everywhere. One-finger Direct Touch scroll is direct manipulation and always uses sign `-1` so
  content follows your finger regardless of `naturalScroll`; two-finger scroll, indirect trackpad
  scroll and mouse wheels continue applying `InputController.continuousTouchScrollSign` (`naturalScroll ? -1 : 1`).
  **Two-finger scroll in Direct Touch** (2026-11-30) also moves the pointer to the fingers first
  (`handleScroll`, `.began`, only with touches and `pointsAbsolutely`): Mac and PC alike scroll
  whatever is under the pointer, so after a tap on a sidebar the page beside it never moved (found
  on Casement Host for Windows' General page). Trackpad mode and a real trackpad's scroll stay where
  the pointer is. Checked in the iPad simulator against a synthetic host: each swipe's pointer move
  landed under the fingers before its scroll.
  **Trackpad feel**: on-screen Trackpad mode (`InputController.moveRelative`, `!relativeOnly`) uses
  `InputController.defaultTrackpadSensitivity` (`1.8`) with smooth velocity acceleration
  (`InputController.trackpadGain`, `1×` for small steps up to `2.6×` on fast flicks).
  **Two-finger tap right-click and Native Touch delivery**: when `pointsAbsolutely` applies
  outside Native Touch (or in Trackpad mode), `handleTwoFingerTap` moves the pointer to the tap
  location and guards mapping failure so an unmapped tap never right-clicks at a stale pointer
  position. With **Native Touch** active, `RemoteInteractionView` forwards direct touches straight
  into `FingerTouches` as they arrive with no client-side two-finger tap buffer (preserving
  system-edge swipe protection in `FingerTouches` and immediate native touch cadence without
  replayed tap bursts; context menus use native touch-and-hold, sticky `⌃` + tap, or Apple
  Pencil). When a host advertises `HostCapabilities.touchTimestamps`, `touchEvent` appends
  optional trailing timing (`sampleTimeMicros` u64, `sampleAgeMicros` u32 clamped to 500 ms), and
  `VirtualTouchscreen` maps them through `TouchTimestampMapper` into strictly monotonic Mach
  timestamps (backdating capped at 250 ms, projecting intra-gesture deltas so live cadence and
  velocity stay smooth across network jitter, re-anchoring after > 500 ms idle or > 50 ms drift).
  `TouchReportPlanner` deduplicates masked contact IDs per event, ignores `.move` for unknown IDs,
  and emits terminal lifts ahead of new contacts when splitting past `maxContacts` (5), committing
  state transitions only after `IOHIDUserDeviceHandleReportWithTimeStamp` succeeds. If
  `VirtualTouchscreen.make` fails, `InputInjector.updateDisplay` clears `touchDisplayID` so later
  display updates can retry.
  **Pointer hidden in Direct Touch**: on iOS in Direct Touch with no mouse or trackpad connected
  (`ScreenSessionModel.hidesPointer`), the client hides its drawn local cursor (`InputController.hidesLocalCursor`)
  and asks a host advertising `HostCapabilities.cursorVisibility` (both Mac and Windows hosts) for `WindowOptions.showsCursor = false`
  (applied live via `SCStream.updateConfiguration` on macOS or `GraphicsCaptureSession.IsCursorCaptureEnabled` / suppressed `CursorPosition` on Windows without restarting capture). Switching to Trackpad,
  connecting a mouse/trackpad, or hovering an Apple Pencil (with a 1 s linger so strokes don't blink)
  shows the pointer again.
  **Enlarged traffic lights bubble in Direct Touch** (iPhone and iPad, desktop sessions only): when a
  Mac host advertises `HostCapabilities.windowButtons` and the session is in Direct Touch (`touchMode == .direct`,
  never `fingersTouchBesidePointer` in Trackpad mode, never input-only or individual-window sessions),
  the client asks for `WindowOptions.reportWindowButtons = true`. On the host, `WindowAssist` scans up
  to 12 visible layer-0 windows on the captured display on `axQueue` (excluding Curtain windows and
  Casement Host itself), drops buttons occluded by higher-stacked windows, normalizes rects against the
  captured display's global CoreGraphics bounds (handling negative origins, Retina scales, and virtual
  display replacement), and emits opaque session-scoped tokens in `windowButtons` (87) with a 750 ms
  reconciliation loop only while at least one session subscribes. On the client, `RemoteInteractionView`
  claims single-finger touches landing within 14 pt of a cluster's bounding box before gesture
  recognizers or `FingerTouches` (so zero raw contacts or clicks reach macOS),
  opening a Liquid Glass capsule (`TrafficLightsBubble`) offset away from the fingertip with 44×44 pt
  Close, Minimize, and Zoom/Exit Full Screen buttons. A stationary tap leaves the bubble open for a
  second tap; sliding onto a target and releasing performs `windowButtonAction` (88) and dismisses;
  sliding off or tapping outside dismisses cleanly. The host verifies Accessibility permission, window
  identity, display bounds, non-occlusion, and button enablement on `axQueue` before running `AXPress`,
  never falling back to coordinate clicks.
  Settings → Controls → Apple Pencil → **Hover Moves Pointer**
  (`vantage.pencilHoverMovesPointer`, default on) disables Pencil hover tracking (clearing active
  hover and sending stylus leave when flipped off) without affecting Pencil contact, pressure, tilt,
  Squeeze, Double-Tap, or mouse/trackpad hover.
  **Scrolling Speed** (`vantage.scrollSpeed`, ½× to 2× on a log slider, 1× in the
  middle; `ScrollSpeed`): applied in `InputController.scroll`, the one path every client's scrolls
  take (iPhone, iPad, Vision Pro, the Mac's `ScrollTranslator`), to deltas and the flick's velocity;
  away from 1× whole lines and pixels carry their fraction to the next event, because the host
  rounds each scroll (`MouseInputTests`). Each saved computer can also override Tracking Speed and
  Scrolling Speed in Edit Computer → Controls → Speeds (`SavedDevice.trackpadSensitivity` /
  `SavedDevice.scrollSpeed`, nil = follow Settings → Controls). All four are read with the other pointer settings
  (`PointerPreferences`, `ScreenSessionModel.readPreferences`), so a change applies mid-session.
- **First responder** (`RemoteInteractionView.canBecomeFirstResponder`, iOS): the picture takes
  first responder only while a hardware keyboard is connected (`GCKeyboard.coalesced`, and not with
  `-VantageIgnoreHardwareKeyboard 1`), taking it when one connects and letting go when the last one
  goes. Holding it with no keyboard made every system menu in the session leave iOS 27's
  type-to-select key input on it, which raised the software keyboard (client.md, No system menus).
  It needs first responder for nothing else: touches, the pointer, the Pencil and `GCMouse` don't.
- **⌘B, ⌘I, ⌘U, ⌘−, ⇧⌘=, ⌘F, ⌥⌘F, ⌘G, ⇧⌘G, ⌘E, ⌘Comma, ⇧⌘[, ⇧⌘] and ⇧⌘\\** never came to `pressesBegan` in a
  SwiftUI app on an iPad (iPadOS 27; a plain UIKit app gets them), and a simulator doesn't show it. The
  picture registers key commands for them that outrank the system (`RemoteInteractionView.keptShortcuts`);
  the keys then arrive like any other and the commands never fire. UIKit runs a
  command only for a press the view passes on, and on iPadOS 27, not 26, moves ⇧⌘= to ⌘+ on a German
  layout, where + has its own key (simulators). The menus an app can read at run time
  list only ⌘Comma of them, so a new one has to be found by pressing it on an iPad and added there. Tried
  on the iPad and without effect: no target for the edit actions, `UIMainMenuSystem` preferences, removing
  the menus as they are built, and empty SwiftUI command groups.
- **Nothing in front of the session gets its keys** (`SessionKeyboardGate`, 2026-11-29): the
  picture and the software keyboard's catcher (`RemoteKeyboardView`) take first responder only while
  nothing is presented over the session's cover and its window is key (App Lock's curtain takes
  key), and drop and let go of keys that arrive otherwise. Before, the catcher asked again on every
  SwiftUI update while the keyboard was meant to be up, so tapping a field in a pairing link's Add
  Computer brought the session's keyboard and key row back over the sheet and Return reached the
  computer. `SessionHostingController.present` posts `somethingCameInFront`, and the picture lets go
  on the computer of every key it sent down (a ⌘ held as a sheet arrives used to stay down until its
  key-up). UIKit hands first responder back when the sheet closes, so the keyboard returns only if it
  was up. When the person hides the keyboard directly while the session is in front (iPadOS's
  hide-keyboard key or swipe down), `RemoteKeyboardView.resignFirstResponder()` syncs `isPresented`
  back to false (holding `hasPendingDismiss` until the async callback clears it), so the next
  SwiftUI update — tapping Apps or any control on the strip — doesn't call `becomeFirstResponder()`
  and raise the keyboard again; opening the Apps rail, switching apps there, opening App Keys or
  opening the session panel also clears `TextFocusKeyboard`'s pending tap window. Checked on the iPhone simulator against synthetic hosts: the link over the strip's
  keyboard and over one raised by `--synthetic-text-focus` (the Name field edits, the host logs no
  key, Cancel brings the keyboard and key row back, Pair and Connect opens the PC); with a hardware
  keyboard (`xcui key 227 --duration 6` held through the link: ⌘ up logged as the sheet arrived;
  keys typed with it up never reached the host; keys reach it again after Cancel).
- **Select Text holds everything back** (2026-11-30): while the picture is frozen for Select Text
  (client.md), `ScreenSessionModel` drops every message `InputController` sends, after sending
  `releaseAllInput` on the way in; `RemoteInteractionView.isFrozen` takes no touches and gives up first
  responder. ⌃⌥⌘S from a hardware keyboard is Casement's own (`isSelectTextChord`, by key code): S and its
  release never reach the computer, though ⌃⌥⌘ themselves went down before it and are let go by
  `releaseAllInput`.
- **Hardware keyboard modifiers and stale release reconciliation** (`KeyboardModifiers`,
  `RemoteInteractionView`): every pointer, tap, pan, scroll (including discrete mouse wheel),
  long-press, hover, stylus, and touch event uses the modifier flags UIKit reported on that event,
  not stale flags remembered from an earlier key event that iPadOS intercepted (such as ⌘Tab or
  ⌘Space). Before sending those modifiers, `reconcileStaleModifiers(against:)` checks
  `heldKeyUsages` for any HID modifier (`0xE0...0xE7`) no longer set in UIKit's reported flags,
  removes it, and sends a key-up so stuck physical modifiers clear on both Mac and Windows hosts
  without touching `stickyModifiers`. `pressesBegan` processes modifier keys before other keys
  and `pressesEnded` reverses that order; `UIApplication.willResignActiveNotification` and
  `releaseHeldKeys()` always reset `keyboardModifiers` and release remapped keys even when
  `heldKeyUsages` is already empty.
- **⌥Tab and ⌥Space Send ⌘Tab and ⌘Space** (`OptionTabCommand`, `KeyRemap.optionTabSendsCommand`,
  `SavedDevice.optionTabSendsCommand`): opt-in per Mac in Edit Computer (default off; ignored on PCs,
  nil platforms, and the Mac client). On a hardware keyboard, `⌥Tab` presses left ⌘ and holds it
  across repeated `Tab`, `⇧Tab`, Grave, Escape, and arrow keys until Option releases; any unrelated
  key drops synthetic ⌘ immediately and sends Option+key instead. `⌥Space` releases synthetic ⌘ when
  Space comes up so ⌘ never leaks onto later keys while Option remains held. Physical ⌘ held with
  Option prevents synthesizing or releasing physical ⌘; physical left ⌘ pressed or released while
  synthetic ⌘ is held sends nothing, and takes ⌘ over if it is still down when Option comes up. Multiple Option keys are tracked so the
  second Option never leaks while ⌘ is held.
- **Your own shortcuts** (`CustomShortcut`, `ShortcutLibrary`, `ShortcutNotation`, `ShortcutKey` in
  `Model/CustomShortcut.swift`; Settings → Controls → Shortcuts, `ShortcutsSettings`/`ShortcutEditor`
  in `UI/ShortcutsSettings.swift`): a name, an optional SF Symbol, a macOS virtual key code and
  ⌃⌥⇧⌘ (Fn and Caps Lock are never stored; hosts add Fn), and a scope: every app or one bundle id
  (chosen from the built-in apps and `ShortcutLibrary.seenApps`, the last 40 apps an `appList`
  named, kept on the device only). Sent as written through `ScreenSessionModel.send(_:)`
  (`tapChord`), never through ⌘-as-Ctrl, and held strip modifiers clear. **Storage**:
  `vantage.shortcuts` (JSON; modifiers by name; unknown fields, modifiers and whole entries a newer
  build wrote are dropped one by one, `LossyShortcutList`) and `vantage.shortcutsModified`; with
  iCloud sync on, the same JSON goes to the key-value store (`CloudSync`, keys `shortcuts` and
  `shortcutsModified`), the later list winning. **Editor**: Record from a Keyboard (only while one is
  attached; `KeyRecorderView` reads `UIKey` presses through `HIDKeyMap`, or `NSEvent` on the Mac;
  modifier keys alone don't count, a bare Escape stops), or the modifier buttons and a key picker
  (letters, numbers, punctuation, arrows, navigation, F1–F20). A new shortcut starts empty
  (`CustomShortcut.blank`, key `noKey`, "No Keys" and None in the picker) with Add off until a key is
  chosen; it used to start as ⇧F. `ShortcutsSettings` also lists `CustomShortcut.suggestedPresets(for:)`
  (currently **Skydive**, `⌘Space` / `Ctrl+Space`, hidden once a shortcut with that name exists),
  opening the editor prefilled so remapped keys can be adjusted before saving. Notation: ⌃⌥⇧⌘ then the key for a Mac ("⇧⌘T"),
  Ctrl+Alt+Shift+Win+Key for a PC. Each shortcut remembers the kind of computer it was made for
  (`madeFor`, stored as `"platform": "windows"` only for a PC; older builds ignore it), and Settings
  writes each in that notation (one made in a PC session reads Ctrl+D there, though it still applies to
  every computer and a Mac's App Keys show it as ⌃D); older shortcuts fall back to a PC's notation
  when every saved computer is one. **In a PC session** the editor leaves out For (a PC lists no apps:
  every shortcut there is for Every App) and the ⌘ symbol, and writes PC notation throughout. **App keys**: `AppKeys.builtIn` holds only each app's own defaults (browsers: ⌘[ ⌘] ⌘R ⌘T ⌘W
  ⌘L; Finder, Mail, Messages, Notes, Xcode, VS Code, Terminal, Slack, Preview), matched by bundle id
  ignoring case. Tests: `CustomShortcutTests` (encoding, a newer build's list, notation, which keys
  show for which app, the browsers' real chords, the library, strip entries).
- **Keyboard for text fields** (Settings → Controls → Show Keyboard for Text Fields,
  `vantage.keyboardForTextFields`, on by default; iPhone and iPad): the session asks a host with
  `textFocus` for focus reports (`WindowOptions.reportTextFocus`), and `TextFocusKeyboard` (pure,
  `TextFocusKeyboardTests`) decides: a focus change counts only within 1 s of the person's own press
  on the picture (a `pointerEvent` or `touchEvent` down passing through `InputController.send`),
  a shortcut/app key (`noteShortcut`), or a modified chord / Escape / Return, never with a
  hardware keyboard (`GCKeyboard.coalesced`), opens the keyboard when focus enters a text field, and
  closes only a keyboard it opened when focus leaves after the next press or key. Swipes, drags
  past 14 pt tap slop, multi-finger touches, and scrolls cancel the pending press on both client
  (`ScreenSessionModel.inputSent`) and host (`HostWindowAssist.cancelClick`) so scrolling over a
  focused text field never reopens a closed keyboard. Launchers that
  immediately expect typing (`HostShortcut.expectsTextInput`: Spotlight/Raycast, PC Search, Windows
  Start) open the keyboard at once through `noteShortcut` without waiting for an Accessibility
  report (and ignore a `textFocus(false)` for that same launcher press, so launching Raycast from an
  already-focused text field doesn't close the keyboard 150 ms later), while modified chords
  (`KeyEvent.mayMoveFocus`: `⌘`/`⌃`/`⌥` chords, Escape, Return) open the focus window and let the
  host's report decide (desktop-switch shortcuts like Mission Control clear the press so they never
  raise the keyboard over what opens). One press or
  shortcut opens it at most once, so a keyboard the person closes stays closed until their next tap
  or shortcut. On the Mac host (`TextFocusRule`, `WindowRulesTests`) a text field counts only when it can take typing: its
  `AXValue` is settable and it isn't disabled, so a read-only text view (a transcript, a log, a
  `readonly` textarea) doesn't; terminals (`TextFocusRule.terminals`) are the exception, since
  Terminal's text area reports its value as unsettable exactly like a read-only one. Within 1.2 s of
  a press (`HostWindowAssist.clicked(_:at:)`, the display's origin plus the event's display points,
  which is Accessibility's space) a field counts only if the press landed inside its frame, give or
  take 12 pt (a web group's editable ancestor's frame; with no frame, `AXUIElementCopyElementAtPosition`
  decides), so a Copy or toolbar button that hands focus back to a chat's composer doesn't bring the
  keyboard up. An admitted focus-moving key (`KeyEvent.mayMoveFocus` → `HostWindowAssist.keyPressed`)
  clears any earlier click's hit-rect filter (so clicking the desktop and immediately pressing `⌘L`
  or `⌘F` isn't rejected) and re-checks focus 150 ms later, emitting only when `textFocus` actually
  changes (so `⌘S`, `⌘Z`, Return or Mission Control never reopen a keyboard the person closed). Each press also looks at focus again 150 ms later and sends `true` once even when
  nothing changed, so tapping the field that already has focus reopens a keyboard the person closed.
  Checked against real Accessibility reads on macOS 27.2 (TextEdit, Terminal, a WebKit page with a
  composer, a `readonly` textarea and a Copy button that refocuses the composer); not yet from a
  device. The model publishes a
  `KeyboardRequest`; the layout applies it and reports the keyboard's state back. Each decision is
  logged (`session` category) with what decided it. The simulator reports the Mac's keyboard as
  attached, so check it there with `-VantageIgnoreHardwareKeyboard 1` and a synthetic host started
  with `--synthetic-text-focus`. Which Mac apps report focus: see Fill Windows and text focus in
  [mac-host.md](mac-host.md) (not Chromium or Electron apps). Needs a device check on a real iPhone
  with a real host.
- **Trackpad & Keyboard** (input-only session; a Mac or PC's menu and Info in the list, iOS only):
  `ClientFeatures.inputOnly` → `SessionAdmission.Kind.inputOnly` (signed as `.screen`, so an older
  host sees a screen session waiting for a display and the client hangs up when
  `HostCapabilities.inputOnlySessions` is missing). The host needs only input permission (Accessibility on macOS): no display
  list, capture, video, audio or curtain (`selectDisplay`, `audioRequest`, `curtainRequest` are
  ignored), but input, text, dictation and the clipboard work, and input wakes a sleeping display.
  Its injector `followPointer()`s: clicks and scrolls land where the computer's pointer is, and
  `PointerAction.moveBy` (3) moves it by deltas across every display (`clampToScreens`; within a
  gesture it counts from its own last position, after a 100 ms pause from the system's). The client
  shows `TabletopDeck` full screen (trackpad, on-screen keyboard, or both; the strip on top), which
  also works as an iPhone companion input device while watching the computer on an iPad. Its
  `TrackpadSurface` takes the hardware keyboard, and `InputController.relativeOnly` sends `moveBy`
  with `acceleratedGain` (sensitivity up to 4× for fast flicks). Only a single finger tapping
  to click on `TrackpadSurface` triggers `.trackpadClick` in `handleTap`. The iPhone's Haptics
  setting gates it. Movement, scrolling, taps on the picture and hardware clicks stay quiet. An iPad's mouse drives it through
  pointer lock (above); its own Magic Keyboard trackpad too, as far as GameController reports one.
- **System Keyboard in `TabletopDeck`** (`TabletopKeyboardStyle`, `vantage.tabletopKeyboardStyle`):
  defaults to **System Keyboard** on a portrait compact screen (portrait iPhone) and **Mac Keys**
  (**PC Keys** on Windows — the custom five-row `TabletopKeyboard`) on wider decks (landscape iPhone,
  iPhone Duo tabletop, iPad); an empty/unset default keeps the smart default, while an explicit choice
  persists `"system"` or `"macKeys"`. Whenever keyboard or both is shown on the deck with no hardware
  keyboard attached, the control strip omits Keyboard and any modifiers, Escape and Tab already
  available on the keys or accessory. On an iPad, whose System Keyboard has no accessory, the strip
  leads with Escape, ⌃, ⌥, ⇧ and ⌘ instead, even if the person's own layout leaves them out. A
  latched modifier on the drawn keys is white with a black label. Tap the selected Keyboard or Both button (`deck.keyboardStyle`)
  or hold either button for a dark popover with **System Keyboard** and **Mac Keys** / **PC Keys**.
  It leaves the header in place and the keyboard up. Keep system menus out of
  the responder chain. The session panel (`•••`) also shows a segmented **Keyboard Style**
  picker (`session.panel.keyboardStyle`) whenever on a deck. **System Keyboard** uses
  `RemoteKeyboardField` with `allowsAutocorrection = true` (QuickPath swipe typing, autocorrect,
  spell checking, and inline predictions; smart quotes/dashes off) and `darkAppearance = true` to
  match the black session canvas, with `KeyRowAccessory` above it on iPhone. Switching to `.system`
  in `.keyboard` or `.both` raises the keyboard; dismissing it leaves a `"Show Keyboard"` button
  (`deck.showSystemKeyboard`) rather than reopening automatically. Switching to `.trackpad` or
  `.macKeys`, or leaving tabletop, dismisses it. The same responder stays mounted throughout
  the session. Clear its presentation request before resigning so teardown cannot dispatch a
  stale user dismissal into the next presentation. See the Duo layout in [client.md](client.md).
- **Apple Pencil canvas** (`stylusEvent` 125, gated on `HostCapabilities.stylus`): with a host that
  offers it, `RemoteInteractionView.stylusEnabled` takes the Pencil off the tap, pan and long-press
  recognizers and sends every coalesced touch (`event.coalescedTouches`, up to 240 Hz) as a
  `StylusEvent`: phase (hover/down/move/up/leave), display point, `force / maximumPossibleForce`,
  `altitudeAngle`, `azimuthAngle(in:)` and the tap count (double-tap still double-clicks). Hover
  comes from the Pencil hover recognizer; a stroke's end, or hover ending, sends `leave` 0.4 s later
  unless the Pencil comes back. The host (`InputInjector.injectStylus`) posts a tablet proximity
  event on entry, then mouse events with subtype tablet point, `mouseEventPressure`,
  `tabletEventPointPressure`, `tabletEventTiltX/Y` (`StylusEvent.tilt`: lean × cos/sin azimuth) and
  one device ID, and proximity exit on `leave` or `releaseAll`. Squeeze and double-tap actions are
  unchanged. Needs a check with a real Pencil and drawing apps (Photoshop, Affinity, Krita):
  whether they need tablet x/y fields or vendor proximity fields too, and the tilt signs.
- **120 Hz** (audited 2026-11-22): live sessions coalesce latest-wins pointer moves and Apple Pencil
  hover to 125 Hz (`8 ms`) on the client while flushing ahead of every click, drag, scroll, and key
  and keeping every coalesced Apple Pencil pen-down move (`phase == .move`, up to 240 Hz); both
  hosts also coalesce consecutive pointer moves ahead of clicks, drags, scrolls, and keys (`TCP_NODELAY`
  on, `sendDetached` per packet). ProMotion iPhones ran the app at
  60 Hz until `CADisableMinimumFrameDurationOnPhone` (Info.plist), which halves pointer update rate
  there; iPads are 120 Hz anyway. Fingers and trackpads still deliver responsive per-frame pointer
  movement while eliminating redundant mid-frame queue buildup.
  The Mac host handles movement without a turn on `HostSession` (`InboundFastPath`): pointer moves,
  scrolling, pings, a `touchEvent` whose fingers are all only moving, and a Pencil moving or
  hovering, as long as nothing sent before them is still waiting. Anything that lands, lifts or
  cancels goes through the session in order, and so do moving fingers while a press is being
  measured against `tapSlop` (`tracksPress`) and everything in a window session.
- **Taking dictation back** (`DictationUndo`, `ScreenSessionModel.undoDictation`): Undo on the
  dictation panel removes the last text sent the way the host delivered it: one Backspace (0x33)
  per character for text up to 16 UTF-16 units (typed), Z with ⌘ on a Mac or Ctrl on a PC for
  longer text (pasted), both through `tapChord`, so neither is remapped. Possible only while
  nothing else has reached the computer since (`inputSent` clears it on a click, key, typing or
  stylus touch) and never after Return. Details in [dictation-and-audio.md](dictation-and-audio.md).
- **Dictate button press handling** (`DictationPressTracker` in `Model/StripActions.swift`,
  `DictationStripButton` in `UI/ControlStrip.swift`): uses global coordinates and respects
  `StripTapGuard`, checks drift from initial touch and translation >= 12 pt on every callback
  including the first, and delays push-to-talk `.began` until the finger has held still for
  300 ms. Short stationary taps emit `.toggle`; swipes, strip drags, and pre-hold interruptions
  emit nothing (never opening the dictation panel or interrupting Live Mic).
- **Touch from the session panel**: the panel's Touch toggle flips `touchMode` like the menu's
  picker did (`vantage.touchMode`, Direct Touch unless Trackpad was chosen), naming the mode it's in.
- **Mac shortcuts and password**: `HostShortcut` (`Vantage/Model/HostShortcut.swift`; `MacShortcut`
  is a typealias) sends system-default chords; for a Mac (⌘Space, ⌃↑, ⌃↓, F11). The host posts keys the way a Mac keyboard does
  (`KeyboardSequencer`): a chord's modifiers go down first as their own flagsChanged keys (with
  the left/right device bit) and come up after the key, and arrow/function/navigation keys carry
  Fn (arrows and the keypad also the keypad bit). macOS stores its shortcuts with those bits
  (`com.apple.symbolichotkeys` 32/33 = ⌃↑/⌃↓ with Fn, 0x840000; 36 = F11 with Fn): without them
  Mission Control, App Exposé and Show Desktop never fired. Never drop the Fn bits; the client
  also sends `.function` on those shortcuts for older hosts. ⌘Space: Spotlight's hot key and
  Carbon hot keys (Alfred and co.) answer injected keys, but Raycast only answers a physical
  keyboard (session tap, HID tap, HID-state source, device bits and human timing all fail; it runs
  a HID-level tap plus its own IOHID listener). The virtual keyboard (below) is a keyboard as far as
  macOS is concerned, so Raycast should answer it, but that hasn't been tried (it opens a launcher on
  the Mac's screen), so the host still opens `raycast://` itself while Spotlight's shortcut (hot
  key 64) is off and Raycast is running (`SearchShortcut`), whichever path keys take. That's a heuristic:
  When Skydive (or its background helper `com.openai.sky.dive.agent`) is running and its saved launcher binding is ⌘Space, the host sends the keys
  through instead. Raycast keeps its hotkey out of readable defaults (only `initialSpotlightHotkey`), so if something
  else ever owns ⌘Space while Spotlight's is off and Raycast runs, the button still opens Raycast.
  The URL only ever shows Raycast, so a second ⌘Space while Raycast is the front app closes it
  (`RaycastToggle`): the host makes the app that was in front before active again, and Raycast
  hides its window when it loses focus, as with a click elsewhere (checked against Raycast on this
  Mac, 2026-11-30: open, close, open, close, focus back each time). CGEvent keys stay on
  `.cgSessionEventTap`: a HID-tap post buys nothing and runs through every other app's HID tap.
  `--log-input-events` (DEBUG host) logs each key and click reaching the HID level (`hidtap`) and
  the session (`tap`) with its flags, source state and origin (`casement-hid`, `hardware`, or the
  posting pid), and which path the injector sent each one by (`path hid` / `path cgevent`); text
  keys typed on the Mac itself are logged without a key code. Tests:
  `HostInputTests` (in `xcrun swift test`), `MacShortcutTests`. A PC's shortcuts: see
  [pc-on-the-client.md](pc-on-the-client.md).
  `DeviceSecrets` keeps one Mac password (and optional account name) per computer in the
  Keychain (when-unlocked class; see iCloud sync in [client.md](client.md) for the names it's kept
  under); the key button types it through the host (`TypePasswordDecision` picks the route;
  `ScreenSessionModel.typePassword` acts on it), followed by Return when Settings → Privacy &
  Security → Press Return After Typing Passwords (`TypePasswordSettings.pressReturnKey` =
  `vantage.passwordPressReturn`, default on) is enabled — turning it off lets you choose buttons
  such as Always Allow on macOS Keychain prompts while lock screens and Log In still submit
  automatically. Before a
  saved password is typed anywhere (the key button, the banner's Unlock / Approve, Log In from the
  list, showing it in Edit Computer) `PasswordConfirmation` asks for Face ID, Touch ID or Optic ID with
  the passcode as fallback (`.deviceOwnerAuthentication`; Settings → Privacy & Security → Require
  Face ID to Type Passwords, `vantage.confirmPasswordTyping`, default on; a device with no passcode
  types straight away). Temporary authentication failures stop the request. A password just
  typed into the sheet needs no second approval. Adding only an account name still requires
  approval to type a saved password. The session queries Keychain presence without retrieving
  the secret, then reads it for the approved action. Each approval is tied to the connection,
  computer and reported input state. A change between lock, secure field, ordinary input and
  unavailable invalidates it even if that change is reversed before Face ID finishes. The host
  reports a kind of input, not a field identifier. A click or another key also cancels typing.
  In the list,
  Face ID is the confirmation, so Log In skips its dialog where Face ID is asked; the connecting
  screen's Log In to ⟨name⟩ goes through the same prompt (Login window in [mac-host.md](mac-host.md)). **Unlock and
  Approve**: while a Mac reports a locked screen or Secure Event Input, `HostStatusBanner` carries a
  button (`HostUnlockOffer`): "Unlock with Face ID" / "Approve with Face ID" types through Screen
  Sharing; without a saved password or account name it reads "Save Password…" / "Add Account
  Name…" and opens the password sheet. While Screen Sharing types, the button's place in the same
  capsule shows "Unlocking…" (lock screen) or "Typing password…" (a field or dialog), then a green
  "Password sent"; no second badge stacks under the banner (`ScreenSharingTypingBadge` shows only
  when the banner isn't up, as when the display sleeps). "Password sent" goes as soon as the Mac
  stops reporting the lock or secure input, or after 3.5 s for a lock and 1.6 s for a field, so the button is back
  for another try. What's saved is read when the session starts, when the host
  status changes and after saving, not on every redraw. `-VantageHostStatus locked|secure` (DEBUG)
  shows a synthetic host's status as locked or secure, and `-VantageSkipPasswordConfirmation 1`
  skips the prompt (simulators). The Unlock path with a real Mac still needs a device check.
  **Unlocking by itself** (`AutoUnlock` in `Model/TypePassword.swift`, 2026-11-30; Settings →
  Privacy & Security → Unlock Computers Automatically, `vantage.unlockAutomatically`, default on): a
  session that finds its computer locked, with what it needs saved (a Mac: password and account
  name; a PC: its PIN or password, and a lock screen Casement Host reaches), does what the button
  does without the tap, Face ID first where it's required. Found means the first status of a
  connection says locked, or the lock came while the session was held in the background; a lock
  that begins with the session in front (Lock in the session menu, a hot corner) is the person's
  own and only gets the banner. Once per lock: after a try that doesn't unlock (Face ID cancelled,
  a wrong password, still locked 3.5 s after "Password sent") the banner and its button are back,
  and nothing fires again until the computer has been seen unlocked, reconnects included.
  The session must be in front, the display awake and App Lock cleared. A Mac waits 1.2 s
  because display sleep can post a lock that the next poll takes back. A PC waits 200 ms
  once its helper reaches the lock screen. Automatic unlock keeps the connecting card up
  through approval and typing. On success the client asks for a fresh frame before revealing
  the desktop. Cancellation or a failed try gives back the lock screen and its manual button.
  Input-only sessions keep their controls. A lost lock never turns into ordinary typing.
  A PC's lock is typed through Casement Host, not Screen Sharing (Unlocking in
  [pc-on-the-client.md](pc-on-the-client.md)). Test:
  `ScreenSessionModelTests.automaticUnlockFiresOncePerFoundLock`. Checked in the iPhone simulator
  with `-VantageHostStatus locked` (Mac) and `lockscreen` (PC); a real locked Mac or PC still needs
  a device check. When
  `HostStatus` reports Secure Event Input or a locked screen, it instead signs in to the Mac's own
  Screen Sharing (`ScreenSharingTyper` in VantageCore: RFB 3.889, ARD auth type 30 — DH with a
  256-bit exponent over the server's 4096-bit prime, MD5, AES-128-ECB — then KeyEvents only, no
  framebuffer) directly at `<device.host>:5900` and types there; screensharingd is exempt from
  Secure Input. Shifted characters get an explicit Shift_L. **Pacing** (`ScreenSharingTyper.plan`,
  `Pace`): on a cold launch `screensharingd`'s agent reports the cursor position ~20 ms after
  ServerInit (`SSDaemon_CursorPosition_rpc`), which starts a hardcoded 2.0 s local-user priority
  window in `screensharingd` (`HandleKeyEventMessage`) that drops every key-down (`ignore key
  event`), and a lock screen loses keys sent faster than it takes them, so an unlock used to fail
  its first try whenever `screensharingd` cold-started. Now the run waits 2200 ms after
  ServerInit, sends one character per write 20 ms apart and waits 40 ms before Return. Normally
  it closes the socket after a final 350 ms for the last keys to land. At the lock screen and the
  login window (`wakeLockScreen`, for `isScreenLocked` and every Log In) it first taps Shift and waits 250 ms for the password field,
  then ⌘A and Backspace and 80 ms, clearing what an earlier try left. Never in a field or dialog
  in the session, and never Escape. screensharingd reads **Super_L (0xFFEB) as Command** and
  Meta_L (0xFFE7) as Option; if ⌘ didn't take, the stray "a" is what the Backspace deletes. Every
  key pressed is released in the same write. Each run logs (`login`) how long connecting, signing
  in and typing took, or the stage it failed at; never the password or its length. The live handshake test is opt-in:
  `VANTAGE_LIVE_SCREEN_SHARING=1 xcrun swift test --package-path Packages/VantageCore` (a bogus
  account, expects a clean rejection). A real sign-in still needs a device check.
- **After unlocking a Mac during a session** ([#121](https://github.com/dlev02/Casement/issues/121)).
  Screen Sharing can restore the original lock state on disconnect. The report saw a successful unlock
  followed 72 ms later by a lock request from ScreensharingAgent while Casement stayed connected.
  The final Return write claims the connection before resuming the typing task. This skips the
  closing pause so a change of input target can still cancel typing immediately without closing
  the connection. Only the same foreground session can hold it, with no further keys or requests
  for screen images. Release it if the host hasn't confirmed unlock within 3.5 seconds, the Mac
  locks again, the app locks or backgrounds, or the session ends or changes. Password dialogs,
  credential checks, the Watch relay and Log In after restart keep the short-lived path.
  Never retry a password on relock or change the Mac's lock restoration preference.
- **Virtual HID** (Casement Host for Mac, `VirtualHIDInput`, 2026-11-29): when the host is signed
  with `com.apple.developer.hid.virtual.device` and a profile that grants it (releases made with
  `--hid-profile`, see [releases.md](releases.md)), each screen or Trackpad & Keyboard session's
  injector makes a virtual mouse ("Casement Pointer": five buttons, relative X/Y) and keyboard
  ("Casement Keyboard": US ANSI, 6-key rollover, LED output) with CoreHID, vendor 0xF0C5 (ours,
  nobody's real ID), products 3 and 5, and sends **button presses and key strokes** through them:
  macOS stamps their events like a USB mouse and keyboard (source state 1 = HID system, no posting
  pid), so apps that drop injected input answer them. Little Snitch 6.5's alerts drop simulated
  `leftMouseDown/Up` and `keyDown/Up` (`-[NSEvent isSimulated]`: state 1, its own pid, or Apple's
  Screen Sharing binaries pass), which is why a device couldn't click them. **Pointer position stays
  a CGEvent move** (`mouseMoved`/`…Dragged` posted as before, exact on every display, with
  `PointerMapping`'s edges and `moveBy` unchanged); a press waits (≤ 50 ms, measured 1–8 ms) until
  the system pointer is where the move put it, then sends a zero-movement report with the buttons,
  so the click lands there and macOS applies no acceleration. That avoids the absolute-HID question
  entirely (whether an absolute device maps to one display or all of them; untested here, this Mac
  had one display). Reports go out synchronously through the device's `IOHIDUserDevice`
  (`IOHIDUserDeviceHandleReportWithTimeStamp`), but **a CGEvent posted right behind one can reach the
  app first**: on macOS 26 text overtook a Backspace sent before it, most often on a busy Mac (#57), so
  `HostSession` waits 60 ms between a key and typed text, either way round
  (`keySettleDeadline`, `textSettleDeadline`). A client on the same Mac has no virtual HID and never
  shows it: test over a non-loopback address. **What
  stays on CGEvents**: scrolling (phases and momentum), the Pencil (pressure, tilt, proximity),
  Unicode text (`typeText`, dictation, emoji), Fn on its own (no page-7 usage), every event until
  the devices are ready, and everything for a client on this same Mac (`makeInputSink`'s
  `clientOnThisComputer`): a virtual device's events can't carry `injectedEventMarker`, so the
  client's echo guard would see them as the user's. **Keys**: `HIDKeyboardReport` keeps the report
  in step with `KeyboardSequencer`'s strokes (`HIDKeyMap` backwards; Backslash 0x31 and Insert 0x49
  where two usages share a key); repeats are dropped because macOS repeats a held key itself; a
  click carrying modifiers (a sticky ⌘) presses them on the virtual keyboard for that click.
  Measured: macOS adds Fn and the keypad bit to arrows and Fn to F-keys from a HID keyboard by
  itself (↑ arrived with flags 0xa00100, Fn + keypad; F1 with 0x800100), so Mission Control's ⌃↑ needs nothing added, keys come out in the Mac's layout, no Keyboard Setup
  Assistant and no "allow accessory" prompt (StandardType 0 = ANSI, localization US), no TCC grant
  needed. Click counts come from macOS's own timing (double-click interval), not `clickCount`.
  **Readiness**: reports sent before macOS has made and opened the device's event service are
  dropped without an error (measured: clicks 0.6 s after creation lost); `make` waits until each
  device has an `IOHIDEventService` with an `IOHIDEventServiceUserClient` under it (28–31 ms here),
  and input goes by CGEvent until then. **Teardown**: `releaseAll` sends all-zero reports; the
  devices go with the injector at the session's end (and with the process if the host dies, so
  nothing stays held). Without the entitlement `HIDVirtualDevice(properties:)` is nil, one line
  says "virtual HID unavailable", and everything stays on CGEvents as before. Side effects while a
  session is open: System Settings may show a Mouse pane, and "Ignore built-in trackpad when mouse
  is present" would ignore the trackpad (unverified). DEBUG: `--input-path hid|cgevent`,
  `--input-script <file>` (steps through a real injector, then quits; see
  [testing.md](testing.md)). Checked on this Mac (macOS 27.2) with a Developer ID-signed Debug host,
  in a throwaway window: clicks, double-click, right-click, drag, letters, ⇧, ⌥, ↑ and F1 arrived as
  state 1, pid 0, sender = the device's event service; a secure text field took the keys (it also
  took CGEvent keys from the Accessibility-trusted host, so Secure Event Input in an ordinary app
  isn't the wall `input.md` once said; the lock screen is untested). Needs a device check: a real
  session from an iPad, the lock screen, Raycast's ⌘Space, two displays.
- **Local pointer** (a PC; the Remote Desktop model): the client says `Hello.features.localCursor`;
  a host with `HostCapabilities.cursorShapes` (the Windows host: `ICursorSource`,
  `WindowsCursorSource` polls `GetCursorInfo` at 120 Hz (every 30 ms after a second without a
  change or device input; `ICursorSource.NoteInput` ends that at once) and draws a new handle on black and white
  through `CursorImage`, inverting cursors such as the I-beam become black with a white edge)
  captures without the pointer (`CaptureRequest.IncludesCursor`, WGC `IsCursorCaptureEnabled`)
  and sends `cursorShape` on change plus `cursorPosition` for visibility. The client draws it at
  its own pointer position the moment input is sent (`InputController.localCursor`; iOS a
  `CALayer` in `RemoteInteractionView`, the Mac client an `NSCursor`), sized with the picture
  (`LocalCursor.drawScale`). A Mac host can't (no public API for the system cursor's image), so
  its pointer stays in the video and the client keeps hiding its own. Debug: Windows synthetic host
  `--cursor-shapes` cycles an arrow, an inverting I-beam and hidden every 2 s.
- **Unified Picture Focus (`PointerMapping.focusRect`)**: Prompt Loupe, manual area zoom, and
  App Mode all drive the same optional normalized `[0, 1] × [0, 1]` `focusRect` on
  `PointerMapping` (via `InputController.pictureFocusRect` and `RemoteInteractionView` with
  `clipsToBounds = true` and a 0.26 s `CATransaction` animation, instant under Reduce Motion).
  `videoRect`, `displayPoint(forViewPoint:)`, `viewPoint(forDisplayPoint:)`, and `pictureScale`
  all derive from the zoomed display rect, while `takesTouch(at:)` checks the visible clipped
  intersection. Edge and corner snapping are disabled on any edge that crops inside the full
  display, so tapping the left or top edge of a zoomed prompt never snaps to `(0, 0)`.
- **Prompt Loupe password safeguard**: `ScreenSessionModel.PasswordTarget` includes both
  `promptTargetRevision: UInt64` (bumped synchronously inside `ClientSession`'s `.promptFocus`
  handler on any frontmost prompt ID change, including clearing to nil or `A → B → A`) and
  `promptID: String?` from `promptLoupe.activePrompt?.id`. Switching prompts immediately cancels
  any in-flight Face ID confirmation, typing task, or pending password confirmation sheet even while
  `isSecureInputActive` stays `true`. Automatic loupe password actions require `acceptsPassword`,
  confirmed `isSecureInputActive`, and `!isScreenLocked`, and never fall through to ordinary `.type`.
  `typePassword(pressReturnOverride:)` treats an explicit override as authoritative (so **Fill
  Password** with `false` never presses Return, and **Fill & Return** with `true` always submits).
