import CoreGraphics
import Foundation

enum AppAppearance: String, CaseIterable, Identifiable {
    case automatic, light, dark
    var id: String { rawValue }
    var label: String {
        switch self { case .automatic: "Automatic"; case .light: "Light"; case .dark: "Dark" }
    }
}

/// How characters typed on the software keyboard reach the Mac.
enum SoftwareKeyboardMode: String, CaseIterable, Identifiable {
    /// Send the text itself. Layout-independent; supports accents, emoji, and dictation.
    case unicode
    /// Send real key presses using the Mac's US layout. Some apps, games, terminals, and
    /// virtual machines only respond to these, and they combine with ⌘/⌥/⌃ from the controls.
    case keystrokes
    var id: String { rawValue }
    var label: String { self == .unicode ? "Unicode Text" : "Keystrokes" }
}

nonisolated enum ToolbarDock: String, CaseIterable, Identifiable {
    case topLeft, topRight, bottomLeft, bottomRight
    var id: String { rawValue }
    var isTop: Bool { self == .topLeft || self == .topRight }
    var isLeading: Bool { self == .topLeft || self == .bottomLeft }
    var label: String {
        switch self {
        case .topLeft: "Top Left"
        case .topRight: "Top Right"
        case .bottomLeft: "Bottom Left"
        case .bottomRight: "Bottom Right"
        }
    }
    var symbol: String {
        switch self {
        case .topLeft: "arrow.up.left"
        case .topRight: "arrow.up.right"
        case .bottomLeft: "arrow.down.left"
        case .bottomRight: "arrow.down.right"
        }
    }

    init(top: Bool, leading: Bool) {
        self = top ? (leading ? .topLeft : .topRight) : (leading ? .bottomLeft : .bottomRight)
    }
}

/// Which way the control strip runs from its corner. Saved on this device only, like its corner;
/// nothing saved means `automatic`.
nonisolated enum StripOrientation: String, CaseIterable, Identifiable, Sendable {
    case horizontal, vertical

    static let defaultsKey = "vantage.toolbarOrientation"

    var id: String { rawValue }
    var label: String { self == .horizontal ? "Horizontal" : "Vertical" }
    var symbol: String { self == .horizontal ? "rectangle.split.3x1" : "rectangle.split.1x2" }

    /// Until someone chooses: vertical on an iPhone held upright, where a horizontal strip needs
    /// two rows, and horizontal wherever one row fits (a sideways iPhone, iPad, the Mac).
    static func automatic(isUprightPhone: Bool) -> StripOrientation { isUprightPhone ? .vertical : .horizontal }
}

/// The geometry of dragging the control strip between corners: how far it may go while the
/// finger holds it, and which corner a release lands in.
struct ToolbarPlacement {
    /// Where the strip may sit, in the same space as `frame`.
    var area: CGRect
    /// The strip's resting frame in its current corner.
    var frame: CGRect

    /// The strip follows the finger anywhere inside the area, with a rubber-band past the edges
    /// instead of a hard stop.
    func constrained(_ translation: CGSize) -> CGSize {
        CGSize(width: Self.rubberBand(translation.width, min: area.minX - frame.minX, max: area.maxX - frame.maxX),
               height: Self.rubberBand(translation.height, min: area.minY - frame.minY, max: area.maxY - frame.maxY))
    }

    /// The corner whose quadrant the strip's centre is thrown into. A throw that runs mostly
    /// along one axis only moves along that axis, so a sideways flick that drifts a little
    /// down doesn't also swap top for bottom; the other axis goes by where the finger actually
    /// left the strip.
    ///
    /// A vertical strip names the corner it's in (`from`): most of the screen's height, its centre
    /// is always near the middle, where a nudge would swap top for bottom, so it goes by the end
    /// in the corner instead.
    func corner(translation: CGSize, predicted: CGSize, from dock: ToolbarDock? = nil) -> ToolbarDock {
        var projected = predicted
        let angle = atan2(abs(predicted.height), abs(predicted.width)) * 180 / .pi
        if angle < 25 { projected.height = translation.height }
        if angle > 65 { projected.width = translation.width }
        var held = frame
        if let dock, frame.height > area.height / 3 {
            held.size.height = area.height / 3
            if !dock.isTop { held.origin.y = frame.maxY - held.height }
        }
        let centre = CGPoint(x: held.midX + projected.width, y: held.midY + projected.height)
        return ToolbarDock(top: centre.y < area.midY, leading: centre.x < area.midX)
    }

    /// iOS scroll-view style resistance: the further past the edge, the less it gives.
    static func rubberBand(_ value: CGFloat, min lower: CGFloat, max upper: CGFloat, dimension: CGFloat = 120) -> CGFloat {
        guard lower <= upper else { return value }
        func resist(_ excess: CGFloat) -> CGFloat { (1 - 1 / (excess * 0.55 / dimension + 1)) * dimension }
        if value < lower { return lower - resist(lower - value) }
        if value > upper { return upper + resist(value - upper) }
        return value
    }
}

