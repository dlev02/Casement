import SwiftUI

// Small drawn pictures that explain a setting in place of a paragraph: Curtain, Fit Display and
// Virtual Display, typing a saved password, the computer's sound, pairing and the clipboard. They
// share one illustration language with the touch pictures in `ControlPictures.swift`: a dark
// device frame, the computer's desktop as an accent-coloured wash with a menu bar (a taskbar on a
// PC) and one white window, and the computer's black arrow. Every picture is one `Canvas` on a
// `TimelineView` that runs at 30 fps only while it is on screen, the app is active and it has
// something to show moving; Reduce Motion, and a setting that is off, show one still frame.

/// Draws one frame of a picture at `phase` (0 to 1 through the loop).
typealias PictureDrawing = (inout GraphicsContext, CGSize, Double, PictureInk) -> Void

/// The shared timeline and canvas behind every explanatory picture.
struct PictureCanvas: View {
    /// One loop, in seconds.
    let period: Double
    /// The frame a still shows (Reduce Motion, or nothing moving), as a fraction of the loop.
    let stillPhase: Double
    /// Whether the picture has anything moving right now (a switch that is off shows a still).
    var animates = true
    let draw: PictureDrawing

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    /// Scrolled away, the timeline stops; a `List` also drops rows that are far off screen.
    @State private var isVisible = true

    var body: some View {
        let still = reduceMotion || !animates
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: still || !isVisible || scenePhase != .active)) { timeline in
            Canvas { context, size in
                let phase = still ? stillPhase
                    : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
                draw(&context, size, phase, PictureInk(dark: colorScheme == .dark))
            }
        }
        .onScrollVisibilityChange(threshold: 0.05) { isVisible = $0 }
    }
}

/// What this device is, as the pictures draw it.
enum PictureDevice {
    case phone, pad, mac, vision

    static var this: PictureDevice {
        #if os(macOS)
        .mac
        #elseif os(visionOS)
        .vision
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? .pad : .phone
        #endif
    }

    /// The device's outline size at the pictures' standard scale.
    var size: CGSize {
        switch self {
        case .phone: CGSize(width: 40, height: 78)
        case .pad: CGSize(width: 78, height: 58)
        case .mac: CGSize(width: 86, height: 58)
        case .vision: CGSize(width: 80, height: 58)
        }
    }
}

/// The pieces every picture is drawn from, so a phone, a Mac or a pointer looks the same in all of
/// them. Coordinates are points in the canvas.
struct PictureInk {
    let dark: Bool

    var bezel: Color { dark ? Color(white: 0.16) : Color(white: 0.12) }
    var outline: Color { .primary.opacity(0.25) }
    /// A Mac's base, a PC's stand.
    var metal: Color { dark ? Color(white: 0.42) : Color(white: 0.74) }
    var faint: Color { .primary.opacity(dark ? 0.32 : 0.22) }

    // MARK: Screens

