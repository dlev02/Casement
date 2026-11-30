import Testing
@testable import VantageClientLogic
import VantageCore

/// Check Connection's summary sentences when Tailscale is off or displaced by another VPN.
@MainActor
struct ConnectionCheckTests {
    @Test func summaryNamesAnotherVPNWhenTailscaleIsOffAndOtherVPNIsActive() {
        let failed: [ConnectionCheck.Step.Kind: ConnectionCheck.Outcome] = [
            .tailscale: .failed("No answer"),
            .screenSharing: .failed("No answer"),
        ]

        let withOtherVPN = ConnectionCheck.summary(failed, platform: .macOS, tailscaleActive: false, otherVPNActive: true)
        #expect(withOtherVPN == "Tailscale isn't connected on \(LocalDevice.this) (another VPN is active). Disconnect the other VPN or open Tailscale and try again.")

        let withoutOtherVPN = ConnectionCheck.summary(failed, platform: .macOS, tailscaleActive: false, otherVPNActive: false)
        #expect(withoutOtherVPN == "Tailscale isn't connected on \(LocalDevice.this). Open Tailscale and try again.")
    }

    @Test func summaryWithFailedPrivateAddressRespectsOtherVPNActive() {
        let failedBoth: [ConnectionCheck.Step.Kind: ConnectionCheck.Outcome] = [
            .privateAddress: .failed("No answer"),
            .tailscale: .failed("No answer"),
            .screenSharing: .failed("No answer"),
        ]

        let withOtherVPN = ConnectionCheck.summary(failedBoth, platform: .macOS, tailscaleActive: false, otherVPNActive: true)
        #expect(withOtherVPN.contains("(another VPN is active)"))
        #expect(withOtherVPN.contains("Check your VPN or open Tailscale"))

        let withoutOtherVPN = ConnectionCheck.summary(failedBoth, platform: .macOS, tailscaleActive: false, otherVPNActive: false)
        #expect(!withoutOtherVPN.contains("another VPN"))
        #expect(withoutOtherVPN.contains("Turn on your VPN or Tailscale"))
    }

    @Test func summaryBlamesComputerOnlyWhenTailscaleIsConnected() {
        let failed: [ConnectionCheck.Step.Kind: ConnectionCheck.Outcome] = [
            .tailscale: .failed("No answer"),
            .screenSharing: .failed("No answer"),
        ]

        let macSummary = ConnectionCheck.summary(failed, platform: .macOS, tailscaleActive: true, otherVPNActive: false)
        #expect(macSummary == "Casement Host isn't answering; the Mac may be asleep or at its login window.")

        let reachable = ConnectionCheck.summary([.tailscale: .passed(.milliseconds(8))], platform: .macOS, tailscaleActive: false, otherVPNActive: true)
        #expect(reachable == "Reachable over Tailscale.")
    }
}
