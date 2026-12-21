import Testing
import VantageCore
@testable import VantageClientLogic

/// "⌥Tab and ⌥Space send ⌘Tab and ⌘Space": iPadOS keeps ⌘Tab and ⌘Space for itself, so Option
/// stands in for them on a Mac. HID usages in, Mac virtual key codes out.
@MainActor @Suite struct OptionTabCommandTests {
    private static let option: UInt16 = 0xE2, rightOption: UInt16 = 0xE6, tab: UInt16 = 0x2B, space: UInt16 = 0x2C
    private static let leftArrow: UInt16 = 0x50, shift: UInt16 = 0xE1

    private func session(on: Bool = true) -> (InputController, () -> [KeyEvent]) {
        let input = InputController()
        var sent: [KeyEvent] = []
        input.send = { if case .keyEvent(let event) = $0 { sent.append(event) } }
        input.keyRemap = KeyRemap.forHost(.macOS, commandSendsControl: nil, optionTabSendsCommand: on)
        return (input, { sent })
    }

    private func down(_ code: UInt16, _ modifiers: KeyModifiers = []) -> KeyEvent { KeyEvent(keyCode: code, isDown: true, modifiers: modifiers) }
    private func up(_ code: UInt16, _ modifiers: KeyModifiers = []) -> KeyEvent { KeyEvent(keyCode: code, isDown: false, modifiers: modifiers) }

    /// ⌘ stays down on the Mac until Option comes up, so its app switcher stays open while Tab
    /// steps through it; the Mac never sees Option.
    @Test func optionTabTabSendsCommandTabTabWithCommandHeldUntilOptionUp() {
        let (input, sent) = session()
        input.key(hidUsage: Self.option, isDown: true, modifiers: .option)
        for _ in 0..<2 {
            input.key(hidUsage: Self.tab, isDown: true, modifiers: .option)
            input.key(hidUsage: Self.tab, isDown: false, modifiers: .option)
        }
        input.key(hidUsage: Self.option, isDown: false, modifiers: [])
        #expect(sent() == [down(0x37, .command), down(0x30, .command), up(0x30, .command),
                           down(0x30, .command), up(0x30, .command), up(0x37)])
        #expect(!sent().contains { $0.keyCode == 0x3A || $0.modifiers.contains(.option) })
    }

    @Test func optionSpaceSendsCommandSpace() {
        let (input, sent) = session()
        input.key(hidUsage: Self.rightOption, isDown: true, modifiers: .option)
        input.key(hidUsage: Self.space, isDown: true, modifiers: .option)
        input.key(hidUsage: Self.space, isDown: false, modifiers: .option)
        input.key(hidUsage: Self.rightOption, isDown: false, modifiers: [])
        #expect(sent() == [down(0x37, .command), down(0x31, .command), up(0x31, .command), up(0x37)])
    }

    /// Option with Shift held as well goes back through the switcher: ⌘⇧Tab.
    @Test func optionShiftTabSendsCommandShiftTab() {
        let (input, sent) = session()
        input.key(hidUsage: Self.option, isDown: true, modifiers: .option)
        input.key(hidUsage: Self.shift, isDown: true, modifiers: [.option, .shift])
        input.key(hidUsage: Self.tab, isDown: true, modifiers: [.option, .shift])
        #expect(sent() == [down(0x38, .shift), down(0x37, [.command, .shift]), down(0x30, [.command, .shift])])
    }

    /// Option with any other key is Option: ⌥← still jumps a word, and Option alone is Option.
    @Test func optionWithAnyOtherKeyStaysOption() {
        let (input, sent) = session()
        input.key(hidUsage: Self.option, isDown: true, modifiers: .option)
        input.key(hidUsage: Self.leftArrow, isDown: true, modifiers: .option)
        input.key(hidUsage: Self.leftArrow, isDown: false, modifiers: .option)
        input.key(hidUsage: Self.option, isDown: false, modifiers: [])
        input.key(hidUsage: Self.option, isDown: true, modifiers: .option)
        input.key(hidUsage: Self.option, isDown: false, modifiers: [])
        #expect(sent() == [down(0x3A, .option), down(0x7B, .option), up(0x7B, .option), up(0x3A),
                           down(0x3A, .option), up(0x3A)])
    }

    /// While ⌘ is held for the switcher, a click goes with ⌘, not ⌥.
    @Test func pointerModifiersFollowTheCommandBeingHeld() {
        let (input, _) = session()
        #expect(input.keyboardModifiers(.option) == .option)
        input.key(hidUsage: Self.option, isDown: true, modifiers: .option)
        input.key(hidUsage: Self.tab, isDown: true, modifiers: .option)
        #expect(input.keyboardModifiers([.option, .shift]) == [.command, .shift])
        input.key(hidUsage: Self.option, isDown: false, modifiers: [])
        #expect(input.keyboardModifiers(.option) == .option)
    }

    /// A press iPadOS cancels (or something coming in front) lets ⌘ go on the Mac.
    @Test func aCancelledPressReleasesCommand() {
        let (input, sent) = session()
        input.key(hidUsage: Self.option, isDown: true, modifiers: .option)
        input.key(hidUsage: Self.tab, isDown: true, modifiers: .option)
        input.releaseRemappedKeys()
        #expect(sent().last == up(0x37))
        input.releaseRemappedKeys()
        #expect(sent().filter { $0.keyCode == 0x37 }.count == 2) // down once, up once
    }

    /// Turning the switch off mid-press lets ⌘ go too.
    @Test func turningTheSwitchOffReleasesCommand() {
        let (input, sent) = session()
        input.key(hidUsage: Self.option, isDown: true, modifiers: .option)
        input.key(hidUsage: Self.tab, isDown: true, modifiers: .option)
        input.keyRemap = .none
        #expect(sent().last == up(0x37))
    }

    /// On by default for a Mac, including one saved before the switch existed; never for a PC;
    /// turned off, Option+Tab goes as it is.
    @Test func onByDefaultAndOnlyForAMac() {
        #expect(SavedDevice(name: "Mac", host: "mac").keyRemap.optionTabSendsCommand)
        #expect(KeyRemap.forHost(.windows, commandSendsControl: nil, optionTabSendsCommand: true).optionTabSendsCommand == false)
        var mac = SavedDevice(name: "Mac", host: "mac")
        mac.optionTabSendsCommand = false
        #expect(mac.keyRemap.optionTabSendsCommand == false)
        let (input, sent) = session(on: false)
        input.key(hidUsage: Self.option, isDown: true, modifiers: .option)
        input.key(hidUsage: Self.tab, isDown: true, modifiers: .option)
        #expect(sent() == [down(0x3A, .option), down(0x30, .option)])
    }
}
