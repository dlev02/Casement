import Carbon.HIToolbox
import Foundation

/// Which key is V. Casement Host pastes by pressing ⌘V, and a key goes out by its place on the
/// keyboard: where a US one has V, Dvorak has K and Turkish F has C.
nonisolated enum PasteKey {
    /// The key for the Mac's current layout. Text Input Sources only answers on the main thread.
    @MainActor static var current: UInt16 {
        keyCode(in: TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue())
    }

    /// The key that types "v" with ⌘ held, because some layouts move their letters then. V's place on
    /// a US keyboard is asked first: nearly every layout has it there, and on one that has no V at all
    /// (Turkmen) it stays the answer.
    static func keyCode(in layout: TISInputSource) -> UInt16 {
        let usual = UInt16(kVK_ANSI_V)
        guard let property = TISGetInputSourceProperty(layout, kTISPropertyUnicodeKeyLayoutData) else { return usual }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        return data.withUnsafeBytes { bytes in
            let keys = bytes.assumingMemoryBound(to: UCKeyboardLayout.self).baseAddress
            return ([usual] + (0 ..< 128)).first { key in
                var deadKeys: UInt32 = 0, length = 0, typed: UniChar = 0
                UCKeyTranslate(keys, key, UInt16(kUCKeyActionDown), UInt32(cmdKey >> 8), UInt32(LMGetKbdType()),
                               OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, 1, &length, &typed)
                return length == 1 && typed == UInt16(UInt8(ascii: "v"))
            } ?? usual
        }
    }
}
