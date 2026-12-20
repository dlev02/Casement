import Foundation

// MARK: - Apps, windows and text focus
//
// The Apps rail, Fill Windows and the keyboard coming up for text fields. Every kind here is
// capability-gated both ways: the device sends `appCommand` only to a host whose
// `HostCapabilities.apps` is true and `windowOptions` only to one with `windowFill` or
// `textFocus`; the host sends `appList` and `appIcon` only to a session that subscribed, and
// `textFocus` only to one that asked for it in `windowOptions`. So older peers, and the Windows
// host (which knows the types but offers none of it), never see these kinds.

/// What an `appCommand` asks for. A string wrapper rather than an enum so a newer device's
/// action still decodes on an older host, which ignores it.
public struct AppAction: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// Start sending `appList` now and whenever it changes.
    public static let subscribe = AppAction(rawValue: "subscribe")
    /// Stop sending `appList` (the rail closed for good, or the session is going).
    public static let unsubscribe = AppAction(rawValue: "unsubscribe")
    /// Bring the app forward the way a Dock click does (unhide, reopen a window if it has none).
    public static let activate = AppAction(rawValue: "activate")
    /// Hide the app (⌘H).
    public static let hide = AppAction(rawValue: "hide")
    /// Ask the app to quit, the way Quit in its menu does (it may ask to save).
    public static let quit = AppAction(rawValue: "quit")
    /// Send `appIcon` for each of `iconIDs` the host still has.
    public static let icons = AppAction(rawValue: "icons")

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

/// Device → host (67): the Apps rail's requests.
public struct AppCommand: Codable, Sendable, Equatable {
    public var action: AppAction
    /// The app for `activate`, `hide` and `quit`, as `RunningApp.pid` named it.
    public var pid: Int32?
    /// With `pid`: the app must still be this one (a pid can be reused after a quit).
    public var bundleID: String?
    /// For `icons`: the icons the device lacks.
    public var iconIDs: [String]?

    public init(action: AppAction, pid: Int32? = nil, bundleID: String? = nil, iconIDs: [String]? = nil) {
        self.action = action
        self.pid = pid
        self.bundleID = bundleID
        self.iconIDs = iconIDs
    }
}

/// One app running on the computer, as the rail shows it.
public struct RunningApp: Codable, Sendable, Equatable, Identifiable {
    public var pid: Int32
    public var bundleID: String?
    public var name: String
    /// The app in front (the one that gets the keyboard).
    public var isFront: Bool
    public var isHidden: Bool
    /// Names the app's icon; a different id means a different picture. Fetched with
    /// `AppCommand.icons` only when the device doesn't have it yet.
    public var iconID: String

    public var id: Int32 { pid }

    public init(pid: Int32, bundleID: String?, name: String, isFront: Bool, isHidden: Bool, iconID: String) {
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
        self.isFront = isFront
        self.isHidden = isHidden
        self.iconID = iconID
    }
}

/// Host → device (76): every ordinary app that's running, the front one first, then the most
/// recently used. Sent on `subscribe` and whenever it changes, whole.
public struct AppList: Codable, Sendable, Equatable {
    public var apps: [RunningApp]

    public init(apps: [RunningApp]) {
        self.apps = apps
    }
}

/// Host → device (77): one app icon, a PNG of about 120 pixels square (under 20 KB), sent only
/// for ids the device asked for.
public struct AppIcon: Codable, Sendable, Equatable {
    public var iconID: String
    public var png: Data

    public init(iconID: String, png: Data) {
        self.iconID = iconID
        self.png = png
    }
}

/// Device → host (68): this session's window choices. Sent at the start of each connection and
/// whenever one changes; nil leaves a choice as it was.
public struct WindowOptions: Codable, Sendable, Equatable {
    /// Fill Windows: each window brought forward fills the usable screen.
    public var fillWindows: Bool?
    /// Send `textFocus` when the front app's focus moves into or out of a text field.
    public var reportTextFocus: Bool?
    /// Draw the pointer into the picture (false: Direct Touch, where the finger is the pointer).
    /// Only for a host that offers `HostCapabilities.cursorVisibility`; nil leaves it as it is.
    public var showsCursor: Bool?
    /// Send `windowButtons` snapshots of visible window traffic-light rects on the captured display.
    /// Only for a host that offers `HostCapabilities.windowButtons`; nil leaves it as it is.
    public var reportWindowButtons: Bool?

    public init(fillWindows: Bool? = nil, reportTextFocus: Bool? = nil, showsCursor: Bool? = nil, reportWindowButtons: Bool? = nil) {
        self.fillWindows = fillWindows
        self.reportTextFocus = reportTextFocus
        self.showsCursor = showsCursor
        self.reportWindowButtons = reportWindowButtons
    }
}

/// Host → device (78): the front app's focus moved into (true) or out of (false) a place that
/// takes typing. Sent on change only.
public struct TextFocus: Codable, Sendable, Equatable {
    public var isTextField: Bool

    public init(isTextField: Bool) {
        self.isTextField = isTextField
    }
}

// MARK: - Window traffic-light buttons (enlarged Direct Touch bubble)

/// Standard macOS window control button.
public enum WindowButtonKind: String, Codable, Sendable, CaseIterable, Equatable {
    case close
    case minimize
    case zoom
}

/// One window control button in normalized `[0, 1]` coordinates relative to the captured display's
/// global CoreGraphics bounds.
public struct WindowButton: Codable, Sendable, Equatable {
    public var kind: WindowButtonKind
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var enabled: Bool
    /// Optional; true when the green button acts as exit-full-screen rather than zoom/enter.
    public var isFullScreen: Bool?

    public init(kind: WindowButtonKind, x: Double, y: Double, width: Double, height: Double, enabled: Bool, isFullScreen: Bool? = nil) {
        self.kind = kind
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.enabled = enabled
        self.isFullScreen = isFullScreen
    }
}

/// One visible window's traffic-light button cluster, addressed by an opaque session-scoped token
/// (never window titles or raw PIDs).
public struct WindowButtonCluster: Codable, Sendable, Equatable, Identifiable {
    public var token: String
    public var buttons: [WindowButton]

    public var id: String { token }

    public init(token: String, buttons: [WindowButton]) {
        self.token = token
        self.buttons = buttons
    }
}

/// Host → device (87): front-to-back visible traffic-light clusters on the captured display.
public struct WindowButtonsSnapshot: Codable, Sendable, Equatable {
    public var displayID: UInt32
    public var revision: UInt64
    public var windows: [WindowButtonCluster]

    public init(displayID: UInt32, revision: UInt64, windows: [WindowButtonCluster]) {
        self.displayID = displayID
        self.revision = revision
        self.windows = windows
    }
}

/// Device → host (88): asks the host to perform `AXPress` on a specific window button from a
/// recent `WindowButtonsSnapshot`.
public struct WindowButtonAction: Codable, Sendable, Equatable {
    public var token: String
    public var revision: UInt64
    public var displayID: UInt32
    public var button: WindowButtonKind

    public init(token: String, revision: UInt64, displayID: UInt32, button: WindowButtonKind) {
        self.token = token
        self.revision = revision
        self.displayID = displayID
        self.button = button
    }
}
