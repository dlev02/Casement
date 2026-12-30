import Foundation
import Testing
import VantageCore
@testable import VantageClientLogic

@Test func aReconnectDoesNotOverwriteANewerCopyAfterSwitchingComputers() throws {
    let suite = "clipboard-test-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let id = UUID(), other = ClipboardHistory(UUID(), defaults: defaults)
    let first = ClipboardHistory(id, defaults: defaults)
    let old = ClipboardPayload(text: "old"), sent = ClipboardPayload(text: "sent")
    #expect(first.shouldApply(old))
    first.noteSent(sent)
    #expect(other.shouldApply(sent))
    let reopened = ClipboardHistory(id, defaults: try #require(UserDefaults(suiteName: suite)))
    #expect(!reopened.shouldApply(old)) // The connection died before the send arrived.
    #expect(!reopened.shouldApply(sent))
    #expect(reopened.shouldApply(old)) // A new copy since the echo.
    reopened.clear()
    #expect(reopened.shouldApply(old))
}
