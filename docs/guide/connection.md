# Connections, pairing and the host's display

Part of the project guide; [`CLAUDE.md`](../../CLAUDE.md) has the naming, layout and repo rules this assumes.

**Individual Mac windows** follow [ADR-0008](../adr/0008-individual-windows-and-browser-links.md).
`features.windowSharing` requests its own admission kind. Require a 32-byte client nonce, the host's
`Challenge.windowSharing` echo, a Mac and purpose byte 3 in the v2 signature. Reject combined probe,
files-only and input-only hellos. An accepted window login returns `HostCapabilities.windowSharing`
and no display list. It skips `ScreenHandoff` and wake-on-connect. A request without an ID refreshes
the session's picker. A selection consumes the other handles. Further requests can resize, bring
forward a Stage Manager tile or change encoding for that same choice. Reconnection starts with a
new picker. `HostSession` gates both messages and capture restarts. A lost selection must never
choose a display. The browser relay speaks a separate protocol and never enters `SessionAdmission`.

- **Auth**: Ed25519 device identities in Keychain, both ways (a synthetic host's lives in a key
  file of its own instead: Headless end-to-end testing in [testing.md](testing.md)). The client's `hello` carries a
  nonce; the host answers a challenge with its own nonce and `hostSignature` over both nonces and
  both keys (`AuthTranscript.hostBytes`), and the client checks it before signing anything or
  sending a pairing code (`HostIdentityCheck`): the host must prove it holds the key it names, and
  that key must be the one remembered for the saved device from its first connection
  (`SavedDevice.hostPublicKey`, recorded by the session screen and files-only sessions through
  `DeviceStore.recordHostKey`; Edit Computer shows the fingerprint and offers Forget Identity after a
  reinstall, and the list shows "Identity changed"). A computer with no key on record that proves a
  key already saved for another computer gets no signature (`SavedIdentities`, kept by `DeviceStore`;
  checked by the screen, input-only and files-only handshakes): inside Tailscale nothing ties a
  sign-in to its connection, so a computer added at one address could pass the handshake on to one
  this device is paired with and be admitted there as it. The person reads "<new> answered as
  <saved>…"; the same computer saved twice meets it too, and opens the first. The client then signs
  `AuthTranscript.clientBytes`, which also binds the connection's purpose (screen, probe, files), so
  a signature made for an availability check can't open a screen and one made for one host is
  useless at another; the host derives the purpose from the hello (`AuthPurpose`). A client without
  a nonce (older builds) still signs the older `vantage-auth-v1` transcript, which hosts accept; a
  host without a signature (older Casement Host) is refused with "Update Casement Host". Any change
  here updates the Swift and C# sides and the golden vectors (`helloProbe`, `challengeSigned`).
  The host side of all this (version check, the transcript the device's build signs, signature
  checks, the pairing code's accepted/wrong/run-out answers and the second each miss costs, the
  availability check, files-only sessions, the Screen Recording refusal, and the capabilities to
  advertise) is one module, `SessionAdmission` (VantageCore `Identity`): `begin(hello:)` makes the
  challenge, `Pending.finish` judges the answer into a session kind or a refusal, and the pairing
  code's own rules are `PairingCodes` beside it. `HostSession` only sends what it says, and the
  client tests' mock hosts (`MockHost` in `ClientSessionTests`) run the same module, so there is
  one copy of the host's rules in Swift; `SessionAdmissionTests` cover pairing, the five-miss burn,
  the lockout across codes, purpose binding, older clients and files-only sessions. Trust reaches it as `PairingAuthority`.
  First connection needs a 6-digit pairing code shown on the Mac; after
  that the key is trusted. The Mac keeps trusted keys in the Keychain (`TrustStore`, moved once from
  `vantage.trustedClients` in defaults), since any program this user runs can rewrite defaults;
  synthetic hosts keep theirs in a defaults suite of their own, one per port (`HostOptions.testDefaults`, `com.benjaminlevinson.vantage.synthetic.<port>`), so test hosts in other worktrees never overwrite each other's lists. iOS names every device "iPad"/"iPhone", so a paired device still
  called that takes its tailnet machine name (`TrustStore.adoptTailnetName`; iOS peers report
  Hostname "localhost", so `TailscaleCLI.deviceName` uses ComputedName, e.g. "alex-ipad-pro"),
  and Casement Host → Settings → Devices can rename it (`TrustStore.rename`). A pairing code expires after 10 minutes and is burned after 5 wrong
  guesses (`PairingCodes`, kept by `TrustStore`); each miss also costs the peer a second. On the Mac,
  `PairingLockout` (beside `PairingCodes`, pure) guards across codes: 3 wrong codes in a row pause
  pairing for 5 minutes (the code on show is withdrawn, no code is accepted, Pair a Device says when
  it opens again), and 10 with no pairing in between lock it until someone at the Mac chooses Allow
  Pairing Again (menu's Needs Attention, Settings › Devices); a pairing clears the count, and paired
  devices never meet it (they present no code). A check with no code on show counts for nothing. The
  device hears `denied` with "Too many wrong pairing codes…" and how long, or what to do on the Mac:
  `denied` rather than `badPairingCode`, so the client shows the message with Retry instead of
  putting the code prompt straight back (for a `badPairingCode` the prompt shows the host's own
  message, so an expired code reads as expired, not wrong; its fixed wording is only for a host that
  sends none; an availability check still reads such a device as needing pairing). `TrustStore` keeps the count in the Keychain (account
  `pairing-lockout`, wall-clock dated, so it survives a relaunch and a pause can't be stretched by a
  clock set back) for the reason the paired devices are there, a synthetic host in its defaults suite;
  one that can't be read counts as locked (fail closed), and Allow Pairing Again holds for the run
  even if it can't be saved. Pausing and locking post a notification on the Mac (a synthetic host only
  logs it). **The Windows host keeps only the per-code rules this round** (five misses, a second
  each); bringing `PairingLockout` there needs its own store under DPAPI. A peer counts as
  Tailscale only when the connection reached this computer's own Tailscale address
  (`PeerReach.classify(remote:local:ownTailscaleAddresses:)`, Mac; `PeerPolicy.IsAllowed(remote,
  local, …)`, Windows): 100.64.0.0/10 is also carrier-grade NAT's shared space and other VPNs'
  default, and the listener binds every interface, so a neighbour on a CGNAT network, another VPN, or
  a spoofed source with Tailscale quit used to count as the tailnet (no Casement encryption, code
  guesses allowed). The Mac's listener only filters by address before start (`PeerReach.mayAccept`:
  Tailscale's range, private ones while Local and VPN Connections is on); `HostController.accept`
  classifies once the connection has started (`MessageChannel.localEndpoint`) and closes a private
  peer before reading a byte when the setting is off. Windows has no private mode, so anything not
  at its own Tailscale address is refused. Loopback is accepted only in DEBUG builds. **Before
  sign-in** (both hosts, `GreetingGate`): at most 16 connections may wait for their first message,
  2 from one address (loopback counts only toward the total), 5 s each (`helloLimit`,
  `HostListenerOptions.HelloTimeout`); the Mac also refuses any frame over 64 KB until the device
  signs in or its file channel's token checks out (`MessageChannel(frameLimit:)`,
  `liftFrameLimit()`; Windows still buffers up to 32 MB there). Checked against a synthetic host:
  20 sockets at once leave 16 open, all closed after 5 s, a 1 MB header closes the connection.
  Revoking a device (`HostController.revoke`) also ends whatever it has open: each of its sessions
  sends `disconnect` ("This device was removed from the Mac.") and tears down
  (`HostSession.endIfClient`), as the Windows host's `RevokeAsync` does. That includes a session
  still signing in: the session knows the device from its hello (`helloKey`, set before the trust
  list is read, so a removal either finds it or came first), and `Pending.finish` (C# `Judge`) reads
  the trust list again when the device answers, refusing one paired at the hello and removed since
  (`denied`, "This device was removed…"). Before 2026-11-30 a device that kept a challenge waiting
  could answer it after being removed and get a full session. A file channel still being attached
  closes with it. Teardown closes the
  connection first, and everything the receive loop awaits (a curtain request, a display change, a
  capture start) checks the session is still streaming afterwards, so a request in flight when the
  device was removed can't leave a curtain holder or a capture behind for a dead session (a start
  that finishes after the teardown stops the capture it made itself: the teardown's stop ran
  before ScreenCaptureKit had a stream to stop); the client shows "The Mac
  ended the session." ("The PC …") and doesn't reconnect.
  **One screen at a time** (2026-11-30, both hosts): a screen session from another device (another
  key fingerprint) that signs in takes the screen. Every other device's screen session is sent
  `disconnect` with `movedToName`/`movedToModel` (the new device's `Hello.clientName` and
  `deviceModel`) and torn down, and the new session waits for that (≤ 4 s) before it lists displays
  and answers (Mac `ScreenHandoff` in `HostSession.handshake`, PC `HostListener.TakeOverScreenAsync`).
  Both hosts keep each closing session in the handoff until it releases capture, input and display
  ownership. A third connection waits for both earlier sessions, even if the middle one was
  still waiting. A warm virtual display can survive for the usual reconnect grace period.
  Availability checks and files-only sessions never claim, so they displace nothing and are never
  displaced, and a file channel carries on as always; a Mac's Trackpad & Keyboard session neither
  takes nor loses the screen (no picture to fight over). The same device's older screen session is
  ended the same way (2026-12-02): one a quit or relaunched app left behind showed in the Mac menu as
  a second device with "No picture right now" and kept holding Curtain after the new session turned
  it off (`HostSessionTests.theSameDevicesOlderSessionEndsWhenItComesBack`). The displaced client goes to `ClientSession.State.handedOff` (also when the
  goodbye arrives mid-handshake): nothing reconnects by itself, coming back to the app included
  (`retryNow` skips it), so two devices never take it back and forth; the card's Use Here connects
  on purpose. An older client ignores the two fields and shows the session as ended. Tests:
  `HostSessionTests.aSecondDeviceTakesTheScreenOver`, `DisplayFittingTests.ASecondDeviceTakesTheScreenOver`,
  `ClientSessionTests.aHandoffStopsTheSessionUntilUseHere`, golden vector `disconnectMovedTo`.
  The host names its OS in `Challenge.hostPlatform` and `HostCapabilities.platform` (`HostPlatform`,
  a string wrapper: `macos`, `windows`, unknown values still decode; nil from older hosts means a
  Mac). The client keeps it as `ClientSession.hostPlatform` (from the challenge, then the
  capabilities) and `HostAvailabilityStore.platforms`. DEBUG host `--platform windows|macos`
  overrides what it sends, to try the client against a pretend PC.
  **What the computer is** (2026-11-29): every `ok` `AuthResult` (sessions, files-only, input-only
  and the availability check) carries `hostModel`, the name About This Mac shows ("MacBook Pro
  (14-inch, Nov 2023)"), read once per launch from the device tree's `product-name`
  (`IODeviceTree:/product`, Apple silicon; `MacModel` in `VantageHost/System`), else the family from
  `hw.model` on an Intel Mac ("MacBook Pro"); never a network lookup. Only after authentication, so
  only paired devices learn it. The client stores it as `SavedDevice.model` (synced with the list,
  written once per change by `DeviceStore.recordModel` from a session, the list's checks, Info and
  setup) and cards show it. The Windows host sends none yet (the C# record has the field and the
  golden vector `authResultProbeModel`; `Win32_ComputerSystem` Manufacturer/Model would fill it).
  DEBUG `--host-model "…"` makes a synthetic host send one.
- **Local network** ([ADR-0001](../adr/0001-tailscale-only.md); `SessionCrypto`, `PeerReach`,
  `TailscaleListener`, `LocalDiscovery`/`HostRoute`): with Casement Host → Settings → General →
  Local and VPN Connections on (`HostController.localNetworkEnabled`, defaults
  `vantage.localNetwork`; DEBUG `--local-network` without writing it) the listener also takes
  private and link-local peers (`VantageNetwork.isLocalNetworkAddress`: 10/8, 172.16/12,
  192.168/16, 169.254/16, fe80::/10, fc00::/7 minus Tailscale's ULA; never public addresses) and
  advertises `_casement._tcp` with TXT `fp` (the host key's `DeviceIdentity.fingerprint`), `pv`
  (protocol version) and `os`. The controller tags each connection with its `PeerReach` (tailnet,
  privateNetwork, loopback in DEBUG) and `SessionAdmission.begin(peer:)` decides: a private peer must
  offer `Hello.clientKeyShare` and already be paired or name the live pairing link (else `denied`
  before any challenge), and the challenge answers with `Challenge.hostKeyShare`; a tailnet peer's share is
  ignored (WireGuard already seals it; no double encryption), loopback's is answered so tests run
  the sealed path. Both signatures then cover both shares (`vantage-host-auth-v2`,
  `vantage-auth-v3` with the shares appended), and HKDF-SHA256 over the X25519 secret, salted with
  a hash of the whole handshake, gives a ChaCha20-Poly1305 key per direction. `MessageChannel`
  switches at the challenge (`send(_:thenEncryptWith:)` on the host, `encrypt(with:)` on the device
  before `authenticate`): every frame after is a record (`'E' 0 0 0 | len | sealed frame | tag`,
  counter nonces), a sealed record that arrives before this side has keys waits for them, and a
  plain frame after the switch ends the channel (`plaintextAfterEncryption`). The file channel
  sends `attachMedia` plain, then both sides seal it with `SessionKeys.fileChannelKeys(token:)`
  (host: `HostSession.attachFileChannel`). The device side is `ClientHandshake` (VantageCore),
  shared by the screen, probe, files-only and input-only connections. Settings → Connection → Local
  Network (`LocalDiscovery.enabledKey`, off by default; browsing raises iOS's Local Network prompt)
  runs an `NWBrowser` while the app is in front; `HostRoute.candidates` puts a saved computer's
  Bonjour service first when its fingerprint matches the saved `hostPublicKey` (so a renamed or
  readdressed Mac is found), then its private address, then the saved address. Any failure on an
  earlier route (gone, refused, can't prove the key, `HostIdentityCheck.Failure.unencrypted`) falls
  through to the next at once (a computer proving another identity on one route ends the session as identity changed if no later route gets through; below) (Bonjour gets 4 s, a private address 3 s). What a route may do is
  decided once it's open, from where it really goes (`HostRoute.pathReach`: the remote and local
  addresses, with the same own-Tailscale-address rule as the host) and its kind
  (`HostRoute.rules(on:)`): only the saved address on a Tailscale path (or loopback in DEBUG) may
  skip encryption, accept a key the device has never seen, or send the six-digit code; everything
  else requires the host's key share and a key already on record (or from a pairing link). A public
  address is refused before anything is sent ("That address is on the internet…"). A never-paired
  computer saved at a LAN address or a home DNS name is therefore not contacted off Tailscale at all
  (no trust on first use there): the session says to pair over Tailscale or scan the pairing QR code,
  the availability check reads it as needing pairing. The file channel goes to the session's resolved remote endpoint, since its token is
  bound to the peer address. Tests: `SessionEncryptionTests` (VantageCore: sealed traffic both ways
  over loopback TCP, tamper, replay, downgrade, a swapped share, local refusals, file keys).
  Verified end to end against a built synthetic host over loopback (sealed handshake, video, a 3 MB
  file over the sealed file channel, an input-only session). Not yet checked on a real network:
  Bonjour advertising and browsing (and the Local Network prompts on both ends), a USB-C link, and
  a Windows host (which stays tailnet-only and ignores the share).
- **Private address** (`SavedDevice.privateAddress`, `HostRoute.Kind.privateAddress`,
  `PrivateAddressTest`, 2026-11-29): one optional address per saved computer (IP or name, optional
  `:port`, else the computer's port) on the person's own VPN or home network, synced with the entry;
  not `homeAddress`, which is Screen Sharing's at the login window. Tried only once a key is on
  record, always sealed, against that key. Edit Computer refuses `.ts.net` names, Tailscale literals
  and public IP literals (`ConnectionAddress.privateAddressProblem`), and Save tests a new one first:
  the signed availability check on that route alone, 5 s, "Reached in N ms" then saves; a failure
  stays with a reason (`HostAvailabilityProbe.Failure`: no answer → "Is your VPN on?", refused,
  closed before a challenge → "Turn on Local and VPN Connections…", another key, public, an older
  host) and Save Anyway; no key yet shows "Pair first" and saves untested. Routes race only their TCP
  connects (`HostRoute.connectFirst`): the next starts when the one before hasn't connected in
  750 ms or failed, the first to connect gets the handshake, the rest are closed, so a VPN that's off
  doesn't cost its whole timeout and the host never sees two sign-ins. A Tailscale saved address is
  left out when this device has no Tailscale address and an earlier route exists. Check Connection
  (Info) adds a Private Address row with its address and time, names the network the check ran on
  ("Checked on Wi-Fi", `NWPathMonitor`), and its summary says "Reachable at its private address",
  "…over Tailscale and at its private address" or "…but not at its private address. Turn on your
  VPN…". Known gap: a VPN handing out global IPv6 addresses is refused as public; use its IPv4 or ULA
  address. Checked on the simulator against a synthetic host over loopback: an unrouted 10.8.0.2
  fails with "No answer at 10.8.0.2. Is your VPN on?" and Save Anyway, 127.0.0.1 is "Reached in
  2 ms", a session connects through it with the Tailscale address dead, and Check Connection shows
  the row. **Needs a real network**: a real VPN (WireGuard/ZeroTier) both ways, a VPN switched off
  (timeout vs refusal, the 750 ms stagger), iOS's Local Network prompt for a VPN address, and the
  CGNAT/NetBird cases of the Tailscale rule; non-loopback tests from this Mac stall behind Little
  Snitch (the host sees the TCP connection and never the hello).
- **Pairing link** (`PairingLink`, `PairingLinks` in VantageCore; `Hello.pairingLink`,
  `Authenticate.pairingProof`; `PairingLinkInbox`, `PairingCodeScanner`, 2026-11-29): Pair a Device
  on the Mac issues a link beside the code (`TrustStore.newPairingCode`), shown as a QR code and
  behind Copy Link: `vantage://pair?v=1&k=<host key>&i=<8-byte id>&s=<32-byte secret>&n=&os=&p=&t=&a=`
  (base64url). The device pins `k` before connecting and never sends `s`: its hello names `i`, and
  `authenticate` carries `HMAC-SHA256(HKDF-SHA256(ikm: s, salt: i, info: "casement-pair-link-v1"),
  "casement-pair-proof-v1" ‖ clientBytes)` over exactly what it signs. `SessionAdmission.begin` gives
  an unpaired private peer a challenge only for the live link (`PairingAuthority.pairingLinkStatus`,
  paused/locked answered like codes); `Pending.finish` checks the proof (right: trusted, link and
  code used up, lockout cleared; wrong: link burned, a miss for `PairingLockout`, 1 s, `denied`
  "That pairing code didn't work. Show a new one on the Mac."), and refuses a six-digit code off
  Tailscale without checking it (it neither burns nor counts). Over Tailscale the link pairs too (v2
  transcript). Ten minutes, one pairing, cleared with the code (Done, New Code, expiry, pause/lock);
  a DEBUG fixed code's link never expires. Device: `vantage://pair` from the Camera
  (`ContentView`/`MacRootView.onOpenURL` → `PairingLinkInbox.opened` → Add Computer filled in,
  "Verified from the pairing link", Pair; on iPhone and iPad `AppPresence.presentPairingLink`
  presents it from UIKit over whatever is in front, once the app is unlocked: the greeting, welcome
  and setup, a sheet such as Settings, a session. Until 2026-11-29 it was a sheet on the list, so
  during first-run setup, with a sheet up or under a session it waited unseen until those closed.
  Checked on the iPhone simulator in each of those states), or in Add Computer Scan Pairing QR Code (VisionKit, iPhone
  and iPad with a camera only; the in-app path can't be intercepted by another app claiming
  `vantage://`) or the Pairing Link row's Paste button (all platforms; Universal Clipboard for Mac
  and Vision Pro). Pair saves the computer with the link's key and the form's choices (picture, sound, Curtain, controls, Connect When Casement Opens, a Mac's sign-in; before 2026-11-29 a link's computer was saved without them), in the words of the platform the link names (`os=windows`: Fit Display, PC Audio, a PC's window in the pictures) (or updates the one saved under it;
  one saved at that address under another key keeps it and shows Identity changed), keeps the link
  in memory for that computer and opens it; `ClientSession.handshake` sends the proof unless the
  person typed a code. **Which saved computer a link is for** (`PairingLinkMatch`, 2026-11-29): one
  saved with the link's key is `known` (the sheet is titled with its name, says "Already added",
  offers only to add a private address the link has and it lacks, and Connect keeps the link for the
  connection, so a computer that removed this device pairs it again; Done when its session is the one
  on screen); none with the key but one saved at the link's address (its Tailscale name or a private
  address, same port; never by name) under another key is `identityChanged`; one saved there with
  no key yet (added by hand or from the Tailscale list, never connected) is `unpaired` (2026-11-29:
  the sheet is titled with its saved name, says "Verified from the pairing link", offers to add a
  private address it lacks, never quietly, and Pair gives that computer the link's key and platform
  and keeps its name, addresses and choices; before, the link added a second card for the same
  computer, which later took the identity-changed path and left the hand-added one dead); else new.
  A different port is another computer, so a new card. Test: `PairingLinkMatchTests`. Checked on
  the iPhone simulator: a never-connected computer saved at 127.0.0.1 and its host's link paired it
  in place ("paired a device with the pairing link"), four cards before and after. Before this
  `DeviceStore.add` merged a "new" link into the entry at the same address, renaming it and keeping
  the old key, so the connection still failed "identity has changed". **Replacing a changed
  identity**: the sheet names the computer, says the link carries a new identity and to use it only
  if Casement Host was reinstalled or reset there and the link came from its screen, shows both
  fingerprints, and has one button, Replace Identity and Pair (no toolbar default). It only
  remembers the link with `replacesIdentity` (`PairingLinkInbox`): the connection then pins the
  link's key instead of the saved one at the saved addresses, and `ClientSession.replacedHostKey` is
  set only after the computer signed with that key and accepted the link's proof (or already trusted
  this device under it); the session screen then writes it over the saved key
  (`DeviceStore.replaceHostKey`, secrets moved with it). A wrong key fails the identity check, a
  wrong secret is `denied`, and either way the saved key stays and the link is spent
  (`ClientSessionTests.aPairingLinkReplacesAChangedIdentityOnlyOnceItProvesItsSecret`). What someone
  who sends a link can do: what a first pairing with a link allows, and no more. The saved addresses
  are kept, so the connection goes to the real computer, which can't prove a key it doesn't hold;
  only someone who can answer at the saved address (on path on a private network; never a Tailscale
  address, which WireGuard authenticates) and gets the person to read the warning and tap Replace
  could take over the entry, its saved Mac password included. **A key learned on a session's first
  connection holds for its reconnections** (`ClientSession` keeps it on its own copy): before
  2026-11-29 a reconnection compared against the copy taken before the key was learned (none) and
  accepted whatever key answered next. The identity-changed card leads with Scan Pairing QR Code
  (with a camera) and Forget Identity… (confirmed; forgets the key and tries again), not Try Again.
  **Forget Identity's retry is a first connection** (2026-11-29): a session's Try Again and the
  card's retry connect with the computer as opened but the identity on record now
  (`ScreenSessionModel.deviceToConnect`); before, they carried the key the session opened with, so
  Forget then retry met the same refusal (only closing the card and tapping the computer again
  worked). A key learned or replaced in the session is recorded when it connects, so it holds for a
  retry too, and `ClientSession`'s own reconnections still pin theirs. What happens next, as the
  confirmation now says: over Tailscale the next connection learns the identity it finds; off
  Tailscale nothing does (no trust on first use there; the private address is a route only once a
  key is on record), so a computer saved at a home-network or VPN address needs Tailscale or its
  pairing QR code ("Casement trusts a new identity only over Tailscale or from the Mac's pairing QR
  code…"), and one added from a link says its private address waits until then
  (`ConnectingCard.savedOnTailscale`: a `.ts.net` name, a Tailscale address, a one-word MagicDNS
  name, or loopback unless `-VantageLoopbackIsPrivate`). Test:
  `ScreenSessionModelTests.forgettingTheIdentityLetsTheRetryConnect` (a plain retry still refuses).
  **Forgetting clears "Identity changed" at once** (2026-11-29): the list's checks
  (`HostAvailabilityStore.monitor`) kept probing with the copy of each computer they started with,
  and restarted only when an address changed, so after Forget Identity in Edit Computer the card
  said "Identity changed" until the next connection. Their key and Info's now include the saved
  identity (`SavedDevice.identityCheckKey`), and a status checked against another identity is
  dropped (`checkedKeys`). The card's own Forget already re-checked, since closing the session
  restarts the list's checks. The widgets show no status. Checked on the iPhone simulator: a host
  restarted under a new identity, Edit Computer → Forget Identity → Save: the card read Available
  within 4 s (before: still "Identity changed" 20 s later).
  **An identity failure on any route is the computer's** (2026-11-29): a route whose computer
  proves another key (`hostIdentityChanged`) still lets the later routes be tried (a private
  address may now reach another machine while Tailscale reaches the right one), but if none gets
  through, the session ends refused as identity changed, with that card, instead of "closed the
  connection before it was ready" and 40 retries (a computer added from a link after a reinstall,
  whose Tailscale name didn't answer, never showed the card). Test:
  `ClientSessionTests.anIdentityChangeAtThePrivateAddressIsRefusedAsSuch`. Checked on the iPhone
  simulator against synthetic hosts restarted under new homes: the link-added computer shows the
  identity-changed card at once; Forget on a computer saved at 127.0.0.1 reconnected as a first
  connection and recorded the new key.
  An older Mac host off Tailscale refuses the hello ("Update Casement Host on
  the Mac to pair this way."); one over Tailscale, and the Windows host, ignore both fields and ask
  for the code. Tests: `SessionAdmissionTests` (pairs once off Tailscale, a wrong proof burns and
  counts, the code refused unchecked off Tailscale, an unknown link gets no challenge, a replayed
  proof fails, a link over Tailscale, the proof vector, which an independent Python HKDF/HMAC
  reproduces), golden vectors `helloPairingLink`, `authenticatePairingProof`, and
  `PairingProofMatchesSwift` (C#). Checked on the simulator over loopback with `--loopback-as-private`
  / `-VantageLoopbackIsPrivate 1` (`simctl openurl` of the link from `--print-pairing-link`): a
  tampered secret is refused and burns the link, the real link then reads expired, a fresh one pairs
  ("paired a device with the pairing link", sealed). **Needs hands**: scanning the QR with a real
  iPhone's Camera app and with Scan Pairing QR Code (the simulator has no camera), Copy Link → Paste on a
  Mac and a Vision Pro.
- **Apple Account pairing** (`AccountPairing`, `AccountPairingSecret`, `AccountPairingGate`,
  `AccountPairingKeeper`, `AccountPairingKeychain` in VantageCore; `AccountPairingHost`, `TrustStore`
  on the Mac; `AccountPairingItems`, `ClientSession.handshake` on the device; 2026-11-29, ADR-0001):
  the pairing link's proof with its secret delivered by iCloud Keychain. Casement Host → Settings →
  Devices → Pair My Devices Automatically (defaults `vantage.accountPairing`, on by default where
  available) keeps one item per host key: a synchronizable generic password in the data protection
  Keychain, service `me.drewlevinson.casement.account-pairing`, account the key's fingerprint, access
  group `7BVMD7TA97.me.drewlevinson.casement.shared` (both client entitlements files list it after
  the app's own group, so nothing else the client writes moves; the host claims it only through
  `VantageHost-VirtualHID.entitlements`, releases.md), value `{v,k,n,i,s}`: the host key, name, an
  8-byte id and a 32-byte secret. Available only when the signature carries the group
  (`SecTaskCopyValueForEntitlement`, checked before any Keychain call; `errSecMissingEntitlement`
  later also makes it unavailable); otherwise no row and nothing changes. Launch reuses the stored
  item (renaming it if the Mac's name changed), turning it on makes a new id and secret, off deletes
  the item (everywhere, through iCloud). The device reads only, never logs it: after a challenge whose
  key it verified, with no code typed and no link, it looks up the item for exactly that key
  (`secret(forHostKey:)` refuses an item whose stored key differs) and sends `Authenticate.pairingProof
  = id ‖ HMAC-SHA256(HKDF-SHA256(ikm: s, salt: id, info: "casement-account-pair-v1"),
  "casement-account-proof-v1" ‖ clientBytes)` (40 bytes; a link's proof is 32). No new wire fields.
  On Tailscale with no key on record, the item is what authenticates a never-seen computer's key. Off
  Tailscale the key must be on record (no trust on first use there, `HostRoute.rules`), and a device
  that has never signed in to the computer (`ConnectionHistory`) names the id in `Hello.pairingLink`
  so `SessionAdmission.begin` gives it a challenge (`TrustStore.pairingLinkStatus` answers for the
  live id too); a refusal of that hello reads as the usual pair-over-Tailscale message.
  `AccountPairingGate.check` (host, under `TrustStore`'s lock): paused or locked → refused; an id
  that isn't the live secret (off, or replaced and iCloud not caught up) → `.unavailable`, counts for
  nothing; a wrong MAC for the live id → a miss for `PairingLockout` (1 s); right but the device was
  removed → `.unavailable`; right → paired (`PairingMethod.appleAccount`), the count cleared, a
  notification on the Mac ("<device> Paired", synthetic hosts only log it). Not used up by a pairing.
  `.unavailable`/wrong answer the device with what an unpaired device meets anyway: `pairingRequired`
  over Tailscale (the code prompt), `denied` "Scan the pairing QR code…" off it. **Removal sticks**:
  `TrustStore.revoke` adds the fingerprint to a removed list (Keychain account `removed-clients`,
  synthetic hosts `vantage.removedClients`, at most 256), cleared when that device pairs again with a
  code or link; a list that won't decode blocks Apple Account pairing until the next removal or hand
  pairing rewrites it. How each device paired is kept on both ends (`TrustedClient.pairedBy`, shown in
  Settings › Devices as "Paired Nov 29 through your Apple Account"; `ConnectionHistory.pairedBy`, the
  device's Info "Through your Apple Account, Nov 29, 2026" / "With a code" / "With a pairing link").
  The availability probe reports `pairsThroughAccount` for an unpaired computer whose item this device
  holds, and Set Up a Computer's last step then says "<computer> pairs through your Apple Account."
  Tests: `AccountPairingTests` (VantageCore: pairs on Tailscale with no key on record and stays usable,
  removal sticks until a code, off/on and a stale secret cost nothing, a wrong proof counts and
  nothing pairs while paused, another computer's key gets no proof, off Tailscale the hello names it
  and the session is sealed, replay and link/account separation, the item round trip and the proof
  vector, which Python's hmac/hashlib reproduce). **DEBUG**: host `--account-pairing` (memory store,
  on, the switch changes only the run), `--print-account-pairing` (prints `account pairing item:
  <token>`), `--remove-device <fingerprint>` (Settings' Remove at launch), `--account-pairing-keychain-check`
  (the real Keychain layer with a throwaway key: save, read, delete, read; for a profile-signed copy);
  device `-VantageAccountPairingItem <token>`. Checked 2026-11-29 on the simulator against a synthetic
  host over loopback: a fresh identity paired with no code (both logs), Info and Settings › Devices
  say how; after `--remove-device` and a relaunch the right secret got the code prompt and the code
  cleared the mark; with `--loopback-as-private` / `-VantageLoopbackIsPrivate 1` a device with the key
  on record and no history named the id and paired sealed; a host without the feature asked for the
  code and counted nothing. A copy signed through `scripts/sign-host-with-profile.sh` ran
  `--account-pairing-keychain-check`: carries the group, save ok, read back the same item, nothing for
  another key, deleted, nothing after; the unprofiled Debug build reports unavailable and writes
  nothing. **Needs a real iPhone and Mac**: iCloud Keychain carrying the item between a profile-signed
  host and a real device (sync delay, iCloud Keychain off, a second Apple Account), the deletion
  reaching the device when the switch goes off, the notification, the Mac client and Vision Pro reading
  the group in signed builds, and a release build of the host through `make-mac-release.sh --hid-profile`.
- **Virtual display**: `VirtualDisplayManager` (an actor, one per Mac) gives the Mac a display shaped
  like the client's viewport in points (`viewport.widthPoints × heightPoints`, so 1× and 3× displays
  get the right logical size on iPad, iPhone, Mac, Vision Pro, and Full Screen). It is on by default for every computer
  (`SavedDevice.fitsDisplay(on:)`: the person's choice once `fitDisplayChosen` is set, else on;
  a Mac was opt-in until 2026-12-21, from when this needed BetterDisplay. Earlier builds wrote
  `false` on every Edit save, so a stored `false` alone isn't a choice. `ClientSession.wantsFitDisplay` reads it for
  the platform the challenge names, so a PC added by hand, saved as a Mac until it answers, opens
  fitted on its first connection. → `SelectDisplay.useVirtualDisplay`; toggleable live from the
  session menu, the Mac's Session menu and detail pane, and the Edit sheet, where a PC shows it as
  "Fit the PC's display to this screen"). Turning it off mid-session sends
  `selectDisplay(useVirtualDisplay: false)` first (switching capture back to the main display; a PC
  restores its mode and scale on that alone) and on a Mac host follows with `restoreDisplays`, which
  removes the virtual display unless another session still streams it. With it
  off, the session streams the main display immediately; never put a virtual display on the
  connect path of a session whose person turned it off.
  - **Shape** (`VirtualDisplayGeometry`, `HostDisplayTests`): the viewport's exact aspect, so the
    device shows no bars, in even points, grown until the short side is at least 560 pt (macOS
    refuses a 2× mode under 526 pt, research §2.3 rule 4: an iPhone at 402 × 874 gets 560 × 1218)
    and shrunk until the long side fits 5120 px at 2×. On an iPhone `DisplaySize` scales the short
    side to 560 / 640 / 780 pt so all three choices differ cleanly above the 560 pt floor.
  - **Native backend** (2026-11-29, macOS 26+): CoreGraphics' private `CGVirtualDisplay` classes,
    found by name and every selector checked first (`NativeVirtualDisplay.missing`), in a helper
    copy of Casement Host (`--virtual-display-helper <pt wide> <pt high> <Hz>`,
    `VirtualDisplayHelper`, run first thing in `HostEntry.main`, before anything looks at
    displays). The helper declares the 2× pixel mode first and largest (`maxPixels` match it),
    smaller modes of the same shape (0.8, 0.75, 0.625, 0.5), 254 ppi (`sizeInMillimeters` =
    pixels ÷ 10) and a product number hashed from the shape and rate, prints the display id, and
    lives until `SIGTERM` or its standard input closes, so the display goes with the host even
    on a crash. 120 Hz when the device streams above 60 fps. Casement Host then: waits for the
    2× mode (≤ 4 s, retrying `CGConfigureDisplayWithDisplayMode` as the 2× twin appears if macOS
    brought a portrait display up in 1×). If an online new display lists modes without a match
    for 450 ms, the host logs the current mode, counts and closest Retina size and streams as is.
    Initial viewport updates go immediately. Once a picture arrives, the client waits 150 ms
    for an isolated change or 450 ms for changes less than 1.2 s apart. The host makes
    the display main (origins moved so it's at 0, 0, `.forSession`) and never a mirror's
    secondary (ScreenCaptureKit drops those; a reconfiguration callback undoes a mirror macOS adds
    later), waits for ScreenCaptureKit to list it (≤ 6 s, polling at 50 ms for the first 500 ms)
    concurrently with any replaced display leaving the online list (≤ 1.5 s), then pauses briefly
    (`preRefitSettle`, 150 ms), triggers `WindowAssist.virtualDisplayReady()` so Fill Windows
    resizes windows before capture starts, and waits `postRefitSettle` (200 ms) only when it had
    windows to resize (`virtualDisplayReady()` answers that; Fill Windows off, or nothing filled,
    goes straight to capture). The same
    shape again (within `reuseTolerance`, 8 pt per axis, so 1–2 pt iOS safe-area jitter never
    triggers a multi-second rebuild) returns at once (unmirroring and waiting for ScreenCaptureKit
    to re-list if macOS mirrored it meanwhile); trailing `didChangeScreenParametersNotification`
    events whose live display matches `streamFacts` don't restart capture (`HostSession.restartCaptureIfDisplayChanged`); a smaller size of the same shape (Larger Text) switches mode in place
    (falling through to a fresh helper if `CGConfigureDisplayWithDisplayMode` fails); any other
    shape (a rotation, More Space) starts a new helper and stops the old one only once the new
    display is main, so the windows on it land on the new display, not the built-in. When a live
    helper must be replaced at the exact same shape and rate (for example, after it dropped out of
    2× mode), the old helper is torn down first because CoreGraphics refuses a second virtual display
    with the same vendor/product/serial (helper exit 70); if make-before-break fails for any other
    shape, the old helper is torn down and creation is retried once. Captures restarting by display
    id on Casement's own virtual display retain it (`VirtualDisplayManager.retain`) rather than
    releasing it, and `MacScreen.resolve` refreshes `SCShareableContent` after provisioning before
    falling back so a failed provision never tries to capture a vanished display id. `MacScreen`
    passes the final resolved `SCShareableContent` snapshot (displays, applications, and windows)
    once to `ScreenCapture.start` for the same session and display, avoiding a duplicate
    enumeration on cold connect; `ScreenCapture` falls back to a fresh enumeration if exclusions
    changed, curtain windows are missing, or starting with the reused snapshot fails.
    The display goes immediately on an explicit disconnect (`.disconnect` sent with TCP FIN via
    `MessageChannel.sendAndClose`, Disconnect in the menu, or removing the device) and
    `releaseGrace` (60 s) after an unexpected drop, background suspension, or handoff
    (`HostScreen.sessionEnded`), and the display that was main before is main again. Immediate
    teardown intent is scoped to the current ownership generation (`VirtualDisplayOwnership`):
    duplicate releases from already-released holders are ignored, repeated `provision`/`retain`
    calls from an existing holder preserve it, and a brand-new successor session resets it so it
    keeps its full reconnect grace. `HostMenuView` shows **Restore Display** under Needs Attention
    whenever a native or BetterDisplay virtual display remains active with no session holding it
    (`VirtualDisplayManager.restoreDisplayIfUnused`). `ReceivePump` drains any complete frames
    accompanied by a receive error before surfacing the error so a queued `.disconnect` is never
    dropped. `ScreenCapture.stop()` and
    `AudioCapture.stop()` bound `SCStream.stopCapture()` to 2 s so a stalled ScreenCaptureKit stop can
    never wedge `HostSession.teardown()` or leave the virtual display stranded as main.
    `VideoEncoder.stop()` never waits either: it stops answering at once and invalidates the
    VideoToolbox session on the encoder's own thread (a line in the log if that hasn't finished in
    5 s). It used to wait there, on the session's actor, and on 2026-12-08 VideoToolbox never
    returned (a display change two seconds into a new stream): everything queued on that actor
    stopped with it, so the session never ended when the iPad was force-quit, sat in the menu as
    Connected with "Measuring…", ignored the handoff and Disconnect, and kept the virtual display
    as main, the Mac's own screen an empty desktop, until Casement Host was quit. **Nothing on
    the session's actor may wait on a system framework without a limit.** Behind that,
    `HostController.watch` asks every session each 5 s whether its actor still answers
    (`HostSession.answers(within:)`, 8 s, on the suspending clock so a sleeping Mac isn't
    counted) and ends one that doesn't from outside, after `sample` has written every thread's stack to
    `Diagnostics/session-freeze-….txt` beside the log (the 2026-12-08 log showed the actor blocked
    but couldn't name the call; read that file first next time). `abandon` closes the connection,
    stops the encoder and capture, and releases held keys, the clipboard watch, the awake assertion, Curtain, filled windows and the virtual
    display at once, and drops it from the menu. The session actor itself must send the watchdog
    reply. An empty actor call disappeared under optimization, so the detached caller reported
    success even with an encoder stop permanently blocked. The existing
    `aSessionFrozenInsideACallIsEndedFromOutside` test caught this in an optimized build.
    A session that ends while
    its display is still being chosen releases it again once `resolve` returns: the teardown's
    release ran before the session held the display, and without the second one the display
    outlived every session (seen 2026-11-30, a display still main long after its session). `DisplayEnumerator`
    marks it virtual and names it "Casement Virtual". Measured on this Mac (macOS 27.2): the
    helper's display is up in 0.4–1.2 s; 1210 × 834 came up at 2× on its own, 560 × 1218 at 1×
    with its 2× twin listed; a parent-side switch to the twin worked; the display was gone when the
    helper's input closed, mode switched or not. `CGDisplayIsOnline` answers -1 (true) for a
    display that has gone, so check the online list instead. **Needs a device check**: making it
    main and restoring the old main, the auto-mirror guard, a rotation's make-before-break with
    windows on the display, the 60 s release, and a second display at the desk.
  - **BetterDisplay fallback**: only when the native classes are missing (`!NativeVirtualDisplay.isSupported`)
    and `/opt/homebrew/bin/betterdisplaycli` exists — never on a transient failure when native
    `CGVirtualDisplay` is supported, where shelling out to the CLI added 10–20 s per retry. It
    queries `betterdisplaycli get -type=VirtualScreen -nameLike="Casement Virtual" -identifiers`
    (`BetterDisplayIdentifiers.parse`) to reuse an existing screen's `tagID` and read its real
    `displayID` instead of calling `DisplayEnumerator.isVirtual` (BetterDisplay assigns non-zero
    vendor/serial numbers, so that check always returned nil and leaked duplicate virtual screens on
    every retry). Every CLI call has a 3 s limit (it hangs on arguments it doesn't like). A
    BetterDisplay screen Casement turned on is turned off with the native display (`releaseGrace`
    after the last session, or Virtual Display off).
  **Virtual displays that give no picture**: with the lid closed at the lock screen and only
  virtual displays online, WindowServer streamed none of them (`WSDisplayStreamGetDisplay:
  display = NULL`, zero ScreenCaptureKit frames, Screen Sharing black too) while a screenshot
  still worked; removing them let macOS put in its own 1920 × 1080 stand-in, which streamed at
  once. So after `silentVirtualStartLimit` (2) starts in a row on a virtual display that sent no
  frames, `CaptureLifecycle` decides `abandonVirtualDisplay`: the session calls `restoreDisplays`
  (removing Casement's native and BetterDisplay displays) and streams the main display for the
  rest of the session, later requests (a rotation) included. A new session tries a virtual display
  again. Test: `CaptureLifecycleTests.silentVirtualDisplaysAreGivenUpForTheMainDisplay`.
  A connected physical display whose point size already matches the normalized shape is used as it
  is. Capture is stopped across the whole switch, so the device sees the old picture or the
  connecting overlay, never the layout shifting; the screen-parameter changes the switch causes
  land while the start is under way or inside `restartDebounce` and restart nothing. A display that
  never reaches the mode is streamed as it is, after the 4 s.
- **External display viewport** (client, iOS): while the picture is on a connected display
  (`ExternalDisplay`, [client.md](client.md)) the viewport is that display's size in points at its
  own scale, not the device's (`RemoteSessionLayout.measuredViewport`); the iPhone Duo fold is
  ignored meanwhile. The display's scene arrives a few hundred ms after the session's first request
  (iOS 27 only offers it once the session's controller registers for it), so a display already
  plugged in costs one refit at the start, and the change goes through `viewportChanged` like a
  rotation. A host that can't fit (a Mac without Virtual Display, the synthetic host) keeps its
  display and the external picture letterboxes; unplugging sends the device's viewport back.
- **A picture gone grey** (client, 2026-11-29): the stream has no periodic keyframes, so a decoder
  that loses its reference picture without reporting a failure would draw only the changes on flat
  mid-grey until the session was closed (seen once, in the simulator, on the first session of a new
  install while the microphone prompt was up; a stalled decode queue, a 12 s frozen app, the
  prompt itself, a silent `flush()` and the layer leaving the screen for a second each failed to
  bring it back, so the cause is not known). `VideoStreamController` therefore looks at the picture
  on screen (`displayedPixelBuffer`) 250 ms after a frame, running `PictureCheck` off `vantage.decode`
  on `pictureCheckQueue` while frames arrive — at most every 2 s until the picture checks out healthy,
  then every 15 s in steady state, and re-armed to 2 s on each `videoConfig`, stream reset, or
  decoder flush. `PictureCheck` asks for a keyframe when a quarter or more of a 32 × 32 grid of points
  is that exact grey (luma and both chroma at 128), again at each look until a keyframe comes. A
  screen that really is that grey gets one keyframe and is then left alone until the picture
  changes. The two failure notifications that already flushed and asked now say so in the log.
- **The first request**: a paired device sends its `selectDisplay` inside `authenticate`
  (`Authenticate.selectDisplay`), so the host starts on the display a round trip sooner. A host that
  takes it answers `AuthResult.displaySelected` and handles it at the start of its message loop,
  before anything the device sends next (`HostSession.askedAtSignIn`, which holds the inline fast
  path meanwhile; `_askedAtSignIn` on Windows). Without that answer (an older host), or if the
  quality, frame rate or Fit Display changed in between, `ClientSession` sends `selectDisplay` as it
  always did. The client is ready for the picture before it signs in: fast path installed and
  `awaitFittedStream` begun, both undone if the host doesn't take the request. Only a screen
  session asks this way, never one that is pairing. A request the host can't decode counts as
  absent, so a newer client's never costs the sign-in.
- **The first picture** (client): with Fit Display on, `ClientSession.isAwaitingFittedStream` holds
  from the connection's fitted `selectDisplay` until the host's `streamConfig` answers it; the
  connecting card's Starting the screen step says what's being fitted and `pictureCover` keeps the picture black. A viewport change
  meanwhile isn't sent at once (`ScreenSessionModel.viewportChanged` skips its debounce until the
  first picture, so the session always knows the latest shape): the answer brings one more request,
  so there is at most one in flight and the picture opens on the display as fitted to the view as
  it settled. Each fitted request marks a new first-frame epoch (`onFitRequested` →
  `VideoStreamController.resetFirstFrame(epoch:requiringNewConfig:)`): only a frame after a
  `videoConfig` received since then counts (every new stream opens with one), so frames still
  coming from the stream it replaces stay hidden. An 8 s limit lets the picture through from a host
  that never answers. Later resizes keep the previous picture, wait 200 ms for layout to settle
  and coalesce changes while a refit is running. An answer or timeout (2 s during live resize)
  requests the latest shape if it changed, including after a held session resumes. Closing the screen
  sends `disconnect` (`disconnect(endingSession: true)`), so a PC puts its mode back at once; a
  dropped connection or the app going to the background doesn't, and the PC holds the fitted mode
  for a reconnect (`DisplayHolds`, [windows-host.md](windows-host.md)).
- **Reconnecting** (`ClientSession`): a connection that lasted over 10 s (`healthyAfter`) is tried
  again after 200 ms; every later attempt, and one that ended early, waits 1.6ⁿ s up to 15 s, so a
  host that accepts and drops is never retried in a loop. `NetworkPathWatch` (one `NWPathMonitor`
  for the app, no view needed) reports a different interface, gateway or Tailscale address, not
  every path update. On a change with a usable network, a session waiting to reconnect tries at
  once, at most every 2 s; a change inside those 2 s is answered when they end, since Tailscale
  comes up a moment after Wi-Fi. Those tries count towards the 40 before it gives up; only the person
  trying again or a healthy connection starts the count over. A connected session is never dropped for the change alone: it
  pings, and closes only when no byte at all arrives in about 2 s (`receivedByteCount`; TCP's
  keepalive would take 11 s). While the host is still answering a stream request it waits longer,
  because older hosts answer pings after their display work. Held in the background, nothing is
  checked. Tests: `ReconnectSpeedTests`.
- **Local Tailscale detection** (`VantageNetwork.localTailscaleStatus`, `LocalTailscaleStatus`,
  `TailscaleReachability`): commercial WireGuard VPNs (Windscribe, Mullvad), Cloudflare WARP and
  cellular carriers also hand out `100.64.0.0/10` IPv4 addresses, and enabling another VPN on
  iOS/iPadOS disconnects Tailscale's tunnel while leaving a `100.64.0.0/10` address on its own
  `utun*` (or a stale down `utun*`). `VantageNetwork.localTailscaleStatus()` therefore groups active
  non-loopback interfaces (`IFF_UP | IFF_RUNNING`, `!IFF_LOOPBACK`) by interface name and confirms
  Tailscale only when an active interface carries Tailscale's exclusive IPv6 ULA prefix
  (`fd7a:115c:a1e0::/48`, `.connected`), returning `.ambiguousCGNAT(addresses:hasOtherVPN:)` when
  only `100.64.0.0/10` is present and `.disconnected(otherVPNActive:)` otherwise (`otherVPNActive`
  checks for any active `utun*`/`ipsec*`/`ppp*` tunnel interface carrying a routable, non-link-local
  IPv4 or IPv6 address). `VantageNetwork.localTailscaleAddresses()` requires `IFF_UP | IFF_RUNNING`
  and prefers confirmed Tailscale interfaces over CGNAT fallback so `PeerReach` on the host keeps
  working. On the client, `TailscaleReachability.isActive` is true only for `.connected`, exposes
  `otherVPNActive`, and refreshes on foreground/active notifications in addition to `NWPathMonitor`
  so VPN switches made outside Casement are caught even while a session cover is up. Tests:
  `LocalTailscaleStatusTests` (VantageCore), `ConnectionCheckTests` (ClientSessionTests).
- **Tailscale account**: `TailscaleAccount` (client) talks read-only to `api.tailscale.com`
  (`GET /api/v2/tailnet/-/devices`) with either an API access token or an OAuth client
  (`client_credentials` at `/api/v2/oauth/token`, tokens cached ~1 h). Tailscale has no end-user
  sign-in for third-party apps, so the user pastes a key from the admin console; it lives in the
  Keychain. `TailscaleAccountScreen` offers the two key kinds as separate pages (`TailscaleOAuthSetup`, `TailscaleTokenSetup`); the fixture also accepts any key there so sign-in can be exercised. `TailscaleDevicesSheet` lists Macs and PCs (probed with `HostAvailabilityProbe`) and greys out
  other platforms. Debug flags: `-VantageTailscaleFixture 1` serves a fictional tailnet,
  `-VantageOpenTailscaleDevices 1` opens the picker on launch (`-VantageTailscaleJustAdded 1` adds
  its Studio Mac and Desk-PC, showing the "Next Step" pairing rows, which name Casement Host's
  button through `HostNoun.pairingCommand`/`pairingInstruction`),
  `-VantageOpenScreen settings|controls|security|help|about|tailscale|tailscaleOAuth|tailscaleToken|addDevice|controlStrip|controlStripMac|controlStripPC|editPC|transfers` presents one
  screen as a sheet for screenshots (AXe taps don't reach this app in the simulator; swipes do;
  `controlStripMac` edits the first saved Mac and `controlStripPC`/`editPC` the first PC, so pair
  them with `-VantageSeedSamples 1`, which includes one PC).
- **Host environment** (`HostEnvironment`, `VantageHost/Engine`): everything platform-specific a
  `HostSession` needs (displays and capture, the video encoder, display power and status, input,
  clipboard, sound, Curtain, dictation, tailnet names, the receive folder, a clock, the running apps
  and window assist) comes through one struct of
  protocols, chosen once in `HostController.makeEnvironment` (the composition root): the real Mac
  (`MacHostEnvironment`: ScreenCaptureKit, `PowerManager`, `LockMonitor`, `InputInjector`,
  `ClipboardBridge`, `ScreenCurtain`, `HostTranscriber`, `TailscaleCLI`) or the synthetic
  stand-ins (`SyntheticHostEnvironment`: `FakeDisplay`, the test pattern, the chime, no input or
  clipboard). The session never reads `HostOptions` or a singleton, so the Windows host's
  `HostEnvironment` and the Mac's have the same shape, and `HostSessionTests` (root
  `xcrun swift test`) drive the real session over loopback on the synthetic environment. A new
  platform dependency goes behind a protocol here, with a synthetic adapter, never straight into
  the session. Pairing and trust reach the session as `HostTrust` (`TrustStore` on a real host).
  The Apps rail and Fill Windows come through `HostApps` and `HostWindowAssist` (`MacApps` and
  `MacWindowAssist` over the per-Mac `RunningApps` and `WindowAssist`; `SyntheticApps` and
  `SyntheticWindowAssist` on a synthetic host); `HostCapabilities.apps`, `windowFill` and
  `textFocus` are advertised to screen sessions only when both are there, and the session sends
  `appList`/`appIcon` only after `appCommand{subscribe|icons}` and `textFocus` only after
  `windowOptions.reportTextFocus`. Icons go one at a time, each awaited into the connection with 8 ms
  between, so a rail's worth never queues ahead of video. Mac desktop sessions can also subscribe
  to `promptFocus` and `appFocus` through `windowOptions`. The session binds these subscriptions
  to the display after each stream configuration and forwards secure-input changes. On disconnect
  it awaits window restoration for up to 600 ms before releasing the virtual display. Input-only
  and individual-window sessions have no desktop focus subscriptions.
- **Capture lifecycle** (`CaptureLifecycle`, `VantageHost/Engine`; the Windows host's session runs
  the same machine): everything that keeps a picture coming for a screen session lives in one pure
  module, events in and decisions out, with the caller's clock on every event. Events: the device
  asked for a selection; a capture started, failed or stopped; a frame arrived; the status monitor
  changed (lock, secure input, display sleep); Wake (also Retry) or Sleep Display; the displays
  changed; a 250 ms tick. Decisions: start capture on these targets (the display it was on first,
  keeping its codec, then the device's own choice; synthetic displays only the latter), stop it,
  send a `HostStatus` (only when it differs from the last one sent, as the Windows host does), wake
  or sleep the display, re-read the status, begin monitoring, request a keyframe (a wake with
  capture still running), apply a new quality to the running stream, or log a note. It also answers whether input may reach the screen.
  `HostSession.dispatch` feeds it and executes the decisions (`apply`, `execute`), runs the ticks
  while `wantsTicks` (`syncTicker`), and keeps only what is platform-bound: the capture and encoder
  objects, the wait for ScreenCaptureKit to list displays after a wake, and DEBUG
  `--capture-fails-for`. A start replaces whatever was running: from the moment the lifecycle asks
  for one, nothing counts as running until it reports back, so a restart whose every target fails
  (the displays changed, the old capture is gone) enters the watchdog like any other lost picture
  rather than hiding behind a capture that no longer exists, and while the picture is lost every
  start is a recovery attempt, whoever asked for it (the clock, Wake/Retry, a state or display
  change, a request that waited behind a start): the next wait is counted from when that attempt
  ended, not began (a start that takes seconds to fail doesn't use the wait up, and a deadline set
  before it can't retry the moment it fails), with each kind's own delay rule (the clock doubles
  it, Wake/Retry starts it over, a state or display change keeps it). A frame that arrives while a
  start is still under way is credited to the target being tried (`captureAttemptBegan` marks each
  one), so a capture of a still screen that framed before `start` returned isn't stopped by the
  no-frame rule, and a frame from a target that then failed is no credit to the one tried next.
  In the session, `stopCapture` detaches the capture, encoder and pacer before it awaits the
  capture's stop (a ScreenCaptureKit stop can take a while), so a replacement started meanwhile (a
  wake during Sleep Display's stop) is never cleared by the older stop, which stops only what it
  detached; frame, encoder and stall callbacks carry the capture epoch they were made in and are
  ignored after it. A start that finds itself detached, or the session closed, once its capture
  comes up stops that capture itself (the stop that detached it found no stream yet) and leaves
  a replacement's fields alone. The encoder and the capture start side by side
  (`startStreaming`): the pacer is prepared first and keeps the newest frame that arrives early,
  but no frame counts for the lifecycle until the encoder is up (`encoderStarted(epoch:)`), so an
  encoder that fails still fails the start, and either failure stops the other half. Rules below
  are the module's; `CaptureLifecycleTests` check them with a
  fake clock and frame source, `HostSessionTests` over loopback.
- **Keeping the picture moving** (`VideoPacer`, `VantageHost/Engine`; the Windows host's
  `VideoPipeline` is the same design, one encode at a time): up to `maxInFlight` encodes in flight
  (two on the Mac host, one in tests) and the latest frame wins, a still frame
  is skipped unless a keyframe is due, and the encoder's answer to every frame keeps the count
  honest. The encoder (`VideoEncoder`, made through `HostEnvironment.makeVideoEncoder`) puts the
  parameter sets on every keyframe, and the pacer sends `videoConfig` only when they differ from
  the ones it last sent, so the configuration follows what the device actually received: an
  encode written off before its answer came can't take the only copy with it, as the Windows
  pipeline's `_configSent` check guarantees there. Every encode carries a number and the encoder's answer carries it back: an answer from an
  encode already written off (silent for over a second) is dropped, picture and accounting alike,
  so it can't free the slot of the encode that replaced it or put a stale frame on the wire. The
  write-off doesn't wait for the next changed frame (still frames and ScreenCaptureKit's idle
  callbacks never reach the encoder): the pacer names the encode in flight and its deadline
  (`outstanding`), the session's stall watch calls `encodeTimedOut` then, and a timeout for an
  encode already answered does nothing. A changed frame waiting behind an encode stays pending
  through still frames that follow it; they refresh the picture, not the need to send it.
  Two in flight is what gets a Mac to 120 fps: answers come in order, a keyframe or the
  sharper still pass only starts with nothing in flight, and a dropped or written-off encode
  discards the pictures of the encodes behind it (`discardThrough`: they may refer to the lost
  frame) and owes an IDR.
  **Encoder settings** (measured 2026-11-22 on an M3 Max, macOS 27, HEVC): no
  `EnableLowLatencyRateControl`. With it each frame took 14 ms at 2420 × 1668 and 21 ms at 4K,
  so one encode at a time capped a 4K stream at 45 fps; without it 6 ms on scrolling text and
  13 ms at 4K, with frames given more bits under the same target. `MaxKeyFrameInterval` is
  `Int32.max`: the encoder refuses `Int.max` and falls back to a keyframe every second (1.3 MB
  each at 2420 × 1668), which the low-latency mode had hidden. `MaxAllowedFrameQP` still holds.
  A frame VideoToolbox's rate control leaves out (`Outcome.skipped`: no error, no data,
  `frameDropped`, which it does often after a large frame or under a tight ceiling) forces no
  keyframe: the encoder goes on from the last frame it did encode, which the device has (checked by
  decoding a stream with every other frame skipped), so the change is just encoded again; a skipped
  forced keyframe is still owed, and any other failure (`.dropped`) still forces one.
  `VideoPacerTests` cover these on a fake encoder.
  **Keep the callback stack bounded** (2026-12-12). A sustained stream to an iPad simulator
  overflowed VideoToolbox's callback stack. Passing an optional function directly through
  `Mutex.withLock`'s `inout` argument accumulated Swift reabstraction thunks even on reads.
  The extra thread stack below cannot help a callback delivered on a different thread. Store
  the function in `VideoEncoder.Receiver` and invoke it outside the lock. The regression in
  `VideoPacerTests.encoderCallbackDepthStaysBounded` measures depth inside the real callback.
  With the fix an optimized 3,000-frame run stayed at 18 frames of stack. This reproduces a
  stack overflow, though the original #48 report had no trace to compare. Each submission
  captures its own configuration and copies encoded bytes across all block-buffer segments.
  **Where VideoToolbox runs, and an encoder that stops working** (issue #48, 2026-12-09: Host 1.16
  overflowed a thread's stack inside VideoToolbox five times in 13 minutes on an M1 MacBook Air in
  Low Power Mode with an external display; the exact frames were never seen). Every call into
  VideoToolbox for a session (create, properties, encode, invalidate) runs on that encoder's own
  thread (`EncoderThread`, 8 MB of stack, in order), never on the session actor's cooperative
  thread (`start` used `queue.sync` from it) or a dispatch worker (512 KB each); `start` is
  `async`, the thread ends after `stop`'s invalidate (or the encoder's deinit), and an answer
  never comes back inside the `encode` that asked for it (the session hears it through a task).
  On this M3 Max a 4K HEVC session, hardware or software, creates and encodes in 64 KB of stack,
  so the room is a margin for other Macs and modes, not a measured need.
  **Startup on displays and windows** waits for the first picture before allowing two encodes
  in flight. On 2026-12-18 a sample of Host 1.20 showed 16 sessions blocked checking the next
  frame's color properties while the pixel-buffer setup callback waited for a lock. The next
  session blocked in creation. A silent first encode now retires that encoder after one second
  because submitting another frame can race the same setup. Creation gets two seconds on its
  dedicated thread before the caller reports an encoder failure. A late return cannot start
  the stream. Once pictures are flowing, the normal overlap and retry rules apply.
  A dropped frame is
  still retried at once as a keyframe, but `VideoPacer.failureLimit` (4) drops or one-second
  write-offs in a row and the pacer gives up on the encoder (`hasFailed`: it used to feed a
  session VideoToolbox had invalidated as fast as it could answer, for good); the session tells
  the lifecycle (`encoderFailed`), which stops capture and makes a new encoder after 0.5, 1, 2,
  then 4 s (a frame from the new capture resets the ordinary backoff, not this one; only a frame
  the encoder produces does, `encoderWorked`). An encoder VideoToolbox won't create
  (`EncoderError`, reported as `captureFailed(encoder: true)`) counts the same way. The fifth
  failure in a row ends the session (`endSession`): the device hears "This Mac's video encoder
  stopped working." as a `disconnect` and doesn't reconnect by itself.
  `HostSessionTests.anEncoderThatKeepsFailingEndsTheSessionAfterAFewTries` runs both over
  loopback (a real VideoToolbox session that can't be made, and an encoder that fails every
  frame from inside `encode`). The Windows host has the same rules (`VideoPipeline.FailureLimit`,
  `CaptureSupervisor.EncoderFailed`/`EncoderWorked`/`EndSession`; it says "This PC's video
  encoder stopped working."): Encoder failures in `windows-host.md`.
- **Quality, the sharper still screen, and 4:4:4 full-RGB stills** (`AdaptiveController.Limits(preset:)`, `VideoPacer`, `StillFrameEncoder`; the
  Windows host's `QualityProfile` has the same numbers): `SelectDisplay.quality` picks the limits.
  Balanced (`auto`, the default) is text 30 fps / max QP 32, motion 120 fps / 44, still 20, floor
  2 Mbit/s; Fluid (`motion`) 60 fps on a still-ish screen and 120 in motion, 36 / 44, no still
  pass; Sharp Text (`text`) 30/60 fps, 24 / 36, still 14, floor 8 Mbit/s (`maximum`, not offered:
  30/60, 24 / 34 / 18, 10 Mbit/s). `ScreenCapture` pins `colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2`
  and `captureResolution = .best`; `VideoEncoder` gives `DataRateLimits` 3× burst headroom; a
  rate-control-skipped still pass retries after 250 ms up to 3 times.
  Once a screen has settled after the HEVC still pass, a Mac host talking to a client with
  `ClientFeatures.stillFrame` captures one full-RGB (4:4:4) frame via `SCScreenshotManager` (350 ms
  later in Sharp Text, 600 ms in Balanced; never in Fluid) and sends it as `stillFrame` (kind 104):
  lossless PNG when ≤ 650 KB, else the smaller of PNG and JPEG at quality 1.0 (empirical macOS 27.2
  finding: ImageIO JPEG writes 4:2:0 from 0.90 to 0.994 and only outputs true 4:4:4 at quality 1.0),
  capped at 1.2 MB and half a second of stream bitrate, deferred if the link is backlogged and
  cancelled on any dirty frame or input. A 5K PNG of a photo takes about 0.3 s of CPU only to be
  thrown away, so the session remembers one that came out over twice its target
  (`StillFrameEncoder.PhotoMemory`) and goes straight to JPEG at the next stills. It tries PNG again
  after every 8 stills, on a new stream, and once a single frame changes half the screen, so text
  gets its lossless still back. `VideoStreamController` decodes it off-main and displays it
  in `stillLayer` inside `displayLayer` only while its `sequence` still matches the newest video
  frame, hiding it immediately on the next video frame. **Held back for the connection** (2026-11-29): both hosts send
  `streamStats` (kind 22, which every client since 2026-09-22 decodes and older ones ignored, so it
  needs no gate) whenever the stream's bitrate moves: `bitrateKbps` is the AIMD target now,
  `targetBitrateKbps` the stream's start (its `streamConfig`), `captureFPS` the current rate,
  `encodeMillis`/`framesSkipped` 0 (not measured there). The Mac sends from `HostSession`
  (`reportBitrate(since:)` around `qualityFeedback` and a Quality change); the PC from
  `VideoPipeline.BitrateChanged` (feedback, `NoteBacklog`, Quality). Only lost frames or a backed-up
  link take the bitrate below its start, so the session panel's "Picture quality is lower until the
  connection improves" (`PictureHoldback`: under 0.75, clear at 0.9) never shows for a still or quiet
  screen. After a burst of loss the host recovers 10 % every 2 s, so the line can stay half a minute.
  `-VantageReportLoss <seconds>` (DEBUG) has the client report a lost frame in every window for that
  long: against the PC synthetic host the line showed at 5376 of 7680 kbps and cleared at 7588. A
  real bad link still needs a device check.
- **Display Size** (session panel; `DisplaySize`): while fitting, the viewport asked for is the
  device's points × 0.8 (Larger Text) or × 1.25 (More Space), scale ÷ the same, so pixels stay put
  (`ScreenSessionModel.requestedViewport`, sent at connect and through `updateViewport` on a
  change). At Default on a Mac, when the session window's own `UIScreen.nativeScale` is below
  `viewport.scale` (iPadOS More Space, e.g. 1600×1200 @ 2× over a 2752×2064 panel at 1.72×),
  `DisplaySize.pixelExact(_:nativeScale:)` requests even points at 2× (`1376×1032 @ 2`) so the Mac
  matches the panel's pixels instead of rendering 35% extra. External displays, 1× non-Retina
  monitors, 3× displays, Windows PCs, Mac client, and visionOS are untouched; `measuredViewport`
  keeps `displayScale`. Note that `VirtualDisplayGeometry` still applies its 560 pt short-side
  floor, 2560 pt long-side cap, and even-point rounding (and Split View windows use their own
  viewport bounds). A Mac's virtual display takes the points, raised to its 560 pt short-side floor (see
  Virtual display); a PC chooses its mode and scale from them.
  The slider has three tappable names below it, one at each end and one in the middle, with four intermediate sizes per gap
  (`DisplaySize.applied(at:to:on:panelNativeScale:)`): as far between the two names' own points, in even
  ones, with the same pixels, so no device ever asks for less than Larger Text or more than More Space.
  On a Mac the intermediate steps use the endpoints after the 560 pt floor and 2560 pt cap.
  Very close sizes can still share a mode within the 8 pt reuse tolerance.
  The computer is asked once, when the slider is let go (`ScreenSessionModel.isDraggingDisplaySize`):
  on a Mac a size that isn't one of the display's modes is a new virtual display. VoiceOver steps it,
  each step at once; one request stays in flight, so of quick steps the last counts.
  `SavedDevice.displaySize` is saved as the nearer name, all an earlier build can read there, and
  `displaySizeBetween` as the exact place, which an earlier build drops if it saves the computer.
  `--synthetic-fits-display` (DEBUG) makes a synthetic host offer fitting (`canManageVirtualDisplay`).
- **Siri** (`HostCommand.openSiri`, `HostCapabilities.siri`, golden vectors `hostCommandOpenSiri`,
  `authResultSiri`): the Mac host advertises it to screen and input-only sessions when its
  environment can (`HostEnvironment.openSiri`) and opens `/System/Applications/Siri.app`
  (`com.apple.siri.launcher`, a background launcher) with `NSWorkspace.openApplication`, which starts
  Siri whatever its keyboard shortcut; macOS asks to turn Siri on if it's off. Checked on this Mac
  (macOS 27.2): opening the launcher brought Siri to the front with key focus. A synthetic host logs
  "open Siri (synthetic: nothing to open)"; checked from the session panel. The PC never advertises
  it (Windows has no equivalent Casement can trust), and `HostSessionCore` ignores the command.
- **Frame rate** (2026-11-22; both hosts): the stream runs at most at
  `AdaptiveController.fpsCap(requested:displayRefresh:)` (`FpsCap` on Windows): the smallest of
  `selectDisplay.targetFPS`, the captured display's refresh rate (after fitting) and 120
  (`maxFPS`; no device shows more, so a 240 Hz PC monitor still streams 120). The client asks for
  `DisplayFrameRate.current()`: its screen's `maximumFramesPerSecond` (120 on ProMotion, 90 on
  Vision Pro), 60 in Low Power Mode or when the device is hot, and asks again when either changes
  (the host restarts the stream). `StreamRefreshHint` keeps a ProMotion panel at the stream's
  rate with a display link while frames arrive (a sample-buffer layer alone doesn't ask for
  120) and lets it slow down half a second after they stop. On a Mac display refreshing at one to eight whole multiples of the
  requested rate, capture leaves nine tenths of a frame between two (`CaptureRate.minimumInterval`): told to leave a whole one, ScreenCaptureKit gave
  108 fps of 120 on an M3 Ultra, most likely because it leaves out each refresh that comes a moment
  early. For other ratios and windows the interval stays a whole frame so the extra allowance
  cannot push e.g. 90 fps up to 96 on a 96 Hz display. On Windows `WgcCaptureStream` lets a frame
  come 2 ms early. A whole-screen HEVC stream above 60 fps on Apple silicon leaves the
  encoder's real-time mode (`VideoEncoder.Configuration.encodesAtFullSpeed`), which gave 91 fps
  at 2752 × 2064 on an M3 Ultra against 120 without it. It goes by what the device asked for, so
  Sharp Text leaves that mode too, though it still sends at most 60. The starting bitrate is the 60 fps
  one; `maxFPS` in `HostCapabilities` is 120. Hosts before this clamp to 60, and clients before
  it ask for 60. The secure-desktop helper on Windows stays at 60. **Send backlog**: over TCP an
  overloaded link shows up as delay, never as loss in the device's report (its `queueDepth` is
  always 0), so the Mac host counts video frames the network stack hasn't taken yet across the
  session (`SendBacklog`); three waiting at once (`fullAt`) in a feedback window counts as loss and
  cuts the bitrate, and at six waiting (`maxWaiting`) `VideoPacer` holds and coalesces new encodes
  until a frame drains (`linkDrained`) so video never head-of-line blocks control messages such as
  `hostStatus` or `streamConfig` behind hundreds of queued frames, as the Windows host's lane drop
  (`NoteBacklog`) already did. `--synthetic-refresh 120`
  (DEBUG) gives a synthetic host a 120 Hz pretend display. The mode's ceiling
  reaches the encoder (`VideoEncoding.setMaxQP`, `kVTCompressionPropertyKey_MaxAllowedFrameQP`,
  which VideoToolbox takes mid-session) before the frame it applies to; before this the Mac set 44
  at session start and never changed it. Once the screen has been still for `sharpenDelay`
  (300 ms) after an encode, `sharpenIfDue` encodes the last frame once more as a P-frame under the
  still ceiling: SCK sends nothing for a still screen and re-encoding at the motion ceiling changes
  nothing, so text scrolled at QP 44 used to stay soft. Every other encode moves the deadline, so
  scrolling costs nothing; a keyframe or a change owed goes first; one pass per still picture (a
  skipped pass isn't retried); the next encode puts the mode's ceiling back. `HostSession`'s
  `watchSharpen` keeps one timer on `sharpenDeadline`, like the stall watch. Measured with
  VideoToolbox at 2560×1600 (dense coloured text scrolled at 8 Mbit/s, HEVC): luma PSNR 33.4 dB
  after scrolling, 46.2 dB after one pass at 18 (≈ 830 KB), 42.6 dB at 22 (≈ 570 KB), 39.0 dB at
  26 (≈ 320 KB); H.264 is similar. HEVC 4:4:4 isn't available from Apple's hardware encoders
  (`docs/research/media-pipeline.md`), so colour fringes on small text come down to bits too. A
  quality change on a running stream (`CaptureLifecycle` sees a `selectionRequested` equal to what's
  wanted apart from quality) is `.applyQuality`: `VideoPacer.setQuality` applies it without a
  restart (`ClientSession.setQuality` resends the last request with only the quality changed).
  On a PC the same pass runs, but NVIDIA's encoder ignores the QP ceiling altogether
  ([windows-host.md](windows-host.md)), so there it costs a few KB and changes nothing.
- **Stream pause** (`streamPause` 66, gated on `HostCapabilities.streamPause`, Mac host only;
  2026-11-29): a device whose app went to the background for a moment holds its connection
  (Leaving for a moment in [client.md](client.md)) and asks the host to hold the stream. `HostSession.setPaused`
  pauses the pacer (`VideoPacer.pause`: frames still refresh `latest`, nothing is encoded, an encode
  that answers after the pause is thrown away and owes a keyframe, feedback is ignored so the bitrate
  doesn't fall, no sharper still pass), and a pacer made by a restart meanwhile starts paused.
  Capture keeps running, so the lifecycle sees frames and the watchdog and the stall watch stay quiet.
  Sound stops (`stopAudio`) and starts over on the resume with a fresh `audioConfig`, so nothing
  queued plays late; an `audioRequest` while paused only changes what the resume does. The resume is
  `VideoPacer.resume`: a keyframe of the screen as it is, at once. Input, the clipboard, status,
  pings and Curtain go on as usual. Test: `HostSessionTests.aPausedStreamSendsNothingAndTheResumeOpensWithAKeyframe`.
- **Display sleep** (`PowerManager`/`DisplayPower`, `LockMonitor`, `HostSession`, through
  `HostPowerControl` and `HostStatusMonitor`, decided by `CaptureLifecycle`): while the
  display sleeps, ScreenCaptureKit lists no displays and stops any stream (SCStreamError -3815,
  "Failed to find any displays or windows to capture"). Never end a session because capture
  can't start (that was the reconnect loop): capture waits, `HostStatus.isDisplayAsleep` (optional;
  nil from older hosts) tells the client, and capture restarts with a keyframe when the display
  wakes (NSWorkspace screensDid*, a 1 s poll, the controller's restart; one start at a time, a
  request made meanwhile takes over afterwards; the asleep notice stops the capture at once rather
  than waiting for ScreenCaptureKit, so nothing encoded before the sleep arrives after the wake,
  and a wake that finds capture still running asks for a keyframe instead). The
  injector, power assertion, and status monitor live for the session, not the capture. Connecting
  wakes a sleeping display before listing displays; input while asleep wakes it (≤ 1/s) instead
  of being delivered (releases still are), except for 2 s after Sleep Display; the Wake command
  always wakes. Waking is `IOPMAssertionDeclareUserActivity(kIOPMUserActiveLocal)` re-using one
  assertion id (Remote lights the display on macOS 27 too; a fresh id per call leaked an assertion
  every time). On the development Mac display sleep also posts `com.apple.screenIsLocked` + Secure Input
  even with screen lock off; both clear on wake. **Awake but no picture** (capture won't start;
  once seen after a wake, when SCK listed no displays for 10+ s): the lifecycle's watchdog
  retries (0.5 s doubling to 5 s) for the whole session, logs every attempt as "capture
  unavailable for N s: <reason>; trying again" with the panel state (category `session`),
  re-declares local activity when CGDisplayIsAsleep or an empty active-display list says the panel
  is off (IOKit has no display power state on Apple silicon), watches every capture start and
  treats one with no frame in 5 s as failed (armed on every start as the Windows host does, not
  only after a failure), and after 3 s sets `HostStatus.isScreenUnavailable` (optional), cleared on
  the first frame back. Wake doubles as Retry (restarts capture at once). Client: once the picture
  has been live, `MacScreenNote` (last frame dimmed, glass note, Wake/Retry button, tap anywhere)
  shows "The Mac's display is asleep" or "Waiting for the Mac's screen…", never a frozen frame
  without a word; before the first picture the connecting card says it ("The Screen Didn't Start",
  "The Mac's Display Is Asleep") with Try Again or Wake beside Cancel; the lock
  banner hides only while asleep. `ClientSession`
  resets its reconnect backoff only once the host answers the stream request or the connection
  lasted 10 s, and idle video never triggers a reconnect. How soon it tries again is under
  Reconnecting, below. Debug: host `--display-asleep` (with
  `--synthetic-capture`: the pretend display, `FakeDisplay`, starts asleep; sleep and wake
  commands flip it, and its capture stops when it sleeps as ScreenCaptureKit's does; a synthetic
  host never reads the real Mac's display power, so a test host on a Mac whose screen is off still
  behaves) and
  `--capture-fails-for <s>` (each session's capture fails that long from its first stream
  request). Tests: `CaptureLifecycleTests` (the rules on a fake clock), `HostSessionTests` (the
  Mac session over loopback: sleep and wake, a missing picture), `DisplaySleepSessionTests`,
  `HostStatusTests` (VantageCore),
  `SessionUITests.testSleepDisplayShowsAsleepStateAndWakes` (synthetic host with
  `--display-asleep`; `TEST_RUNNER_VANTAGE_SYNTHETIC_HOST=127.0.0.1:<port>` and
  `TEST_RUNNER_VANTAGE_TEXT_SIZE=<content size category>` override the defaults),
  `testMissingPictureIsExplainedUntilFramesReturn` (synthetic host with `--capture-fails-for 6`,
  default 127.0.0.1:47822, `TEST_RUNNER_VANTAGE_UNAVAILABLE_HOST` overrides).
