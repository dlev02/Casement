# Casement Host 1.9

Casement Host 1.9 goes with [Casement 1.3](1.3.md). Most of the new features in this release are for
Macs; Windows PCs get the large-clipboard fix, the stricter Tailscale check, and the new quality
signal.

## Live session details in the Mac menu

Click the Casement Host icon in the menu bar while a device is connected and its row now shows live
numbers: measured frames per second and bit rate (`60 fps · 2.8 Mbps`), with a compact block
underneath listing the route (**Tailscale**, **Local Network**, or **Private Address**, marked
**Encrypted**), the display's pixel size (with **Fitted** when using a virtual display), and the
video codec and Quality setting in Casement's own words (**Fluid**, **Balanced**, or **Sharp
Text**). Numbers are sampled only while the menu is open. Hover a connected device's row for quick
**Send Files** and **Disconnect** buttons.

![Casement Host's menu bar popover showing a live session's frame rate, bit rate, route, and display](images/host-1.9-live-menu.png)

## Reworked Settings, and Keep This Mac Awake

Casement Host's Settings on the Mac are easier to scan and have two new tabs (**Agents** and
**Help**):

- **General** opens with the Casement Host icon, version, and the same live status line as the menu.
  **Start at Login** moved here from the old Reboot tab, right above a new **Keep This Mac Awake**
  switch (off by default) that prevents idle system sleep so your devices can reach the Mac any
  time. Its display can still sleep, and closing a MacBook lid still sleeps the Mac unless it's on
  power with an external display.
- **Updates** sits right underneath with **Install Updates Automatically** and **Check for
  Updates**.
- **Local and VPN Connections** (renamed from Local network connections) now displays **This Mac's
  Addresses** with a **Copy** button for each address you might enter as a Private Address in
  Casement.
- **Restart** (renamed from Reboot) holds only restart features: **Ask Before Restarting** (covering
  restarting, shutting down, logging out, and Software Update), **Restart Safely…**, and the
  **Before Login** checks.
- **Devices** shows every paired device with the right iPhone, iPad, Mac, or Vision Pro glyph, when
  and how it paired, and when and over which route it last connected. Click the info button (`i`) on
  any row to view its key fingerprint or rename it.

