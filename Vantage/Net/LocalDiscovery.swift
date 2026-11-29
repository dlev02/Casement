import Foundation
import Network
import Observation
import VantageCore
import os

/// Computers advertising Casement Host on the local network (`_casement._tcp`), by the
/// fingerprint of their key, so a saved computer is found again whatever its name or address is
/// today. Runs only while Settings → Local Network is on (browsing raises iOS's Local Network
/// prompt the first time). A fingerprint is only a hint: the handshake still has to prove the
/// key the device paired with, or the connection goes over Tailscale instead.
@MainActor
@Observable
final class LocalDiscovery {
    static let shared = LocalDiscovery()
    /// Settings → Local Network. Off by default.
    static let enabledKey = "vantage.localNetwork"

    private let log = Logger(subsystem: "com.benjaminlevinson.vantage", category: "discovery")
    private var browser: NWBrowser?
    /// Service endpoints by host key fingerprint, as advertised right now.
    private(set) var endpoints: [String: NWEndpoint] = [:]

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }

    /// Starts or stops browsing to match the setting (and whether the app is in front).
    func update(active: Bool) {
        let wanted = active && Self.isEnabled
        if wanted, browser == nil { start() } else if !wanted, browser != nil { stop() }
    }

    /// The local service for the computer whose key is `hostPublicKey`, if it's advertising.
    func endpoint(forHostKey hostPublicKey: Data) -> NWEndpoint? {
        guard browser != nil else { return nil }
        return endpoints[DeviceIdentity.fingerprint(of: hostPublicKey)]
    }

    private func start() {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: VantageNetwork.bonjourServiceType, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = Self.endpoints(in: results)
            Task { @MainActor in self?.endpoints = found }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                Task { @MainActor in self?.log.error("local discovery failed: \(error.localizedDescription, privacy: .public)") }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
        log.info("looking for computers on the local network")
    }

    private func stop() {
        browser?.cancel()
        browser = nil
        endpoints = [:]
    }

    nonisolated private static func endpoints(in results: Set<NWBrowser.Result>) -> [String: NWEndpoint] {
        var found: [String: NWEndpoint] = [:]
        for result in results {
            guard case .bonjour(let txt) = result.metadata, let fingerprint = txt[VantageNetwork.bonjourFingerprintKey],
                  txt[VantageNetwork.bonjourProtocolKey] == String(VantageProtocol.version) else { continue }
            found[fingerprint] = result.endpoint
        }
        return found
    }
}

/// One way to reach a saved computer, in the order to try them.
struct HostRoute: Sendable, CustomStringConvertible {
    enum Kind: Sendable, Equatable {
        /// The computer's Bonjour service on the local network, found by the key this device paired with.
        case bonjour
        /// The computer's saved address: usually Tailscale; what it really is shows once the
        /// connection is open (`PathReach`).
        case saved
    }

    let endpoint: NWEndpoint
    let kind: Kind

    var description: String {
        switch kind {
        case .bonjour: "local network"
        case .saved: "saved address"
        }
    }

    /// Where an open connection actually goes, from the addresses at both ends.
    enum PathReach: Sendable, Equatable, CustomStringConvertible {
        /// A Tailscale address, reached from this device's own Tailscale address: WireGuard
        /// authenticates the computer's node and seals the stream.
        case tailnet
        /// A private, link-local or unique-local address, or Tailscale's range reached some other way.
        case privateNetwork
        /// This same machine (a test host).
        case loopback
        /// A public address: no Casement Host accepts it, so nothing is sent.
        case internet

        var description: String {
            switch self {
            case .tailnet: "tailnet"
            case .privateNetwork: "private network"
            case .loopback: "loopback"
            case .internet: "internet"
            }
        }
    }

    /// What a connection on this route may do once its path is known.
    struct Rules: Sendable, Equatable {
        /// Offer a key share (an older host, or one inside Tailscale, ignores it).
        var offersEncryption: Bool
        /// Refuse a host that doesn't answer the share: nothing else protects the stream.
        var requiresEncryption: Bool
        /// Accept a key this device has never seen and send the six-digit code: only over
        /// Tailscale, which has already authenticated the computer's node. Anywhere else a key
        /// comes from a pairing link, never from the network.
        var mayLearnKey: Bool
    }

