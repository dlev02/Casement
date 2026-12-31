import SwiftUI
import VantageCore

/// The strip's Apps item: the front few apps' icons fanned like a small deck. While the rail is
/// open the deck has lifted off into it, so only an empty outline stays behind.
struct AppsStackGlyph: View {
    let apps: RemoteApps
    var isLifted = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let stack = apps.stackApps
        ZStack {
            if stack.isEmpty || isLifted {
                // Nothing to show yet, or the deck is out in the rail: its place stays marked.
                Image(systemName: StripItem.apps.symbol)
                    .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
            if !stack.isEmpty {
                ForEach(Array(stack.enumerated().reversed()), id: \.element.id) { index, app in
                    AppIconImage(apps: apps, app: app, size: 22)
                        .rotationEffect(.degrees(isLifted ? 0 : Self.fan[index].angle))
                        .offset(x: isLifted ? 0 : Self.fan[index].x, y: isLifted ? -4 : Self.fan[index].y)
                        .scaleEffect(isLifted ? 0.6 : 1)
                        .opacity(isLifted ? 0 : 1)
                }
            }
        }
        .frame(width: 30, height: 30)
        // The strip's button names it ("Apps"); the icons' images were read out as "Hdr".
        .accessibilityHidden(true)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0.2), value: isLifted)
        .animation(reduceMotion ? nil : .spring(duration: 0.35, bounce: 0.15), value: stack.map(\.id))
    }

    /// Front, middle, back: the back two lean out either side, a little lower.
    private static let fan: [(angle: Double, x: CGFloat, y: CGFloat)] = [(0, 0, -1), (-12, -6, 2), (12, 6, 2)]
}

/// One app's icon from the cache, or a quiet placeholder of the same shape until it arrives.
struct AppIconImage: View {
    let apps: RemoteApps
    let app: RunningApp
    let size: CGFloat

