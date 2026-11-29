import Foundation
import Observation
import VantageCore

/// Pairing links on their way into the app: one just opened (`vantage://pair…` from the Camera,
/// or scanned or pasted in Add Computer), shown as Add Computer filled in once the app is
/// unlocked; and, once that's saved, the link the next connection to that computer proves it saw
/// (`ClientSession`). Memory only, like the code on the computer's screen, and dropped after the
/// link's ten minutes, after it pairs, or once the computer has refused it.
@MainActor
@Observable
final class PairingLinkInbox {
    static let shared = PairingLinkInbox()

    /// A link opened from outside the app, waiting for Add Computer.
    var opened: PairingLink?
    private var forDevices: [UUID: (link: PairingLink, at: Date)] = [:]
    private static let lifetime: TimeInterval = 10 * 60

    private init() {}

    /// Keeps `link` for the connection that pairs computer `id`.
    func remember(_ link: PairingLink, for id: UUID) {
        forDevices = forDevices.filter { Date().timeIntervalSince($0.value.at) < Self.lifetime }
        forDevices[id] = (link, Date())
    }

    /// The live link for computer `id`, if one is waiting.
    func link(for id: UUID) -> PairingLink? {
        guard let entry = forDevices[id] else { return nil }
        guard Date().timeIntervalSince(entry.at) < Self.lifetime else {
            forDevices[id] = nil
            return nil
        }
        return entry.link
    }

    /// The link paired its computer, or the computer refused it: it's no good any more.
    func done(for id: UUID) {
        forDevices[id] = nil
    }
}
