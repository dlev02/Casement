import CryptoKit
import Foundation

/// Which AI tool an agent is, for its icon, its setup instructions and its colour.
nonisolated enum AgentKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case claudeCode, codex, cursor, antigravity, other

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .antigravity: "Antigravity"
        case .other: "Other"
        }
    }

    /// The name a new agent of this kind starts with.
    var defaultName: String { self == .other ? "Agent" : displayName }

    /// The kind a client's `clientInfo.name` points to ("claude-code", "codex-mcp-client").
    static func guess(clientName: String) -> AgentKind? {
        let name = clientName.lowercased()
        if name.contains("claude") { return .claudeCode }
        if name.contains("codex") { return .codex }
        if name.contains("cursor") { return .cursor }
        if name.contains("antigravity") || name.contains("gemini") { return .antigravity }
        return nil
    }
}

/// Ask first, Allow, or Never: for an app, and for opening things.
nonisolated enum AgentRule: String, Codable, Sendable, CaseIterable {
    case ask, allow, never
}

/// What an agent may do beyond looking.
nonisolated struct AgentPermissions: Codable, Sendable, Equatable {
    /// Open apps, pages and documents.
    var openThings: AgentRule = .ask
    /// Read and write the clipboard's text (never what a password manager marks concealed).
    var useClipboard = false
    /// Click, drag, scroll and hover at a point, with the Mac's pointer, while nobody is using it.
    var borrowPointer = true
    /// Spotlight, the app switcher, screenshots, Mission Control.
    var systemShortcuts = false
    /// Every acting call becomes an approval.
    var askEveryAction = false

    init() {}

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AgentPermissions()
        openThings = try c.decodeIfPresent(AgentRule.self, forKey: .openThings) ?? defaults.openThings
        useClipboard = try c.decodeIfPresent(Bool.self, forKey: .useClipboard) ?? defaults.useClipboard
        borrowPointer = try c.decodeIfPresent(Bool.self, forKey: .borrowPointer) ?? defaults.borrowPointer
        systemShortcuts = try c.decodeIfPresent(Bool.self, forKey: .systemShortcuts) ?? defaults.systemShortcuts
        askEveryAction = try c.decodeIfPresent(Bool.self, forKey: .askEveryAction) ?? defaults.askEveryAction
    }
}

/// The program an agent's token is tied to: its code signature's team and identifier.
nonisolated struct AgentSigner: Codable, Sendable, Equatable, Hashable {
    /// The developer team; nil for Apple's own programs (`isPlatform`).
    var teamID: String?
    var identifier: String
    /// Part of macOS (curl, python3): signed by Apple without a team.
    var isPlatform: Bool

    /// "Anthropic", "OpenAI", "Apple", or the team ID.
    var vendor: String {
        if isPlatform { return "Apple" }
        switch teamID {
        case "Q6L2SF6YDW": return "Anthropic"
        case "2DC432GLL2": return "OpenAI"
        case "EQHXZ8M8AV": return "Google"
        case "HX7739G8FX": return "Cursor"
        case let team?: return team
        case nil: return identifier
        }
    }

    /// Same program: the same team and identifier (a new version of it keeps both).
    func matches(_ other: AgentSigner) -> Bool {
        teamID == other.teamID && identifier == other.identifier && isPlatform == other.isPlatform
    }
}

