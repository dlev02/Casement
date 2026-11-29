import Foundation
import Testing
import VantageCore
@testable import VantageClientLogic

/// Which saved computer a pairing link is for: a key decides first, and a saved computer is only
/// ever paired by address when it has no identity yet, so a link can never take over a computer
/// that already proved another key (that needs Replace Identity).
@MainActor @Suite struct PairingLinkMatchTests {
    let key = Data(repeating: 7, count: 32)
    let otherKey = Data(repeating: 9, count: 32)

    private func link(port: UInt16 = 47820) -> PairingLink {
        PairingLink(hostPublicKey: key, id: Data(repeating: 1, count: 8), secret: Data(repeating: 2, count: 32),
                    name: "Studio", platform: .macOS, port: port, tailnetName: "studio.tail1234.ts.net",
                    privateAddresses: ["192.168.1.20"])
    }

    @Test func aComputerAddedByHandAtTheLinksAddressIsPairedNotAddedAgain() {
        let byHand = SavedDevice(name: "Desk Mac", host: "192.168.1.20", port: 47820)
        #expect(PairingLinkMatch.match(link(), in: [byHand]) == .unpaired(byHand))
        let atTailscale = SavedDevice(name: "Desk Mac", host: "studio.tail1234.ts.net", port: 47820)
        #expect(PairingLinkMatch.match(link(), in: [atTailscale]) == .unpaired(atTailscale))
        // Another port is another computer (or another Casement Host): a new card.
        let otherPort = SavedDevice(name: "Desk Mac", host: "192.168.1.20", port: 47821)
        #expect(PairingLinkMatch.match(link(), in: [otherPort]) == .new)
    }

    @Test func aKeyDecidesBeforeAnyAddress() {
        let byHand = SavedDevice(name: "Desk Mac", host: "192.168.1.20", port: 47820)
        let paired = SavedDevice(name: "Studio", host: "studio.tail1234.ts.net", port: 47820, hostPublicKey: key)
        #expect(PairingLinkMatch.match(link(), in: [byHand, paired]) == .known(paired))
        let changed = SavedDevice(name: "Studio", host: "studio.tail1234.ts.net", port: 47820, hostPublicKey: otherKey)
        #expect(PairingLinkMatch.match(link(), in: [byHand, changed]) == .identityChanged(changed))
    }
}
