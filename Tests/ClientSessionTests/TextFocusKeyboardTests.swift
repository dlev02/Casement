import CoreGraphics
import Foundation
import Testing
@testable import VantageClientLogic

/// The keyboard must never pop up on its own: only a focus change that answers the person's own
/// tap within a second, never with a hardware keyboard, and it closes only what it opened.
@Suite struct TextFocusKeyboardTests {
    let start = ContinuousClock.now

    @Test func opensOnlyForAFocusChangeRightAfterATap() {
        var rule = TextFocusKeyboard()
        // No tap yet: the computer's own focus changes (a dialog, a timer) do nothing.
        #expect(rule.focusChanged(isTextField: true, at: start, isEnabled: true, hasHardwareKeyboard: false, isKeyboardShown: false) == nil)
        rule.notePress(at: start)
        #expect(rule.focusChanged(isTextField: true, at: start + .milliseconds(300), isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: false) == .show)
        // Too long after the tap.
        var late = TextFocusKeyboard()
        late.notePress(at: start)
        #expect(late.focusChanged(isTextField: true, at: start + .milliseconds(1200), isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: false) == nil)
    }

    @Test func neverWithAHardwareKeyboardOrTurnedOff() {
        var rule = TextFocusKeyboard()
        rule.notePress(at: start)
        #expect(rule.focusChanged(isTextField: true, at: start + .milliseconds(100), isEnabled: true,
                                  hasHardwareKeyboard: true, isKeyboardShown: false) == nil)
        #expect(rule.focusChanged(isTextField: true, at: start + .milliseconds(100), isEnabled: false,
                                  hasHardwareKeyboard: false, isKeyboardShown: false) == nil)
    }

    @Test func closesOnlyTheKeyboardItOpened() {
        var rule = TextFocusKeyboard()
        rule.notePress(at: start)
        #expect(rule.focusChanged(isTextField: true, at: start + .milliseconds(200), isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: false) == .show)
        // Typing, then a tap outside any field.
        rule.notePress(at: start + .seconds(10))
        #expect(rule.focusChanged(isTextField: false, at: start + .milliseconds(10_300), isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: true) == .hide)

        // A keyboard the person opened themselves stays when focus leaves.
        var own = TextFocusKeyboard()
        own.notePress(at: start)
        #expect(own.focusChanged(isTextField: false, at: start + .milliseconds(200), isEnabled: true,
                                 hasHardwareKeyboard: false, isKeyboardShown: true) == nil)

        // Closed by the person after it opened it: a later focus loss leaves it alone.
        var closed = TextFocusKeyboard()
        closed.notePress(at: start)
        _ = closed.focusChanged(isTextField: true, at: start + .milliseconds(100), isEnabled: true, hasHardwareKeyboard: false, isKeyboardShown: false)
        closed.keyboardClosed()
        closed.notePress(at: start + .seconds(5))
        #expect(closed.focusChanged(isTextField: false, at: start + .milliseconds(5100), isEnabled: true,
                                    hasHardwareKeyboard: false, isKeyboardShown: true) == nil)
    }

    @Test func oneTapOpensTheKeyboardOnce() {
        var rule = TextFocusKeyboard()
        rule.notePress(at: start)
        #expect(rule.focusChanged(isTextField: true, at: start + .milliseconds(150), isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: false) == .show)
        // The person closes it; the app moves focus out of the field and back within the second.
        rule.keyboardClosed()
        #expect(rule.focusChanged(isTextField: true, at: start + .milliseconds(400), isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: false) == nil)
        // Their next tap on the field opens it again.
        rule.notePress(at: start + .seconds(3))
        #expect(rule.focusChanged(isTextField: true, at: start + .milliseconds(3150), isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: false) == .show)
    }

    @Test func clearingPressStopsASessionControlFromRaisingTheKeyboard() {
        var rule = TextFocusKeyboard()
        rule.notePress(at: start)
        // Switching apps from the Apps rail right after a tap on the picture must not raise the
        // keyboard when the newly activated app already has focus in a text field.
        rule.clearPress()
        #expect(rule.focusChanged(isTextField: true, at: start + .milliseconds(150), isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: false) == nil)
    }

    @Test func launcherShortcutOpensKeyboardAtOnceAndDismissesWhenFocusLeaves() {
        var rule = TextFocusKeyboard()
        // Spotlight / Raycast / Start opens the keyboard immediately without waiting for AX focus.
        #expect(rule.noteShortcut(at: start, expectsTextInput: true, isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: false) == .show)
        #expect(rule.opened)
        // A late AX text-focus report for the same launcher doesn't reopen if the user closed it.
        rule.keyboardClosed()
        #expect(rule.focusChanged(isTextField: true, at: start + .milliseconds(250), isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: false) == nil)
        // Re-triggered with a hardware keyboard or turned off: stays closed.
        #expect(rule.noteShortcut(at: start + .seconds(2), expectsTextInput: true, isEnabled: true,
                                  hasHardwareKeyboard: true, isKeyboardShown: false) == nil)
        #expect(rule.noteShortcut(at: start + .seconds(3), expectsTextInput: true, isEnabled: false,
                                  hasHardwareKeyboard: false, isKeyboardShown: false) == nil)
        // Opened by launcher while the previous app had a text field focused: a host textFocus(false)
        // answering that same launcher press (because Raycast doesn't report AX text focus) must
        // NOT immediately slam the keyboard shut.
        #expect(rule.noteShortcut(at: start + .seconds(5), expectsTextInput: true, isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: false) == .show)
        #expect(rule.focusChanged(isTextField: false, at: start + .milliseconds(5150), isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: true) == nil)
        // Once the person presses Escape/Return or taps outside, focus loss dismisses it cleanly.
        rule.notePress(at: start + .seconds(8))
        #expect(rule.focusChanged(isTextField: false, at: start + .milliseconds(8200), isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: true) == .hide)
    }

    @Test func nonLauncherShortcutOpensOnlyWhenHostReportsTextFocus() {
        var rule = TextFocusKeyboard()
        // A general shortcut (⌘L, ⌘F, ⌘K) doesn't force the keyboard open by itself...
        #expect(rule.noteShortcut(at: start, expectsTextInput: false, isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: false) == nil)
        // ...but opens the focus window so a resulting text-field focus brings the keyboard up.
        #expect(rule.focusChanged(isTextField: true, at: start + .milliseconds(200), isEnabled: true,
                                  hasHardwareKeyboard: false, isKeyboardShown: false) == .show)
    }

    @Test func hostShortcutExpectsTextInputOnlyForLaunchers() {
        #expect(HostShortcut.spotlight.expectsTextInput)
        #expect(HostShortcut.search.expectsTextInput)
        #expect(HostShortcut.start.expectsTextInput)
        #expect(!HostShortcut.missionControl.expectsTextInput)
        #expect(!HostShortcut.undo.expectsTextInput)
        #expect(!HostShortcut.taskManager.expectsTextInput)
    }

    @MainActor @Test func iconCacheKeepsTheMostRecentlyUsed() throws {
        let cache = AppIconCache(limit: 3)
        let image = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        for id in ["a", "b", "c"] { cache.insert(image, for: id) }
        _ = cache.image(for: "a") // used: kept over "b"
        cache.insert(image, for: "d")
        #expect(cache.count == 3)
        #expect(cache.contains("a") && cache.contains("c") && cache.contains("d"))
        #expect(!cache.contains("b"))
        #expect(!cache.insert(Data("not a png".utf8), for: "e"))
    }
}
