import Foundation
import Testing
import VantageCore
@testable import VantageClientLogic

/// A copy that comes round again must not replace a newer one, here or on the computer.
struct LastSharedCopyTests {
    private let fromTheMac = ClipboardPayload(text: "from the Mac")
    private let fromHere = ClipboardPayload(text: "from here", rtf: Data([1, 2]))

    private func withDefaults(_ body: (UserDefaults) -> Void) throws {
        let suite = "LastSharedCopyTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        body(defaults)
    }

    /// Copied here and sent, then something else is copied here. The computer's clipboard still
    /// holds the first, and it arrives as the next session starts, also after a relaunch.
    @Test func aCopySentFromHereIsntNewWhenItComesBack() throws {
        try withDefaults { defaults in
            var shared = LastSharedCopy(defaults: defaults)
            let first = shared.takeFromComputer(fromTheMac)
            #expect(first)
            shared.noteSent(fromHere)

            var relaunched = LastSharedCopy(defaults: defaults)
            let back = relaunched.takeFromComputer(fromHere)
            #expect(!back, "it would replace what was copied here since")
            // The Mac has said it held another copy before each of these, so both were made there again.
            let copiedAgain = relaunched.takeFromComputer(fromTheMac), andTheOther = relaunched.takeFromComputer(fromHere)
            #expect(copiedAgain && andTheOther)
        }
    }

    /// Sent as the connection died: the Mac never got it, and says the copy it had before.
    @Test func aCopyThatNeverArrivedIsntReplacedByTheOneBeforeIt() throws {
        try withDefaults { defaults in
            var shared = LastSharedCopy(defaults: defaults)
            _ = shared.takeFromComputer(fromTheMac)
            shared.noteSent(fromHere)

            let before = shared.takeFromComputer(fromTheMac)
            #expect(!before, "the copy made here would be gone on both sides")
            #expect(shared.isComputers("from the Mac"))
            let back = shared.takeFromComputer(fromHere)
            #expect(!back, "it did arrive, after the Mac had said what it held")
        }
    }

    /// Universal Clipboard brings a Mac's copy here as well, perhaps with other formats. Sent back,
    /// it would replace the original and lose what only the Mac's copy has.
    @Test func theComputersTextIsKnownUntilSomethingIsSentThere() throws {
        try withDefaults { defaults in
            var shared = LastSharedCopy(defaults: defaults)
            #expect(!shared.isComputers("from the Mac") && !shared.isComputers(nil))
            _ = shared.takeFromComputer(ClipboardPayload(text: "from the Mac", rtf: Data([1, 2])))
            #expect(shared.isComputers("from the Mac"))
            #expect(!shared.isComputers("copied here") && !shared.isComputers(nil))

            shared.noteSent(ClipboardPayload(text: "copied here"))
            #expect(!shared.isComputers("from the Mac"), "copied here again, it has to go")
        }
    }
}
