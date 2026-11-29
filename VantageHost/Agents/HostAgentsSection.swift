import SwiftUI
import VantageCore

/// The menu's Agents section, only while agents are on: approvals waiting (Deny or Allow right
/// there), then one row saying what agents are doing, with Pause or Resume while any is busy, and
/// a count of unread reports. Clicking the row opens Settings → Agents.
struct HostAgentsSection: View {
    let agents: AgentService
    let openSettings: () -> Void

    var body: some View {
        if agents.isEnabled {
            GroupedSection(title: "Agents") {
                ForEach(agents.snapshot.approvals) { approval in
                    SettingsRow(approval.title, subtitle: approval.agentName, symbol: "hand.raised.fill",
                                color: AgentPalette.color(approval.color)) {
                        HStack(spacing: 6) {
                            Button { agents.answer(approval.id, .deny) } label: { RowAction("Deny") }
                                .buttonStyle(.plain)
                            Button { agents.answer(approval.id, .allowOnce) } label: { RowAction("Allow") }
                                .buttonStyle(.plain)
                        }
                    }
                    .accessibilityElement(children: .contain)
                }
                Button(action: openSettings) {
                    SettingsRow("Agents", subtitle: subtitle, symbol: "cursorarrow.rays", color: .purple) {
                        HStack(spacing: 8) {
                            if agents.unreadReports > 0 {
                                Text("\(agents.unreadReports)")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(.red, in: .capsule)
                                    .foregroundStyle(.white)
                                    .accessibilityLabel("\(agents.unreadReports) unread reports")
                            }
                            if agents.snapshot.isPaused {
                                Button { agents.setPauseAll(false) } label: { RowAction("Resume") }
                                    .buttonStyle(.plain)
                            } else if isBusy {
                                Button { agents.setPauseAll(true) } label: { RowAction("Pause") }
                                    .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .buttonStyle(.settingsRow)
            }
        }
    }

    private var working: [AgentRecord] {
        agents.snapshot.book.agents.filter { [.working, .waiting, .pausedForYou].contains(agents.snapshot.live[$0.id]?.state) }
    }

    private var isBusy: Bool { !working.isEmpty }

    private var subtitle: String {
        if let problem = agents.listenerProblem { return problem }
        if agents.snapshot.isPaused { return "Paused" }
        switch working.count {
        case 0: return "Waiting on \(agents.address)"
        case 1:
            let agent = working[0]
            switch agents.snapshot.live[agent.id]?.state {
            case .pausedForYou?: return "\(agent.name) is paused while you work"
            case .waiting?: return "\(agent.name) is waiting"
            default: return "\(agent.name) is working"
            }
        default: return "\(working.count) agents working"
        }
    }
}
