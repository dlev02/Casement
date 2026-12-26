import CoreGraphics
import Foundation
import Synchronization
import VantageCore

/// Lock-free-style shared visibility gate updated off the main actor and read on the video hot path.
nonisolated final class WindowVisibility: Sendable {
    private let visible = Mutex(true)

    var isVisible: Bool { visible.withLock { $0 } }
    func invalidate() { visible.withLock { $0 = false } }
}

/// A window source always supplies its own sound and input. Using the desktop defaults even
/// briefly (while the picker is up, during a resize, or when the app quits) would cross scopes.
nonisolated struct WindowTarget: Sendable {
    let geometry: DisplayInfo
    let input: (any InputSink)?
    let canControl: Bool
    let canResize: Bool
    let makeCapture: @Sendable (Int) -> any FrameSource
    let makeAudio: @Sendable () -> any AudioSource
    var clipboard: (any HostClipboard)?
    // The browser adapter can check liveness and press a verified Accessibility button.
    // It never forwards a native input message, clipboard, sound or file channel.
    var stillVisible: @Sendable () -> Bool = { true }
    var liveVisible: (@Sendable () -> Bool)? = nil
    var pressButton: (@Sendable (CGPoint, @Sendable () -> Bool) async -> Bool)?
}

nonisolated enum WindowChange: Sendable { case resized, paused(Bool), unavailable }
nonisolated enum WindowSessionError: Error { case unavailable }

nonisolated protocol HostWindowSession: Sendable {
    func list() async throws -> WindowList
    /// Launch or reopen an app from the last picker list and bind its new window to `appID`.
    /// Returns true once an eligible window is ready to resolve under `appID`, false if the app
    /// did not show a window in time while the Mac remained awake and unlocked.
    func launch(_ appID: UUID) async throws -> Bool
    /// Render a single app icon referenced by `WindowList.apps`, or nil if unknown or unavailable.
    func icon(_ iconID: String) async -> Data?
    /// Revalidate the original object even on a capture restart. A missing window is terminal.
    func resolve(_ id: UUID, resize: Viewport?, changed: @escaping @Sendable (WindowChange) -> Void) async throws -> WindowTarget
    func bringForward() async
    func stop() async
}

nonisolated extension HostWindowSession {
    func launch(_ appID: UUID) async throws -> Bool { false }
    func icon(_ iconID: String) async -> Data? { nil }
}

nonisolated enum WindowGeometry {
    /// Keep the source's native backing density up to the encoder budget. Neither the requested
    /// scale nor untrusted dimensions are converted to integers before they are bounded.
    static func stream(size: CGSize, scale: Double, refresh: Double = 60, maxEdge: CGFloat = 4096) throws -> DisplayInfo {
        guard (1...32_768).contains(size.width), (1...32_768).contains(size.height), (0.5...4).contains(scale),
              (2...4096).contains(maxEdge) else {
            throw WindowSessionError.unavailable
        }
        let maxEven = Int(maxEdge) & ~1
        let factor = min(scale, maxEdge / max(size.width, size.height), sqrt(9_437_184 / (size.width * size.height)))
        func even(_ value: CGFloat) -> Int {
            min(maxEven, max(2, Int((value * factor / 2).rounded()) * 2))
        }
        return DisplayInfo(id: 0, name: "Window", pixelWidth: even(size.width), pixelHeight: even(size.height),
                           pointWidth: Int(size.width.rounded()), pointHeight: Int(size.height.rounded()), scale: factor,
                           originX: 0, originY: 0, isMain: false, isBuiltIn: false, isVirtual: false, refreshRate: refresh)
    }

    static func requestedSize(_ viewport: Viewport) throws -> CGSize {
        guard (1...16_384).contains(viewport.widthPoints), (1...16_384).contains(viewport.heightPoints),
              (0.5...4).contains(viewport.scale) else { throw WindowSessionError.unavailable }
        return CGSize(width: min(4096, max(240, viewport.widthPoints.rounded())),
                      height: min(4096, max(160, viewport.heightPoints.rounded())))
    }
}
