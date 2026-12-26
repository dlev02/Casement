import XCTest

/// Not a test of the app: turns a simulator for `scripts/sim-rotate.sh`, which runs only this from a
/// copy of the `.xctestrun` whose target app is the runner itself, so a running Casement is never
/// reinstalled or relaunched. The simulator tools can't rotate a plain iPhone or iPad simulator;
/// XCUIDevice can. Skipped in an ordinary UI test run.
nonisolated final class SimulatorRotation: XCTestCase {
    @MainActor func testRotate() throws {
        let wanted = ProcessInfo.processInfo.environment["VANTAGE_ROTATE"] ?? ""
        try XCTSkipIf(wanted.isEmpty, "Only for scripts/sim-rotate.sh")
        let orientation: UIDeviceOrientation = switch wanted {
        case "portrait": .portrait
        case "left": .landscapeLeft
        case "right": .landscapeRight
        case "upsideDown": .portraitUpsideDown
        default: .unknown
        }
        XCTAssertNotEqual(orientation, .unknown, "VANTAGE_ROTATE is portrait, left, right or upsideDown")
        XCUIDevice.shared.orientation = orientation
        Thread.sleep(forTimeInterval: 0.15)
    }
}
