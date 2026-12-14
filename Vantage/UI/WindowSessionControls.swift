#if os(macOS)
import SwiftUI

/// Let the remote app own its whole title bar. Reveal local actions at the
/// bottom edge, away from the remote document controls and browser tabs.
struct WindowSessionControls: ViewModifier {
    @Bindable var model: ScreenSessionModel
    let visible: Bool
    let fullScreen: Bool
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var nearEdge = false
    @State private var introducing = false

    func body(content: Content) -> some View {
        content
            .toolbarVisibility(visible ? .hidden : .automatic, for: .windowToolbar)
            .overlay(alignment: .bottom) {
                if visible && (introducing || nearEdge || voiceOver) {
                    controls.padding(.bottom, 12)
                }
            }
            .modifier(BottomEdgeHoverDetector(isActive: visible, introducing: introducing, nearEdge: $nearEdge))
            .task(id: visible) {
                nearEdge = false
                introducing = visible
                guard visible else { return }
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { introducing = false }
            }
    }

    private func symbol(_ name: String, _ label: String) -> some View {
        Image(systemName: name)
            .frame(width: 32, height: 32)
            .contentShape(.rect)
            .accessibilityLabel(label)
    }

    private var controls: some View {
        HStack(spacing: 4) {
            if !fullScreen {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                    Text(verbatim: model.device.name).lineLimit(1).truncationMode(.middle)
                }
                .font(.callout.weight(.medium))
                .frame(maxWidth: 130)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 6)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
                .help("Drag to move this window")
            }
            Toggle(isOn: $model.isViewOnly) {
                symbol("eye", "View Only").foregroundStyle(model.isViewOnly ? Color.accentColor : .primary)
            }
                .disabled(!model.session.mayControlWindow)
                .accessibilityIdentifier("session.mac.viewOnly")
                .help("View Only")
            Button { model.toggleMacAudio() } label: {
                symbol(model.isMacAudioOn ? "speaker.wave.2.fill" : "speaker.slash", "App Audio")
            }
            .disabled(!model.isMacAudioAvailable)
            .accessibilityIdentifier("session.mac.appAudio")
            .help("Play sound from this app, including its other windows")
            Button { model.isPickingFiles = true } label: { symbol(StripItem.sendFile.symbol, "Send Files") }
                .disabled(!model.canSendFiles)
                .help("Send Files")
            Divider().frame(height: 16).padding(.horizontal, 4)
            Button { model.disconnect() } label: {
                symbol(StripItem.disconnect.symbol, "Disconnect").foregroundStyle(.red)
            }
            .accessibilityIdentifier("session.toolbar.disconnect")
            .accessibilityLabel("Disconnect")
            .help("Disconnect and leave the remote window open")
        }
        .toggleStyle(.button)
        .buttonStyle(.plain)
        .font(.system(size: 16))
        .controlSize(.large)
        .labelStyle(.iconOnly)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassEffect(in: .capsule)
    }
}

/// Only installs `.onContinuousHover` while remote-window chrome is active so normal full-screen
/// desktop sessions pay zero SwiftUI hover overhead, and only writes `nearEdge` on transitions.
private struct BottomEdgeHoverDetector: ViewModifier {
    let isActive: Bool
    let introducing: Bool
    @Binding var nearEdge: Bool
    @State private var height: CGFloat = 0

    func body(content: Content) -> some View {
        if isActive {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                    if height != newHeight { height = newHeight }
                }
                .onContinuousHover { phase in
                    let next: Bool
                    switch phase {
                    case .active(let point):
                        next = height - point.y < (nearEdge || introducing ? 68 : 14)
                    case .ended:
                        next = false
                    }
                    if next != nearEdge { nearEdge = next }
                }
        } else {
            content
        }
    }
}
#endif