    /// The computer's desktop filling `screen`: the accent wash, a menu bar (a taskbar on a PC) and
    /// one window. `window` is in fractions of the screen.
    func desktop(_ screen: CGRect, pc: Bool = false, window: CGRect = CGRect(x: 0.14, y: 0.13, width: 0.62, height: 0.3),
                 in context: inout GraphicsContext) {
        context.fill(Path(screen), with: .linearGradient(
            Gradient(colors: [Color.accentColor.opacity(0.55), Color.accentColor.opacity(0.22)]),
            startPoint: CGPoint(x: screen.minX, y: screen.minY), endPoint: CGPoint(x: screen.maxX, y: screen.maxY)))
        let bar = max(3, min(5, screen.height * 0.07))
        let barRect = pc ? CGRect(x: screen.minX, y: screen.maxY - bar, width: screen.width, height: bar)
            : CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: bar)
        context.fill(Path(barRect), with: .color(.white.opacity(0.55)))
        let frame = CGRect(x: screen.minX + window.minX * screen.width, y: screen.minY + window.minY * screen.height,
                           width: window.width * screen.width, height: window.height * screen.height)
        context.fill(Path(roundedRect: frame, cornerRadius: 2.5), with: .color(.white.opacity(0.92)))
        guard frame.width > 14, frame.height > 10 else { return }
        if pc {
            // A Windows window: minimise, maximise and close on the right, in grey.
            for index in 0..<3 {
                let mark = CGRect(x: frame.maxX - 5 - CGFloat(index) * 4.5, y: frame.minY + 2.5, width: 2.6, height: 2.4)
                context.fill(Path(mark), with: .color(.black.opacity(0.28)))
            }
        } else {
            for (index, color) in [Color.red, .yellow, .green].enumerated() {
                let dot = CGRect(x: frame.minX + 3 + CGFloat(index) * 4, y: frame.minY + 2.5, width: 2.4, height: 2.4)
                context.fill(Path(ellipseIn: dot), with: .color(color.opacity(0.85)))
            }
        }
        for line in 0..<3 where frame.minY + 9 + CGFloat(line) * 5 < frame.maxY - 2 {
            let width = frame.width * [0.7, 0.55, 0.62][line]
            context.fill(Path(CGRect(x: frame.minX + 3, y: frame.minY + 9 + CGFloat(line) * 5, width: width - 6, height: 1.5)),
                         with: .color(.black.opacity(0.18)))
        }
    }

    // MARK: Devices and computers

    /// An upright phone filling `frame`; returns its screen.
    @discardableResult
    func phone(_ frame: CGRect, in context: inout GraphicsContext) -> CGRect {
        let body = Path(roundedRect: frame, cornerRadius: min(13, frame.width * 0.22), style: .continuous)
        context.fill(body, with: .color(bezel))
        context.stroke(body, with: .color(outline), lineWidth: 1)
        return frame.insetBy(dx: 3, dy: 3)
    }

    /// The screen inside a phone, rounded like it.
    func phoneScreenPath(_ screen: CGRect) -> Path {
        Path(roundedRect: screen, cornerRadius: min(10, screen.width * 0.2), style: .continuous)
    }

    /// This device, centred in `frame`; returns its screen and the screen's shape.
    func device(_ kind: PictureDevice, in frame: CGRect, in context: inout GraphicsContext) -> (screen: CGRect, shape: Path) {
        switch kind {
        case .phone:
            let screen = phone(frame, in: &context)
            return (screen, phoneScreenPath(screen))
        case .pad:
            let body = Path(roundedRect: frame, cornerRadius: 7, style: .continuous)
            context.fill(body, with: .color(bezel))
            context.stroke(body, with: .color(outline), lineWidth: 1)
            let screen = frame.insetBy(dx: 4, dy: 4)
            return (screen, Path(roundedRect: screen, cornerRadius: 4, style: .continuous))
        case .mac:
            let screen = laptop(frame, in: &context)
            return (screen, Path(screen))
        case .vision:
            // A floating window and the bar under it.
            let window = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height - 7)
            let shape = Path(roundedRect: window, cornerRadius: 8, style: .continuous)
            context.fill(shape, with: .color(bezel))
            context.stroke(shape, with: .color(outline), lineWidth: 1)
            context.fill(Path(roundedRect: CGRect(x: frame.midX - 9, y: frame.maxY - 3, width: 18, height: 3), cornerRadius: 1.5),
                         with: .color(faint))
            let screen = window.insetBy(dx: 3, dy: 3)
            return (screen, Path(roundedRect: screen, cornerRadius: 6, style: .continuous))
        }
    }

    /// A laptop whose lid fills most of `frame` and whose base sits along its bottom; returns the screen.
    @discardableResult
    func laptop(_ frame: CGRect, in context: inout GraphicsContext) -> CGRect {
        let baseHeight: CGFloat = 5
        let lid = CGRect(x: frame.minX + frame.width * 0.07, y: frame.minY, width: frame.width * 0.86, height: frame.height - baseHeight)
        let lidPath = Path(roundedRect: lid, cornerRadius: 4, style: .continuous)
        context.fill(lidPath, with: .color(bezel))
        context.stroke(lidPath, with: .color(outline), lineWidth: 1)
        var base = Path()
        base.move(to: CGPoint(x: frame.minX, y: lid.maxY))
        base.addLine(to: CGPoint(x: frame.maxX, y: lid.maxY))
        base.addLine(to: CGPoint(x: frame.maxX - 4, y: frame.maxY))
        base.addLine(to: CGPoint(x: frame.minX + 4, y: frame.maxY))
        base.closeSubpath()
        context.fill(base, with: .color(metal))
        context.fill(Path(roundedRect: CGRect(x: frame.midX - 8, y: lid.maxY, width: 16, height: 1.6), cornerRadius: 0.8),
                     with: .color(.black.opacity(0.2)))
        return lid.insetBy(dx: 3, dy: 3)
    }

    /// A monitor on a stand filling `frame`; returns the screen.
    @discardableResult
    func monitor(_ frame: CGRect, in context: inout GraphicsContext) -> CGRect {
        let standHeight: CGFloat = 12
        let panel = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height - standHeight)
        let panelPath = Path(roundedRect: panel, cornerRadius: 4, style: .continuous)
        context.fill(panelPath, with: .color(bezel))
        context.stroke(panelPath, with: .color(outline), lineWidth: 1)
        context.fill(Path(CGRect(x: frame.midX - 4, y: panel.maxY, width: 8, height: standHeight - 3)), with: .color(metal))
        context.fill(Path(roundedRect: CGRect(x: frame.midX - 16, y: frame.maxY - 3, width: 32, height: 3), cornerRadius: 1.5),
                     with: .color(metal))
        return panel.insetBy(dx: 3, dy: 3)
    }

    /// The computer: a laptop for a Mac (a desktop display when this device is a Mac too, so the
    /// two read apart), a monitor for a PC. Returns its screen.
    @discardableResult
    func computer(_ host: HostNoun, in frame: CGRect, in context: inout GraphicsContext) -> CGRect {
        if host.isWindows || PictureDevice.this == .mac {
            return monitor(frame, in: &context)
        }
        return laptop(frame, in: &context)
    }

    /// The computer's outline size at the pictures' standard scale.
    static func computerSize(_ host: HostNoun) -> CGSize {
        host.isWindows || PictureDevice.this == .mac ? CGSize(width: 92, height: 70) : CGSize(width: 104, height: 64)
    }

    // MARK: Pieces

    /// The computer's arrow, tip at `tip`.
    func pointer(at tip: CGPoint, scale: CGFloat = 1, in context: inout GraphicsContext) {
        var arrow = Path()
        arrow.move(to: tip)
        let points: [(CGFloat, CGFloat)] = [(0, 10), (2.6, 7.6), (4.6, 11.6), (6, 10.9), (4, 7), (7.4, 7)]
        for (x, y) in points { arrow.addLine(to: CGPoint(x: tip.x + x * scale, y: tip.y + y * scale)) }
        arrow.closeSubpath()
        context.stroke(arrow, with: .color(.white), style: StrokeStyle(lineWidth: 1.6 * scale, lineJoin: .round))
        context.fill(arrow, with: .color(.black))
    }

    /// A finger's touch, as in the touch pictures.
    func finger(at center: CGPoint, opacity: Double, radius: CGFloat = 7, in context: inout GraphicsContext) {
        guard opacity > 0 else { return }
        let circle = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        context.fill(circle, with: .color(.white.opacity(0.55 * opacity)))
        context.stroke(circle, with: .color(.white.opacity(0.9 * opacity)), lineWidth: 1)
    }

    /// A ring spreading from a tap.
    func ripple(at center: CGPoint, progress: Double, color: Color = .white, in context: inout GraphicsContext) {
        guard progress > 0, progress < 1 else { return }
        let radius = 5 + 9 * progress
        let ring = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        context.stroke(ring, with: .color(color.opacity(0.85 * (1 - progress))), lineWidth: 1.2)
    }

    /// An SF Symbol centred on `center`, `height` points tall.
    func symbol(_ name: String, at center: CGPoint, height: CGFloat, color: Color, opacity: Double = 1,
                in context: inout GraphicsContext) {
        guard opacity > 0 else { return }
        var image = context.resolve(Image(systemName: name))
        image.shading = .color(color)
        let size = image.size
        guard size.height > 0 else { return }
        let width = size.width / size.height * height
        var layer = context
        layer.opacity = opacity
        layer.draw(image, in: CGRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height))
    }

    /// A dotted line between two points, the way the pictures join a device and a computer.
    func link(from start: CGPoint, to end: CGPoint, opacity: Double = 1, in context: inout GraphicsContext) {
        var line = Path()
        line.move(to: start)
        line.addLine(to: end)
        context.stroke(line, with: .color(faint.opacity(opacity)), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [1.5, 4]))
    }
}

