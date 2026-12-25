import Foundation
import Testing
@testable import VantageClientLogic

struct SoftwareKeyboardBufferTests {
    private static let backspace = SoftwareKeyboardBuffer.Action.key(SoftwareKeyboardBuffer.backspaceKeyCode)

    /// What UIKit calls on `RemoteKeyboardView` when a third-party keyboard (Simeji) that types its
    /// kana as plain text deletes them and inserts the candidate at once, recorded from a keyboard
    /// extension on iOS 27.2: each delete takes two characters and types the first back, and the
    /// last one takes the sentinel, or the character before the kana, with it. #57 got 「き 今日」
    /// from this. A character typed back must not travel: the Mac's caret may be in another field.
    @Test(arguments: ["", "は"]) func thirdPartyKeyboardConversionReplacesOnlyTheKana(before: String) {
        var buffer = SoftwareKeyboardBuffer()
        _ = buffer.endTurn(buffer.insertText(before))
        for kana in ["き", "ょ", "う", "は"] {
            #expect(buffer.endTurn(buffer.insertText(kana)) == [.text(kana)])
        }

        var turn: [SoftwareKeyboardBuffer.Action] = []
        let first = before.isEmpty ? SoftwareKeyboardBuffer.sentinel : before
        for (location, restored) in [(3, "う"), (2, "ょ"), (1, "き"), (0, first)] {
            buffer.setSelectedRange(NSRange(location: before.utf16.count + location, length: 2))
            turn += buffer.deleteBackward()
            turn += buffer.insertText(restored)
        }
        turn += buffer.insertText("今日は")

        #expect(buffer.endTurn(turn) == Array(repeating: Self.backspace, count: 4) + [.text("今日は")])
        #expect(buffer.text(in: NSRange(location: 0, length: buffer.utf16Length)) == " \(before)今日は")
    }

    /// A space typed after deleting everything is the person's own, not the sentinel coming back.
    @Test func spaceTypedAfterDeletingEverythingIsSent() {
        var buffer = SoftwareKeyboardBuffer()
        #expect(buffer.endTurn(buffer.insertText("ab")) == [.text("ab")])
        buffer.setSelectedRange(NSRange(location: 0, length: 3))
        #expect(buffer.endTurn(buffer.deleteBackward()) == [Self.backspace, Self.backspace])
        #expect(buffer.endTurn(buffer.insertText(" ")) == [.text(" ")])
    }

    /// A mark typed onto a sent character and deleted in the same turn takes that character with it.
    @Test func deletingAMarkTypedOntoASentCharacterDeletesBoth() {
        var buffer = SoftwareKeyboardBuffer()
        #expect(buffer.endTurn(buffer.insertText("👍")) == [.text("👍")])
        #expect(buffer.endTurn(buffer.insertText("🏽") + buffer.deleteBackward()) == [Self.backspace])
        #expect(buffer.utf16Length == SoftwareKeyboardBuffer.sentinelLength)
        #expect(buffer.endTurn(buffer.insertText("👍")) == [.text("👍")])
        #expect(buffer.endTurn(buffer.insertText("🏽")) == [.text("🏽")])
    }

    /// Backspaces past what the buffer knows, and other keys, travel as they came.
    @Test func endTurnKeepsPlainDeletesAndReturnInOrder() {
        var buffer = SoftwareKeyboardBuffer()
        #expect(buffer.endTurn(buffer.deleteBackward() + buffer.deleteBackward()) == [Self.backspace, Self.backspace])
        let enter = SoftwareKeyboardBuffer.Action.key(SoftwareKeyboardBuffer.returnKeyCode)
        #expect(buffer.endTurn([.text("a"), enter, Self.backspace, .text("b")]) == [.text("a"), enter, Self.backspace, .text("b")])
    }

