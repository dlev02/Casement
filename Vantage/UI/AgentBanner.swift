import LocalAuthentication
import SwiftUI
import VantageCore

/// An agent's colour (0–7), the same as on the Mac.
enum AgentColor {
    static func color(_ index: Int) -> Color {
        switch ((index % 8) + 8) % 8 {
        case 0: .purple
        case 1: .blue
        case 2: .teal
        case 3: .orange
        case 4: .pink
        case 5: .green
        case 6: .indigo
        default: .brown
        }
    }
}

/// Agents at work on the computer, at the top of the session: the agent that matters most, what
/// it's doing, Pause or Resume, and "+2" that opens a short list when several are busy; under it,
/// one card per approval. It comes down from the top when an agent starts and goes ten seconds
/// after they're all idle; View Only keeps it, since that's when someone is watching.
struct AgentBanner: View {
    let agents: AgentActivity
    var host = HostNoun.mac
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            if let lead = agents.lead {
                capsule(lead)
                if agents.isExpanded {
                    list
                        .transition(transition)
                }
            }
            ForEach(agents.approvals) { approval in
                AgentApprovalCard(approval: approval, agent: agents.agent(approval.agentID),
                                  secondsLeft: agents.secondsLeft(approval)) { always in
                    agents.approve(approval, always: always)
                } onDeny: {
                    agents.deny(approval)
                }
                .transition(transition)
            }
        }
        .frame(maxWidth: 520)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .snappy(duration: 0.35), value: agents.isExpanded)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .snappy(duration: 0.35), value: agents.approvals.map(\.id))
        .haptic(trigger: agents.approvals.map(\.id)) { old, new in
            new.contains { !old.contains($0) } ? .agentNeedsYou : nil
        }
    }

    private var transition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity)
    }

    private func capsule(_ lead: AgentSummary) -> some View {
        let others = agents.active.filter { $0.state != .idle && $0.id != lead.id }.count
        return HStack(spacing: 10) {
            Button {
                if others > 0 { agents.isExpanded.toggle() }
            } label: {
                HStack(spacing: 10) {
                    AgentDot(agent: lead)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(lead.name)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        Text(agents.isPaused ? "Paused" : AgentActivity.line(for: lead, host: host))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .contentTransition(.opacity)
                    }
                    Spacer(minLength: 0)
                    if others > 0 {
                        Text("+\(others)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(.quaternary, in: .capsule)
                            .accessibilityLabel("\(others) more agents")
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(others > 0 ? "Shows every agent" : "")
            if agents.isPaused {
                Button(action: agents.resumeAll) {
                    Label("Resume", systemImage: "play.fill")
                }
                .buttonStyle(.onCardProminent)
                .accessibilityIdentifier("agents.resume")
            } else if agents.isBusy {
                Button(action: agents.pauseAll) {
                    Label("Pause", systemImage: "pause.fill")
                }
                .buttonStyle(.onCard)
                .accessibilityIdentifier("agents.pause")
            }
        }
        .font(.callout)
        .labelStyle(.titleAndIcon)
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .platformGlass(in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents.banner")
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(agents.active) { agent in
                HStack(spacing: 10) {
                    AgentDot(agent: agent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(agent.name).font(.callout.weight(.medium))
                        Text(AgentActivity.line(for: agent, host: host))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(14)
        .platformGlass(in: .rect(cornerRadius: 22))
    }
}

/// The agent's colour with its initial.
struct AgentDot: View {
    let agent: AgentSummary
    var size: CGFloat = 26

    var body: some View {
        Text(agent.name.prefix(1).uppercased())
            .font(.system(size: size * 0.48, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(AgentColor.color(agent.color).gradient, in: .circle)
            .overlay(alignment: .bottomTrailing) {
                if agent.state == .working {
                    Circle()
                        .fill(.green)
                        .frame(width: size * 0.32, height: size * 0.32)
                        .overlay(Circle().stroke(.background, lineWidth: 1.5))
                        .offset(x: 1, y: 1)
                }
            }
            .accessibilityHidden(true)
    }
}

/// An agent asks to do something: what, from whom, and Deny, Allow and (for an app) Always.
/// The ring runs down to the moment it's denied by itself. With App Lock on, Always asks for
/// Face ID first, since it changes what the agent may do from then on.
struct AgentApprovalCard: View {
    let approval: AgentApproval
    let agent: AgentSummary?
    let secondsLeft: Int
    let onAllow: (_ always: Bool) -> Void
    let onDeny: () -> Void
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                if let agent { AgentDot(agent: agent, size: 30) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(approval.title)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = approval.detail {
                        Text(detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                CountdownRing(total: 120, startingAt: secondsLeft)
            }
            HStack(spacing: 8) {
                Button("Deny", role: .cancel, action: onDeny)
                    .buttonStyle(.onCard)
                    .accessibilityIdentifier("agents.deny")
                Spacer(minLength: 0)
                if approval.canRemember {
                    Button("Always") { Task { await always() } }
                        .buttonStyle(.onCard)
                        .disabled(confirming)
                        .accessibilityIdentifier("agents.always")
                }
                Button("Allow") { onAllow(false) }
                    .buttonStyle(.onCardProminent)
                    .accessibilityIdentifier("agents.allow")
            }
            .font(.callout.weight(.semibold))
        }
        .padding(14)
        .platformGlass(in: .rect(cornerRadius: 22))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityLabel("\(agent?.name ?? "An agent") asks: \(approval.title)")
        .onAppear {
            AccessibilityNotification.Announcement("\(agent?.name ?? "An agent") asks: \(approval.title)").post()
        }
    }

    private func always() async {
        guard UserDefaults.standard.bool(forKey: AppLock.settingKey) else { return onAllow(true) }
        confirming = true
        defer { confirming = false }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return onAllow(true) }
        let reason = "Always allow \(agent?.name ?? "this agent")"
        if (try? await OwnSystemPrompt.during({ try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) })) == true {
            onAllow(true)
        }
    }
}

/// A ring that empties as an approval's time runs out.
private struct CountdownRing: View {
    let total: Int
    let startingAt: Int
    @State private var start = Date.now

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = max(0, Double(startingAt) - context.date.timeIntervalSince(start))
            ZStack {
                Circle().stroke(.quaternary, lineWidth: 3)
                Circle()
                    .trim(from: 0, to: left / Double(max(total, 1)))
                    .stroke(.secondary, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 1), value: left)
            }
            .frame(width: 22, height: 22)
        }
        .onChange(of: startingAt) { start = .now }
        .accessibilityLabel("Time to answer")
        .accessibilityValue("\(startingAt) seconds")
    }
}

/// Where each busy agent's last action landed, as a ring in its colour with its initial over
/// the picture (only for the display being shown).
struct AgentPointers: View {
    let agents: AgentActivity
    let mapping: PointerMapping
    let displayID: UInt32?

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(agents.active.filter { $0.state == .working || $0.state == .waiting }) { agent in
                if let point = agent.point, point.displayID == displayID {
                    let at = mapping.viewPoint(forDisplayPoint: CGPoint(x: point.x, y: point.y))
                    ring(agent)
                        .position(at)
                        .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .animation(.snappy(duration: 0.3), value: agents.active.map { "\($0.id)\($0.point?.x ?? -1)\($0.point?.y ?? -1)\($0.state)" })
        .accessibilityHidden(true)
    }

    private func ring(_ agent: AgentSummary) -> some View {
        ZStack {
            Circle()
                .stroke(AgentColor.color(agent.color), lineWidth: 3)
                .frame(width: 34, height: 34)
            Text(agent.name.prefix(1).uppercased())
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(AgentColor.color(agent.color), in: .circle)
                .offset(x: 16, y: -16)
        }
        .shadow(color: .black.opacity(0.35), radius: 3)
    }
}