// MARK: Geometry helpers

/// 0 before `start`, 1 after `end`, straight between.
func pictureRamp(_ value: Double, _ start: Double, _ end: Double) -> Double {
    min(max((value - start) / (end - start), 0), 1)
}

/// Smoothstep.
func pictureEase(_ t: Double) -> Double { t * t * (3 - 2 * t) }

func pictureMix(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
    CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
}

private extension CGRect {
    init(center: CGPoint, size: CGSize) {
        self.init(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
    }
}

/// Where a two-part picture puts its left and right objects: centred in each half, scaled down
/// together if the stage is narrow.
private struct TwoUp {
    let left: CGRect
    let right: CGRect
    let scale: CGFloat

    init(_ size: CGSize, left leftSize: CGSize, right rightSize: CGSize, gap: CGFloat = 54, raise: CGFloat = 0) {
        let natural = leftSize.width + rightSize.width + gap
        let tallest = max(leftSize.height, rightSize.height) + raise
        scale = min(1, (size.width - 16) / natural, (size.height - 8) / tallest)
        let total = natural * scale
        let x0 = (size.width - total) / 2
        let midY = size.height / 2 - raise * scale / 2
        left = CGRect(center: CGPoint(x: x0 + leftSize.width * scale / 2, y: midY),
                      size: CGSize(width: leftSize.width * scale, height: leftSize.height * scale))
        right = CGRect(center: CGPoint(x: x0 + total - rightSize.width * scale / 2, y: midY),
                       size: CGSize(width: rightSize.width * scale, height: rightSize.height * scale))
    }
}

// MARK: The pictures

/// The standard frame of an explanatory picture in a Settings row.
extension View {
    func explanatoryPictureFrame(height: CGFloat = 100) -> some View {
        frame(maxWidth: 320).frame(height: height).frame(maxWidth: .infinity)
    }
}

/// Curtain: this device keeps showing the computer while the computer's own screen goes black and
/// its keyboard and mouse stop.
struct CurtainPicture: View {
    let isOn: Bool
    let host: HostNoun

