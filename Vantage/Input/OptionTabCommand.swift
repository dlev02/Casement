import VantageCore

/// "⌥Tab and ⌥Space send ⌘Tab and ⌘Space" for a Mac (`KeyRemap.optionTabSendsCommand`).
///
/// iPadOS keeps ⌘Tab and ⌘Space for itself, so they never reach the Mac. With this on, Option
/// held with Tab or Space reaches the Mac as ⌘ held with that key, and ⌘ stays down there until
/// Option comes up, so the Mac's app switcher stays open while Tab steps through it. Option with
/// any other key (⌥← to jump a word, ⌥-click) is still Option.
///
/// So Option's press is held back until the next key says which it is: Tab or Space sends ⌘
/// down instead, anything else sends the Option press first. Other modifier keys (Shift for
/// ⌘⇧Tab) don't decide. Key codes are the Mac's virtual key codes.
nonisolated struct OptionTabCommand: Sendable, Equatable {
    private enum State: Sendable, Equatable {
        case idle
        /// Option is down here and not yet on the Mac.
        case optionHeldBack(UInt16)
        /// Option is down here and on the Mac.
        case optionSent(UInt16)
        /// Option is down here and ⌘ is down on the Mac in its place.
        case commandHeld(UInt16)
    }

    private var state = State.idle

    static let leftOption: UInt16 = 0x3A, rightOption: UInt16 = 0x3D, leftCommand: UInt16 = 0x37
    static let tab: UInt16 = 0x30, space: UInt16 = 0x31
    /// ⌘, Shift, Control, Caps Lock and Fn, left and right: they don't decide what Option is.
    private static let otherModifierKeys: Set<UInt16> = [0x37, 0x36, 0x38, 0x3C, 0x3B, 0x3E, 0x39, 0x3F]

    /// The modifiers of anything sent now (a key, a click, a scroll): ⌥ is ⌘ while ⌘ is held in
    /// its place.
    func modifiers(_ modifiers: KeyModifiers) -> KeyModifiers {
        guard case .commandHeld = state, modifiers.contains(.option) else { return modifiers }
        return modifiers.subtracting(.option).union(.command)
    }

    /// What to send the Mac for one key from this device's keyboard.
    mutating func events(for event: KeyEvent) -> [KeyEvent] {
        let code = event.keyCode
        let isOption = code == Self.leftOption || code == Self.rightOption
        switch state {
        case .idle:
            if isOption, event.isDown, !event.isRepeat {
                state = .optionHeldBack(code)
                return []
            }
            return [event]
        case .optionHeldBack(let option):
            if code == option, !event.isDown { // Option alone: a press and a release
                state = .idle
                return [Self.key(option, isDown: true, event.modifiers.union(.option)), event]
            }
            if code == option { return [] } // a repeat of the held-back press
            if event.isDown, code == Self.tab || code == Self.space {
                state = .commandHeld(option)
                return [Self.key(Self.leftCommand, isDown: true, modifiers(event.modifiers)), with(event, modifiers(event.modifiers))]
            }
            if !event.isDown || Self.otherModifierKeys.contains(code) {
                return [with(event, event.modifiers.subtracting(.option))]
            }
            state = .optionSent(option)
            return [Self.key(option, isDown: true, event.modifiers.subtracting(.option).union(.option)), event]
        case .optionSent(let option):
            if code == option, !event.isDown {
                state = .idle
                return [event]
            }
            if event.isDown, code == Self.tab || code == Self.space {
                let others = event.modifiers.subtracting(.option)
                state = .commandHeld(option)
                return [Self.key(option, isDown: false, others), Self.key(Self.leftCommand, isDown: true, modifiers(event.modifiers)),
                        with(event, modifiers(event.modifiers))]
            }
            return [event]
        case .commandHeld(let option):
            if code == option {
                guard !event.isDown else { return [] }
                state = .idle
                return [Self.key(Self.leftCommand, isDown: false, event.modifiers.subtracting([.option, .command]))]
            }
            return [with(event, modifiers(event.modifiers))]
        }
    }

    /// Something let go of every key (a press iPadOS cancelled, something in front of the
    /// session, the switch turned off): ⌘ held in Option's place comes up too.
    mutating func release() -> [KeyEvent] {
        defer { state = .idle }
        guard case .commandHeld = state else { return [] }
        return [Self.key(Self.leftCommand, isDown: false, [])]
    }

    private static func key(_ code: UInt16, isDown: Bool, _ modifiers: KeyModifiers) -> KeyEvent {
        KeyEvent(keyCode: code, isDown: isDown, modifiers: modifiers)
    }

    private func with(_ event: KeyEvent, _ modifiers: KeyModifiers) -> KeyEvent {
        KeyEvent(keyCode: event.keyCode, isDown: event.isDown, modifiers: modifiers, isRepeat: event.isRepeat)
    }
}
