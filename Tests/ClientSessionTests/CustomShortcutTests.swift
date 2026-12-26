import Foundation
import Testing
import VantageCore
@testable import VantageClientLogic

/// Your own shortcuts: how they're stored and synced (a newer build's must never break this one's
/// list), which app keys show for which app, and their place on a saved control strip.
@MainActor struct CustomShortcutTests {
    private let safari = ShortcutScope.app(bundleID: "com.apple.Safari", name: "Safari")

    @Test func skydiveSendsTheLauncherChordForEachPlatform() throws {
        for platform in [HostPlatform.macOS, .windows] {
            let preset = try #require(CustomShortcut.suggestedPresets(for: platform).first { $0.name == "Skydive" })
            let saved = try JSONDecoder().decode(CustomShortcut.self, from: JSONEncoder().encode(preset))
            let input = InputController()
            var sent: [KeyEvent] = []
            input.send = { if case .keyEvent(let event) = $0 { sent.append(event) } }
            input.tapChord(keyCode: saved.keyCode, modifiers: saved.modifiers)
            let modifiers: KeyModifiers = platform == .windows ? .control : .command
            #expect(sent == [KeyEvent(keyCode: 0x31, isDown: true, modifiers: modifiers),
                             KeyEvent(keyCode: 0x31, isDown: false, modifiers: modifiers)])
        }
    }

    @Test func collapsedShortcutFlagIsOptional() throws {
        var shortcut = CustomShortcut.blank(for: .macOS)
        let legacy = try JSONEncoder().encode(shortcut)
        #expect(!String(decoding: legacy, as: UTF8.self).contains("keepWhenCollapsed"))
        #expect(try !JSONDecoder().decode(CustomShortcut.self, from: legacy).keepWhenCollapsed)
        shortcut.keepWhenCollapsed = true
        let saved = try JSONEncoder().encode(shortcut)
        #expect(try JSONDecoder().decode(CustomShortcut.self, from: saved) == shortcut)
    }

    @Test func encodesModifiersByNameAndRoundTrips() throws {
        let shortcut = CustomShortcut(name: "Reopen Tab", symbol: "arrow.uturn.backward", keyCode: 0x11,
                                      modifiers: [.shift, .command, .function], scope: safari)
        #expect(shortcut.modifiers == [.shift, .command]) // Fn is the host's to add
        let data = try JSONEncoder().encode(shortcut)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["modifiers"] as? [String] == ["shift", "command"])
        #expect(json["app"] as? String == "com.apple.Safari")
        #expect(try JSONDecoder().decode(CustomShortcut.self, from: data) == shortcut)

        let everywhere = CustomShortcut(name: "", keyCode: 0x03, modifiers: .shift)
        let plain = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(everywhere)) as? [String: Any])
        #expect(plain["app"] == nil && plain["symbol"] == nil)
    }

    /// A newer build may add fields, modifiers and whole entries this one can't read: the rest of
    /// the list still loads.
    @Test func aNewerBuildsListStillLoads() throws {
        let json = #"""
        [
          {"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Shift F","key":3,"modifiers":["shift","hyper"],"color":"plum"},
          {"id":"not a uuid","name":"Broken","key":3},
          {"id":"7F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Reload","key":15,"modifiers":["command"],"app":"com.apple.Safari","appName":"Safari","window":"front"},
          {"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Repeat","key":4}
        ]
        """#
        let list = try #require(LossyShortcutList.decode(Data(json.utf8)))
        #expect(list.map(\.name) == ["Shift F", "Reload"])
        #expect(list[0].modifiers == .shift && list[0].scope == .everyApp)
        #expect(list[1].scope == safari)
        #expect(LossyShortcutList.decode(Data("{}".utf8)) == nil)
    }

    @Test func notationFollowsEachSystem() {
        let shortcut = CustomShortcut(name: "", keyCode: 0x11, modifiers: [.command, .shift, .control, .option])
        #expect(shortcut.notation(for: .macOS) == "⌃⌥⇧⌘T")
        #expect(shortcut.notation(for: .windows) == "Ctrl+Alt+Shift+Win+T")
        #expect(shortcut.displayName(for: .macOS) == "⌃⌥⇧⌘T") // no name: the chord
        #expect(ShortcutNotation.text(keyCode: 0x7B, modifiers: .command, platform: .macOS) == "⌘←")
        #expect(ShortcutNotation.text(keyCode: 0x7B, modifiers: .command, platform: .windows) == "Win+Left")
        #expect(ShortcutNotation.spoken(keyCode: 0x03, modifiers: .shift, platform: .macOS) == "Shift F")
        // Every key the picker offers has its own code and names.
        #expect(Set(ShortcutKey.all.map(\.keyCode)).count == ShortcutKey.all.count)
    }

    /// The front app's built-in keys, then yours for it, then yours for every app; another app's
    /// never; a PC (no apps listed) only yours for every app.
    @Test func appKeysFollowTheFrontApp() {
        let forSafari = CustomShortcut(name: "Reader", keyCode: 0x0F, modifiers: [.shift, .command], scope: safari)
        let forMail = CustomShortcut(name: "Junk", keyCode: 0x26, modifiers: [.shift, .command],
                                     scope: .app(bundleID: "com.apple.mail", name: "Mail"))
        let everywhere = CustomShortcut(name: "Shift F", keyCode: 0x03, modifiers: .shift)
        let mine = [everywhere, forMail, forSafari]

        let inSafari = AppKeys.keys(frontBundleID: "com.apple.safari", platform: .macOS, shortcuts: mine)
        #expect(inSafari.prefix(6).map(\.name) == ["Back", "Forward", "Reload", "New Tab", "Close Tab", "Address Bar"])
        #expect(inSafari.dropFirst(6).map(\.name) == ["Reader", "Shift F"])
        #expect(inSafari.last?.shortcutID == everywhere.id && inSafari.first?.shortcutID == nil)

        let inPages = AppKeys.keys(frontBundleID: "com.apple.iWork.Pages", platform: .macOS, shortcuts: mine)
        #expect(inPages.map(\.name) == ["Shift F"])

        let onAPC = AppKeys.keys(frontBundleID: "com.apple.Safari", platform: .windows, shortcuts: mine)
        #expect(onAPC.map(\.name) == ["Shift F"])
    }

    /// The built-in sets are each app's own defaults; a typo in a key code would send the wrong key.
    @Test func browserKeysAreTheRealDefaults() throws {
        let keys = try #require(AppKeys.builtInSet(for: "com.google.Chrome")).keys
        let chords = keys.map { $0.notation(for: .macOS) }
        #expect(chords == ["⌘[", "⌘]", "⌘R", "⌘T", "⌘W", "⌘L"])
        for set in AppKeys.builtIn {
            #expect(!set.keys.isEmpty && Set(set.keys.map(\.id)).count == set.keys.count)
            for key in set.keys { #expect(ShortcutKey.key(for: key.keyCode) != nil, "\(set.name) \(key.name)") }
        }
    }

    @Test func libraryKeepsOrderAndTakesOnlyNewerRemoteLists() throws {
        let defaults = try #require(UserDefaults(suiteName: "CustomShortcutTests.\(UUID())"))
        let library = ShortcutLibrary(defaults: defaults)
        let first = CustomShortcut(name: "One", keyCode: 0x12, modifiers: .command)
        let second = CustomShortcut(name: "Two", keyCode: 0x13, modifiers: .command)
        var sent: [Date] = []
        library.onChange = { _, modified in sent.append(modified) }
        library.save(first)
        library.save(second)
        library.move(fromOffsets: [1], toOffset: 0)
        #expect(library.shortcuts.map(\.name) == ["Two", "One"])
        #expect(sent.count == 3)
        #expect(ShortcutLibrary(defaults: defaults).shortcuts.map(\.name) == ["Two", "One"]) // persisted

        let older = try JSONEncoder().encode([first])
        library.applyRemote(older, modified: .distantPast)
        #expect(library.shortcuts.count == 2)
        library.applyRemote(older, modified: .now.addingTimeInterval(60))
        #expect(library.shortcuts.map(\.name) == ["One"])
        library.delete(first.id)
        #expect(library.shortcuts.isEmpty)
    }

    // MARK: On the control strip

    @Test func aStripKeepsShortcutsBesideItsControls() throws {
        let id = try #require(UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF"))
        let layout = ControlStripLayout(entries: [.item(.escape), .shortcut(id), .item(.dictate)])
        #expect(layout.rawValue == #"["escape","shortcut:6F9619FF-8B86-D011-B42D-00C04FC964FF","dictate"]"#)
        #expect(ControlStripLayout(rawValue: layout.rawValue) == layout)
        #expect(layout.items == [.escape, .dictate])
        // A shortcut this device doesn't know (deleted elsewhere, not synced yet) is skipped, not removed.
        #expect(layout.visibleEntries(excluding: [], known: []) == [.item(.escape), .item(.dictate)])
        #expect(layout.visibleEntries(excluding: [], known: [id]) == layout.entries)
        let edited = layout.replacingVisible(with: [.item(.dictate), .item(.escape)]) { $0.shortcutID != nil }
        #expect(edited.entries == [.item(.dictate), .item(.escape), .shortcut(id)])
        // An older build drops the shortcut and keeps the rest.
        #expect(ControlStripLayout(rawItems: ["escape", "shortcut:nonsense", "dictate"]).items == [.escape, .dictate])
    }

    /// An iPhone's saved strip that was an untouched standard becomes the phone's shorter one; a
    /// customised strip (here with a shortcut on it) is kept; a computer's own untouched strip
    /// goes back to each device's default.
    @Test func savedStripsMoveToThePhoneStandardOnce() throws {
        let defaults = try #require(UserDefaults(suiteName: "CustomShortcutTests.\(UUID())"))
        let previous = ControlStripLayout.standardHistory[4]
        defaults.set(4, forKey: ControlStripLayout.standardVersionKey)
        defaults.set(previous.rawValue, forKey: ControlStripLayout.defaultsKey)
        var custom = ControlStripLayout(items: [.escape, .dictate])
        custom.add(.shortcut(UUID()))
        let perMac = ControlStripLayout.upgradeSavedLayouts(defaults: defaults, perMac: [previous, custom, nil], current: .phoneStandard)
        #expect(perMac == [nil, custom, nil])
        #expect(ControlStripLayout(rawValue: defaults.string(forKey: ControlStripLayout.defaultsKey)!) == .phoneStandard)

        // A custom default layout with a shortcut on it survives the same upgrade untouched.
        let other = try #require(UserDefaults(suiteName: "CustomShortcutTests.\(UUID())"))
        other.set(4, forKey: ControlStripLayout.standardVersionKey)
        other.set(custom.rawValue, forKey: ControlStripLayout.defaultsKey)
        _ = ControlStripLayout.upgradeSavedLayouts(defaults: other, perMac: [], current: .phoneStandard)
        #expect(ControlStripLayout(rawValue: other.string(forKey: ControlStripLayout.defaultsKey)!) == custom)
    }

    /// The picture slides up only as far as it must to keep the pointer above the keyboard, and
    /// never past its own bottom edge.
    @Test func thePictureFollowsThePointerAboveTheKeyboard() {
        let picture = CGRect(x: 0, y: 0, width: 874, height: 402)
        let visible = CGRect(x: 0, y: 0, width: 874, height: 150)
        #expect(PicturePan.offset(picture: picture, pointerY: 300, visible: nil, current: 0) == 0)
        #expect(PicturePan.offset(picture: picture, pointerY: 40, visible: visible, current: 0) == 0)
        let low = PicturePan.offset(picture: picture, pointerY: 380, visible: visible, current: 0)
        #expect(low == -252) // as far as the picture's bottom allows
        let middle = PicturePan.offset(picture: picture, pointerY: 200, visible: visible, current: 0)
        #expect(middle == -100 && 200 + middle == visible.maxY - 50)
        // Back up the picture, it follows down again.
        #expect(PicturePan.offset(picture: picture, pointerY: 20, visible: visible, current: low) == 0)
        // A picture that fits above the keyboard never moves.
        #expect(PicturePan.offset(picture: CGRect(x: 0, y: 62, width: 402, height: 251), pointerY: 300,
                                  visible: CGRect(x: 0, y: 62, width: 402, height: 400), current: -20) == 0)
    }
}
