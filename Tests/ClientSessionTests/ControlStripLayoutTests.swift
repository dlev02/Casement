import Foundation
import Testing
import VantageCore
@testable import VantageClientLogic

@MainActor struct ControlStripLayoutTests {
    @Test func standardIsCompactAndGrouped() {
        #expect(ControlStripLayout.standard.items == [
            .startMenu, .spotlight, .missionControl, .apps,
            .undo, .redo, .appKeys,
            .command,
            .dictate, .touchMode, .keyboard, .sendClipboard,
        ])
        #expect(ControlStripLayout.standard.hidden == [
            .control, .option, .shift,
            .escape, .tab, .leftArrow, .upArrow, .downArrow, .rightArrow,
            .applicationWindows, .showDesktop, .taskManager, .typePassword,
            .sendFile, .macAudio, .curtain, .disconnect, .siri, .selectText,
        ])
    }

    /// The phone's strip fits two rows upright; the panel, the Apps rail and App Keys carry the rest.
    @Test func phoneStandardIsShortAndLeavesDisconnectOff() {
        #expect(ControlStripLayout.phoneStandard.items.count + 2 <= 14) // + session button and collapse
        #expect(!ControlStripLayout.phoneStandard.contains(.disconnect))
        #expect(ControlStripLayout.phoneStandard.contains(.appKeys) && ControlStripLayout.phoneStandard.contains(.keyboard))
        #expect(StripItem.escape.keycapText(for: .macOS) == "esc" && StripItem.escape.keycapText(for: .windows) == "esc")
    }

    @Test func macStartsWithWhatAKeyboardCantDo() {
        #expect(ControlStripLayout.macStandard.items == [
            .startMenu, .spotlight, .missionControl, .applicationWindows, .showDesktop, .taskManager, .typePassword,
            .sendClipboard, .dictate,
        ])
        #expect(!ControlStripLayout.macStandard.contains(.keyboard))
    }

    @Test func controlsADeviceCantUseAreSkippedNotRemoved() {
        let fromIPad = ControlStripLayout(items: [.escape, .keyboard, .dictate, .disconnect])
        #expect(fromIPad.visibleItems(excluding: [.keyboard]) == [.escape, .dictate, .disconnect])
        #expect(!fromIPad.hiddenItems(excluding: [.keyboard]).contains(.keyboard))
        #expect(ControlStripLayout(items: [.escape]).hiddenItems(excluding: [.keyboard]).contains(.keyboard) == false)
        #expect(fromIPad.visibleItems(excluding: []) == fromIPad.items)
    }

    @Test func editingOnTheMacKeepsTheIPadsKeyboardInPlace() {
        let fromIPad = ControlStripLayout(items: [.escape, .keyboard, .dictate, .disconnect])
        // Reordered: Keyboard stays right after Escape, wherever Escape went.
        #expect(fromIPad.replacingVisible(with: [.dictate, .escape, .disconnect], unavailable: [.keyboard]).items
                == [.dictate, .escape, .keyboard, .disconnect])
        // Escape removed: Keyboard falls back to the control before it, here the start.
        #expect(fromIPad.replacingVisible(with: [.dictate, .disconnect], unavailable: [.keyboard]).items
                == [.keyboard, .dictate, .disconnect])
        // Added controls go where they were put, and nothing changes where nothing is hidden.
        #expect(fromIPad.replacingVisible(with: [.escape, .dictate, .disconnect, .tab], unavailable: [.keyboard]).items
                == [.escape, .keyboard, .dictate, .disconnect, .tab])
        #expect(fromIPad.replacingVisible(with: [.tab], unavailable: []).items == [.tab])
        // Leading and consecutive hidden controls keep their order.
        let leading = ControlStripLayout(items: [.keyboard, .shift, .escape])
        #expect(leading.replacingVisible(with: [.escape], unavailable: [.keyboard, .shift]).items == [.keyboard, .shift, .escape])
    }

    @Test func everyItemDescribesItself() {
        for item in StripItem.allCases {
            #expect(!item.label.isEmpty && !item.symbol.isEmpty && !item.detail.isEmpty)
        }
        #expect(StripItem.spotlight.detail.hasPrefix("⌘ Space") && StripItem.spotlight.detail.contains("Raycast"))
        #expect(StripItem.disconnect.category == .actions)
        #expect(StripItem.macAudio.label == "Mac Audio" && StripItem.macAudio.category == .actions)
        #expect(StripItem.sendFile.label == "Send Files" && StripItem.sendFile.symbol == "arrow.up.doc")
        #expect(StripItem.sendFile.category == .actions)
    }

    /// A PC sends its sound too, so its strip keeps the audio toggle (named for the PC); a host
    /// without audio dims it from `HostCapabilities.audio` instead. The apps list stays Mac-only;
    /// Type Password is on a PC's strip too (its saved PIN or password).
    @Test func audioIsOfferedForEveryHost() {
        #expect(!StripItem.unavailable(on: .windows).contains(.macAudio))
        #expect(!StripItem.unavailable(on: .macOS).contains(.macAudio))
        #expect(StripItem.unavailable(on: .windows).contains(.apps))
        #expect(ControlStripLayout(items: [.macAudio, .typePassword, .apps]).visibleItems(excluding: StripItem.unavailable(on: .windows)) == [.macAudio, .typePassword])
        #expect(StripItem.macAudio.label(for: .windows) == "PC Audio")
        #expect(StripItem.macAudio.label(for: .macOS) == "Mac Audio")
        #expect(StripItem.macAudio.detail(for: .windows).hasPrefix("Hear the PC's sound on "))
        #expect(StripItem.macAudio.detail(for: .macOS).hasPrefix("Hear the Mac's sound on "))
        #expect(!StripItem.macAudio.detail.contains("Macs only"))
    }

    @Test func undoAndRedoMapPerHostPlatform() {
        #expect(HostShortcut.forItem(.undo, on: .macOS)?.chord == "⌘ Z")
        #expect(HostShortcut.forItem(.redo, on: .macOS)?.chord == "⇧⌘ Z")
        #expect(HostShortcut.forItem(.undo, on: .windows)?.chord == "Ctrl Z")
        #expect(HostShortcut.forItem(.redo, on: .windows)?.chord == "Ctrl Y")
        #expect(StripItem.undo.category == .shortcuts && StripItem.redo.category == .shortcuts)
    }

    @Test func addAppendsOnceAndRemoveHides() {
        var layout = ControlStripLayout.standard
        layout.add(.showDesktop)
        layout.add(.showDesktop)
        #expect(layout.items.last == .showDesktop)
        #expect(layout.items.filter { $0 == .showDesktop }.count == 1)
        layout.remove(.command)
        #expect(!layout.contains(.command))
        #expect(layout.hidden.contains(.command))
        #expect(Set(layout.items).union(layout.hidden) == Set(StripItem.allCases))
    }

    @Test func moveMatchesListOnMove() {
        var layout = ControlStripLayout(items: [.escape, .tab, .dictate, .keyboard])
        // Drag Escape below Dictate: List passes the destination as an index before the move.
        layout.move(fromOffsets: [0], toOffset: 3)
        #expect(layout.items == [.tab, .dictate, .escape, .keyboard])
        layout.move(fromOffsets: [3], toOffset: 0)
        #expect(layout.items == [.keyboard, .tab, .dictate, .escape])
        layout.move(fromOffsets: [0, 1], toOffset: 4)
        #expect(layout.items == [.dictate, .escape, .keyboard, .tab])
    }

    @Test func stepMovesStopAtTheEnds() {
        var layout = ControlStripLayout(items: [.escape, .tab, .dictate])
        layout.move(.escape, by: -1)
        #expect(layout.items == [.escape, .tab, .dictate])
        layout.move(.escape, by: 1)
        #expect(layout.items == [.tab, .escape, .dictate])
        layout.move(.dictate, by: 1)
        #expect(layout.items == [.tab, .escape, .dictate])
    }

    @Test func decodingDropsUnknownControlsAndRepeats() throws {
        let json = Data(#"["escape","holoDeck","tab","escape","teleport","disconnect"]"#.utf8)
        let layout = try JSONDecoder().decode(ControlStripLayout.self, from: json)
        #expect(layout.items == [.escape, .tab, .disconnect])
        #expect(ControlStripLayout(items: [.tab, .tab, .shift]).items == [.tab, .shift])
    }

    @Test func encodesAsAPlainArray() throws {
        let data = try JSONEncoder().encode(ControlStripLayout(items: [.escape, .disconnect]))
        #expect(String(decoding: data, as: UTF8.self) == #"["escape","disconnect"]"#)
    }

    @Test func rawValueRoundTripsForAppStorage() {
        let layout = ControlStripLayout(items: [.dictate, .spotlight, .shift])
        #expect(ControlStripLayout(rawValue: layout.rawValue) == layout)
        #expect(ControlStripLayout(rawValue: ControlStripLayout.standard.rawValue) == .standard)
        #expect(ControlStripLayout(rawValue: "not json") == nil)
        #expect(ControlStripLayout(rawValue: #"["escape","someday"]"#)?.items == [.escape])
    }

    @Test func savedDeviceWithoutLayoutDecodesAndRoundTrips() throws {
        let old = Data(#"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Studio Mac","host":"studio.ts.net","port":47820,"os":"macOS","connectionCount":3,"naturalScroll":true}"#.utf8)
        var device = try JSONDecoder().decode(SavedDevice.self, from: old)
        #expect(device.controlStrip == nil)
        #expect(device.playMacAudio == nil)
        device.controlStrip = ControlStripLayout(items: [.escape, .disconnect])
        device.playMacAudio = true
        let again = try JSONDecoder().decode(SavedDevice.self, from: JSONEncoder().encode(device))
        #expect(again.controlStrip?.items == [.escape, .disconnect])
        #expect(again.playMacAudio == true)
    }

    @Test func layoutsSavedAsTheOldStandardPickUpMacAudioOnce() throws {
        let defaults = try #require(UserDefaults(suiteName: "ControlStripLayoutTests.\(UUID())"))
        let old = ControlStripLayout.standardHistory[0]
        #expect(!old.contains(.macAudio) && ControlStripLayout.standardHistory.last == .standard)
        defaults.set(old.rawValue, forKey: ControlStripLayout.defaultsKey)
        let custom = ControlStripLayout(items: [.escape, .disconnect])
        let perMac = ControlStripLayout.upgradeSavedLayouts(defaults: defaults, perMac: [old, custom, nil])
        #expect(perMac == [nil, custom, nil])
        #expect(ControlStripLayout(rawValue: defaults.string(forKey: ControlStripLayout.defaultsKey)!) == .standard)

        // Only once: someone who then removes Mac Audio (back to the old list) keeps that choice.
        defaults.set(old.rawValue, forKey: ControlStripLayout.defaultsKey)
        #expect(ControlStripLayout.upgradeSavedLayouts(defaults: defaults, perMac: [old]) == [old])
        #expect(ControlStripLayout(rawValue: defaults.string(forKey: ControlStripLayout.defaultsKey)!) == old)
    }

    /// Someone who got the Mac Audio standard (and saved it from the editor) picks up Send
    /// File the same way, once.
    @Test func layoutsSavedAsTheMacAudioStandardPickUpSendFileOnce() throws {
        let defaults = try #require(UserDefaults(suiteName: "ControlStripLayoutTests.\(UUID())"))
        #expect(ControlStripLayout.standardHistory.count == 7)
        let macAudioStandard = ControlStripLayout.standardHistory[1]
        #expect(macAudioStandard.contains(.macAudio) && !macAudioStandard.contains(.sendFile))
        defaults.set(1, forKey: ControlStripLayout.standardVersionKey)
        defaults.set(macAudioStandard.rawValue, forKey: ControlStripLayout.defaultsKey)
        let perMac = ControlStripLayout.upgradeSavedLayouts(defaults: defaults, perMac: [macAudioStandard, ControlStripLayout.standardHistory[0]])
        // Version 1 had already moved the oldest standard; a layout still equal to it was chosen.
        #expect(perMac == [nil, ControlStripLayout.standardHistory[0]])
        #expect(ControlStripLayout(rawValue: defaults.string(forKey: ControlStripLayout.defaultsKey)!) == .standard)
        #expect(defaults.integer(forKey: ControlStripLayout.standardVersionKey) == 6)
    }

    /// Someone on the previous 22-control standard upgrades once to the compact grouped standard.
    @Test func layoutsSavedAsThePreviousStandardPickUpAppsOnce() throws {
        let defaults = try #require(UserDefaults(suiteName: "ControlStripLayoutTests.\(UUID())"))
        let previous = ControlStripLayout.standardHistory[5]
        #expect(previous.contains(.disconnect) && !ControlStripLayout.standard.contains(.disconnect))
        #expect(ControlStripLayout.standard.contains(.apps) && ControlStripLayout.standard.contains(.undo))
        defaults.set(5, forKey: ControlStripLayout.standardVersionKey)
        defaults.set(previous.rawValue, forKey: ControlStripLayout.defaultsKey)
        #expect(ControlStripLayout.upgradeSavedLayouts(defaults: defaults, perMac: [previous]) == [nil])
        #expect(ControlStripLayout(rawValue: defaults.string(forKey: ControlStripLayout.defaultsKey)!) == .standard)
        #expect(!ControlStripLayout.standard.visibleItems(excluding: [.keyboard, .apps]).contains(.apps))
        #expect(StripItem.unavailable(on: .windows).contains(.apps))
    }

    // MARK: Wrapping

    private func widths(_ rows: [[StripItem]]) -> [Int] { rows.map(\.count) }

    @Test func rowsSplitOnlyWhereTheCategoryChanges() {
        let items = ControlStripLayout.standard.items
        let rows = ControlStripLayout.rows(items, count: 3) { $0.category }
        #expect(rows.flatMap { $0 } == items)
        #expect(widths(rows) == [4, 4, 4]) // navigation | shortcuts + command | actions
        for row in rows.dropFirst() {
            let before = items[items.firstIndex(of: row[0])! - 1]
            #expect(before.category != row[0].category)
        }
    }

    @Test func twoRowsAreAsEvenAsTheGroupsAllow() {
        let rows = ControlStripLayout.rows(ControlStripLayout.standard.items, count: 2) { $0.category }
        #expect(widths(rows) == [7, 5])
    }

    @Test func oneRowAndTooFewControlsStayTogether() {
        #expect(ControlStripLayout.rows([StripItem.escape, .tab], count: 1) { $0.category } == [[.escape, .tab]])
        #expect(ControlStripLayout.rows([StripItem.escape], count: 3) { $0.category } == [[.escape]])
        #expect(ControlStripLayout.rows([StripItem](), count: 2) { $0.category }.isEmpty)
    }

    @Test func oneGroupSplitsAnywhereWhenItMust() {
        let keys: [StripItem] = [.escape, .tab, .leftArrow, .upArrow, .downArrow, .rightArrow]
        #expect(widths(ControlStripLayout.rows(keys, count: 2) { $0.category }) == [3, 3])
    }

    // MARK: Vertical

    private enum Slot: Hashable { case item(StripItem), menu, collapse }
    private let metrics = ControlStripLayout.ColumnMetrics(button: 44)

    private func category(_ slot: Slot) -> StripItem.Category {
        if case .item(let item) = slot { item.category } else { .actions }
    }

    private func columns(_ layout: ControlStripLayout, _ dock: ToolbarDock, height: CGFloat) -> [[Slot]] {
        ControlStripLayout.columns(layout.items.map(Slot.item), fixed: [.menu, .collapse], dock: dock,
                                   maxLength: height, metrics: metrics, category: category)
    }

    /// 6.3-inch iPhone: 754 pt between the margins upright, 357 sideways. iPad 11-inch sideways: 754.
    @Test(arguments: ToolbarDock.allCases)
    func verticalStripKeepsOrderAndCollapseInItsCorner(dock: ToolbarDock) throws {
        for (layout, height, count) in [(ControlStripLayout.phoneStandard, 754.0, 1), (.phoneStandard, 357, 2), (.standard, 754, 1),
                                        (ControlStripLayout(items: StripItem.allCases), 754, 3)] {
            let columns = columns(layout, dock, height: height)
            #expect(columns.count == count)
            #expect(columns.allSatisfy { metrics.length(of: $0, category: category) <= height })
            // Collapse is the end of the column on the docked edge, in the corner itself.
            let edge = try #require(dock.isLeading ? columns.first : columns.last)
            #expect((dock.isTop ? edge.first : edge.last) == .collapse)
            // Read from the column the strip starts in, the controls are in their saved order.
            let reading = dock.isTop == dock.isLeading ? columns : columns.reversed()
            #expect(reading.flatMap { $0 }.filter { $0 != .menu && $0 != .collapse } == layout.items.map(Slot.item))
        }
    }

    @Test func verticalStripAddsAColumnOnlyWhenOneOverflows() {
        let all = columns(.phoneStandard, .bottomRight, height: .infinity)
        let exact = metrics.length(of: all[0], category: category)
        let expected: CGFloat = 644 // 13 buttons of 44 in five pills: 8 inside each, 8 between
        #expect(exact == expected)
        #expect(columns(.phoneStandard, .bottomRight, height: exact).count == 1)
        #expect(columns(.phoneStandard, .bottomRight, height: exact - 1).count == 2)
        // No height at all still ends, one button to a column.
        #expect(columns(.phoneStandard, .bottomRight, height: 0).count == 13)
    }

    @Test func stripLayoutDefaultsByHowThePhoneIsHeldAndSurvivesARelaunch() throws {
        #expect(StripOrientation.automatic(isUprightPhone: true) == .vertical)
        #expect(StripOrientation.automatic(isUprightPhone: false) == .horizontal)
        let defaults = try #require(UserDefaults(suiteName: "ControlStripLayoutTests.\(UUID())"))
        #expect(defaults.string(forKey: StripOrientation.defaultsKey).flatMap(StripOrientation.init) == nil)
        for choice in StripOrientation.allCases {
            defaults.set(choice.rawValue, forKey: StripOrientation.defaultsKey)
            #expect(defaults.string(forKey: StripOrientation.defaultsKey).flatMap(StripOrientation.init) == choice)
        }
        #expect(StripOrientation.vertical.rawValue == "vertical" && StripOrientation.defaultsKey == "vantage.toolbarOrientation")
    }

    @Test func cardsStandBesideAVerticalStripOnlyWhereTheyFit() {
        func orientation(width: CGFloat, columns: Int, cards: Bool = true, large: Bool = false) -> StripOrientation {
            SessionChromeLayout.stripOrientation(chosen: .vertical, areaWidth: width, verticalStripWidth: metrics.width(columns: columns),
                                                 hasCards: cards, isAccessibilitySize: large)
        }
        #expect(orientation(width: 378, columns: 1) == .vertical) // 402 pt iPhone: 314 for the card
        #expect(orientation(width: 378, columns: 1, large: true) == .horizontal)
        #expect(orientation(width: 351, columns: 2) == .horizontal) // 375 pt iPhone, two columns
        #expect(orientation(width: 351, columns: 2, cards: false) == .vertical)
        #expect(orientation(width: 800, columns: 2, large: true) == .vertical) // sideways
    }
}
