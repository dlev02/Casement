#if os(iOS)
import SwiftUI

/// Small animated pictures that show what a choice in Settings → Controls does, in place of a
/// paragraph: a phone whose screen is the computer's, with a finger and the computer's pointer.
/// Drawn in one `Canvas` per picture on a `TimelineView` that runs at 30 fps only while the row is
/// on screen and the app is active; Reduce Motion shows one still frame that tells the same story.
enum ControlPicture: Hashable {
    case directTouch, trackpad, holdToDrag, holdForSecondaryClick

    /// One loop, in seconds.
    fileprivate var period: Double {
        switch self {
        case .directTouch: 3.6
        case .trackpad: 4
        case .holdToDrag, .holdForSecondaryClick: 3.4
        }
    }

    /// The moment a still shows, as a fraction of the loop.
    fileprivate var stillPhase: Double {
        switch self {
        case .directTouch: 0.45
        case .trackpad: 0.5
        case .holdToDrag: 0.62
        case .holdForSecondaryClick: 0.62
        }
    }
}

/// The picture, sized like a small phone.
struct ControlPictureView: View {
    let picture: ControlPicture
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    static let size = CGSize(width: 64, height: 124)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || scenePhase != .active)) { timeline in
            Canvas { context, size in
                let phase = reduceMotion ? picture.stillPhase
                    : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: picture.period) / picture.period
                PictureRenderer(picture: picture, phase: phase, size: size, dark: colorScheme == .dark).draw(in: &context)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .accessibilityHidden(true)
    }
}

/// Two or more choices shown as pictures side by side, chosen like the system's Light and Dark
/// appearance: the picture, its name, and a round check under it.
struct PictureChoice<Value: Hashable>: View {
    struct Option: Identifiable {
        let value: Value
        let picture: ControlPicture
        let title: LocalizedStringKey
        /// What the picture shows, for VoiceOver.
        let accessibilityDescription: LocalizedStringKey
        var id: Value { value }
    }

    @Binding var selection: Value
    let options: [Option]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(options) { option in
                let selected = option.value == selection
                Button {
                    selection = option.value
                } label: {
                    VStack(spacing: 8) {
                        ControlPictureView(picture: option.picture)
                        Text(option.title)
                            .font(.subheadline)
                            .foregroundStyle(selected ? .primary : .secondary)
                            .multilineTextAlignment(.center)
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(option.title)
                .accessibilityHint(option.accessibilityDescription)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(.vertical, 8)
        .animation(.snappy(duration: 0.2), value: selection)
    }
}

/// A speed slider with a tortoise at the slow end and a hare at the fast end, its name above it.
struct SpeedSlider: View {
    let title: LocalizedStringKey
    @Binding var value: Double
    let range: ClosedRange<Double>
    /// What VoiceOver reads as the value.
    let spokenValue: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            // No step: a stepped slider draws its stops as ticks under the track.
            Slider(value: $value, in: range) {
                Text(title)
            } minimumValueLabel: {
                Image(systemName: "tortoise.fill").foregroundStyle(.secondary).accessibilityHidden(true)
            } maximumValueLabel: {
                Image(systemName: "hare.fill").foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .accessibilityValue(spokenValue)
        }
        .padding(.vertical, 2)
    }
}

// MARK: Drawing

/// Draws one frame of a picture. Everything is in unit coordinates of the phone's screen, so the
/// pictures scale with their frame.
private struct PictureRenderer {
    let picture: ControlPicture
    let phase: Double
    let size: CGSize
    let dark: Bool

    private var phone: CGRect { CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1) }
    private var screen: CGRect { phone.insetBy(dx: 3.5, dy: 3.5) }

    func draw(in context: inout GraphicsContext) {
        drawPhone(in: &context)
        var screenContext = context
        screenContext.clip(to: Path(roundedRect: screen, cornerRadius: 10, style: .continuous))
        drawDesktop(in: &screenContext)
        switch picture {
        case .directTouch: drawDirectTouch(in: &screenContext)
        case .trackpad: drawTrackpad(in: &screenContext)
        case .holdToDrag: drawHoldToDrag(in: &screenContext)
        case .holdForSecondaryClick: drawSecondaryClick(in: &screenContext)
        }
    }

