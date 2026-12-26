# Running hosts and the app end to end

Part of the project guide; [`CLAUDE.md`](../../CLAUDE.md) has the naming, layout and repo rules this assumes.

## Running for real

The host needs two TCC grants the first time: Screen Recording and Accessibility (for CGEvent). The
menu-bar UI surfaces both with buttons. Tailscale must be running on both devices. Unattended access
(login-window capture, FileVault reboot recovery) is deliberately out of scope for v1 — see the
research notes.

**Keychain experiments**: use a throwaway item in the login Keychain, never change an item's access
rules (`kSecAttrAccess` in an update raises a system dialog even with interaction off), and never
kill a process stuck on a prompt: that crashed `securityd`, and its restart locked the login Keychain
until the password was entered again. Results from a keychain made with `security create-keychain`
don't carry over: there another program's overwrite was readable by the owner, while in the login
Keychain it wasn't.

## Headless end-to-end testing (no permissions needed)

For an optimized session regression check, run
`xcrun swift test -c release -Xswiftc -DDEBUG --filter HostSessionTests` in the root package.
This compiles the tests with optimization while retaining their synthetic hosts and fixtures.
The shipping clients have stricter pairing rules for loopback. Keep the test flag out of Xcode
Release builds.

Build the host for a test run with the plain `xcodebuild build … -scheme VantageHost` (team
signing). A host built unsigned (`CODE_SIGNING_ALLOWED=NO`, what `CI=1 scripts/check.sh` does) is
ad-hoc signed, so a real host reading its identity from the login Keychain
(`HostController.loadIdentity`) raises a password prompt on the Mac and the process sits in
`SecItemCopyMatching` forever, listening on nothing; never kill one (see Keychain experiments
above), answer the prompt. A synthetic host never touches the Keychain: its identity is a key file
of its own, `~/Library/Application Support/Vantage Host/Synthetic/device-identity`
(`SyntheticHostEnvironment.loadOrCreateIdentity`, mode 0600 in a 0700 folder, made on the first
launch and kept, so a device that saved a synthetic host keeps matching it; delete the file to give
it a new identity, or launch with `--fresh-identity` for a throwaway one that a simulator which
already saved the shared host meets as a new computer instead of refusing it), so an unsigned synthetic host streams with no prompt. Hosts launched together
(the UI tests start several) take turns through `device-identity.lock` beside it and link a
privately written temporary file into place, so they all come up with the one identity and none
overwrites another's; an existing file is checked before it's trusted (a regular file of the
user's, 32 bytes, mode 0600: a drifted mode is put back, anything else replaced, and the
`controller` log says which). Synthetic hosts used the real host's Keychain identity before
(2026-11-09), so a simulator that connected to one earlier keeps refusing with "identity has
changed" until that saved identity is gone: choose Forget Identity on the saved computer (Edit
Computer), or uninstall Casement from that simulator (`xcrun simctl uninstall <sim>
me.drewlevinson.casement`, which the UI tests reinstall) so its saved devices go with it.
`codesign -dv` on a host that will run for real should say `TeamIdentifier=7BVMD7TA97`.
The file tests expect the host's `--send-file-on-connect` file to be named `Quarterly Report.pdf`.
Only the host is ever built unsigned: the simulator app keeps its device identity in the
simulator's Keychain, which an unsigned app can't use, so every launch would be a new, unpaired
device and the tests would fail with "Incorrect pairing code"; run `xcodebuild test -scheme
VantageUITests` without `CODE_SIGNING_ALLOWED=NO` (simulator signing is ad hoc and never touches
the Mac's Keychain), uninstall the app from the simulator first, and start fresh hosts, since a
fixed pairing code is used up by one pairing.

The Mac session itself is also covered without a simulator: `HostSessionTests` (root `xcrun swift test`)
run the real `HostSession` over loopback on the synthetic environment (pairing, the stream's first
messages and keyframe, display sleep and wake, a missing picture), the way the Windows host's
`HostListenerTests` run its session; `CaptureLifecycleTests` and `VideoPacerTests` check the two
modules behind it on a fake clock, frame source and encoder (the retry backoff, the no-frame
rule, a restart whose targets all fail, a frame delivered during a start and one from a target
that then failed, a restart during recovery that takes its time to fail, a dropped frame, a
keyframe on a still screen, a stalled encode under still frames, a late answer from a written-off
encode, a pending frame kept through still frames) in milliseconds, and `VideoPacerTests` runs the
real VideoToolbox encoder once, to show the decoder configuration still reaches the device when
the first encode was written off; `HostSessionTests` also shapes the synthetic screen like
ScreenCaptureKit where a race needs it (`TestHost(stopDelay:)`: a capture whose first stop takes
a while, with a wake meanwhile, to show the replacement survives; `startDelay:`: a capture still
starting when the device is removed, to show it is stopped once it exists; `frameLimit:` with
`lostAnswer:`: a still screen and an encoder answer that never comes, to show the session's stall
watch alone brings the picture back). `SyntheticIdentityFileTests` launch the identity file's
read-or-create 32 times at once and check the repairs above.

The simulator cannot route to the Mac's Tailscale interface, so test over loopback (the host accepts
loopback peers in addition to tailnet peers):