    var body: some View {
        PictureCanvas(period: 4.4, stillPhase: 0.6, animates: isOn) { context, size, phase, ink in
            let computerSize = PictureInk.computerSize(host)
            let layout = TwoUp(size, left: PictureDevice.this.size, right: computerSize, raise: 14)
            // Your device, always showing the computer, its pointer moving.
            let device = ink.device(PictureDevice.this, in: layout.left, in: &context)
            var screen = context
            screen.clip(to: device.shape)
            ink.desktop(device.screen, pc: host.isWindows, in: &screen)
            let wander = isOn ? 0.5 - 0.5 * cos(phase * 2 * .pi) : 0.5
            let tip = CGPoint(x: device.screen.minX + device.screen.width * (0.3 + 0.35 * wander),
                              y: device.screen.minY + device.screen.height * (0.32 + 0.2 * wander))
            ink.pointer(at: tip, scale: 0.8, in: &screen)

            ink.link(from: CGPoint(x: layout.left.maxX + 6, y: layout.left.midY),
                     to: CGPoint(x: layout.right.minX - 6, y: layout.left.midY), in: &context)

            // The computer, curtained.
            let computerScreen = ink.computer(host, in: layout.right, in: &context)
            var computer = context
            computer.clip(to: Path(computerScreen))
            ink.desktop(computerScreen, pc: host.isWindows, in: &computer)
            let curtain = isOn ? pictureEase(pictureRamp(phase, 0.12, 0.3)) * (1 - pictureRamp(phase, 0.88, 0.98)) : 0
            if curtain > 0 {
                let veil = CGRect(x: computerScreen.minX, y: computerScreen.minY,
                                  width: computerScreen.width, height: computerScreen.height * curtain)
                computer.fill(Path(veil), with: .color(.black))
                ink.symbol("lock.fill", at: CGPoint(x: computerScreen.midX, y: computerScreen.midY), height: 9,
                           color: .white.opacity(0.4), opacity: pictureRamp(curtain, 0.7, 1), in: &computer)
            }
            // Its own keyboard and mouse, which stop while it's curtained.
            let deskY = layout.right.maxY + 6 * layout.scale
            let keyboard = CGRect(x: layout.right.midX - 26 * layout.scale, y: deskY,
                                  width: 40 * layout.scale, height: 8 * layout.scale)
            let mouse = CGRect(x: keyboard.maxX + 5 * layout.scale, y: deskY - 1 * layout.scale,
                               width: 7 * layout.scale, height: 10 * layout.scale)
            var desk = context
            desk.opacity = 1 - 0.6 * curtain
            desk.fill(Path(roundedRect: keyboard, cornerRadius: 2), with: .color(ink.metal))
            for row in 0..<2 {
                for key in 0..<8 {
                    let cap = CGRect(x: keyboard.minX + 2 + CGFloat(key) * (keyboard.width - 4) / 8,
                                     y: keyboard.minY + 1.5 + CGFloat(row) * (keyboard.height - 3) / 2,
                                     width: (keyboard.width - 4) / 8 - 1, height: (keyboard.height - 3) / 2 - 1)
                    desk.fill(Path(roundedRect: cap, cornerRadius: 0.6), with: .color(.white.opacity(ink.dark ? 0.25 : 0.7)))
                }
            }
            desk.fill(Path(roundedRect: mouse, cornerRadius: mouse.width / 2), with: .color(ink.metal))
            if curtain > 0.5 {
                var slash = Path()
                slash.move(to: CGPoint(x: keyboard.minX - 2, y: mouse.maxY + 2))
                slash.addLine(to: CGPoint(x: mouse.maxX + 2, y: keyboard.minY - 3))
                context.stroke(slash, with: .color(.primary.opacity(0.7 * pictureRamp(curtain, 0.5, 1))),
                               style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            }
        }
        .explanatoryPictureFrame()
        .accessibilityElement()
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(isOn
            ? "\(host.thePossessiveCapitalized) own screen is black and its keyboard and mouse stop, while \(LocalDevice.this) still shows it."
            : "\(host.theCapitalized) shows its screen as usual.")
    }
}

/// Fit Display (a PC) and Virtual Display (a Mac): the computer's desktop at its own shape, with
/// bars, or reshaped to fill this device's screen.
struct DisplayFitPicture: View {
    let isOn: Bool
    let host: HostNoun

