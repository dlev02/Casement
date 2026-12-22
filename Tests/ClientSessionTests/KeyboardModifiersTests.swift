import CoreGraphics
import Testing
import VantageCore
@testable import VantageClientLogic

/// Which modifiers ride on a scroll or click: a stale one turns a two-finger scroll into ⌘-scroll,
/// which zooms the page in a browser.
@MainActor @Suite struct KeyboardModifiersTests {
    /// iPadOS keeps ⌘Tab for itself: the view saw ⌘ go down and never saw it come up. The next
    /// scroll, whose own event says nothing is held, must reach the Mac with no modifier.
    @Test func aModifierWhoseReleaseNeverArrivesIsNotOnTheNextScroll() {
        let input = InputController()
        var scrolls: [ScrollEvent] = []
        input.send = { if case .scrollEvent(let event) = $0 { scrolls.append(event) } }
        var keyboard = KeyboardModifiers()
        input.key(hidUsage: 0xE3, isDown: true, modifiers: keyboard.key(.command)) // left ⌘ down; no up follows

        input.touchScroll(translation: CGSize(width: 0, height: -12), phase: .began, modifiers: keyboard.pointer([]))
        input.touchScroll(translation: CGSize(width: 0, height: -12), phase: .changed, modifiers: keyboard.pointer([]))

        #expect(scrolls.map(\.modifiers) == [[], []])
        #expect(keyboard.withoutEvent == [])
    }

    /// Reconciling stale modifier usages emits key-up for a stuck physical modifier before the
    /// next scroll, leaving no modifier on the scroll itself.
    @Test func staleModifierReconciliationReleasesHeldModifierBeforeScroll() {
        let input = InputController()
        var messages: [Message] = []
        input.send = { messages.append($0) }
        var keyboard = KeyboardModifiers()
        var heldKeyUsages: Set<UInt16> = [0xE3] // left ⌘ down; no up follows
        input.key(hidUsage: 0xE3, isDown: true, modifiers: keyboard.key(.command))
        messages.removeAll()

        let reported: KeyModifiers = []
        for usage in KeyboardModifiers.staleModifierUsages(in: heldKeyUsages, reportedFlags: reported) {
            heldKeyUsages.remove(usage)
            input.key(hidUsage: usage, isDown: false, modifiers: input.keyRemap.modifiers(reported))
        }
        input.scroll(deltaX: 0, deltaY: -1, phase: .none, continuous: false,
                     modifiers: input.keyRemap.modifiers(keyboard.pointer(reported)))

        #expect(heldKeyUsages.isEmpty)
        #expect(messages.count == 2)
        guard case .keyEvent(let keyUp) = messages[0],
              case .scrollEvent(let scroll) = messages[1] else {
            Issue.record("Expected keyUp followed by scrollEvent, got \(messages)")
            return
        }
        #expect(keyUp == KeyEvent(keyCode: 0x37, isDown: false, modifiers: []))
        #expect(scroll.modifiers == [])
        #expect(keyboard.withoutEvent == [])
    }

    /// Stale reconciliation leaves still-reported modifiers alone and sorts multiple stale keys.
    @Test func staleModifierUsagesReturnsOnlyMissingModifiers() {
        let held: Set<UInt16> = [0x04, 0xE7, 0xE2, 0xE0, 0xE1] // A, R-Cmd, L-Opt, L-Ctrl, L-Shift
        #expect(KeyboardModifiers.staleModifierUsages(in: held, reportedFlags: [.shift]) == [0xE0, 0xE2, 0xE7])
        #expect(KeyboardModifiers.staleModifierUsages(in: held, reportedFlags: [.control, .shift, .option, .command]) == [])
        #expect(KeyboardModifiers.isModifierUsage(0xE0))
        #expect(KeyboardModifiers.isModifierUsage(0xE7))
        #expect(!KeyboardModifiers.isModifierUsage(0x04))
    }

    /// A modifier really held during the scroll still goes with it (⌘-scroll to zoom on purpose).
    @Test func aModifierHeldDuringTheScrollGoesWithIt() {
        var keyboard = KeyboardModifiers()
        #expect(keyboard.pointer(.control) == .control)
        #expect(keyboard.withoutEvent == .control)
        #expect(keyboard.key([]) == [])
        #expect(keyboard.withoutEvent == [])
    }

    @Test func uiKitFlagsMapToTheWire() {
        #expect(KeyboardModifiers.modifiers(uiKitFlags: 1 << 20) == .command)
        #expect(KeyboardModifiers.modifiers(uiKitFlags: (1 << 19) | (1 << 18)) == [.option, .control])
        #expect(KeyboardModifiers.modifiers(uiKitFlags: (1 << 17) | (1 << 16)) == [.shift, .capsLock])
        #expect(KeyboardModifiers.modifiers(uiKitFlags: 0) == [])
    }
}
