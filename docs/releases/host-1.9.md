# Casement Host 1.9

Host 1.9 goes with [Casement 1.3](1.3.md). Most of what's new is for a Mac; a PC gets smoother
motion, the stricter Tailscale rule, and the large-clipboard fix.

## Smoother motion (Mac and PC)

A stream used to stop at 60 frames a second. It now follows the device's screen: up to 120 on an
iPhone, iPad or MacBook Pro with ProMotion, 90 on Apple Vision Pro, never more than the computer's
own display, and 60 for Sharp Text. A Mac encodes its screen about twice as fast, and lowers the bit
rate when frames pile up on a slow connection instead of falling behind. Both hosts tell your device
when they've lowered the picture for the connection, so the session panel can say so.

## The live session in the menu (Mac)

A connected device's row in the menu shows how the session is going: frames a second and bit rate
(`60 fps · 2.8 Mbps`), the route, the display's size (Fitted for one made for the device), and the
codec and Quality. The numbers are measured only while the menu is open. Hover over the row for
Send Files and Disconnect.

![Casement Host's menu with a live session's frame rate, bit rate, route and display](images/host-1.9-live-menu.png)

## Settings, and Keep This Mac Awake (Mac)

**General** starts with Start at Login and a new **Keep This Mac Awake** (off), which stops idle
sleep so your devices can always reach the Mac; the display still sleeps, and so does a MacBook
with its lid closed unless it's on power with an external display. **Local and VPN Connections**
(once Local network connections) lists This Mac's Addresses to copy into Casement's new Private
Address. Reboot is now **Restart**. **Devices** shows each device with its own symbol, how it paired,
and when and how it last connected; its `i` button shows its key or renames it. **Agents** and
**Help** are new tabs.

![Casement Host's General settings on a Mac](images/host-1.9-settings-general.png)

## Pairing (Mac)

- **A QR code and link.** Pair a Device shows a QR code and Copy Link above the code. Scanned or
  pasted on a device, it brings the Mac's key with it, so it pairs outside Tailscale too. A link
  works once, within ten minutes.
- **Through your Apple Account.** Settings > Devices > Pair My Devices Automatically (on) keeps a
  secret in your iCloud Keychain, so your devices on the same Apple Account pair over Tailscale with
  no code. The Mac shows a notification each time; a device you remove needs a code to come back.
- **Wrong codes pause pairing**: three in a row for five minutes, and ten without a success until
  someone at the Mac chooses Allow Pairing Again (in the menu or Settings > Devices).

![Pair a Device with the pairing QR code, Copy Link and the six-digit code](images/host-1.9-pairing-qr.png)

## Clicks and keys the Mac treats as real (Mac)

Some windows ignore clicks and keys from other apps: Little Snitch's alerts, for one. Each
connected device now clicks and types through a virtual mouse and keyboard that macOS treats like
real ones, there only while the session lasts. Pointer movement, scrolling and typed text arrive as
before.

## Agents (Mac)

Settings > Agents, off by default. Turn on Let agents use this Mac and AI coding tools on the Mac
(Claude Code, Codex, Cursor, Antigravity, or another MCP client) can see the screen, read it,
click, type and open apps, while you watch and approve from the Mac or a connected device.

- **Connect an Agent…** gives each tool its setup command and shows Connected once it signs in.
  Each agent's token is kept in your Keychain and tied to the first signed app that uses it.
- **Each agent has its own permissions** and per-app rules (Ask First, Allow, Never). Password
  managers, security prompts, the lock screen, System Settings' privacy and password pages,
  password fields and Casement itself are always off limits.
- **You come first.** Touching the Mac's mouse or keyboard, or your device's screen, pauses every
  agent and puts a borrowed pointer back. Requests show on the Mac and every connected device, and
  are denied after two minutes without an answer.
- **A log stays on the Mac** for 7, 30 or 90 days, and reports agents file wait in Settings > Agents
  until you send or delete them.

![The Agents tab in Casement Host's Settings](images/host-1.9-agents-settings.png)

## For Casement 1.3's sessions (Mac)

The Mac lists its open apps for the Apps rail, brings them forward, hides or quits them, fills
windows to the screen and puts them back, and says when you tap into a text field. It starts Siri,
stops sending picture and sound while a device holds a session in the background, and tells your
devices its model. A Mac that's already locked when you connect shows as locked, with Unlock,
instead of asking you to approve a secure text field. And when Casement Host quits, restarts or
logs out, it tells connected devices which, so Casement offers Log In with Screen Sharing only when
logging in would help.

## Safer connections and a steadier clipboard

- **Tailscale means Tailscale** (Mac and PC). Other networks use Tailscale's address range too, so
  a connection counts as Tailscale only when it reaches the computer's own Tailscale address. A
  Mac treats anything else as Local and VPN Connections, encrypted; a PC refuses it.
- **A limit before sign-in** (Mac and PC): 16 connections waiting at most, 2 from one address, five
  seconds each to say hello. A Mac also refuses anything over 64 KB until the device signs in.
- **Big clipboards** (Mac and PC) used to drop the session into a reconnect loop. The host leaves
  out the picture, then the formatting, then the text, until a copy fits, and sends the clipboard
  once a session, not each time the picture restarts. A Mac keeps what a device pastes off
  Universal Clipboard.

## Report a Problem (Mac)

Settings > Help (or More in the menu) saves one text file with versions, permissions, displays,
crash reports and recent activity, names and addresses left out, or starts a GitHub issue. Show
Report… shows every line first; Clear Logs deletes the log.

## Getting the update

With Install Updates Automatically on (the default), Casement Host 1.4 or later checks once a day
and installs an update when nothing has been connected or open for five minutes; Settings >
General > Updates checks at once. Older hosts need one download by hand. A copy of the Mac host
built from the source code has neither the real-feeling clicks and keys nor Apple Account pairing.

- **Mac:** download the DMG, open it, and drag Casement Host to Applications.
- **Windows, Intel/AMD:** download `Casement-Host-Setup-x64.exe` and choose Install.
- **Windows, ARM:** download `Casement-Host-Setup-arm64.exe` and choose Install.

Saved pairings and settings stay in place.