![Casement Host's reworked General Settings tab on Mac](images/host-1.9-settings-general.png)

## Pairing QR codes, Apple Account pairing, and a pause after wrong codes (Mac)

- **Pairing QR code and link.** **Pair a Device** now shows a QR code and a **Copy Link** button
  above the six-digit pairing code. Scan it on your iPhone or iPad, or paste the link on any device,
  to fill in the Mac's details, pin its identity key, and pair even outside Tailscale. Links expire
  after ten minutes and work once.
- **Pair through your Apple Account.** In the official Casement Host 1.9 download, **Settings >
  Devices > Pair My Devices Automatically** (on by default) keeps a pairing secret in your iCloud
  Keychain so your own devices signed in to the same Apple Account with iCloud Keychain on pair
  without typing a code. Casement Host posts a notification on the Mac whenever a device pairs this
  way. If you remove a device in Settings, it won't re-pair automatically — it must pair again with
  a code or QR code. (Self-built copies without the official signing profile don't include this
  switch.)
- **Pairing pause and lockout.** Three wrong pairing codes in a row pause pairing for five minutes
  and withdraw the current code. Ten wrong codes with no successful pairing in between lock pairing
  until someone at the Mac chooses **Allow Pairing Again** in the menu's **Needs Attention** section
  or at the top of **Settings > Devices**. Already-paired devices keep connecting normally.

![Pair a Device in Casement Host showing the pairing QR code, Copy Link, and six-digit code](images/host-1.9-pairing-qr.png)

## Input the Mac treats as real (Mac)

In the official Casement Host 1.9 download, clicks and keystrokes from your devices now travel
through a virtual mouse and keyboard that macOS treats like real hardware (one pair per connected
session, removed as soon as you disconnect). The goal is to let clicks and keys reach system prompts
and security apps — such as Little Snitch alerts — that ignore standard synthetic input.

Two honest notes:

- **Official download only.** Plain self-built copies of Casement Host stay on the previous input
  path.
- **Needs real-Mac testing.** The virtual mouse and keyboard have been verified in a test window,
  and an accidental run confirmed clicks and keys reached a Little Snitch alert window, but clicking
  a real alert button, unlocking the lock screen, and using Curtain with virtual input haven't been
  confirmed end to end yet. Please report how it behaves on your Mac.

## Agents on your Mac (Mac)

Casement Host 1.9 adds a new **Settings > Agents** tab (off by default). Turn on **Let agents use
this Mac** to start a local MCP server on `127.0.0.1:47810/mcp` that lets AI coding tools — **Claude
Code**, **Codex**, **Cursor**, **Antigravity**, or another local MCP client — see your Mac's
screen, read interface controls, click, type, and open apps while you watch and approve from your
Mac or any connected device.

- **One token per agent, pinned to its app.** **Connect an Agent…** gives you the copy-paste setup
  command or config file entry for each tool and shows **Connected** live once it signs in. Each
  token is stored in your Keychain and pinned to the first signed app that uses it; unsigned tools
  are refused.
- **Granular control and approvals.** Each agent has switches for opening apps and files, using the
  clipboard (never private password-manager items), borrowing the pointer, system shortcuts, and
  **Ask before every action**, plus per-app rules (**Ask First**, **Allow**, **Never**). Password
  managers, security and permission prompts, privacy and password panes in System Settings, password
  fields, the lock screen, and Casement itself are always off limits.
- **You always take priority.** Touching your Mac's mouse or keyboard — or touching your device's
  screen — pauses every agent immediately and puts a borrowed pointer back where you left it.
  Approvals show in a floating panel on the Mac, in the menu bar, and on every connected device, and
  deny automatically after two minutes.
- **Local log and agent reports.** Every tool call is logged on the Mac (kept for 7, 30, or 90 days,
  with optional screenshots and clipboard text omitted). Agents can also file problem reports that
  stay in **Settings > Agents** until you inspect and send or delete them.

**Not yet tried on a live Mac desktop:** the server, tokens, permissions, approvals, and pause rules
were verified end to end against a pretend test desktop, and Claude Code and Codex connected cleanly
over the local socket, but driving real macOS apps on a real desktop still needs hands-on testing.

![Casement Host's Agents tab in Settings on Mac](images/host-1.9-agents-settings.png)

## Built for Casement 1.3's new session features

- **Apps rail, Fill Windows, and text-field keyboard (Mac):** Casement Host tracks open apps without
  polling, sends compact icons on demand, brings apps forward or hides/quits them, resizes windows
  to fill the screen (and puts untouched windows back when you turn Fill Windows off or
  disconnect), and reports when focus enters or leaves a native text field.
- **Siri (Mac):** launches Siri directly when tapped from Casement's session panel or control strip.
- **Stream pause when you switch apps (Mac):** when Casement holds a session in the background on
  iPhone or iPad, Casement Host stops encoding video and sound until you return, then opens with a
  fresh frame right away.
- **Mac model name (Mac):** tells paired devices your Mac's model (such as `MacBook Pro (14-inch)`)
  for cards and Info.
- **Quality notice (Mac and PC):** both hosts now let Casement know when they lower bitrate for a
  slow connection so the session panel can show an honest notice.

## Safer connections and a reliable clipboard (Mac and PC)

- **Stricter Tailscale check (Mac and PC).** Both hosts now count a connection as Tailscale only
  when it arrives at the computer's own Tailscale address. On a Mac, anything else in that address
  range is treated as a private-network peer (requiring Casement's encryption and **Local and VPN
  Connections**). On Windows, non-Tailscale connections are refused.
- **Cap on connections before sign-in (Mac and PC).** Both hosts allow at most 16 unauthenticated
  connections at once (2 per address) and close any that don't say hello within five seconds. The
  Mac host also refuses messages over 64 KB before sign-in.
- **Large clipboards no longer drop sessions (Mac and PC).** Copying a huge picture, big rich-text
  document, or multi-megabyte text block used to exceed one message and knock the session into a
  reconnect loop — including on Windows. Both hosts now drop the image first, then rich text, then
  text if a copy won't fit, keeping the session connected. Both hosts also send the initial
  clipboard once per session instead of on every capture restart, and the Mac host marks incoming
  copies local to this Mac so Universal Clipboard doesn't echo them back.

## Report a Problem and private logs (Mac)

A new **Settings > Help** tab (plus **More > Save a Report…** and **More > Report a Problem…** in
the menu) lets you review every line of a diagnostic report with **Show Report…**, save one plain
text file with versions, permissions, displays, video encoders, crash reports, and recent activity —
with names and addresses stripped out — or open a prefilled GitHub issue. Clear logs anytime in
**Settings > Help > Clear Logs**.

Wording across Mac Settings and the menu was also tidied up: consistent capitalization, **Send
Files** everywhere, **Bit Rate** in Mbps/kbps, and **device** instead of "iPad" wherever any device
can connect.

## Mac vs. Windows in 1.9

| Feature | Mac | Windows PC |
| --- | --- | --- |
| Large-clipboard fix and once-per-session initial clipboard | Yes | Yes |
| Stricter Tailscale address check and pre-sign-in connection cap | Yes | Yes |
| Lower-quality connection notice for the session panel | Yes | Yes |
| Live session stats in the menu, reworked Settings, Keep This Mac Awake | Yes | No |
| Apps rail, Fill Windows, keyboard for text fields, Siri, stream pause | Yes | No |
| Pairing QR code and link, Apple Account pairing, pairing pause/lockout | Yes | No |
| Virtual mouse and keyboard (official download) | Yes | No |
| Agents (local MCP server) | Yes | No |
| Report a Problem and on-device redacted log | Yes | No |

## Getting the update

Hosts running 1.4 or later update by themselves when nothing is connected, or you can check in
**Settings > General > Updates**. To get virtual mouse and keyboard input and Apple Account pairing
on a Mac, install the official Casement Host 1.9 release rather than a plain self-built copy. On
Windows, an update doesn't replace an already-installed Casement Host Service — turn **Control
administrator prompts and apps** off and on again if you use it.

- **Mac:** download the DMG from [Releases](https://github.com/dlev02/Casement/releases/latest),
  open it, and drag Casement Host to Applications.
- **Windows, Intel/AMD:** download `Casement-Host-Setup-x64.exe` and choose Install.
- **Windows, ARM:** download `Casement-Host-Setup-arm64.exe` and choose Install.

Saved pairings and settings stay in place.
