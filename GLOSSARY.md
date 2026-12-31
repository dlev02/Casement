# Casement

Casement lets a person see and control their own Mac or Windows PC from an iPhone, iPad, Mac or Apple Vision Pro, over their own Tailscale network or, once paired, their own local network, and nothing else. Terms use the words the apps show; the code's older name is noted where it differs (the code still says Vantage, see [ADR-0003](docs/adr/0003-code-keeps-the-vantage-names.md)).

## The two apps

**Casement**:
The app on iPhone, iPad, Mac and Vision Pro that shows a computer's screen and sends it input. Code name: `Vantage`.
_Avoid_: Vantage, Porthole, the client (in anything a person reads)

**Casement Host**:
The app on the controlled computer, a menu-bar app on a Mac and a tray app on Windows, that streams the screen, takes input and moves files. Code name: `VantageHost`, `WindowsHost`.
_Avoid_: Vantage Host, server, agent, helper

**Computer**:
A Mac or PC that someone controls with Casement, the desktop or laptop at the other end, running Casement Host. Text people read names it by platform where it can (**the Mac**, **the PC**, never "Windows machine"). Code and the project guides call it the host.
_Avoid_: host (outside the name Casement Host), device, machine, server

**Device**:
The iPhone, iPad, Mac or Vision Pro in the person's hand (or on their face) running Casement. A Mac can be either: the MacBook controlling the Studio Mac is the device, the Studio Mac the computer.
_Avoid_: client (in anything a person reads), computer

**Saved computer**:
A computer in Casement's list, with its address, name and per-computer choices (control strip, sound, Curtain, display fitting). Code name: `SavedDevice`.
_Avoid_: saved device, host entry, bookmark

**Local and VPN connection**:
A connection to a Mac outside Tailscale: straight across the home network or a cable (found over Bonjour by its key), or over the person's own VPN at its private address, always encrypted end to end by Casement and only from a device that paired already or brings the pairing link ([ADR-0001](docs/adr/0001-tailscale-only.md)). Settings call it Local and VPN Connections (Casement Host) and Local Network (Casement, the Bonjour part). Code: `PeerReach.privateNetwork`, `HostRoute`, `SessionCrypto`.
_Avoid_: LAN mode, direct mode, offline mode

**Private address**:
A saved computer's address on the person's own VPN or home network (an IP or name, optionally with `:port`), tried after the Bonjour route and before Tailscale, tested when saved. Never a Tailscale or public address. Code: `SavedDevice.privateAddress`, `HostRoute.Kind.privateAddress`.
_Avoid_: direct IP, LAN address, home address (that is `homeAddress`, where Screen Sharing answers at the login window)

**Trackpad & Keyboard**:
Using a device as a Mac's trackpad and keyboard with no picture, from the Mac's menu in the list. Code: input-only session (`ClientFeatures.inputOnly`, `SessionAdmission.Kind.inputOnly`).
_Avoid_: headless mode, remote, input mode

