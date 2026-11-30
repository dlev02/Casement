# Agents

Part of the project guide; [`CLAUDE.md`](../../CLAUDE.md) has the naming, layout and repo rules this
assumes. The decision is [ADR 0007](../adr/0007-agents-use-the-mac-through-a-local-mcp-endpoint.md);
the research and full design (protocol probes, client registration, v2) are in the December
update's `research/agents-design.md` (outside the repo).

AI agents on the Mac (Claude Code, Codex, Cursor, Antigravity, anything that speaks MCP) see the
screen and use it through Casement Host while the person watches from a device, pauses them, and
answers their approvals. Version 1: the shared display only (no display of the agent's own, no
switching between agents' screens); Casement Host for Mac only (the Windows host knows the wire
types and golden vectors, nothing else).

## Shape

All code is in `VantageHost/Agents/`. The pure part is also the `VantageHostAgents` SwiftPM target
(root `Package.swift`, sources listed one by one) and its tests run headless:

| File | What |
| --- | --- |
| `HTTPMessage.swift` | Incremental HTTP/1.1 parser (Content-Length and chunked; 16 KB headers, 1 MB body), response writer (never CORS headers). |
| `MCPTypes.swift` | `JSONValue`, JSON-RPC codes (`-32020` header mismatch, `-32022` unsupported version), `ToolResult`, `MCPClientInfo`. |
| `MCPEndpoint.swift` | The gate and both eras (below); `AgentBackend` joins it to the hub and runner. |
| `AgentTools.swift` | The 17 tool schemas (`additionalProperties: false`, read-only/destructive hints), argument parsing into `AgentCommand`, the 512-character server instructions. |
| `AgentPolicy.swift` | Pure `decide(kind, agent, mac, grants) → allow / ask / refuse`: the fixed Never list, lock and secure input, permissions, app rules, Ask Before Every Action, single-use Allow Once grants. |
| `AgentKeys.swift` | Chord parsing (`cmd+shift+t`, `return`, `f5`) to Mac key codes; app, system and forbidden chords. |
| `AgentHub.swift` | One actor: the `AgentBook`, each agent's run state, Pause, the person's input, approvals (and their 120 s expiry), the one control lease, rate limits, `agentState` to devices, snapshots for the Mac's interface. Conforms to `HostAgents` (in `AgentService.swift`). |
| `AgentRunner.swift` | Runs a call: parse, gate, policy, approval, wait for the person, lease, act, log. Keeps each agent's latest screenshot (coordinate mapping) and `read_ui` (element ids). |
| `AgentRecord.swift` | `AgentRecord` (name, kind, token, pinned signer, permissions, app rules, colour 0–7), `AgentBook` (on/off, agents, log choices), `AgentToken` (mint, SHA-256, constant-time compare), `FileAgentBookStore`. |
| `AgentLog.swift`, `AgentReports.swift` | The JSONL audit log and agent reports on disk. |
| `AgentDesktop.swift` | The platform seam: `AgentDesktop` (displays, stills, apps, `app(at:)`, the AX tree, element actions, open, activate, clipboard, Mac state, person watching, lease overlay) and `AgentInput`. |
| `SyntheticAgentDesktop.swift` | The pretend desktop (below). |
| App only: `AgentHTTPServer.swift` (NWListener), `AgentPeerLookup.swift` (libproc + Security), `MacAgentDesktop.swift`, `AgentService.swift` (composition, Keychain store, `--agents-demo`), `AgentApprovalPanel.swift` (the Mac's panel, pointer overlay, palette), `AgentsSettingsTab.swift`, `HostAgentsSection.swift` | |

`HostEnvironment.agents: (any HostAgents)?` is the seam to sessions: `HostSession` advertises
`HostCapabilities.agents` while it's on, calls `humanInput()` beside every `pacer?.noteInput()`
(pointer, scroll, key, stylus, typed text), subscribes a device that said `ClientFeatures.agents`
to `agentState` (kind 79) and passes its `agentControl` (kind 69) to the hub. A session that
connected before Agents was turned on doesn't see it until it reconnects.

## The endpoint

`127.0.0.1:47810/mcp` (`AgentService.defaultPort`; outside 47820–47829, which the host listener
and the PC firewall rule use; DEBUG `--agents-port`). A separate `NWListener` bound to IPv4
loopback with `acceptLocalOnly`, each peer checked again; 32 connections, 10 s per request,
120 s idle. Every request, in order: `Host` must be `127.0.0.1:<port>` or `localhost:<port>`
(else 421); `Origin` absent or this address (else 403); path `/mcp` (else 404, so the OAuth
well-known paths 404); GET and OPTIONS 405; `Content-Type: application/json` (else 415); a bearer
token (else 401 with `WWW-Authenticate: Bearer realm="Casement"` and no `resource_metadata`, so
clients report the bad token instead of starting OAuth); then the program: `AgentPeerLookup`
finds the pid owning the TCP socket (libproc, once per connection, 5–20 ms) and its signature
(team and identifier, `SecCodeCheckValidity`). The first signed program to use a token is pinned
to it; another signer gets 403 and raises a Mac approval ("‹agent›'s token was used by ‹program›")
whose Allow repins; unsigned or ad hoc signed programs get 403. Seen on this Mac: Claude Code
`com.anthropic.claude-code` (Anthropic), Codex's native `codex` (OpenAI; the TCP peer is the signed
binary, not the Node wrapper), curl `com.apple.curl` (platform). Five wrong tokens in a minute from
one program block it for a minute (429); twenty overall lock the endpoint for a minute
(`AgentHub.setLockout`). Agents off: 503.

