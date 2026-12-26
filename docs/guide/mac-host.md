# Casement Host for Mac

Part of the project guide; [`CLAUDE.md`](../../CLAUDE.md) has the naming, layout and repo rules this assumes.

**Share a Window…** opens the host-owned `GuestSharing` panel. Select a window and choose Next for Link Settings. The picker shares the native
filter in `MacWindowSession`, then uses the isolated [guest protocol](../adr/0008-individual-windows-and-browser-links.md).
Only an HTTPS origin chosen by the owner may receive a real window. Use [the relay guide](../../GuestRelay/README.md)
for Quick Setup with the separate Tailscale Funnel helper or a custom HTTPS server. Closing this panel stops sharing. Minimize it to keep
the link active. The owner compares the current guest's code before allowing Accessibility presses.
`GuestBroadcast.Consent` is invalidated synchronously when the owner revokes it. Each join starts
View Only. The same acknowledged frame must still be current when the Accessibility press is made.
Server or viewer changes never widen `TailscaleListener`.

A single-window session counts input as user activity and leaves the Mac’s idle sleep timer in effect.
It cannot wake a sleeping display. Keep that distinction when changing desktop recovery.

- **Host menu** (`HostMenuView`, building blocks in `HostMenuComponents.swift`): one design
  language, System Settings' (the "linked devices" pattern: hero, one prominent button, inset
  grouped rows with coloured rounded-square icons). Hero: a laptop glyph on a glow of the status
  colour (the connected device beside it with `ConnectionDots` running between), the computer
  name, one plain status line (Ready for connections / Connected to ⟨name⟩ / Offline until Tailscale is
  running / Can't accept connections (the listener failed: it's started again after 1 s,
  doubling to 30 s, and the line clears the moment one is ready, with devices connected or not;
  a replaced listener's late state is ignored); one style, tinted only for Offline and the error: a line
  with the state word in its own colour was drawn as "ConnectedConnected" on Macs in the field,
  as nested Text and again as an attributed string; Connected only once a screen session has signed in, via
  `HostSession`'s `onStreaming` → `HostController.connectedDevices`, so availability checks never
  flash it; the line is `HostStatusSummary`, which Settings › General's header shows too). Pair a Device (help/VoiceOver say Show Pairing Code, the name the iPad's prompt and
  the Windows host use) is a full-width `.glass` button under the hero until something has paired,
  then the last row of Devices; the pairing panel opens in its place and carries the tailnet name
  with Copy (an iPad without a Tailscale key can't list the tailnet, so it adds the Mac by name)
  above the code. Then a Needs Attention section only when something does (permissions, Tailscale, a failed
  listener, pairing paused or locked by wrong codes, whose Allow is Allow Pairing Again; the row's action is
  a small glass capsule, `RowAction`; a `SettingsRow` never truncates its title: when the title doesn't
  fit beside the action, as with Restore Display, the action moves under the text and the title wraps),
  Devices (a "Paired with ⟨name⟩" row for 8 s; each connected device as a `ConnectedDeviceRow` with
  its frames a second and bit rate, Send Files (when its file channel is up) and a Disconnect
  button always in view, with no "Connected" badge (being listed says so); Disconnect sends
  `disconnect` at once (a device opening the screen while
  another has it takes it over and the list shows only the new one: `ScreenHandoff`, One screen at
  a time in [connection.md](connection.md)), then `LiveSessionDetails`: the route in
  the device's words (`RouteName`: Tailscale; Local Network when the device's address is on one of
  this Mac's Wi-Fi or Ethernet subnets; Private Address otherwise, a VPN; This Mac for a DEBUG
  loopback test), each "Encrypted"; bit rate in Mbps or kbps as the device writes it; the display's pixel size and "Fitted" for a virtual one, codec and
  quality in the device's words (Fluid, Balanced, Sharp Text); and Paired Devices, which opens in place
  (`menu.showsPairedDevices`, collapsed until opened, and the choice is remembered):
  `PairedDeviceRow`s, connected first then newest, at most 5, then
  "Show All N in Settings…"; Remove appears under the pointer and asks again in place with a red
  Remove), Files (`HostFilesSection`: Send Files to ⟨device⟩…, Received Files, transfers), Agents
  (`HostAgentsSection`, only while Let Agents Use This Mac is on: approvals with Deny/Allow, then one
  row with what agents are doing, Pause/Resume and unread reports; [agents.md](agents.md)), and a
  footer with the version and two round glass buttons: Settings (⌘,) and More (Restart Safely…,
  Quit; ⌘Q also works through a hidden button). More is a glass `Button` that pops an `NSMenu`:
  a SwiftUI `Menu` draws its own label on macOS and drops the glass. Controls are glass; the
  grouped sections are not. Don't mix in other languages (Control Center tiles, glass cards on the
  glass window, iOS avatars): that was tried and read as no style at all. Paired devices keep their
  hardware model (`TrustedClient.model`, nil for older pairings) for `DeviceSymbol`; older ones,
  and any model that isn't iPhone…, iPad…, Mac… or RealityDevice…, are guessed from the name. A
  simulator reports its `SIMULATOR_MODEL_IDENTIFIER` (its `uname` says "arm64", which until
  2026-11-29 gave every simulator, iPhones included, the iPad glyph). **Pairing**: the button turns into a panel with the digits, a live countdown
  (`pairingCodeExpiresAt`), New Code and Done; Done withdraws the code
  (`TrustStore.cancelPairingCode`) and the controller clears it when its 10 minutes end, so the
  menu never shows a dead code. While wrong codes have paused or locked pairing the button is dimmed
  and says until when ("Available again at 12:03 AM", "Locked"; `HostController.pairingLockout`,
  rescheduled to reopen by itself when a pause ends). **Live numbers** come from
  `HostSession.liveStats()` (`HostSessionStats`: the display, codec and quality streaming now, the
  `PeerReach`, and frames and bytes sent since the last call, from `VideoPacer.framesSent`/`bytesSent`),
  sampled once a second by `HostController.followSessionStats`, which only the menu's `.task` runs:
  nothing is sampled while it's closed. The first second says "Measuring…", a still screen "Screen
  still", and "No picture right now" while nothing streams (display asleep, capture restarting). Checked with a throwaway loopback client streaming from a synthetic host: the menu read
  60 fps · 2.7 Mbit/s while the client counted 2391 frames and 13.6 MB in 40 s. Screenshots:
  `--open-menu` (on glass, since the real item often hides behind the notch), `--appearance light|dark`,
  `--demo-names` (this Mac is "Studio" on `studio.tail1234.ts.net`, so a frame is publishable), and
  `--allow-pairing-again` presses Allow Pairing Again at launch for lockout walk-throughs. Never toggle
  a setting in a Debug host's window to get a shot: it has the release bundle id, so `@AppStorage`
  (`menu.showsPairedDevices`, Install Updates Automatically) and Start at Login write the real host's
  choices. `--menu-shot /path.png` (DEBUG, with `--open-menu`) has the app draw that window into
  a PNG every two seconds, which is how to look at the menu from a terminal with no Screen
  Recording permission (text, icons and layout; not the glass). Unverified: a connected row's Disconnect and Send Files and the Devices info popover
  were built but not clicked, and the notifications for a pause or lock were only logged (a synthetic
  host doesn't post them).
- **Host setup window** (`HostSetup`/`SetupView` in `UI/SetupWindow.swift`): one compact window,
  six numbered steps that turn into green checks (Screen Recording, Accessibility, Start at Login,
  notifications, Tailscale, Pair a Device with the pairing panel inline) and a progress bar, then an
  optional Casement Microphone step that isn't numbered, counted or needed (`CasementMicInstaller`,
  shared with Settings → Dictation). When the driver is ready, that row offers **Switch Default
  Input While Connected**. Installing the driver leaves this choice alone. The setup window
  opens under the menu bar icon at launch until it has been closed once (`setup.completed`),
  whenever Screen Recording or Accessibility is missing at launch, when either goes missing later
  (`HostController.onRequiredPermissionLost`, a 15 s background check), and from More › Set Up
  Casement Host…. Start at Login is on by default there and applied when the window closes.
  Synthetic hosts never open it. Permissions are checked live (`HostPermission`); Allow… asks
  macOS and opens the permission's list, and once asked but still missing the UI says to remove
  Casement Host with − and add it again (a stale TCC entry from another signature, e.g. a Debug
  build: the switch looks on but `AXIsProcessTrusted()` is false). Never run `tccutil` from the
  app. `--open-setup` (DEBUG) shows it as a preview that saves nothing.
  `NSWindow.sized(to:styleMask:)` sizes it to its content, rounded up to whole points: content ending
  on half a point (Retina only) made SwiftUI and AppKit resize each other until AppKit threw, which
  quit the app when the pairing code appeared (Host 1.25, macOS 26 and 27). Use it for any window
  sized by `preferredContentSize` with its content under the title bar.