/// One connected agent and everything it's allowed. Kept with its token in the Keychain
/// (`AgentBook`), never in defaults: any program running as the user could rewrite defaults.
nonisolated struct AgentRecord: Codable, Sendable, Equatable, Identifiable {
    var id: UUID
    var name: String
    var kind: AgentKind
    /// The credential itself (`cas_` and 43 base64url characters), shown in Connect and Show Token.
    var token: String
    /// Pinned on the first call that presents the token.
    var signer: AgentSigner?
    /// What the client last said it was.
    var client: MCPClientInfo?
    var created: Date
    var lastSeen: Date?
    /// 0–7, the same on the Mac and the device.
    var color: Int
    var permissions: AgentPermissions
    /// Bundle id → rule. Apps on the fixed Never list can't be added.
    var appRules: [String: AgentRule]
    /// Apps not in `appRules`.
    var otherApps: AgentRule

    init(id: UUID = UUID(), name: String, kind: AgentKind, token: String, color: Int, created: Date = .now) {
        self.id = id
        self.name = name
        self.kind = kind
        self.token = token
        self.signer = nil
        self.client = nil
        self.created = created
        self.lastSeen = nil
        self.color = color
        self.permissions = AgentPermissions()
        self.appRules = [:]
        self.otherApps = .ask
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = (try? c.decode(AgentKind.self, forKey: .kind)) ?? .other
        token = try c.decode(String.self, forKey: .token)
        signer = try c.decodeIfPresent(AgentSigner.self, forKey: .signer)
        client = try c.decodeIfPresent(MCPClientInfo.self, forKey: .client)
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? .now
        lastSeen = try c.decodeIfPresent(Date.self, forKey: .lastSeen)
        color = try c.decodeIfPresent(Int.self, forKey: .color) ?? 0
        permissions = try c.decodeIfPresent(AgentPermissions.self, forKey: .permissions) ?? AgentPermissions()
        appRules = try c.decodeIfPresent([String: AgentRule].self, forKey: .appRules) ?? [:]
        otherApps = try c.decodeIfPresent(AgentRule.self, forKey: .otherApps) ?? .ask
    }

    /// The rule for an app: its own, or Other Apps.
    func rule(forApp bundleID: String?) -> AgentRule {
        guard let bundleID else { return otherApps }
        return appRules[bundleID] ?? otherApps
    }

    /// "Claude Code 2.1.330 · signed by Anthropic".
    var provenance: String? {
        let parts = [client?.description, signer.map { "signed by \($0.vendor)" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Everything Agents keeps: whether it's on, the agents, and the log's choices. One Keychain
/// item on a real host (`KeychainAgentBookStore`), one 0600 file on a synthetic one.
nonisolated struct AgentBook: Codable, Sendable, Equatable {
    /// Let Agents Use This Mac.
    var enabled = false
    var agents: [AgentRecord] = []
    /// Keep Log For: 7, 30 or 90 days.
    var keepLogDays = 30
    /// Keep Screenshots in the Log.
    var keepScreenshots = false
    /// Agents Can Send Reports.
    var reportsAllowed = true

    static let maxAgents = 8

    init() {}

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        agents = try c.decodeIfPresent([AgentRecord].self, forKey: .agents) ?? []
        keepLogDays = try c.decodeIfPresent(Int.self, forKey: .keepLogDays) ?? 30
        keepScreenshots = try c.decodeIfPresent(Bool.self, forKey: .keepScreenshots) ?? false
        reportsAllowed = try c.decodeIfPresent(Bool.self, forKey: .reportsAllowed) ?? true
    }

    /// A colour no other agent has, or the least used one.
    func nextColor() -> Int {
        let used = agents.map(\.color)
        return (0..<8).min { a, b in used.filter { $0 == a }.count < used.filter { $0 == b }.count } ?? 0
    }
}

/// Where the book lives.
nonisolated protocol AgentBookStore: Sendable {
    /// Nil when nothing has been saved yet; throws when it can't be read right now.
    func load() throws -> AgentBook?
    func save(_ book: AgentBook) throws
}

/// A synthetic host's book: a 0600 JSON file in a 0700 folder of its own, never the Keychain.
nonisolated struct FileAgentBookStore: AgentBookStore {
    let file: URL

    func load() throws -> AgentBook? {
        guard let data = FileManager.default.contents(atPath: file.path(percentEncoded: false)) else { return nil }
        return try JSONDecoder().decode(AgentBook.self, from: data)
    }

    func save(_ book: AgentBook) throws {
        let folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(book)
        let temporary = folder.appending(path: ".\(file.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path(percentEncoded: false), contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        _ = try FileManager.default.replaceItemAt(file, withItemAt: temporary)
    }
}

/// Tokens: minted here, compared as SHA-256 digests in constant time.
nonisolated enum AgentToken {
    static let prefix = "cas_"

    /// `cas_` and 43 base64url characters: 256 random bits.
    static func mint() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) }
        return prefix + Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func digest(_ token: String) -> Data { Data(SHA256.hash(data: Data(token.utf8))) }

    /// Whether two digests are equal, looking at every byte whatever the first difference.
    static func same(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for (x, y) in zip(a, b) { difference |= x ^ y }
        return difference == 0
    }

    /// The token from an `Authorization: Bearer …` header.
    static func bearer(_ header: String?) -> String? {
        guard let header else { return nil }
        let parts = header.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        let token = parts[1].trimmingCharacters(in: .whitespaces)
        return token.isEmpty || token.count > 200 ? nil : token
    }
}
