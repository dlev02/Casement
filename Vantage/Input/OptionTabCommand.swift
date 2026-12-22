import VantageCore

/// "⌥Tab and ⌥Space send ⌘Tab and ⌘Space" for a Mac (`KeyRemap.optionTabSendsCommand`).
///
/// iPadOS keeps ⌘Tab and ⌘Space for itself, so they never reach the Mac. With this on, Option
/// held with Tab or Space reaches the Mac as ⌘ held with that key. ⌥Tab holds synthetic ⌘ until
/// Option comes up (or an unrelated key is pressed), so the Mac's app switcher stays open while
/// Tab, ⇧Tab, Grave, Escape, or arrows step through it. ⌥Space releases synthetic ⌘ when Space
/// comes up so ⌘ never leaks onto subsequent keys while Option stays held. Option with any other
/// key (⌥← to jump a word, ⌥-click) stays Option.
///
/// Key codes are the Mac's virtual key codes.
nonisolated struct OptionTabCommand: Sendable, Equatable {
    private enum State: Sendable, Equatable {
        case idle
        /// Option is down here and not yet on the Mac.
        case optionHeldBack(option: UInt16)
        /// Option is down here and on the Mac.
        case optionSent(option: UInt16)
        /// Option+Tab opened the switcher; synthetic left ⌘ is held on the Mac until Option
        /// releases or an unrelated key forces Option mode.
        case switcherCommandHeld(option: UInt16)
        /// Option+Space pressed synthetic left ⌘ and Space; synthetic left ⌘ releases with Space.
        case commandSpace(option: UInt16, remainingSpace: Bool)
        /// Option+Space finished and released synthetic left ⌘ while Option is still held down.
        case optionConsumed(option: UInt16)
    }

    private var state = State.idle
    private var heldOptions: Set<UInt16> = []
    private var heldPhysicalCommand: Set<UInt16> = []

    static let leftOption: UInt16 = 0x3A, rightOption: UInt16 = 0x3D
    static let leftCommand: UInt16 = 0x37, rightCommand: UInt16 = 0x36
    static let tab: UInt16 = 0x30, space: UInt16 = 0x31
    static let grave: UInt16 = 0x32, escape: UInt16 = 0x35
    /// Keys that keep synthetic ⌘ held inside the Mac's app switcher.
    private static let switcherKeys: Set<UInt16> = [tab, grave, escape, 0x7B, 0x7C, 0x7D, 0x7E]
    /// Shift, Control, Caps Lock and Fn, left and right: they don't decide what Option is.
    private static let nonCommandModifierKeys: Set<UInt16> = [0x38, 0x3C, 0x3B, 0x3E, 0x39, 0x3F]
    private static let commandKeys: Set<UInt16> = [leftCommand, rightCommand]

    private var holdsSyntheticCommand: Bool {
        switch state {
        case .switcherCommandHeld, .commandSpace: true
        case .idle, .optionHeldBack, .optionSent, .optionConsumed: false
        }
    }

    private var isHoldingPhysicalLeftCommand: Bool {
        heldPhysicalCommand.contains(Self.leftCommand)
    }

    /// The modifiers of anything sent now (a key, a click, a scroll): ⌥ is ⌘ while synthetic ⌘ is
    /// held for ⌥Tab or ⌥Space, and is stripped after ⌥Space releases synthetic ⌘ until another key
    /// puts Option down on the Mac.
    func modifiers(_ modifiers: KeyModifiers) -> KeyModifiers {
        switch state {
        case .switcherCommandHeld, .commandSpace:
            guard modifiers.contains(.option) else { return modifiers }
            return modifiers.subtracting(.option).union(.command)
        case .optionConsumed:
            return modifiers.subtracting(.option)
        case .idle, .optionHeldBack, .optionSent:
            return modifiers
        }
    }

    /// What to send the Mac for one key from this device's keyboard.
    mutating func events(for event: KeyEvent) -> [KeyEvent] {
        let code = event.keyCode
        let isOption = code == Self.leftOption || code == Self.rightOption
        let isCommand = Self.commandKeys.contains(code)

        let wasHoldingPhysicalCommand = !heldPhysicalCommand.isEmpty
        if isCommand {
            if event.isDown {
                heldPhysicalCommand.insert(code)
            } else {
                heldPhysicalCommand.remove(code)
            }
        }
        if isOption {
            if event.isDown {
                heldOptions.insert(code)
            } else {
                heldOptions.remove(code)
            }
        }

        switch state {
        case .idle:
            if isOption, event.isDown, !event.isRepeat {
                if !heldPhysicalCommand.isEmpty {
                    state = .optionSent(option: code)
                    return [event]
                }
                state = .optionHeldBack(option: code)
                return []
            }
            return [event]

        case .optionHeldBack(let option):
            if isOption {
                if event.isDown { return [] }
                if let next = heldOptions.sorted().first {
                    state = .optionHeldBack(option: next)
                    return []
                }
                state = .idle
                return [Self.key(option, isDown: true, event.modifiers.union(.option)),
                        Self.key(option, isDown: false, event.modifiers.subtracting(.option))]
            }
            if isCommand {
                if event.isDown {
                    state = .optionSent(option: option)
                    return [Self.key(option, isDown: true, event.modifiers.subtracting(.command).union(.option)), event]
                }
                return [with(event, event.modifiers.subtracting(.option))]
            }
            if event.isDown, heldPhysicalCommand.isEmpty, code == Self.tab {
                state = .switcherCommandHeld(option: option)
                let commandModifiers = modifiers(event.modifiers)
                return pressSyntheticCommandEvents(modifiers: commandModifiers) + [with(event, commandModifiers)]
            }
            if event.isDown, heldPhysicalCommand.isEmpty, code == Self.space {
                state = .commandSpace(option: option, remainingSpace: true)
                let commandModifiers = modifiers(event.modifiers)
                return pressSyntheticCommandEvents(modifiers: commandModifiers) + [with(event, commandModifiers)]
            }
            if !event.isDown || Self.nonCommandModifierKeys.contains(code) {
                return [with(event, event.modifiers.subtracting(.option))]
            }
            state = .optionSent(option: option)
            return [Self.key(option, isDown: true, event.modifiers.union(.option)), event]

        case .optionSent(let option):
            if isOption {
                if event.isDown { return [] }
                guard heldOptions.isEmpty else { return [] }
                state = .idle
                return [Self.key(option, isDown: false, event.modifiers.subtracting(.option))]
            }
            if event.isDown, heldPhysicalCommand.isEmpty, !wasHoldingPhysicalCommand, code == Self.tab {
                let others = event.modifiers.subtracting(.option)
                state = .switcherCommandHeld(option: option)
                let commandModifiers = modifiers(event.modifiers)
                return [Self.key(option, isDown: false, others)]
                    + pressSyntheticCommandEvents(modifiers: commandModifiers)
                    + [with(event, commandModifiers)]
            }
            if event.isDown, heldPhysicalCommand.isEmpty, !wasHoldingPhysicalCommand, code == Self.space {
                let others = event.modifiers.subtracting(.option)
                state = .commandSpace(option: option, remainingSpace: true)
                let commandModifiers = modifiers(event.modifiers)
                return [Self.key(option, isDown: false, others)]
                    + pressSyntheticCommandEvents(modifiers: commandModifiers)
                    + [with(event, commandModifiers)]
            }
            return [event]

        case .switcherCommandHeld(let option):
            if isOption {
                if event.isDown { return [] }
                if let next = heldOptions.sorted().first {
                    state = .switcherCommandHeld(option: next)
                    return []
                }
                state = .idle
                return releaseSyntheticCommandEvents(modifiers: event.modifiers)
            }
            if isCommand {
                // Synthetic ⌘ is this same key on the Mac, so neither its press nor its release goes:
                // the release would let go of ⌘ early. `heldPhysicalCommand` still follows it.
                if code == Self.leftCommand { return [] }
                return [with(event, modifiers(event.modifiers))]
            }
            if !event.isDown || Self.switcherKeys.contains(code) || Self.nonCommandModifierKeys.contains(code) {
                return [with(event, modifiers(event.modifiers))]
            }
            // An unrelated key during ⌥Tab drops synthetic ⌘ immediately and sends Option+key.
            return fallbackToOption(option: option, event: event)

        case .commandSpace(let option, _):
            if isOption {
                if event.isDown { return [] }
                if let next = heldOptions.sorted().first {
                    state = .commandSpace(option: next, remainingSpace: true)
                    return []
                }
                state = .idle
                return releaseSyntheticCommandEvents(modifiers: event.modifiers)
            }
            if isCommand {
                // Synthetic ⌘ is this same key on the Mac, so neither its press nor its release goes:
                // the release would let go of ⌘ early. `heldPhysicalCommand` still follows it.
                if code == Self.leftCommand { return [] }
                return [with(event, modifiers(event.modifiers))]
            }
            if code == Self.space {
                let commandModifiers = modifiers(event.modifiers)
                if event.isDown {
                    return [with(event, commandModifiers)]
                }
                state = .optionConsumed(option: option)
                return [with(event, commandModifiers)] + releaseSyntheticCommandEvents(modifiers: event.modifiers)
            }
            if !event.isDown || Self.nonCommandModifierKeys.contains(code) {
                return [with(event, modifiers(event.modifiers))]
            }
            return fallbackToOption(option: option, event: event)

        case .optionConsumed(let option):
            if isOption {
                if event.isDown { return [] }
                if let next = heldOptions.sorted().first {
                    state = .optionConsumed(option: next)
                    return []
                }
                state = .idle
                return []
            }
            if isCommand {
                return [with(event, event.modifiers.subtracting(.option))]
            }
            if !event.isDown || Self.nonCommandModifierKeys.contains(code) {
                return [with(event, modifiers(event.modifiers))]
            }
            if event.isDown, heldPhysicalCommand.isEmpty, code == Self.tab {
                state = .switcherCommandHeld(option: option)
                let commandModifiers = modifiers(event.modifiers)
                return pressSyntheticCommandEvents(modifiers: commandModifiers) + [with(event, commandModifiers)]
            }
            if event.isDown, heldPhysicalCommand.isEmpty, code == Self.space {
                state = .commandSpace(option: option, remainingSpace: true)
                let commandModifiers = modifiers(event.modifiers)
                return pressSyntheticCommandEvents(modifiers: commandModifiers) + [with(event, commandModifiers)]
            }
            // Any other key after ⌥Space releases into normal Option mode without leaking ⌘.
            let optionModifiers = event.modifiers.union(.option)
            state = .optionSent(option: option)
            return [Self.key(option, isDown: true, optionModifiers), with(event, optionModifiers)]
        }
    }

    /// Something let go of every key (a press iPadOS cancelled, something in front of the
    /// session, the switch turned off): synthetic ⌘ comes up if held.
    mutating func release() -> [KeyEvent] {
        let shouldReleaseCommand = holdsSyntheticCommand && !isHoldingPhysicalLeftCommand
        state = .idle
        heldOptions.removeAll()
        heldPhysicalCommand.removeAll()
        guard shouldReleaseCommand else { return [] }
        return [Self.key(Self.leftCommand, isDown: false, [])]
    }

    private mutating func fallbackToOption(option: UInt16, event: KeyEvent) -> [KeyEvent] {
        let optionModifiers = heldPhysicalCommand.isEmpty
            ? event.modifiers.subtracting(.command).union(.option)
            : event.modifiers.union(.option)
        state = .optionSent(option: option)
        return releaseSyntheticCommandEvents(modifiers: event.modifiers)
            + [Self.key(option, isDown: true, optionModifiers), with(event, optionModifiers)]
    }

    private func pressSyntheticCommandEvents(modifiers: KeyModifiers) -> [KeyEvent] {
        guard !isHoldingPhysicalLeftCommand else { return [] }
        return [Self.key(Self.leftCommand, isDown: true, modifiers.subtracting(.option).union(.command))]
    }

    private func releaseSyntheticCommandEvents(modifiers: KeyModifiers) -> [KeyEvent] {
        guard !isHoldingPhysicalLeftCommand else { return [] }
        return [Self.key(Self.leftCommand, isDown: false, modifiers.subtracting([.option, .command]))]
    }

    private static func key(_ code: UInt16, isDown: Bool, _ modifiers: KeyModifiers) -> KeyEvent {
        KeyEvent(keyCode: code, isDown: isDown, modifiers: modifiers)
    }

    private func with(_ event: KeyEvent, _ modifiers: KeyModifiers) -> KeyEvent {
        KeyEvent(keyCode: event.keyCode, isDown: event.isDown, modifiers: modifiers, isRepeat: event.isRepeat)
    }
}
