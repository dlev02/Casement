import SwiftUI

/// Log In with Screen Sharing from the device list: what's happening, then Connect once Casement
/// Host answers (it clears itself a while later).
struct LogInStatusBadge: View {
    let progress: ScreenSharingLogIn.Progress
    let onConnect: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                LogInStatusIcon(phase: progress.phase)
                Text(LogInStatusText.line(for: progress))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            if progress.phase == .ready {
                Button("Connect", action: onConnect)
                    .buttonStyle(.onCardProminent)
                    .prominentFill()
                    .controlSize(.small)
                    .buttonBorderShape(.capsule)
            }
            if !progress.phase.isBusy { // never halfway through typing the password
                Button("Dismiss", systemImage: "xmark", action: onDismiss)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Dismiss")
            }
        }
        .font(.callout)
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .platformGlass(in: .rect(cornerRadius: 22))
        .frame(maxWidth: 560)
        .padding(.horizontal)
        .haptic(trigger: progress.phase) { _, phase in
            switch phase {
            case .ready: .success
            case .failed, .notAnswering: .warning
            default: nil
            }
        }
    }
}

/// The same progress on a session's connecting screen, under "Reconnecting…".
struct LogInProgressLine: View {
    let progress: ScreenSharingLogIn.Progress

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // The screen's own spinner already says something is under way.
            if !progress.phase.isBusy { LogInStatusIcon(phase: progress.phase) }
            Text(LogInStatusText.line(for: progress))
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .multilineTextAlignment(.leading)
        .accessibilityElement(children: .combine)
        .announcing(LogInStatusText.line(for: progress))
    }
}

private struct LogInStatusIcon: View {
    let phase: ScreenSharingLogIn.Phase

    var body: some View {
        switch phase {
        case .typing, .waiting:
            ProgressView().controlSize(.small)
        case .ready:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
        case .notAnswering, .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
        }
    }
}

enum LogInStatusText {
    static func line(for progress: ScreenSharingLogIn.Progress) -> String {
        switch progress.phase {
        case .typing: "Typing your password on \(progress.name)…"
        case .waiting: "Logging in to \(progress.name)…"
        case .ready: progress.fromSession ? "Connecting…" : "\(progress.name) is ready"
        case .notAnswering: "\(progress.name) hasn't answered. If it logged in, check that Casement Host is set to open at login."
        case .failed(let message): message
        }
    }
}

extension View {
    /// "Type the password at ⟨home address⟩?" for a Log In started here (`fromSession`), when the
    /// Mac didn't answer over Tailscale: the home address is a plain local one, so the person decides.
    func logInHomeAddressQuestion(fromSession: Bool) -> some View {
        modifier(LogInHomeAddressQuestion(fromSession: fromSession))
    }
}

private struct LogInHomeAddressQuestion: ViewModifier {
    let fromSession: Bool
    private let logIn = ScreenSharingLogIn.shared

    private var question: ScreenSharingLogIn.HomeAddressQuestion? {
        logIn.homeAddressQuestion.flatMap { $0.fromSession == fromSession ? $0 : nil }
    }

    func body(content: Content) -> some View {
        content.confirmationDialog(
            question.map { "Type the password at \(ScreenSharingPassword.homeAddress(of: $0.device) ?? "its home address")?" } ?? "",
            isPresented: Binding(get: { question != nil }, set: { if !$0 { logIn.homeAddressQuestion = nil } }),
            titleVisibility: .visible,
            presenting: question
        ) { question in
            Button("Type Password") {
                logIn.homeAddressQuestion = nil
                logIn.start(question.device, fromSession: fromSession, confirmed: true, atHomeAddress: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: { question in
            Text("“\(question.device.name)” didn't answer over Tailscale. Its home network address is a plain local address: away from home, whatever answers there would receive the password. Continue only on your home network or through your Tailscale subnet router.")
        }
    }
}
