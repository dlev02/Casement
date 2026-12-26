import CoreGraphics
import Foundation
import VantageCore

/// A chooser and independent, resizable sources for loopback runs. No real window, pasteboard,
/// system audio or input API is reachable from this adapter.
actor SyntheticWindowSession {
    private struct SyntheticLaunchable {
        let name: String
        let iconID: String
        let size: CGSize
        let opensWindow: Bool
    }

    private let apps: any HostApps
    private let picture: CGImage?
    private let unopenableAppName: String?
    private var available: [UUID: CGSize] = [:]
    private var launchable: [UUID: SyntheticLaunchable] = [:]
    private var iconRequests: [String: String] = [:]
    private var selected: UUID?
    private var stopped = false
    private nonisolated let visibility = WindowVisibility()

    init(apps: any HostApps, picture: CGImage?, unopenableAppName: String? = nil) {
        self.apps = apps
        self.picture = picture
        self.unopenableAppName = unopenableAppName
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
        launchable.removeAll()
        iconRequests.removeAll()
        for (app, title, pid, size) in choices {
            let iconID = "synthetic-\(pid)-1"
            if icons[iconID] == nil { icons[iconID] = await apps.icon(iconID) }
            let window = SharedWindow(id: UUID(), app: app, title: title, iconID: iconID)
            items.append(window)
            available[window.id] = size
        }
        let closedApps: [(String, Int, CGSize)] = [
            ("Calendar", 504, CGSize(width: 920, height: 680)),
            ("Messages", 503, CGSize(width: 820, height: 640)),
            ("Preview", 510, CGSize(width: 780, height: 620))
        ]
        var launchItems: [LaunchableApp] = []
        for (name, pid, size) in closedApps {
            let iconID = "synthetic-\(pid)-1"
            let entry = LaunchableApp(id: UUID(), name: name, iconID: iconID)
            launchItems.append(entry)
            launchable[entry.id] = SyntheticLaunchable(name: name, iconID: iconID, size: size,
                                                       opensWindow: name != unopenableAppName)
            iconRequests[iconID] = iconID
        }
        return WindowList(windows: items, icons: icons, apps: launchItems)
    }

    func icon(_ iconID: String) async -> Data? {
        guard !stopped, selected == nil, let source = iconRequests[iconID] else { return nil }
        return await apps.icon(source)
    }

    func launch(_ appID: UUID) async throws -> Bool {
        guard !stopped, selected == nil, let target = launchable[appID] else { throw WindowSessionError.unavailable }
        guard target.opensWindow else { return false }
        available[appID] = target.size
        launchable.removeAll()
        iconRequests.removeAll()
        return true
    }

    func resolve(_ id: UUID, resize: Viewport?, changed: @escaping @Sendable (WindowChange) -> Void) throws -> WindowTarget {
        guard !stopped, selected == nil || selected == id, let size = available[id] else { throw WindowSessionError.unavailable }
        selected = id
        launchable.removeAll()
        iconRequests.removeAll()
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
        launchable.removeAll()
        iconRequests.removeAll()
    }
}

extension SyntheticWindowSession: HostWindowSession {}