    var body: some View {
        PictureCanvas(period: 4, stillPhase: 0.6, animates: isOn) { context, size, phase, ink in
            let kind = PictureDevice.this
            // Sideways, the way a session usually holds it.
            let shape: CGSize = switch kind {
            case .phone: CGSize(width: 150, height: 72)
            case .pad: CGSize(width: 118, height: 88)
            case .mac: CGSize(width: 150, height: 92)
            case .vision: CGSize(width: 150, height: 86)
            }
            let scale = min(1, (size.width - 20) / shape.width, (size.height - 10) / shape.height)
            let frame = CGRect(center: CGPoint(x: size.width / 2, y: size.height / 2),
                               size: CGSize(width: shape.width * scale, height: shape.height * scale))
            let device: (screen: CGRect, shape: Path)
            if kind == .phone {
                let body = Path(roundedRect: frame, cornerRadius: 14 * scale, style: .continuous)
                context.fill(body, with: .color(ink.bezel))
                context.stroke(body, with: .color(ink.outline), lineWidth: 1)
                let screen = frame.insetBy(dx: 4, dy: 4)
                device = (screen, Path(roundedRect: screen, cornerRadius: 11 * scale, style: .continuous))
            } else {
                device = ink.device(kind, in: frame, in: &context)
            }
            var screen = context
            screen.clip(to: device.shape)
            screen.fill(Path(device.screen), with: .color(.black))
            // The computer's own display, 16:10, fitted inside with bars.
            let available = device.screen
            let natural: CGRect = {
                let ratio = 1.6
                if available.width / available.height > ratio {
                    let width = available.height * ratio
                    return CGRect(x: available.midX - width / 2, y: available.minY, width: width, height: available.height)
                }
                let height = available.width / ratio
                return CGRect(x: available.minX, y: available.midY - height / 2, width: available.width, height: height)
            }()
            let fit = isOn ? pictureEase(pictureRamp(phase, 0.18, 0.4)) * (1 - pictureEase(pictureRamp(phase, 0.86, 1))) : 0
            let shown = CGRect(x: natural.minX + (available.minX - natural.minX) * fit,
                               y: natural.minY + (available.minY - natural.minY) * fit,
                               width: natural.width + (available.width - natural.width) * fit,
                               height: natural.height + (available.height - natural.height) * fit)
            // The window keeps its size in points; a fitted display shows more around it.
            let window = CGRect(x: 0.12 * natural.width / shown.width, y: 0.16 * natural.height / shown.height,
                                width: 0.56 * natural.width / shown.width, height: 0.4 * natural.height / shown.height)
            ink.desktop(shown, pc: host.isWindows, window: window, in: &screen)
            let tip = CGPoint(x: shown.minX + shown.width * 0.5, y: shown.minY + shown.height * 0.62)
            ink.pointer(at: tip, scale: 0.85, in: &screen)
        }
        .explanatoryPictureFrame()
        .accessibilityElement()
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(isOn
            ? "\(host.thePossessiveCapitalized) desktop fills \(LocalDevice.this)'s screen."
            : "\(host.thePossessiveCapitalized) display keeps its own shape, with bars around it.")
    }
}

/// Type Password and Mac sign-in: confirm on this device, the saved password travels to the Mac,
/// and its lock screen opens.
struct SignInPicture: View {
    var body: some View {
        PictureCanvas(period: 4.4, stillPhase: 0.7) { context, size, phase, ink in
            let host = HostNoun.mac
            let layout = TwoUp(size, left: PictureDevice.this.size, right: PictureInk.computerSize(host))
            let device = ink.device(PictureDevice.this, in: layout.left, in: &context)
            var deviceScreen = context
            deviceScreen.clip(to: device.shape)
            deviceScreen.fill(Path(device.screen), with: .color(Color(white: ink.dark ? 0.08 : 0.16)))
            let confirmed = phase > 0.2 && phase < 0.95
            let pulse = 1 + 0.12 * sin(pictureRamp(phase, 0.04, 0.2) * .pi)
            ink.symbol(confirmed ? "checkmark.circle.fill" : PictureInk.biometrySymbol,
                       at: CGPoint(x: device.screen.midX, y: device.screen.midY), height: 16 * layout.scale * pulse,
                       color: confirmed ? .green : .accentColor, in: &deviceScreen)

            let start = CGPoint(x: layout.left.maxX + 6, y: layout.left.midY)
            let end = CGPoint(x: layout.right.minX - 6, y: layout.left.midY)
            ink.link(from: start, to: end, in: &context)
            let travel = pictureEase(pictureRamp(phase, 0.22, 0.44))
            if travel > 0, travel < 1 {
                ink.symbol("key.fill", at: pictureMix(start, end, travel), height: 11, color: .accentColor, in: &context)
            }

            // The Mac at its lock screen: a picture of you, the password field, the lock.
            let screenRect = ink.computer(host, in: layout.right, in: &context)
            var screen = context
            screen.clip(to: Path(screenRect))
            let unlocked = pictureRamp(phase, 0.66, 0.74) * (1 - pictureRamp(phase, 0.92, 1))
            screen.fill(Path(screenRect), with: .linearGradient(
                Gradient(colors: [Color.accentColor.opacity(0.75), Color.accentColor.opacity(0.4)]),
                startPoint: CGPoint(x: screenRect.minX, y: screenRect.minY), endPoint: CGPoint(x: screenRect.maxX, y: screenRect.maxY)))
            if unlocked > 0 {
                var desk = screen
                desk.opacity = unlocked
                ink.desktop(screenRect, in: &desk)
            }
            var lockScreen = screen
            lockScreen.opacity = 1 - unlocked
            let center = CGPoint(x: screenRect.midX, y: screenRect.minY + screenRect.height * 0.36)
            let avatar = 9 * layout.scale
            lockScreen.fill(Path(ellipseIn: CGRect(x: center.x - avatar, y: center.y - avatar, width: avatar * 2, height: avatar * 2)),
                            with: .color(.white.opacity(0.85)))
            let field = CGRect(x: screenRect.midX - 24 * layout.scale, y: screenRect.minY + screenRect.height * 0.66,
                               width: 48 * layout.scale, height: 8 * layout.scale)
            lockScreen.fill(Path(roundedRect: field, cornerRadius: field.height / 2), with: .color(.white.opacity(0.35)))
            let typed = Int((pictureRamp(phase, 0.44, 0.64) * 4).rounded(.down))
            for dot in 0..<min(typed, 4) {
                let x = field.minX + 7 * layout.scale + CGFloat(dot) * 6 * layout.scale
                lockScreen.fill(Path(ellipseIn: CGRect(x: x, y: field.midY - 1.5, width: 3, height: 3)), with: .color(.white))
            }
        }
        .explanatoryPictureFrame()
        .accessibilityElement()
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel("After \(PasswordConfirmation.biometryName ?? "your passcode"), Casement types the saved password and the Mac unlocks.")
    }
}

extension PictureInk {
    /// The biometry this device unlocks with, as a symbol.
    static var biometrySymbol: String {
        switch PasswordConfirmation.biometryName {
        case "Face ID": "faceid"
        case "Touch ID": "touchid"
        case "Optic ID": "opticid"
        default: "lock.fill"
        }
    }
}

/// Play Mac Audio / Play PC Audio: the computer keeps its sound, and with the switch on it plays
/// on this device too.
struct AudioPicture: View {
    let isOn: Bool
    let host: HostNoun

