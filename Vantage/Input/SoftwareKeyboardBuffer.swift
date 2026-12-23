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

    var utf16Length: Int { text.utf16.count }
    var hasText: Bool { true }

    func text(in range: NSRange) -> String? {
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
              range.location + range.length <= utf16Length else { return nil }
        return (text as NSString).substring(with: range)
    }

    mutating func setSelectedRange(_ range: NSRange) {
        let clamped = clampRange(range)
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
        if committed.contains("\n") || committed.contains("\r") { reset() }
        else { trimCommittedTail() }
        return actions
    }

    mutating func insertText(_ inserted: String) -> [Action] {
        if let marked = markedRange {
            markedRange = nil
            text = (text as NSString).replacingCharacters(in: marked, with: inserted)
            selectedRange = NSRange(location: marked.location + inserted.utf16.count, length: 0)
            let actions = emitCommitted(inserted)
            if inserted.contains("\n") || inserted.contains("\r") { reset() }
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
            reset()
            return actions
        }
        text = (text as NSString).replacingCharacters(in: target, with: inserted)
        selectedRange = NSRange(location: target.location + inserted.utf16.count, length: 0)
        actions.append(contentsOf: emitCommitted(inserted))
        if inserted.contains("\n") || inserted.contains("\r") { reset() }
        else { trimCommittedTail() }
        return actions
    }

    mutating func deleteBackward() -> [Action] {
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
                if replacement.contains("\n") || replacement.contains("\r") { reset() }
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
            if replacement.contains("\n") || replacement.contains("\r") { reset() }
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
        if replacement.contains("\n") || replacement.contains("\r") { reset() }
        else { trimCommittedTail() }
        return actions
    }

    mutating func reset() {
        text = Self.sentinel
        selectedRange = NSRange(location: Self.sentinelLength, length: 0)
        markedRange = nil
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
