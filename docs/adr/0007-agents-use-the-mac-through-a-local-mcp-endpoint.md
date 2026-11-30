# Agents use the Mac through a local MCP endpoint in Casement Host

AI coding agents running on my Mac (Claude Code, Codex, Cursor, Antigravity) can see the screen and
use it through Casement Host while I watch, pause and approve from a device. They connect to an MCP
server inside Casement Host on `http://127.0.0.1:47810/mcp` (Streamable HTTP, both the 2026-07-28
revision and the earlier `initialize` revisions), written by hand rather than with the Swift SDK,
which had no release for 2026-07-28 and would add SwiftNIO. The port sits outside 47820–47829, the
range Casement Host's own listener and the PC's firewall rule use.

- **Off by default**, and only on this Mac: the listener takes loopback connections only and checks
  `Host` and `Origin`, so neither a web page nor another device can reach it.
- **A token per agent**, kept in the Keychain with the agent list, and pinned to the code signature
  of the program that first used it, because the agents' own config files keep the token in plain
  text where any program running as me can read it. Unsigned and ad hoc signed programs are refused.
- **Elements before pixels**: agents act through the accessibility tree (press, set a value), which
  never takes my pointer; pixel clicks, drags, scrolls and hovers borrow the pointer only while I'm
  not using the Mac and put it back. Keys go to the app in front through the same input path my
  devices use. Anything I do, at the Mac or from a device, pauses every agent.
- **I approve, never the agent's own client**: per-app rules (Ask, Allow, Never) and approvals on the
  Mac and on my devices; security prompts, password managers, secure fields, System Settings'
  privacy panes, Casement itself and a locked Mac are never available to an agent.
- **Everything is logged locally** for 30 days; agent reports stay on the Mac until I send them.
  Casement still has no servers.

Accepted cost: Casement Host's Screen Recording and Accessibility grants become usable by whatever
holds an agent token and passes the signer check, including a program that starts a real agent with
a prompt of its own. That's why it's opt-in, logged, interruptible, and says on the switch that
agents can see the screen and use the Mac. A display of the agent's own (private `CGVirtualDisplay`)
is deferred; macOS has one pointer, so it can't give an agent pixel clicks without borrowing mine.
