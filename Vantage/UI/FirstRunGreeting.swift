import SwiftUI

/// Casement's mark drawn in SwiftUI: the C-shaped frame and its pane, which swings open on its
/// hinge as `openness` goes from 0 to 1. The geometry is the app icon's (`brand/layers/casement`,
/// a 1024 canvas); the colours are the icon's plum and lavender, lighter in dark mode.
struct CasementMark: View {
    var openness: CGFloat = 1
    /// Light spilling through the open window, behind the mark.
    var glows = false

    var body: some View {
        ZStack {
            if glows {
                EllipticalGradient(colors: [Color.casementPane.opacity(0.5 * min(openness, 1)), .clear],
                                   center: UnitPoint(x: 0.72, y: 0.5), startRadiusFraction: 0, endRadiusFraction: 0.5)
                    .scaleEffect(1.7)
                    .blur(radius: 12)
            }
            CasementFrameShape().fill(Color.casementFrame)
            CasementPaneShape(openness: openness).fill(Color.casementPane)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

/// The frame: a C with rounded outer corners, open on the right.
nonisolated struct CasementFrameShape: Shape {
    func path(in rect: CGRect) -> Path {
        let p = MarkSpace(rect)
        var path = Path()
        path.move(to: p(706, 200))
        path.addLine(to: p(298, 200))
        path.addQuadCurve(to: p(184, 314), control: p(184, 200))
        path.addLine(to: p(184, 710))
        path.addQuadCurve(to: p(298, 824), control: p(184, 824))
        path.addLine(to: p(706, 824))
        path.addLine(to: p(706, 696))
        path.addLine(to: p(338, 696))
        path.addQuadCurve(to: p(312, 670), control: p(312, 696))
        path.addLine(to: p(312, 354))
        path.addQuadCurve(to: p(338, 328), control: p(312, 328))
        path.addLine(to: p(706, 328))
        path.closeSubpath()
        return path
    }
}

/// The pane, hinged on its left edge. Closed it stands flat beside the frame; as it opens its far
/// edge recedes (shorter and closer to the hinge), which reads as a window swinging out.
nonisolated struct CasementPaneShape: Shape {
    var openness: CGFloat

    var animatableData: CGFloat {
        get { openness }
        set { openness = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let p = MarkSpace(rect)
        let t = min(max(openness, 0), 1.08) // a spring may overshoot a little
        let farX = 930 - 62 * t
        let inset = 110 * t
        var path = Path()
        path.move(to: p(738, 240))
        path.addLine(to: p(farX, 240 + inset))
        path.addLine(to: p(farX, 784 - inset))
        path.addLine(to: p(738, 784))
        path.closeSubpath()
        return path
    }
}

/// The icon's 1024-point canvas mapped into a square, centred on the mark rather than the canvas
/// (the mark sits a little right of the canvas's centre).
nonisolated private struct MarkSpace {
    let scale: CGFloat
    let origin: CGPoint

    init(_ rect: CGRect) {
        scale = min(rect.width, rect.height) / 760
        origin = CGPoint(x: rect.midX - 540 * scale, y: rect.midY - 512 * scale)
    }

    func callAsFunction(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: origin.x + x * scale, y: origin.y + y * scale)
    }
}

extension Color {
    /// The mark's frame: the icon's plum, lavender in dark mode.
    nonisolated static let casementFrame = Color.dynamic(light: (0.384, 0.204, 0.435), dark: (0.702, 0.573, 0.808))
    /// The mark's pane.
    nonisolated static let casementPane = Color.dynamic(light: (0.604, 0.463, 0.729), dark: (0.820, 0.710, 0.922))
    /// The icon's ground behind the mark (`brand/generate-icons.py`: #F3EDF5, #17121D).
    nonisolated static let casementIconBackground = Color.dynamic(light: (0.953, 0.929, 0.961), dark: (0.090, 0.071, 0.114))

    nonisolated static func dynamic(light: (Double, Double, Double), dark: (Double, Double, Double)) -> Color {
        #if os(macOS)
        Color(NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .vibrantDark]) == nil ? light : dark
            return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        })
        #else
        Color(UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        })
        #endif
    }
}

/// The first thing a new person sees: the frame appears, its pane swings open with light behind
/// it, and the name rises beneath. About two seconds, then it resolves into the welcome card (the
/// mark moves into the card's header). A tap anywhere skips it; under Reduce Motion it is still
/// and gives way after a moment.
struct OpeningGreeting: View {
    let markNamespace: Namespace.ID
    let onFinish: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var frameShown = false
    @State private var openness: CGFloat = 0
    @State private var nameShown = false

    var body: some View {
        VStack(spacing: 26) {
            CasementMark(openness: openness, glows: true)
                .matchedGeometryEffect(id: "mark", in: markNamespace)
                .frame(width: 150, height: 150)
                .scaleEffect(frameShown ? 1 : 0.88)
                .opacity(frameShown ? 1 : 0)
            Text("Casement")
                .font(.system(.largeTitle, design: .default, weight: .bold))
                .opacity(nameShown ? 1 : 0)
                .offset(y: nameShown ? 0 : 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .onTapGesture(perform: onFinish)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Casement")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Continues to the welcome")
        .accessibilityAction(.default, onFinish)
        .accessibilityIdentifier("firstRun.greeting")
        .task { await play() }
    }

    private func play() async {
        if reduceMotion {
            frameShown = true
            openness = 1
            nameShown = true
            try? await Task.sleep(for: .seconds(1.2))
        } else {
            withAnimation(.easeOut(duration: 0.45)) { frameShown = true }
            try? await Task.sleep(for: .seconds(0.3))
            withAnimation(.spring(duration: 0.95, bounce: 0.3)) { openness = 1 }
            try? await Task.sleep(for: .seconds(0.55))
            withAnimation(.easeOut(duration: 0.4)) { nameShown = true }
            try? await Task.sleep(for: .seconds(1.0))
        }
        guard !Task.isCancelled else { return }
        onFinish()
    }
}

/// Behind the first-launch flow: the system background with a faint wash of the mark's lavender
/// from the top, Casement's own rather than a stock gradient.
struct FirstRunBackdrop: View {
    var body: some View {
        ZStack {
            #if os(macOS)
            Color(nsColor: .windowBackgroundColor)
            #elseif os(visionOS)
            Color.clear
            #else
            Color(uiColor: .systemBackground)
            #endif
            LinearGradient(colors: [Color.casementPane.opacity(0.16), .clear], startPoint: .top, endPoint: .center)
        }
        .ignoresSafeArea()
    }
}

#Preview("Greeting") {
    @Previewable @Namespace var namespace
    OpeningGreeting(markNamespace: namespace) {}
        .background(FirstRunBackdrop())
}
