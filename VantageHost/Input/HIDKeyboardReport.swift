import CoreGraphics
import VantageCore

/// What the virtual keyboard (`VirtualHIDInput`) holds: the modifier byte and up to six keys of
/// a USB keyboard report, kept in step with `KeyboardSequencer`'s strokes. Key codes are macOS
/// virtual keys (`kVK_*`, what the client sends); a HID keyboard sends physical keys (usage page
/// 0x07), and macOS applies its own layout to both the same way, so the inverse of `HIDKeyMap`
/// is exact. Pure bookkeeping, so it can be tested.
nonisolated struct HIDKeyboardReport: Equatable, Sendable {
    enum Change: Equatable, Sendable {
        /// The report changed: send it.
        case changed
        /// Nothing to send (a repeat: macOS repeats a held key itself, as for any keyboard).
        case unchanged
        /// No HID usage for this key (Fn): send the stroke as a CGEvent instead.
        case unmapped
    }

    /// Bits 0…7 = HID 0xE0…0xE7: left Control, Shift, Option, Command, then the right ones.
    private(set) var modifiers: UInt8 = 0
    private(set) var keys: [UInt8] = []

    mutating func apply(_ stroke: KeyboardSequencer.Stroke) -> Change {
        if let bit = Self.modifierBit(forVirtualKey: stroke.keyCode) {
            // A modifier's flagsChanged carries the state after the change, its side's device bit included.
            let down = stroke.flags.rawValue & KeyboardSequencer.deviceBit(forKeyCode: stroke.keyCode) != 0
            let before = modifiers
            if down { modifiers |= bit } else { modifiers &= ~bit }
            return modifiers == before ? .unchanged : .changed
        }
        guard let usage = Self.usage(forVirtualKey: stroke.keyCode) else { return .unmapped }
        let down: Bool
        switch stroke.kind {
        case .keyDown:
            if stroke.isRepeat { return .unchanged }
            down = true
        case .keyUp:
            down = false
        case .flagsChanged:
            // Caps Lock: held while its flag is, pressed and let go like a key (macOS toggles it
            // on the press).
            down = stroke.flags.contains(.maskAlphaShift)
        }
        if down {
            guard !keys.contains(usage) else { return .unchanged }
            guard keys.count < 6 else { return .unchanged } // six-key rollover: a seventh key is lost
            keys.append(usage)
        } else {
            guard let index = keys.firstIndex(of: usage) else { return .unchanged }
            keys.remove(at: index)
        }
        return .changed
    }

    mutating func reset() {
        modifiers = 0
        keys = []
    }

    // MARK: Tables

    /// The modifier byte's bit for a modifier key, left and right apart.
    static func modifierBit(forVirtualKey keyCode: UInt16) -> UInt8? {
        switch keyCode {
        case 0x3B: 1 << 0 // left Control
        case 0x38: 1 << 1 // left Shift
        case 0x3A: 1 << 2 // left Option
        case 0x37: 1 << 3 // left Command
        case 0x3E: 1 << 4 // right Control
        case 0x3C: 1 << 5 // right Shift
        case 0x3D: 1 << 6 // right Option
        case 0x36: 1 << 7 // right Command
        default: nil
        }
    }

    /// The bits for the client's modifiers, as the left-hand keys (what a chord presses).
    static func modifierBits(for modifiers: KeyModifiers) -> UInt8 {
        var bits: UInt8 = 0
        if modifiers.contains(.control) { bits |= 1 << 0 }
        if modifiers.contains(.shift) { bits |= 1 << 1 }
        if modifiers.contains(.option) { bits |= 1 << 2 }
        if modifiers.contains(.command) { bits |= 1 << 3 }
        return bits
    }

    /// The physical key for a virtual key code: `HIDKeyMap` backwards, where two usages share a
    /// virtual key taking the one a US keyboard has (Backslash 0x31, not the ISO 0x32; Insert
    /// 0x49 for Help, which Mac keyboards put there).
    static func usage(forVirtualKey keyCode: UInt16) -> UInt8? {
        if modifierBit(forVirtualKey: keyCode) != nil { return nil }
        return virtualKeyToUsage[keyCode]
    }

    private static let virtualKeyToUsage: [UInt16: UInt8] = {
        var table: [UInt16: UInt8] = [:]
        for (usage, keyCode) in HIDKeyMap.hidToVirtualKey where usage <= 0xFF {
            if let existing = table[keyCode], existing <= UInt8(usage) { continue } // the lower usage is the US one
            table[keyCode] = UInt8(usage)
        }
        return table
    }()
}
