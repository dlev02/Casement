import Foundation
import Network
import Testing
@testable import VantageCore

/// Classifying local interfaces for Tailscale vs. other VPNs and CGNAT (`VantageNetwork.localTailscaleStatus`).
struct LocalTailscaleStatusTests {
    private func v4(_ string: String) -> IPv4Address { IPv4Address(string)! }
    private func v6(_ string: String) -> IPv6Address { IPv6Address(string)! }

    @Test func tailscaleInterfaceWithIPv4AndIPv6IsConnected() {
        let interfaces = [
            VantageNetwork.NetworkInterfaceSnapshot(name: "lo0", isLoopback: true, ipv4Addresses: [v4("127.0.0.1")], ipv6Addresses: [v6("::1")]),
            VantageNetwork.NetworkInterfaceSnapshot(name: "en0", ipv4Addresses: [v4("192.168.1.50")], ipv6Addresses: [v6("fe80::1")]),
            VantageNetwork.NetworkInterfaceSnapshot(
                name: "utun4",
                ipv4Addresses: [v4("100.64.0.10")],
                ipv6Addresses: [v6("fe80::4"), v6("fd7a:115c:a1e0::10")]
            ),
        ]

        let status = VantageNetwork.localTailscaleStatus(interfaces: interfaces)
        #expect(status == .connected(addresses: ["100.64.0.10", "fd7a:115c:a1e0::10"]))
        #expect(status.isConnected)
        #expect(!status.otherVPNActive)
        #expect(VantageNetwork.localTailscaleAddresses(interfaces: interfaces) == ["100.64.0.10", "fd7a:115c:a1e0::10"])
    }

    @Test func confirmedTailscaleInterfaceExcludesOtherCGNATInterfaces() {
        let interfaces = [
            VantageNetwork.NetworkInterfaceSnapshot(name: "pdp_ip0", ipv4Addresses: [v4("100.64.0.99")]),
            VantageNetwork.NetworkInterfaceSnapshot(
                name: "utun4",
                ipv4Addresses: [v4("100.64.0.10")],
                ipv6Addresses: [v6("fd7a:115c:a1e0::10")]
            ),
        ]

        let status = VantageNetwork.localTailscaleStatus(interfaces: interfaces)
        #expect(status == .connected(addresses: ["100.64.0.10", "fd7a:115c:a1e0::10"]))
        #expect(VantageNetwork.localTailscaleAddresses(interfaces: interfaces) == ["100.64.0.10", "fd7a:115c:a1e0::10"])
    }

    @Test func commercialWireGuardVPNUsingCGNATWithoutTailscaleULAIsNotTailscale() {
        let interfaces = [
            VantageNetwork.NetworkInterfaceSnapshot(name: "en0", ipv4Addresses: [v4("192.168.1.50")]),
            // Windscribe / Mullvad / WARP WireGuard tunnel: CGNAT IPv4 without Tailscale's fd7a:115c:a1e0::/48.
            VantageNetwork.NetworkInterfaceSnapshot(
                name: "utun5",
                ipv4Addresses: [v4("100.64.0.20")],
                ipv6Addresses: [v6("fe80::5")]
            ),
        ]

        let status = VantageNetwork.localTailscaleStatus(interfaces: interfaces)
        #expect(status == .ambiguousCGNAT(addresses: ["100.64.0.20"], hasOtherVPN: true))
        #expect(!status.isConnected)
        #expect(status.otherVPNActive)
        #expect(status.connectedAddresses.isEmpty)
        // Host address fallback still preserves CGNAT when no confirmed Tailscale interface exists.
        #expect(VantageNetwork.localTailscaleAddresses(interfaces: interfaces) == ["100.64.0.20"])
    }

    @Test func cellularCGNATWithoutTunnelIsAmbiguousWithoutOtherVPN() {
        let interfaces = [
            VantageNetwork.NetworkInterfaceSnapshot(name: "pdp_ip0", ipv4Addresses: [v4("100.64.0.55")]),
            VantageNetwork.NetworkInterfaceSnapshot(name: "utun0", ipv6Addresses: [v6("fe80::1")]),
        ]

        let status = VantageNetwork.localTailscaleStatus(interfaces: interfaces)
        #expect(status == .ambiguousCGNAT(addresses: ["100.64.0.55"], hasOtherVPN: false))
        #expect(!status.isConnected)
        #expect(!status.otherVPNActive)
    }

