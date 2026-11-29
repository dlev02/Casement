import Foundation
import os

/// The program on the other end of a loopback connection: its pid and code signature.
nonisolated struct AgentPeer: Sendable, Equatable {
    var pid: Int32?
    /// Nil for an unsigned (or ad hoc signed) program.
    var signer: AgentSigner?
    /// "claude", "codex", "curl".
    var programName: String

    /// Who to count bad tokens against.
    var key: String { signer?.identifier ?? pid.map { "pid \($0)" } ?? programName }
}

/// What the endpoint needs from the rest of Agents.
nonisolated protocol MCPBackend: Sendable {
    func authenticate(token: String, peer: AgentPeer) async -> AgentHub.Authentication
    func call(agent: UUID, tool: String, arguments: [String: JSONValue], client: MCPClientInfo?) async -> ToolResult
    func clientSeen(agent: UUID, client: MCPClientInfo) async
    /// Too many bad tokens: everything is refused until then (nil when it lifts).
    func lockedOut(until: Date?) async
}

/// Casement Host's MCP server, behind the HTTP listener: every request passes the security gate
/// first (loopback is the listener's; here `Host` against DNS rebinding, `Origin` against web
/// pages, JSON only against simple form posts, then the agent's token and the program presenting
/// it), then is served in the era it speaks. The 2026-07-28 revision is stateless (every request
/// carries its version and client in `_meta`, mirrored in `MCP-Protocol-Version`, `Mcp-Method` and
/// `Mcp-Name`); 2025-03-26 to 2025-11-25 start with `initialize` and carry an `Mcp-Session-Id`.
/// Tools only, JSON answers only, no server-sent events.
actor MCPEndpoint {
    static let modernVersion = "2026-07-28"
    static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26"]
    static var supportedVersions: [String] { [modernVersion] + legacyVersions }

    let port: UInt16
    let serverVersion: String
    private let backend: any MCPBackend
    private let clock: any AgentClock
    private let log = Logger(subsystem: "com.benjaminlevinson.vantage.host", category: "agents")

    private struct Session {
        var agent: UUID
        var client: MCPClientInfo?
        var version: String
        var lastUsed: ContinuousClock.Instant
    }

    private var sessions: [String: Session] = [:]
    static let sessionIdle: Duration = .seconds(1800)

    private var failures: [String: [ContinuousClock.Instant]] = [:]
    private var blocked: [String: ContinuousClock.Instant] = [:]
    private var allFailures: [ContinuousClock.Instant] = []
    private var lockedUntil: ContinuousClock.Instant?

    init(port: UInt16, serverVersion: String, backend: any MCPBackend, clock: any AgentClock = SystemAgentClock()) {
        self.port = port
        self.serverVersion = serverVersion
        self.backend = backend
        self.clock = clock
    }

    // MARK: The gate

    func handle(_ request: HTTPRequest, peer: @Sendable () async -> AgentPeer) async -> HTTPResponse {
        // Only this Mac's own name for itself: a page that rebinds a name to 127.0.0.1 sends its own.
        let hosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
        guard let host = request.header("host")?.lowercased(), hosts.contains(host) else {
            return Self.error(421, JSONRPCError.invalidRequest, "Use http://127.0.0.1:\(port)/mcp.")
        }
        // A browser always names the page it's on; agents send none (or this address).
        if let origin = request.header("origin"), !hosts.map({ "http://\($0)" }).contains(origin.lowercased()) {
            log.error("refused a request from a web page (Origin \(origin, privacy: .public))")
            return Self.error(403, JSONRPCError.invalidRequest, "Requests from web pages aren't accepted.")
        }
        guard request.path == "/mcp" else { return HTTPResponse(status: 404) }
        switch request.method {
        case "POST", "DELETE": break
        case "GET": return HTTPResponse(status: 405, headers: [("Allow", "POST, DELETE")])
        default: return HTTPResponse(status: 405, headers: [("Allow", "POST, DELETE")])
        }
        let now = clock.now
        if let lockedUntil, now < lockedUntil {
            return Self.error(429, JSONRPCError.invalidRequest, "Too many wrong tokens; Casement Host is refusing requests for a minute.")
        }
        if request.method == "POST" {
            guard request.header("content-type")?.lowercased().hasPrefix("application/json") == true else {
                return Self.error(415, JSONRPCError.invalidRequest, "Send JSON (Content-Type: application/json).")
            }
        }
        guard let token = AgentToken.bearer(request.header("authorization")) else {
            return Self.unauthorized("Missing token. Copy the command from Casement Host → Settings → Agents.")
        }
        let who = await peer()
        if let until = blocked[who.key], now < until {
            return Self.error(429, JSONRPCError.invalidRequest, "Too many wrong tokens from this program; try again in a minute.")
        }
        let agentID: UUID
        switch await backend.authenticate(token: token, peer: who) {
        case .agent(let id):
            agentID = id
        case .badToken:
            await countFailure(who, at: now)
            return Self.unauthorized("Wrong token. Copy the command from Casement Host → Settings → Agents again.")
        case .wrongProgram(let message):
            return Self.error(403, JSONRPCError.forbidden, message)
        case .off:
            return Self.error(503, JSONRPCError.invalidRequest, "Agents is off on this Mac. Its owner can turn it on in Casement Host → Settings → Agents.")
        }
        if request.method == "DELETE" {
            guard let id = request.header("mcp-session-id"), sessions[id]?.agent == agentID else { return HTTPResponse(status: 405) }
            sessions[id] = nil
            return HTTPResponse(status: 204)
        }
        return await serve(request, agent: agentID)
    }

    private func countFailure(_ peer: AgentPeer, at now: ContinuousClock.Instant) async {
        let minute = Duration.seconds(60)
        var list = (failures[peer.key] ?? []).filter { now - $0 < minute }
        list.append(now)
        failures[peer.key] = list
        allFailures = allFailures.filter { now - $0 < minute } + [now]
        log.error("wrong agent token from \(peer.programName, privacy: .public) (\(list.count) this minute)")
        if list.count >= 5 {
            blocked[peer.key] = now + minute
            failures[peer.key] = []
        }
        if allFailures.count >= 20 {
            lockedUntil = now + minute
            allFailures = []
            await backend.lockedOut(until: .now.addingTimeInterval(60))
            log.error("too many wrong agent tokens: refusing every request for a minute")
            let clock = self.clock
            Task {
                try? await clock.sleep(for: minute)
                await self.backend.lockedOut(until: nil)
            }
        }
    }

    // MARK: JSON-RPC

    private func serve(_ request: HTTPRequest, agent: UUID) async -> HTTPResponse {
        let body: JSONValue
        do { body = try JSONValue.parse(request.body) } catch {
            return Self.error(400, JSONRPCError.parseError, "The body isn't JSON.")
        }
        if body.arrayValue != nil { return Self.error(400, JSONRPCError.invalidRequest, "Batches aren't supported; send one request at a time.") }
        guard body["jsonrpc"]?.stringValue == "2.0", let method = body["method"]?.stringValue else {
            return Self.error(400, JSONRPCError.invalidRequest, "Not a JSON-RPC 2.0 request.", id: body["id"])
        }
        let id = body["id"]
        let params = body["params"]?.objectValue ?? [:]
        let meta = params["_meta"]
        if let version = meta?["io.modelcontextprotocol/protocolVersion"] {
            return await serveModern(request, agent: agent, method: method, id: id, params: params, version: version.stringValue ?? "")
        }
        return await serveLegacy(request, agent: agent, method: method, id: id, params: params)
    }

    private func serveModern(_ request: HTTPRequest, agent: UUID, method: String, id: JSONValue?, params: [String: JSONValue],
                             version: String) async -> HTTPResponse {
        guard version == Self.modernVersion else {
            return Self.error(400, JSONRPCError.unsupportedVersion, "Unsupported protocol version.", id: id,
                              data: ["supported": .array(Self.supportedVersions.map { .string($0) }), "requested": .string(version)])
        }
        // The headers must say what the body says.
        if let header = request.header("mcp-protocol-version"), header != version {
            return Self.error(400, JSONRPCError.headerMismatch, "MCP-Protocol-Version doesn't match the body.", id: id)
        }
        if let header = request.header("mcp-method"), header != method {
            return Self.error(400, JSONRPCError.headerMismatch, "Mcp-Method doesn't match the body.", id: id)
        }
        if let header = request.header("mcp-name"), let name = params["name"]?.stringValue, header != name {
            return Self.error(400, JSONRPCError.headerMismatch, "Mcp-Name doesn't match the body.", id: id)
        }
        let client = MCPClientInfo(params["_meta"]?["io.modelcontextprotocol/clientInfo"])
        if let client { await backend.clientSeen(agent: agent, client: client) }
        guard let id else { return HTTPResponse(status: 202) }
        let complete: [String: JSONValue] = ["resultType": "complete"]
        switch method {
        case "server/discover":
            return Self.result(id, complete.merging(discovery, uniquingKeysWith: { a, _ in a })
                .merging(["ttlMs": 300_000, "cacheScope": "private"], uniquingKeysWith: { a, _ in a }))
        case "tools/list":
            return Self.result(id, complete.merging(["tools": .array(AgentTools.definitions), "ttlMs": 300_000, "cacheScope": "private"],
                                                    uniquingKeysWith: { a, _ in a }))
        case "tools/call":
            return await callTool(agent: agent, id: id, params: params, client: client, extra: complete)
        case "ping":
            return Self.result(id, complete)
        default:
            return Self.error(404, JSONRPCError.methodNotFound, "Method not found: \(method)", id: id)
        }
    }

    private func serveLegacy(_ request: HTTPRequest, agent: UUID, method: String, id: JSONValue?, params: [String: JSONValue]) async -> HTTPResponse {
        prune()
        if method == "initialize" {
            guard let id else { return Self.error(400, JSONRPCError.invalidRequest, "initialize needs an id.") }
            let asked = params["protocolVersion"]?.stringValue ?? ""
            let version = Self.legacyVersions.contains(asked) ? asked : Self.legacyVersions[0]
            let client = MCPClientInfo(params["clientInfo"])
            if let client { await backend.clientSeen(agent: agent, client: client) }
            let session = Self.newSessionID()
            sessions[session] = Session(agent: agent, client: client, version: version, lastUsed: clock.now)
            var result = discovery
            result["protocolVersion"] = .string(version)
            result["_meta"] = nil
            return Self.result(id, result, headers: [("Mcp-Session-Id", session)])
        }
        guard let sessionID = request.header("mcp-session-id") else {
            if id == nil { return HTTPResponse(status: 202) }
            return Self.error(400, JSONRPCError.invalidRequest, "Missing Mcp-Session-Id: call initialize first.", id: id)
        }
        guard var session = sessions[sessionID], session.agent == agent else {
            return Self.error(404, JSONRPCError.invalidRequest, "Unknown session: call initialize again.", id: id)
        }
        if let header = request.header("mcp-protocol-version"), !Self.legacyVersions.contains(header) {
            return Self.error(400, JSONRPCError.unsupportedVersion, "Unsupported protocol version.", id: id,
                              data: ["supported": .array(Self.supportedVersions.map { .string($0) }), "requested": .string(header)])
        }
        session.lastUsed = clock.now
        sessions[sessionID] = session
        guard let id else { return HTTPResponse(status: 202) }
        switch method {
        case "tools/list": return Self.result(id, ["tools": .array(AgentTools.definitions)])
        case "tools/call": return await callTool(agent: agent, id: id, params: params, client: session.client, extra: [:])
        case "ping": return Self.result(id, [:])
        default: return Self.error(200, JSONRPCError.methodNotFound, "Method not found: \(method)", id: id)
        }
    }

    private var discovery: [String: JSONValue] {
        let info: JSONValue = ["name": "casement", "title": "Casement", "version": .string(serverVersion)]
        return ["supportedVersions": .array(Self.supportedVersions.map { .string($0) }),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": info,
                "_meta": ["io.modelcontextprotocol/serverInfo": info],
                "instructions": .string(AgentTools.instructions)]
    }

    private func callTool(agent: UUID, id: JSONValue, params: [String: JSONValue], client: MCPClientInfo?,
                          extra: [String: JSONValue]) async -> HTTPResponse {
        guard let name = params["name"]?.stringValue else {
            return Self.error(200, JSONRPCError.invalidParams, "tools/call needs a name.", id: id)
        }
        guard AgentTools.names.contains(name) else {
            return Self.error(200, JSONRPCError.invalidParams, "Unknown tool: \(name)", id: id)
        }
        let arguments = params["arguments"]?.objectValue ?? [:]
        let result = await backend.call(agent: agent, tool: name, arguments: arguments, client: client)
        var value = result.json.objectValue ?? [:]
        for (key, item) in extra { value[key] = item }
        return Self.result(id, value)
    }

    private func prune() {
        let now = clock.now
        sessions = sessions.filter { now - $0.value.lastUsed < Self.sessionIdle }
    }

    private static func newSessionID() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<16).map { _ in UInt8.random(in: 0...255, using: &generator) }
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: Answers

    private static func result(_ id: JSONValue, _ result: [String: JSONValue], headers: [(name: String, value: String)] = []) -> HTTPResponse {
        .json(200, ["jsonrpc": "2.0", "id": id, "result": .object(result)], headers: headers)
    }

    static func error(_ status: Int, _ code: Int, _ message: String, id: JSONValue? = nil, data: JSONValue? = nil) -> HTTPResponse {
        var error: [String: JSONValue] = ["code": .number(Double(code)), "message": .string(message)]
        if let data { error["data"] = data }
        return .json(status, ["jsonrpc": "2.0", "id": id ?? .null, "error": .object(error)])
    }

    /// No `resource_metadata`, and 404 for the well-known OAuth paths, so a client reports the bad
    /// token instead of starting a sign-in dance.
    private static func unauthorized(_ message: String) -> HTTPResponse {
        var response = error(401, JSONRPCError.unauthorized, message)
        response.headers.append(("WWW-Authenticate", "Bearer realm=\"Casement\""))
        return response
    }
}

/// The endpoint's backend on a running host: tokens and programs through the hub, calls
/// through the runner.
nonisolated struct AgentBackend: MCPBackend {
    let hub: AgentHub
    let runner: AgentRunner

    func authenticate(token: String, peer: AgentPeer) async -> AgentHub.Authentication {
        await hub.authenticate(token: token, signer: peer.signer, programName: peer.programName)
    }

    func call(agent: UUID, tool: String, arguments: [String: JSONValue], client: MCPClientInfo?) async -> ToolResult {
        await runner.call(agent: agent, tool: tool, arguments: arguments, client: client)
    }

    func clientSeen(agent: UUID, client: MCPClientInfo) async {
        await hub.clientSeen(agent, client: client)
    }

    func lockedOut(until: Date?) async {
        await hub.setLockout(until: until)
    }
}
