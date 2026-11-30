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
    private var forDevices: [UUID: (link: PairingLink, replacesIdentity: Bool, at: Date)] = [:]
    private static let lifetime: TimeInterval = 10 * 60

    private init() {}

    /// Keeps `link` for the connection that pairs computer `id`. `replacesIdentity`: the person
    /// chose to replace the computer's saved identity with the link's (Casement Host was
    /// reinstalled there); the connection then expects the link's key instead of the saved one,
    /// and the saved one is replaced only once the computer has proved it (`ClientSession`).
    func remember(_ link: PairingLink, for id: UUID, replacesIdentity: Bool = false) {
        forDevices = forDevices.filter { Date().timeIntervalSince($0.value.at) < Self.lifetime }
        forDevices[id] = (link, replacesIdentity, Date())
    }

    /// The live link for computer `id`, if one is waiting.
    func link(for id: UUID) -> PairingLink? { entry(for: id)?.link }

    /// Whether the live link for computer `id` replaces its saved identity.
    func replacesIdentity(for id: UUID) -> Bool { entry(for: id)?.replacesIdentity == true }

    private func entry(for id: UUID) -> (link: PairingLink, replacesIdentity: Bool, at: Date)? {
        guard let entry = forDevices[id] else { return nil }
        guard Date().timeIntervalSince(entry.at) < Self.lifetime else {
            forDevices[id] = nil
            return nil
        }
        return entry
    }

    /// The link paired its computer, or the computer refused it: it's no good any more.
    func done(for id: UUID) {
        forDevices[id] = nil
    }
}

/// Which saved computer, if any, a pairing link is for.
///
/// - `known`: one saved with the link's key. The link adds nothing but perhaps an address.
/// - `identityChanged`: none has the link's key, but one is saved at the link's address (its
///   Tailscale name, or one of its private addresses, at the same port) under another key: Casement
///   Host was reinstalled or reset there, or someone sent a link that only claims to be it. Only the
///   person may replace the key, and only a connection that proves the link's key and secret does.
/// - `unpaired`: none of those, but one saved at the link's address with no identity yet (added by
///   hand or from the Tailscale list, never connected): the link pairs that computer, keeping its
///   name and choices, instead of adding a second card for it (2026-11-29).
/// - `new`: none of these.
///
/// The name is never used to match: anyone can name a computer "Studio".
enum PairingLinkMatch: Equatable {
    case new
    case known(SavedDevice)
    case identityChanged(SavedDevice)
    case unpaired(SavedDevice)

    static func match(_ link: PairingLink, in devices: [SavedDevice]) -> PairingLinkMatch {
        if let known = devices.first(where: { $0.hostPublicKey == link.hostPublicKey }) { return .known(known) }
        let linkAddresses = Set(([link.tailnetName].compactMap { $0 } + link.privateAddresses).map {
            Endpoint(text: $0, defaultPort: link.port)
        })
        func isAtTheLinksAddress(_ device: SavedDevice) -> Bool {
            let saved = [Endpoint(text: device.host, defaultPort: device.port)]
                + (device.privateAddress.map { [Endpoint(text: $0, defaultPort: device.port)] } ?? [])
            return saved.contains { linkAddresses.contains($0) }
        }
        if let changed = devices.first(where: { $0.hostPublicKey != nil && isAtTheLinksAddress($0) }) {
            return .identityChanged(changed)
        }
        if let unpaired = devices.first(where: { $0.hostPublicKey == nil && isAtTheLinksAddress($0) }) {
            return .unpaired(unpaired)
        }
        return .new
    }

    /// The link's private address that `device` doesn't have, to offer adding (never added quietly).
    static func newPrivateAddress(in link: PairingLink, for device: SavedDevice) -> String? {
        guard device.privateAddress == nil else { return nil }
        let saved = Endpoint(text: device.host, defaultPort: device.port)
        return link.privateAddresses.first { Endpoint(text: $0, defaultPort: link.port) != saved }
    }

    /// A host and port, the host compared the way `DeviceMerge` does.
    private struct Endpoint: Hashable {
        let host: String
        let port: UInt16
        init(text: String, defaultPort: UInt16) {
            let parsed = try? ConnectionAddress(host: text, port: String(defaultPort))
            host = DeviceMerge.normalizedHost(parsed?.host ?? text)
            port = parsed?.port ?? defaultPort
        }
    }
}