    var body: some View {
        _ = apps.iconRevision // redraw when icons arrive
        return Group {
            if let image = apps.icon(for: app) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    // A macOS icon has a clear margin of about 9% round its tile; take a little
                    // of it back so the tile reads at nearly `size`, still clear of its neighbours.
                    .scaledToFit()
                    .scaleEffect(1.06)
            } else {
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                    .fill(.secondary.opacity(0.35))
                    .padding(size * 0.04)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

#if os(iOS)
/// The computer's running apps in a Liquid Glass rail, scrollable, the front app marked. Opening
/// pulls the rail out of the strip's stack (`origin`) like a pill stretching: glass and icons start
/// folded on the stack and spread along the rail in one smooth spring, a few milliseconds apart;
/// closing folds them back. Reduce Motion fades instead.
struct AppsRail: View {
    let apps: RemoteApps
    let axis: Axis
    /// The side of each icon the front app's dot goes on: toward the picture.
    var markEdge: Edge = .trailing
    /// The stack's centre in this view's coordinates; nil (opened from the menu) grows from the
    /// rail's own leading end.
    let origin: CGPoint?
    /// The rail should be open; when this turns false it closes, then calls `onClosed`.
    let isOpen: Bool
    let computerName: String
    let onPick: (RunningApp) -> Void
    let onHide: (RunningApp) -> Void
    let onQuit: (RunningApp) -> Void
    var isPinned: (RunningApp) -> Bool = { _ in false }
    var onPin: ((RunningApp) -> Void)?
    var onUnpin: ((RunningApp) -> Void)?
    let onDismiss: () -> Void
    let onClosed: () -> Void

    @State private var expanded = false
    /// The icons are in place, so the rail can clip its scrolling content again.
    @State private var settled = false
    @State private var scrollOffset: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let iconSize: CGFloat = 48
    static let spacing: CGFloat = 8
    static let padding: CGFloat = 7
    static var thickness: CGFloat { iconSize + padding * 2 }

    /// The rail's length for `count` icons.
    static func length(for count: Int) -> CGFloat {
        CGFloat(count) * iconSize + CGFloat(max(count - 1, 0)) * spacing + padding * 2
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ScrollView(axis == .vertical ? .vertical : .horizontal, showsIndicators: false) {
                stack(in: size)
                    .padding(Self.padding)
            }
            // Clipping is off while icons fly in from the stack, outside the rail; settled, the
            // rail clips to its own rounded shape.
            .scrollClipDisabled()
            .clipShape(settled ? AnyShape(railShape) : AnyShape(Rectangle().inset(by: -2000)))
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                axis == .vertical ? geometry.contentOffset.y : geometry.contentOffset.x
            } action: { _, offset in scrollOffset = offset }
            .background {
                railShape
                    .fill(.clear)
                    .glassEffect(.regular, in: railShape)
                    .scaleEffect(x: expanded || reduceMotion || axis == .vertical ? 1 : squeeze(in: size),
                                 y: expanded || reduceMotion || axis == .horizontal ? 1 : squeeze(in: size),
                                 anchor: glassAnchor(in: size))
                    .offset(expanded || reduceMotion ? .zero : lift(in: size))
                    .animation(reduceMotion ? .easeInOut(duration: 0.15)
                               : expanded ? .spring(duration: Self.openDuration, bounce: 0.05) : .spring(duration: Self.closeDuration, bounce: 0),
                               value: expanded)
                    .opacity(expanded ? 1 : 0)
                    .animation(reduceMotion ? .easeInOut(duration: 0.15) : .easeOut(duration: expanded ? 0.07 : 0.12), value: expanded)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Apps on \(computerName)")
        .accessibilityAction(.escape, onDismiss)
        .onAppear { if isOpen { open() } }
        .onChange(of: isOpen) { _, open in if open { self.open() } else { close() } }
    }

    private var railShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Self.thickness / 2, style: .continuous)
    }

    @ViewBuilder private func stack(in size: CGSize) -> some View {
        let layout = axis == .vertical ? AnyLayout(VStackLayout(spacing: Self.spacing)) : AnyLayout(HStackLayout(spacing: Self.spacing))
        layout {
            ForEach(Array(apps.apps.enumerated()), id: \.element.id) { index, app in
                icon(app, index: index, in: size)
            }
        }
    }

    private func icon(_ app: RunningApp, index: Int, in size: CGSize) -> some View {
        Button { onPick(app) } label: {
            AppIconImage(apps: apps, app: app, size: Self.iconSize)
                .opacity(app.isHidden ? 0.5 : 1)
                .overlay(alignment: Alignment(horizontal: markEdge == .leading ? .leading : markEdge == .trailing ? .trailing : .center,
                                              vertical: markEdge == .top ? .top : markEdge == .bottom ? .bottom : .center)) {
                    if app.isFront { frontMark }
                }
        }
        .buttonStyle(RailIconStyle())
        .offset(expanded || reduceMotion ? .zero : travel(index: index, in: size))
        .scaleEffect(expanded || reduceMotion ? 1 : 0.65)
        .animation(animation(for: index), value: expanded)
        // Only the icons that land in view fly; the rest are there once the rail settles. They're
        // solid within a few frames, as the stack is, rather than fading the whole way.
        .opacity(expanded && (settled || isInView(index, in: size)) ? 1 : 0)
        // Out of view, an icon simply goes when the rail starts closing (unclipped, a fade would
        // show it past the rail's end).
        .animation(!isInView(index, in: size) ? nil
                   : reduceMotion ? .easeInOut(duration: 0.15) : .easeOut(duration: expanded ? 0.07 : 0.12), value: expanded)
        .contextMenu {
            if let bundleID = app.bundleID, !bundleID.isEmpty, (isPinned(app) ? onUnpin != nil : onPin != nil) {
                if isPinned(app), let onUnpin {
                    Button { onUnpin(app) } label: { Label("Unpin from Casement", systemImage: "pin.slash") }
                } else if let onPin {
                    Button { onPin(app) } label: { Label("Pin to Casement", systemImage: "pin") }
                }
                Divider()
            }
            Button { onHide(app) } label: { Label("Hide \(app.name)", systemImage: "eye.slash") }
            Button(role: .destructive) { onQuit(app) } label: { Label("Quit \(app.name)", systemImage: "xmark") }
        }
        .accessibilityLabel(app.name)
        .accessibilityValue(app.isFront ? "Front" : app.isHidden ? "Hidden" : "")
        .accessibilityAddTraits(app.isFront ? .isSelected : [])
        .accessibilityAction(named: "Hide") { onHide(app) }
        .accessibilityAction(named: "Quit") { onQuit(app) }
        .accessibilityShowsLargeContentViewer {
            AppIconImage(apps: apps, app: app, size: Self.iconSize)
            Text(app.name)
        }
        .accessibilityIdentifier("session.apps.\(app.name)")
    }

    /// A dot beside (or under) the front app, like the Dock's, centred in the rail's margin.
    private var frontMark: some View {
        let shift = Self.padding / 2 + 2
        return Circle()
            .fill(.primary)
            .frame(width: 4, height: 4)
            .offset(x: markEdge == .trailing ? shift : markEdge == .leading ? -shift : 0,
                    y: markEdge == .bottom ? shift : markEdge == .top ? -shift : 0)
            .accessibilityHidden(true)
    }

    /// The point on the rail nearest the stack: the rail stretches out of it like a pill pulled
    /// from the deck, and folds back into it.
    private func anchor(in size: CGSize) -> CGPoint {
        guard let origin else { return axis == .vertical ? CGPoint(x: size.width / 2, y: 0) : CGPoint(x: 0, y: size.height / 2) }
        return axis == .vertical
            ? CGPoint(x: size.width / 2, y: min(max(origin.y, 0), size.height))
            : CGPoint(x: min(max(origin.x, 0), size.width), y: size.height / 2)
    }

    /// How far the folded rail sits from where it opens: at the stack itself.
    private func lift(in size: CGSize) -> CGSize {
        guard let origin else { return .zero }
        let anchor = anchor(in: size)
        return CGSize(width: origin.x - anchor.x, height: origin.y - anchor.y)
    }

    /// Folded, the rail is about as long as it is thick (the size of the stack).
    private func squeeze(in size: CGSize) -> CGFloat {
        let length = axis == .vertical ? size.height : size.width
        return length > 0 ? min(1, Self.thickness / length) : 1
    }

    /// Where icon `index` starts from: its place in the rail folded into the anchor, with the
    /// whole fold sitting on the stack.
    private func travel(index: Int, in size: CGSize) -> CGSize {
        let along = Self.padding + CGFloat(index) * (Self.iconSize + Self.spacing) + Self.iconSize / 2 - scrollOffset
        let slot = axis == .vertical ? CGPoint(x: size.width / 2, y: along) : CGPoint(x: along, y: size.height / 2)
        let anchor = anchor(in: size), lift = lift(in: size), squeeze = squeeze(in: size)
        let folded = CGPoint(x: anchor.x + (slot.x - anchor.x) * squeeze, y: anchor.y + (slot.y - anchor.y) * squeeze)
        return CGSize(width: folded.x - slot.x + lift.width, height: folded.y - slot.y + lift.height)
    }

    /// Icon `index` sits wholly inside the rail at the current scroll position (one the rail's end
    /// cuts appears once the rail clips).
    private func isInView(_ index: Int, in size: CGSize) -> Bool {
        let start = Self.padding + CGFloat(index) * (Self.iconSize + Self.spacing) - scrollOffset
        let length = axis == .vertical ? size.height : size.width
        return start >= 0 && start + Self.iconSize <= length
    }

    /// The glass stretches out of the anchor.
    private func glassAnchor(in size: CGSize) -> UnitPoint {
        guard size.width > 0, size.height > 0 else { return .center }
        let anchor = anchor(in: size)
        return UnitPoint(x: anchor.x / size.width, y: anchor.y / size.height)
    }

    /// Out: one smooth stretch, most of the way in 150 ms and settled by about 250, each icon a
    /// few milliseconds behind the one before so the stretch ripples. Back: quicker, no bounce.
    private func animation(for index: Int) -> Animation {
        if reduceMotion { return .easeInOut(duration: 0.15) }
        let step = Double(min(index, 7))
        return expanded
            ? .spring(duration: Self.openDuration, bounce: 0.05).delay(step * 0.008)
            : .spring(duration: Self.closeDuration, bounce: 0).delay((7 - step) * 0.005)
    }

    static let openDuration = 0.26
    static let closeDuration = 0.22

    private func open() {
        settled = false
        expanded = true
        Task {
            try? await Task.sleep(for: .seconds(reduceMotion ? 0.15 : Self.openDuration + 0.06 + 0.05))
            if expanded { settled = true }
        }
    }

    private func close() {
        settled = false
        expanded = false
        Task {
            try? await Task.sleep(for: .seconds(reduceMotion ? 0.15 : Self.closeDuration + 0.035 + 0.03))
            if !expanded { onClosed() }
        }
    }
}

/// A rail icon presses in a little under the finger, with no chrome of its own.
private struct RailIconStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.88 : 1)
            .animation(.snappy(duration: 0.16), value: configuration.isPressed)
            .contentShape(.rect(cornerRadius: 12))
    }
}

