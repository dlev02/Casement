import Testing
import VantageCore
@testable import VantageHostInput

/// What the virtual keyboard holds for each key event. A wrong usage here types the wrong key on
/// the Mac with nothing to say so.
@Suite struct HIDKeyboardReportTests {
    /// Every virtual key the client can send maps back to the physical key it came from, and the
    /// two keys `HIDKeyMap` shares take the US keyboard's.
    @Test func everyVirtualKeyMapsBackToItsKey() {
        for (usage, keyCode) in HIDKeyMap.hidToVirtualKey where HIDKeyboardReport.modifierBit(forVirtualKey: keyCode) == nil {
            let back = HIDKeyboardReport.usage(forVirtualKey: keyCode)
            #expect(back.map { HIDKeyMap.hidToVirtualKey[UInt16($0)] } == keyCode, "usage 0x\(String(usage, radix: 16))")
        }
        #expect(HIDKeyboardReport.usage(forVirtualKey: 0x00) == 0x04) // A
        #expect(HIDKeyboardReport.usage(forVirtualKey: 0x2A) == 0x31) // Backslash, not the ISO key
        #expect(HIDKeyboardReport.usage(forVirtualKey: 0x72) == 0x49) // Help is Insert's place
        #expect(HIDKeyboardReport.usage(forVirtualKey: HIDKeyMap.functionKeyCode) == nil)
    }

    /// ⌘C from the strip: Command down, C down and up, Command up, as reports.
    @Test func chordPressesAndReleasesInOrder() {
        var sequencer = KeyboardSequencer()
        var report = HIDKeyboardReport()
        var states: [String] = []
        for event in [KeyEvent(keyCode: 0x08, isDown: true, modifiers: .command), KeyEvent(keyCode: 0x08, isDown: false, modifiers: .command)] {
            for stroke in sequencer.strokes(for: event) where report.apply(stroke) == .changed {
                states.append("\(report.modifiers) \(report.keys)")
            }
        }
        #expect(states == ["8 []", "8 [6]", "8 []", "0 []"])
    }

    /// A repeat changes nothing (macOS repeats a held key itself), and Fn goes another way.
    @Test func repeatsAndFnSendNoReport() {
        var sequencer = KeyboardSequencer()
        var report = HIDKeyboardReport()
        let down = sequencer.strokes(for: KeyEvent(keyCode: 0x00, isDown: true, modifiers: []))
        #expect(down.map { report.apply($0) } == [.changed])
        let again = sequencer.strokes(for: KeyEvent(keyCode: 0x00, isDown: true, modifiers: [], isRepeat: true))
        #expect(again.map { report.apply($0) } == [.unchanged])
        let fn = sequencer.strokes(for: KeyEvent(keyCode: HIDKeyMap.functionKeyCode, isDown: true, modifiers: []))
        #expect(fn.map { report.apply($0) } == [.unmapped])
    }
}
