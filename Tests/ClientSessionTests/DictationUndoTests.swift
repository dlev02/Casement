import Foundation
import Testing
import VantageCore
@testable import VantageClientLogic

/// Undo must remove exactly what was sent and nothing else: one Backspace per character for text
/// the host typed, the computer's own Undo for text it pasted, and nothing at all after Return.
@Suite struct DictationUndoTests {
    @Test func typedTextIsTakenBackOneCharacterAtATime() {
        #expect(DictationUndo(text: "Hi there", pressedReturn: false, host: .macOS).method == .backspaces(8))
        // Sixteen UTF-16 units is still typed; an emoji is one character but two units.
        #expect(DictationUndo(text: "abcdefghijklmnop", pressedReturn: false, host: .windows).method == .backspaces(16))
        #expect(DictationUndo(text: "café 👍🏽 ok", pressedReturn: false, host: .macOS).method == .backspaces(9))
    }

    @Test func pastedTextIsUndoneWithTheComputersShortcut() {
        #expect(DictationUndo(text: "abcdefghijklmnopq", pressedReturn: false, host: .macOS).method == .undoShortcut(.command))
        #expect(DictationUndo(text: "Please move the design review", pressedReturn: false, host: .windows).method == .undoShortcut(.control))
        // Short in characters but over the limit in UTF-16 units: the host pastes it.
        #expect(DictationUndo(text: String(repeating: "👍", count: 9), pressedReturn: false, host: .macOS).method == .undoShortcut(.command))
    }

    @Test func nothingIsTakenBackAfterReturn() {
        #expect(DictationUndo(text: "ls", pressedReturn: true, host: .macOS).method == nil)
    }
}
