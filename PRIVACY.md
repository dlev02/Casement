# Privacy Policy

**Effective December 22, 2026**

This policy covers the Casement apps for iPhone, iPad, Apple Watch, Apple Vision Pro, and Mac, and Casement Host for Mac and Windows (together, "Casement"). Casement is made by Drew Levinson.

## The short version

Casement doesn't collect any information about you. There is no Casement account, no Casement-hosted server, and no advertising, analytics, tracking, or third-party crash reporting. Your screen, individual Mac windows, keystrokes, clipboard, sound, and files travel directly between your paired devices over your own [Tailscale](https://tailscale.com) network, or, if you turn on local and VPN connections, straight across your home network, a cable, or your own VPN. If you use **Share a Window…** in Casement Host for Mac to share a window with a browser, that session connects to a self-hosted HTTPS sharing server you enter. Nothing is sent to the developer.

## What stays on your devices

Casement stores the following on your devices to work. None of it is sent to the developer.

**In the Casement app:**

- The computers you've added: their names, addresses (including any private address you add), the model each computer reports about itself (such as "MacBook Pro (14-inch, Nov 2023)", read on that computer from its own system, with no network lookup), and your settings for each.
- Your preferences, such as appearance, controls, and keyboard options.
- Keyboard shortcuts you make (a name, a symbol, the keys, and the app on your computer each is for), and the names and bundle IDs of the last 40 apps your Mac listed in the Apps rail, offered when you choose which app a shortcut is for. The app names stay on that device and aren't synced.
- In the Keychain: this device's identity key, used to prove to your computers that it's really this device. If you choose to add them, it also holds your Tailscale API token or OAuth client, the account name and password for each Mac you saved one for, and the PIN or password for each PC you saved one for (typed only at that PC's lock screen or when you choose Type Password, through your connection to it).
- The last 30 dictations you sent, so you can copy or send one again. They stay on that device, are never synced or backed up, and are deleted when you turn off **Save Dictation History** in Settings › Dictation.
- The Parakeet speech model, if you choose to download it for dictation on your device.
- A small picture of each computer's screen as you last saw it, shown in your list of computers. Each stays on that device: it's protected while the device is locked, never synced or backed up, and never shown in widgets. Turning off **Show Last Screen** in Settings › Privacy & Security deletes them all; removing a computer deletes its picture.
- Each computer's cover, if you choose one (its menu › Choose Cover…). Which cover you chose syncs with the computer through iCloud. A photo you choose as a cover stays on that device: it's made small and saved without the original's details (such as where it was taken), protected while the device is locked, never synced or backed up, and deleted when you choose another cover or remove the computer.
- Which computer to open when Casement starts, if you choose one, and the route and date of each computer's connections from that device, for its Info sheet, with when Casement Host last answered there and whether it said it was quitting, so Log In isn't offered for a Mac that's still logged in. They stay on that device and aren't synced.
- Fingerprints (one-way hashes, not the content) of the last clipboard a computer sent and of the last one sent to it, so the same clipboard arriving again isn't pasted over something you copied since. When you come back to a session on an iPhone or iPad, Casement checks only whether the clipboard changed and what kind of thing it holds (text, a link, a picture), which iOS allows without reading it, to offer sending it; what you copied is read only if you tap the offer. Turn **Offer to Send What I Copy** off in Settings › Connection › Clipboard. **Send Text and Links Automatically**, just below it and off unless you turn it on, reads text or a link you copied while you were away as you come back, and sends it to that computer. That includes what you copied on another of your devices, if Universal Clipboard brought it. It leaves out copies marked private, but not every password app marks its copies, and a password from one that doesn't goes like any other text.
- Files and photos you receive or select: received files go to the app's own folder (on iPhone and iPad, Files › On My iPhone/iPad › Casement › Received; on a Mac, your Downloads folder). **Send Photos…** uses Apple's system photo picker, so Casement receives only the items you choose and can't browse your photo library.
- When you use **Picture in Picture** (iPhone and iPad), the live stream stays on your device while you switch apps and stops immediately when App Lock engages. **Select Text** runs Apple's Live Text entirely on your device; nothing is sent anywhere.
- **On Apple Watch**, Casement caches only each saved computer's name, model label, platform, last-connected date, and whether a password or account name is saved on your iPhone. Addresses, passwords, and cryptographic keys never leave the iPhone.
- A short log of what Casement did (connecting, the route it took, the stream it got, errors and their codes), at most 512 KB, and any crash or hang reports Apple's MetricKit hands to the app (at most five). Names, addresses, file names, clipboard and dictation text, codes and keys are left out of the log as it's written. They stay in the app's own folder, protected while the device is locked, never synced or backed up, and are only used if you make a report (below). **Clear Logs** in Settings › Privacy & Security deletes them.

**In Casement Host:**

- The identity keys of devices you've paired, so they can reconnect without a new code. On a Mac, also when and how each one paired (a code, a pairing link or your Apple Account) and last connected and whether it came over Tailscale or a local or VPN connection (shown in Settings › Devices), a count of wrong pairing codes, which pauses or locks pairing after too many, and the keys of devices you removed, so they can't pair themselves again through your Apple Account.
- On a Mac with **Pair My Devices Automatically** on (Settings › Devices; Casement Host from GitHub only): a random pairing secret, with the Mac's public key and name, in your iCloud Keychain. It's end-to-end encrypted by Apple, syncs only to devices signed in to your Apple Account, and only Casement and Casement Host can read it; Casement on those devices uses it to pair without a code. Turning the setting off deletes it everywhere.
- Your host settings.
- If you use **Share a Window…** (Casement Host for Mac, off until you start a share), only Custom Server saves the last successful HTTPS origin in preferences. Quick Setup keeps the relay address and setup code out of Casement preferences. The separate Casement Relay helper generates a fresh publisher key for each run. Its code can remain in terminal scrollback or clipboard history. The Mac releases its in-memory publisher key after making the registration proof. Each guest's session keys last for that visit. The secret in the link lasts for the share. Copying a link marks the clipboard entry as private and clears it after two minutes or when sharing stops, if nothing else replaced it.
- Files you send to the computer, saved to Downloads or the folder you choose.
- A short log of what Casement Host did, at most 512 KB, and any crash reports MetricKit hands it, in `~/Library/Logs/Casement Host` on a Mac, readable only by you. **Clear Logs** in Casement Host's Settings › Help deletes them.
- If you turn on **Let agents use this Mac** (Casement Host for Mac, off by default): the agents you connect, their tokens and permissions (in the Keychain), a log of what each agent did (kept 30 days unless you choose otherwise; screenshots only if you turn that on), and agent reports until you send or delete them.
- If you install **Casement Microphone** (optional, Casement Host for Mac), the driver runs locally in `/Library/Audio/Plug-Ins/HAL/` so apps on that Mac can receive Live Mic audio from your paired device. Audio stays between Casement Host and the app using it and is never recorded or sent elsewhere.
- On a PC with **Control administrator prompts and apps** on: Casement Host Service's key (proving the service to Casement Host) and its logs, in `C:\ProgramData\Casement Host Service`, readable only by Windows and administrators. Turning the setting off deletes them.

Removing a computer in Casement deletes the secrets and the picture saved for it. Deleting the app deletes its data, though Apple's Keychain items can outlive the app on some devices.

## What goes over the network

Casement connects only to the places below, and only when you use the matching feature. Turn off **Install updates automatically** in Casement Host's settings, on a Mac or a PC, and it won't contact GitHub unless you ask it to.

| Where | When | What is sent |
| --- | --- | --- |
| Your own computers, over Tailscale | When you connect, open a Mac window, check availability, transfer files, or dictate | The session itself, including screen or window video, sound (or App Audio from the window's owning app when you turn it on), input, clipboard content, files, and dictation audio. While a session shows the Apps rail, the names and icons of the apps open on that Mac come back to your device and stay in memory for the session. Opening a Mac window sends the titles and app icons of eligible on-screen windows for the picker, kept in memory for that session. In a window session, clipboard items travel only on copy, cut, paste or Send Clipboard. When another of your devices opens a computer's screen, the device that had it is told that device's name and model, to say where the screen went |
| Your own computers, over your home network, a cable or your own VPN | Only if you turn on **Local and VPN Connections** in Casement Host, for a computer this device has paired with (over Tailscale or with a pairing link), found by **Local Network** in Casement or at a private address you add | The same session, encrypted end to end by Casement |
| Your Apple Watch (`WatchConnectivity`) | When you open Casement on Apple Watch | The saved computer list metadata (no addresses, passwords, or keys) and Wake, Unlock, Lock, or Sleep requests, relayed locally through your iPhone with no extra servers |
| Your local network (Bonjour) | While those settings are on: Casement Host announces itself, and Casement looks for it | Casement Host announces the Mac's name, Casement's port, and a short fingerprint of the Mac's public identity key to devices on the same network. Casement only listens |
| Your Mac's built-in Screen Sharing (port 5900) | When you use Type Password or Log In with Screen Sharing, and when you tap **Check Connection** in a Mac's Info, which only opens and closes a connection to see whether it answers | Your saved Mac account name and password, to type them at the Mac (Check Connection sends nothing) |
| [Tailscale Funnel](https://tailscale.com/kb/1223/funnel) | Only when you confirm public access in the separate Quick Setup helper | Tailscale routes traffic to the public viewer. Your relay’s Tailscale hostname becomes public and may remain in certificate transparency records. Tailscale can see network metadata such as IP addresses, traffic size and timing. |
| A self-hosted sharing server you choose (HTTPS and WSS) | Only if you use **Share a Window…** in Casement Host for Mac | An outbound WebSocket connection to your server with a publisher-key proof, a SHA-256 room digest, the share duration, whether H.264 video is supported (`X-Casement-Host-Caps: h264`), encrypted H.264 video (or JPEG fallback) window frames, and encrypted capability, click, and acknowledgement messages. The server supplies the browser viewer's HTML and JavaScript, so you must trust its operator. The supplied viewer keeps the link secret and session keys off the server. An operator who changes the viewer could read them. The server and any proxy in front of it see IP addresses, room IDs, share duration, connection timing, and the sizes and timing of encrypted frames and input. No desktop view, keyboard input, audio, files, or clipboard travel over a browser share |
| AI agents on your Mac | Only if you turn on **Let agents use this Mac** in Casement Host | Screenshots of your screen, the names and contents of on-screen controls, and clipboard text if you allow it, to the agent programs you connect, on the same Mac only (Casement Host listens on 127.0.0.1 and nowhere else). Those agents send what they see to their own AI providers (such as Anthropic, OpenAI, Google or Cursor) under those providers' terms; Casement itself sends nothing anywhere. An agent report leaves the Mac only through the GitHub issue, email or file you choose |
| `api.tailscale.com` | Only if you add a Tailscale key, to list your tailnet's devices | Your Tailscale key. Tailscale returns your device list, which stays on your device |
| Hugging Face | Only if you turn on the built-in Parakeet dictation model in Casement Host, or choose **Download** for Parakeet in Casement's own Settings › Dictation on an iPhone, iPad, or Mac | A download request for the model files (about 490 MB). Hugging Face sees your IP address, as with any download |
| GitHub | Casement Host for Mac and Windows, about once a day, while **Install updates automatically** is on (it is by default), or when you choose **Check for updates** | A download request for the latest release's update information and, when there's a newer version, the update itself. GitHub sees your computer's IP address and Casement Host's version, as with any download. Nothing about you or your devices is sent, and the developer can't see these requests |

Over Tailscale, Casement relies on Tailscale's encrypted WireGuard tunnel between your devices, and on the pairing step, where each device proves its identity with a signing key. Over your home network, a cable or your own VPN, Casement encrypts the whole session itself (X25519 key agreement bound to both devices' signing keys, then ChaCha20-Poly1305, with fresh keys every connection), and Casement Host takes only devices that already paired or that bring the one-time pairing link it shows. Casement Host never accepts inbound connections from public internet addresses. When you start **Share a Window…** on a Mac, Casement Host opens an outbound encrypted connection to the HTTPS sharing server you chose, and anyone on the internet with the bearer link can connect to that server in a browser until the share expires or stops. Tailscale's handling of your data is covered by [Tailscale's privacy policy](https://tailscale.com/privacy-policy).

## Permissions

Casement asks for a permission only for the feature that needs it:

- **Microphone and Speech Recognition**, for dictation and Live Mic. Dictation audio is transcribed on your device, or sent to your own computer if you choose to dictate there, and isn't kept. Live Mic starts when you turn it on in a desktop session or automatically while the desktop session is on your screen when an app uses Casement Microphone on a Mac or a recognized virtual microphone on a PC. The host reports whether the microphone is in use to your connected device. An automatic stream stops when the last app releases the microphone, or if you leave Casement, enter Picture in Picture, lock the app, start dictation, or disconnect. To start it only yourself, turn off **Auto-Start Live Mic** in Settings › Dictation. While it's on, Casement shows a Live Mic indicator with Mute and Stop, and the audio streams directly to your own computer—never recorded or stored by Casement.
- **Local Network**, to reach your computers, including a Mac's home-network address if you save one, and to find them on your home network if you turn that on. Casement Host for Mac asks for it too, when you turn on **Local and VPN Connections**.
- **Adding to Photos** (iPhone and iPad), only if you choose Save Image for a pinned Mac app's icon, to add that one picture. Casement can't see your photo library (**Send Photos…** uses Apple's system picker to hand over only what you select).
- **Camera** (iPhone and iPad), only while Add Computer › Scan Pairing QR Code is open, to read the pairing code on your computer's screen. Nothing is recorded or kept.
- **Face ID, Touch ID, or Optic ID**, if you turn on the app lock (or require confirmation on Apple Watch before unlocking). Apple handles the check; Casement never sees your biometric data.
- **Background audio mode** (iPhone and iPad), used only to keep a **Picture in Picture** window live when you leave Casement. It stops immediately when App Lock engages.
- **Screen Recording and Accessibility** (Casement Host on a Mac), to show your screen and move the pointer and type for you. Agents, if you turn them on, use the same two permissions.
- **Downloads folder and Notifications** (Casement Host on a Mac), to save files you send and tell you when they arrive.
- **Automation** (Casement Host on a Mac), only for Restart Safely, which asks macOS to restart.

## iCloud

If you turn on iCloud sync in Casement's settings, your saved passwords and Tailscale key sync between your devices through iCloud Keychain, which is end-to-end encrypted by Apple. When available, your list of computers and the keyboard shortcuts you made sync through your private iCloud storage. The developer can't see any of it.

## Reporting a problem

**Report a Problem** (Casement: Settings › Report a Problem, or Help › Report a Problem… on a Mac; Casement Host: Settings › Help, or More › Save a Report…) makes one text file for you to send: what you write about the problem, the app and system versions and the device's model, the settings that change how Casement behaves, your computers' recent connections (when, and whether over Tailscale or the local network, never their names or addresses), on a Mac running Casement Host its permissions, displays, video encoder, Tailscale state (not names or addresses) and paired devices (their models, not their names), the crash reports above, and the recent log. Before the file is made, names, addresses, tailnet names, emails, keys and codes are taken out once more. **Show Report** shows every line before you send it.

The report leaves your device only if you send it: through the share sheet (Mail, Messages, AirDrop, Files) or by saving it and attaching it somewhere yourself. **Open an Issue** opens GitHub's bug form in your browser with the version details filled in; GitHub issues are public, so attach the report there only if you're happy for anyone to read it, or email it instead. Nothing is sent automatically, and there is no Casement-operated server to receive it.

## Crash reports

Casement has no crash reporter that sends anything. It keeps the crash and hang reports Apple's MetricKit gives it on your device (above), for a report you choose to send. If you've chosen to share analytics with app developers in your device's settings, Apple may pass along anonymous crash reports and usage statistics under [Apple's privacy policy](https://www.apple.com/legal/privacy/). You can turn that off in Settings › Privacy & Security › Analytics & Improvements.

## Donations

Casement is free. If you choose to support it on [Ko-fi](https://ko-fi.com/dlev384895), that happens on Ko-fi's website, under Ko-fi's privacy policy, and isn't connected to the apps in any way.

## Children

Casement isn't directed at children and collects no information from anyone, including children under 13.

## Changes

If this policy changes, the new version will be posted here with a new effective date. The full history is in this repository's commit log.

## Contact

Questions about privacy? [Open an issue on GitHub](https://github.com/dlev02/Casement/issues). For anything sensitive, such as a security problem, use [private vulnerability reporting](https://github.com/dlev02/Casement/security/advisories/new) instead.