```
open -n ".deriveddata/Build/Products/Debug/Casement Host.app" --args --synthetic-capture --port 47821 --pairing-code 246810
xcrun simctl launch <sim> me.drewlevinson.casement -VantageAutoConnect 127.0.0.1:47821 -VantagePairingCode 246810
```

`--synthetic-name "Office PC"` has a synthetic host call itself that instead of "Studio", so two
test hosts can be told apart on a device (a PC's link sheet then says "Ends your session with Office PC").
`--host-model "MacBook Pro (14-inch, Nov 2023)"` (DEBUG) has a synthetic host report a model
(`AuthResult.hostModel`) so cards show one; without it a synthetic host sends none.
`--synthetic-capture` streams a rendered test pattern and never touches ScreenCaptureKit, so the
whole encode → transport → decode → display path runs without Screen Recording access.
`--synthetic-fits-display` (DEBUG) has a synthetic host offer to fit its pretend display to the
device (Virtual Display and Display Size). The client's `-VantageReportLoss <seconds>` reports lost
frames for that long after connecting, so the host lowers the picture and the session panel says so.
`-VantageDropFirstKeyframe 1` keeps the first keyframe from the decoder, which then draws on blank
grey as one that lost its reference picture does: the device log says "the picture is 95% blank
grey… asking for a keyframe" within a second and the picture is whole again (`PictureCheck`).
With `--synthetic-capture`, add `--synthetic-prompt` or `--synthetic-prompt password` to set
secure input and report a centered password target when subscribed. Use `--synthetic-prompt permission`
for a permission target without secure input. The target describes the test picture without drawing
a dialog. For App Mode, open `at.studio.AsideBrowser` or request its icon by bundle ID. Quitting
and reopening the fixture exercises launch, missing window and ready reports.
`--synthetic-app-cycle <seconds>` (DEBUG) has a synthetic host's thirteen pretend apps
(`SyntheticApps`, drawn icons, under the real apps' bundle ids so App Keys shows their built-in keys)
change which is in front that often while a device watches the Apps rail or App Keys, and `--synthetic-text-focus` reports a text field focused 250 ms after one click and unfocused
after the next (pair it with the client's `-VantageIgnoreHardwareKeyboard 1`); both log in the
`apps`/`windows` categories, as does Fill Windows being turned on or off.
A DEBUG synthetic host (no input injector) logs each key event it receives in the `session`
category ("synthetic key 0x03 down modifiers 2"; modifiers are `KeyModifiers` bits: ⇧ 2, ⌃ 4, ⌥ 8,
⌘ 16), which is how to check what a shortcut or app key sent. The device tools can't rotate the
simulator or press hardware-keyboard chords. **Rotating**: `scripts/sim-rotate.sh <udid>
<portrait|left|right|upsideDown>` turns an iPhone or iPad simulator without touching the app on it:
it runs only `SimulatorRotation/testRotate` (`Tests/VantageUITests/SimulatorRotation.swift`, skipped
in ordinary UI test runs) from a copy of the UI tests' `.xctestrun` (`SimRotate.xctestrun` beside it)
whose target app is the test runner, so a running Casement and its session stay up (the process id
doesn't change). The first run builds the UI tests for testing into `.deriveddata` (`REBUILD=1` to
redo it); after that a turn takes about 6 s. Hardware-keyboard chords still need a throwaway UI test
(`XCUIApplication(bundleIdentifier:).typeKey(_:modifierFlags:)` against the running app, which
reaches a shortcut editor that's recording). Run sessions with `-VantageIgnoreHardwareKeyboard 1`
so the picture behaves as on an iPhone without a keyboard (it never takes first responder; input.md).
Select Text's Live Text runs in `mediaanalysisd`, which a slim simulator switches off with the rest of
simslim's `photos` category ("Live Text failed: Couldn't communicate with a helper application." in the
app's log): slim one for it with `--except icloud,store,photos`. The device tools can't press a hardware
chord; Axiom's `xcui key-combo --modifiers 224,226,227 --key 22 --udid <sim>` sends ⌃⌥⌘S (and `xcui key 41`
Escape), each through a keyboard that connects only for that command.
`--synthetic-image <png>` (DEBUG) streams that picture instead, and the pretend display takes the
picture's size at 2x (a 2752 × 2064 picture fills a 13" iPad in landscape). The README screenshots
use it with the made-up desktops in `docs/images/source/` (HTML, rendered with headless Chrome:
`"Google Chrome" --headless=new --force-device-scale-factor=2 --window-size=1376,1032
--screenshot=out.png file://…/mac-desktop.html`); never screenshot a real desktop for the README.
Render the desktop at the shape of the session area so the picture fills it: upright on an iPhone
18 Pro that's 402 × 670 pt above the strip (`--window-size=536,893`, which takes the page's
portrait layout), sideways 732 × 402 pt (`--window-size=1311,720`).

**Update-log pictures** (DEBUG, 2026-11-29): the client's `-VantageDemoRoutes 1` names a loopback
test host by the route it stands for (Tailscale, with `100.64.0.10` in the connection figures and
Check Connection's Tailscale row) instead of "This Mac"; `-VantageAddressTestFixture <ms>` makes
Edit Computer's Private Address test answer "Reached in <ms> ms" without the network and stay on
it; `-VantageDemoICloud 1` has Settings' header say "Synced with iCloud"; `-VantageDeviceName <name>`
is what the Mac shows for the device (a simulator otherwise sends its own name, where a real iPad
sends "iPad"); `-VantageLogInFixture 1` also makes Check Connection's Screen Sharing row pass
without trying port 5900; and `-VantageIgnoreHardwareKeyboard 1` also brings back the deck's keys
and mode switch. On the host, `--demo-routes` names a loopback device's route Tailscale in the
menu, `--show-pairing-code` opens Pair a Device at launch with a real code, countdown and QR code,
`--preview-update uptodate` fills General's Updates section, and `--agents-demo` adds an idle Codex
and shows Settings › Agents' address as `127.0.0.1:47810` whatever `--agents-port` is. A synthetic
host's per-port suite keeps a paired device's name from its first pairing; `defaults delete
com.benjaminlevinson.vantage.synthetic.<port>` and pair again to change it.

To test against the **real** host (display capture + CGEvent input) from the simulator, launch the
Debug host with `--pairing-code 246810` and no `--synthetic-capture`, then auto-connect the
simulator to `127.0.0.1`. The simulator's identity is trusted after the first pairing. To verify
clicks without touching anything on the desktop, build `scripts/click-target.swift` (`swiftc -O`)
and run it: it floats an orange window at CG 400–700 × 300–500 and prints every pointer event it
receives; a tap in the simulator in Trackpad mode clicks at the display centre, inside that window.
Drive the simulator with Axiom's `xcui tap -x -y` (the `--label` matcher does not resolve SwiftUI
rows here). Host timing is logged as "stream setup took N ms" in the `session` category, and every
click as "pointer down/up" in the `input` category. A synthetic host runs
`HostSession` on `SyntheticHostEnvironment` (see Host environment in [connection.md](connection.md)):
a pretend display, the test pattern and a chime, no input, clipboard, curtain, dictation or
tailnet, nothing that reads the real Mac's display power or permissions, a separate trust
store, and its own identity file (above). Host synthetic
and fixed-code arguments are DEBUG-only. The debug-only `--port` override allows isolated tests alongside the normal host on 47820. Several
worktrees and agents run hosts at once, so take a port from `scripts/test-port.sh` (a free one in a
block of 10 in 47900–48899 that belongs to this checkout's path; `scripts/test-port.sh 3` skips the
first 3 for a second host) rather than a fixed number: on 2026-11-22 a fixed 47871 was already
taken by another worktree's PC host, and the Mac host that lost the race only logged "Address
already in use" every 3 s. The fixed ports in the recipes here (47821, 47822, 47862) are the
defaults for one checkout at a time; 47821–47829 is also the PC's firewall range, so the script
never hands those out. Pass `--ready-file <path>` (DEBUG) to have the host write its bound port
atomically as soon as the listener enters `.ready` instead of sleeping after launch. The host
removes the file at launch, when the listener stops or fails, and when it quits; pass a fresh path
for each launch anyway, since a file left by a crashed host is there until the new one starts. Quit the
synthetic host afterward, or launch it with `--exit-after <seconds>` (DEBUG) so it quits by itself.
**Outside-Tailscale rules over loopback** (2026-11-29): by default a DEBUG client treats a computer
saved at 127.0.0.1 like a Tailscale one (code pairing, key learned) and a DEBUG host answers its key
share. To run the rules a VPN or home-network peer meets, start the host with
`--loopback-as-private` (loopback becomes `PeerReach.privateNetwork`: key share required, paired
already or the live pairing link) and the app with `-VantageLoopbackIsPrivate 1` (no six-digit code,
no key from the network). `--print-pairing-link` makes the host print each pairing link to its own
standard output (with `--pairing-code`, made at launch and never expiring); open it on the simulator
with agent-device `open <bundle> "<link>"` or `simctl openurl`, then accept "Open in Casement?". A
synthetic host always uses made-up names ("Studio", `studio.tail1234.ts.net`, as `--demo-names`) and
lists only 127.0.0.1 as its own address, so its link, Settings and screenshots carry nothing of this
Mac's; it keeps paired devices, the pairing pause and its settings in a defaults suite of its own port
(`com.benjaminlevinson.vantage.synthetic.<port>`), so hosts in other worktrees don't overwrite or pause
each other (before 2026-11-29 they shared one suite, and a host started during another's pause never
showed a code). A
private address of `127.0.0.1:<port>` is allowed in DEBUG. Don't test with the Mac's LAN or Tailscale
address from the simulator: Little Snitch holds new processes' non-loopback traffic (the host logs
the connection and then "said nothing in time") and puts an alert on Drew's screen. Client debug
flags (`-VantageSeedSamples 1`, `-VantageSeedHost`, `-VantageAutoConnect`, `-VantagePairingCode`)
are DEBUG-only. Read unified logs with `/usr/bin/log show --info --debug` (a shell function shadows
`log` in Drew's profile), or a run's own log file: a synthetic host writes
`~/Library/Logs/Casement Host/Synthetic <port>/casement.log`, the simulator app
`<data container>/Library/Logs/Casement/casement.log` (both redacted; see
[diagnostics.md](diagnostics.md), which also has `--write-report` and `-VantageWriteReport`).

**A reinstalled host, and seeded computers** (2026-11-29): start the synthetic host with
`CFFIXED_USER_HOME` set to a new folder (a new identity file) whose `Library/Application Support/Vantage
Host/Models` is a symlink to the real one (else it downloads Parakeet); its per-port suite still trusts
devices that paired before, so delete that suite for a host that has never seen the device. To seed
saved computers for a picture, write `vantage.savedDevices` (JSON as data) into the app container's
`Library/Preferences/me.drewlevinson.casement.plist` while the app is quit, then touch the domain with
any `simctl spawn … defaults write`; a `defaults write` of the list alone after the app had run didn't
reach it. Debug: `-VantageFirstLaunch 1` and `-VantageOpenScreen greeting|welcome|setup` act once per
launch, so a session closing doesn't bring the welcome back.

## Input paths without a device (`--input-script`)

A DEBUG host plays a file of steps through a real `InputInjector` and quits
(`InputScript`; steps in its header: `wait`, `move x y`, `down`/`up`/`click <button>`, `key <code>
down|up`, `press <code> [modifiers]`, `type`, `scroll`). For virtual HID, re-sign a copy with
`scripts/sign-host-with-profile.sh` first (Virtual HID in [mac-host.md](mac-host.md)); add
`--input-path cgevent` for the other path and `--log-input-events` to log each event's path and
what the HID and session taps saw:

```
open a throwaway window of your own at a known place, then:
"<copy>/Casement Host.app/Contents/MacOS/Casement Host" --synthetic-capture --port <test port> \
  --input-script steps.txt --log-input-events --exit-after 20
```

The input is real and lands on whatever is on top. **Before every run, check that your own window
is the topmost one at every point the steps touch** (`CGWindowListCopyWindowInfo`, front to back),
and that it's the frontmost app before any key: on 2026-11-29 a Little Snitch alert (window level
1490) from another test had opened over the test window, the clicks landed on it, the first click
made it key, and the keys that followed went to it. Virtual HID input is exactly what Little Snitch
accepts, so a click there can answer it. Keep runs to a few seconds; type only harmless letters.

**The software keyboard and real key presses in the simulator** (2026-11-29): a simulator that has
seen a hardware keyboard (any `xcui key` press counts) keeps the software keyboard minimised, so the
session's keyboard and key row look down while the catcher holds first responder. Bring it back
with `xcrun simctl spawn <sim> defaults write com.apple.keyboard.preferences
AutomaticMinimizationEnabled -bool false` and `… HardwareKeyboardLastSeen -bool false`, then relaunch
the app; put both back to `true` afterwards. `xcui key <HID usage> --udid <sim>` presses a key the way
a hardware keyboard does (`--duration <s>` holds it: `xcui key 227 --duration 6` holds ⌘ through a
pairing link), and the synthetic host's `synthetic key` lines show what arrived. A host started
with `--pairing-code` pairs once by code or link; start another (or delete its suite) for the next
device.

## Face ID in the simulator

App Lock can be walked for real: `xcrun simctl spawn <sim> notifyutil -s com.apple.BiometricKit.enrollmentChanged 1`
then `… notifyutil -p com.apple.BiometricKit.enrollmentChanged` enrolls Face ID, and
`… notifyutil -p com.apple.BiometricKit_Sim.pearl.match` (or `.nomatch`) answers a prompt that's up.
Turn the lock on without Settings with `xcrun simctl spawn <sim> defaults write me.drewlevinson.casement
vantage.requireBiometrics -bool YES` and `vantage.appLockDelay -int 0` (Immediately). Leave with
agent-device `home` and come back with `simctl launch`; `app-switcher` opens the switcher from inside
the app. Unenroll with `notifyutil -s com.apple.BiometricKit.enrollmentChanged 0` and the same `-p`.

## A pretend external display

The iPhone and iPad simulators have one (`xcrun simctl io <sim> enumerate` lists it as TVOut,
`external-0`), driven from the shell: `xcrun simctl io <sim> screenConfig --display=external-0
power on` plugs it in, `… power off` unplugs it, `… geometry 1920x1080` sets its mode, and
`xcrun simctl io <sim> screenshot --display=external-0 out.png` captures it. With it plugged in, a
screen session shows the computer there and the deck on the device (`ExternalDisplay` in
[client.md](client.md)); the app's `display` log category says when the scene connects and the
picture moves. To see the refit, the saved computer needs Virtual Display on (a Mac's default is
off), and the synthetic host never refits mid-session (it reports no display management), so the
display has to be plugged in before the session's first request reaches it, e.g. by reconnecting.
Two automation gotchas: while the display's scene is connected, XCTest-driven taps (XCUITest,
`agent-device press`) never reach the device's screen, though real touches and AXe's HID taps
(`axe tap -x … -y … --udid …`) do; and the simulator's Settings has no Touch › AssistiveTouch or
Trackpad & Mouse page, so iPhone mouse setup can't be walked through there.