    // MARK: Frame and desktop

    private func drawPhone(in context: inout GraphicsContext) {
        let body = Path(roundedRect: phone, cornerRadius: 13, style: .continuous)
        context.fill(body, with: .color(dark ? Color(white: 0.16) : Color(white: 0.12)))
        context.stroke(body, with: .color(.primary.opacity(0.25)), lineWidth: 1)
    }

    private func drawDesktop(in context: inout GraphicsContext) {
        context.fill(Path(screen), with: .linearGradient(
            Gradient(colors: [Color.accentColor.opacity(0.55), Color.accentColor.opacity(0.22)]),
            startPoint: CGPoint(x: screen.minX, y: screen.minY), endPoint: CGPoint(x: screen.maxX, y: screen.maxY)))
        // The computer's menu bar and one window.
        context.fill(Path(CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: 5)), with: .color(.white.opacity(0.55)))
        let window = rect(x: 0.14, y: 0.13, width: 0.62, height: 0.3)
        context.fill(Path(roundedRect: window, cornerRadius: 2.5), with: .color(.white.opacity(0.92)))
        for (index, color) in [Color.red, .yellow, .green].enumerated() {
            let dot = CGRect(x: window.minX + 3 + CGFloat(index) * 4, y: window.minY + 2.5, width: 2.4, height: 2.4)
            context.fill(Path(ellipseIn: dot), with: .color(color.opacity(0.85)))
        }
        for line in 0..<3 {
            let width = window.width * [0.7, 0.55, 0.62][line]
            context.fill(Path(CGRect(x: window.minX + 3, y: window.minY + 9 + CGFloat(line) * 5, width: width - 6, height: 1.5)),
                         with: .color(.black.opacity(0.18)))
        }
    }

    // MARK: Pictures

    /// The finger taps three places; each time the pointer is simply there.
    private func drawDirectTouch(in context: inout GraphicsContext) {
        let targets = [CGPoint(x: 0.36, y: 0.3), CGPoint(x: 0.68, y: 0.56), CGPoint(x: 0.32, y: 0.74)]
        let count = Double(targets.count)
        let index = min(Int(phase * count), targets.count - 1)
        let local = phase * count - Double(index)
        let target = targets[index]
        let previous = targets[(index + targets.count - 1) % targets.count]
        drawPointer(at: local > 0.32 ? target : previous, in: &context)
        let fingerIn = ramp(local, 0.12, 0.25), fingerOut = 1 - ramp(local, 0.55, 0.7)
        drawFinger(at: target, opacity: min(fingerIn, fingerOut), pressed: local > 0.28 && local < 0.5, in: &context)
        drawRipple(at: target, progress: ramp(local, 0.3, 0.6), in: &context)
    }

    /// The finger slides on the lower part of the screen; the pointer moves the same way from
    /// wherever it was, there and back on alternate halves.
    private func drawTrackpad(in context: inout GraphicsContext) {
        let pointerA = CGPoint(x: 0.3, y: 0.28), pointerB = CGPoint(x: 0.66, y: 0.42)
        let fingerA = CGPoint(x: 0.34, y: 0.7), fingerB = CGPoint(x: 0.7, y: 0.84)
        let half = phase < 0.5 ? phase * 2 : (phase - 0.5) * 2
        let forward = phase < 0.5
        let move = ease(ramp(half, 0.18, 0.72))
        let along = forward ? move : 1 - move
        let pointer = mix(pointerA, pointerB, along)
        let finger = mix(fingerA, fingerB, along)
        let visible = min(ramp(half, 0.05, 0.16), 1 - ramp(half, 0.78, 0.9))
        drawPointer(at: pointer, in: &context)
        // Where the finger travels, faintly.
        var trail = Path()
        trail.move(to: point(mix(fingerA, fingerB, forward ? 0 : 1)))
        trail.addLine(to: point(finger))
        context.stroke(trail, with: .color(.white.opacity(0.45 * visible)), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [2, 3]))
        drawFinger(at: finger, opacity: visible, pressed: true, in: &context)
    }

    /// The finger holds on a file until it's picked up, then carries it to a folder.
    private func drawHoldToDrag(in context: inout GraphicsContext) {
        let start = CGPoint(x: 0.3, y: 0.62), end = CGPoint(x: 0.7, y: 0.78)
        let carry = ease(ramp(phase, 0.42, 0.74))
        let at = mix(start, end, carry)
        let dropped = ramp(phase, 0.8, 0.9)
        drawFolder(at: end, highlighted: carry > 0.85 && dropped < 1, in: &context)
        drawFile(at: at, lifted: phase > 0.4 && phase < 0.8, opacity: 1 - dropped, in: &context)
        drawPointer(at: CGPoint(x: at.x + 0.02, y: at.y - 0.02), in: &context)
        let visible = min(ramp(phase, 0.06, 0.16), 1 - ramp(phase, 0.76, 0.86))
        drawFinger(at: at, opacity: visible, pressed: true, in: &context)
        drawHoldRing(at: at, progress: ramp(phase, 0.16, 0.4), opacity: visible * (phase < 0.42 ? 1 : 0), in: &context)
    }

    /// The finger holds still; the computer's menu for that spot opens beside the pointer.
    private func drawSecondaryClick(in context: inout GraphicsContext) {
        let at = CGPoint(x: 0.34, y: 0.6)
        drawPointer(at: CGPoint(x: at.x + 0.02, y: at.y - 0.02), in: &context)
        let menu = ease(ramp(phase, 0.4, 0.5)) * (1 - ramp(phase, 0.86, 0.96))
        if menu > 0 {
            let frame = rect(x: at.x + 0.16, y: at.y + 0.01, width: 0.46, height: 0.24)
            var menuContext = context
            menuContext.opacity = menu
            menuContext.translateBy(x: frame.minX, y: frame.minY)
            menuContext.scaleBy(x: 0.85 + 0.15 * menu, y: 0.85 + 0.15 * menu)
            let local = CGRect(origin: .zero, size: frame.size)
            menuContext.fill(Path(roundedRect: local, cornerRadius: 3), with: .color(.white.opacity(0.96)))
            for row in 0..<4 {
                let y = 3 + CGFloat(row) * (local.height - 6) / 4
                if row == 1 {
                    menuContext.fill(Path(roundedRect: CGRect(x: 2, y: y - 0.5, width: local.width - 4, height: (local.height - 6) / 4),
                                          cornerRadius: 1.5), with: .color(Color.accentColor.opacity(0.85)))
                }
                menuContext.fill(Path(CGRect(x: 4, y: y + 2, width: local.width * [0.6, 0.5, 0.7, 0.45][row], height: 1.5)),
                                 with: .color(row == 1 ? .white : .black.opacity(0.3)))
            }
        }
        let visible = min(ramp(phase, 0.06, 0.16), 1 - ramp(phase, 0.62, 0.72))
        drawFinger(at: at, opacity: visible, pressed: true, in: &context)
        drawHoldRing(at: at, progress: ramp(phase, 0.16, 0.4), opacity: visible * (phase < 0.42 ? 1 : 0), in: &context)
    }

    // MARK: Pieces

    /// The computer's arrow, tip at `unit`.
    private func drawPointer(at unit: CGPoint, in context: inout GraphicsContext) {
        let tip = point(unit)
        var arrow = Path()
        arrow.move(to: tip)
        arrow.addLine(to: CGPoint(x: tip.x, y: tip.y + 10))
        arrow.addLine(to: CGPoint(x: tip.x + 2.6, y: tip.y + 7.6))
        arrow.addLine(to: CGPoint(x: tip.x + 4.6, y: tip.y + 11.6))
        arrow.addLine(to: CGPoint(x: tip.x + 6, y: tip.y + 10.9))
        arrow.addLine(to: CGPoint(x: tip.x + 4, y: tip.y + 7))
        arrow.addLine(to: CGPoint(x: tip.x + 7.4, y: tip.y + 7))
        arrow.closeSubpath()
        context.stroke(arrow, with: .color(.white), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
        context.fill(arrow, with: .color(.black))
    }

    private func drawFinger(at unit: CGPoint, opacity: Double, pressed: Bool, in context: inout GraphicsContext) {
        guard opacity > 0 else { return }
        let radius: CGFloat = pressed ? 7 : 8
        let center = point(unit)
        let circle = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        context.fill(circle, with: .color(.white.opacity(0.55 * opacity)))
        context.stroke(circle, with: .color(.white.opacity(0.9 * opacity)), lineWidth: 1)
    }

    private func drawRipple(at unit: CGPoint, progress: Double, in context: inout GraphicsContext) {
        guard progress > 0, progress < 1 else { return }
        let radius = 6 + 10 * progress
        let center = point(unit)
        let ring = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        context.stroke(ring, with: .color(.white.opacity(0.8 * (1 - progress))), lineWidth: 1.2)
    }

    /// Fills around the finger while it's held, the way a hold is timed.
    private func drawHoldRing(at unit: CGPoint, progress: Double, opacity: Double, in context: inout GraphicsContext) {
        guard progress > 0, opacity > 0 else { return }
        let center = point(unit)
        var arc = Path()
        arc.addArc(center: center, radius: 10.5, startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * progress), clockwise: false)
        context.stroke(arc, with: .color(.white.opacity(opacity)), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
    }

    private func drawFile(at unit: CGPoint, lifted: Bool, opacity: Double, in context: inout GraphicsContext) {
        guard opacity > 0 else { return }
        let center = point(unit)
        let scale: CGFloat = lifted ? 1.12 : 1
        let file = CGRect(x: center.x - 5 * scale, y: center.y - 7 * scale, width: 10 * scale, height: 13 * scale)
        var layer = context
        layer.opacity = opacity
        if lifted { layer.addFilter(.shadow(color: .black.opacity(0.3), radius: 2, y: 1)) }
        layer.fill(Path(roundedRect: file, cornerRadius: 1.5), with: .color(.white))
        for line in 0..<3 {
            layer.fill(Path(CGRect(x: file.minX + 2, y: file.minY + 3 + CGFloat(line) * 3, width: file.width - 4, height: 1)),
                       with: .color(.black.opacity(0.25)))
        }
    }

    private func drawFolder(at unit: CGPoint, highlighted: Bool, in context: inout GraphicsContext) {
        let center = point(unit)
        let body = CGRect(x: center.x - 9, y: center.y - 6, width: 18, height: 13)
        let tab = CGRect(x: body.minX, y: body.minY - 2.5, width: 8, height: 4)
        let color = highlighted ? Color.white : Color.cyan
        context.fill(Path(roundedRect: tab, cornerRadius: 1.2), with: .color(color.opacity(0.85)))
        context.fill(Path(roundedRect: body, cornerRadius: 2), with: .color(color))
    }

    // MARK: Geometry

    private func point(_ unit: CGPoint) -> CGPoint {
        CGPoint(x: screen.minX + unit.x * screen.width, y: screen.minY + unit.y * screen.height)
    }

    private func rect(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
        CGRect(x: screen.minX + x * screen.width, y: screen.minY + y * screen.height, width: width * screen.width, height: height * screen.height)
    }

    private func mix(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
        CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
    }

    /// 0 before `start`, 1 after `end`, straight between.
    private func ramp(_ value: Double, _ start: Double, _ end: Double) -> Double {
        min(max((value - start) / (end - start), 0), 1)
    }

    private func ease(_ t: Double) -> Double { t * t * (3 - 2 * t) }
}
#endif
