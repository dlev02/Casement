import SwiftUI
import VantageCore

/// Enlarged Liquid Glass capsule holding macOS-style Close, Minimize, and Zoom/Full Screen buttons
/// in Direct Touch. Rendered above the remote screen while active and positioned by
/// `TrafficLightsLayout.placeBubble` so the opening fingertip never covers its targets.
struct TrafficLightsBubble: View {
    let state: TrafficLightsBubbleState
    let onAction: (WindowButtonAction) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: TrafficLightsLayout.buttonSpacing) {
            ForEach(state.orderedButtons, id: \.kind) { button in
                buttonView(for: button)
            }
        }
        .padding(.horizontal, TrafficLightsLayout.horizontalPadding)
        .padding(.vertical, TrafficLightsLayout.verticalPadding)
        .frame(width: state.size.width, height: state.size.height)
        .modifier(TrafficLightsGlassCapsule())
        .position(x: state.origin.x + state.size.width / 2, y: state.origin.y + state.size.height / 2)
        // While the opening finger is still down, `RemoteInteractionView` owns the slide gesture;
        // once lifted into tap-to-choose mode, the enlarged SwiftUI buttons take taps directly.
        .allowsHitTesting(!state.isTrackingSlide)
        .animation(reduceMotion ? .easeInOut(duration: 0.12) : .snappy(duration: 0.16), value: state.highlightedButton)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Window controls")
    }

    @ViewBuilder
    private func buttonView(for button: WindowButton) -> some View {
        let isHighlighted = state.highlightedButton == button.kind && button.enabled
        let isEnabled = button.enabled
        let label = Self.accessibilityLabel(for: button)
        let symbol = Self.symbolName(for: button)
        let tint = Self.color(for: button.kind)

        Button {
            guard isEnabled else { return }
            onAction(state.action(for: button.kind))
        } label: {
            ZStack {
                Circle()
                    .fill(isEnabled ? tint : Color.secondary.opacity(0.35))
                    .overlay {
                        if isHighlighted {
                            Circle()
                                .strokeBorder(.white, lineWidth: 2.5)
                        } else if isEnabled {
                            Circle()
                                .strokeBorder(.black.opacity(0.14), lineWidth: 0.75)
                        }
                    }
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(isEnabled ? Color.black.opacity(0.68) : Color.secondary.opacity(0.6))
            }
            .frame(width: TrafficLightsLayout.buttonDiameter, height: TrafficLightsLayout.buttonDiameter)
            .scaleEffect(!reduceMotion && isHighlighted ? 1.12 : 1.0)
            .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1.0 : 0.45)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isEnabled ? [] : .isButton)
        .accessibilityIdentifier("trafficLights.\(button.kind.rawValue)")
    }

    private static func symbolName(for button: WindowButton) -> String {
        switch button.kind {
        case .close: "xmark"
        case .minimize: "minus"
        case .zoom: button.isFullScreen == true ? "arrow.down.right.and.arrow.up.left" : "plus"
        }
    }

    private static func accessibilityLabel(for button: WindowButton) -> String {
        switch button.kind {
        case .close: "Close"
        case .minimize: "Minimize"
        case .zoom: button.isFullScreen == true ? "Exit Full Screen" : "Zoom"
        }
    }

    /// Standard macOS traffic-light colors, kept faithful so the enlarged bubble unmistakably
    /// mirrors the native buttons beneath the fingertip.
    private static func color(for kind: WindowButtonKind) -> Color {
        switch kind {
        case .close: Color(red: 1.0, green: 0.373, blue: 0.341)
        case .minimize: Color(red: 0.996, green: 0.737, blue: 0.180)
        case .zoom: Color(red: 0.157, green: 0.784, blue: 0.251)
        }
    }
}

private struct TrafficLightsGlassCapsule: ViewModifier {
    func body(content: Content) -> some View {
        #if os(visionOS)
        content.glassBackgroundEffect(in: .capsule)
        #else
        content.glassEffect(.regular, in: .capsule)
        #endif
    }
}
