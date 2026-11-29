# Security

Casement controls computers, so security reports matter more than most bugs. Thank you for taking the time.

## Reporting a vulnerability

Please **don't open a public issue** for a security problem. Report it privately through [GitHub's private vulnerability reporting](https://github.com/dlev02/Casement/security/advisories/new). Include what you found, how to reproduce it, and which versions and platforms it affects.

You'll get a reply as soon as I can, usually within a week. Once a fix ships, I'm glad to credit you in the release notes unless you'd rather stay anonymous.

## What's in scope

- The Casement apps and Casement Host for Mac and Windows, built from this repository or downloaded from its releases or the App Store.
- The wire protocol, pairing, and device authentication (`Packages/VantageCore`, `WindowsHost/src/Vantage.Protocol`).
- How secrets are stored: device identity keys, Tailscale keys, and saved Mac passwords.
- Casement Host's self-updaters (`VantageHost/Updates` and how it uses Sparkle on a Mac, `WindowsHost/src/Vantage.Host.Windows.Platform/Updates` on Windows).

## How Casement is meant to be secure

- **Network boundary.** Casement Host accepts connections that reached the computer's own Tailscale address. With **Local and VPN connections** on (Casement Host for Mac, off by default) it also accepts private, link-local and unique-local addresses (10/8, 172.16/12, 192.168/16, 169.254/16, fe80::/10, fc00::/7) — a home network, a cable or your own VPN — never a public one. A connection counts as Tailscale only when it reached the computer's own Tailscale address; anything else in Tailscale's range (100.64.0.0/10 is also carrier-grade NAT's and other VPNs' range) is treated like any other private network, and Casement Host for Windows refuses it. Release builds refuse everything else, including loopback. Over Tailscale, transport encryption comes from Tailscale's WireGuard tunnel. At most 16 connections may wait to say hello at once, 2 from one address, for 5 seconds each, and nothing larger than 64 KB is read from a device before it signs in (Casement Host for Windows keeps the first three limits).
- **Encryption outside Tailscale.** A connection from outside the tailnet must be encrypted by Casement or the host refuses it. Each side sends a fresh X25519 share in its first message, and both Ed25519 signatures of the handshake cover both shares, so a device in the middle can't substitute its own. HKDF-SHA256 over the shared secret, salted with a hash of the whole handshake, gives one ChaCha20-Poly1305 key per direction; every frame after the host's challenge is a sealed record with a counter nonce, so a tampered, replayed, reordered or dropped record ends the connection, and so does a plain frame after the switch. The file channel is sealed with keys derived from the session's and its single-use token. There, a device pairs only with the pairing link Casement Host shows as a QR code. It carries the computer's key, which the device checks before it connects, and a one-time 256-bit secret the device proves with an HMAC-SHA256 over the whole handshake, so nobody on the network can stand in for either side or learn anything to use later. The six-digit code is accepted only over Tailscale. A device only ever records a computer's key from the network over Tailscale. Bonjour discovery and a saved private address are only routes: the host must still prove the key the device paired with, or the device tries the next route.
- **Device identity.** Every client and every host has an Ed25519 key kept in the Keychain (DPAPI on Windows). The client opens each connection with a fresh nonce, the host signs it back to prove it holds the key it names, and the client refuses a host whose key isn't the one it saw on the device's first connection (Edit Device shows the fingerprint). Only then does the client sign the host's challenge, in a transcript tied to that host and to what the connection is for, so a signature can't be carried to another host or reused to open a screen session.
- **Paired devices.** A Mac keeps its list of paired devices in the Keychain, where other programs can't read it, rather than in preferences, which any program you run can rewrite.
- **Pairing.** A new device needs the six-digit code shown on the host. A code expires after 10 minutes and is destroyed after 5 wrong guesses, and each wrong guess costs the peer a second. A pairing link expires after 10 minutes, works once, and is destroyed by one wrong answer, which counts as a wrong code. Casement Host for Mac also limits guesses across codes: 3 wrong codes in a row pause pairing for 5 minutes, and 10 with no successful pairing in between lock it until someone at the Mac chooses Allow Pairing Again. The counts survive a relaunch and are kept in the Keychain beside the paired devices; one that can't be read counts as locked. Devices already paired connect as usual throughout. (Casement Host for Windows keeps only the per-code limit for now.)
- **Revocation.** Removing a device in Casement Host revokes its key and closes its open connections.
- **Input that counts as real** (Casement Host for Mac, when built with its virtual-device profile). Casement Host clicks and types through a virtual mouse and keyboard that macOS treats like ones plugged into the Mac, so remote input now reaches what ignores other software's input: Little Snitch's alerts, launchers such as Raycast, and password fields. That's the point (you can answer a security prompt from your iPad), and it means a connected device can do anything someone sitting at the Mac could, including approving security prompts. The devices exist only while a paired device that has proved its key is connected, are fed only that device's input, and disappear when it disconnects or Casement Host quits, releasing every key and button. Their input passes the curtain the same way the session's other input does. Nothing else on the Mac can send through them.
- **Secrets.** Tailscale keys and Mac passwords live in the Keychain, readable only while the device is unlocked, and are never logged.
- **Updates.** Casement Host installs an update only if it's signed with a release key, whose public half is built into the app. On Windows the signature covers the version and the download's SHA-256. On a Mac, Sparkle needs an EdDSA signature on both the update feed, which names the version, and the download, and checks the download's before unpacking it; the new app's Developer ID signature must be valid too. Only a newer version is accepted, so whoever controls the download can't substitute a file or roll a copy back to an older version. A feed that fails its signature is refused however long that goes on. Sparkle does let a download code-signed by the same Developer ID team stand in for the download's own EdDSA signature, as its way through a key change, but only a feed signed with the release key can offer one. The private keys aren't in this repository.

## Known limits

These are deliberate, documented trade-offs, not vulnerabilities:

- Anyone who can use an already paired, unlocked device can control the computers it's paired with. Turn on the app lock (Face ID, Touch ID, or Optic ID) in Settings › Privacy & Security.
- With Local and VPN connections on, Casement Host announces the Mac's name and a fingerprint of its public key to everyone on that network, as AirPlay and file sharing do. Anyone on the network can see a Casement Host is there and try to connect; only a device that already paired, or that has the pairing link on show, can sign in.
- Type Password and Log In with Screen Sharing use the Mac's built-in Screen Sharing (Apple Remote Desktop authentication), which is only as strong as that protocol. It's used only over your tailnet or, at the login window, your home network.
- Every device on your tailnet can reach Casement Host's port unless your access rules say otherwise. Without a pairing code it can't get in, but it can use up a code that's showing with wrong guesses (on a Mac, pause pairing for 5 minutes or lock it until you allow it again); choose New Code on the host if one disappears. [Limit who can reach it](#limit-who-can-reach-casement-host) to stop this.
- The update signature protects the download, not a computer that's already compromised: Casement Host for Windows lives in a folder your user account can write to, so a program already running as you could change it, with or without updates.
- **Control administrator prompts and apps** (Windows, off by default) installs Casement Host Service, a Windows service that runs as SYSTEM so a paired device can answer administrator (UAC) prompts, unlock the PC at its lock screen, and use apps such as Task Manager. Devices still connect only to Casement Host, which talks to the service over a local channel limited to the signed-in user and checked with a key made when the service was installed. But a program already running as you could pose as Casement Host and answer an administrator prompt through it, so turn it on only if you need it. It can't sign in to a PC after a restart. Turning it off, or uninstalling Casement Host, removes it. (Versions before it used an elevated launch task that any program running as you could start; turning the setting on now removes that task.)
- Anyone who sees the pairing QR code or link in its ten minutes (over your shoulder, in a screen recording, in a message you sent yourself) can pair a device; treat it like a key and choose New Code if it may have leaked. If another app on your iPhone claims Casement's link format, scanning with the Camera app could open that app instead; Add Computer → Scan Pairing Code avoids this.
- Casement Host never accepts connections from public addresses, so port forwarding won't work; use Tailscale or your own VPN.
- Casement hasn't had an independent security audit.

## Limit who can reach Casement Host

If other people have devices on your tailnet, a new tailnet's default rule lets them reach every port on your computers, including Casement Host's (TCP 47820). In the [Tailscale access controls](https://login.tailscale.com/admin/acls/file), replace the rule that allows everything with these, using your own login name, and leave the rest of the file as it is:

```jsonc
"grants": [
  // My devices reach everything.
  { "src": ["you@example.com"], "dst": ["*"], "ip": ["*"] },
  // Everyone else reaches their own devices.
  { "src": ["autogroup:member"], "dst": ["autogroup:self"], "ip": ["*"] },
  // Everyone can still use exit nodes.
  { "src": ["autogroup:member"], "dst": ["autogroup:internet"], "ip": ["*"] },
],
```
