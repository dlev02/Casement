import CoreGraphics
import Foundation
import ImageIO
import Observation
import VantageCore
#if canImport(VantageShared)
import VantageShared
#endif
import os

/// The computer's running apps for the Apps rail and the strip's stack of icons: subscribes while
/// something on screen shows them (`setWanted`), keeps the list the host pushes (`appList`), asks
/// only for icons it doesn't have (`appIcon`, kept in a small shared memory cache), and sends the
/// rail's commands. Only a host that says `HostCapabilities.apps` is ever sent `appCommand`.
@MainActor @Observable
final class RemoteApps {
    /// Front app first, then most recently used.
    private(set) var apps: [RunningApp] = []
    /// Bumped when icons arrive, so views showing them redraw.
    private(set) var iconRevision = 0
    /// The rail is open.
    var isRailOpen = false
    /// Where commands go (the session's connection).
    @ObservationIgnored var send: ((Message) -> Void)?
    /// Raw PNG bytes arriving for an icon ID, used to save crisp pinned app icons.
    @ObservationIgnored var onIconPNG: ((String, Data) -> Void)?

    @ObservationIgnored private var isAvailable = false
    @ObservationIgnored private var isWanted = false
    @ObservationIgnored private var isSubscribed = false
    /// Icons asked for on this connection with when they were requested, so an incomplete request
    /// can be retried after a short interval without spamming on every list push.
    @ObservationIgnored private var requestedAt: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var requestAttempts: [String: Int] = [:]
    private static let iconRetryInterval: Duration = .seconds(5)
    private static let maxIconAttempts = 3
    private let log = Log(.apps)

    /// Icons for every session, by icon id: decoded once, at most `AppIconCache.limit`.
    static let icons = AppIconCache()

    /// The first few apps for the strip's stack.
    var stackApps: [RunningApp] { Array(apps.prefix(3)) }

    /// Whether the host can list apps on this connection (`HostCapabilities.apps`); a change
    /// subscribes or lets go as needed. A lost connection drops what it said.
    func setAvailable(_ available: Bool) {
        guard available != isAvailable else { return }
        isAvailable = available
        if !available {
            isSubscribed = false
            requestedAt = [:]
            requestAttempts = [:]
            isRailOpen = false
        }
        syncSubscription()
    }

    /// Something on screen shows the apps (the strip's Apps item, the open rail).
    func setWanted(_ wanted: Bool) {
        guard wanted != isWanted else { return }
        isWanted = wanted
        syncSubscription()
    }

    private func syncSubscription() {
        let subscribe = isAvailable && isWanted
        guard subscribe != isSubscribed, let send else { return }
        isSubscribed = subscribe
        send(.appCommand(AppCommand(action: subscribe ? .subscribe : .unsubscribe)))
    }

    func handle(_ message: Message) {
        switch message {
        case .appList(let list):
            apps = list.apps
            ShortcutLibrary.shared.noteSeen(list.apps) // offered when a shortcut is for one app
            requestMissingIcons()
        case .appIcon(let icon):
            requestedAt[icon.iconID] = nil
            guard let image = PinnedAppsCatalog.validatedIconImage(from: icon.png) else {
                log.notice("rejected invalid app icon payload for \(icon.iconID, privacy: .private) (\(icon.png.count, privacy: .public) bytes)")
                return
            }
            onIconPNG?(icon.iconID, icon.png)
            Self.icons.insert(image, for: icon.iconID)
            iconRevision &+= 1
        default:
            break
        }
    }

    private func requestMissingIcons() {
        guard isAvailable else { return }
        let now = ContinuousClock.now
        let missing = apps.map(\.iconID).filter { id in
            guard !Self.icons.contains(id) else { return false }
            let attempts = requestAttempts[id] ?? 0
            guard attempts < Self.maxIconAttempts else { return false }
            if let last = requestedAt[id], now - last < Self.iconRetryInterval { return false }
            return true
        }
        guard !missing.isEmpty else { return }
        for id in missing {
            requestedAt[id] = now
            requestAttempts[id, default: 0] += 1
        }
        send?(.appCommand(AppCommand(action: .icons, iconIDs: missing)))
    }

    func icon(for app: RunningApp) -> CGImage? { Self.icons.image(for: app.iconID) }

    // MARK: Commands

    func activate(_ app: RunningApp) { command(.activate, app) }
    func hide(_ app: RunningApp) { command(.hide, app) }
    func quit(_ app: RunningApp) { command(.quit, app) }

    @discardableResult
    func openBundle(bundleID: String) -> Bool {
        guard isAvailable, let send else { return false }
        log.info("open \(bundleID, privacy: .private)")
        send(.appCommand(AppCommand(action: .open, bundleID: bundleID)))
        return true
    }

    func requestHighResIcon(bundleID: String, pixels: Int = 512) {
        guard isAvailable else { return }
        send?(.appCommand(AppCommand(action: .icons, bundleID: bundleID, pixels: pixels)))
    }

    private func command(_ action: AppAction, _ app: RunningApp) {
        guard isAvailable else { return }
        log.info("\(action.rawValue, privacy: .public) \(app.name, privacy: .private)")
        send?(.appCommand(AppCommand(action: action, pid: app.pid, bundleID: app.bundleID)))
        // Show the answer straight away; the host's next list confirms it.
        if action == .activate, let index = apps.firstIndex(of: app) {
            var front = apps.remove(at: index)
            front.isFront = true
            front.isHidden = false
            apps = [front] + apps.map { var other = $0; other.isFront = false; return other }
        }
    }
}

/// Decoded app icons by id, the most recently used kept, at most `limit`. Icons are small (about
/// 120 px) and a computer runs a few dozen apps, so memory is enough; nothing goes to disk.
@MainActor
final class AppIconCache {
    let limit: Int
    private var images: [String: CGImage] = [:]
    private var order: [String] = []

    init(limit: Int = 96) {
        self.limit = max(1, limit)
    }

    var count: Int { images.count }

    func contains(_ id: String) -> Bool { images[id] != nil }

    func image(for id: String) -> CGImage? {
        guard let image = images[id] else { return nil }
        touch(id)
        return image
    }

    /// Decodes and keeps the PNG; false when it isn't an image.
    @discardableResult
    func insert(_ png: Data, for id: String) -> Bool {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
        insert(image, for: id)
        return true
    }

    func insert(_ image: CGImage, for id: String) {
        images[id] = image
        touch(id)
        while order.count > limit { images[order.removeFirst()] = nil }
    }

    private func touch(_ id: String) {
        order.removeAll { $0 == id }
        order.append(id)
    }
}
