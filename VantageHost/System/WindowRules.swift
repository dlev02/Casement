import CoreGraphics
import Foundation

nonisolated struct StageManagerState: Equatable, Sendable {
    var isEnabled: Bool
    var autoHide: Bool
    var dockOnLeft: Bool
    var measuredStripWidth: CGFloat? = nil
}

nonisolated struct StageManagerLayout: Equatable, Sendable {
    enum Side: Sendable { case left, right }
    static let baseline: CGFloat = 232
    let side: Side
    let width: CGFloat

    init?(_ state: StageManagerState?) {
        guard let state, state.isEnabled, !state.autoHide else { return nil }
        side = state.dockOnLeft ? .right : .left
        width = max(Self.baseline, Self.clamp(state.measuredStripWidth ?? Self.baseline))
    }

    private static func clamp(_ width: CGFloat) -> CGFloat { min(260, max(140, width)) }

    /// WindowManager layer-zero tiles, in global display points. No tiles means unknown.
    static func measureStripWidth(from tileFrames: [CGRect], in screenFrame: CGRect, stripOnRight: Bool) -> CGFloat? {
        tileFrames.compactMap { tile -> CGFloat? in
            guard (48...260).contains(tile.width), tile.height >= 40,
                  screenFrame.contains(CGPoint(x: tile.midX, y: tile.midY)) else { return nil }
            let edge = stripOnRight ? screenFrame.maxX - tile.minX : tile.maxX - screenFrame.minX
            return edge <= 320 ? edge : nil
        }.max().map { clamp($0 + 14) }
    }
}

/// Tile widths fluctuate with the front app. Only a new configuration can shrink a reserve.
nonisolated struct StageManagerReserves {
    private var state: StageManagerState?
    private var displays: [CGDirectDisplayID: CGRect] = [:]
    private(set) var widths: [CGDirectDisplayID: CGFloat] = [:]

    mutating func configure(_ state: StageManagerState?, displays: [CGDirectDisplayID: CGRect]) {
        guard state != self.state || displays != self.displays else { return }
        self.state = state
        self.displays = displays
        widths.removeAll()
    }

    mutating func grow(_ id: CGDirectDisplayID, measured: CGFloat) {
        widths[id] = max(widths[id] ?? StageManagerLayout.baseline, min(260, measured))
    }
}

/// The CG frame is still usable for App Mode when AX cannot distinguish two filled windows.
/// A traffic-light action, in contrast, always needs a unique match.
nonisolated enum WindowMatch<Key> {
    case none, ambiguous, matched(Key)

    static func resolve(_ windows: [Key], bounds: CGRect, frame: (Key) -> CGRect?,
                        focused: () -> Key? = { nil }, main: () -> Key? = { nil }) -> Self {
        func matches(_ key: Key) -> Bool {
            frame(key).map { WindowFillRule.isSame($0, bounds, tolerance: 3) } ?? false
        }
        var first: Key?
        for window in windows where matches(window) {
            if first != nil {
                if let key = focused(), matches(key) { return .matched(key) }
                if let key = main(), matches(key) { return .matched(key) }
                return .ambiguous
            }
            first = window
        }
        return first.map(Self.matched) ?? .none
    }
}

/// What Fill Windows needs to know about a window, read through Accessibility (`WindowAssist`).
nonisolated struct WindowTraits: Equatable, Sendable {
    var role: String?
    var subrole: String?
    var isFullScreen = false
    var isMinimized = false
    var isModal = false
    /// `AXPosition` and `AXSize` are settable.
    var canMove = true
    var canResize = true
}

/// Keep the strip boundary in force at minimize time. New tiles can widen it while
/// the window is in the Dock, without changing the physical display.
nonisolated struct MinimizedWindow: Equatable, Sendable {
    let frame: CGRect
    let usable: CGRect
    let displayID: CGDirectDisplayID
    let screen: CGRect
    let stripOnRight: Bool

    func restoreOrigin(current: CGRect, displayID: CGDirectDisplayID, screen: CGRect, usable: CGRect) -> CGPoint? {
        guard self.displayID == displayID, WindowFillRule.isSame(self.screen, screen),
              stripOnRight ? usable.maxX < screen.maxX : usable.minX > screen.minX else { return nil }
        return WindowFillRule.stageManagerRestoreOrigin(previous: frame, current: current, usableFrame: self.usable,
                                                         stripOnRight: stripOnRight)
    }
}

