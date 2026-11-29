import Foundation

// MARK: - Agents
//
// AI agents on the computer (Claude Code, Codex, Cursor, Antigravity) that see its screen and use
// it through Casement Host's local endpoint, while the person watches from a device. The device
// sends `agentControl` (69) only to a host whose `HostCapabilities.agents` is true, and the host
// sends `agentState` (79) only to a device that said `ClientFeatures.agents`, so older peers and
// the Windows host (which knows the types but offers none of it) never see these kinds.

/// What an `agentControl` asks for. A string wrapper rather than an enum so a newer device's
/// action still decodes on an older host, which ignores it.
public struct AgentControlAction: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// Hold the agent (or every agent) until `resume`.
    public static let pause = AgentControlAction(rawValue: "pause")
    public static let resume = AgentControlAction(rawValue: "resume")
    /// Answer an approval the host sent in `AgentState.approvals`.
    public static let approve = AgentControlAction(rawValue: "approve")
    public static let deny = AgentControlAction(rawValue: "deny")
    /// End what the agent is doing now (its call in flight returns stopped).
    public static let stop = AgentControlAction(rawValue: "stop")

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// Device → host (69): pause, resume, stop, or answer an approval.
public struct AgentControl: Codable, Sendable, Equatable {
    public var action: AgentControlAction
    /// The agent it applies to; nil for every agent (pause, resume).
    public var agentID: String?
    /// For approve and deny.
    public var approvalID: String?
    /// Approve: also allow this kind of action in this app from now on.
    public var remember: Bool?

    public init(action: AgentControlAction, agentID: String? = nil, approvalID: String? = nil, remember: Bool? = nil) {
        self.action = action
        self.agentID = agentID
        self.approvalID = approvalID
        self.remember = remember
    }
}

/// What an agent is doing, for the banner. A string wrapper so a later state still decodes.
public struct AgentRunState: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// Connected, nothing in flight.
    public static let idle = AgentRunState(rawValue: "idle")
    /// A call is running.
    public static let working = AgentRunState(rawValue: "working")
    /// Waiting for the person to answer an approval.
    public static let waiting = AgentRunState(rawValue: "waiting")
    /// Held by Pause until Resume.
    public static let paused = AgentRunState(rawValue: "paused")
    /// Held while the person uses the computer; carries on by itself when they stop.
    public static let pausedForYou = AgentRunState(rawValue: "pausedForYou")
    /// The computer is locked, or something the agent may never touch is in front.
    public static let blocked = AgentRunState(rawValue: "blocked")

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// Where an agent's last action landed, in display points from that display's top left.
public struct AgentPoint: Codable, Sendable, Equatable {
    public var displayID: UInt32
    public var x: Double
    public var y: Double

    public init(displayID: UInt32, x: Double, y: Double) {
        self.displayID = displayID
        self.x = x
        self.y = y
    }
}

/// One agent, as the device's banner shows it.
public struct AgentSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    /// "Claude Code".
    public var name: String
    /// "claudeCode", "codex", "cursor", "antigravity" or "other".
    public var kind: String
    /// 0–7, the same colour on the Mac and the device.
    public var color: Int
    public var state: AgentRunState
    /// What it's doing, for the banner: "Pressing “New issue” in Safari".
    public var activity: String?
    /// Where its last action landed.
    public var point: AgentPoint?
    /// A display the agent has of its own (a later version); nil means the shared display.
    public var displayID: UInt32?
    /// Problems it reported that nobody has read yet.
    public var unreadReports: Int?

    public init(id: String, name: String, kind: String, color: Int, state: AgentRunState, activity: String? = nil,
                point: AgentPoint? = nil, displayID: UInt32? = nil, unreadReports: Int? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.color = color
        self.state = state
        self.activity = activity
        self.point = point
        self.displayID = displayID
        self.unreadReports = unreadReports
    }
}

/// Something an agent wants to do that the person has to allow first.
public struct AgentApproval: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var agentID: String
    /// "Open Terminal?"
    public var title: String
    /// "Claude Code wants to open Terminal."
    public var detail: String?
    /// The app it concerns, for its icon on the Mac; the device shows a symbol.
    public var bundleID: String?
    /// Whether Always (remember for this app) is offered.
    public var canRemember: Bool
    /// Seconds left when this state was sent; it's denied when they run out.
    public var expiresIn: Int

    public init(id: String, agentID: String, title: String, detail: String? = nil, bundleID: String? = nil,
                canRemember: Bool, expiresIn: Int) {
        self.id = id
        self.agentID = agentID
        self.title = title
        self.detail = detail
        self.bundleID = bundleID
        self.canRemember = canRemember
        self.expiresIn = expiresIn
    }
}

/// Host → device (79): the whole picture, when the device asks for screens and on every change
/// (at most ten a second).
public struct AgentState: Codable, Sendable, Equatable {
    /// Agents active in the last ten minutes, or with approvals or unread reports.
    public var agents: [AgentSummary]
    public var approvals: [AgentApproval]
    /// Pause All is on.
    public var isPaused: Bool
    /// Goes up with every change, so a device can drop one that arrives late.
    public var revision: UInt32

    public init(agents: [AgentSummary], approvals: [AgentApproval], isPaused: Bool, revision: UInt32) {
        self.agents = agents
        self.approvals = approvals
        self.isPaused = isPaused
        self.revision = revision
    }
}
