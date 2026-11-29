import Foundation
import Testing
@testable import VantageHostAgents

/// The agent endpoint's security gate and wire format, end to end through the real hub, runner
/// and pretend desktop (no socket): a regression here is invisible until it's exploited or a
/// client stops connecting. The legacy requests are the ones Codex 0.171 sent to a probe server
/// (token replaced); the modern ones follow what Claude Code 2.1.330 sent.
@Suite struct MCPEndpointTests {
    static let port: UInt16 = 47999
    static let token = "cas_test-token-for-the-endpoint-tests-000000000"
    static let claude = AgentPeer(pid: 4242, signer: AgentSigner(teamID: "Q6L2SF6YDW", identifier: "com.anthropic.claude-code", isPlatform: false),
                                  programName: "claude")

    struct Rig {
        let hub: AgentHub
        let endpoint: MCPEndpoint
        let desktop: SyntheticAgentDesktop
        let agentID: UUID

        func send(_ method: String = "POST", path: String = "/mcp", body: String? = nil, headers: [String: String?] = [:],
                  peer: AgentPeer = MCPEndpointTests.claude) async -> (HTTPResponse, JSONValue?) {
            var all: [String: String?] = ["Host": "127.0.0.1:\(MCPEndpointTests.port)", "Content-Type": "application/json",
                                          "Authorization": "Bearer \(MCPEndpointTests.token)"]
            for (key, value) in headers { all[key] = value }
            let request = HTTPRequest(method: method, target: path, headers: all.compactMap { key, value in value.map { (key, $0) } },
                                      body: Data((body ?? "").utf8))
            let response = await endpoint.handle(request) { peer }
            return (response, try? JSONValue.parse(response.body))
        }

        /// A 2026-07-28 request, its headers mirroring the body.
        func modern(_ method: String, params: JSONValue = [:], id: Int = 1, headers: [String: String?] = [:]) async -> (HTTPResponse, JSONValue?) {
            var params = params.objectValue ?? [:]
            params["_meta"] = ["io.modelcontextprotocol/protocolVersion": "2026-07-28",
                               "io.modelcontextprotocol/clientInfo": ["name": "claude-code", "version": "2.1.330"],
                               "io.modelcontextprotocol/clientCapabilities": [:]]
            let body: JSONValue = ["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": .object(params)]
            var mirrored: [String: String?] = ["MCP-Protocol-Version": "2026-07-28", "Mcp-Method": method]
            if let name = params["name"]?.stringValue { mirrored["Mcp-Name"] = name }
            for (key, value) in headers { mirrored[key] = value }
            return await send(body: body.compactText, headers: mirrored)
        }

        func callTool(_ name: String, _ arguments: JSONValue = [:]) async -> JSONValue? {
            await modern("tools/call", params: ["name": .string(name), "arguments": arguments]).1?["result"]
        }
    }