/// The rules Fill Windows follows, kept apart from Accessibility so they can be checked alone.
nonisolated enum WindowFillRule {
    static func usableFrame(visibleFrame: CGRect, screenFrame: CGRect, stageManager: StageManagerState?,
                            ignoreStageManager: Bool = false) -> CGRect {
        guard !ignoreStageManager, let strip = StageManagerLayout(stageManager) else { return visibleFrame }
        let remaining = screenFrame.divided(atDistance: strip.width, from: strip.side == .left ? .minXEdge : .maxXEdge).remainder
        let target = remaining.intersection(visibleFrame)
        return target.width >= 860 ? target : visibleFrame
    }

    /// Only undo the sideways jump across the strip. Never resize or return to a vanished screen.
    static func stageManagerRestoreOrigin(previous: CGRect, current: CGRect, usableFrame: CGRect,
                                          stripOnRight: Bool) -> CGPoint? {
        let tolerance: CGFloat = 2
        let allowed = usableFrame.insetBy(dx: -tolerance, dy: -tolerance)
        guard abs(previous.width - current.width) <= tolerance, abs(previous.height - current.height) <= tolerance,
              abs(previous.minY - current.minY) <= tolerance,
              allowed.contains(previous), usableFrame.intersects(current),
              allowed.contains(CGRect(origin: previous.origin, size: current.size)),
              stripOnRight ? current.maxX > allowed.maxX : current.minX < allowed.minX else { return nil }
        return previous.origin
    }

    /// Only an ordinary window that can be moved and resized: never a sheet, dialog, panel,
    /// floating window, a window in full screen (its own Space) or a minimized one.
    static func isEligible(_ window: WindowTraits) -> Bool {
        window.role == "AXWindow" && window.subrole == "AXStandardWindow"
            && !window.isFullScreen && !window.isMinimized && !window.isModal
            && window.canMove && window.canResize
    }

    /// A screen's visible frame (AppKit: origin at the bottom left of the main display, y up,
    /// below the menu bar and clear of the Dock) in Accessibility's coordinates (origin at the
    /// top left of the main display, y down), which is what `AXPosition`/`AXSize` take.
    static func accessibilityFrame(ofVisibleFrame visible: CGRect, mainDisplayHeight: CGFloat) -> CGRect {
        CGRect(x: visible.minX, y: mainDisplayHeight - visible.maxY, width: visible.width, height: visible.height)
    }

    /// The screen a window fills: `preferred` when given (Casement's virtual display, the one a
    /// device is watching), else the one it overlaps most, else the one nearest its centre.
    /// Frames are all in the same coordinates. Nil only when there are no screens.
    static func screen(for window: CGRect, among screens: [CGRect], preferring preferred: Int? = nil) -> Int? {
        guard !screens.isEmpty else { return nil }
        if let preferred, screens.indices.contains(preferred) { return preferred }
        let overlaps = screens.map { screen -> CGFloat in
            let shared = screen.intersection(window)
            return shared.isNull ? 0 : shared.width * shared.height
        }
        if let best = overlaps.indices.max(by: { overlaps[$0] < overlaps[$1] }), overlaps[best] > 0 { return best }
        let centre = CGPoint(x: window.midX, y: window.midY)
        return screens.indices.min { distance(centre, screens[$0]) < distance(centre, screens[$1]) }
    }

    private static func distance(_ point: CGPoint, _ rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }

    /// Two frames are the same place, give or take what an app rounds a frame to (a terminal
    /// snaps its size to whole character cells, so it may stop a little short).
    static func isSame(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 2) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }
}

