import Foundation

/// Backs `RemoteKeyboardView`'s `UITextInput` conformance with a sentinel-prefixed UTF-16 buffer.
/// Marked text stays local while the iOS IME composes and converts candidates, and only committed
/// text reaches the remote computer; a short committed tail stays behind the sentinel so keyboards
/// that inspect `documentContextBeforeInput` or replace recent text can still edit it.
nonisolated struct SoftwareKeyboardBuffer {
    enum Action: Equatable, Sendable {
        case text(String)
        case key(UInt16)
    }

    static let sentinel = " "
    static let sentinelLength = 1
    static let maxCommittedUTF16 = 64
    static let returnKeyCode: UInt16 = 0x24
    static let backspaceKeyCode: UInt16 = 0x33

    private(set) var text: String = Self.sentinel
    private(set) var selectedRange = NSRange(location: Self.sentinelLength, length: 0)
    private(set) var markedRange: NSRange?
    /// The selection asked for reached back over the sentinel (`setSelectedRange` keeps it out).
    private var selectionCoversSentinel = false
    /// Text was deleted together with the sentinel, which UIKit is about to type back.
    private var sentinelOwed = false
    /// The committed text when this turn began: what the computer has before its caret.
    private var sentText = ""

    var utf16Length: Int { text.utf16.count }
    var hasText: Bool { true }

    func text(in range: NSRange) -> String? {
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
              range.location + range.length <= utf16Length else { return nil }
        return (text as NSString).substring(with: range)
    }

    mutating func setSelectedRange(_ range: NSRange) {
        let clamped = clampRange(range)
        selectionCoversSentinel = clamped.location < Self.sentinelLength && clamped.upperBound > Self.sentinelLength
        let loc = max(Self.sentinelLength, clamped.location)
        let end = max(loc, clamped.upperBound)
        selectedRange = NSRange(location: loc, length: end - loc)
    }

    mutating func setMarkedText(_ markedText: String?, selectedRange relativeSelection: NSRange) -> [Action] {
        let replacement = markedText ?? ""
        let target = markedRange ?? editableRange(selectedRange)
        var actions: [Action] = []
        if markedRange == nil, target.length > 0, target.upperBound == utf16Length {
            let removed = (text as NSString).substring(with: target)
            actions = Array(repeating: .key(Self.backspaceKeyCode), count: removed.count)
        }
        text = (text as NSString).replacingCharacters(in: target, with: replacement)
        let newLength = replacement.utf16.count
        if newLength == 0 {
            markedRange = nil
            selectedRange = NSRange(location: target.location, length: 0)
            trimCommittedTail()
        } else {
            markedRange = NSRange(location: target.location, length: newLength)
            if relativeSelection.location == NSNotFound {
                selectedRange = NSRange(location: target.location + newLength, length: 0)
            } else {
                let loc = min(max(0, relativeSelection.location), newLength)
                let len = min(max(0, relativeSelection.length), newLength - loc)
                selectedRange = NSRange(location: target.location + loc, length: len)
            }
        }
        return actions
    }

    mutating func unmarkText() -> [Action] {
        guard let marked = markedRange else { return [] }
        let committed = (text as NSString).substring(with: marked)
        markedRange = nil
        selectedRange = NSRange(location: marked.upperBound, length: 0)
        let actions = emitCommitted(committed)
        if committed.contains("\n") || committed.contains("\r") { clear() }
        else { trimCommittedTail() }
        return actions
    }

    mutating func insertText(_ inserted: String) -> [Action] {
        if sentinelOwed {
            sentinelOwed = false
            if inserted == Self.sentinel { return [] }
        }
        if let marked = markedRange {
            markedRange = nil
            text = (text as NSString).replacingCharacters(in: marked, with: inserted)
            selectedRange = NSRange(location: marked.location + inserted.utf16.count, length: 0)
            let actions = emitCommitted(inserted)
            if inserted.contains("\n") || inserted.contains("\r") { clear() }
            else { trimCommittedTail() }
            return actions
        }

        let target = editableRange(selectedRange)
        var actions: [Action] = []
        if target.length > 0, target.upperBound == utf16Length {
            let removed = (text as NSString).substring(with: target)
            actions.append(contentsOf: repeatElement(.key(Self.backspaceKeyCode), count: removed.count))
        }
        if inserted == "\n" || inserted == "\r" {
            actions.append(.key(Self.returnKeyCode))
            clear()
            return actions
        }
        text = (text as NSString).replacingCharacters(in: target, with: inserted)
        selectedRange = NSRange(location: target.location + inserted.utf16.count, length: 0)
        actions.append(contentsOf: emitCommitted(inserted))
        if inserted.contains("\n") || inserted.contains("\r") { clear() }
        else { trimCommittedTail() }
        return actions
    }

    mutating func deleteBackward() -> [Action] {
        sentinelOwed = selectionCoversSentinel
        selectionCoversSentinel = false
        if let marked = markedRange {
            if selectedRange.length > 0, selectedRange.location >= marked.location,
               selectedRange.upperBound <= marked.upperBound {
                text = (text as NSString).replacingCharacters(in: selectedRange, with: "")
                let remaining = marked.length - selectedRange.length
                markedRange = remaining > 0 ? NSRange(location: marked.location, length: remaining) : nil
                selectedRange = NSRange(location: selectedRange.location, length: 0)
                return []
            }
            if selectedRange.location > marked.location, selectedRange.location <= marked.upperBound {
                let raw = (text as NSString).rangeOfComposedCharacterSequence(at: selectedRange.location - 1)
                let start = max(marked.location, raw.location)
                let deleteRange = NSRange(location: start, length: raw.upperBound - start)
                text = (text as NSString).replacingCharacters(in: deleteRange, with: "")
                let remaining = marked.length - deleteRange.length
                markedRange = remaining > 0 ? NSRange(location: marked.location, length: remaining) : nil
                selectedRange = NSRange(location: deleteRange.location, length: 0)
                return []
            }
            if selectedRange.location > Self.sentinelLength {
                let raw = (text as NSString).rangeOfComposedCharacterSequence(at: selectedRange.location - 1)
                let start = max(Self.sentinelLength, raw.location)
                let deleteRange = NSRange(location: start, length: raw.upperBound - start)
                text = (text as NSString).replacingCharacters(in: deleteRange, with: "")
                markedRange = NSRange(location: marked.location - deleteRange.length, length: marked.length)
                selectedRange = NSRange(location: deleteRange.location, length: 0)
            }
            return [.key(Self.backspaceKeyCode)]
        }

        let target = editableRange(selectedRange)
        if target.length > 0 {
            let removed = (text as NSString).substring(with: target)
            let atEnd = target.upperBound == utf16Length
            text = (text as NSString).replacingCharacters(in: target, with: "")
            selectedRange = NSRange(location: target.location, length: 0)
            return Array(repeating: .key(Self.backspaceKeyCode), count: atEnd ? max(1, removed.count) : 1)
        }
        if selectedRange.location > Self.sentinelLength {
            let raw = (text as NSString).rangeOfComposedCharacterSequence(at: selectedRange.location - 1)
            let start = max(Self.sentinelLength, raw.location)
            let deleteRange = NSRange(location: start, length: raw.upperBound - start)
            text = (text as NSString).replacingCharacters(in: deleteRange, with: "")
            selectedRange = NSRange(location: deleteRange.location, length: 0)
        }
        return [.key(Self.backspaceKeyCode)]
    }

    mutating func replace(_ range: NSRange, withText replacement: String) -> [Action] {
        let target = editableRange(clampRange(range))
        let newLen = replacement.utf16.count
        let delta = newLen - target.length

        if let marked = markedRange {
            // Replacing the entire marked text (or a span containing it) commits the replacement.
            if target.location <= marked.location, target.upperBound >= marked.upperBound {
                var actions: [Action] = []
                if target.location < marked.location, target.upperBound == utf16Length {
                    let committedPrefix = (text as NSString).substring(with: NSRange(location: target.location, length: marked.location - target.location))
                    actions.append(contentsOf: repeatElement(.key(Self.backspaceKeyCode), count: committedPrefix.count))
                }
                text = (text as NSString).replacingCharacters(in: target, with: replacement)
                markedRange = nil
                selectedRange = NSRange(location: target.location + newLen, length: 0)
                actions.append(contentsOf: emitCommitted(replacement))
                if replacement.contains("\n") || replacement.contains("\r") { clear() }
                else { trimCommittedTail() }
                return actions
            }
            // A leading clause can start in already-sent text. Correct only that committed
            // prefix on the remote computer and keep the unconverted suffix marked locally.
            if target.location <= marked.location, target.upperBound > marked.location,
               target.upperBound < marked.upperBound {
                let prefix = NSRange(location: target.location, length: marked.location - target.location)
                let committed = (text as NSString).substring(with: prefix)
                let remainingLen = marked.upperBound - target.upperBound
                text = (text as NSString).replacingCharacters(in: target, with: replacement)
                markedRange = NSRange(location: target.location + newLen, length: remainingLen)
                selectedRange = NSRange(location: target.location + newLen, length: 0)
                return diffActions(replacing: committed, with: replacement)
            }
            // Editing strictly inside marked text stays local until committed.
            if target.location > marked.location, target.upperBound <= marked.upperBound {
                text = (text as NSString).replacingCharacters(in: target, with: replacement)
                let updatedLen = marked.length + delta
                markedRange = updatedLen > 0 ? NSRange(location: marked.location, length: updatedLen) : nil
                selectedRange = NSRange(location: target.location + newLen, length: 0)
                return []
            }
            // Replacing committed text immediately before marked text (where the remote caret sits).
            if target.upperBound <= marked.location {
                let removed = (text as NSString).substring(with: target)
                let atRemoteCaret = target.upperBound == marked.location
                text = (text as NSString).replacingCharacters(in: target, with: replacement)
                markedRange = NSRange(location: marked.location + delta, length: marked.length)
                selectedRange = NSRange(location: target.location + newLen, length: 0)
                return atRemoteCaret ? diffActions(replacing: removed, with: replacement) : emitCommitted(replacement)
            }
            // Any other straddling overlap clears marked state and forwards the replacement.
            text = (text as NSString).replacingCharacters(in: target, with: replacement)
            markedRange = nil
            selectedRange = NSRange(location: target.location + newLen, length: 0)
            let actions = emitCommitted(replacement)
            if replacement.contains("\n") || replacement.contains("\r") { clear() }
            else { trimCommittedTail() }
            return actions
        }

        let removed = (text as NSString).substring(with: target)
        let trailing = target.upperBound < utf16Length
            ? (text as NSString).substring(from: target.upperBound)
            : ""
        text = (text as NSString).replacingCharacters(in: target, with: replacement)
        selectedRange = NSRange(location: target.location + newLen, length: 0)
        let actions = diffActions(replacing: removed + trailing, with: replacement + trailing)
        if replacement.contains("\n") || replacement.contains("\r") { clear() }
        else { trimCommittedTail() }
        return actions
    }

    /// Ends one main-thread turn of edits and returns what they come to. When a third-party keyboard
    /// deletes its kana and inserts the candidate in one go, UIKit plays each delete on a custom text
    /// view as "delete two characters, type the first one back". Only the characters really gone and
    /// the new text travel: a character typed back is never touched on the computer, where the caret
    /// may have moved to another field since. UIKit types the sentinel back in the turn it deleted
    /// it, so a space in a later turn is the person's own.
    mutating func endTurn(_ actions: [Action]) -> [Action] {
        var result: [Action] = []
        // The computer's text before its caret, played forward. Backspace takes a whole character
        // there, so one deleted with a mark just typed onto it (👍 then 🏽) counts as sent text gone.
        var before = sentText
        var after = sentText
        var beyondKnown = 0
        func flush() {
            var gone = Substring(before)
            var new = Substring(after)
            if beyondKnown == 0 {
                if after.unicodeScalars.starts(with: before.unicodeScalars) {
                    gone = ""
                    new = Substring(after.unicodeScalars.dropFirst(before.unicodeScalars.count))
                } else {
                    let kept = zip(before, after).prefix { $0 == $1 }.count
                    gone = gone.dropFirst(kept)
                    new = new.dropFirst(kept)
                }
            }
            result += repeatElement(.key(Self.backspaceKeyCode), count: gone.count + beyondKnown)
            if !new.isEmpty { result.append(.text(String(new))) }
            (before, after, beyondKnown) = ("", "", 0)
        }
        for action in actions {
            switch action {
            case .text(let text):
                after += text
            case .key(Self.backspaceKeyCode):
                if after.isEmpty { beyondKnown += 1 } else { after.removeLast() }
            case .key:
                flush()
                result.append(action)
            }
        }
        flush()
        startTurn()
        return result
    }

    private mutating func startTurn() {
        selectionCoversSentinel = false
        sentinelOwed = false
        let end = markedRange?.location ?? utf16Length
        sentText = (text as NSString).substring(with: NSRange(location: Self.sentinelLength, length: end - Self.sentinelLength))
    }

    mutating func reset() {
        clear()
        startTurn()
    }

    /// Return ends the line mid-turn; `sentText` stays, as `endTurn` still has to compare with it.
    private mutating func clear() {
        text = Self.sentinel
        selectedRange = NSRange(location: Self.sentinelLength, length: 0)
        markedRange = nil
        selectionCoversSentinel = false
        sentinelOwed = false
    }

    // MARK: Helpers

    private func clampRange(_ range: NSRange) -> NSRange {
        guard range.location != NSNotFound else { return NSRange(location: utf16Length, length: 0) }
        let loc = min(max(0, range.location), utf16Length)
        let len = min(max(0, range.length), utf16Length - loc)
        return NSRange(location: loc, length: len)
    }

    private func editableRange(_ range: NSRange) -> NSRange {
        let loc = max(Self.sentinelLength, min(range.location, utf16Length))
        let end = max(loc, min(range.upperBound, utf16Length))
        return NSRange(location: loc, length: end - loc)
    }

    private func diffActions(replacing removed: String, with replacement: String) -> [Action] {
        var oldChars = Substring(removed)
        var newChars = Substring(replacement)
        while let firstOld = oldChars.first, let firstNew = newChars.first, firstOld == firstNew {
            oldChars.removeFirst()
            newChars.removeFirst()
        }
        var actions = Array(repeating: Action.key(Self.backspaceKeyCode), count: oldChars.count)
        actions.append(contentsOf: emitCommitted(String(newChars)))
        return actions
    }

    private func emitCommitted(_ committed: String) -> [Action] {
        guard !committed.isEmpty else { return [] }
        var actions: [Action] = []
        var chunk = ""
        for ch in committed {
            if ch == "\n" || ch == "\r" || ch == "\r\n" {
                if !chunk.isEmpty {
                    actions.append(.text(chunk))
                    chunk = ""
                }
                actions.append(.key(Self.returnKeyCode))
            } else {
                chunk.append(ch)
            }
        }
        if !chunk.isEmpty { actions.append(.text(chunk)) }
        return actions
    }

    private mutating func trimCommittedTail() {
        guard markedRange == nil, utf16Length > Self.sentinelLength + Self.maxCommittedUTF16 else { return }
        var committed = (text as NSString).substring(from: Self.sentinelLength)
        let originalUTF16 = committed.utf16.count
        while committed.utf16.count > Self.maxCommittedUTF16, !committed.isEmpty {
            committed.removeFirst()
        }
        let dropped = originalUTF16 - committed.utf16.count
        text = Self.sentinel + committed
        let newLoc = max(Self.sentinelLength, selectedRange.location - dropped)
        let newLen = min(selectedRange.length, utf16Length - newLoc)
        selectedRange = NSRange(location: newLoc, length: newLen)
    }
}
