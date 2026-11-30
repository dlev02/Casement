import Foundation
import VantageCore

/// A key chord an agent names ("cmd+shift+s", "return", "ctrl+left"), as the Mac's virtual key
/// code and modifiers, and which kind of shortcut it is.
nonisolated struct AgentChord: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        /// Goes to the app in front.
        case app
        /// Spotlight, the app switcher, screenshots, Mission Control, Spaces: needs System Shortcuts.
        case system
        /// Lock, log out, force quit, Curtain's lock, power: never.
        case forbidden
    }

    var keyCode: UInt16
    var modifiers: KeyModifiers
    var text: String

    var kind: Kind {
        let cmd = modifiers.contains(.command), shift = modifiers.contains(.shift)
        let ctrl = modifiers.contains(.control), opt = modifiers.contains(.option)
        switch keyCode {
        case Self.code("q"):
            if cmd && (ctrl || shift) { return .forbidden } // lock screen, log out
        case Self.code("escape"):
            if cmd && opt { return .forbidden } // force quit
        case Self.code("l"):
            if cmd && opt && ctrl { return .forbidden } // Curtain's lock
        case Self.code("."):
            if cmd && opt && ctrl { return .forbidden } // the Mac's pause chord is the owner's
        case Self.code("space"):
            if cmd || ctrl { return .system } // Spotlight, input sources
        case Self.code("tab"):
            if cmd { return .system } // app switcher
        case Self.code("3"), Self.code("4"), Self.code("5"), Self.code("6"):
            if cmd && shift { return .system } // screenshots
        case Self.code("up"), Self.code("down"), Self.code("left"), Self.code("right"):
            if ctrl { return .system } // Mission Control, App Exposé, Spaces
        case Self.code("f11"), Self.code("f3"):
            return .system // show desktop, Mission Control
        case Self.code("d"):
            if cmd && opt { return .system } // Dock
        default:
            break
        }
        return .app
    }

    /// Parses one chord; nil names the part it couldn't read.
    static func parse(_ text: String) -> Result<AgentChord, AgentChordError> {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 40 else { return .failure(AgentChordError(part: text)) }
        var parts = trimmed.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // "cmd++" means cmd and the plus key.
        if trimmed.hasSuffix("++") { parts = Array(parts.dropLast(2)) + ["+"] }
        guard let keyName = parts.last, !keyName.isEmpty else { return .failure(AgentChordError(part: text)) }
        var modifiers: KeyModifiers = []
        for part in parts.dropLast() {
            switch part.trimmingCharacters(in: .whitespaces) {
            case "cmd", "command", "meta", "super", "⌘", "win": modifiers.insert(.command)
            case "shift", "⇧": modifiers.insert(.shift)
            case "ctrl", "control", "⌃": modifiers.insert(.control)
            case "opt", "option", "alt", "⌥": modifiers.insert(.option)
            case "fn", "function": modifiers.insert(.function)
            default: return .failure(AgentChordError(part: part))
            }
        }
        guard let code = keyCodes[keyName.trimmingCharacters(in: .whitespaces)] else { return .failure(AgentChordError(part: keyName)) }
        return .success(AgentChord(keyCode: code, modifiers: modifiers, text: trimmed))
    }

    static func code(_ name: String) -> UInt16 { keyCodes[name] ?? 0xFFFF }

    /// macOS virtual key codes (ANSI layout).
    static let keyCodes: [String: UInt16] = {
        var map: [String: UInt16] = [
            "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07, "c": 0x08, "v": 0x09,
            "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10, "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14,
            "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18, "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E,
            "o": 0x1F, "u": 0x20, "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29,
            "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32,
            "return": 0x24, "enter": 0x24, "tab": 0x30, "space": 0x31, "delete": 0x33, "backspace": 0x33,
            "escape": 0x35, "esc": 0x35, "forwarddelete": 0x75, "home": 0x73, "end": 0x77, "pageup": 0x74, "pagedown": 0x79,
            "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E,
            "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61, "f7": 0x62, "f8": 0x64, "f9": 0x65,
            "f10": 0x6D, "f11": 0x67, "f12": 0x6F,
        ]
        map["arrowleft"] = 0x7B; map["arrowright"] = 0x7C; map["arrowdown"] = 0x7D; map["arrowup"] = 0x7E
        map["plus"] = 0x18; map["+"] = 0x18; map["minus"] = 0x1B
        return map
    }()
}

nonisolated struct AgentChordError: Error, Equatable {
    var part: String
}
