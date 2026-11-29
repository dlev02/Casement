import Foundation
import Network
import Testing
@testable import VantageClientLogic
import VantageCore

/// The order a saved computer's routes are tried in and what each may do once its path is known:
/// the rules that keep a key off the network and the six-digit code inside Tailscale.
@MainActor
struct HostRouteTests {
    private let port = NWEndpoint.Port(rawValue: 47820)!

    @Test func routesComeInOrderAndOnlyAPairedComputerIsTriedOffTailscale() {
        var device = SavedDevice(name: "Studio", host: "studio.tail1234.ts.net", privateAddress: "10.8.0.2")
        // Never paired: only the saved address, whatever else is saved.
        #expect(HostRoute.candidates(for: device, port: port, tailscaleActive: true).map(\.kind) == [.saved])
        device.hostPublicKey = Data(repeating: 7, count: 32)
        #expect(HostRoute.candidates(for: device, port: port, tailscaleActive: true).map(\.kind) == [.privateAddress, .saved])
        // Tailscale off on this device: the private address alone.
        #expect(HostRoute.candidates(for: device, port: port, tailscaleActive: false).map(\.kind) == [.privateAddress])
        // A private address with its own port; and one that is just the saved address again.
        device.privateAddress = "[fd00::2]:5000"
        #expect(HostRoute.candidates(for: device, port: port, tailscaleActive: true).first?.endpoint
                == .hostPort(host: NWEndpoint.Host("fd00::2"), port: 5000))
        device.privateAddress = "studio.tail1234.ts.net"
        #expect(HostRoute.candidates(for: device, port: port, tailscaleActive: true).map(\.kind) == [.saved])
    }

    @Test func onlyTailscaleMayLearnAKeyOrTakeTheCode() throws {
        let saved = HostRoute.saved(host: "studio.tail1234.ts.net", port: port)
        let privateRoute = try #require(HostRoute.privateRoute(ConnectionAddress(host: "10.8.0.2", port: "47820")))
        #expect(try saved.rules(on: .tailnet) == .init(offersEncryption: false, requiresEncryption: false, mayLearnKey: true))
        #expect(try saved.rules(on: .privateNetwork) == .init(offersEncryption: true, requiresEncryption: true, mayLearnKey: false))
        // A private address that turns out to be Tailscale still needs Casement's encryption.
        #expect(try privateRoute.rules(on: .tailnet) == .init(offersEncryption: true, requiresEncryption: true, mayLearnKey: false))
        #expect(throws: HostRoute.Refusal.publicAddress) { try saved.rules(on: .internet) }
        #expect(throws: HostRoute.Refusal.publicAddress) { try privateRoute.rules(on: .internet) }
        // 100.64.0.0/10 reached from anything but this device's own Tailscale address is a private network.
        let own: Set<Data> = [Data([100, 64, 0, 40])]
        #expect(HostRoute.pathReach(remote: NWEndpoint.Host("100.64.0.10"), local: NWEndpoint.Host("100.64.0.40"), ownTailscaleAddresses: own) == .tailnet)
        #expect(HostRoute.pathReach(remote: NWEndpoint.Host("100.64.0.10"), local: NWEndpoint.Host("192.168.1.30"), ownTailscaleAddresses: own) == .privateNetwork)
        #expect(HostRoute.pathReach(remote: NWEndpoint.Host("203.0.113.7"), local: NWEndpoint.Host("192.168.1.30"), ownTailscaleAddresses: own) == .internet)
    }

    @Test func aPrivateAddressMustBeTheComputersOwnNetwork() {
        #expect(ConnectionAddress.privateAddressProblem("10.8.0.2", port: 47820) == nil)
        #expect(ConnectionAddress.privateAddressProblem("mac.home.arpa:47900", port: 47820) == nil)
        #expect(ConnectionAddress.privateAddressProblem("studio.tail1234.ts.net", port: 47820)?.contains("Tailscale") == true)
        #expect(ConnectionAddress.privateAddressProblem("100.64.0.10", port: 47820)?.contains("Tailscale") == true)
        #expect(ConnectionAddress.privateAddressProblem("203.0.113.7", port: 47820)?.contains("internet") == true)
    }
}
