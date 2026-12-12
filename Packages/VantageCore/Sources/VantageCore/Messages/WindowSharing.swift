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

/// One small PNG per app, even for a browser with many windows. No previews or document paths.
public struct WindowList: Codable, Equatable, Sendable {
    public let windows: [SharedWindow]
    public let icons: [String: Data]

    public init(windows: [SharedWindow], icons: [String: Data] = [:]) {
        self.windows = windows
        self.icons = icons
    }
}

/// A nil id refreshes the picker. After selection the same id adjusts the running stream.
/// Only an explicit size asks the Mac to resize the source window.
public struct WindowRequest: Codable, Equatable, Sendable {
    public let id: UUID?
    public let resize: Viewport?
    public let quality: QualityPreset
    public let targetFPS: Int
    public let preferredCodec: VideoCodec?
    /// An explicit request to restore this window from Stage Manager. No resize or stream change.
    public let bringForward: Bool?

    public init(id: UUID? = nil, resize: Viewport? = nil, quality: QualityPreset = .auto, targetFPS: Int = 60,
                preferredCodec: VideoCodec? = nil, bringForward: Bool? = nil) {
        self.id = id
        self.resize = resize
        self.quality = quality
        self.targetFPS = targetFPS
        self.preferredCodec = preferredCodec
        self.bringForward = bringForward
    }
}
