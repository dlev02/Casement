import Foundation
import VantageCore
#if canImport(UIKit)
import UIKit
#endif

/// Keeps a screen session's last screen for the computer list (`LastScreenStore`): when the
/// session ends, when the app leaves the foreground during it, and at most once a minute while
/// the picture is live. Never in a Trackpad & Keyboard session, which has no picture.
@MainActor
final class LastScreenRecorder {
    private let deviceID: UUID
    private let video: VideoStreamController
    private let store: LastScreenStore
    /// The picture is live and the computer is still in the list.
    private let canCapture: @MainActor () -> Bool
    private var periodic: Task<Void, Never>?
    private var observers: [any NSObjectProtocol] = []
    private var lastCapture: ContinuousClock.Instant?
    private var captureInFlight = false
    private var captureSequence: UInt64 = 0
    private var latestSavedSequence: UInt64 = 0

    static let interval: Duration = .seconds(60)

    init(deviceID: UUID, video: VideoStreamController, store: LastScreenStore = .shared,
         canCapture: @escaping @MainActor () -> Bool) {
        self.deviceID = deviceID
        self.video = video
        self.store = store
        self.canCapture = canCapture
    }

    func start() {
        guard periodic == nil else { return }
        periodic = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.interval) } catch { return }
                self?.capture(throttled: true)
            }
        }
        #if canImport(UIKit)
        // Before the app switcher's snapshot and before the session lets go of the connection.
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.capture(throttled: false) }
            })
        #endif
    }

    /// Takes the picture now (the session is ending), then stops.
    func finish() {
        capture(throttled: false)
        stop()
    }

    func stop() {
        periodic?.cancel()
        periodic = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    private func capture(throttled: Bool) {
        guard store.isEnabled, canCapture() else { return }
        if throttled {
            guard !captureInFlight else { return }
            if let lastCapture, ContinuousClock.now - lastCapture < Self.interval - .seconds(1) { return }
        }
        lastCapture = .now
        captureInFlight = true
        captureSequence &+= 1
        let sequence = captureSequence
        let id = deviceID
        video.captureDisplayedPicture { [weak self, store] data in
            Task { @MainActor in
                if let self {
                    if sequence == self.captureSequence { self.captureInFlight = false }
                    guard sequence > self.latestSavedSequence else { return }
                    self.latestSavedSequence = sequence
                }
                guard let data else { return }
                store.saveIfStillListed(data, for: id)
            }
        }
    }
}

extension LastScreenStore {
    /// Saves off `@MainActor` unless the computer was removed while the picture was being made.
    func saveIfStillListed(_ data: Data, for id: UUID) {
        guard LastScreenStore.isListed?(id) ?? true else { return }
        saveInBackground(data, for: id)
    }

    /// Whether a computer is still in the list; the app's `DeviceStore` sets it.
    @MainActor static var isListed: ((UUID) -> Bool)?
}

/// What this device remembers about its own connections to each computer, for the Info sheet:
/// the route the last one took and when it first connected (which proves it was paired). Kept
/// in this device's defaults (`vantage.connectionHistory`), never synced: another device's
/// pairing and routes are its own.
@MainActor
enum ConnectionHistory {
    /// How the last connection reached the computer, for the small glyph after its name.
    enum Route: String, Codable, Sendable {
        case tailscale
        /// Found on the local network by its key (Bonjour).
        case localNetwork
        /// Its private address, or a saved address outside Tailscale.
        case privateAddress

        /// The route's name wherever one shows: cards, Info, Check Connection, the session panel
        /// (`GLOSSARY.md`, Route). Casement Host uses the same three.
        nonisolated var name: String {
            switch self {
            case .tailscale: "Tailscale"
            case .localNetwork: "Local Network"
            case .privateAddress: "Private Address"
            }
        }

        /// DEBUG: a test host on this Mac (127.0.0.1, ::1) is "This Mac" wherever a route is named,
        /// as Casement Host calls the device; release builds never reach a loopback host.
        /// `-VantageDemoRoutes 1` names the route as a real computer's would (update-log pictures).
        nonisolated static func testHostName(_ host: String) -> String? {
            #if DEBUG
            if ClientOptions.demoRoutes { return nil }
            let bare = host.split(separator: ":").count > 2 ? host : String(host.split(separator: ":").first ?? "")
            return ["127.0.0.1", "::1", "localhost"].contains(bare) ? "This Mac" : nil
            #else
            return nil
            #endif
        }
    }

    struct Entry: Codable, Equatable {
        var firstConnected: Date?
        var lastConnected: Date?
        /// The last connection went over the local network rather than Tailscale.
        var lastRouteWasLocal: Bool?
        /// How this device last paired with the computer, and when; nil for pairings before this was kept.
        var pairedBy: PairingMethod?
        var pairedAt: Date?
        /// Which way the last connection went; nil from builds before routes were told apart.
        var lastRoute: Route?
        /// When this device last had Casement Host on the line (a session connected, then lost or
        /// ended), and what the host said as it went (`HostStatus.goingAway`; nil for nothing said):
        /// a new session or launch applies the Log In rule the last session did (`LogInOffer`).
        var hostLastReached: Date?
        var hostGoingAway: HostGoingAway?

        var route: Route? {
            lastRoute ?? lastRouteWasLocal.map { $0 ? .localNetwork : .tailscale }
        }
    }

    static let defaultsKey = "vantage.connectionHistory"

    static func entry(for id: UUID, defaults: UserDefaults = .standard) -> Entry? { load(defaults)[id.uuidString] }

    /// The route the last connection took; read by every row and card, so the decoded history is
    /// kept until the stored bytes change.
    static func lastRoute(for id: UUID) -> Route? { entry(for: id)?.route }

    static func recordConnection(for id: UUID, route: Route, pairedBy: PairingMethod? = nil, defaults: UserDefaults = .standard) {
        var all = load(defaults)
        var entry = all[id.uuidString] ?? Entry()
        let now = Date()
        if entry.firstConnected == nil { entry.firstConnected = now }
        if let pairedBy {
            entry.pairedBy = pairedBy
            entry.pairedAt = now
        }
        entry.lastConnected = now
        entry.lastRouteWasLocal = route != .tailscale
        entry.lastRoute = route
        // Connected: whatever the host said about going away last time no longer holds.
        entry.hostLastReached = now
        entry.hostGoingAway = nil
        all[id.uuidString] = entry
        defaults.set(try? JSONEncoder().encode(all), forKey: defaultsKey)
    }

    /// A session that had Casement Host on the line lost it or ended, with what the host said as it
    /// went, if anything.
    static func recordHostLeft(for id: UUID, goingAway: HostGoingAway?, at date: Date = Date(), defaults: UserDefaults = .standard) {
        var all = load(defaults)
        var entry = all[id.uuidString] ?? Entry()
        entry.hostLastReached = date
        entry.hostGoingAway = goingAway
        all[id.uuidString] = entry
        defaults.set(try? JSONEncoder().encode(all), forKey: defaultsKey)
    }

    static func remove(_ id: UUID, defaults: UserDefaults = .standard) {
        var all = load(defaults)
        guard all.removeValue(forKey: id.uuidString) != nil else { return }
        defaults.set(try? JSONEncoder().encode(all), forKey: defaultsKey)
    }

    private static var cache: (data: Data, entries: [String: Entry])?

    private static func load(_ defaults: UserDefaults) -> [String: Entry] {
        guard let data = defaults.data(forKey: defaultsKey) else { return [:] }
        if defaults == .standard, let cache, cache.data == data { return cache.entries }
        let entries = (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
        if defaults == .standard { cache = (data, entries) }
        return entries
    }
}
