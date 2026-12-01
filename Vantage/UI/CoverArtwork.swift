import SwiftUI

/// Casement's drawn covers (`CoverPreset`), filling whatever frame they're given. Everything is
/// gradients and a few paths drawn at the frame's size, so a cover is crisp from a 64 pt row to the
/// Info page and costs no image files or downloads.
///
/// The colours are artwork, not interface: each cover has its own palette, and a tinted one is
/// built from the app's accent instead (the AccentColor asset mixed toward dark and light), so it
/// follows whatever accent the app has.
struct CoverArtwork: View {
    let preset: CoverPreset
    var tinted = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            switch preset.id {
            case "aurora": aurora
            case "dusk": dusk
            case "atelier": atelier
            case "rings": contours
            case "prism": prism
            default: minimal
            }
        }
        .accessibilityHidden(true)
    }

    /// Whether the platform glyph drawn over this cover should be dark (Minimal on a light screen).
    static func wantsDarkGlyph(_ preset: CoverPreset, tinted: Bool, scheme: ColorScheme) -> Bool {
        preset.id == "slate" && !tinted && scheme == .light
    }

    /// The accent as a fixed colour. `Color.accentColor` is the view's tint, which UIKit dims to
    /// grey whenever a menu or popover is up, so a tinted cover lost its colour behind the Add
    /// menu. The Mac keeps `accentColor`, which follows the accent chosen in System Settings.
    private var accent: Color {
        #if os(macOS)
        .accentColor
        #else
        Color("AccentColor")
        #endif
    }

    private func shade(_ amount: Double) -> Color { accent.mix(with: .black, by: amount) }
    private func tint(_ amount: Double) -> Color { accent.mix(with: .white, by: amount) }

    // MARK: Aurora: a soft flowing mesh

    private var aurora: some View {
        let colors: [Color] = tinted
            ? [shade(0.78), shade(0.62), shade(0.72),
               accent.mix(with: .blue, by: 0.35), tint(0.12), accent.mix(with: .pink, by: 0.3),
               shade(0.5), accent.mix(with: .indigo, by: 0.4).mix(with: .black, by: 0.35), shade(0.7)]
            : [Color(red: 0.04, green: 0.10, blue: 0.23), Color(red: 0.11, green: 0.25, blue: 0.43), Color(red: 0.05, green: 0.16, blue: 0.31),
               Color(red: 0.12, green: 0.48, blue: 0.55), Color(red: 0.36, green: 0.25, blue: 0.66), Color(red: 0.18, green: 0.62, blue: 0.54),
               Color(red: 0.23, green: 0.12, blue: 0.42), Color(red: 0.06, green: 0.36, blue: 0.39), Color(red: 0.07, green: 0.16, blue: 0.29)]
        return MeshGradient(width: 3, height: 3, points: [
            [0, 0], [0.5, 0], [1, 0],
            [0, 0.55], [0.62, 0.42], [1, 0.48],
            [0, 1], [0.42, 1], [1, 1],
        ], colors: colors, smoothsColors: true)
        .overlay {
            // A faint ribbon of light across the middle.
            Canvas { context, size in
                var ribbon = Path()
                ribbon.move(to: CGPoint(x: -0.05 * size.width, y: 0.62 * size.height))
                ribbon.addCurve(to: CGPoint(x: 1.05 * size.width, y: 0.30 * size.height),
                                control1: CGPoint(x: 0.35 * size.width, y: 0.30 * size.height),
                                control2: CGPoint(x: 0.62 * size.width, y: 0.78 * size.height))
                context.addFilter(.blur(radius: max(size.width, size.height) * 0.04))
                context.stroke(ribbon, with: .color(.white.opacity(0.22)), lineWidth: size.height * 0.12)
            }
        }
    }

    // MARK: Dusk: twilight with a glow on the horizon

    private var dusk: some View {
        let sky: [Color] = tinted
            ? [shade(0.7), shade(0.38), accent.mix(with: .orange, by: 0.35), tint(0.45).mix(with: .orange, by: 0.25)]
            : [Color(red: 0.08, green: 0.10, blue: 0.24), Color(red: 0.23, green: 0.16, blue: 0.42),
               Color(red: 0.71, green: 0.33, blue: 0.42), Color(red: 0.95, green: 0.65, blue: 0.35)]
        let glow = tinted ? tint(0.6) : Color(red: 1.0, green: 0.84, blue: 0.6)
        let land = tinted ? shade(0.78) : Color(red: 0.09, green: 0.07, blue: 0.18)
        return LinearGradient(stops: [
            .init(color: sky[0], location: 0), .init(color: sky[1], location: 0.45),
            .init(color: sky[2], location: 0.78), .init(color: sky[3], location: 1),
        ], startPoint: .top, endPoint: .bottom)
        .overlay {
            Canvas { context, size in
                let w = size.width, h = size.height
                // Stars in the upper sky, always in the same places.
                for (x, y, r) in Self.stars {
                    let dot = CGRect(x: x * w, y: y * h * 0.45, width: r * w * 0.006, height: r * w * 0.006)
                    context.fill(Path(ellipseIn: dot), with: .color(.white.opacity(0.55)))
                }
                // The glow, low and wide.
                var glowLayer = context
                glowLayer.addFilter(.blur(radius: h * 0.12))
                glowLayer.fill(Path(ellipseIn: CGRect(x: w * 0.1, y: h * 0.72, width: w * 0.8, height: h * 0.34)),
                               with: .color(glow.opacity(0.75)))
                // Low hills in front of it.
                var hills = Path()
                hills.move(to: CGPoint(x: 0, y: h * 0.86))
                hills.addCurve(to: CGPoint(x: w * 0.55, y: h * 0.88), control1: CGPoint(x: w * 0.2, y: h * 0.8),
                               control2: CGPoint(x: w * 0.38, y: h * 0.93))
                hills.addCurve(to: CGPoint(x: w, y: h * 0.82), control1: CGPoint(x: w * 0.72, y: h * 0.83),
                               control2: CGPoint(x: w * 0.88, y: h * 0.78))
                hills.addLine(to: CGPoint(x: w, y: h))
                hills.addLine(to: CGPoint(x: 0, y: h))
                hills.closeSubpath()
                context.fill(hills, with: .color(land.opacity(0.88)))
            }
        }
    }

    /// x, y (both 0…1, y within the upper sky) and a size.
    private static let stars: [(CGFloat, CGFloat, CGFloat)] = [
        (0.08, 0.18, 1.0), (0.17, 0.52, 0.7), (0.26, 0.12, 0.8), (0.34, 0.38, 1.1), (0.45, 0.08, 0.7),
        (0.53, 0.3, 0.9), (0.61, 0.6, 0.6), (0.7, 0.16, 1.2), (0.79, 0.44, 0.7), (0.88, 0.1, 0.9), (0.94, 0.34, 0.6),
    ]

    // MARK: Atelier: window-pane light on a wall

    private var atelier: some View {
        let wall: [Color] = tinted
            ? [shade(0.62), shade(0.45)]
            : [Color(red: 0.17, green: 0.18, blue: 0.23), Color(red: 0.25, green: 0.24, blue: 0.29)]
        let light = tinted ? tint(0.72) : Color(red: 1.0, green: 0.89, blue: 0.72)
        return LinearGradient(colors: wall, startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                Canvas { context, size in
                    let w = size.width, h = size.height
                    // A faint architectural grid across the wall.
                    var grid = Path()
                    for column in 1..<8 { grid.move(to: CGPoint(x: w * CGFloat(column) / 8, y: 0)); grid.addLine(to: CGPoint(x: w * CGFloat(column) / 8, y: h)) }
                    for row in 1..<5 { grid.move(to: CGPoint(x: 0, y: h * CGFloat(row) / 5)); grid.addLine(to: CGPoint(x: w, y: h * CGFloat(row) / 5)) }
                    context.stroke(grid, with: .color(.white.opacity(0.05)), lineWidth: max(0.5, w / 600))

                    // Light through a casement window, two panes across and three down, falling
                    // at a slant.
                    var lit = context
                    lit.concatenate(CGAffineTransform(a: 1, b: 0, c: -0.38, d: 1, tx: h * 0.3, ty: 0))
                    let frame = CGRect(x: w * 0.3, y: h * 0.1, width: w * 0.46, height: h * 0.8)
                    var soft = lit
                    soft.addFilter(.blur(radius: w * 0.05))
                    soft.fill(Path(frame.insetBy(dx: -w * 0.03, dy: -h * 0.03)), with: .color(light.opacity(0.18)))
                    let bar = w * 0.022
                    let paneWidth = (frame.width - bar) / 2, paneHeight = (frame.height - 2 * bar) / 3
                    for column in 0..<2 {
                        for row in 0..<3 {
                            let pane = CGRect(x: frame.minX + CGFloat(column) * (paneWidth + bar),
                                              y: frame.minY + CGFloat(row) * (paneHeight + bar),
                                              width: paneWidth, height: paneHeight)
                            lit.fill(Path(pane), with: .linearGradient(
                                Gradient(colors: [light.opacity(0.5), light.opacity(0.14)]),
                                startPoint: CGPoint(x: pane.minX, y: pane.minY), endPoint: CGPoint(x: pane.maxX, y: pane.maxY)))
                        }
                    }
                }
            }
    }

    // MARK: Contours: topographic rings

    private var contours: some View {
        let ground: [Color] = tinted
            ? [shade(0.66), shade(0.42)]
            : [Color(red: 0.08, green: 0.22, blue: 0.21), Color(red: 0.18, green: 0.40, blue: 0.36)]
        return LinearGradient(colors: ground, startPoint: .bottomLeading, endPoint: .topTrailing)
            .overlay {
                Canvas { context, size in
                    let w = size.width, h = size.height, span = max(w, h)
                    let line = max(0.75, w / 380)
                    func rings(around center: CGPoint, count: Int, step: CGFloat, phase: CGFloat) {
                        for ring in 1...count {
                            let radius = CGFloat(ring) * step
                            var path = Path()
                            let segments = 64
                            for index in 0...segments {
                                let angle = CGFloat(index) / CGFloat(segments) * 2 * .pi
                                let wobble = 1 + 0.05 * sin(3 * angle + CGFloat(ring) * 0.45 + phase) + 0.025 * sin(5 * angle - CGFloat(ring) * 0.8)
                                let point = CGPoint(x: center.x + cos(angle) * radius * wobble, y: center.y + sin(angle) * radius * wobble * 0.86)
                                if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                            }
                            let opacity = max(0.05, 0.28 - Double(ring) * 0.012)
                            context.stroke(path, with: .color(.white.opacity(opacity)), lineWidth: line)
                        }
                    }
                    rings(around: CGPoint(x: w * 0.76, y: h * 0.32), count: 18, step: span * 0.055, phase: 0)
                    rings(around: CGPoint(x: w * 0.1, y: h * 1.02), count: 7, step: span * 0.05, phase: 1.7)
                }
            }
    }

    // MARK: Prism: diagonal bands of glass light

    private var prism: some View {
        let base: [Color] = tinted
            ? [shade(0.78), shade(0.6)]
            : [Color(red: 0.05, green: 0.06, blue: 0.10), Color(red: 0.10, green: 0.11, blue: 0.20)]
        let bands: [Color] = tinted
            ? [tint(0.5), accent.mix(with: .blue, by: 0.4), accent, accent.mix(with: .pink, by: 0.45), tint(0.25)]
            : [Color(red: 0.35, green: 0.85, blue: 0.95), Color(red: 0.45, green: 0.45, blue: 1.0), Color(red: 0.78, green: 0.42, blue: 0.95),
               Color(red: 1.0, green: 0.45, blue: 0.62), Color(red: 1.0, green: 0.76, blue: 0.4)]
        return LinearGradient(colors: base, startPoint: .top, endPoint: .bottom)
            .overlay {
                Canvas { context, size in
                    let w = size.width, h = size.height, span = hypot(w, h)
                    var bandsLayer = context
                    bandsLayer.translateBy(x: w * 0.5, y: h * 0.5)
                    bandsLayer.rotate(by: .degrees(-32))
                    bandsLayer.blendMode = .plusLighter
                    let widths: [CGFloat] = [0.07, 0.11, 0.05, 0.09, 0.04]
                    var x = -span * 0.18
                    for (index, color) in bands.enumerated() {
                        let width = span * widths[index]
                        let band = CGRect(x: x, y: -span / 2, width: width, height: span)
                        bandsLayer.fill(Path(band), with: .linearGradient(
                            Gradient(colors: [color.opacity(0), color.opacity(0.42), color.opacity(0.08)]),
                            startPoint: CGPoint(x: x, y: -span / 2), endPoint: CGPoint(x: x, y: span / 2)))
                        // A bright edge where the light enters the glass.
                        bandsLayer.fill(Path(CGRect(x: x, y: -span / 2, width: max(0.75, w / 400), height: span)),
                                        with: .color(.white.opacity(0.35)))
                        x += width + span * 0.015
                    }
                }
            }
    }

    // MARK: Minimal: a calm matte gradient

    private var minimal: some View {
        let light = colorScheme == .light && !tinted
        let colors: [Color] = tinted
            ? [shade(0.35), shade(0.65)]
            : light ? [Color(red: 0.90, green: 0.92, blue: 0.94), Color(red: 0.76, green: 0.79, blue: 0.84)]
                    : [Color(red: 0.18, green: 0.21, blue: 0.25), Color(red: 0.09, green: 0.11, blue: 0.14)]
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                // A soft light from the top corner and a vignette, sized by the frame.
                GeometryReader { proxy in
                    let radius = max(proxy.size.width, proxy.size.height)
                    ZStack {
                        RadialGradient(colors: [.white.opacity(light ? 0.35 : 0.1), .clear],
                                       center: UnitPoint(x: 0.25, y: 0.15), startRadius: 0, endRadius: radius * 0.7)
                        RadialGradient(colors: [.clear, .black.opacity(light ? 0.12 : 0.35)],
                                       center: .center, startRadius: radius * 0.3, endRadius: radius * 0.75)
                    }
                }
            }
    }
}