Eras: a body whose `params._meta` has `io.modelcontextprotocol/protocolVersion` is 2026-07-28,
stateless: the version must be `2026-07-28` (else 400 `-32022` with `data.supported`), the
`MCP-Protocol-Version`, `Mcp-Method` and `Mcp-Name` headers, when present, must match the body
(else 400 `-32020`), results carry `resultType: "complete"`, `server/discover` and `tools/list` add
`ttlMs`/`cacheScope`, an unknown method is 404 `-32601`. Otherwise `initialize` (2025-11-25,
2025-06-18, 2025-03-26 echoed; anything else answered 2025-11-25) mints an `Mcp-Session-Id` (128
bits) tied to that token, 30 min idle; later requests need it (missing 400, unknown or another
token's 404); notifications 202; DELETE ends it (204). JSON only, no SSE; batches 400. A closed
connection cancels the call in flight.

## Tools and rules

`status`, `screenshot`, `zoom`, `read_ui`, `list_apps` look (allowed while the person is busy;
refused while locked, asleep or in the screen saver); `click`, `drag`, `scroll`, `move_pointer`,
`type_text`, `press_keys`, `open`, `focus`, `clipboard write` act; `wait`, `wait_for_approval`,
`report_problem` neither. Screenshots: `s = min(1, 1568/longEdge, √(1.15 MP/area))` in points
(`large`: 2576 and 3.75 MP), JPEG 0.8 (PNG on request), Casement Host's own windows left out;
coordinates are pixels of the agent's latest screenshot, which goes stale when the person acts or
the displays change ("Take a new screenshot first"). `read_ui` ids (`e1`…) last until the next
`read_ui`; frames are in screenshot pixels; secure fields show `(hidden)` with no value or actions;
`AXManualAccessibility` is set on an app's first read (Electron web content).

Acting, in order: the policy (`AgentPolicy`); an approval if it asks (the call waits up to 40 s,
then answers `{"status":"waiting_for_approval","approval":"a3"}`; the same ask from the same agent
reuses the pending approval); explicit Pause → `{"status":"paused"}`; the person (any input from a
device or the Mac's own keyboard and mouse, in the last 2 s; 3 s before borrowing the pointer;
waits up to 40 s, then `paused`); the control lease (one acting call at a time, FIFO, 30 s). Element
actions (`AXPress`, set `AXValue`, focus, scroll to visible) never move the pointer; `type_text`
with an element sets its value (appends unless `replace`). Pointer actions borrow it: note where
it is, act through the session input path (`HostEnvironment.makeInputSink`, so the virtual HID
mouse where the build has it), stop at once if the person moves, then move it back (except
`move_pointer`); the Mac shows a border and a capsule in the agent's colour meanwhile
(`AgentLeaseOverlay`, click-through, not captured for agents). Keys (`type_text` without element,
`press_keys`) go to the front app through the same input path: the named `app` must be in front
(`focus` first), typing stops the moment the person acts. While agents' own input goes out, the
Mac's listen-only tap ignores what it hears (`AgentHub.agentInput`), because virtual HID events
can't carry the injected-event marker; the tap also skips the marker and Casement's HID senders.

The fixed Never list (`AgentPolicy.neverBundleIDs`/`neverNames`, not overridable, can't be added
to app rules): Casement and Casement Host (old and new ids), SecurityAgent, UserNotificationCenter,
LocalAuthentication, loginwindow, the screen saver, Screen Sharing, Keychain Access, Passwords,
1Password, Bitwarden, Dashlane, KeePassXC, Enpass, NordPass, Proton Pass; System Settings' Privacy &
Security, Login Items, Users & Groups, Passwords and Touch ID & Password panes (other panes are capped
at Ask). Also refused: secure elements however reached, keys while Secure Event Input is on,
anything while a security prompt or Casement Host's own window is up (`blockingPrompt`), forbidden
chords (lock, log out, force quit, ⌃⌥⌘L, ⌃⌥⌘.). Defaults for a new agent: Open apps, pages and
documents Ask; clipboard off; Borrow the pointer on; System shortcuts off; Ask before every action
off; Other apps Ask. Always Allow adds an Allow rule; Allow Once is a single-use grant for a retry.
Rates per agent: acting 10 burst / 4 s⁻¹, screenshots 4 s⁻¹, 300 calls a minute; ≤ 2000 typed
characters a call. Clipboard reads refuse `org.nspasteboard.ConcealedType`/`TransientType`.

## Stored data

Real host: the `AgentBook` (on/off, agents with tokens and signers, permissions, log choices) is one
Keychain item, service `com.benjaminlevinson.vantage.host`, account `agents`, when unlocked, this
device only; a read that fails keeps Agents off and writes nothing. Nothing exists until Agents is
turned on and an agent connected. Log: `~/Library/Application Support/Vantage Host/Agents/Log/
YYYY-MM-DD.jsonl` (folder 0700, files 0600): every call's time, agent, client, signer, tool,
arguments (typed text cut to 500 characters, clipboard text as its length), outcome, detail,
duration, whether the person was active; screenshots only with Keep Screenshots in the Log; kept
7/30/90 days, at most 200 MB, buffered and flushed once a second; `os.Logger` (`agents`) gets one
line per call with ids only. Reports: `Agents/Reports/<id>.json` (+ `.jpg`), 10 a day per agent,
home paths written `~`, sent only by the person (GitHub issue URL cut to 6 KB, a `mailto:` draft,
Save to File, Copy). Synthetic host: everything under `Vantage Host/Synthetic/Agents-<port>/`
(`agents.json` 0600), never the Keychain.

## Interface

Host: Settings → Agents (`--open-settings agents`): Let agents use this Mac (footer says what it
means), Address with Copy; Agents (row per agent with its state; Connect an Agent… opens
`ConnectAgentSheet` with a per-tool setup command, Open in Cursor / Open Config File, and Connected
live; the agent exists from that moment and Cancel removes it if it never called); Reports; Log
(Keep Log For, Keep Screenshots, Agents Can Send Reports, Show in Finder, Clear…). The agent sheet:
name, provenance ("claude-code 2.1.330 · signed by Anthropic"), permissions, app rules (+ from
running apps; Never-list apps can't be added), Recent (last 10), Show Token… (Touch ID or the
password), New Token…, Remove Agent…. Menu (`HostAgentsSection`, only while on): approvals with
Deny/Allow, then the Agents row ("Waiting on 127.0.0.1:47810", "Claude Code is working", "Paused")
with Pause/Resume and unread reports. Approvals also float in `AgentApprovalPanel` (non-activating,
status-bar level, top right): Deny, Always Allow, Allow Once, a countdown.

Device: `Vantage/Model/AgentActivity.swift` (fed by `ClientSession.onAgents`, sends through
`ScreenSessionModel`), `Vantage/UI/AgentBanner.swift`: the banner leads with the most pressing
agent (waiting, working, paused for you, paused), "+N" opens a short list, Pause/Resume; one
`AgentApprovalCard` per approval (Deny, Allow, Always when the host allows remembering, the time
left as minutes and seconds like the Mac's panel, `Countdown`; the host's detail only when it adds
to the title, so "Let Claude use Notes?" no longer comes with "Claude wants to use Notes."; Always
asks for Face ID first with App Lock on; announces itself; haptic `agentNeedsYou`); an agent waiting
for your answer reads "Waiting for you" in orange with a raised hand, plainly apart from an agent's own
"Waiting" (`AgentStateLine`); on an upright iPhone the picture moves below the banner and cards while
they're up (Picture on a phone held upright in client.md); `AgentPointers` rings in the agent's colour over the picture for agents working on
the display being shown. The banner sits in the session's top banner stack (on the deck, a connected display's or Trackpad & Keyboard's, under the deck's strip instead, so the trackpad and keys make room and the strip stays reachable; it covered the strip before 2026-11-29), slides in, stays 10 s
after every agent is idle, fades with Reduce Motion, and shows in View Only.

