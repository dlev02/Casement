import CoreGraphics
import Foundation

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

/// The rules Fill Windows follows, kept apart from Accessibility so they can be checked alone.
nonisolated enum WindowFillRule {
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
    mutating func recordFill(_ key: Key, original: CGRect, filled: CGRect, target: CGRect? = nil) {
        if entries[key] == nil { order.append(key) }
        entries[key] = Entry(original: original, filled: filled, target: target ?? filled)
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
    func refits(currentFrame: (Key) -> CGRect?, screens: [CGRect], preferring preferred: Int? = nil,
                prioritizing first: Key? = nil)
        -> [(key: Key, frame: CGRect, target: CGRect)] {
        let ordered: [Key]
        if let first, entries[first] != nil {
            ordered = [first] + order.filter { $0 != first }
        } else {
            ordered = order
        }
        return ordered.compactMap { key in
            guard let entry = entries[key], let now = currentFrame(key),
                  let index = WindowFillRule.screen(for: now, among: screens, preferring: preferred) else { return nil }
            let wanted = screens[index]
            guard !WindowFillRule.isSame(wanted, entry.target) else { return nil }
            let screenRemains = screens.contains { WindowFillRule.isSame($0, entry.target) }
            guard !screenRemains || WindowFillRule.isSame(now, entry.filled) else { return nil }
            return (key, now, wanted)
        }
    }

    /// A filled window was filled again: it keeps the frame it had before the first fill, to go
    /// back to.
    mutating func refilled(_ key: Key, filled: CGRect, target: CGRect) {
        entries[key]?.filled = filled
        entries[key]?.target = target
    }

    /// The window closed (or its app quit).
    mutating func forget(_ key: Key) {
        guard entries.removeValue(forKey: key) != nil else { return }
        order.removeAll { $0 == key }
    }

    /// The option went off: the frames to put back, for windows still exactly where they were
    /// put (`currentFrame` nil means the window is gone). Everything is forgotten.
    mutating func takeRestorations(currentFrame: (Key) -> CGRect?) -> [(key: Key, frame: CGRect)] {
        var restore: [(key: Key, frame: CGRect)] = []
        for key in order {
            guard let entry = entries[key], let now = currentFrame(key) else { continue }
            if WindowFillRule.isSame(now, entry.filled), !WindowFillRule.isSame(entry.original, entry.filled) {
                restore.append((key, entry.original))
            }
        }
        entries = [:]
        order = []
        return restore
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
