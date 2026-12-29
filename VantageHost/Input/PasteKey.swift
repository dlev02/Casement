import Carbon.HIToolbox
import Foundation
import VantageCore
import os

/// Which key is V. Casement Host pastes by pressing ⌘V, and a key goes out by its place on the
/// keyboard: where a US one has V, Dvorak has K and Turkish F has C.
nonisolated enum PasteKey {
    @MainActor private static var reportedFallback = false

    /// The key for the Mac's current layout. Text Input Sources only answers on the main thread.
    @MainActor static var current: UInt16 {
        if let layout = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
           let code = keyCode(in: layout) { return code }
        if !reportedFallback {
            Log(.input).notice("No V key found for Paste in the current layout. Using the US key.")
            reportedFallback = true
        }
        return UInt16(kVK_ANSI_V)
    }

    /// The key that types "v" with ⌘ held, because some layouts move their letters then. V's place on
    /// a US keyboard is asked first: nearly every layout has it there, and on one that has no V at all
    /// (Turkmen) the caller falls back to the US key.
    @MainActor static func keyCode(in layout: TISInputSource) -> UInt16? {
        let usual = UInt16(kVK_ANSI_V)
        guard let property = TISGetInputSourceProperty(layout, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        return data.withUnsafeBytes { bytes in
            guard let keys = bytes.assumingMemoryBound(to: UCKeyboardLayout.self).baseAddress else { return nil }
            return ([usual] + (0 ..< 128)).first { key in
                var deadKeys: UInt32 = 0, length = 0, typed: UniChar = 0
                let status = UCKeyTranslate(keys, key, UInt16(kUCKeyActionDown), UInt32(cmdKey >> 8), UInt32(LMGetKbdType()),
                               OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, 1, &length, &typed)
                return status == noErr && length == 1 && typed == UInt16(UInt8(ascii: "v"))
            }
        }
    }
}
