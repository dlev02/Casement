# Share one Mac window in a browser

**Open a Window…** in Casement connects your own devices directly. That feature works without this server. **Share a Window…** in Casement Host for Mac creates a temporary browser link for someone who can reach a server you run. The guest can be anywhere on the internet. There is no public Casement service to sign up for.

A link opens one window in one browser at a time. Anyone with a copy can join while the link is active and the slot is free. Guests can use current Safari (including iPad), Microsoft Edge, Google Chrome or Firefox. All four include JavaScript, [Web Crypto](https://developer.mozilla.org/en-US/docs/Web/API/SubtleCrypto) and [WebSockets](https://developer.mozilla.org/en-US/docs/Web/API/WebSocket). Open the complete HTTPS link in the browser itself. Check content blockers or network rules if secure WebSockets are blocked. Guests need no app, account or Tailscale. They can see new content that appears in that window, including other tabs you select. They can also save what they see.

## Quick Setup with Tailscale

Use your existing Mac or Windows PC. One Mac can run both Casement Host and Casement Relay. A PC can run the relay for a Mac share. It still shares its own desktop only through the paired app.

1. On the computer running the relay, sign in to Tailscale and open **Casement Relay**. The standalone build includes its own runtime. Keep the computer awake.
2. Check the public name shown in the terminal. Press Return to cancel or type **SHARE** and press Return to start [Tailscale Funnel](https://tailscale.com/kb/1223/funnel). Follow Tailscale’s approval link if prompted. A tailnet administrator may need to enable MagicDNS, HTTPS certificates and Funnel. Windows may require administrator access.
3. Copy the entire line beginning with `casement-relay`. This **private setup code** lets someone create links on your relay. Transfer it privately to your Mac. Avoid shared clipboards and terminal logs.
4. On the Mac, open **Casement Host → Share a Window…**. Select a window and click **Next**. In **Link Settings**, choose **Quick Setup** and a duration. Paste the code and check the displayed server name against the terminal. Use **Create Link → Copy Link**. Send your guest only the resulting link.
5. Keep the terminal open. **Stop Sharing** ends one link. **Control+C** in the terminal stops the relay and invalidates every link and setup code from this run. Clear any sensitive terminal or clipboard history.

**Already using Casement Host 1.18?** If you see two fields instead of Quick Setup, paste the HTTPS address from the middle of the code into **Sharing server** and the last 43 characters into **Publisher key**. Leave out the word `casement-relay`. That version remembers the server address.

Guests start in **View Only**. Compare the six digits with your guest before allowing clicks. See the [guest controls below](#share-a-window-with-a-custom-server) for the limits.

Funnel makes the viewer public. The machine’s Tailscale name can remain visible in public certificate records after shutdown. Use a computer whose name you’re comfortable disclosing. Tailscale’s network approvals may persist. Funnel has bandwidth limits and DNS can take time to update. If the connection fails, check that the terminal is still open, then retry. The helper uses an unused port (8443 or 10000), leaves port 443 alone and never resets your Serve configuration.

### Getting the helper

The helper is a separate preview. If you have the source, use the .NET 10 SDK to run `dotnet run --project GuestRelay -- --check` for a local readiness check or `dotnet run --project GuestRelay -- --quick` to start the interactive setup. The check only verifies Tailscale status and port availability.

To build standalone previews on a Mac, run `scripts/build-guest-relay.sh osx-arm64` or `scripts/build-guest-relay.sh win-x64` from the repository root. The ZIP files in `build/relay/` are local builds without distribution signing or notarization. The helper looks for Tailscale in Applications on macOS or Program Files on Windows.

## Share a window with a custom server

1. Get the HTTPS address and **Publisher key** from the person running the relay. Use an operator you trust. Their server delivers the code your guest runs.
2. Open **Share a Window…** from the Casement Host menu on your Mac. Choose a window, click **Next**, select **Custom Server**, enter the address and publisher key, then pick **1 hour**, **1 day** or **1 week**. You can search by app or window name.
3. Select **Create Link**, then **Copy Link**. Send the complete link privately, including the part after `#`. Only the person creating links needs the server key. Casement Host remembers the server address after a successful connection. It releases its in-memory copy of the publisher key after making the registration proof.
4. Your guest starts in **View Only**. To give them clicks, compare the six-digit codes over a separate trusted conversation, choose **Allow Clicks…** and confirm. Keep the chosen window in front on the Mac. A guest can press supported buttons, checkboxes, radio buttons and links, including ones with consequences such as deleting a file. Keep View Only on if those actions would be unsafe.
5. Use **Stop Allowing Clicks** to return to viewing. Permission expires when that guest leaves. **Stop Sharing** or close the sharing panel to end the link for everyone. Minimizing the sharing panel keeps the link active. Closing, hiding or minimizing the window being shared, locking the Mac or losing the publishing connection ends it. If Stage Manager puts the window aside, use **Bring Forward** on the Mac.

Only the selected window's picture and the optional clicks cross this channel. The browser has no route to desktop control, keystrokes, audio, file transfer, clipboard, pairing or the list of other windows. A website displayed inside the shared window can still offer powerful actions. For your own computers and normal keyboard use, choose [Open a Window…](../README.md#individual-mac-windows).

## Run a custom relay

The relay and browser viewer are a separate .NET 10 project. Each Mac and browser makes an outbound WebSocket connection to it. Leave port 47820, Screen Sharing and all Casement discovery and pairing services private. **Never forward them to the internet.**

Use a dedicated origin such as `https://share.example.com` with a valid TLS certificate, no other web apps, third-party scripts, browser analytics or service workers. Choose a server with enough bandwidth for two copies of each forwarded picture. The runtime keeps rooms in memory. Run a single instance and expect every link to end when it restarts. A health probe can `GET /` without creating a room. Keep the TLS proxy on the same host and in the same network namespace as the relay.

### Build and configure

From the repository root, with the .NET 10 SDK installed, build the program and the embedded viewer together.

```sh
dotnet publish GuestRelay/GuestRelay.csproj -c Release -o ./build/guest
```

Use a dedicated unprivileged service account and keep its key outside the site, source checkout and publish directory. The key is 32 cryptographically random bytes encoded as 43 unpadded base64url characters. To create a new key once under that account on a Unix host with OpenSSL, use a private directory and a fresh filename.

```sh
umask 077
mkdir -p "$HOME/.config/casement"
( set -C; openssl rand -base64 32 | tr '/+' '_-' | tr -d '=\n' > "$HOME/.config/casement/publish.key" )
```

Keep the key available only to the service account and trusted publishers. Transfer it through your password manager or another private channel. Anyone with this key can create rooms on your relay. To revoke the key, replace the file with a fresh key and restart the process. This also ends existing links.

```sh
export CASEMENT_PUBLIC_ORIGIN=https://share.example.com
export CASEMENT_PUBLISH_KEY_FILE="$HOME/.config/casement/publish.key"
export CASEMENT_PORT=8097
dotnet ./build/guest/GuestRelay.dll
```

Use the exact canonical HTTPS origin, with a nondefault port if needed, and no path, trailing slash, credentials, query or fragment. The process listens on IPv4 loopback only. `CASEMENT_PORT` defaults to 8097. Serve traffic through an HTTPS reverse proxy that supports WebSocket upgrades for `/publish` and `/watch` and preserves the public `Host` header. **Overwrite** `X-Real-IP` from the incoming peer and `X-Forwarded-Proto` from the HTTPS connection. Keep forwarded IP data out of logs. Configure network-level limits and a bandwidth budget before public use.

This [Caddy reverse proxy](https://caddyserver.com/docs/caddyfile/directives/reverse_proxy) example assumes Caddy accepts HTTPS directly from the public internet. Replace the sample name with your own. The [remote host placeholder](https://caddyserver.com/docs/caddyfile/concepts#placeholders) uses the direct network peer.

```caddyfile
share.example.com {
    reverse_proxy 127.0.0.1:8097 {
        header_up X-Real-IP {remote_host}
        header_up X-Forwarded-Proto https
    }
}
```

Avoid response rewriting, caching, request tracing, WebSocket recording and extra intermediaries. Treat the proxy, server, viewer assets and deployment account as trusted. The service embeds the viewer at build time and serves only four static files. Its connection limit is 16 simultaneous publishers, one viewer per room, a 32-message outbound queue per socket, and per-socket rate limits of 240 messages/s and 20 MiB/s (plus per-address admission limits). A busy server or a proxy that closes long-lived WebSockets can interrupt a share.

### Try it on one Mac

```sh
export CASEMENT_PUBLISH_KEY_FILE="$HOME/.config/casement/publish.key"
export CASEMENT_PORT=48069
dotnet ./build/guest/GuestRelay.dll --loopback
```

This test mode accepts only `http://127.0.0.1:48069` with that port setting. Only a Debug Mac host using synthetic capture accepts an HTTP address. Use HTTPS for a real Mac window or a browser on another device. Opening the root in a browser without a link should show that a complete link is needed. For a release check, run through the five sharing steps with a harmless window, try a second browser, revoke clicks, stop the link and verify that reopening it fails. Check on the intended networks and browsers before inviting anyone.

## What the server can see

The server sees addresses, a random-looking room identifier, lifetime, message sizes and timing, and whether a publisher advertises H.264 support (`X-Casement-Host-Caps: h264`). It authenticates publishers using a fresh challenge and an HMAC. Each guest proves knowledge of the separate secret in the link's URL fragment. The Mac and browser derive fresh keys for each join using P-256, HKDF-SHA256 and that secret. When both the Mac host and the browser support WebCodecs H.264 (negotiated via the relay's `caps h264` notice and an encrypted capability message), the stream uses H.264 video with automatic fallback to JPEG; older hosts and browsers without WebCodecs stay on JPEG. Video frames, clicks, capability messages and acknowledgments use AES-256-GCM with independent direction keys. The relay forwards encrypted bytes and has no screen-capture credentials or Mac device keys.

The browser removes the fragment from its address bar when the viewer opens. A link can still be exposed through sharing apps, browser extensions, clipboard history, screenshots or a modified viewer. Encryption cannot protect against an operator who serves a malicious viewer. The six digits are for confirming the current guest before granting clicks. They do not make it safe to share the link publicly.

See the [network decision](../docs/adr/0008-individual-windows-and-browser-links.md), [privacy policy](../PRIVACY.md) and [security policy](../SECURITY.md).
