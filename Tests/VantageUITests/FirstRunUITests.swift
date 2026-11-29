import XCTest

/// The first thing a new person does after scanning Casement Host's QR code: the link opens on the
/// welcome of a new install, Pair connects, and the app still answers touches afterwards. Until
/// 2026-11-29 the session cover was asked for while the welcome was closing, so nothing connected
/// and an invisible transition view kept every touch until the app was force-quit.
///
/// Needs a clean install (`xcrun simctl uninstall <sim> me.drewlevinson.casement`, which the test
/// run reinstalls) and a synthetic host started with a fixed code and its link printed, whose link
/// goes in `TEST_RUNNER_VANTAGE_PAIRING_LINK`:
/// `"Casement Host" --synthetic-capture --port <port> --pairing-code 246810 --print-pairing-link`.
nonisolated final class FirstRunUITests: XCTestCase {
    override func setUpWithError() throws { continueAfterFailure = false }

    @MainActor func testPairingLinkOnTheWelcomeConnects() throws {
        guard let text = ProcessInfo.processInfo.environment["VANTAGE_PAIRING_LINK"], let link = URL(string: text) else {
            throw XCTSkip("Set TEST_RUNNER_VANTAGE_PAIRING_LINK to a synthetic host's pairing link.")
        }
        let app = XCUIApplication()
        app.launchArguments = ["-VantageFirstLaunch", "1", "-vantage.requireBiometrics", "NO", "-vantage.externalDisplay", "NO"]
        app.launch()
        XCTAssertTrue(app.buttons["Continue"].waitForExistence(timeout: 15), app.debugDescription)

        app.open(link)
        let pair = app.navigationBars.buttons["Pair"]
        XCTAssertTrue(pair.waitForExistence(timeout: 10), app.debugDescription)
        pair.tap()

        let sessionPanel = app.buttons["session.toolbar.sessionPanel"]
        XCTAssertTrue(sessionPanel.waitForExistence(timeout: 20), "Pair didn't open the session: \(app.debugDescription)")

        // Still answering touches: leave the session, then open Settings from the list.
        sessionPanel.tap()
        let disconnect = app.buttons["Disconnect"].firstMatch
        XCTAssertTrue(disconnect.waitForExistence(timeout: 5), app.debugDescription)
        disconnect.tap()
        XCTAssertTrue(app.navigationBars["Casement"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.buttons["Continue"].exists, "The welcome came back after the link paired")
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5), app.debugDescription)
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), "The list stopped taking touches: \(app.debugDescription)")
    }
}