    var body: some View {
        PictureCanvas(period: 2.8, stillPhase: 0.55, animates: isOn) { context, size, phase, ink in
            let layout = TwoUp(size, left: PictureInk.computerSize(host), right: PictureDevice.this.size, gap: 70)
            let computerScreen = ink.computer(host, in: layout.left, in: &context)
            var screen = context
            screen.clip(to: Path(computerScreen))
            ink.desktop(computerScreen, pc: host.isWindows, in: &screen)
            // The computer's own sound, which carries on either way.
            ink.symbol("speaker.wave.2.fill", at: CGPoint(x: computerScreen.midX, y: computerScreen.midY + 4 * layout.scale),
                       height: 13 * layout.scale, color: .black.opacity(0.55), in: &screen)

            let device = ink.device(PictureDevice.this, in: layout.right, in: &context)
            var deviceScreen = context
            deviceScreen.clip(to: device.shape)
            ink.desktop(device.screen, pc: host.isWindows, in: &deviceScreen)

            let start = CGPoint(x: layout.left.maxX + 6, y: layout.left.midY)
            let end = CGPoint(x: layout.right.minX - 6, y: layout.left.midY)
            if isOn {
                // Sound travelling across, in three beats.
                for beat in 0..<3 {
                    let t = (phase + Double(beat) / 3).truncatingRemainder(dividingBy: 1)
                    let at = pictureMix(start, end, t)
                    let fade = min(pictureRamp(t, 0, 0.15), 1 - pictureRamp(t, 0.85, 1))
                    let radius: CGFloat = 2.6
                    context.fill(Path(ellipseIn: CGRect(x: at.x - radius, y: at.y - radius, width: radius * 2, height: radius * 2)),
                                 with: .color(Color.accentColor.opacity(fade)))
                }
                let swell = 0.75 + 0.25 * sin(phase * 2 * .pi)
                ink.symbol("speaker.wave.3.fill", at: CGPoint(x: device.screen.midX, y: device.screen.midY + 6 * layout.scale),
                           height: 14 * layout.scale, color: .white, opacity: swell, in: &deviceScreen)
            } else {
                ink.link(from: start, to: end, opacity: 0.6, in: &context)
                deviceScreen.fill(Path(device.screen), with: .color(.black.opacity(0.35)))
                ink.symbol("speaker.slash.fill", at: CGPoint(x: device.screen.midX, y: device.screen.midY + 6 * layout.scale),
                           height: 13 * layout.scale, color: .white.opacity(0.8), in: &deviceScreen)
            }
        }
        .explanatoryPictureFrame()
        .accessibilityElement()
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(isOn
            ? "Sound from \(host.the) also plays on \(LocalDevice.this)."
            : "Sound stays on \(host.the).")
    }
}

/// Pairing: Casement Host's icon (the menu bar on a Mac, beside the clock on a PC) shows a code,
/// and the code goes into this device.
struct PairingPicture: View {
    let host: HostNoun

