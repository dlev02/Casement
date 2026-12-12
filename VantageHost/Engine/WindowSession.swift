import CoreGraphics
import Foundation
import VantageCore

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
    var stillVisible: @MainActor @Sendable () -> Bool = { true }
    var pressButton: (@Sendable (CGPoint, @Sendable () -> Bool) async -> Bool)?
}

nonisolated enum WindowChange: Sendable { case resized, paused(Bool), unavailable }
nonisolated enum WindowSessionError: Error { case unavailable }

nonisolated protocol HostWindowSession: Sendable {
    func list() async throws -> WindowList
    /// Revalidate the original object even on a capture restart. A missing window is terminal.
    func resolve(_ id: UUID, resize: Viewport?, changed: @escaping @Sendable (WindowChange) -> Void) async throws -> WindowTarget
    func bringForward() async
    func stop() async
}

nonisolated enum WindowGeometry {
    /// Keep the source's native backing density up to the encoder budget. Neither the requested
    /// scale nor untrusted dimensions are converted to integers before they are bounded.
    static func stream(size: CGSize, scale: Double, refresh: Double = 60) throws -> DisplayInfo {
        guard (1...32_768).contains(size.width), (1...32_768).contains(size.height), (0.5...4).contains(scale) else {
            throw WindowSessionError.unavailable
        }
        let factor = min(scale, 4096 / max(size.width, size.height), sqrt(9_437_184 / (size.width * size.height)))
        func even(_ value: CGFloat) -> Int { max(2, Int((value * factor / 2).rounded()) * 2) }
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

/// A chooser and independent, resizable sources for loopback runs. No real window, pasteboard,
/// system audio or input API is reachable from this adapter.
actor SyntheticWindowSession: HostWindowSession {
    private let apps: any HostApps
    private let picture: CGImage?
    private var available: [UUID: CGSize] = [:]
    private var selected: UUID?
    private var stopped = false

    init(apps: any HostApps, picture: CGImage?) {
        self.apps = apps
        self.picture = picture
    }

    func list() async throws -> WindowList {
        guard !stopped, selected == nil else { throw WindowSessionError.unavailable }
        let choices: [(String, String, Int, CGSize)] = [
            ("Safari", "Reading List", 502, CGSize(width: 960, height: 640)),
            ("Terminal", "Build Log", 509, CGSize(width: 800, height: 500)),
            ("Xcode", "Weekend Trip", 508, CGSize(width: 1120, height: 780)),
            ("Safari", "Trip Planner", 502, CGSize(width: 900, height: 720)),
            ("Notes", "Packing List", 505, CGSize(width: 640, height: 720))
        ]
        var icons: [String: Data] = [:]
        var items: [SharedWindow] = []
        available.removeAll()
        for (app, title, pid, size) in choices {
            let iconID = "synthetic-\(pid)-1"
            if icons[iconID] == nil { icons[iconID] = await apps.icon(iconID) }
            let window = SharedWindow(id: UUID(), app: app, title: title, iconID: iconID)
            items.append(window)
            available[window.id] = size
        }
        return WindowList(windows: items, icons: icons)
    }

    func resolve(_ id: UUID, resize: Viewport?, changed: @escaping @Sendable (WindowChange) -> Void) throws -> WindowTarget {
        guard !stopped, selected == nil || selected == id, let size = available[id] else { throw WindowSessionError.unavailable }
        selected = id
        let actual = try resize.map(WindowGeometry.requestedSize) ?? size
        available = [id: actual]
        let geometry = try WindowGeometry.stream(size: actual, scale: 2)
        return WindowTarget(geometry: geometry, input: nil, canControl: true, canResize: true, makeCapture: { [picture] fps in
            SyntheticFrameSource(pixelWidth: geometry.pixelWidth, pixelHeight: geometry.pixelHeight, fps: fps, picture: picture)
        }, makeAudio: { SyntheticAudioSource() })
    }

    func bringForward() {}

    func stop() {
        stopped = true
        available.removeAll()
    }
}