/// The windows Fill Windows changed, so it fills each one once and can put them back. A window
/// the person moves or resizes after it was filled is theirs: it's never filled again while the
/// option stays on, and it isn't put back when the option goes off, unless the screen it was
/// filled to changes shape or goes (`refits`).
nonisolated struct WindowFillLedger<Key: Hashable> {
    struct Entry: Equatable {
        /// Where the window was before Fill Windows first moved it, put back when it goes off.
        var original: CGRect
        /// Where the window ended up (an app may stop short of the target).
        var filled: CGRect
        /// The visible frame it was filled to.
        var target: CGRect
        var displayFrame: CGRect
    }

    /// Windows remembered at most, oldest forgotten first (an app that opens and closes windows
    /// all day mustn't grow this without end).
    let limit: Int
    private(set) var entries: [Key: Entry] = [:]
    private var order: [Key] = []

    init(limit: Int = 256) {
        self.limit = max(1, limit)
    }

    /// A window that hasn't been filled while the option was on.
    func shouldFill(_ key: Key) -> Bool { entries[key] == nil }

    /// The window was moved from `original` to `filled` (or was already there), aiming for
    /// `target` (`filled` when not given).
    mutating func recordFill(_ key: Key, original: CGRect, filled: CGRect, target: CGRect? = nil, displayFrame: CGRect? = nil) {
        if entries[key] == nil { order.append(key) }
        entries[key] = Entry(original: original, filled: filled, target: target ?? filled, displayFrame: displayFrame ?? target ?? filled)
        while order.count > limit {
            entries[order.removeFirst()] = nil
        }
    }

    /// The screens changed (a rotated device, a new Display Size, the virtual display made again
    /// or gone): the filled windows to fill again, each with its frame now and its new target,
    /// given the screens' visible frames now (and the one to prefer, as `WindowFillRule.screen`).
    /// When `prioritizing` names a window in the ledger (the focused window the person is looking
    /// at), it comes first so background windows never delay it.
    /// A window whose screen changed shape or went is filled again wherever macOS put it. One whose
    /// screen is still there is filled again only if it's still where it was put and now belongs
    /// on another screen (the virtual display arrived); otherwise it's the person's. A window gone
    /// (`currentFrame` nil) is skipped.
    func refits(currentFrame: (Key) -> CGRect?, screens: [CGRect], displayFrames: [CGRect]? = nil,
                preferring preferred: Int? = nil,
                prioritizing first: Key? = nil)
        -> [(key: Key, frame: CGRect, target: CGRect)] {
        let ordered = keys(prioritizing: first)
        return ordered.compactMap { key in
            guard let entry = entries[key], let now = currentFrame(key),
                  let index = WindowFillRule.screen(for: now, among: screens, preferring: preferred) else { return nil }
            let wanted = screens[index]
            guard !WindowFillRule.isSame(wanted, entry.target) else { return nil }
            let screenRemains = (displayFrames ?? screens).contains { WindowFillRule.isSame($0, entry.displayFrame) }
            guard !screenRemains || WindowFillRule.isSame(now, entry.filled) else { return nil }
            return (key, now, wanted)
        }
    }

    /// A filled window was filled again: it keeps the frame it had before the first fill, to go
    /// back to.
    mutating func refilled(_ key: Key, filled: CGRect, target: CGRect, displayFrame: CGRect? = nil) {
        entries[key]?.filled = filled
        entries[key]?.target = target
        entries[key]?.displayFrame = displayFrame ?? target
    }

    /// The window closed (or its app quit).
    mutating func forget(_ key: Key) {
        guard entries.removeValue(forKey: key) != nil else { return }
        order.removeAll { $0 == key }
    }

    /// Check and restore one window at a time so an unresponsive app doesn't delay every write.
    func restoration(for key: Key, current: CGRect) -> CGRect? {
        guard let entry = entries[key], WindowFillRule.isSame(current, entry.filled),
              !WindowFillRule.isSame(entry.original, entry.filled) else { return nil }
        return entry.original
    }

    func keys(prioritizing first: Key?) -> [Key] {
        guard let first, entries[first] != nil else { return order }
        return [first] + order.filter { $0 != first }
    }
}

/// The same virtual display can come back with a new ID. Keep manual placements only
/// while the screens still have the same size and position.
nonisolated struct ManualPlacements<Key: Hashable & Sendable>: Sendable {
    private var geometry: [CGRect] = []
    private var keys: [Key] = []

    mutating func configure(_ screens: [CGRect]) {
        guard geometry != screens else { return }
        geometry = screens
        keys.removeAll()
    }

    mutating func contains(_ key: Key, screens: [CGRect]) -> Bool {
        configure(screens)
        return keys.contains(key)
    }

    mutating func remember(_ key: Key, screens: [CGRect]) {
        guard !contains(key, screens: screens) else { return }
        keys.append(key)
        if keys.count > 256 { keys.removeFirst() }
    }
}