    /// `allowApps`: the agent may use apps it has no rule for (new agents ask first).
    static func rig(timing: AgentHub.Timing = AgentHub.Timing(), allowApps: Bool = true) async -> Rig {
        let folder = FileManager.default.temporaryDirectory.appending(path: "agents-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        let hub = AgentHub(store: FileAgentBookStore(file: folder.appending(path: "agents.json")), timing: timing)
        await hub.setEnabled(true)
        let record = await hub.addAgent(kind: .claudeCode, name: "Claude Code", token: token)!
        if allowApps { await hub.updateAgent(record.id) { $0.otherApps = .allow } }
        let desktop = SyntheticAgentDesktop()
        let runner = AgentRunner(hub: hub, desktop: desktop, log: AgentLog(folder: folder.appending(path: "Log"), keepDays: 30),
                                 reports: AgentReports(folder: folder.appending(path: "Reports")), hostVersion: "test")
        let endpoint = MCPEndpoint(port: port, serverVersion: "test", backend: AgentBackend(hub: hub, runner: runner))
        return Rig(hub: hub, endpoint: endpoint, desktop: desktop, agentID: record.id)
    }

    static let discover = #"{"jsonrpc":"2.0","id":0,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}}}"#

    // MARK: The gate

    @Test func noTokenOrAWrongOneIsUnauthorizedWithoutAnOAuthDance() async throws {
        let rig = await Self.rig()
        for authorization in [nil, "Bearer cas_wrong", "Basic abc"] as [String?] {
            let (response, body) = await rig.send(body: Self.discover, headers: ["Authorization": authorization])
            #expect(response.status == 401)
            #expect(response.header("WWW-Authenticate") == "Bearer realm=\"Casement\"")
            #expect(response.header("WWW-Authenticate")?.contains("resource_metadata") == false)
            #expect(body?["error"]?["code"]?.intValue == JSONRPCError.unauthorized)
        }
        let (wellKnown, _) = await rig.send("GET", path: "/.well-known/oauth-protected-resource")
        #expect(wellKnown.status == 404)
        let (authServer, _) = await rig.send("GET", path: "/.well-known/oauth-authorization-server")
        #expect(authServer.status == 404)
    }

    @Test func requestsFromWebPagesAndOtherNamesAreRefused() async throws {
        let rig = await Self.rig()
        let (rebound, _) = await rig.send(body: Self.discover, headers: ["Host": "evil.example:\(Self.port)"])
        #expect(rebound.status == 421)
        let (noHost, _) = await rig.send(body: Self.discover, headers: ["Host": nil])
        #expect(noHost.status == 421)
        for origin in ["https://evil.example", "null", "http://127.0.0.1:8080", "http://localhost.evil.example:\(Self.port)"] {
            let (response, _) = await rig.send(body: Self.discover, headers: ["Origin": origin])
            #expect(response.status == 403, "Origin \(origin)")
        }
        let (ownOrigin, _) = await rig.send(body: Self.discover, headers: ["Origin": "http://127.0.0.1:\(Self.port)"])
        #expect(ownOrigin.status == 200)
        // A form a page could post without a preflight.
        let (form, _) = await rig.send(body: Self.discover, headers: ["Content-Type": "text/plain"])
        #expect(form.status == 415)
        // A preflight gets nothing a browser would accept.
        let (preflight, _) = await rig.send("OPTIONS", headers: ["Origin": "https://evil.example", "Access-Control-Request-Method": "POST"])
        #expect(preflight.status == 403)
        let (options, _) = await rig.send("OPTIONS")
        #expect(options.status == 405)
        #expect(options.headers.allSatisfy { !$0.name.lowercased().hasPrefix("access-control") })
        let (get, _) = await rig.send("GET")
        #expect(get.status == 405)
    }

    @Test func aTokenIsTiedToTheFirstProgramThatUsesIt() async throws {
        let rig = await Self.rig()
        let (first, _) = await rig.send(body: Self.discover)
        #expect(first.status == 200)
        #expect(await rig.hub.agent(rig.agentID)?.signer?.identifier == "com.anthropic.claude-code")
        let thief = AgentPeer(pid: 777, signer: AgentSigner(teamID: "ABCDE12345", identifier: "com.example.stealer", isPlatform: false), programName: "stealer")
        let (stolen, body) = await rig.send(body: Self.discover, peer: thief)
        #expect(stolen.status == 403)
        #expect(body?["error"]?["code"]?.intValue == JSONRPCError.forbidden)
        // The Mac's owner is asked; nothing changes until they answer.
        let approvals = await rig.hub.pendingApprovals()
        #expect(approvals.count == 1)
        #expect(approvals.first?.title.contains("stealer") == true)
        let unsigned = AgentPeer(pid: 778, signer: nil, programName: "a.out")
        let (refused, _) = await rig.send(body: Self.discover, peer: unsigned)
        #expect(refused.status == 403)
        // Allow ties the token to the new program instead.
        await rig.hub.answer(approvals[0].id, .allowOnce, from: "test")
        let (allowed, _) = await rig.send(body: Self.discover, peer: thief)
        #expect(allowed.status == 200)
        let (original, _) = await rig.send(body: Self.discover)
        #expect(original.status == 403)
    }

    @Test func agentsOffAnswersUnavailable() async throws {
        let rig = await Self.rig()
        await rig.hub.setEnabled(false)
        let (response, _) = await rig.send(body: Self.discover)
        #expect(response.status == 503)
    }

    @Test func manyWrongTokensFromOneProgramAreRefusedForAMinute() async throws {
        let rig = await Self.rig()
        for _ in 0..<5 {
            let (response, _) = await rig.send(body: Self.discover, headers: ["Authorization": "Bearer cas_guess"])
            #expect(response.status == 401)
        }
        // Even the right token, from that program, waits.
        let (blocked, _) = await rig.send(body: Self.discover)
        #expect(blocked.status == 429)
    }

    // MARK: 2026-07-28

    @Test func modernDiscoverListAndCall() async throws {
        let rig = await Self.rig()
        let (discover, body) = await rig.modern("server/discover")
        #expect(discover.status == 200)
        #expect(body?["result"]?["resultType"] == "complete")
        #expect(body?["result"]?["supportedVersions"]?.arrayValue?.first == "2026-07-28")
        #expect(body?["result"]?["capabilities"]?["tools"] != nil)
        #expect(body?["result"]?["instructions"]?.stringValue?.utf8.count ?? 999 < 512)
        let (list, listed) = await rig.modern("tools/list", id: 2)
        #expect(list.status == 200)
        let names = listed?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
        #expect(Set(names) == AgentTools.names)
        #expect(names.count == 17)
        for tool in listed?["result"]?["tools"]?.arrayValue ?? [] {
            #expect(tool["inputSchema"]?["additionalProperties"] == false, "\(tool["name"] ?? .null)")
        }
        let result = await rig.callTool("read_ui")
        #expect(result?["resultType"] == "complete")
        #expect(result?["isError"] == false)
        let text = result?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(text.contains("Casement Test — window \"Casement Test\" [frontmost]"))
        #expect(text.contains("e3 text field \"Name\""))
        #expect(text.contains("e4 secure text field \"Password\" (hidden)"))
        let (ping, pong) = await rig.modern("ping", id: 3)
        #expect(ping.status == 200)
        #expect(pong?["result"]?["resultType"] == "complete")
        let (unknown, missing) = await rig.modern("resources/list", id: 4)
        #expect(unknown.status == 404)
        #expect(missing?["error"]?["code"]?.intValue == JSONRPCError.methodNotFound)
    }

    @Test func modernHeadersMustMatchTheBodyAndTheVersionMustBeKnown() async throws {
        let rig = await Self.rig()
        let (method, body) = await rig.modern("tools/list", headers: ["Mcp-Method": "tools/call"])
        #expect(method.status == 400)
        #expect(body?["error"]?["code"]?.intValue == JSONRPCError.headerMismatch)
        let (name, _) = await rig.modern("tools/call", params: ["name": "status", "arguments": [:]], headers: ["Mcp-Name": "click"])
        #expect(name.status == 400)
        let (version, _) = await rig.modern("tools/list", headers: ["MCP-Protocol-Version": "2025-06-18"])
        #expect(version.status == 400)
        let future = #"{"jsonrpc":"2.0","id":5,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2027-03-30"}}}"#
        let (unsupported, answer) = await rig.send(body: future)
        #expect(unsupported.status == 400)
        #expect(answer?["error"]?["code"]?.intValue == JSONRPCError.unsupportedVersion)
        #expect(answer?["error"]?["data"]?["supported"]?.arrayValue?.contains("2026-07-28") == true)
        let (batch, batched) = await rig.send(body: "[\(Self.discover)]")
        #expect(batch.status == 400)
        #expect(batched?["error"]?["code"]?.intValue == JSONRPCError.invalidRequest)
        let (garbage, parsed) = await rig.send(body: "{not json")
        #expect(garbage.status == 400)
        #expect(parsed?["error"]?["code"]?.intValue == JSONRPCError.parseError)
    }

    // MARK: 2025-06-18 (Codex)

    @Test func legacyInitializeOpensASessionForThatTokenOnly() async throws {
        let rig = await Self.rig()
        let codex = AgentPeer(pid: 4243, signer: AgentSigner(teamID: "2DC432GLL2", identifier: "codex", isPlatform: false), programName: "codex")
        let codexHeaders: [String: String?] = ["User-Agent": "codex-mcp-client/0.171.0", "Accept": "text/event-stream, application/json"]
        let initialize = #"{"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {"elicitation": {"form": {}, "url": {}}}, "clientInfo": {"name": "codex-mcp-client", "title": "Codex", "version": "0.171.0"}}}"#
        let (opened, body) = await rig.send(body: initialize, headers: codexHeaders, peer: codex)
        #expect(opened.status == 200)
        #expect(body?["result"]?["protocolVersion"] == "2025-06-18")
        #expect(body?["result"]?["serverInfo"]?["name"] == "casement")
        let session = try #require(opened.header("Mcp-Session-Id"))
        #expect(session.count >= 20)
        var headers = codexHeaders
        headers["Mcp-Session-Id"] = session
        headers["MCP-Protocol-Version"] = "2025-06-18"
        let (initialized, _) = await rig.send(body: #"{"jsonrpc": "2.0", "method": "notifications/initialized"}"#, headers: headers, peer: codex)
        #expect(initialized.status == 202)
        let (stream, _) = await rig.send("GET", headers: headers, peer: codex)
        #expect(stream.status == 405)
        let (list, listed) = await rig.send(body: #"{"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {"_meta": {"progressToken": 0}}}"#,
                                            headers: headers, peer: codex)
        #expect(list.status == 200)
        #expect(listed?["result"]?["tools"]?.arrayValue?.count == 17)
        #expect(listed?["result"]?["resultType"] == nil)
        // A session id nobody issued, or none at all.
        var wrong = headers
        wrong["Mcp-Session-Id"] = "not-a-session"
        let (unknown, _) = await rig.send(body: #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#, headers: wrong, peer: codex)
        #expect(unknown.status == 404)
        var none = headers
        none["Mcp-Session-Id"] = nil
        let (missing, _) = await rig.send(body: #"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#, headers: none, peer: codex)
        #expect(missing.status == 400)
        let (closed, _) = await rig.send("DELETE", headers: headers, peer: codex)
        #expect(closed.status == 204)
        let (gone, _) = await rig.send(body: #"{"jsonrpc":"2.0","id":4,"method":"tools/list"}"#, headers: headers, peer: codex)
        #expect(gone.status == 404)
    }

    // MARK: What agents may do

    @Test func passwordFieldsAreNeverTypedIntoOrRead() async throws {
        let rig = await Self.rig()
        _ = await rig.callTool("read_ui")
        let typed = await rig.callTool("type_text", ["text": "hunter2", "element": "e4"])
        #expect(typed?["isError"] == true)
        #expect(typed?["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("password field") == true)
        let clicked = await rig.callTool("click", ["element": "e4"])
        #expect(clicked?["isError"] == true)
        // The person clicks into it; typing at the front app is refused too (Secure Input is on).
        try await rig.desktop.perform(.focus, on: "9001:0:2", value: nil)
        let keyed = await rig.callTool("type_text", ["text": "hunter2"])
        #expect(keyed?["isError"] == true)
        let reread = await rig.callTool("read_ui")
        #expect(reread?["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("hunter2") == false)
    }

    @Test func elementActionsChangeThePretendDesktop() async throws {
        let rig = await Self.rig()
        _ = await rig.callTool("read_ui")
        let typed = await rig.callTool("type_text", ["text": "Drew", "element": "e3", "replace": true])
        #expect(typed?["isError"] == false)
        let pressed = await rig.callTool("click", ["element": "e11"])
        #expect(pressed?["content"]?.arrayValue?.first?["text"]?.stringValue == "Pressed “OK” in Casement Test.")
        let tree = await rig.callTool("read_ui")?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(tree.contains("text field \"Name\" = \"Drew\""))
        #expect(tree.contains("static text \"Status\" = \"OK pressed\""))
        let never = await rig.callTool("read_ui", ["app": "1Password"])
        #expect(never?["isError"] == true)
    }

    @Test func thePersonsInputPausesAgentsAndStalesTheirScreenshots() async throws {
        // The person stays "active" for a second so the calls below, which take real time on a
        // slow machine, all land inside it (300 ms was too tight for CI).
        var timing = AgentHub.Timing()
        timing.resumeAfter = .milliseconds(1000)
        timing.idleBefore = .milliseconds(1100)
        timing.callWait = .milliseconds(200)
        let rig = await Self.rig(timing: timing)
        _ = await rig.callTool("screenshot")
        rig.hub.humanInput()
        try await Task.sleep(for: .milliseconds(50))
        // The screen may have moved under the agent: its old screenshot no longer counts.
        let stale = await rig.callTool("click", ["coordinate": [500, 300]])
        #expect(stale?["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("Take a new screenshot") == true)
        // Looking still works while the person is busy (they're watching).
        let shot = await rig.callTool("screenshot")
        #expect(shot?["content"]?.arrayValue?.first?["type"] == "image")
        // Acting waits for the person, then gives up and says so.
        let paused = await rig.callTool("click", ["coordinate": [500, 300]])
        #expect(paused?["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("\"status\":\"paused\"") == true)
        #expect(await rig.hub.snapshot().live[rig.agentID]?.state == .pausedForYou)
        // Once they've stopped long enough, the same click goes through and the pointer goes back.
        try await Task.sleep(for: .milliseconds(1200))
        let before = await rig.desktop.pointerLocation()
        let clicked = await rig.callTool("click", ["coordinate": [500, 300]])
        #expect(clicked?["isError"] == false)
        #expect(clicked?["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("Clicked") == true)
        #expect(await rig.desktop.pointerLocation() == before)
    }

    @Test func approvalsComeFromThePersonAndAllowOnceIsUsedOnce() async throws {
        var timing = AgentHub.Timing()
        timing.callWait = .milliseconds(200)
        let rig = await Self.rig(timing: timing, allowApps: false)
        let first = await rig.callTool("open", ["app": "Terminal"])
        let text = first?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(text.contains("waiting_for_approval"))
        let approval = try #require(await rig.hub.pendingApprovals().first)
        #expect(approval.title == "Open Terminal?")
        // A device answers (the agent's own client never can: there's no tool for it).
        await rig.hub.control(.init(action: .approve, agentID: rig.agentID.uuidString, approvalID: approval.id), from: "test device")
        let waited = await rig.callTool("wait_for_approval", ["approval": .string(approval.id)])
        #expect(waited?["isError"] == true) // answered before the wait: it's gone, and the retry goes through
        let retry = await rig.callTool("open", ["app": "Terminal"])
        #expect(retry?["content"]?.arrayValue?.first?["text"]?.stringValue?.hasPrefix("Opened Terminal") == true)
        let again = await rig.callTool("open", ["app": "Terminal"])
        #expect(again?["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("waiting_for_approval") == true)
    }
}
