import Foundation

/// Edit Computer → Connect When Casement Opens: one computer whose session opens when the app is
/// launched cold, once App Lock clears. A choice for this device only (`vantage.connectAtLaunch`
/// in its defaults, never synced): each iPhone, iPad or Mac picks its own. Choosing a computer
/// replaces the one chosen before. A launch from a widget, Siri, a link, a file or a debug
/// connection flag wins, and the request is taken once per launch, so a failed connection never
/// tries again by itself.
@MainActor
enum ConnectAtLaunch {
    static let defaultsKey = "vantage.connectAtLaunch"

    static func computerID(defaults: UserDefaults = .standard) -> UUID? {
        defaults.string(forKey: defaultsKey).flatMap(UUID.init(uuidString:))
    }

    static func isChosen(_ id: UUID, defaults: UserDefaults = .standard) -> Bool { computerID(defaults: defaults) == id }

    /// On picks this computer (clearing any other); off clears it only if it was this one.
    static func set(_ on: Bool, for id: UUID, defaults: UserDefaults = .standard) {
        if on {
            defaults.set(id.uuidString, forKey: defaultsKey)
        } else if isChosen(id, defaults: defaults) {
            defaults.removeObject(forKey: defaultsKey)
        }
    }

    private static var taken = false

    /// At launch: hands the chosen computer to `PendingConnection`, which opens it once App Lock
    /// clears, unless a widget, Siri, a link or a file asked for something first (they get half a
    /// second to arrive, as a cold launch delivers them just after the first screen). `skipping`
    /// leaves out a computer this device can't open (on the Mac, the Mac itself).
    static func requestOnce(skipping: (UUID) -> Bool = { _ in false }) async {
        guard let id = take(), !skipping(id) else { return }
        do {
            try await Task.sleep(for: .milliseconds(500))
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        let pending = PendingConnection.shared
        guard !pending.hasReceivedRequest, pending.destination == nil, SharedFileInbox.shared.pending.isEmpty else { return }
        pending.destination = .desktop(id)
    }

    /// The computer to open for this launch, the first time it's asked for; nil afterwards, and
    /// nil when a debug flag already opens a session.
    static func take(defaults: UserDefaults = .standard) -> UUID? {
        guard !taken else { return nil }
        taken = true
        if ClientOptions.autoConnectHost != nil { return nil }
        return computerID(defaults: defaults)
    }
}