    @Test func conversionAcrossCommittedAndMarkedKanaPreservesTheLastClause() {
        var buffer = SoftwareKeyboardBuffer()
        #expect(buffer.insertText("き") == [.text("き")])
        #expect(buffer.setMarkedText("ょうは", selectedRange: NSRange(location: 3, length: 0)).isEmpty)
        #expect(buffer.replace(NSRange(location: 1, length: 3), withText: "今日") == [
            .key(SoftwareKeyboardBuffer.backspaceKeyCode), .text("今日"),
        ])
        #expect(buffer.unmarkText() == [.text("は")])
        #expect(buffer.unmarkText().isEmpty)
    }

    @Test func japaneseCandidateInsertReplacesMarkedKanaWithoutSendingRawKana() {
        var buffer = SoftwareKeyboardBuffer()

        #expect(buffer.setMarkedText("き", selectedRange: NSRange(location: 1, length: 0)).isEmpty)
        #expect(buffer.setMarkedText("きよ", selectedRange: NSRange(location: 2, length: 0)).isEmpty)
        #expect(buffer.setMarkedText("きょ", selectedRange: NSRange(location: 2, length: 0)).isEmpty)
        #expect(buffer.setMarkedText("きょうは", selectedRange: NSRange(location: 4, length: 0)).isEmpty)
        #expect(buffer.markedRange == NSRange(location: 1, length: 4))
        #expect(buffer.text(in: NSRange(location: 1, length: 4)) == "きょうは")

        // Tapping a conversion candidate replaces the marked text and sends only the candidate.
        let committed = buffer.insertText("今日は")
        #expect(committed == [.text("今日は")])
        #expect(buffer.markedRange == nil)
        #expect(buffer.selectedRange == NSRange(location: 4, length: 0))
        #expect(buffer.text(in: NSRange(location: 1, length: 3)) == "今日は")
    }

    @Test func japaneseSpaceConversionAndUnmarkCommitsConvertedCandidate() {
        var buffer = SoftwareKeyboardBuffer()

        #expect(buffer.setMarkedText("きょうは", selectedRange: NSRange(location: 4, length: 0)).isEmpty)
        // Space cycles conversion candidate with a clause selection inside marked text.
        #expect(buffer.setMarkedText("今日は", selectedRange: NSRange(location: 0, length: 2)).isEmpty)
        #expect(buffer.markedRange == NSRange(location: 1, length: 3))
        #expect(buffer.selectedRange == NSRange(location: 1, length: 2))

        // Return confirms composition via unmarkText without sending a newline.
        #expect(buffer.unmarkText() == [.text("今日は")])
        #expect(buffer.markedRange == nil)
        #expect(buffer.selectedRange == NSRange(location: 4, length: 0))

        // Subsequent Return sends key 0x24 and resets the context tail.
        #expect(buffer.insertText("\n") == [.key(SoftwareKeyboardBuffer.returnKeyCode)])
        #expect(buffer.utf16Length == SoftwareKeyboardBuffer.sentinelLength)
    }

    @Test func partialConversionAndFullReplacementViaReplaceRange() {
        var buffer = SoftwareKeyboardBuffer()
        #expect(buffer.setMarkedText("きょうは", selectedRange: NSRange(location: 4, length: 0)).isEmpty)

        // Convert prefix "きょう" -> "今日", leaving "は" marked.
        let prefixActions = buffer.replace(NSRange(location: 1, length: 3), withText: "今日")
        #expect(prefixActions == [.text("今日")])
        #expect(buffer.markedRange == NSRange(location: 3, length: 1))
        #expect(buffer.text(in: NSRange(location: 3, length: 1)) == "は")

        // Replace remaining marked text with final candidate.
        let restActions = buffer.replace(NSRange(location: 3, length: 1), withText: "は")
        #expect(restActions == [.text("は")])
        #expect(buffer.markedRange == nil)
    }

    @Test func backspaceDeletesLocallyInsideMarkedTextAndForwardsWhenUnmarked() {
        var buffer = SoftwareKeyboardBuffer()
        // Empty buffer still forwards Backspace without deleting the sentinel.
        #expect(buffer.deleteBackward() == [.key(SoftwareKeyboardBuffer.backspaceKeyCode)])
        #expect(buffer.utf16Length == SoftwareKeyboardBuffer.sentinelLength)
        #expect(buffer.hasText)

        #expect(buffer.setMarkedText("きょ", selectedRange: NSRange(location: 2, length: 0)).isEmpty)
        #expect(buffer.deleteBackward().isEmpty)
        #expect(buffer.markedRange == NSRange(location: 1, length: 1))
        #expect(buffer.deleteBackward().isEmpty)
        #expect(buffer.markedRange == nil)

        // Now unmarked at sentinel: Backspace reaches the remote computer again.
        #expect(buffer.deleteBackward() == [.key(SoftwareKeyboardBuffer.backspaceKeyCode)])
    }

    @Test func thirdPartyContextReplacementAndEmojiBackspace() {
        var buffer = SoftwareKeyboardBuffer()
        #expect(buffer.insertText("きよ") == [.text("きよ")])
        #expect(buffer.text(in: NSRange(location: 0, length: buffer.utf16Length)) == " きよ")

        // Replace committed suffix "きよ" -> "きょ" diffs to 1 Backspace + "ょ".
        #expect(buffer.replace(NSRange(location: 1, length: 2), withText: "きょ") == [
            .key(SoftwareKeyboardBuffer.backspaceKeyCode),
            .text("ょ"),
        ])

        // Surrogate-pair emoji is deleted as one composed character.
        #expect(buffer.insertText("😀") == [.text("😀")])
        #expect(buffer.deleteBackward() == [.key(SoftwareKeyboardBuffer.backspaceKeyCode)])
        #expect(buffer.text(in: NSRange(location: 1, length: 2)) == "きょ")
    }

    @Test func autocorrectReplacementBeforeTrailingSpaceReconcilesFullSuffix() {
        var buffer = SoftwareKeyboardBuffer()
        #expect(buffer.insertText("teh ") == [.text("teh ")])

        // Replace "teh" (before trailing space) with "the": shares "t", deletes "eh ", types "he ".
        let actions = buffer.replace(NSRange(location: 1, length: 3), withText: "the")
        #expect(actions == [
            .key(SoftwareKeyboardBuffer.backspaceKeyCode),
            .key(SoftwareKeyboardBuffer.backspaceKeyCode),
            .key(SoftwareKeyboardBuffer.backspaceKeyCode),
            .text("he "),
        ])
        #expect(buffer.text(in: NSRange(location: 1, length: 4)) == "the ")
    }

    @Test func clearingMarkedTextAndLongCommittedTailTrimming() {
        var buffer = SoftwareKeyboardBuffer()
        #expect(buffer.setMarkedText("き", selectedRange: NSRange(location: 1, length: 0)).isEmpty)
        #expect(buffer.setMarkedText("", selectedRange: NSRange(location: 0, length: 0)).isEmpty)
        #expect(buffer.markedRange == nil)

        for _ in 0 ..< 40 {
            #expect(buffer.insertText("😀") == [.text("😀")])
        }
        #expect(buffer.utf16Length <= SoftwareKeyboardBuffer.sentinelLength + SoftwareKeyboardBuffer.maxCommittedUTF16)
        #expect(buffer.text(in: NSRange(location: 0, length: 1)) == SoftwareKeyboardBuffer.sentinel)
        #expect(buffer.selectedRange == NSRange(location: buffer.utf16Length, length: 0))
    }
}
