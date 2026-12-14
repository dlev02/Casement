import CoreGraphics
import Foundation
import VantageCore

/// A chooser and independent, resizable sources for loopback runs. No real window, pasteboard,
/// system audio or input API is reachable from this adapter.
actor SyntheticWindowSession {
    private let apps: any HostApps
    private let picture: CGImage?
    private var available: [UUID: CGSize] = [:]
    private var selected: UUID?
    private var stopped = false
    private nonisolated let visibility = WindowVisibility()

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
        var target = WindowTarget(geometry: geometry, input: nil, canControl: true, canResize: true, makeCapture: { [picture] fps in
            SyntheticFrameSource(pixelWidth: geometry.pixelWidth, pixelHeight: geometry.pixelHeight, fps: fps, picture: picture)
        }, makeAudio: { SyntheticAudioSource() })
        target.stillVisible = { [visibility] in visibility.isVisible }
        return target
    }

    func bringForward() {}

    func stop() {
        stopped = true
        visibility.invalidate()
        available.removeAll()
    }
}

extension SyntheticWindowSession: HostWindowSession {}
