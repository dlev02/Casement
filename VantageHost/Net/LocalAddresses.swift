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

/// How a device reached this Mac, in the words the device uses for it (`GLOSSARY.md`, Route):
/// Tailscale; Local Network, an address on one of this Mac's own Wi-Fi or Ethernet networks;
/// Private Address, any other private address (the person's VPN); This Mac, a DEBUG loopback test.
/// The raw values are what `TrustStore` keeps as a device's last route ("localNetwork" from before
/// VPN connections were told apart).
nonisolated enum RouteName: String, Sendable {
    case tailscale = "tailnet"
    case localNetwork
    case privateAddress
    case thisMac = "loopback"

    static func of(_ reach: PeerReach, peerHost: String) -> RouteName {
        switch reach {
        case .tailnet: .tailscale
        case .loopback: .thisMac
        case .privateNetwork: LocalAddresses.isOnThisMacsNetworks(peerHost) ? .localNetwork : .privateAddress
        }
    }

    var text: String {
        switch self {
        case .tailscale: String(localized: "Tailscale")
        case .localNetwork: String(localized: "Local Network")
        case .privateAddress: String(localized: "Private Address")
        // `--demo-routes` (DEBUG): a loopback test device reads as one on Tailscale (pictures).
        case .thisMac: HostOptions.shared.demoRoutes ? String(localized: "Tailscale") : String(localized: "This Mac")
        }
    }
}

nonisolated extension LocalAddresses {
    /// `host` (an IP address, as the connection reported it) is on the subnet of one of this Mac's
    /// Wi-Fi or Ethernet interfaces (`en…`, `bridge…`), rather than reached through a VPN's.
    static func isOnThisMacsNetworks(_ host: String) -> Bool {
        let bare = host.split(separator: "%").first.map(String.init) ?? host
        let peer: [UInt8]
        if let v4 = IPv4Address(bare) { peer = Array(v4.rawValue) } else if let v6 = IPv6Address(bare) { peer = Array(v6.rawValue) } else { return false }
        if peer.count == 16, peer[0] == 0xFE, peer[1] & 0xC0 == 0x80 { return true } // link-local
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge"),
                  (current.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  let address = current.pointee.ifa_addr, let mask = current.pointee.ifa_netmask,
                  let own = bytes(of: address, family: address.pointee.sa_family),
                  let netmask = bytes(of: mask, family: address.pointee.sa_family), // a netmask's own family is often unset
                  own.count == peer.count, netmask.count == peer.count else { continue }
            if zip(zip(own, peer), netmask).allSatisfy({ ($0.0 & $1) == ($0.1 & $1) }) { return true }
        }
        return false
    }

    private static func bytes(of address: UnsafeMutablePointer<sockaddr>, family: sa_family_t) -> [UInt8]? {
        switch Int32(family) {
        case AF_INET:
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                withUnsafeBytes(of: pointer.pointee.sin_addr) { Array($0) }
            }
        case AF_INET6:
            return address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                withUnsafeBytes(of: pointer.pointee.sin6_addr) { Array($0) }
            }
        default:
            return nil
        }
    }
}
