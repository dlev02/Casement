import Foundation
import Network
import VantageCore

/// Tells screen sessions when this device's network really changed: a different interface or
/// gateway, the network coming or going, or Tailscale's own address appearing. One monitor for the
/// whole app, started by the first session and independent of any view.
nonisolated enum NetworkPathWatch {
    /// Posted on the main queue; `usableKey` says whether there is a network at all now.
    static let changed = Notification.Name("vantage.networkPathChanged")
    static let usableKey = "usable"

    /// What has to differ for a change to count. `NWPathMonitor` also reports changes that move
    /// no route (expensive or constrained flags, a DNS server), which say nothing about a session.
    private struct Signature: Equatable, Sendable {
        var isUsable: Bool
        var interfaces: [String]
        var gateways: [String]
        /// Tailscale comes up a moment after the network does, without a new gateway.
        var tailscale: VantageNetwork.LocalTailscaleStatus
    }

    private final class Watch: @unchecked Sendable {
        private let monitor = NWPathMonitor()
        private let queue = DispatchQueue(label: "vantage.pathwatch")
        private var last: Signature? // `queue` only

        init() {
            monitor.pathUpdateHandler = { [weak self] path in self?.update(path) }
            monitor.start(queue: queue)
        }

        private func update(_ path: NWPath) {
            let now = Signature(isUsable: path.status == .satisfied, interfaces: path.availableInterfaces.map(\.name),
                                gateways: path.gateways.map { "\($0)" }, tailscale: VantageNetwork.localTailscaleStatus())
            let previous = last
            last = now
            // The first report is what the network already was.
            guard let previous, previous != now else { return }
            Log(.client).info("network changed: \(now.isUsable ? "usable" : "none", privacy: .public), \(now.interfaces.count) interfaces, tailscale \(now.tailscale.isConnected, privacy: .public)")
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: NetworkPathWatch.changed, object: nil,
                                                userInfo: [NetworkPathWatch.usableKey: now.isUsable])
            }
        }
    }

    private static let watch = Watch()

    static func start() { _ = watch }
}