/// Geometry-driven rules that keep the control strip and top banners from overlapping on tight
/// screens (iPhone, narrow iPad Split View, or an expanded strip at the top) without branching
/// on device kind.
nonisolated enum SessionChromeLayout {
    /// Edge margins (from the physical horizontal screen edges and vertical safe area) for the
    /// floating control strip on iPhone and iPad.
    ///
    /// - iPhone (portrait and landscape): 12 pt top/bottom; horizontally `safeLeading`/`safeTrailing`
    ///   (already trimmed on the side away from the Dynamic Island by `CameraSide.insets`) floored to
    ///   12 pt, so the strip hugs the open edge instead of sitting ~74 pt inboard.
    /// - iPad: 44 pt top to stay below iPadOS window-management / menu-bar gestures, 12 pt on the
    ///   remaining edges (floored above any horizontal safe inset).
    struct ToolbarMargins: Equatable, Sendable {
        var top: CGFloat
        var leading: CGFloat
        var bottom: CGFloat
        var trailing: CGFloat
    }

    static func toolbarMargins(isPhone: Bool, safeLeading: CGFloat, safeTrailing: CGFloat) -> ToolbarMargins {
        let edge: CGFloat = 12
        return ToolbarMargins(
            top: isPhone ? edge : 44,
            leading: max(safeLeading, edge),
            bottom: edge,
            trailing: max(safeTrailing, edge)
        )
    }

    /// Extra top padding for the centered top-banner stack so it clears a visible top-docked
    /// control strip whenever their horizontal spans would collide. Returns 0 when the strip is
    /// hidden, docked at the bottom, or horizontally clear of the banner.
    static func topBannerClearance(
        safeWidth: CGFloat,
        bannerWidth: CGFloat,
        stripFrame: CGRect?,
        dockIsTop: Bool,
        baseTopPadding: CGFloat = 8,
        horizontalGap: CGFloat = 12,
        verticalGap: CGFloat = 8
    ) -> CGFloat {
        guard dockIsTop, let strip = stripFrame, strip.width > 0, strip.height > 0,
              safeWidth > 0, bannerWidth > 0 else { return 0 }
        let clampedBanner = min(bannerWidth, safeWidth)
        let bannerMinX = (safeWidth - clampedBanner) / 2
        let bannerMaxX = bannerMinX + clampedBanner
        let overlapsHorizontally = strip.maxX + horizontalGap > bannerMinX && strip.minX - horizontalGap < bannerMaxX
        guard overlapsHorizontally else { return 0 }
        return max(0, strip.maxY + verticalGap - baseTopPadding)
    }

    /// The narrowest a card (dictation, Live Mic, App Keys, the clipboard offer) can stand beside a
    /// vertical strip; at accessibility sizes the cards need nearly a phone's whole width.
    static func minimumCardWidth(isAccessibilitySize: Bool) -> CGFloat { isAccessibilitySize ? 440 : 290 }

    /// Between the strip and its cards, and between cards.
    static let cardGap: CGFloat = 12

    /// How the strip runs right now. A vertical strip keeps its cards beside it; where that leaves
    /// them too narrow, the strip runs horizontally, with the cards stacked on it, until they go.
    static func stripOrientation(chosen: StripOrientation, areaWidth: CGFloat, verticalStripWidth: CGFloat,
                                 hasCards: Bool, isAccessibilitySize: Bool) -> StripOrientation {
        guard chosen == .vertical, hasCards else { return chosen }
        let beside = areaWidth - verticalStripWidth - cardGap
        return beside >= minimumCardWidth(isAccessibilitySize: isAccessibilitySize) ? .vertical : .horizontal
    }

    /// The rail and floating session panel share the strip's inner edge with its cards.
    /// Move farther in where there's room, otherwise use the space above or below the cards.
    static func besideStrip(_ frame: CGRect, avoiding cards: CGRect?, in safeArea: CGRect,
                            leading: Bool, top: Bool, minimumHeight: CGFloat) -> CGRect {
        guard let cards, !cards.isEmpty, frame.intersects(cards) else { return frame }
        let x = leading ? cards.maxX + cardGap : cards.minX - cardGap - frame.width
        if x >= safeArea.minX, x + frame.width <= safeArea.maxX {
            return CGRect(origin: CGPoint(x: x, y: frame.minY), size: frame.size)
        }
        let start = top ? cards.maxY + cardGap : safeArea.minY
        let end = top ? safeArea.maxY : cards.minY - cardGap
        let height = min(frame.height, end - start)
        guard height >= minimumHeight else { return frame }
        return CGRect(x: frame.minX, y: top ? start : end - height, width: frame.width, height: height)
    }

    /// Room for centred banners to leave on the strip's side when a vertical strip reaches the end
    /// of the screen they're at: moving them below it, as a horizontal strip does, would send them
    /// to the far end. Judged against the widest banner, never the measured one, which this narrows.
    static func bannerSideInset(safeWidth: CGFloat, stripFrame: CGRect?, dockIsLeading: Bool,
                                widestBanner: CGFloat = 560, gap: CGFloat = 4) -> CGFloat {
        guard let strip = stripFrame, strip.width > 0, safeWidth > 0 else { return 0 }
        let inset = (dockIsLeading ? strip.maxX : safeWidth - strip.minX) + gap
        return inset > (safeWidth - widestBanner) / 2 ? max(0, inset) : 0
    }
}

