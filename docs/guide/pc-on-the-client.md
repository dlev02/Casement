# Windows hosts on the client

Part of the project guide; [`CLAUDE.md`](../../CLAUDE.md) has the naming, layout and repo rules this assumes.

- **Windows hosts on the client**: what the host runs is `ClientSession.hostPlatform` in a session,
  else `SavedDevice.platform` (from `os`; "Windows" = PC, anything else a Mac). `DeviceStore.recordPlatform`
  stores what a session or the list's availability probe heard (`recordPlatforms`, nil from an old
  host = Mac), so the list shows the `pc` symbol and a PC's settings before it is next opened;
  `TailscaleDevicesSheet` adds PCs as "Windows" (`TailscaleDevice.Platform.isSupported` = Mac or
  Windows). **Names**: every user-facing string naming the host goes through `HostNoun`
  ("Mac"/"PC", `the`, `thePossessive`, …): pairing prompt, `MacScreenNote`, lock banner (Unlocking, below), session menu,
  Transfers, `FileLink` failures, device list and Mac detail, the Mac app's Session ▸ PC submenu
  and toolbar. App Intents still say Mac; widgets and the control say "Mac or PC". **Shortcuts**: the strip's shortcut items are
  slots (`HostShortcut.forItem`): spotlight = ⌘Space / Search (Win S, kVK 0x01 + ⌘), missionControl
  = ⌃↑ / Task View (Win Tab), applicationWindows = ⌃↓ / Switch Apps (Alt Tab, 0x30 + ⌥),
  showDesktop = F11 / Win D; `startMenu` (the Windows key alone: 0x37 down and up) and
  `taskManager` (Ctrl Shift Esc: 0x35 + ⌃⇧) exist for a PC only. Task Manager always runs as
  administrator on Windows 11, so on a host that says `canControlAdminApps: false` (not elevated)
  `ScreenSessionModel.sendShortcut` asks first (`adminShortcutToConfirm`, from the strip, the session
  menu and the Mac's menus alike; the strip routes shortcuts through `onShortcut`), and
  `HostStatusBanner` shows `hostStatus.blockedAdminApp` ("Task Manager runs as administrator, so
  clicks and typing don't reach it…", `AdminAppText`) until a press reaches an ordinary window. A PC
  whose Casement Host Service is connected sends `hostStatus.controlsSecureDesktop: true`: its lock
  screen and UAC prompts are in the picture and take input (no secure-desktop banner comes, since
  `isSecureInputActive` stays false). A window on the regular desktop can still exclude itself
  from capture. With `isSecureInputActive` and `canSendEscape` set, the banner offers Esc,
  including on a touch device with no hardware keyboard. This sends one unmodified key press.
  An inaccessible desktop has no such button. Neither state offers password entry or paste.
  **Unlocking** (2026-11-30): a PC's sign-in is a PIN or
  password alone, kept like a Mac's password (`DeviceSecrets.password`, no account name; Edit
  Computer's PC Sign-In, or Save Password… on the banner, whose sheet shows one field for a PC).
  The lock banner reads "The PC is locked" with `HostUnlockOffer`'s button when
  `controlsSecureDesktop` is true, and "The PC is locked. Unlock it at the PC." with no button
  otherwise (no service, or a session Remote Desktop parked that the host is still bringing back:
  Casement Host Service in [windows-host.md](windows-host.md); never a word of Remote Desktop, which
  is what parks it). `TypePasswordDecision` for a PC: `.lockScreen` at a reachable lock screen,
  `.type` (keys and Return) when unlocked, `.nothing` at an unreachable lock or a security prompt.
  `ScreenSessionModel.typeAtLockScreen` sends the keys through Casement Host as `LockScreenTyping`
  says, starting 200 ms after the helper reports a reachable lock for an automatic attempt
  (after approval when required): Backspace to raise the field (any key slides the picture away, and this one only deletes
  in a field already up), 900 ms, Ctrl A and Backspace to clear, 80 ms, one character every 30 ms,
  then Return only while the PC still says locked: after 150 ms, or for a PIN of digits after up to
  2.5 s, since Windows signs in at a PIN's last digit and a Return sent after that would land on the
  desktop. It stops at once when the PC reports unlocked or the connection goes. The banner shows
  it like Screen Sharing's typing ("Unlocking…", "Password sent"), and Unlock Computers
  Automatically covers a PC too (`AutoUnlock.Lock.unreachable` keeps a parked PC's first "locked"
  from counting as the status that tells a found lock from a watched one; see
  [input.md](input.md)). `-VantageHostStatus lockscreen` (DEBUG) shows a synthetic PC as locked and
  reachable. Checked on the iPhone simulator against the C# synthetic host, whose input log showed
  the scan codes in that order and timing. With the simulator's Face ID enrolled and a
  synthetic lock, the host received no keys while approval was pending. After a match, the
  fourth PIN digit arrived about 1.1 s after the wake key. Reporting an unlock then suppressed
  Return. Unlocking during approval dismissed the prompt without a key.
  **Still to check on a real PC**: whether
  Backspace raises the field, the 900 ms, a PIN's sign-in at its last digit and Ctrl A in the PIN
  box all need the test PC. The Windows host maps ⌘ to the
  Windows key literally, so shortcuts are sent as written. `StripItem.label(for:)`/`detail(for:)`/
  `symbol(for:)` name an item per host (nil = any host, for the default editor);
  `keycapText(for:)` draws a PC's modifiers as "ctrl"/"alt"/"win" (and Escape as "esc" for every host); **your own shortcuts** on a PC go out as written, ⌘ being the Windows key, and read
  "Ctrl+Alt+Shift+Win+Key" (`ShortcutNotation`); App Keys shows only your shortcuts for every app
  there, since a PC host doesn't list apps (`AppKeys.keys(platform: .windows)`; the session never
  offers apps for a PC, `isAppsAvailable`), and its strip item shows `star.square` with no ⌘; "+" there
  opens a New Shortcut that starts empty, in PC notation, with no For picker (Every App) and no ⌘
  symbol, and it's saved as made for a PC so Settings writes it as Ctrl+D (input.md, Your own
  shortcuts); strip modifiers are always sent
  as labelled. `StripItem.unavailable(on:)` joins `unavailableHere` with what the host can't use
  (a Mac: Start, Task Manager; a PC: Type Password) for the strip and the per-device
  editor; the default editor shows everything. Both standards gained Start and Task Manager
  (`standardHistory`, `macStandardHistory`). **Audio and display fitting** are gated on what the
  host advertises, not its platform: a PC (Casement Host 1.3+) sends `HostCapabilities.audio` and
  answers `audioRequest` like a Mac, so the strip item, session menu and Mac menu bar show "PC
  Audio" (`label(for:)`; dimmed with `MacAudioToggle.unavailableReason` on a host without audio),
  and the Mac client's detail pane has Play PC Audio (`SavedDevice.playMacAudio`) and Fit Display
  (`SavedDevice.useVirtualDisplay`), both on by default as for a Mac (Fit Display since 2026-11-23: the PC's own 16:9 mode
  showed letterboxed with a tiny taskbar on an iPad; Host 1.8+ matches mode and scale to the
  device) until the person turns them off (`playMacAudioChosen`, `fitDisplayChosen`, set by Edit Computer, the session
  menu, the Mac's Session menu and device pane; see Virtual display in
  [connection.md](connection.md)). Fit Display is also toggleable live from the session menu and
  the Mac's Session menu (and edited in the Edit sheet as "Fit the PC's display to this screen"):
  turning it on sends `SelectDisplay.useVirtualDisplay = true` + `fitViewport`, and turning it off
  sends `selectDisplay(useVirtualDisplay: false)` (a PC restores mode and scale on that alone,
  without an extra `restoreDisplays`), gated on `canManageVirtualDisplay`. **Mac-only features** a PC
  hides: Log In with Screen Sharing
  (`ScreenSharingPassword.canLogIn`), home address, codec choice; dictation on the PC falls back to
  this device since a PC advertises no `dictationEngines`. Sleep Display and Lock stay. **⌘ acts as Ctrl** (`SavedDevice.commandSendsControl`, nil = on; Edit sheet toggle
  for a PC): `KeyRemap` swaps 0x37↔0x3B, 0x36↔0x3E and the ⌘/⌃ bits for keyboard keys only (the
  iPad's hardware keyboard in `InputController.key(hidUsage:)` + `RemoteInteractionView.heldModifiers`,
  the Mac client through `KeyTranslator`, where a PC uses its own setting instead of Settings' Swap ⌘
  and ⌃, and ⌘V paste-through watches for Ctrl+V); strip modifiers and shortcuts never go through it.
  Test: `KeyRemapTests`. Checked against the Windows synthetic host's input log (`--input-log`):
  every PC shortcut and remapped ⌘/⌃ key arrives as the scan codes above.
