#if os(iOS)
import SwiftUI
import VantageCore

/// Floating Liquid Glass bar at the bottom of the screen while Prompt Loupe or manual area zoom
/// is active. Hides the main control strip and status banner so the magnified prompt stays clear.
struct PromptLoupeBar: View {
    @Bindable var model: ScreenSessionModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var showsPasswordActions: Bool {
        guard !model.promptLoupe.isManualZoom,
              let prompt = model.promptLoupe.activePrompt,
              prompt.acceptsPassword,
              model.session.hostStatus?.isSecureInputActive == true,
              model.session.hostStatus?.isScreenLocked != true else {
            return false
        }
        return true
    }

    private var fillSymbol: String {
        if let biometry = PasswordConfirmation.willAsk ? PasswordConfirmation.biometryName : nil {
            if biometry.contains("Face") { return "faceid" }
            if biometry.contains("Touch") { return "touchid" }
            if biometry.contains("Optic") { return "opticid" }
        }
        return "key.fill"
    }

    var body: some View {
        let vertical = dynamicTypeSize.isAccessibilitySize
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        let shape: AnyShape = vertical
            ? AnyShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            : AnyShape(Capsule())
        Group {
            if vertical {
                layout { controls() }
            } else {
                // An upright iPhone has no room for every label beside both password buttons.
                ViewThatFits(in: .horizontal) {
                    layout { controls() }
                    layout { controls(hasShortZoomOut: true) }
                    layout { controls(hasShortZoomOut: true, showsCount: false) }
                }
                .lineLimit(1)
            }
        }
        .padding(.horizontal, vertical ? 14 : 10)
        .padding(.vertical, vertical ? 12 : 7)
        .glassEffect(.regular.interactive(), in: shape)
        .environment(\.colorScheme, .dark) // white labels stay readable over a white window
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.25), value: model.screenSharingTyping)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.loupe.bar")
    }

    @ViewBuilder private func controls(hasShortZoomOut: Bool = false, showsCount: Bool = true) -> some View {
        let count = model.promptLoupe.totalCount
        if showsCount, count > 1, model.promptLoupe.isZoomed {
            Text(count == 1 ? "1 prompt" : "\(count) prompts")
                .font(.caption.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(.primary.opacity(0.1), in: .capsule)
        }

        if showsPasswordActions {
            if let typing = model.screenSharingTyping {
                typingProgress(typing)
            } else {
                Button {
                    model.typePassword(pressReturnOverride: false, fromLoupe: true)
                } label: {
                    Label("Fill Password", systemImage: fillSymbol)
                }
                .font(.callout.weight(.semibold))
                .buttonStyle(.onCardProminent)
                .prominentFill()
                .accessibilityIdentifier("session.loupe.fillPassword")

                Button("Fill & Return") {
                    model.typePassword(pressReturnOverride: true, fromLoupe: true)
                }
                .font(.callout.weight(.medium))
                .buttonStyle(.onCard)
                .accessibilityIdentifier("session.loupe.fillAndReturn")
            }
        } else {
            Label(model.promptLoupe.isManualZoom ? "Zoomed" : "Prompt", systemImage: "plus.magnifyingglass")
                .font(.callout.weight(.medium))
                .padding(.leading, dynamicTypeSize.isAccessibilitySize ? 0 : 4)
        }

        Button {
            model.dismissPromptLoupe()
        } label: {
            if hasShortZoomOut {
                Image(systemName: "minus.magnifyingglass")
            } else {
                Text("Zoom Out")
            }
        }
        .font(.callout.weight(.semibold))
        .buttonStyle(.onCard)
        .accessibilityLabel("Zoom Out")
        .accessibilityIdentifier("session.loupe.done")
    }

    private func typingProgress(_ state: ScreenSharingTypingState) -> some View {
        HStack(spacing: 6) {
            if state == .typing {
                ProgressView().controlSize(.small)
                Text("Typing password…")
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text("Password sent")
            }
        }
        .font(.callout.weight(.semibold))
        .padding(.horizontal, 8)
    }
}

/// Subtle top glass pill offering one-tap focus when a non-password permission prompt is visible
/// and the loupe is not currently zoomed in.
struct PromptFocusPill: View {
    let totalCount: Int
    let onFocus: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.shield.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(totalCount > 1 ? "Permission Prompts (\(totalCount))" : "Permission Prompt")
                .font(.callout.weight(.medium))
            Button("Focus", action: onFocus)
                .font(.callout.weight(.semibold))
                .buttonStyle(.onCardProminent)
                .prominentFill()
                .controlSize(.small)
                .accessibilityIdentifier("session.loupe.focus")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.loupe.pill")
    }
}

/// Top targeting banner while the person taps where to zoom.
struct ManualFocusBanner: View {
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "scope")
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text("Tap where to zoom")
                .font(.callout.weight(.medium))
            Button("Cancel", action: onCancel)
                .font(.callout.weight(.semibold))
                .buttonStyle(.onCard)
                .controlSize(.small)
                .accessibilityIdentifier("session.manualFocus.cancel")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.manualFocus.banner")
    }
}

/// Dark glass card shown in App Mode when the targeted app has no open window or isn't installed.
struct AppModeStatusCard: View {
    let appName: String
    let deviceName: String
    let state: AppFocusState
    let onReopen: () -> Void
    let onFullDesktop: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: state == .notInstalled ? "app.dashed" : "macwindow.badge.plus")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            Text(state == .notInstalled
                 ? "\(appName) isn’t installed on \(deviceName)"
                 : "\(appName) has no open window")
                .font(.headline)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            let buttons = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 10))
                : AnyLayout(HStackLayout(spacing: 12))
            buttons {
                if state == .noWindow {
                    Button("Reopen", action: onReopen)
                        .buttonStyle(.onCardProminent)
                        .prominentFill()
                        .accessibilityIdentifier("session.appMode.reopen")
                }
                Button("Full Desktop", action: onFullDesktop)
                    .buttonStyle(.onCard)
                    .accessibilityIdentifier("session.appMode.fullDesktop")
            }
        }
        .padding(24)
        .frame(maxWidth: 360)
        .glassEffect(.regular, in: .rect(cornerRadius: 24, style: .continuous))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.appMode.statusCard")
    }
}
#endif
