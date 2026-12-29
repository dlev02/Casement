import Carbon.HIToolbox
import Testing
@testable import VantageHostInput

/// On layouts that come with macOS. They're only read, never selected.
@MainActor
struct PasteKeyTests {
    @Test(arguments: [
        ("US", 9), ("French", 9),
        ("Russian", 9), // Latin letters while ⌘ is held
        ("Dvorak", 47), ("Dvorak-Right", 43), ("Turkish-Standard", 8),
        ("DVORAK-QWERTYCMD", 9), // Dvorak that turns into QWERTY while ⌘ is held
        ("Turkmen", nil as UInt16?), // no V
    ])
    func theKeyThatTypesV(layout: String, key: UInt16?) throws {
        let id = [kTISPropertyInputSourceID as String: "com.apple.keylayout.\(layout)"] as CFDictionary
        let found = TISCreateInputSourceList(id, true).takeRetainedValue() as? [TISInputSource]
        let source = try #require(found?.first)
        #expect(PasteKey.keyCode(in: source) == key)
    }
}
