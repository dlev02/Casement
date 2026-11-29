import Foundation
import Network
import VantageCore

/// Edit Computer's test of a new private address before it's saved: the signed availability check
/// on that route alone, against the key this device paired with, with a plain reason when it
/// doesn't check out (the VPN may just be off, so the person can still save it).
@MainActor
enum PrivateAddressTest {
    enum Result: Equatable {
        case reached(Duration)
        /// No key on record yet: there's nothing to check the address against until this device pairs.
        case pairFirst
        case failed(String)
    }

    static let timeout: Duration = .seconds(5)

    static func run(_ text: String, for device: SavedDevice, identity: DeviceIdentity) async -> Result {
        guard device.hostPublicKey != nil else { return .pairFirst }
        guard let address = try? ConnectionAddress(host: text, port: String(device.port)), let route = HostRoute.privateRoute(address) else {
            return .failed("Enter an IP address or name, optionally followed by :port.")
        }
        let result = await HostAvailabilityProbe.probe(route, device: device, identity: identity, timeout: timeout)
        let shown = address.port == device.port ? address.host : text
        if let failure = result.failure { return .failed(message(failure, address: shown, device: device)) }
        switch result.availability {
        case .ready, .online, .needsPermission, .pairingRequired:
            // It's the computer: permissions and pairing are said elsewhere.
            return .reached(result.connectTime ?? .zero)
        default:
            return .failed(message(result.failure, address: shown, device: device))
        }
    }

    static func message(_ failure: HostAvailabilityProbe.Failure?, address: String, device: SavedDevice) -> String {
        switch failure {
        case .refused?:
            "Nothing at \(address) is taking connections. Check that Casement Host is open on \(device.hostNoun.the)."
        case .closedEarly?:
            "Turn on Local and VPN Connections in Casement Host on \(device.hostNoun.the)."
        case .notThisComputer?:
            "Something answered at \(address), but it isn't \(device.name)."
        case .publicAddress?:
            "That address is on the internet. Casement Host only accepts your own VPN or home network."
        case .unencrypted?:
            "Update Casement Host on \(device.hostNoun.the)."
        case .refusedWithMessage(let text)?:
            text
        case .noAnswer?, nil:
            "No answer at \(address). Is your VPN on?"
        }
    }
}
