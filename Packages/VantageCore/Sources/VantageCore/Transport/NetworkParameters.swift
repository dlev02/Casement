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

    /// The session's file channel: the same TCP tuning, but marked as bulk background traffic so
    /// the stack (and any DSCP-aware hop) favours the main stream's video and input over it.
    public static func bulkParameters() -> NWParameters {
        let parameters = tcpParameters()
        parameters.serviceClass = .background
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

    /// Enumerates local interface addresses that fall inside Tailscale's ranges.
    public static func localTailscaleAddresses() -> [String] {
        var addresses: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard let sa = current.pointee.ifa_addr else { continue }
            let family = Int32(sa.pointee.sa_family)
            if family == AF_INET {
                var addr = sockaddr_in()
                memcpy(&addr, sa, MemoryLayout<sockaddr_in>.size)
                let raw = withUnsafeBytes(of: &addr.sin_addr) { Data($0) }
                if let v4 = IPv4Address(raw), isTailscaleIPv4(v4) {
                    addresses.append(v4.debugDescription)
                }
            } else if family == AF_INET6 {
                var addr = sockaddr_in6()
                memcpy(&addr, sa, MemoryLayout<sockaddr_in6>.size)
                let raw = withUnsafeBytes(of: &addr.sin6_addr) { Data($0) }
                if let v6 = IPv6Address(raw), isTailscaleIPv6(v6) {
                    addresses.append(v6.debugDescription)
                }
            }
        }
        return addresses
    }
}
