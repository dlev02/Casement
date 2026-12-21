import VantageCore

/// The keyboard modifiers that go with what `RemoteInteractionView` sends: a key, or a pointer
/// move, click, scroll or touch.
///
/// UIKit reports the modifiers held on each event (`UIKey.modifierFlags`,
/// `UIGestureRecognizer.modifierFlags`, `UIEvent.modifierFlags`); `latest` is what the most
/// recent one said, for what is sent with no event of its own (a Pencil leaving a moment after
/// its last stroke, a mouse read through GameController).
nonisolated struct KeyboardModifiers: Sendable, Equatable {
    private(set) var latest: KeyModifiers = []

    /// A key press or release, with the modifiers UIKit reported on it.
    mutating func key(_ flags: KeyModifiers) -> KeyModifiers {
        latest = flags
        return flags
    }

    /// A pointer move, click, scroll or touch, with the modifiers UIKit reported on it.
    mutating func pointer(_ flags: KeyModifiers) -> KeyModifiers {
        latest
    }

    /// Something sent with no event of its own.
    var withoutEvent: KeyModifiers { latest }

    /// Every key was let go on the computer.
    mutating func reset() {
        latest = []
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
