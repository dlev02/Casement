import Foundation
import Network

/// Where a host's peer reaches it from, which decides what the connection needs.
public enum PeerReach: Sendable, Equatable {
    /// Inside Tailscale: the connection arrived at this computer's own Tailscale address, so
    /// WireGuard already encrypts and authenticates the stream.
    case tailnet
    /// Anything else the host takes: the home network, a cable, the person's own VPN, or an
    /// address in Tailscale's range that didn't arrive through Tailscale (a carrier network or
    /// another VPN using 100.64.0.0/10). Casement encrypts the stream itself, and only a device
    /// that already paired, or that brings the pairing link on show, may sign in.
    case privateNetwork
    /// The same computer (Debug builds only): encrypted when the device offers it, so tests can
    /// run both kinds of connection over loopback.
    case loopback

    /// The challenge answers a device's key share.
    public var encryptsWhenOffered: Bool { self != .tailnet }

    /// Which kind of peer a connection from `remote` is, given the address it arrived at on this
    /// computer (`local`) and this computer's own Tailscale addresses
    /// (`VantageNetwork.localTailscaleAddressBytes()`); nil for one no host accepts (a public
    /// address). Tailscale's ranges are only a hint: 100.64.0.0/10 is also carrier-grade NAT's
    /// shared space and other VPNs' default, so a peer counts as Tailscale only when the
    /// connection reached one of this computer's own Tailscale addresses.
    public static func classify(remote: NWEndpoint.Host, local: NWEndpoint.Host?, ownTailscaleAddresses: Set<Data>) -> PeerReach? {
        if VantageNetwork.isLoopback(remote) { return .loopback }
        if VantageNetwork.isTailscaleIP(remote) {
            if let local, let bytes = VantageNetwork.addressBytes(of: local), ownTailscaleAddresses.contains(bytes) { return .tailnet }
            return .privateNetwork
        }
        if VantageNetwork.isLocalNetworkAddress(remote) { return .privateNetwork }
        return nil
    }

    /// Whether a host could take a connection from `remote` at all, before it knows the address
    /// the connection arrived at: Tailscale's ranges (decided by `classify` once it starts), private
    /// addresses while `acceptsPrivate`, loopback while `acceptsLoopback`. Anything else is closed
    /// before a byte is read.
    public static func mayAccept(remote: NWEndpoint.Host, acceptsPrivate: Bool, acceptsLoopback: Bool) -> Bool {
        if VantageNetwork.isLoopback(remote) { return acceptsLoopback }
        if VantageNetwork.isTailscaleIP(remote) { return true }
        return acceptsPrivate && VantageNetwork.isLocalNetworkAddress(remote)
    }
}