    @Test func openVPNIKEv2AndPPPTunnelsReportOtherVPNActive() {
        let openVPN = [
            VantageNetwork.NetworkInterfaceSnapshot(name: "utun3", ipv4Addresses: [v4("10.8.0.2")]),
        ]
        #expect(VantageNetwork.localTailscaleStatus(interfaces: openVPN) == .disconnected(otherVPNActive: true))
        #expect(VantageNetwork.localTailscaleStatus(interfaces: openVPN).otherVPNActive)

        let ikev2 = [
            VantageNetwork.NetworkInterfaceSnapshot(name: "ipsec0", ipv4Addresses: [v4("172.16.0.5")]),
        ]
        #expect(VantageNetwork.localTailscaleStatus(interfaces: ikev2) == .disconnected(otherVPNActive: true))

        let pppIPv6 = [
            VantageNetwork.NetworkInterfaceSnapshot(name: "ppp0", ipv6Addresses: [v6("2001:db8::2")]),
        ]
        #expect(VantageNetwork.localTailscaleStatus(interfaces: pppIPv6) == .disconnected(otherVPNActive: true))
    }

    @Test func staleDownOrNotRunningTailscaleInterfacesAreIgnored() {
        let interfaces = [
            VantageNetwork.NetworkInterfaceSnapshot(
                name: "utun4",
                isUp: false,
                isRunning: true,
                ipv4Addresses: [v4("100.64.0.10")],
                ipv6Addresses: [v6("fd7a:115c:a1e0::10")]
            ),
            VantageNetwork.NetworkInterfaceSnapshot(
                name: "utun6",
                isUp: true,
                isRunning: false,
                ipv4Addresses: [v4("100.64.0.11")],
                ipv6Addresses: [v6("fd7a:115c:a1e0::11")]
            ),
        ]

        let status = VantageNetwork.localTailscaleStatus(interfaces: interfaces)
        #expect(status == .disconnected(otherVPNActive: false))
        #expect(!status.isConnected)
        #expect(!status.otherVPNActive)
        #expect(VantageNetwork.localTailscaleAddresses(interfaces: interfaces).isEmpty)
    }

    @Test func staleDownTailscaleBesideActiveCommercialVPNReportsOtherVPN() {
        let interfaces = [
            VantageNetwork.NetworkInterfaceSnapshot(
                name: "utun4",
                isUp: false,
                isRunning: false,
                ipv4Addresses: [v4("100.64.0.10")],
                ipv6Addresses: [v6("fd7a:115c:a1e0::10")]
            ),
            VantageNetwork.NetworkInterfaceSnapshot(
                name: "utun5",
                ipv4Addresses: [v4("100.64.0.20")],
                ipv6Addresses: [v6("fe80::5")]
            ),
        ]

        let status = VantageNetwork.localTailscaleStatus(interfaces: interfaces)
        #expect(status == .ambiguousCGNAT(addresses: ["100.64.0.20"], hasOtherVPN: true))
        #expect(!status.isConnected)
        #expect(status.otherVPNActive)
    }

    @Test func noVPNAndSystemLinkLocalTunnelsReportDisconnected() {
        let interfaces = [
            VantageNetwork.NetworkInterfaceSnapshot(name: "lo0", isLoopback: true, ipv4Addresses: [v4("127.0.0.1")], ipv6Addresses: [v6("::1")]),
            VantageNetwork.NetworkInterfaceSnapshot(name: "en0", ipv4Addresses: [v4("192.168.1.50")], ipv6Addresses: [v6("fe80::1")]),
            VantageNetwork.NetworkInterfaceSnapshot(name: "utun0", ipv4Addresses: [v4("169.254.1.1")], ipv6Addresses: [v6("fe80::2")]),
            VantageNetwork.NetworkInterfaceSnapshot(name: "utun1", ipv6Addresses: [v6("ff02::1"), v6("::")]),
        ]

        let status = VantageNetwork.localTailscaleStatus(interfaces: interfaces)
        #expect(status == .disconnected(otherVPNActive: false))
        #expect(!status.isConnected)
        #expect(!status.otherVPNActive)
    }
}