    var body: some View {
        PictureCanvas(period: 4, stillPhase: 0.62) { context, size, phase, ink in
            let layout = TwoUp(size, left: PictureInk.computerSize(host), right: PictureDevice.this.size)
            let screenRect = ink.computer(host, in: layout.left, in: &context)
            var screen = context
            screen.clip(to: Path(screenRect))
            ink.desktop(screenRect, pc: host.isWindows, window: CGRect(x: 0.08, y: 0.3, width: 0.42, height: 0.34), in: &screen)
            // Casement Host's icon, in the menu bar or the taskbar, and the code it opens.
            let bar = max(3, min(5, screenRect.height * 0.07))
            let icon = CGPoint(x: screenRect.maxX - 9 * layout.scale,
                               y: host.isWindows ? screenRect.maxY - bar / 2 : screenRect.minY + bar / 2)
            let ping = pictureRamp(phase, 0.04, 0.22)
            screen.fill(Path(ellipseIn: CGRect(x: icon.x - 2, y: icon.y - 2, width: 4, height: 4)), with: .color(.accentColor))
            ink.ripple(at: icon, progress: ping, color: .accentColor, in: &screen)
            let open = pictureEase(pictureRamp(phase, 0.2, 0.32)) * (1 - pictureRamp(phase, 0.9, 1))
            if open > 0 {
                let width = 40 * layout.scale, height = 16 * layout.scale
                let panel = CGRect(x: screenRect.maxX - width - 3, y: host.isWindows ? screenRect.maxY - bar - height - 3 : screenRect.minY + bar + 3,
                                   width: width, height: height)
                var card = screen
                card.opacity = open
                card.fill(Path(roundedRect: panel, cornerRadius: 3), with: .color(.white.opacity(0.95)))
                drawCode(in: panel.insetBy(dx: 4, dy: 4), filled: 6, color: .black.opacity(0.7), in: &card)
            }

            let start = CGPoint(x: layout.left.maxX + 6, y: layout.right.midY)
            let end = CGPoint(x: layout.right.minX - 6, y: layout.right.midY)
            ink.link(from: start, to: end, in: &context)
            let device = ink.device(PictureDevice.this, in: layout.right, in: &context)
            var deviceScreen = context
            deviceScreen.clip(to: device.shape)
            deviceScreen.fill(Path(device.screen), with: .color(Color(white: ink.dark ? 0.08 : 0.16)))
            let boxes = CGRect(x: device.screen.minX + 4, y: device.screen.midY - 5 * layout.scale,
                               width: device.screen.width - 8, height: 10 * layout.scale)
            let filled = Int((pictureRamp(phase, 0.4, 0.66) * 6).rounded(.down)) + (phase >= 0.66 && phase < 0.9 ? 1 : 0)
            drawBoxes(in: boxes, filled: min(filled, 6), in: &deviceScreen)
        }
        .explanatoryPictureFrame(height: 92)
        .accessibilityElement()
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel("\(host.theCapitalized) shows a six-digit code from Casement Host's icon, and you enter it here.")
    }