## Debug flags and testing

`--agents` (on for this run; a synthetic host keeps it in its own file), `--agents-port N`,
`--agent-token cas_…` (synthetic, repeatable: agents with fixed tokens), `--agents-desktop-log
/path.jsonl` (the pretend desktop's presses, values, clicks, keys and typing), `--agents-demo` (a
pretend Claude Code reads, types, presses OK, asks to open Terminal and files a report, repeating;
its synthetic picture is the pretend desktop). The pretend desktop (`SyntheticAgentDesktop`, 1440×900
pt): Casement Test (Status, Name, a secure Password field that turns on pretend Secure Input when
focused, Remember me, a list, Cancel, OK), Notes, System Settings on Privacy & Security, 1Password;
Terminal, Safari, TextEdit and Mail open on request. Tests: `HostAgentsTests` (`MCPEndpointTests`:
the gate, both eras with Codex's captured requests, signer pinning, lockout, passwords, pause and
stale screenshots, approvals; `AgentPolicyTests`), golden vectors `authResultAgents`,
`agentControlApprove`, `agentControlPauseAll`, `agentStateWorking`.

End to end (2026-11-29, this Mac): a synthetic host `--synthetic-capture --port 47871 --agents
--agents-demo --agents-port 47873 --agent-token …`, curl for the gate table, `claude mcp add` into
a throwaway `CLAUDE_CONFIG_DIR` (✔ Connected; that config has no sign-in, so a model run needs
Drew's own sign-in with `--strict-mcp-config --mcp-config …`), `codex exec` with a throwaway
`CODEX_HOME` (initialize, pinned to OpenAI's `codex`; stopped at its own sign-in), and the iPhone
simulator approving, denying and pausing from the banner. Real MCP clients run with their config
directories in a scratch folder, never Drew's.

Needs a real Mac and Drew's eyes: `MacAgentDesktop` as a whole (SCK stills, AX trees of real apps,
Electron's `AXManualAccessibility`, element actions, the person-input tap, the pointer overlay,
opening apps, `blockingPrompt` detection), keys and clicks through the virtual HID path, the Never
list against real System Settings and password managers, a model run by Claude Code end to end,
Cursor (≥ 2026.11 sending `headers`) and Antigravity, Show Token's Touch ID, the approval panel's
placement on a real menu bar. Not built (v1 scope or deferred): a display of the agent's own,
switching between agents' screens, the menu bar icon's agent dot, a Mac pause chord.
