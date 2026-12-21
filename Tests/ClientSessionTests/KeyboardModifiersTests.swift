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
