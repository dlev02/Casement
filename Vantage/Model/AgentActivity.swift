import Foundation
import Observation
import VantageCore

/// Agents at work on the computer, as this device shows them: the latest `agentState` the host
/// sent, which agent the banner leads with, the approvals waiting, and the controls (Pause, Resume,
/// Allow, Deny) sent back as `agentControl`. Only a host that says `HostCapabilities.agents` is
/// ever sent anything.
@MainActor @Observable
final class AgentActivity {
    private(set) var state: AgentState?
    /// When each approval arrived, for its countdown.
    private(set) var receivedAt: [String: Date] = [:]
    /// The banner is up: an agent is busy, or was within the last ten seconds.
    private(set) var isBannerShown = false
    /// The short list under the banner is open (several agents).
    var isExpanded = false
    @ObservationIgnored var send: ((Message) -> Void)?
    @ObservationIgnored private var isAvailable = false
    @ObservationIgnored private var hide: Task<Void, Never>?

    /// How long the banner stays after every agent has gone idle.
    static let lingers: Duration = .seconds(10)

    /// The host offers agents on this connection; a lost connection forgets what it said.
    func setAvailable(_ available: Bool) {
        guard available != isAvailable else { return }
        isAvailable = available
        if !available {
            state = nil
            receivedAt = [:]
            isBannerShown = false
            isExpanded = false
            hide?.cancel()
        }
    }

    func apply(_ new: AgentState) {
        let now = Date.now
        receivedAt = Dictionary(uniqueKeysWithValues: new.approvals.map { ($0.id, receivedAt[$0.id] ?? now) })
        state = new
        if new.agents.contains(where: { $0.state != .idle }) || !new.approvals.isEmpty {
            hide?.cancel()
            hide = nil
            isBannerShown = true
        } else if isBannerShown, hide == nil {
            hide = Task { [weak self] in
                try? await Task.sleep(for: Self.lingers)
                guard !Task.isCancelled else { return }
                self?.isBannerShown = false
                self?.isExpanded = false
                self?.hide = nil
            }
        }
        if active.count < 2 { isExpanded = false }
    }

    /// Agents worth showing, most pressing first: waiting for you, working, paused, then the rest.
    var active: [AgentSummary] {
        let rank: [AgentRunState: Int] = [.waiting: 0, .working: 1, .pausedForYou: 2, .paused: 3, .blocked: 4, .idle: 5]
        return (state?.agents ?? []).enumerated()
            .sorted { (rank[$0.element.state] ?? 6, $0.offset) < (rank[$1.element.state] ?? 6, $1.offset) }
            .map(\.element)
    }

    /// The agent the banner leads with.
    var lead: AgentSummary? { active.first }

    var approvals: [AgentApproval] { state?.approvals ?? [] }

    var isPaused: Bool { state?.isPaused ?? false }

    /// Any agent is doing something Pause would stop.
    var isBusy: Bool { active.contains { [.working, .waiting, .pausedForYou].contains($0.state) } }

    func agent(_ id: String) -> AgentSummary? { state?.agents.first { $0.id == id } }

    /// Seconds left on an approval.
    func secondsLeft(_ approval: AgentApproval, at date: Date = .now) -> Int {
        let elapsed = date.timeIntervalSince(receivedAt[approval.id] ?? date)
        return max(0, approval.expiresIn - Int(elapsed))
    }

    // MARK: Controls

    func pauseAll() { control(AgentControl(action: .pause)) }
    func resumeAll() { control(AgentControl(action: .resume)) }

    func approve(_ approval: AgentApproval, always: Bool) {
        control(AgentControl(action: .approve, agentID: approval.agentID, approvalID: approval.id, remember: always ? true : nil))
    }

    func deny(_ approval: AgentApproval) {
        control(AgentControl(action: .deny, agentID: approval.agentID, approvalID: approval.id))
    }

    private func control(_ control: AgentControl) {
        guard isAvailable else { return }
        send?(.agentControl(control))
    }

    /// The text under an agent's name.
    static func line(for agent: AgentSummary, host: HostNoun) -> String {
        switch agent.state {
        case .working: agent.activity ?? "Working"
        case .waiting: "Waiting for you"
        case .pausedForYou: "Paused while you use it"
        case .paused: "Paused"
        case .blocked: "Waiting for \(host.the) to unlock"
        default: "Idle"
        }
    }
}