/// Which focused elements take typing, for the keyboard that comes up for text fields, and
/// whether a focus change right after a click answers that click.
nonisolated enum TextFocusRule {
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    static let textSubroles: Set<String> = ["AXSecureTextField", "AXSearchField"]
    /// Terminals: their text area takes typing, but Accessibility can't set its value, exactly
    /// like a read-only text view (checked on Terminal, macOS 27.2).
    static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm",
    ]
    /// How long after a click a focus change is still that click's answer (a little longer than
    /// the device's own second, so the two never disagree at the edge).
    static let clickWindow: Duration = .milliseconds(1200)
    /// Points around a text field that still count as clicking it (its padding, a finger's slop).
    static let clickSlop: CGFloat = 12

    /// An enabled text field, text area, search field, combo box or secure field whose value can be
    /// set; a read-only text view (a transcript, a log, selectable text) or a disabled field can't.
    /// A terminal's text area counts though its value can't be set (`isTerminal`). `isEditable` is a
    /// web page's editable area: a plain group whose `AXEditableAncestor` can be typed into.
    static func isTextInput(role: String?, subrole: String?, isEditable: Bool = false, isValueSettable: Bool,
                            isEnabled: Bool = true, isTerminal: Bool = false) -> Bool {
        guard isEnabled else { return false }
        let hasTextRole = role.map(textRoles.contains) == true || subrole.map(textSubroles.contains) == true
        if hasTextRole { return isValueSettable || (isTerminal && role == "AXTextArea") }
        return isEditable
    }

    enum ClickMatch: Equatable, Sendable { case inside, outside, unknown }

    /// Where a click landed against the focused text field's frame (both in Accessibility's
    /// coordinates). A Copy or toolbar button that hands focus back to a chat's composer lands
    /// outside it; `unknown` when the field has no usable frame.
    static func match(click: CGPoint, fieldFrame: CGRect?) -> ClickMatch {
        guard let fieldFrame, fieldFrame.width > 0, fieldFrame.height > 0 else { return .unknown }
        return fieldFrame.insetBy(dx: -clickSlop, dy: -clickSlop).contains(click) ? .inside : .outside
    }
}

/// A prompt can be described by geometry only. Nil means it isn't a recognized prompt.
nonisolated enum PromptRule {
    static let systemOwners: Set<String> = [
        "SecurityAgent", "coreautha", "LocalAuthenticationRemoteService", "universalAccessAuthWarn",
        "CoreServicesUIAgent", "UserNotificationCenter",
    ]

    struct SecureInput: Sendable {
        let active: Bool
        let pid: pid_t?
        let executable: String

        func allows(_ candidate: pid_t, requireOwner: Bool = false) -> Bool {
            guard active else { return false }
            guard let pid else { return !requireOwner }
            if pid == candidate { return true }
            let name = (executable as NSString).lastPathComponent
            return ["SecurityAgent", "coreautha", "LocalAuthenticationRemoteService", "loginwindow"].contains(name)
                && PromptRule.systemPath(executable, owner: name)
        }
    }

    private static func systemPath(_ executable: String, owner: String) -> Bool {
        (executable.hasPrefix("/System/Library/") || executable.hasPrefix("/usr/libexec/"))
            && executable.hasSuffix("/" + owner)
    }

    static func acceptsPassword(owner: String, executable: String, pid: pid_t, verifiedLittleSnitch: Bool,
                                frame: CGRect, layer: Int, display: CGRect, secureInput: SecureInput) -> Bool? {
        guard layer >= 0, frame.intersects(display), frame.width >= 48, frame.height >= 40 else { return nil }
        if verifiedLittleSnitch {
            guard frame.width >= 300, frame.height >= 160,
                  !(frame.minY <= display.minY + 48 && frame.width <= 440) else { return nil }
            return false
        }
        guard systemPath(executable, owner: owner) else { return nil }
        switch owner {
        case "SecurityAgent", "coreautha", "LocalAuthenticationRemoteService", "universalAccessAuthWarn", "CoreServicesUIAgent":
            return secureInput.allows(pid)
        case "UserNotificationCenter":
            let banner = frame.maxX >= display.maxX - 48 && frame.minY <= display.minY + 80
                && frame.width <= 440 && frame.height <= 160
            guard frame.width >= 200, frame.height >= 100, !banner else { return nil }
            return false
        default: return nil
        }
    }

    static func normalized(_ frame: CGRect, in display: CGRect) -> CGRect? {
        let clipped = frame.intersection(display)
        guard !display.isEmpty, !clipped.isEmpty else { return nil }
        return CGRect(x: (clipped.minX - display.minX) / display.width,
                      y: (clipped.minY - display.minY) / display.height,
                      width: clipped.width / display.width, height: clipped.height / display.height)
    }
}