**External display**:
A monitor or TV connected to an iPhone or iPad by cable or AirPlay, where a screen session shows the computer at the display's own size and shape while the device becomes its trackpad and keyboard. Settings → External Display. Code: `ExternalDisplay`, the external display scene.
_Avoid_: second screen, desk mode, DeX mode, mirroring (mirroring is what iOS does when Casement doesn't take the display)

**Deck**:
What the device shows when it is only the computer's trackpad and keyboard: the control strip over a trackpad, the on-screen Mac keyboard, or both (Trackpad & Keyboard, an external display, an iPhone Duo folded like a laptop). Code: `TabletopDeck`, `TabletopDeckMode`.
_Avoid_: lower half (only right for the fold), input panel

**Paired device**:
A device that a computer's Casement Host trusts, after one pairing. Casement Host lists them as Paired Devices.
_Avoid_: client, trusted client (in anything a person reads)

**Welcome**:
What Casement shows the first time it opens with no computers saved: a short greeting (the mark's pane swinging open), then one card saying what Casement is, then Set Up a Computer. Code: `FirstRun`, `OpeningGreeting`, `WelcomeCard`.
_Avoid_: onboarding, tutorial, intro (in anything a person reads)

**Set Up a Computer**:
The steps from nothing to the first session (install Casement Host, Tailscale, add the computer, pair and connect), each checking itself off. Opens after the welcome and from Settings, the Help menu on a Mac, and the empty list. Casement Host's own window is Set Up Casement Host. Code: `SetupGuide`, `ComputerSetupStep`.
_Avoid_: wizard, onboarding, getting started

## Connecting

**Tailnet**:
The person's own Tailscale network. Casement connects only to computers on it ([ADR-0001](docs/adr/0001-tailscale-only.md)).
_Avoid_: VPN, network, LAN

**Pairing**:
The one-time step where a device proves itself to a computer with the pairing code the computer shows (typed over Tailscale, or scanned or pasted as the pairing link anywhere), or through the Apple Account it shares with a Mac; afterwards the computer trusts that device's key.
_Avoid_: sign-in, login, linking

**Apple Account pairing**:
Pairing without a code between a Mac and a device signed in to the same Apple Account: Casement Host for Mac keeps a secret in iCloud Keychain (Settings › Devices › Pair My Devices Automatically) and the device proves it, as with a pairing link. The interface says "Through your Apple Account". Code: `AccountPairing`, `AccountPairingGate`, `AccountPairingKeychain`, `PairingMethod.appleAccount`.

**Pairing code**:
The six-digit code Casement Host shows while pairing, accepted over Tailscale only. It runs out after ten minutes and is used up by one pairing. Only the six digits: the QR code beside it is the **pairing QR code** (Add Computer → Scan Pairing QR Code), and what it holds is the pairing link.
_Avoid_: PIN, password, "pairing code" for the QR code

**Pairing link**:
The `vantage://pair?…` link Casement Host for Mac shows as a QR code beside the six-digit code (and behind Copy Link): the computer's key, which the device pins before it connects, and a one-time secret the device proves over the handshake. Works off Tailscale; ten minutes, one pairing, burned by one wrong proof. Code: `PairingLink`, `PairingLinks`, `Hello.pairingLink`, `Authenticate.pairingProof`.
_Avoid_: invite, token, magic link

**Route**:
How a device reached a computer, named the same everywhere it shows (cards' glyph and VoiceOver, Info, Check Connection, the session panel and its connection details, Casement Host's menu and Paired Devices): **Tailscale**; **Local Network**, on the home network or a cable (found over Bonjour on the device; an address on one of the Mac's own Wi-Fi or Ethernet networks to Casement Host); **Private Address**, any other address outside Tailscale (a VPN, a saved non-Tailscale address). A test host on loopback reads **This Mac**, in DEBUG builds only. Code: `ConnectionHistory.Route` (Casement), `RouteName` (Casement Host).
_Avoid_: Local or VPN, Saved Address, LAN, direct

**Needs pairing**:
What a card, Info and Check Connection say about a computer that answers but hasn't paired this device.
_Avoid_: Pair to connect, unpaired

**Host identity**:
The key a computer proves it holds on every connection, remembered from the first one. A different key shows as "Identity changed" until the person chooses Forget Identity.
_Avoid_: fingerprint (that is how the identity is displayed), certificate

**Admission**:
What Casement Host decides when a device connects: refused (an older protocol, a bad signature, no or a wrong pairing code), or admitted as an availability check, a files-only session, a screen session, a window session or Trackpad & Keyboard, which the connection then runs as. Code name: `SessionAdmission` on Windows, the handshake in `HostSession` on the Mac.
_Avoid_: login, authentication (one step of it), handshake (the messages, not the decision)

**Last screen**:
A small picture of what a computer showed when this device last saw it, on its card and row in the list and in its Info. Kept on that device only; Settings → Privacy & Security → Show Last Screen. Code: `LastScreenStore`.
_Avoid_: preview, thumbnail, snapshot (in anything a person reads)

**Cover**:
What a computer's card, row and Info show in the picture's place when the person chooses: one of Casement's drawn covers (in its own colours or the accent's) or a photo from that device, instead of the last screen. The choice syncs; a photo stays on the device that chose it. Its menu → Choose Cover…, or Edit Computer → Appearance → Cover. Code: `ComputerCover`, `ComputerCoverStore`, `ComputerCoverPicker`.
_Avoid_: wallpaper, background, theme

**Info**:
A saved computer's own page (its menu → Info; Get Info on a Mac): the last screen, what the computer is, live status, round actions (Connect, Trackpad & Keyboard, Send Files, Check Connection), then the facts in groups. Code: `DeviceInfoSheet`, `ConnectionCheck`.
_Avoid_: details, properties

**Availability check**:
A short connection Casement makes to see whether a saved computer is reachable and what it is, without opening its screen. Code name: probe.
_Avoid_: ping, status check

**Screen session**:
A connection that shows a computer's screen and sends it input. With a current Casement Host, ending one doesn't stop files already moving.
_Avoid_: stream, remote session, connection (when files-only sessions are also in play)

**Window session** (Open a Window…):
One window of an app running on a paired Mac, shown and controlled in Casement. Each connection has a fresh picker and keeps its own selection. Several can sit beside one another and a screen session.
_Avoid_: moving the app, installing the app, Fill Windows (a different feature)

**App Audio**:
Sound from the app that owns the selected window, including that app's other windows. Off until the person turns it on.
_Avoid_: tab audio, sound from only this window

**Browser link** (Share a Window…):
A temporary invitation from Casement Host for Mac. Anyone with it can see one window in a browser through a trusted sharing server, one guest at a time. The owner can allow clicks in that window after checking the guest's code.
_Avoid_: pairing link (gives a device a way to pair), public desktop access

**Handoff**:
Another device opening a computer's screen takes it from the device that had it: one screen session per computer at a time. The device that had it says "Now on ⟨device⟩" and stays put until Use Here takes it back. Files-only sessions, availability checks and Trackpad & Keyboard never take or lose the screen. Code name: `SessionHandoff`, `ScreenHandoff`.
_Avoid_: kick, steal, takeover (in UI text)

**Files-only session**:
A connection that moves files to or from a computer without opening its screen.
_Avoid_: background session, file session

**File channel**:
The second connection beside a session that carries files, so a large file never holds up the screen or the pointer.
_Avoid_: media channel, bulk connection

## In a screen session

**Screen**:
What the person sees and controls in a session: the computer's desktop as Casement shows it ("the Mac's screen").
_Avoid_: picture, video, stream, remote display

**Display**:
A physical or virtual panel attached to the computer, such as a Mac's built-in display or a PC's monitor. A display can sleep or be fitted; the screen is what Casement shows of it.
_Avoid_: screen (for the panel itself), monitor (unless it really is one)

**Control strip**:
The floating row or column of buttons over the screen (shortcuts, keyboard, dictation, files, sound) that docks in a corner and can be rearranged per computer. Code name: `ControlStrip`.
_Avoid_: session controls, toolbar, dock, palette

**Going away**:
What Casement Host tells a session as it quits: quitting (the Mac stays logged in), or the Mac restarting, logging out or shutting down. Decides whether the device offers Log In. Code: `HostStatus.goingAway`, `HostGoingAway`.
_Avoid_: goodbye reason, shutdown notice

**Session menu**:
The menu at the end of the control strip with everything else a session can do: on the Mac (also the menu bar's Session menu) and Vision Pro. On iPhone and iPad the same button opens the session panel.
Its button is named Session Panel on iPhone and iPad and Session Menu elsewhere.
_Avoid_: more menu, overflow menu, Session Options

**Session panel**:
What the control strip's session button opens on iPhone and iPad: the computer's name and how it's connected (route, round trip, encrypted, and when the computer has lowered the picture for the connection), big round toggles for the things done most (sound, microphone, touch mode, Curtain, keyboard, Disconnect), Display and Quality, then the rest of the session menu one tap down. A short sheet on an upright iPhone, glass beside the strip elsewhere. Code name: `SessionPanel`.
_Avoid_: quick panel, control center, overlay

**Display Size**:
While the computer's display is fitted to the device, how much fits on it: **Larger Text**, **Default** or **More Space**, or a size between two of them on the slider, per computer. The device asks for its own size in points scaled by 0.8 or 1.25, keeping every pixel. Code name: `DisplaySize`, `SavedDevice.displaySizePosition`.
_Avoid_: resolution, zoom, scale

**Select Text**:
Freezes the computer's picture with Apple's Live Text over it, to select and copy text the computer won't let you select (a serial number in a dialog, words in a picture). Read on the device; nothing reaches the computer until Done. iPhone, iPad and Vision Pro. Code: `ScreenSessionModel.beginSelectText`, `SelectTextScreen`, `StripItem.selectText`.
_Avoid_: OCR, screenshot, Live Text (Apple's name for the technology, not the feature)

**Touch mode**:
How fingers on the screen act: **Trackpad** moves the pointer like a laptop trackpad, **Direct Touch** clicks where the finger lands. A mouse, a trackpad and the Pencil always point where they are. While a mouse or trackpad is connected, fingers touch directly whatever the mode (Direct Touch with a Mouse or Trackpad, on by default).
_Avoid_: input mode, pointer mode

**Mac Touchscreen**:
Fingers on the picture reach a Mac on macOS 27 as real touches, through a touchscreen Casement Host makes for the display being shown, so the Mac's own touch behaviour applies: drag a window by its title bar, resize it from an edge, pinch, touch and hold for the menu. Used in Direct Touch, on iPhone and iPad, when the Mac offers it; a setting in Controls, on by default. Code: `VirtualTouchscreen`, `touchEvent`, `FingerTouches`.

**Touch and Hold**:
What a finger held still does: picks up what's under the pointer to drag it (the default), or a secondary click. Code: `TouchAndHold`.
_Avoid_: long press (in UI text), press and hold

**View Only**:
A session that shows the screen and sends no input.
_Avoid_: read-only, spectator mode

**Fit the display**:
Making the computer's display match the shape of the device's screen for the session, then putting it back: a virtual display on a Mac, and on a PC a virtual display of the device's own pixels when Casement Virtual Display (the PC's driver) is installed, else a change of display mode and scale. The switch is **Virtual Display** for a Mac and **Fit Display** for a PC, everywhere it appears.
_Avoid_: resize, match resolution, "Fit the PC's display to this screen"

**Quality**:
How a session trades motion against detail, per computer: **Fluid** keeps motion smooth, **Balanced** (the default) adapts and sharpens a screen once it stops moving, **Sharp Text** keeps text crisp at some cost to motion. Code name: `QualityPreset` (`motion`, `auto`, `text`).
_Avoid_: preset, resolution, bitrate mode

**Curtain**:
While a device is connected, the computer's displays go black and its own keyboard and mouse stop working, so nobody at the computer sees or interrupts the session. The screen in Casement stays the same.
_Avoid_: privacy screen, blackout, screen lock

**Apps rail**:
The apps open on the Mac, shown as icons in a glass rail that comes out of the Apps item in the control strip (a small fanned stack of the front apps' icons). Tapping one brings that app to the front on the Mac; touch and hold hides or quits it. iPhone and iPad, Macs only. Code name: `RemoteApps`, `AppsRail`.
_Avoid_: app switcher, dock, launcher

**Shortcut** (your own):
A key with modifiers that you name and give a symbol, for every app or one app on the computer, made in Settings → Controls → Shortcuts. It can go on the control strip and shows among the app keys. Not to be confused with Apple's Shortcuts app or the computer's own shortcuts the strip sends (Spotlight, Mission Control). Code name: `CustomShortcut`, `ShortcutLibrary`.
_Avoid_: macro, hotkey, custom key

**App keys**:
The row of shortcuts for the app in front on the computer: built-in keys for common apps, then your own shortcuts for that app and for every app. It follows the front app. Opened from the strip's App Keys item, and above the keyboard on iPhone. Code name: `AppKeys`, `AppKeysRow`.
_Avoid_: app shortcuts bar, touch bar

**Key row**:
The row above an iPhone's software keyboard in a session: esc, ⌃ ⌥ ⇧ ⌘, the app keys, and Hide Keyboard. The control strip steps aside while it's up. Code name: `AppKeysRow(style: .keyboard)`, `KeyRowAccessory`.
_Avoid_: accessory bar, toolbar

**Prompt Loupe**:
A closer view of a permission or password prompt on the Mac's screen. Casement Host reports its location without reading its text.

**App Mode**:
A screen session that follows an app on the Mac. The device still receives the desktop picture. Open a Window uses a separate window session.

**Pinned app**:
A Mac app saved to Casement's Home screen, widgets, Quick Actions, and Shortcuts for one-tap launch into App Mode. Code: `PinnedMacApp`, `PinnedAppsCatalog`, `PinnedAppsStore`.

**Fill Windows**:
A per-computer choice that makes each window you bring forward on the Mac fill its screen (below the menu bar, clear of the Dock and, on wider displays, the Stage Manager strip), so a phone always shows one big window. Casement Host puts the windows back when it's turned off or the session ends. Not full screen. Code name: `SavedDevice.fillWindows`, `WindowAssist`.
_Avoid_: maximize, zoom, full screen

**Mac Audio / PC Audio**:
The computer's sound, played on the device during a session.
_Avoid_: sound streaming, remote audio

**Dictation**:
Speaking into the device to type on the computer, transcribed either on the device or on the Mac.
_Avoid_: voice input, speech-to-text

**Dictation History**:
The last 30 dictations sent from a device, kept on that device only, to copy or send again.
_Avoid_: transcript log, recents

**Type Password**:
Typing a password saved on the device into that computer, through Screen Sharing when the Mac's lock screen or a password field blocks ordinary typing. The control strip's key button is Type Password.
_Avoid_: autofill, password manager, key button

## Files

**Transfer**:
One file moving between a device and a computer, in either direction. One cut off by a lost connection is **paused** and resumes where it stopped.
_Avoid_: upload, download, job

**Run of files**:
The files sent or received together since the last time nothing was moving, shown as one summary ("Sending 3 of 12").
_Avoid_: batch, queue

**Receive folder**:
Where a computer saves files that arrive: Downloads unless the person chose another folder (Casement Host's Settings › Files › Receive Folder). Casement never says files went to Downloads, since it doesn't know which folder was chosen.
_Avoid_: inbox, drop folder

## On the computer

**Setup window**:
Casement Host's first-run checklist of what it needs (Screen Recording, Accessibility, Tailscale, a paired device), which reopens when a step goes missing.
_Avoid_: onboarding, wizard

**Restart guard**:
Casement Host holding a restart, shutdown or sign-out while a device is connected, so the person at the computer can cancel it.
_Avoid_: shutdown blocker

**Restart Safely**:
Restarting a FileVault Mac so it skips the unlock screen at startup and reaches the login window, where Log In with Screen Sharing can sign in.
_Avoid_: auth restart, remote reboot

**Report** (Report a Problem):
One text file a person makes in Casement (Settings › Help › Report a Problem) or Casement Host (Settings › Help, or More › Save a Report…) and sends themselves: what happened, versions, settings, recent connections without names or addresses, crash reports and the recent log. Code: `ProblemReport`.
_Avoid_: diagnostics bundle, logs (for the whole file), crash report (MetricKit's are one part of it)
**Agent**:
An AI tool on the computer (Claude Code, Codex, Cursor, Antigravity) that Casement Host lets see the screen and use it, with its own token and permissions, while the person watches from a device.
_Avoid_: bot, AI, assistant

**Approval**:
An agent asking first (to use an app, to open something), answered by the person on the Mac or a device, never by the agent: Deny, Allow (once) or Always.
_Avoid_: permission prompt, confirmation

**Borrow the pointer**:
An agent clicking, dragging, scrolling or hovering at a point with the Mac's one pointer, only while nobody is using it, and putting it back after.
_Avoid_: take control, steal the cursor

**Agent report**:
A problem an agent wrote down (`report_problem`), kept on the Mac until the person reads it and sends or deletes it.
_Avoid_: feedback, bug report, ticket

## Building and testing

**Synthetic host**:
A debug copy of Casement Host that streams a test pattern and never touches the real displays, keyboard or Keychain, for tests and screenshots.
_Avoid_: mock host (that is a test double inside the test suites), fake host

**Golden vectors**:
Recorded wire messages that the Swift code (Casement and Casement Host for Mac) and Casement Host for Windows' C# code must each read and write the same way, so every computer speaks one protocol.
_Avoid_: fixtures, snapshots
