import AppKit
import SwiftUI
import Testing
@testable import VantageHostWindowSizing

/// The setup window crashed when the pairing code made its content end on half a point: SwiftUI and
/// AppKit kept resizing each other. A window sized to its content must only ever ask for whole points.
@MainActor @Suite struct ContentSizedWindowTests {
    @Test(arguments: [330, 330.5, 1107.25]) func contentSizeIsRoundedUpToWholePoints(height: Double) throws {
        let window = NSWindow.sized(to: Color.clear.frame(width: 500, height: height), styleMask: [.titled, .fullSizeContentView])
        window.layoutIfNeeded()
        let size = try #require(window.contentViewController?.preferredContentSize)
        #expect(size == CGSize(width: 500, height: height.rounded(.up)))
    }
}
