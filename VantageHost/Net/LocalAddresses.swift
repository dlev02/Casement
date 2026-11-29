import Foundation
import Network
import VantageCore

/// This Mac's own addresses where a device can reach Casement Host without Tailscale (Settings ›
/// General › This Mac's Addresses, and the private addresses a pairing link carries): private and
/// link-local IPv4 addresses on its Wi-Fi, Ethernet and VPN interfaces. Addresses in Tailscale's
/// range are left out (Tailscale's own interface, and so also another VPN using that range).
nonisolated enum LocalAddresses {
    struct Entry: Hashable, Sendable, Identifiable {
        /// "Wi-Fi", "Ethernet", "VPN", or the interface's name.
        var kind: String
        var address: String
        var id: String { address }
    }

    /// The addresses right now, Wi-Fi and Ethernet before VPNs. A synthetic host (DEBUG) has only
    /// loopback, so its pairing link, Settings and screenshots never carry this Mac's real address.
    static func current() async -> [Entry] {
        if HostOptions.shared.syntheticCapture { return [Entry(kind: "Loopback", address: "127.0.0.1")] }
        let types = await interfaceTypes()
        var entries: [Entry] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard let sa = current.pointee.ifa_addr, Int32(sa.pointee.sa_family) == AF_INET,
                  (current.pointee.ifa_flags & UInt32(IFF_UP)) != 0, (current.pointee.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            var addr = sockaddr_in()
            memcpy(&addr, sa, MemoryLayout<sockaddr_in>.size)
            let raw = withUnsafeBytes(of: &addr.sin_addr) { Data($0) }
            guard let v4 = IPv4Address(raw), VantageNetwork.isLocalNetworkAddress(.ipv4(v4)) else { continue }
            let name = String(cString: current.pointee.ifa_name)
            entries.append(Entry(kind: label(name, type: types[name]), address: v4.debugDescription))
        }
        let rank = ["Wi-Fi": 0, "Ethernet": 1, "VPN": 2]
        return entries.sorted { (rank[$0.kind] ?? 3, $0.address) < (rank[$1.kind] ?? 3, $1.address) }
    }

    private static func label(_ name: String, type: NWInterface.InterfaceType?) -> String {
        switch type {
        case .wifi?: return "Wi-Fi"
        case .wiredEthernet?: return "Ethernet"
        default:
            if ["utun", "ipsec", "ppp", "wg", "zt", "tun", "tap"].contains(where: name.hasPrefix) { return "VPN" }
            return name
        }
    }

    /// Interface names to their kinds, from the system's current path.
    private static func interfaceTypes() async -> [String: NWInterface.InterfaceType] {
        let monitor = NWPathMonitor()
        let interfaces: [NWInterface] = await withCheckedContinuation { continuation in
            let once = Once()
            monitor.pathUpdateHandler = { path in if once.take() { continuation.resume(returning: path.availableInterfaces) } }
            monitor.start(queue: DispatchQueue(label: "vantage.host.addresses"))
        }
        monitor.cancel()
        return Dictionary(interfaces.map { ($0.name, $0.type) }, uniquingKeysWith: { first, _ in first })
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func take() -> Bool { lock.withLock { defer { done = true }; return !done } }
    }
}