public enum VantageNetwork {
    /// TCP parameters tuned for an interactive stream inside a WireGuard tunnel
    /// (MTU 1280): no Nagle, aggressive keepalive for fast dead-peer detection.
    public static func tcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 8
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.serviceClass = .interactiveVideo
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = false
        return parameters
    }

    /// The session's file channel: the same TCP tuning, marked as background traffic while a live
    /// screen stream shares the link so video and input win, or `.responsiveData` when files move
    /// without a screen so LEDBAT doesn't hold the transfer back.
    public static func bulkParameters(serviceClass: NWParameters.ServiceClass = .background) -> NWParameters {
        let parameters = tcpParameters()
        parameters.serviceClass = serviceClass
        return parameters
    }

    /// Tailscale's IPv4 range (CGNAT 100.64.0.0/10).
    public static func isTailscaleIPv4(_ address: IPv4Address) -> Bool {
        let bytes = address.rawValue
        guard bytes.count == 4 else { return false }
        return bytes[0] == 100 && (bytes[1] & 0xC0) == 0x40
    }

    /// Tailscale's IPv6 ULA range (fd7a:115c:a1e0::/48).
    public static func isTailscaleIPv6(_ address: IPv6Address) -> Bool {
        let bytes = address.rawValue
        guard bytes.count == 16 else { return false }
        return bytes[0] == 0xFD && bytes[1] == 0x7A && bytes[2] == 0x11 && bytes[3] == 0x5C && bytes[4] == 0xA1 && bytes[5] == 0xE0
    }

    /// Loopback (127.0.0.1 / ::1), used for same-machine sessions and local testing.
    public static func isLoopback(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let a): return a == .loopback
        case .ipv6(let a): return a == .loopback
        case .name(let n, _): return n == "localhost" || n == "127.0.0.1" || n == "::1"
        @unknown default: return false
        }
    }

    /// A peer the host may accept: on the tailnet, or loopback (same machine).
    public static func isAcceptablePeer(_ host: NWEndpoint.Host) -> Bool {
        isTailscaleAddress(host) || isLoopback(host)
    }

    public static func isTailscaleAddress(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let address):
            return isTailscaleIPv4(address)
        case .ipv6(let address):
            return isTailscaleIPv6(address)
        case .name(let name, _):
            if let v4 = IPv4Address(name) { return isTailscaleIPv4(v4) }
            if let v6 = IPv6Address(name) { return isTailscaleIPv6(v6) }
            return name.hasSuffix(".ts.net") || name.hasSuffix(".ts.net.")
        @unknown default:
            return false
        }
    }

    /// An IP address (not a name) in Tailscale's ranges.
    public static func isTailscaleIP(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let address): return isTailscaleIPv4(address)
        case .ipv6(let address): return address.asIPv4.map(isTailscaleIPv4) ?? isTailscaleIPv6(address)
        case .name(let name, _):
            if let v4 = IPv4Address(name) { return isTailscaleIPv4(v4) }
            if let v6 = IPv6Address(name) { return v6.asIPv4.map(isTailscaleIPv4) ?? isTailscaleIPv6(v6) }
            return false
        @unknown default: return false
        }
    }

    /// An IP address's bytes for comparing addresses: 4 for IPv4 (an IPv4-mapped IPv6 address
    /// too), 16 for IPv6 without its zone; nil for a name.
    public static func addressBytes(of host: NWEndpoint.Host) -> Data? {
        switch host {
        case .ipv4(let address): return address.rawValue
        case .ipv6(let address): return address.asIPv4?.rawValue ?? address.rawValue
        case .name(let name, _):
            if let v4 = IPv4Address(name) { return v4.rawValue }
            if let v6 = IPv6Address(name) { return v6.asIPv4?.rawValue ?? v6.rawValue }
            return nil
        @unknown default: return nil
        }
    }

    /// This computer's own addresses in Tailscale's ranges, as `addressBytes` gives them.
    public static func localTailscaleAddressBytes() -> Set<Data> {
        Set(localTailscaleAddresses().compactMap { addressBytes(of: NWEndpoint.Host($0)) })
    }

    // MARK: Local network

    /// The Bonjour service a host advertises when it takes local-network connections.
    public static let bonjourServiceType = "_casement._tcp"
    /// TXT record keys: the host key's fingerprint (`DeviceIdentity.fingerprint`), which is how a
    /// device finds the computer it paired with whatever its name or address is now; the protocol
    /// version; the platform. A fingerprint is only a hint: the handshake still proves the key.
    public static let bonjourFingerprintKey = "fp"
    public static let bonjourProtocolKey = "pv"
    public static let bonjourPlatformKey = "os"

    /// A private, link-local or unique-local address that isn't Tailscale's: the home network, a
    /// cable's link-local network, a Thunderbolt bridge. Public addresses never count, so a
    /// forwarded port on the router can't reach a host.
    public static func isLocalNetworkAddress(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let address):
            return isPrivateIPv4(address)
        case .ipv6(let address):
            return isPrivateIPv6(address)
        case .name(let name, _):
            if let v4 = IPv4Address(name) { return isPrivateIPv4(v4) }
            if let v6 = IPv6Address(name) { return isPrivateIPv6(v6) }
            return false
        @unknown default:
            return false
        }
    }

    static func isPrivateIPv4(_ address: IPv4Address) -> Bool {
        let b = [UInt8](address.rawValue)
        guard b.count == 4 else { return false }
        return b[0] == 10 || (b[0] == 172 && (b[1] & 0xF0) == 16) || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
    }

    static func isPrivateIPv6(_ address: IPv6Address) -> Bool {
        let b = [UInt8](address.rawValue)
        guard b.count == 16, !isTailscaleIPv6(address) else { return false }
        if let v4 = address.asIPv4 { return isPrivateIPv4(v4) } // ::ffff:192.168.x.x
        return (b[0] == 0xFE && (b[1] & 0xC0) == 0x80) || (b[0] & 0xFE) == 0xFC // fe80::/10, fc00::/7
    }

    /// A snapshot of one local network interface's flags and IP addresses, used to inspect
    /// Tailscale and VPN state without touching live system interfaces in tests.
    public struct NetworkInterfaceSnapshot: Sendable, Equatable {
        public let name: String
        public let isUp: Bool
        public let isRunning: Bool
        public let isLoopback: Bool
        public let ipv4Addresses: [IPv4Address]
        public let ipv6Addresses: [IPv6Address]

        public init(name: String, isUp: Bool = true, isRunning: Bool = true, isLoopback: Bool = false,
                    ipv4Addresses: [IPv4Address] = [], ipv6Addresses: [IPv6Address] = []) {
            self.name = name
            self.isUp = isUp
            self.isRunning = isRunning
            self.isLoopback = isLoopback
            self.ipv4Addresses = ipv4Addresses
            self.ipv6Addresses = ipv6Addresses
        }

        /// Active (`IFF_UP | IFF_RUNNING`) and not loopback.
        public var isActiveNonLoopback: Bool { isUp && isRunning && !isLoopback }

        /// A VPN tunnel interface on Apple platforms (`utun*`, `ipsec*`, `ppp*`).
        public var isTunnel: Bool {
            name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp")
        }
    }

    /// What this device's active interfaces say about local Tailscale connectivity and other VPNs.
    public enum LocalTailscaleStatus: Sendable, Equatable {
        /// At least one UP+RUNNING interface carries Tailscale's exclusive IPv6 ULA
        /// (`fd7a:115c:a1e0::/48`); `addresses` lists its `100.64.0.0/10` IPv4 and
        /// `fd7a:115c:a1e0::/48` IPv6 addresses.
        case connected(addresses: [String])
        /// No UP+RUNNING interface carries `fd7a:115c:a1e0::/48`, but one carries a
        /// `100.64.0.0/10` IPv4 address (e.g. another WireGuard VPN such as Windscribe or Mullvad,
        /// Cloudflare WARP, cellular CGNAT, or IPv6-disabled Headscale).
        case ambiguousCGNAT(addresses: [String], hasOtherVPN: Bool)
        /// No Tailscale or CGNAT address on any active interface; `otherVPNActive` is true when
        /// an active `utun*`/`ipsec*`/`ppp*` tunnel interface carries a routable address.
        case disconnected(otherVPNActive: Bool)

        /// True only when an active interface carries Tailscale's exclusive IPv6 ULA prefix.
        public var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }

        /// True when Tailscale isn't confirmed connected and another VPN tunnel interface is active.
        public var otherVPNActive: Bool {
            switch self {
            case .connected: false
            case .ambiguousCGNAT(_, let hasOtherVPN): hasOtherVPN
            case .disconnected(let otherVPNActive): otherVPNActive
            }
        }

        /// The confirmed Tailscale addresses, or empty when Tailscale isn't confirmed connected.
        public var connectedAddresses: [String] {
            if case .connected(let addresses) = self { return addresses }
            return []
        }
    }

    static func isRoutableIPv4(_ address: IPv4Address) -> Bool {
        let b = [UInt8](address.rawValue)
        guard b.count == 4 else { return false }
        if b[0] == 0 || b[0] == 127 { return false } // 0.0.0.0/8, 127.0.0.0/8
        if b[0] == 169 && b[1] == 254 { return false } // 169.254.0.0/16 link-local
        if (b[0] & 0xF0) == 0xE0 { return false } // 224.0.0.0/4 multicast
        if b == [255, 255, 255, 255] { return false }
        return true
    }

    static func isRoutableIPv6(_ address: IPv6Address) -> Bool {
        let b = [UInt8](address.rawValue)
        guard b.count == 16 else { return false }
        if let v4 = address.asIPv4 { return isRoutableIPv4(v4) }
        if address == .loopback || b.allSatisfy({ $0 == 0 }) { return false } // ::1, ::
        if b[0] == 0xFE && (b[1] & 0xC0) == 0x80 { return false } // fe80::/10 link-local
        if b[0] == 0xFF { return false } // ff00::/8 multicast
        return true
    }

    private static func hasRoutableAddress(_ interface: NetworkInterfaceSnapshot) -> Bool {
        interface.ipv4Addresses.contains(where: isRoutableIPv4) || interface.ipv6Addresses.contains(where: isRoutableIPv6)
    }

    /// Classifies local Tailscale and other-VPN state from a set of interface snapshots.
    public static func localTailscaleStatus(interfaces: [NetworkInterfaceSnapshot]) -> LocalTailscaleStatus {
        var confirmedAddresses: [String] = []
        var cgnatAddresses: [String] = []
        var hasOtherVPN = false

        for iface in interfaces where iface.isActiveNonLoopback {
            let tsV6 = iface.ipv6Addresses.filter(isTailscaleIPv6)
            let tsV4 = iface.ipv4Addresses.filter(isTailscaleIPv4)
            if !tsV6.isEmpty {
                confirmedAddresses.append(contentsOf: tsV4.map(\.debugDescription))
                confirmedAddresses.append(contentsOf: tsV6.map(\.debugDescription))
            } else {
                if !tsV4.isEmpty {
                    cgnatAddresses.append(contentsOf: tsV4.map(\.debugDescription))
                }
                if iface.isTunnel, hasRoutableAddress(iface) {
                    hasOtherVPN = true
                }
            }
        }

        if !confirmedAddresses.isEmpty {
            return .connected(addresses: confirmedAddresses)
        }
        if !cgnatAddresses.isEmpty {
            return .ambiguousCGNAT(addresses: cgnatAddresses, hasOtherVPN: hasOtherVPN)
        }
        return .disconnected(otherVPNActive: hasOtherVPN)
    }

    /// Inspects this device's active local interfaces for Tailscale and other VPN tunnels.
    public static func localTailscaleStatus() -> LocalTailscaleStatus {
        localTailscaleStatus(interfaces: localInterfaceSnapshots())
    }

    static func localInterfaceSnapshots() -> [NetworkInterfaceSnapshot] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        struct Accumulator {
            let name: String
            let isUp: Bool
            let isRunning: Bool
            let isLoopback: Bool
            var ipv4: [IPv4Address] = []
            var ipv6: [IPv6Address] = []
        }

        var order: [String] = []
        var byName: [String: Accumulator] = [:]

        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard let rawName = current.pointee.ifa_name else { continue }
            let name = String(cString: rawName)
            let flags = current.pointee.ifa_flags
            if byName[name] == nil {
                order.append(name)
                byName[name] = Accumulator(
                    name: name,
                    isUp: (flags & UInt32(IFF_UP)) != 0,
                    isRunning: (flags & UInt32(IFF_RUNNING)) != 0,
                    isLoopback: (flags & UInt32(IFF_LOOPBACK)) != 0
                )
            }
            guard let sa = current.pointee.ifa_addr else { continue }
            let family = Int32(sa.pointee.sa_family)
            if family == AF_INET {
                var addr = sockaddr_in()
                memcpy(&addr, sa, MemoryLayout<sockaddr_in>.size)
                let raw = withUnsafeBytes(of: &addr.sin_addr) { Data($0) }
                if let v4 = IPv4Address(raw) {
                    byName[name]?.ipv4.append(v4)
                }
            } else if family == AF_INET6 {
                var addr = sockaddr_in6()
                memcpy(&addr, sa, MemoryLayout<sockaddr_in6>.size)
                let raw = withUnsafeBytes(of: &addr.sin6_addr) { Data($0) }
                if let v6 = IPv6Address(raw) {
                    byName[name]?.ipv6.append(v6)
                }
            }
        }

        return order.compactMap { name in
            byName[name].map {
                NetworkInterfaceSnapshot(
                    name: $0.name, isUp: $0.isUp, isRunning: $0.isRunning, isLoopback: $0.isLoopback,
                    ipv4Addresses: $0.ipv4, ipv6Addresses: $0.ipv6
                )
            }
        }
    }

    /// Enumerates active (`IFF_UP | IFF_RUNNING`) local interface addresses inside Tailscale's
    /// ranges, preferring interfaces confirmed by Tailscale's exclusive IPv6 ULA (`fd7a:115c:a1e0::/48`).
    public static func localTailscaleAddresses(interfaces: [NetworkInterfaceSnapshot]) -> [String] {
        switch localTailscaleStatus(interfaces: interfaces) {
        case .connected(let addresses): addresses
        case .ambiguousCGNAT(let addresses, _): addresses
        case .disconnected: []
        }
    }

    /// Enumerates active local interface addresses that fall inside Tailscale's ranges.
    public static func localTailscaleAddresses() -> [String] {
        localTailscaleAddresses(interfaces: localInterfaceSnapshots())
    }
}