/// Where the rail goes, worked out from the screen, its safe area, the strip and the stack.
/// Everything is in the session's full-screen coordinates (under the safe area).
struct AppsRailPlacement: Equatable {
    var frame: CGRect
    var axis: Axis

    /// Where the front app's dot goes: the side facing the middle of the screen.
    func markEdge(in screen: CGSize) -> Edge {
        axis == .vertical ? (frame.midX < screen.width / 2 ? .trailing : .leading)
                          : (frame.midY < screen.height / 2 ? .bottom : .top)
    }

    /// A phone held sideways: a column down the strip's side, just inside the camera's inset in
    /// the band the picture leaves empty, running from the strip to the far end. Everywhere else (a phone upright, iPad, a folded iPhone Duo):
    /// a row by the strip, on the side facing the picture, as long as the apps need and no longer
    /// than the screen allows. Above the keyboard when it's up, since the strip is.
    /// A vertical strip has it alongside, on the picture's side, from the same corner.
    static func make(screen: CGSize, insets: EdgeInsets, strip: CGRect?, dockIsLeading: Bool, dockIsTop: Bool,
                     isStripVertical: Bool = false, cards: CGRect? = nil,
                     isPhoneLandscape: Bool, pictureBottom: CGFloat?, count: Int) -> AppsRailPlacement {
        let thickness = AppsRail.thickness
        let wanted = AppsRail.length(for: max(count, 1))
        if isStripVertical, pictureBottom == nil, let strip {
            let top = max(insets.top, 8), bottom = screen.height - max(insets.bottom, 8)
            let height = max(0, min(wanted, bottom - top))
            let y = dockIsTop ? min(max(strip.minY, top), bottom - height) : max(min(strip.maxY, bottom) - height, top)
            let frame = CGRect(x: dockIsLeading ? strip.maxX + 10 : strip.minX - 10 - thickness, y: y,
                               width: thickness, height: height)
            let safe = CGRect(x: insets.leading, y: top, width: screen.width - insets.leading - insets.trailing, height: bottom - top)
            return AppsRailPlacement(frame: SessionChromeLayout.besideStrip(frame, avoiding: cards, in: safe,
                                                                          leading: dockIsLeading, top: dockIsTop, minimumHeight: thickness),
                                     axis: .vertical)
        }
        if isPhoneLandscape {
            // Just inside the camera's inset, clear of the Dynamic Island, over the edge of the
            // band the picture leaves; between the strip and the far end of the screen.
            let x = dockIsLeading ? insets.leading + 2 : screen.width - insets.trailing - 2 - thickness
            var top = max(insets.top, 8)
            var bottom = screen.height - max(insets.bottom, 8)
            if let strip {
                if dockIsTop { top = max(top, strip.maxY + 8) } else { bottom = min(bottom, strip.minY - 8) }
            }
            if bottom - top >= AppsRail.length(for: 2) {
                let height = min(wanted, bottom - top)
                // Against the strip's end, so the icons have the least way to travel.
                let y = dockIsTop ? top : bottom - height
                return AppsRailPlacement(frame: CGRect(x: x, y: y, width: thickness, height: height), axis: .vertical)
            }
            // The keyboard is up and the strip has risen over it: the far edge is free, top to keyboard.
            let farX = dockIsLeading ? screen.width - insets.trailing - 2 - thickness : insets.leading + 2
            let farTop = max(insets.top, 8), farBottom = screen.height - max(insets.bottom, 8)
            if farBottom - farTop >= AppsRail.length(for: 2) {
                let height = min(wanted, farBottom - farTop)
                return AppsRailPlacement(frame: CGRect(x: farX, y: farBottom - height, width: thickness, height: height), axis: .vertical)
            }
        }
        let side: CGFloat = 12
        let left = insets.leading + side, right = screen.width - insets.trailing - side
        let width = min(wanted, right - left)
        let x = dockIsLeading ? left : right - width
        let lowest = insets.top + 4, highest = screen.height - insets.bottom - thickness - 4
        var y: CGFloat
        if let pictureBottom {
            y = pictureBottom - 10 - thickness // tabletop: along the bottom of the upright half
        } else if let strip {
            let above = strip.minY - 10 - thickness, below = strip.maxY + 10
            // The side facing the picture, unless there's no room there (the keyboard pushed the
            // strip up against the top).
            y = dockIsTop ? (below <= highest ? below : above) : (above >= lowest ? above : below <= highest ? below : max(above, lowest))
        } else {
            y = dockIsTop ? insets.top + 64 : screen.height - insets.bottom - 70 - thickness
        }
        y = min(max(y, lowest), max(highest, lowest))
        return AppsRailPlacement(frame: CGRect(x: x, y: y, width: width, height: thickness), axis: .horizontal)
    }
}
#endif