**Agents.** A synthetic host with `--agents --agents-port <port> --agent-token cas_…` serves the agent
endpoint on loopback with agents working on a pretend desktop (`--agents-desktop-log` records what they
did, `--agents-demo` adds a pretend agent for device screenshots). Point real MCP clients at it with their
config in a scratch folder (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`), never your own. The recipe and what it
proved are in [agents.md](agents.md).

## Open a Window and Share a Window

- Use the test port allocator, a synthetic capture and temporary receive folders. Add `-VantageWindow 1`
  to the client's usual `-VantageAutoConnect` launch. Pick a synthetic window by app or title. Check
  both the unpaired path and a fresh launch with the pairing saved. On Mac, open two more from
  File → Open a Window, check the Dock tiles and close them. A closed window process must retire
  after any transfers finish. Never run the unsigned production Mac client.
- Check a normal screen stays connected while a second session opens, resizes and closes a window.
  `aWindowCannotTakeOverOrFallBackToTheDesktop` covers this boundary. Compare both sets of golden
  vectors after changing the wire. Verify a PC or an older Mac reports unsupported without claiming
  a screen.
- For a real capture use an isolated, signed fixture with fictional content, a second distinguishable
  window and a dedicated pasteboard. Check foreground and obscured pictures, Stage Manager, live
  resizing, backgrounding, reactivation, Copy and Cut, Paste, file transfers and app-only audio.
  Hiding or closing the chosen source must stop it. A new choice takes a new session.
- Run `node Tests/GuestHandshake/viewer.mjs` for the browser side of the public test vector.
  `guestHandshakeMatchesBrowser` covers the other side in the Swift test run. The test credentials
  are fixed sample bytes. Never reuse them in a live session.
- Exercise browser links separately with the [relay instructions](../../GuestRelay/README.md).
  Verify that wrong proofs get no picture. Compare the two six-digit codes and check clicks before
  approval, after approval, after revocation and after rejoining. Check one-viewer admission,
  expiration and stop. Verify the blank canvas on a pause or disconnect. Test the deployed HTTPS
  origin from a separate network before rollout. Never put live links, keys or codes in logs.
