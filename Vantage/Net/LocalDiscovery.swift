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

    private let log = Log(.discovery)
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
        /// The computer's private address (`SavedDevice.privateAddress`): its own VPN or home network.
        case privateAddress
        /// The computer's saved address: usually Tailscale; what it really is shows once the
        /// connection is open (`PathReach`).
        case saved
    }

    let endpoint: NWEndpoint
    let kind: Kind

    var description: String {
        switch kind {
        case .bonjour: "local network"
        case .privateAddress: "private address"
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

    /// The ways to reach a saved computer, in order: its local service when it's advertising there
    /// under the key this device paired with, its private address, then its saved (Tailscale)
    /// address. The first two need that key: a computer this device hasn't paired with is only
    /// reached at its saved address. A Tailscale address is left out when Tailscale isn't up on
    /// this device and another route is there to try.
    static func candidates(for device: SavedDevice, port: NWEndpoint.Port, discovery: LocalDiscovery = .shared,
                           tailscaleActive: Bool = VantageNetwork.localTailscaleStatus().isConnected) -> [HostRoute] {
        var routes: [HostRoute] = []
        if let key = device.hostPublicKey, let local = discovery.endpoint(forHostKey: key) {
            routes.append(HostRoute(endpoint: local, kind: .bonjour))
        }
        if device.hostPublicKey != nil, let address = device.privateEndpoint, let privatePort = NWEndpoint.Port(rawValue: address.port),
           !(DeviceMerge.normalizedHost(address.host) == DeviceMerge.normalizedHost(device.host) && address.port == port.rawValue) {
            routes.append(HostRoute(endpoint: .hostPort(host: NWEndpoint.Host(address.host), port: privatePort), kind: .privateAddress))
        }
        let saved = saved(host: device.host, port: port)
        if tailscaleActive || routes.isEmpty || !VantageNetwork.isTailscaleAddress(NWEndpoint.Host(device.host)) {
            routes.append(saved)
        }
        return routes
    }

    /// The private address on its own (Test on save, Check Connection), whether or not a key is on record.
    static func privateRoute(_ address: ConnectionAddress) -> HostRoute? {
        NWEndpoint.Port(rawValue: address.port).map { HostRoute(endpoint: .hostPort(host: NWEndpoint.Host(address.host), port: $0), kind: .privateAddress) }
    }

    /// The saved address. What it reaches decides its rules once the connection is open.
    static func saved(host: String, port: NWEndpoint.Port) -> HostRoute {
        HostRoute(endpoint: .hostPort(host: NWEndpoint.Host(host), port: port), kind: .saved)
    }

    /// How long a route gets to answer before the next is tried: a local service that went away
    /// a moment ago shouldn't hold up the Tailscale route for long.
    nonisolated var connectTimeout: Duration {
        switch kind {
        case .bonjour: .seconds(4)
        case .privateAddress: .seconds(3)
        case .saved: .seconds(15)
        }
    }

    /// How long an already-connected route gets to finish signing in: a Mac handing off a prior
    /// session (`ScreenHandoff`, up to 4 s) or waking a sleeping display (up to 3 s) needs more
    /// than the 3–4 s local TCP connect timeout.
    nonisolated var handshakeTimeout: Duration {
        switch kind {
        case .bonjour, .privateAddress: .seconds(10)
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

extension HostRoute {
    /// Opens the first of `routes` to connect. Route n+1's TCP connect starts when route n hasn't
    /// connected within `stagger` or has failed, so a VPN that's switched off (whose address
    /// usually times out rather than refusing) doesn't hold up Tailscale for its whole timeout.
    /// The first to connect wins and the rest are closed; only the TCP connect races, so the
    /// computer never sees two sign-ins. Nil when none connected within its `connectTimeout`.
    static func connectFirst(_ routes: [HostRoute], label: String,
                             stagger: Duration = .milliseconds(750),
                             maxBufferedMessages: Int? = nil) async -> (index: Int, channel: MessageChannel)? {
        var refused = false
        return await connectFirst(routes, label: label, stagger: stagger, maxBufferedMessages: maxBufferedMessages, refused: &refused)
    }

    /// As above; `refused` says whether any route was turned away outright (nothing listening
    /// there) rather than left unanswered, so a failure can say which.
    static func connectFirst(_ routes: [HostRoute], label: String, stagger: Duration = .milliseconds(750),
                             maxBufferedMessages: Int? = nil,
                             refused: inout Bool) async -> (index: Int, channel: MessageChannel)? {
        let channels = routes.map {
            MessageChannel(connection: NWConnection(to: $0.endpoint, using: VantageNetwork.tcpParameters()),
                           label: label, maxBufferedMessages: maxBufferedMessages)
        }
        enum Event: Sendable { case connected(Int), failed(Int, refused: Bool), tick(after: Int) }
        let (winner, wasRefused): (Int?, Bool) = await withTaskGroup(of: Event.self) { group in
            var wasRefused = false
            var launched = 0
            var failed = 0
            func launch() {
                let index = launched
                launched += 1
                let channel = channels[index], limit = routes[index].connectTimeout
                group.addTask {
                    let timer = Task {
                        do { try await Task.sleep(for: limit) } catch { return }
                        await channel.close()
                    }
                    defer { timer.cancel() }
                    do {
                        try await channel.start()
                        return .connected(index)
                    } catch {
                        return .failed(index, refused: "\(error)".localizedCaseInsensitiveContains("refused"))
                    }
                }
                if launched < routes.count {
                    group.addTask {
                        try? await Task.sleep(for: stagger)
                        return .tick(after: index)
                    }
                }
            }
            launch()
            var winner: Int?
            for await event in group {
                switch event {
                case .connected(let index):
                    winner = index
                case .failed(_, let refused):
                    if refused { wasRefused = true }
                    failed += 1
                    if failed == launched, launched < routes.count { launch() }
                case .tick(let after):
                    if launched == after + 1 { launch() }
                }
                if winner != nil || failed == routes.count { break }
            }
            group.cancelAll()
            for (index, channel) in channels.enumerated() where index != winner { await channel.close() }
            return (winner, wasRefused)
        }
        refused = wasRefused
        return winner.map { ($0, channels[$0]) }
    }
}

extension HostRoute.Refusal {
    /// What to tell the person.
    func message(deviceName: String, host: HostNoun) -> String {
        switch self {
        case .publicAddress:
            "That address is on the internet. Casement Host only accepts Tailscale, your home network, or your own VPN."
        case .needsPairing:
            "Pair this device with \(deviceName) over Tailscale, or scan the pairing QR code Casement Host shows on \(host.the)."
        }
    }
}