/// What an Apple Pencil squeeze or double-tap does during a session.
///
/// The Pencil is always an absolute pointer — it points at the thing you want — so these are the
/// actions you otherwise have to reach the control strip for.
enum PencilAction: String, CaseIterable, Identifiable, Sendable {
    case none
    case rightClick
    case middleClick
    case collapseControls
    case hideControls
    case showKeyboard

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: "Nothing"
        case .rightClick: "Secondary Click"
        case .middleClick: "Middle Click"
        case .collapseControls: "Collapse Control Strip"
        case .hideControls: "Hide Control Strip"
        case .showKeyboard: "Show Keyboard"
        }
    }

    var symbol: String {
        switch self {
        case .none: "nosign"
        case .rightClick: "contextualmenu.and.pointer.arrow"
        case .middleClick: "pointer.arrow.click"
        case .collapseControls: "rectangle.compress.vertical"
        case .hideControls: "eye.slash"
        case .showKeyboard: "keyboard"
        }
    }
}

/// Settings → Controls → Keyboard on the Mac, read by the session's keyboard capture.
enum MacKeyboardSettings {
    /// On (the default): while a session window is key, shortcuts go to the remote Mac, except
    /// ⌃⌥⌘ chords, which always stay with Vantage.
    static let captureShortcutsKey = "vantage.mac.captureShortcuts"
    /// Sends ⌃ for ⌘ and ⌘ for ⌃.
    static let swapCommandControlKey = "vantage.mac.swapCommandControl"
}

/// Direct Touch became the default on iPhone and iPad. Devices used before then may have Trackpad
/// saved from when it was the default, so the first launch moves everyone over, once: Trackpad
/// chosen afterwards stays. A launch that pins the mode (`-vantage.touchMode trackpad`, for tests)
/// is left alone and doesn't count.
nonisolated enum TouchModeMigration {
    static let migratedKey = "vantage.defaultsMigrated.directTouchV1"

    static func run(in defaults: UserDefaults = .standard) {
        run(in: defaults, launchArguments: defaults.volatileDomain(forName: UserDefaults.argumentDomain))
    }

    static func run(in defaults: UserDefaults, launchArguments: [String: Any]) {
        guard !defaults.bool(forKey: migratedKey), launchArguments[ScreenSessionModel.touchModeKey] == nil else { return }
        // Only overwrite an existing saved mode; a fresh install already defaults to Direct Touch
        // and shouldn't write a preference key that What's New reads as earlier use.
        if defaults.object(forKey: ScreenSessionModel.touchModeKey) != nil {
            defaults.set(InputController.TouchMode.direct.rawValue, forKey: ScreenSessionModel.touchModeKey)
        }
        defaults.set(true, forKey: migratedKey)
    }
}

/// App Mode overlays the session choice until a person explicitly changes it.
nonisolated struct ControlStripCollapseState {
    private var collapsed: Bool
    private var appMode = false
    private var manuallyExpanded = false

    init(collapsed: Bool) { self.collapsed = collapsed }

    var isCollapsed: Bool { appMode || collapsed }
    var canAutoCollapse: Bool { !isCollapsed && !manuallyExpanded }

    mutating func choose(_ value: Bool) {
        appMode = false
        collapsed = value
        if !value { manuallyExpanded = true }
    }

    mutating func collapseAutomatically() {
        if canAutoCollapse { collapsed = true }
    }

    /// Collapses after an explicit one-shot action on a compact screen without writing the saved
    /// preference or being permanently disabled by an earlier manual expand.
    mutating func collapseForAction() {
        if !isCollapsed { collapsed = true }
    }

    mutating func setAppMode(_ active: Bool) { appMode = active }
}

nonisolated struct ViewportResizeCoalescer {
    private var previous: ContinuousClock.Instant?

    mutating func delay(at now: ContinuousClock.Instant = .now) -> Duration {
        defer { previous = now }
        guard let previous, now - previous < .milliseconds(1200) else { return .milliseconds(150) }
        return .milliseconds(450)
    }
}
