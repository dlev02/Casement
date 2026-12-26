import Foundation
import Network
import Synchronization
import VantageCore
import os

/// Accepts inbound Casement sessions: from peers in Tailscale's CGNAT/ULA ranges, and, while Local
/// and VPN Connections is on, from private, link-local and unique-local addresses too (the home
/// network, a cable, the person's own VPN), which it then advertises over Bonjour as
/// `_casement._tcp` with this Mac's key fingerprint so a device finds it whatever its name or
/// address. Binds on all interfaces and filters the peer address at accept time; a public address
/// is closed before a byte is read. Whether a peer in Tailscale's range really came through
/// Tailscale is known only once the connection has started (the address it arrived at), so the
/// controller decides that (`PeerReach.classify`); what a private peer may do is
/// `SessionAdmission`'s to decide.
nonisolated final class TailscaleListener: @unchecked Sendable {
    /// What the Bonjour advertisement says, while local connections are on.
    struct LocalAdvertisement: Equatable {
        var fingerprint: String
        var platform: HostPlatform
    }

    private let log = Log(.listener)
    private let port: UInt16
    /// The listener running now; nil once stopped.
    private let current = Mutex<NWListener?>(nil)
    private let queue = DispatchQueue(label: "vantage.listener")
    /// Set before `start`; nil keeps the listener on the tailnet only.
    var localAdvertisement: LocalAdvertisement?
    var onAccept: ((NWConnection) -> Void)?
    /// Called on the listener's queue with the listener the state belongs to. Whoever hops to
    /// another actor checks `isCurrent` after the hop: the listener may be replaced on the way.
    var onStateChange: ((NWListener, NWListener.State) -> Void)?

    init(port: UInt16 = VantageProtocol.defaultPort) {
        self.port = port
    }

    func start() throws {
        let parameters = VantageNetwork.tcpParameters()
        let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
        if let advertisement = localAdvertisement {
            // The service's name is the Mac's own (Sharing settings); the TXT record is what a
            // device matches on.
            let txt = NWTXTRecord([VantageNetwork.bonjourFingerprintKey: advertisement.fingerprint,
                                   VantageNetwork.bonjourProtocolKey: String(VantageProtocol.version),
                                   VantageNetwork.bonjourPlatformKey: advertisement.platform.rawValue])
            listener.service = NWListener.Service(type: VantageNetwork.bonjourServiceType, txtRecord: txt)
        }
        let acceptsLocal = localAdvertisement != nil
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            self.onStateChange?(listener, state)
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.evaluate(connection, acceptsLocal: acceptsLocal)
        }
        current.withLock { $0 = listener }
        listener.start(queue: queue)
        log.info("listening on port \(self.port)\(acceptsLocal ? " (tailnet, local and VPN)" : "", privacy: .public)")
    }

    /// Whether `listener` is the one running now, not one stopped or replaced since.
    func isCurrent(_ listener: NWListener) -> Bool { current.withLock { $0 === listener } }

    func stop() {
        current.withLock { listener in
            listener?.cancel()
            listener = nil
        }
    }

    private func evaluate(_ connection: NWConnection, acceptsLocal: Bool) {
        // For an inbound connection, `endpoint` is the remote peer and is known before start.
        log.info("inbound connection from \(String(describing: connection.endpoint), privacy: .public)")
        guard Self.mayAccept(connection.endpoint, acceptsLocal: acceptsLocal) else {
            log.error("rejecting connection from \(String(describing: connection.endpoint), privacy: .public): not Tailscale\(acceptsLocal ? " or a private address" : "", privacy: .public)")
            connection.cancel()
            return
        }
        onAccept?(connection)
    }

    static func mayAccept(_ endpoint: NWEndpoint, acceptsLocal: Bool) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        #if DEBUG
        let acceptsLoopback = true
        #else
        // Release builds never take loopback: a local process must not be able to reach the
        // pairing prompt that way.
        let acceptsLoopback = false
        #endif
        return PeerReach.mayAccept(remote: host, acceptsPrivate: acceptsLocal, acceptsLoopback: acceptsLoopback)
    }
}