    enum Refusal: Error, Equatable {
        /// The address resolved to a public one, which no Casement Host takes.
        case publicAddress
        /// No key on record and this path isn't Tailscale: whatever answers can't be trusted yet.
        case needsPairing
    }

    /// The rules for this route on `path`, or why nothing may be sent.
    func rules(on path: PathReach) throws(Refusal) -> Rules {
        switch path {
        case .internet: throw .publicAddress
        case .tailnet where kind == .saved: return Rules(offersEncryption: false, requiresEncryption: false, mayLearnKey: true)
        case .loopback where kind == .saved && !ClientOptions.loopbackIsPrivate:
            // A DEBUG test host: encrypted when it answers, pairing with the code as over Tailscale.
            return Rules(offersEncryption: true, requiresEncryption: false, mayLearnKey: Self.loopbackMayLearnKey)
        default:
            // Off Tailscale (and the Bonjour route always, whatever its address): Casement's own
            // encryption, against the key this device already holds.
            return Rules(offersEncryption: true, requiresEncryption: true, mayLearnKey: false)
        }
    }

    /// A release build never treats loopback as Tailscale.
    private static var loopbackMayLearnKey: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// Where `channel`, once started, actually goes: a Tailscale address counts as Tailscale only
    /// when this device reached it from one of its own Tailscale addresses (100.64.0.0/10 is also
    /// carrier-grade NAT's range, and other VPNs').
    nonisolated static func pathReach(of channel: MessageChannel) -> PathReach {
        guard case let .hostPort(remote, _)? = channel.remoteEndpoint else { return .internet }
        let local: NWEndpoint.Host? = if case let .hostPort(host, _)? = channel.localEndpoint { host } else { nil }
        return pathReach(remote: remote, local: local, ownTailscaleAddresses: VantageNetwork.localTailscaleAddressBytes())
    }

    nonisolated static func pathReach(remote: NWEndpoint.Host, local: NWEndpoint.Host?, ownTailscaleAddresses: Set<Data>) -> PathReach {
        switch PeerReach.classify(remote: remote, local: local, ownTailscaleAddresses: ownTailscaleAddresses) {
        case .tailnet?: .tailnet
        case .privateNetwork?: .privateNetwork
        case .loopback?: .loopback
        case nil: .internet
        }
    }

    /// The computer's local service when it's advertising there under the key this device paired
    /// with, then its saved address. A computer this device hasn't connected to yet (no key on
    /// record) is only ever reached at its saved address.
    static func candidates(for device: SavedDevice, port: NWEndpoint.Port, discovery: LocalDiscovery = .shared) -> [HostRoute] {
        var routes: [HostRoute] = []
        if let key = device.hostPublicKey, let local = discovery.endpoint(forHostKey: key) {
            routes.append(HostRoute(endpoint: local, kind: .bonjour))
        }
        routes.append(saved(host: device.host, port: port))
        return routes
    }

    /// The saved address. What it reaches decides its rules once the connection is open.
    static func saved(host: String, port: NWEndpoint.Port) -> HostRoute {
        HostRoute(endpoint: .hostPort(host: NWEndpoint.Host(host), port: port), kind: .saved)
    }

    /// How long a route gets to answer before the next is tried: a local service that went away
    /// a moment ago shouldn't hold up the Tailscale route for long.
    var connectTimeout: Duration {
        switch kind {
        case .bonjour: .seconds(4)
        case .saved: .seconds(15)
        }
    }

    /// The saved address is written as a private or link-local IP (a home-network address rather
    /// than a Tailscale one), before any connection says where it really goes.
    var looksPrivate: Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        return VantageNetwork.isLocalNetworkAddress(host)
    }
}

extension HostRoute.Refusal {
    /// What to tell the person.
    func message(deviceName: String, host: HostNoun) -> String {
        switch self {
        case .publicAddress:
            "That address is on the internet. Casement Host only accepts Tailscale, your home network, or your own VPN."
        case .needsPairing:
            "Pair this device with \(deviceName) over Tailscale, or scan the pairing code Casement Host shows on \(host.the)."
        }
    }
}