    /// The code as two groups of three dots.
    private func drawCode(in rect: CGRect, filled: Int, color: Color, in context: inout GraphicsContext) {
        let step = rect.width / 7
        for index in 0..<6 {
            let x = rect.minX + step * (CGFloat(index) + (index >= 3 ? 1 : 0.5))
            context.fill(Path(ellipseIn: CGRect(x: x - 1.5, y: rect.midY - 1.5, width: 3, height: 3)), with: .color(color))
        }
    }

    /// The six boxes on this device, filling one by one.
    private func drawBoxes(in rect: CGRect, filled: Int, in context: inout GraphicsContext) {
        let gap: CGFloat = 1.5
        let width = (rect.width - gap * 5) / 6
        for index in 0..<6 {
            let box = CGRect(x: rect.minX + CGFloat(index) * (width + gap), y: rect.minY, width: width, height: rect.height)
            let path = Path(roundedRect: box, cornerRadius: 1.5)
            context.fill(path, with: .color(.white.opacity(0.16)))
            if index < filled {
                context.fill(Path(ellipseIn: CGRect(x: box.midX - 1.4, y: box.midY - 1.4, width: 2.8, height: 2.8)), with: .color(.white))
            }
            if index == filled { context.stroke(path, with: .color(.accentColor), lineWidth: 1) }
        }
    }
}

/// The clipboard: what you copy on the computer arrives here by itself; going the other way, you
/// send it.
struct ClipboardPicture: View {
    let host: HostNoun

    var body: some View {
        PictureCanvas(period: 4.6, stillPhase: 0.3) { context, size, phase, ink in
            let layout = TwoUp(size, left: PictureInk.computerSize(host), right: PictureDevice.this.size, gap: 76)
            let screenRect = ink.computer(host, in: layout.left, in: &context)
            var screen = context
            screen.clip(to: Path(screenRect))
            ink.desktop(screenRect, pc: host.isWindows, in: &screen)
            let device = ink.device(PictureDevice.this, in: layout.right, in: &context)
            var deviceScreen = context
            deviceScreen.clip(to: device.shape)
            ink.desktop(device.screen, pc: host.isWindows, in: &deviceScreen)

            let left = layout.left.maxX + 8, right = layout.right.minX - 8
            let upper = layout.left.midY - 10 * layout.scale, lower = layout.left.midY + 10 * layout.scale
            // Computer to here: by itself.
            ink.link(from: CGPoint(x: left, y: upper), to: CGPoint(x: right, y: upper), in: &context)
            ink.symbol("chevron.right", at: CGPoint(x: right + 2, y: upper), height: 6, color: ink.faint, in: &context)
            let down = pictureEase(pictureRamp(phase, 0.06, 0.36))
            if phase < 0.42 {
                ink.symbol("doc.on.doc.fill", at: CGPoint(x: left + (right - left) * down, y: upper), height: 11,
                           color: .accentColor, opacity: min(pictureRamp(phase, 0.02, 0.08), 1 - pictureRamp(phase, 0.36, 0.42)), in: &context)
            }
            // Here to the computer: when you send it.
            ink.link(from: CGPoint(x: right, y: lower), to: CGPoint(x: left, y: lower), in: &context)
            ink.symbol("chevron.left", at: CGPoint(x: left - 2, y: lower), height: 6, color: ink.faint, in: &context)
            let tap = CGPoint(x: device.screen.midX, y: device.screen.maxY - 10 * layout.scale)
            deviceScreen.fill(Path(roundedRect: CGRect(x: tap.x - 9 * layout.scale, y: tap.y - 4 * layout.scale,
                                                       width: 18 * layout.scale, height: 8 * layout.scale), cornerRadius: 4 * layout.scale),
                              with: .color(.white.opacity(0.9)))
            let pressing = pictureRamp(phase, 0.52, 0.6) * (1 - pictureRamp(phase, 0.66, 0.72))
            ink.finger(at: tap, opacity: pressing, radius: 6, in: &deviceScreen)
            ink.ripple(at: tap, progress: pictureRamp(phase, 0.58, 0.72), in: &deviceScreen)
            let up = pictureEase(pictureRamp(phase, 0.62, 0.9))
            if phase > 0.6 {
                ink.symbol("doc.on.clipboard.fill", at: CGPoint(x: right - (right - left) * up, y: lower), height: 11,
                           color: .accentColor, opacity: min(pictureRamp(phase, 0.6, 0.66), 1 - pictureRamp(phase, 0.9, 0.96)), in: &context)
            }
        }
        .explanatoryPictureFrame(height: 92)
        .accessibilityElement()
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel("What you copy on \(host.the) arrives on \(LocalDevice.this) by itself. Choose Clipboard to paste from either device or send a copy to \(host.the).")
    }
}