- **Curtain** (`curtainRequest` 65, `curtainStatus` 75; gated on `HostCapabilities.curtain`, and a
  client with `Hello.features.curtain` is told of one already up and takes it on): the computer's
  panels go black and its physical input stops; the picture stays the real desktop. Per device,
  `SavedDevice.curtain` (`DeviceStore.setCurtain`, Edit sheet, session menu, optional strip item,
  Mac menu ⌃⌥⌘B); a failure comes back as `unavailable`. **Mac**: `ScreenCurtain` (one per Mac, up
  while any session wants it): a shielding-level black window per screen, left out of the picture
  by window ID (`CurtainWindows`, `ScreenCapture.makeFilter`, `refreshFilter`; measured: luma 0.90
  excluded, 0 included). To avoid a brief black flash on the client when raising or rebuilding the
  curtain, new windows are ordered front invisible (`alphaValue = 0`) so they register `CGWindowID`s
  without darkening capture, `CurtainWindows` is updated, `ScreenCurtain` awaits `onWindowsChanged`
  across active sessions (`filterUpdateTimeout` 500 ms fallback so a stalled stream never blocks it),
  and only then reveals them (`alphaValue = 1`) and orders out any replaced windows. `InputBlocker`,
  an active tap at `.cghidEventTap` on its own thread,
  which drops everything physical; the host posts its CGEvents at the session tap, past it. The
  session's virtual mouse and keyboard (`VirtualHIDInput`, see Virtual HID in [input.md](input.md))
  do pass through it and look like hardware (pid 0, state 1), so it lets through any event whose
  sender, CGEvent field 87 (undocumented; measured to be the registry ID of the event service
  macOS made for the device, what `hidutil list` shows), is one of the live sessions' devices
  (`VirtualHIDInput.isCasementDevice`); without that the curtain would block remote control.
  Measured at a listen-only HID tap; the curtain itself with virtual HID still needs a device check
  (raising it on the Mac the check ran on would have blacked out its screen mid-use). Keys from macOS's
  Screen Sharing (any process under `/System/Library/CoreServices/RemoteManagement`, found by the
  event's source pid and `proc_pidpath`) also pass, so a password a device types at the lock screen
  through Screen Sharing reaches it with the curtain up; the log (`curtain` category) names each
  posting process it lets through or drops, once per pid. Whether Screen Sharing's keys carry its
  pid at the HID tap still needs a device check. A device turning it
  off lifts it. Otherwise it never comes down onto the desktop: `reconnectGrace` (60 s) after the
  last device goes the Mac locks, then it lifts; ⌃⌥⌘L at the keyboard does the same at once; quitting
  locks; and `CurtainGuard`, a second copy of the host, locks the Mac if the host dies (killing a
  host with the curtain up therefore locks the Mac). A client on the same Mac is refused.
  **Windows**: `Desktop/ScreenCurtain.cs`: one topmost black window over the virtual screen with
  `WDA_EXCLUDEFROMCAPTURE` and click-through, low-level hooks dropping non-injected input. Without
  Casement Host Service a locked PC can't be unlocked from a device, so the curtain waits with nobody connected, and comes down when
  the PC locks (Windows-L, Ctrl+Alt+Del's Lock); `CurtainGuard` locks if the host dies; unattended
  updates wait while it's up. Checked on the test PC with a throwaway client: affinity reads back 0x11,
  WGC still sees the desktop under it, 102 frames in 1.8 s while up, 0 windows and guards after. Limits:
  the pointer still draws over a Mac's curtain; on Windows the curtain is z-band 1 while Start and Search
  are band 6 and a firewall prompt's dim band 4, so those can draw above it
  (`MagSetFullscreenColorEffect` with a zero matrix succeeds unelevated and capture still sees the real
  desktop, the likely stronger cover, but nobody has looked at the panel under it yet); hooks get nothing while an elevated
  window is in front unless the host is elevated; the computer's speakers still play. Debug: DEBUG
  host `--allow-self-curtain` (real capture and input, throwaway identity, no Keychain) lets a
  client on the same Mac raise it. Never run a real non-synthetic Debug host without it from a shell
  when you can avoid it: reading the Keychain raises a prompt on Drew's screen.
- **Help** (Settings' last tab, `HelpSettingsTab`; and More › Save a Report… / Report a Problem… in
  the menu): what happened, what a report includes (two columns, so Report a Problem… stays in view in the 570 pt window; one row each pushed it to the bottom edge) with Show Report… and Save… (save panel, then
  Finder) beside it, Report a Problem… (the bug form, prefilled) as the section's one prominent action, Logs with Clear Logs; see
  [diagnostics.md](diagnostics.md). The host's log is `~/Library/Logs/Casement Host/casement.log`.
- **Host Settings** (`HostSettingsView` and its tabs: General, Devices, Files, Restart, Dictation, Agents
  (`AgentsSettingsTab`, see [agents.md](agents.md)), Help;
  `--open-settings` takes their names, and `reboot` still opens Restart through
  `HostSettingsNavigation.tag(for:)`). **General** opens with a header (the app icon, Casement Host, the
  version and the menu's status line), then Start at Login and Keep This Mac Awake, Updates (Install
  Updates Automatically, then the state row from `UpdateRow` with its button), This Mac, Local and VPN
  Connections (with This Mac's Addresses, each with Copy, while it's on: `LocalAddresses`, private
  IPv4 on Wi-Fi, Ethernet and VPN interfaces, re-read when the network changes) and Permissions: what a Mac user looks for first comes first, after Drew looked for Start
  at Login and automatic updates and didn't find them (Start at Login used to sit under Reboot).
  **Devices**: each paired device with its symbol, "Paired Nov 3 · Tailscale, 2 hr. ago"
  (`TrustedClient.lastConnectedAt`/`lastRoute`, written once per screen session by
  `TrustStore.recordConnection`; older pairings show only the paired date until they connect), an info
  button whose popover has the dates, the route, the key's fingerprint (selectable) and Rename…, and
  Remove…, which asks first; while pairing is paused or locked a section on top says so with Allow
  Pairing Again. **Restart** holds only restart matters: the restart guard, Restart Safely, and Before
  login (FileVault, Remote Login, Screen Sharing). One convention throughout, System Settings', with one
  capitalisation (2026-11-29): row labels, toggles and section headers in title case (Tailscale Name, Ask Before
  Restarting, While a Device Is Connected, Receive Folder), the line under a row, values and footers in sentence
  case; and no text names an iPad where any device is meant. Each tab is
  its own view, and bodies never ask another process anything: `SMAppService.status` read while
  drawing was over half of every tab switch, so `LoginItem` keeps a copy and refreshes it off the
  main thread; `ParakeetModel` checks the disk when its state changes. A row
  says what it is, with at most one short line under it saying what it does; anything longer is
  the section's footer (`Footer`), never a text row inside the section; values and buttons sit on
  the trailing edge, and a button names what it does in the current state (Allow…, Turn On…,
  Show Them…, Settings…; Screen Recording/Accessibility say Allowed or offer Allow…; Remote
  Login/Screen Sharing say On or offer Turn On…). Removing a paired device asks first.
  General → Local and VPN Connections (off by default; defaults key still `vantage.localNetwork`)
  restarts the listener with or without the Bonjour advertisement; sessions already open carry on
  (Local network in [connection.md](connection.md)). **Pair a Device** (`PairingCodePanel`, menu and
  setup window) shows the pairing link as a QR code (`PairingQRCode`, Core Image, white quiet zone in
  both appearances) with "Scan with the Camera on your iPhone or iPad." and Copy Link, then the
  Tailscale route (tailnet name chip and the six digits); New Code and Done replace or withdraw both.
  The link (`HostController.pairingLink`) carries the tailnet name once Tailscale answers and, while
  Local and VPN Connections is on, up to three of This Mac's Addresses. Checked by screenshot only
  (`--open-menu`); scanning it with a real iPhone camera needs hands. Devices → **Pair My Devices
  Automatically** (`AccountPairingHost`, 2026-11-29; on by default, shown only when the signature
  carries the shared Keychain group, so an unprofiled host says nothing) with one line naming whose
  devices; each device that pairs this way posts "<device> Paired" ("Through your Apple Account…",
  `HostNotifications.pairedThroughAccount`), and the list says how each paired ("Paired Nov 29
  through your Apple Account", the details popover's Paired row). Apple Account pairing in
  [connection.md](connection.md). Seen in a synthetic host's Settings opened by `--open-settings
  devices` (`2026-11-28-apple-account-pairing-host-settings-*.png` in release-shots); the switch
  itself has only been flipped in tests.
- **Keep This Mac Awake** (General, `power.keepAwake`, off by default; `KeepAwake`, owned by
  `HostController` for the app's lifetime, unlike `PowerManager`, which is per session and keeps the
  display awake during a full desktop stream): one `kIOPMAssertionTypePreventUserIdleSystemSleep` assertion
  named "Casement Host: Keep This Mac Awake", taken when it turns on (or at launch with it on),
  released when it turns off and on quit (`HostController.stop`). The display still sleeps; closing
  the lid still sleeps the Mac unless it's on power with an external display (macOS's rule, the
  section's footer). A synthetic host keeps the setting in its own defaults suite and never takes the
  assertion unless DEBUG `--keep-awake` (on without writing the setting). Checked with `pmset -g
  assertions` on a synthetic host with `--keep-awake`: the assertion is listed while it runs and gone
  after it quits.
- **Siri and Search** (`HostCommand.openSiri`, `HostCommand.openSearch`): `openSiri` opens Siri's launcher app; `openSearch` presses Spotlight's configured hotkey (hot key 64) when enabled, or toggles Raycast directly when Spotlight is disabled and Raycast is running (independent of whether Skydive owns ⌘Space for raw keystrokes).
- **Window sessions** (`Engine/MacWindowSession.swift`, `HostSession.handleWindowRequest`): connecting, refreshing the picker, or launching an app wakes a sleeping display (`wakeDisplayForStreaming`) before listing windows, without holding a session-long keep-awake assertion so an idle streaming window still allows display sleep. For paired devices (never browser guests), `WindowList.apps` also lists launchable regular apps with no currently visible window (discovered from standard Applications folders, Cryptex Safari, and running apps with no on-screen window, filtered through `RunningApps.permitsWindowSharing`), with icons fetched lazily via `WindowRequest.iconIDs` and cached in memory (`WindowAppIconCache`); `WindowRequest.launchAppID` launches/unhides/unminimizes the chosen app and waits up to 8 s for an eligible window to stream. `LockMonitor.currentStatus()` reads screen-lock state live even before monitoring starts so a locked Mac always reports `WindowEndReason.locked`.
- **Running apps** (`System/RunningApps.swift`, for the Apps rail): one list per Mac, kept only while
  a session is subscribed, of `.regular` apps (Dock icons) less the host itself: the front app, then
  most recently activated, seeded from the on-screen window order (`CGWindowListCopyWindowInfo`
  owner pids, which need no Screen Recording grant) and kept current from `NSWorkspace`'s launch,
  terminate, activate, hide and unhide notifications (80 ms coalescing, sent only when the list
  changed). Icon ids hash the bundle path and its `Info.plist` date, so nothing is drawn for the list;
  an icon is drawn at 120 px sRGB through ImageIO only when a device asks (real icons 13–17 KB; 128 px
  reached 19 KB), at most 48 kept. App Mode also accepts icon requests by bundle ID at 64–512 px,
  with up to 16 non-default sizes cached separately. Bundle IDs use the bundle modification date
  to invalidate cached images. Requests above 120 px go through a separate serial queue, up to
  four icons per request and eight waiting. **Activating**: since macOS 14 `NSRunningApplication.activate` from
  a background app is cooperative and may be ignored, so the host unhides the app and opens it
  through Launch Services (`NSWorkspace.openApplication(at:configuration:)`, `activates`), which
  brings it forward and sends the reopen event a Dock click sends, so an app with no window makes one.
  Some apps came forward with nothing showing (a browser reported from the Apps rail, 2026-11-29),
  so once Launch Services answers (or at once for an app without a bundle) the host also calls
  `activate(options: [.activateAllWindows])` and, with Accessibility, reads the app's
  `AXWindows`: when every window is minimized the first is brought back (`AXMinimized` false),
  then the main window (else the first one showing) gets `AXRaise` and the app `AXFrontmost`, each
  with a 0.25 s messaging limit. Not yet checked against the browser that showed it. Hide is `hide()`; Quit is
  `terminate()`, which lets the app ask to save. Checked on this Mac with a throwaway command-line
  tool and TextEdit (launched hidden in the background, then brought forward in 58 ms by the same
  calls); never yet from a device on a real host.
- **Fill Windows and text focus** (`System/WindowAssist.swift`, rules in `System/WindowRules.swift`,
  `HostWindowTests`): one per Mac, running only while some session wants either. An `AXObserver` on
  the front app (re-attached on `didActivateApplication`, 0.25 s messaging timeout) hears focused and
  main window changes, minimize and restore, sheets and focused-element changes. Fill Windows moves and sizes the
  focused window to its screen's `visibleFrame` (converted to Accessibility's top-left coordinates;
  the screen it overlaps most) when it's an ordinary window (`AXWindow`/`AXStandardWindow`, movable,
  resizable, not full screen, minimized or modal), once per window (`WindowFillLedger`, 256 at most),
  so a window the person resizes afterwards stays as they left it. While Casement's virtual display
  is up, windows fill it rather than the screen they're on (it's the one the device sees).
  **Screens changing** (`didChangeScreenParametersNotification`, watched only while Fill Windows is
  on, settled for 200 ms, and triggered immediately by `VirtualDisplayManager` via
  `WindowAssist.virtualDisplayReady()` once a virtual display swap finishes instead of waiting
  behind display-reconfiguration bursts): while a virtual display transition is in flight,
  `screensChanged()` defers so windows aren't refitted onto a half-configured display, and
  `screenLayout()` never falls back to the built-in display while Casement's owned virtual display
  isn't in `NSScreen.screens` yet. Filled windows are filled again (`WindowFillLedger.refits`,
  prioritising the focused window first and pruning closed windows from the ledger) when the screen
  they were filled to changed shape or went (a rotated iPhone, a new Display Size, the virtual
  display made again), wherever macOS moved them, and when they're still where they were put but
  now belong on another screen (the virtual display arrived); a window the person moved while its
  screen stayed is left alone. `setFrame` checks the read-back frame and sends `AXSize`/`AXPosition`
  a second time if cross-display or portrait↔landscape clamping stopped it short, and a single
  250 ms follow-up check catches windows clamped or snapped back asynchronously by WindowServer or
  Electron apps before committing the new target. Each keeps the frame it had before the first fill
  to go back to. When the last session wanting it turns it off or ends, windows still where they
  were put go back, frontmost first, with up to 600 ms before display teardown. The host remembers
  up to 256 manually placed windows across reconnects with the same display geometry.
  With a persistent Stage Manager strip, reserve 232 points on each display, growing to the measured
  edge plus 14 points (260 maximum) only when at least **860 points** remain usable. The strip
  sits opposite a left Dock. Each reserve resets when Stage Manager settings, Dock side or display
  geometry change. Switching apps alone never triggers a refit. A same-size jump into the strip
  after minimize gets one position correction after 220 ms, using the saved placement and strip
  boundary on the same display with 2 points of tolerance. A manual drag takes precedence.
  An app's open panel at launch is a standard window too, so it fills.
  Text focus counts text fields, text areas, search fields, combo boxes, secure fields and a web
  page's editable area that can take typing (enabled, `AXValue` settable, terminals excepted),
  settles for 80 ms (moving between fields passes through an element with no role), and is sent only
  on change or once in answer to a press inside the field; right after a press it counts only where
  the press landed (see Keyboard for text fields in [input.md](input.md)). **Chromium and Electron apps** (Chrome, Slack, VS Code…) keep
  their accessibility tree off unless an assistive app sets `AXManualAccessibility` or
  `AXEnhancedUserInterface`, which slows them and changes some of their animations, so the host
  doesn't, and their fields aren't reported; the FAQ tells people to use the keyboard button there.
  Checked with throwaway tools against TextEdit on this Mac (Accessibility already granted there):
  the frame set and read back exactly, and the observer reported `AXTextArea` focus. Still needs a
  device check through a real host: both, plus Stage Manager and a second display.
- **Prompt Loupe** (`PromptWatch`) uses the independent `promptFocus` capability and
  `WindowOptions.reportPromptFocus`. It reports clipped rectangles and opaque identities without
  reading prompt text. It checks Apple executable paths and Little Snitch’s signed agent identity.
  Only active secure input can enable password entry. When macOS supplies its owner, that process
  must own the prompt or be an Apple authentication service. A front System Settings sheet always
  needs this owner check. Window, activation and secure input changes trigger scans on the
  Accessibility queue. The 400 ms check runs only while subscribed, streaming and awake. A fresh
  subscription sends a snapshot and keeps the session’s revision sequence.
- **App Mode** (`RunningApps`, `WindowAssist`) requires desktop admission, both `apps` and `appMode`,
  and Accessibility permission on the Mac. `AppCommand.open` launches by bundle ID or uses the Apps
  rail activation path for a running app. The device sends `WindowOptions.focusedAppBundleID`
  to subscribe to one app on the captured display. Omitting or clearing it ends tracking.
  App Mode implies `ignoreStageManager`, which also lets Fill Windows use the entire visible frame.
  Casement Host fills an eligible standard window below the menu bar and sends its bounds, menu bar
  height and launch state in `appFocus`. When windows overlap exactly and Accessibility cannot tell
  them apart, the host reports the visible frame and skips resizing. Desktop App Mode can open
  password managers. Agent access and individual window sharing still exclude them.
- **Virtual HID probe** (DEBUG `--virtual-hid`, `VirtualHIDProbe`): creates a CoreHID virtual
  touchscreen and gamepad at launch and logs `created` or `refused`; nothing feeds them yet. It is
  the check that `com.apple.developer.hid.virtual.device` reached the profile. Plan and the
  entitlement request: [docs/research/virtual-hid.md](../research/virtual-hid.md).
- **Virtual HID** (`VirtualHIDInput`): the virtual mouse and keyboard sessions click and type
  through when the build carries `com.apple.developer.hid.virtual.device` (Virtual HID in
  [input.md](input.md); signing in [releases.md](releases.md)). A Debug build signed for development
  doesn't carry it (the App ID has "HID Virtual Device" but not its development variant), so to try
  it locally re-sign a copy: `scripts/sign-host-with-profile.sh <copy of Casement Host.app>
  <Developer ID profile>` (Developer ID identity, the profile embedded, the entitlement added; the
  copy matches the release host's designated requirement, so it shares its Accessibility grant).
  **Probe** (DEBUG `--virtual-hid`, `VirtualHIDProbe`): creates a gamepad and then a touchscreen
  three ways (no `displayUUID`, the main display's UUID as a string, as a CFUUID), logging
  `created`/`refused` and every screen's `NSScreen.touchCapabilities` before and after; it never
  sends a report. Results in [docs/research/virtual-hid.md](../research/virtual-hid.md).
- **Casement Microphone driver** (`CasementMic/`, embedded at
  `Casement Host.app/Contents/Resources/CasementMic.driver`): standalone CoreAudio HAL loopback
  plug-in built as a macOS-only `CasementMic` target with zero entitlements (`CODE_SIGN_ENTITLEMENTS
  = ""`, Developer ID + hardened runtime in `scripts/make-mac-release.sh` and
  `scripts/sign-host-with-profile.sh`, never installed during builds). Settings → Dictation → Live
  Microphone (Casement Microphone) reports `Ready`, `Not Installed`, `Update Available`, or
  `Restart Core Audio to Activate`, and lets the owner choose whether to restart Core Audio (with a
  warning that active audio apps briefly interrupt) during Install/Update or Uninstall. Switch
  Default Input While Connected is there too (Live Mic in [dictation-and-audio.md](dictation-and-audio.md)).
- **Host updates** (`VantageHost/Updates`; Sparkle 2, linked into the host target only, never the client):
  the Windows host's rules on Sparkle's machinery. `UpdatePolicy` (pure, `HostUpdateTests`): first check 2 min
  after launch, then every 24 h, an hour after a failure, none at all while Install Updates Automatically
  (`updates.installAutomatically`, on by default) is off; an unattended install needs no sessions, file
  channels, active transfers, pairing code or open window (menu, Settings, setup), all clear for 5 min,
  counted from when a device last went away too (`HostController.lastConnectionEndedAt`; availability checks
  don't count). `UpdateRow` has every state's wording. `HostUpdater` is Sparkle's `SPUUserDriver` and
  delegate, so Sparkle never shows a window, and the schedule is ours (`SUEnableAutomaticChecks` false, then
  `checkForUpdatesInBackground`): a background update ends in
  `updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)`, whose block waits for the policy, an
  asked-for one in `showReady(toInstallAndRelaunch:)`. Quitting with a background update staged installs it
  without relaunching. A copy that can't replace itself (translocated, read-only volume, unwritable folder:
  `canReplaceItself`) only reads the feed (`checkForUpdateInformation`), so it never asks for a password, and
  offers Download…. A latest release with no `appcast.xml` (a 404) counts as up to date. **Keys**: the public
  half is `SUPublicEDKey` in `VantageHost/Info.plist`, from the build setting `CASEMENT_UPDATE_PUBLIC_KEY`; the
  private half is in Drew's login Keychain (service `https://sparkle-project.org`, account `ed25519`), read by
  `generate_appcast`, and is never printed or copied into the repo. Sparkle can't take a key at run time, so a
  test key goes on the xcodebuild line. `SURequireSignedFeed` and `SUVerifyUpdateBeforeExtraction` sign the feed
  and check the download before unpacking it; `SUSignedFeedFailureExpirationInterval` 0 removes Sparkle's 20-day
  way out of a bad feed signature, so a lost key means every copy needs a download by hand, as on Windows.
  Sparkle compares `CFBundleVersion`, so every release raises `CURRENT_PROJECT_VERSION`; hosts before 1.4 have
  no updater and need one download by hand. UI: General › Updates, and an Update section in the menu when one
  is waiting; restarting with a device connected or files moving asks first (`UpdateRow.restartWarning`).
  Debug: nothing runs on a Debug or synthetic host without `--update-feed URL`; `--update-soon` skips the waits,
  `--update-check-now` checks as if asked, `--update-restart-when-ready` presses the button, `--preview-update
  uptodate|checking|downloading|preparing|ready|installing|manual|failed|off|none` shows a state with no
  updater behind it. A relaunch loses the command line, so a DEBUG host also reads arguments from
  `casement-host-test-arguments` beside its bundle; without it a relaunched test copy would come up as a real
  host on 47820. Sparkle writes `SU*` keys to the host's real defaults domain even from a test copy (same bundle
  id), so remove them after a test. An update test host (`--synthetic-capture` + `--update-feed`) uses a
  throwaway identity and stays out of the Keychain.

## Reboot, lock screen, and login window (what is and isn't possible)

- **Reboot**: enable Start at Login (Settings → General). After login the host relaunches
  and the client reconnects on its own (it retries for ~10 minutes and again when foregrounded).
- **Restart guard**: `RestartGuard` (host) inspects the quit Apple event's `kAEQuitReason`; while a
  device is connected, a restart/shutdown/logout (including Software Update's) gets a confirmation
  alert and `.terminateCancel` aborts it. `sudo reboot` and panics can't be caught. Toggle in host
  Settings → Restart. The Windows host can only hold a restart on Windows' own
  restart screen (see Restart guard in [windows-host.md](windows-host.md)); a forced one goes ahead.
- **FileVault** is on for this Mac and auto-login is off, so a cold boot waits at the pre-boot unlock
  screen. Tailscale (the standalone System Extension variant here) only starts after login; nothing
  user-space can pass pre-boot. macOS 26+ can unlock over SSH (`man apple_ssh_and_filevault`), which
  from afar needs a Tailscale subnet router on the home LAN. `fdesetup authrestart` works here for
  planned restarts: **Restart Safely** (`SafeRestart`, host menu / Settings → Restart / a button in
  the restart guard) prompts for the password, runs `fdesetup authrestart -delayminutes -1
  -inputplist` via `do shell script … with administrator privileges` (plist fed through a FIFO in
  a 0700 temp dir, never argv or disk), then asks loginwindow for a normal restart with a
  `kAERestart` Apple event (entitlement `com.apple.security.automation.apple-events` +
  `NSAppleEventsUsageDescription`); if that's refused the user restarts from the Apple menu. Only
  the wrong-password path has been exercised; a real staged restart still needs a check. See
  `docs/research/secure-input-and-reboot.md` §5.
- **Login window**: `SavedDevice.homeAddress` (optional LAN IP) + Log In with Screen Sharing
  (`ScreenSharingPassword.logIn`) types the password via screensharingd, trying the tailnet host
  then, after asking, the home address, which is reachable pre-login only through a Tailscale subnet
  router on the home LAN. `ScreenSharingLogIn` (2026-11-29) carries it to the end: Face ID, typing,
  then a signed availability check after 350 ms, backing off to every 2 s for up to 90 s
  until Casement Host answers. Closing the session or connecting cancels its login. One
  log-in at a time, its `progress` read by every view. From the list's menu or swipe the status
  says Typing…, Logging in…, then "⟨name⟩ is ready" with Connect (`PendingConnection`) and an × once nothing is being typed, clearing
  itself after 20 s; if the host never answers, "⟨name⟩ hasn't answered. If it logged in, check that
  Casement Host is set to open at login." **On the connecting screen** (`LogInOffer`): after 4 s of
  a Mac not answering, if its Screen Sharing port (5900) answers at the tailnet or home address
  (`ScreenSharingReachability`, a bare TCP connect, rechecked every 10 s), the overlay offers one
  button: Log In to ⟨name⟩ with a password and account name saved, else Save Password… (the
  password sheet's `.logIn` mode, both fields, Save & Log In). Never for a PC, and never without
  the tap and Face ID, since Screen Sharing also answers on a logged-in Mac with Casement Host quit,
  where the keys would land in the front app. **Not within 90 s of this session last reaching
  Casement Host** (`LogInOffer.loggedInEvidence`, 2026-11-29): the host runs only inside a logged-in
  session, so the Mac was logged in moments ago (the host quit, crashed or is restarting for an
  update) and nothing is offered; a restart to the login window takes longer, so the offer still comes
  then, and a session that never reached the host (opened at launch) is offered as before. **The
  host's goodbye** (2026-11-29, `HostStatus.goingAway`, golden vector `hostStatusGoingAway`): on its
  way out the Mac host sends every screen session one last `hostStatus` with `goingAway`
  (`quitting` for a quit by hand or an update's relaunch, else `restarting`, `loggingOut`,
  `shuttingDown` from the quit Apple event's `kAEQuitReason`; `RestartGuard.systemQuitReason`).
  `applicationShouldTerminate` answers `terminateLater` and sends it off the main actor
  (`HostController.sayGoingAway(_:to:)`, at most 500 ms), replying through
  `RunLoop.main.perform(inModes: [.common, .modalPanel])`: AppKit waits for that answer in a modal
  loop that runs no main-actor work (a `Task { @MainActor }` there hung the quit). After
  `quitting` the device offers nothing for the whole outage and the card says "Casement Host was
  quit on the Mac. Open it there to connect."; anything else, or nothing (a crash or power cut),
  keeps the 90 s rule, and whenever Log In shows the card's sentence says why ("If Studio restarted,
  log in to start Casement Host"; "Studio is restarting."). A SIGTERM or force quit says nothing.
  **Across sessions and launches** (2026-11-29): both signals used to live only in the session
  that heard them, so closing the card and opening the computer again, or relaunching Casement,
  offered Log In at once for a Mac whose host had just quit. Now a session that had the host on the
  line records when it lost it and what the host said (`ConnectionHistory.recordHostLeft`:
  `hostLastReached`, `hostGoingAway`, this device's defaults only, keyed by the computer's id), and
  a new session applies the same rule (`LogInOffer.carriedOver`): within 90 s of the last answer
  nothing is offered, and a quit holds for `quitBelievedFor`, one hour (the Mac may have restarted
  to its login window since; within one session it still holds for the whole outage). The card's
  sentence follows (`ScreenSessionModel.hostGoingAway`). Any connection clears the quit
  (`recordConnection`). Test: `LogInAcrossSessionsTests`. Checked on the iPhone simulator with the
  fixture: `--exit-after` → close the card → open again, and relaunch → open: "Casement Host was
  quit…", no Log In; `kill -9` → reopen at once: none ("answered 9 s ago"), offered ~100 s after the
  kill; a computer never connected: offered as before.
  The Windows host doesn't send it (the C# record carries the field). Checked on the iPhone
  simulator with `-VantageLogInFixture 1`: `--exit-after 20` (a real `NSApp.terminate`) → device log
  "going away: quitting", nothing offered at 115 s; `kill -9` → offered at ~95 s with the "If … restarted"
  sentence. Before this the only signal was the clock, and Screen Sharing's handshake
  before signing in didn't help (a logged-in Mac offers security types 30, 33, 36, 35; the login
  window's list hasn't been read). Before this the offer appeared 4 s into any reconnect while
  Screen Sharing was on (the integration test's "Save Password…" over a quit host). The Face ID
  reason reads "Type your password at ⟨name⟩'s login window". Checked on the iPhone simulator: the host killed mid-session gave no
  offer (`login` log: "not offering Log In: Casement Host answered 4 s ago"); with
  `-VantageLogInFixture 1` and the window shortened for the run, the offer came once it passed. In
  this run the simulator's own TCP connect to 127.0.0.1:5900 never answered (the Mac's Screen
  Sharing did answer `nc`), so the real port check needs a device. Once the host answers the session connects at once
  (`retryNow`). Debug: `-VantageLogInFixture 1` makes every computer's Screen Sharing answer and the
  typing a 1 s no-op; launch with `-VantageAutoConnect` at a port with nothing listening, then start
  a synthetic host there to watch it connect. Checked in the iPhone simulator with the fixture (offer,
  sheet, waiting, auto-connect; the list's Ready, Connect, and the not-answering ending). A real
  restarted Mac still needs a check.
- **Lock screen / password fields**: Secure Event Input blocks CGEvent keystrokes from every
  third-party app (that was the finding; on macOS 27.2 a secure field in an ordinary app took
  CGEvent keys from the Accessibility-trusted host, 2026-11-29). A host with virtual HID types
  through a keyboard macOS treats as real, which Secure Event Input doesn't stop; whether that
  reaches the lock screen (loginwindow) is untested. The host detects lock and secure-input state (`LockMonitor`; one per session, so it
  reads the lock from `CGSessionCopyCurrentDictionary` at start and each second, since a session that
  begins at a locked Mac gets no notification and used to report only a secure field). The
  lightweight Secure Input check runs every 200 ms during a session. The client shows
  a banner; the key button then types the saved password through Apple's `screensharingd` (see Mac
  shortcuts and password in [input.md](input.md)). That also works at a logged-out login window if the Mac is
  reachable, but not at FileVault pre-boot.
