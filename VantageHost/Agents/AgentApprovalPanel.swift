import AppKit
import Synchronization
import SwiftUI
import VantageCore

/// An agent's colour (0–7), the same on the Mac and the device.
enum AgentPalette {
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

    static func symbol(_ kind: AgentKind) -> String {
        switch kind {
        case .claudeCode: "sparkle"
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .cursor: "cursorarrow.motionlines"
        case .antigravity: "arrow.up.circle"
        case .other: "cpu"
        }
    }
}

/// Approvals on the Mac: a floating panel under the menu bar that never takes focus from the
/// person (non-activating), one card per approval with Deny, Allow Once and Always Allow. Agents
/// can't answer it: its windows belong to Casement Host, which is on every agent's Never list, and
/// acting is refused while it's up.
@MainActor
final class AgentApprovalPanel {
    static let shared = AgentApprovalPanel()
    private var panel: NSPanel?
    private let model = Model()

    @Observable @MainActor
    final class Model {
        var approvals: [AgentPendingApproval] = []
        var onAnswer: ((String, AgentApprovalAnswer) -> Void)?
    }

    nonisolated private static let showing = Mutex(false)
    nonisolated static var isShowing: Bool { showing.withLock { $0 } }

    func update(_ approvals: [AgentPendingApproval], onAnswer: @escaping (String, AgentApprovalAnswer) -> Void) {
        model.onAnswer = onAnswer
        guard approvals != model.approvals else { return }
        withAnimation(.snappy(duration: 0.25)) { model.approvals = approvals }
        if approvals.isEmpty {
            panel?.orderOut(nil)
            Self.showing.withLock { $0 = false }
            return
        }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        place(panel)
        panel.orderFrontRegardless()
        Self.showing.withLock { $0 = true }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 140),
                            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = NSHostingView(rootView: AgentApprovalStack(model: model))
        panel.setAccessibilityLabel("Agent approvals")
        return panel
    }

    private func place(_ panel: NSPanel) {
        guard let screen = NSScreen.main, let content = panel.contentView else { return }
        let size = content.fittingSize
        let visible = screen.visibleFrame
        panel.setFrame(NSRect(x: visible.maxX - size.width - 12, y: visible.maxY - size.height - 8, width: size.width, height: size.height), display: true)
    }
}

private struct AgentApprovalStack: View {
    let model: AgentApprovalPanel.Model

    var body: some View {
        VStack(spacing: 8) {
            ForEach(model.approvals) { approval in
                AgentApprovalCard(approval: approval) { model.onAnswer?(approval.id, $0) }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(10)
        .frame(width: 360)
    }
}

/// One approval: the agent, what it wants, and the three answers.
struct AgentApprovalCard: View {
    let approval: AgentPendingApproval
    var compact = false
    let onAnswer: (AgentApprovalAnswer) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                icon
                VStack(alignment: .leading, spacing: 2) {
                    Text(approval.title)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(approval.detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Text(timerInterval: Date.now...max(approval.expiresAt, .now), countsDown: true)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("Denied automatically when this runs out")
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Deny", role: .cancel) { onAnswer(.deny) }
                if approval.canRemember {
                    Button("Always Allow") { onAnswer(.always) }
                }
                Button("Allow Once") { onAnswer(.allowOnce) }
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(compact ? .small : .regular)
        }
        .padding(14)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(approval.agentName): \(approval.title)")
    }

    @ViewBuilder private var icon: some View {
        if let bundleID = approval.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false)))
                .resizable()
                .frame(width: 32, height: 32)
                .overlay(alignment: .bottomTrailing) { dot }
                .accessibilityHidden(true)
        } else {
            Image(systemName: "hand.raised.fill")
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(AgentPalette.color(approval.color).gradient, in: .rect(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
        }
    }

    private var dot: some View {
        Circle()
            .fill(AgentPalette.color(approval.color))
            .frame(width: 11, height: 11)
            .overlay(Circle().stroke(.background, lineWidth: 2))
            .offset(x: 3, y: 3)
    }
}

/// While an agent holds the Mac's pointer: a border in its colour around the main display and a
/// capsule naming it, in one click-through window that's never captured for agents and goes half
/// a second after the borrow ends.
@MainActor
final class AgentLeaseOverlay {
    static let shared = AgentLeaseOverlay()
    /// So `MacAgentDesktop.app(at:)` looks through it.
    nonisolated static let windowNumbers = Mutex<Set<Int>>([])
    private var window: NSWindow?
    private var hide: Task<Void, Never>?

    func show(agentName: String?, color: Int) {
        hide?.cancel()
        guard let agentName else {
            hide = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                self?.window?.orderOut(nil)
            }
            return
        }
        guard let screen = NSScreen.main else { return }
        let window = self.window ?? NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.contentView = NSHostingView(rootView: LeaseBorder(name: agentName, color: AgentPalette.color(color)))
        window.setFrame(screen.frame, display: true)
        window.orderFrontRegardless()
        self.window = window
        Self.windowNumbers.withLock { $0 = [window.windowNumber] }
    }

    private struct LeaseBorder: View {
        let name: String
        let color: Color

        var body: some View {
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(color, lineWidth: 3)
                Text("\(name) is using the pointer")
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .glassEffect(.regular.tint(color.opacity(0.35)), in: .capsule)
                    .padding(.top, 34)
            }
            .ignoresSafeArea()
        }
    }
}
