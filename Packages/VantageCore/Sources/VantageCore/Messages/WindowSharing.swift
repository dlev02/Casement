import Foundation

/// Known reasons in DisconnectMessage.reason. The client can offer a specific next step
/// without showing arbitrary host text or assuming a missing window when the Mac slept.
public enum WindowEndReason: String, Sendable {
    case asleep = "The Mac’s display is asleep. Wake the Mac and try again."
    case locked = "Unlock the Mac and try again."
    case pickerUnavailable = "Couldn’t list windows. Make sure the Mac is awake and unlocked, then try again."
    case unavailable = "This window is no longer available. Try again to choose another."
    case pasteRefused = "Couldn’t safely paste into this window. Bring it forward on the Mac and try again."
}

/// The host issues fresh handles for each list. No process or WindowServer number is addressable
/// from the wire, and a request never looks up a window by title.
public struct SharedWindow: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let app: String
    public let title: String
    public let iconID: String

    public init(id: UUID, app: String, title: String, iconID: String) {
        self.id = id
        self.app = app
        self.title = title
        self.iconID = iconID
    }
}

/// An installed or running app with no currently visible window, offered by the Mac's picker so
/// the user can launch it and stream its window without touching the Mac. Session-local handle only;
/// never carries a bundle identifier, path or process ID over the wire.
public struct LaunchableApp: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let iconID: String

    public init(id: UUID, name: String, iconID: String) {
        self.id = id
        self.name = name
        self.iconID = iconID
    }
}

/// One small PNG per app, even for a browser with many windows. No previews or document paths.
/// Optional `apps` lists installed or hidden/minimized apps that can be opened into a window
/// session; nil from older hosts and browser guest shares.
public struct WindowList: Codable, Equatable, Sendable {
    public let windows: [SharedWindow]
    public let icons: [String: Data]
    public let apps: [LaunchableApp]?

    public init(windows: [SharedWindow], icons: [String: Data] = [:], apps: [LaunchableApp]? = nil) {
        self.windows = windows
        self.icons = icons
        self.apps = apps
    }
}

/// A nil id with no launch or icon request refreshes the picker. `launchAppID` launches an app
/// from `WindowList.apps` and opens its window in this session; `iconIDs` asks for lazy app icons
/// (`appIcon`) while the picker is open. After selection the same id adjusts the running stream.
/// Only an explicit size asks the Mac to resize the source window.
public struct WindowRequest: Codable, Equatable, Sendable {
    public let id: UUID?
    public let resize: Viewport?
    public let quality: QualityPreset
    public let targetFPS: Int
    public let preferredCodec: VideoCodec?
    /// An explicit request to restore this window from Stage Manager. No resize or stream change.
    public let bringForward: Bool?
    /// Launch this app from `WindowList.apps` by its session-local handle and stream its window.
    public let launchAppID: UUID?
    /// Fetch PNG icons (`appIcon`) for these `LaunchableApp.iconID`s while the picker is open.
    public let iconIDs: [String]?

    public init(id: UUID? = nil, resize: Viewport? = nil, quality: QualityPreset = .auto, targetFPS: Int = 60,
                preferredCodec: VideoCodec? = nil, bringForward: Bool? = nil,
                launchAppID: UUID? = nil, iconIDs: [String]? = nil) {
        self.id = id
        self.resize = resize
        self.quality = quality
        self.targetFPS = targetFPS
        self.preferredCodec = preferredCodec
        self.bringForward = bringForward
        self.launchAppID = launchAppID
        self.iconIDs = iconIDs
    }
}
