import VantageCore

/// The keyboard modifiers that go with what `RemoteInteractionView` sends: a key, or a pointer
/// move, click, scroll or touch.
///
/// UIKit reports the modifiers held on each event (`UIKey.modifierFlags`,
/// `UIGestureRecognizer.modifierFlags`, `UIEvent.modifierFlags`), and each event goes with its
/// own. `latest` is what the most recent event of either kind said, for what is sent with no
/// event of its own (a Pencil leaving a moment after its last stroke, a mouse read through
/// GameController).
nonisolated struct KeyboardModifiers: Sendable, Equatable {
    private(set) var latest: KeyModifiers = []

    /// USB HID modifier key usages (page 0x07, left and right Control, Shift, Option, Command)
    /// paired with the wire modifier bit each one sets.
    private static let modifierUsages: [(usage: UInt16, modifier: KeyModifiers)] = [
        (0xE0, .control), // Left Control
        (0xE1, .shift),   // Left Shift
        (0xE2, .option),  // Left Option
        (0xE3, .command), // Left Command
        (0xE4, .control), // Right Control
        (0xE5, .shift),   // Right Shift
        (0xE6, .option),  // Right Option
        (0xE7, .command), // Right Command
    ]

    /// A key press or release, with the modifiers UIKit reported on it.
    mutating func key(_ flags: KeyModifiers) -> KeyModifiers {
        latest = flags
        return flags
    }

    /// A pointer move, click, scroll or touch, with the modifiers UIKit reported on it. Those go,
    /// not the ones the last key event reported: iPadOS keeps some chords for itself (⌘Tab,
    /// ⌘Space), and the release of their modifier never reaches the view, so a copy kept from
    /// key events stayed set and every later scroll went to the Mac as ⌘-scroll (a zoom in a
    /// browser) until the next key press.
    mutating func pointer(_ flags: KeyModifiers) -> KeyModifiers {
        latest = flags
        return flags
    }

    /// Something sent with no event of its own.
    var withoutEvent: KeyModifiers { latest }

    /// Every key was let go on the computer.
    mutating func reset() {
        latest = []
    }

    /// True when `usage` is one of the left or right modifier keys (`0xE0...0xE7`).
    static func isModifierUsage(_ usage: UInt16) -> Bool {
        (0xE0...0xE7).contains(usage)
    }

    /// Returns sorted HID modifier usages currently tracked in `heldKeyUsages` whose bit is no
    /// longer present in `reportedFlags`.
    static func staleModifierUsages(in heldKeyUsages: Set<UInt16>, reportedFlags: KeyModifiers) -> [UInt16] {
        modifierUsages.compactMap { entry in
            guard heldKeyUsages.contains(entry.usage), !reportedFlags.contains(entry.modifier) else { return nil }
            return entry.usage
        }
    }

    /// `UIKeyModifierFlags` (and `NSEvent.ModifierFlags`, which share its bits) as the wire's
    /// modifiers.
    static func modifiers(uiKitFlags flags: Int) -> KeyModifiers {
        var modifiers: KeyModifiers = []
        if flags & (1 << 20) != 0 { modifiers.insert(.command) }
        if flags & (1 << 17) != 0 { modifiers.insert(.shift) }
        if flags & (1 << 18) != 0 { modifiers.insert(.control) }
        if flags & (1 << 19) != 0 { modifiers.insert(.option) }
        if flags & (1 << 16) != 0 { modifiers.insert(.capsLock) }
        return modifiers
    }
}
