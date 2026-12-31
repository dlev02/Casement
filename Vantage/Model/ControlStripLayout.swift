import Foundation
import VantageCore
#if canImport(UIKit)
import UIKit
#endif

/// One control the session strip can show. Everything the editor, storage, and sync need to know
/// about a control lives here, so a new case only needs its rows below and a button in
/// `ControlStrip`. The session menu and the collapse button aren't items: they're always there,
/// always last.
///
/// The shortcut controls are slots, not chords: Spotlight is ⌘Space on a Mac and Search (Win S)
/// on a PC, and so on (`HostShortcut.forItem`), so one saved layout suits both. `label(for:)`,
/// `symbol(for:)` and `detail(for:)` name a control for the host at hand; the plain `label`,
/// `symbol` and `detail` describe it for any host (the default layout's editor).
nonisolated enum StripItem: String, Codable, CaseIterable, Identifiable, Sendable {
    case control, option, command, shift
    case escape, tab, leftArrow, upArrow, downArrow, rightArrow
    case startMenu, spotlight, missionControl, applicationWindows, showDesktop, taskManager, undo, redo, typePassword, sendClipboard
    case sendFile, macAudio, curtain, dictate, keyboard, disconnect
    case apps
    /// The front app's own keys and your shortcuts for it (`AppKeys`), in a row by the strip.
    case appKeys
    /// Starts Siri on a Mac (`HostCommand.openSiri`); in the editor's list, not the standard strip.
    case siri
    /// Switches between Trackpad and Direct Touch in one tap; on the iPad's standard strip and
    /// available in the editor (the session panel has the same switch).
    case touchMode
    /// Freezes the picture with Live Text over it, to select and copy its text on this device
    /// (`ScreenSessionModel.beginSelectText`); in the editor's list, not the standard strip.
    case selectText

    /// Groups the strip separates into their own floating glass pills, and the editor tints alike.
    enum Category: String, CaseIterable, Sendable {
        case modifiers, keys, navigation, shortcuts, actions
    }

    var id: String { rawValue }

    var label: String { label(for: nil) }
    var symbol: String { symbol(for: nil) }
    var detail: String { detail(for: nil) }

    /// The control's name on this host; nil describes it for any host.
    func label(for platform: HostPlatform?) -> String {
        if platform == .windows {
            switch self {
            case .control: return "Ctrl"
            case .option: return "Alt"
            case .command: return "Windows Key"
            case .macAudio: return "PC Audio"
            default: if let shortcut = HostShortcut.forItem(self, on: .windows) { return shortcut.label }
            }
        }
        return macLabel
    }

    private var macLabel: String {
        switch self {
        case .control: "Control"
        case .option: "Option"
        case .command: "Command"
        case .shift: "Shift"
        case .escape: "Escape"
        case .tab: "Tab"
        case .leftArrow: "Left Arrow"
        case .upArrow: "Up Arrow"
        case .downArrow: "Down Arrow"
        case .rightArrow: "Right Arrow"
        case .startMenu: "Start"
        case .taskManager: "Task Manager"
        case .spotlight: "Spotlight"
        case .missionControl: "Mission Control"
        case .applicationWindows: "Application Windows"
        case .showDesktop: "Show Desktop"
        case .undo: "Undo"
        case .redo: "Redo"
        case .typePassword: "Type Password"
        case .sendClipboard: "Clipboard"
        case .sendFile: "Send Files"
        case .macAudio: "Mac Audio"
        case .curtain: "Curtain"
        case .dictate: "Dictate"
        case .keyboard: "Keyboard"
        case .disconnect: "Disconnect"
        case .apps: "Apps"
        case .appKeys: "App Keys"
        case .siri: "Siri"
        case .touchMode: "Touch Mode"
        case .selectText: "Select Text"
        }
    }

    /// The glyph on the strip and in the editor. A PC's Ctrl, Alt and Windows keys show as words
    /// instead (`keycapText(for:)`).
    func symbol(for platform: HostPlatform?) -> String {
        switch self {
        case .control: "control"
        case .option: "option"
        case .command: "command"
        case .shift: "shift"
        case .escape: "escape"
        case .tab: "arrow.right.to.line"
        // Arrows, not chevrons: a chevron up is the Control key's glyph, and a chevron to the
        // side is the strip's collapse button.
        case .leftArrow: "arrow.left"
        case .upArrow: "arrow.up"
        case .downArrow: "arrow.down"
        case .rightArrow: "arrow.right"
        case .startMenu: HostShortcut.start.symbol
        case .taskManager: HostShortcut.taskManager.symbol
        case .spotlight: "magnifyingglass"
        case .missionControl: "rectangle.3.group"
        case .applicationWindows: "rectangle.on.rectangle"
        case .showDesktop: "menubar.dock.rectangle"
        case .undo: "arrow.uturn.backward"
        case .redo: "arrow.uturn.forward"
        case .typePassword: "key.radiowaves.forward"
        case .sendClipboard: "doc.on.clipboard"
        case .sendFile: "arrow.up.doc"
        case .macAudio: "speaker.wave.2" // `.fill` while on
        case .curtain: "curtains.open" // `curtains.closed` while on
        case .dictate: "mic"
        case .keyboard: "keyboard"
        case .disconnect: "xmark.circle"
        case .apps: "square.stack.3d.up" // the strip draws the front apps' icons instead
        // The strip draws the front app's icon with ⌘ on it; a PC has no ⌘ key.
        case .appKeys: platform == .windows ? "star.square" : "command.square"
        case .siri: "siri"
        case .touchMode: "rectangle.and.hand.point.up.left" // the current mode's symbol on the strip
        case .selectText: "text.viewfinder"
        }
    }

    /// A PC's modifier keys as keycap words ("ctrl", "alt", "win"), since SF Symbols has no
    /// glyph for them, and Escape as "esc" everywhere (its symbol reads as a refresh arrow); nil
    /// where the symbol says it.
    func keycapText(for platform: HostPlatform?) -> String? {
        if self == .escape { return "esc" }
        guard platform == .windows else { return nil }
        switch self {
        case .control: return "ctrl"
        case .option: return "alt"
        case .command: return "win"
        default: return nil
        }
    }

    /// One line under the name in the editor: the chord it sends, or what it does.
    func detail(for platform: HostPlatform?) -> String {
        let host = platform == nil ? "the computer" : HostNoun(platform).the
        switch (self, platform) {
        case (.control, .windows?): return "Holds Ctrl for the next key"
        case (.option, .windows?): return "Holds Alt for the next key"
        case (.command, .windows?): return "Holds the Windows key for the next key"
        case (.control, nil): return "Holds ⌃ for the next key (Ctrl on a PC)"
        case (.option, nil): return "Holds ⌥ for the next key (Alt on a PC)"
        case (.command, nil): return "Holds ⌘ for the next key (the Windows key on a PC)"
        case (.startMenu, _): return platform == nil ? "Windows key: opens Start. PCs only" : "Windows key: opens Start"
        case (.taskManager, _): return platform == nil ? "Ctrl Shift Esc. PCs only" : "Ctrl Shift Esc"
        case (.spotlight, .windows?), (.missionControl, .windows?), (.applicationWindows, .windows?), (.showDesktop, .windows?),
             (.undo, .windows?), (.redo, .windows?):
            return HostShortcut.forItem(self, on: .windows)?.chord ?? ""
        case (.spotlight, nil): return "⌘ Space: Spotlight, or whatever you've set there, like Raycast. Search (Win S) on a PC"
        case (.missionControl, nil): return "⌃ ↑. Task View (Win Tab) on a PC"
        case (.applicationWindows, nil): return "⌃ ↓. Switch Apps (Alt Tab) on a PC"
        case (.showDesktop, nil): return "F11. Win D on a PC"
        case (.undo, nil): return "⌘ Z. Ctrl Z on a PC"
        case (.redo, nil): return "⇧⌘ Z. Ctrl Y on a PC"
        case (.typePassword, nil): return "Types the computer's saved password"
        case (.apps, nil): return "The apps open on the Mac, to bring one forward. Macs only"
        case (.appKeys, nil): return "Shortcuts for the app in front, and your own"
        case (.appKeys, .windows?): return "Your own shortcuts"
        case (.siri, nil): return "Starts Siri on the Mac. Macs only"
        case (.siri, _): return "Starts Siri on \(host)"
        case (.macAudio, nil): return "Hear the computer's sound on \(LocalDevice.this)"
        case (.macAudio, _): return "Hear \(host)'s sound on \(LocalDevice.this)"
        case (.curtain, nil): return "Blacks out the computer's own screen while you work"
        case (.curtain, _): return "Blacks out \(host)'s own screen while you work"
        case (.sendClipboard, _): return "Paste from \(host) or \(LocalDevice.this)"
        case (.sendFile, _): return "Sends files from \(LocalDevice.this) to \(host)"
        default: return macDetail
        }
    }

    private var macDetail: String {
        switch self {
        case .control: "Holds ⌃ for the next key"
        case .option: "Holds ⌥ for the next key"
        case .command: "Holds ⌘ for the next key"
        case .shift: "Holds ⇧ for the next key"
        case .escape: "Esc key"
        case .tab: "Tab key"
        case .leftArrow: "← key"
        case .upArrow: "↑ key"
        case .downArrow: "↓ key"
        case .rightArrow: "→ key"
        case .startMenu: "Windows key"
        case .taskManager: "Ctrl Shift Esc"
        case .spotlight: "⌘ Space: Spotlight, or whatever you've set there, like Raycast"
        case .missionControl: "⌃ ↑"
        case .applicationWindows: "⌃ ↓"
        case .showDesktop: "F11"
        case .undo: "⌘ Z"
        case .redo: "⇧⌘ Z"
        case .typePassword: "Types the saved password"
        case .sendClipboard: "Paste from the Mac or \(LocalDevice.this)"
        case .sendFile: "Sends files from \(LocalDevice.this) to the Mac"
        case .macAudio: "Hear the Mac's sound on \(LocalDevice.this)"
        case .curtain: "Blacks out the Mac's own screen while you work"
        case .dictate: "Hold to talk, or \(LocalDevice.tap) to start and stop"
        case .keyboard: "Shows the on-screen keyboard"
        case .disconnect: "Ends the session right away"
        case .apps: "The apps open on the Mac, to bring one forward"
        case .appKeys: "Shortcuts for the app in front, and your own"
        case .siri: "Starts Siri on the Mac"
        case .touchMode: "Switches between Trackpad and Direct Touch"
        case .selectText: "Freezes the picture to select and copy its text"
        }
    }

    var category: Category {
        switch self {
        case .control, .option, .command, .shift: .modifiers
        case .escape, .tab, .leftArrow, .upArrow, .downArrow, .rightArrow: .keys
        case .startMenu, .spotlight, .missionControl, .applicationWindows, .showDesktop, .taskManager, .apps, .siri: .navigation
        case .undo, .redo, .appKeys, .typePassword: .shortcuts
        case .dictate, .touchMode, .keyboard, .sendClipboard, .sendFile, .macAudio, .curtain, .disconnect, .selectText: .actions
        }
    }

    /// One-shot actions that leave the strip behind (opening a launcher, switching the desktop
    /// view, sending a file, clipboard or password): on compact screens an expanded strip
    /// collapses after them so it isn't left covering what just opened. Repeatable keys,
    /// modifiers, toggles and sub-panels stay open.
    var collapsesStrip: Bool {
        switch self {
        case .spotlight, .startMenu, .missionControl, .applicationWindows, .showDesktop,
             .taskManager, .siri, .typePassword, .sendClipboard, .sendFile:
            true
        default:
            false
        }
    }

    /// Controls this device can't use, so neither the strip nor the editor shows them: a Mac
    /// types on its own keyboard, so it has no on-screen one to show. The Apps rail is for a
    /// phone or iPad's small view of the computer; a Mac or Vision Pro window has the Dock. A
    /// Mac's pointer and a Vision Pro's look and pinch always point straight at the picture, so
    /// there's no touch mode to switch. On a Mac the person has their own Mac's tools for text in
    /// a window, so Select Text is for iPhone, iPad and Vision Pro.
    static var unavailableHere: Set<StripItem> {
        #if os(macOS)
        [.keyboard, .apps, .appKeys, .touchMode, .selectText]
        #elseif os(visionOS)
        [.apps, .appKeys, .touchMode]
        #else
        []
        #endif
    }

    /// `unavailableHere` plus what the host can't use: Start and Task Manager are for a PC, the
    /// apps list and Siri for a Mac. Audio isn't decided here: a host that doesn't advertise
    /// it (`HostCapabilities.audio`) keeps the button, dimmed with the reason. Nil (the default
    /// layout's editor, before any host is known) leaves them all in.
    static func unavailable(on platform: HostPlatform?) -> Set<StripItem> {
        switch platform {
        case nil: unavailableHere
        case .windows?: unavailableHere.union([.apps, .siri])
        default: unavailableHere.union([.startMenu, .taskManager])
        }
    }
}

/// One place on the strip: a control, or one of your own shortcuts (`CustomShortcut`, by id).
/// Stored as the control's raw value, or `shortcut:` and the shortcut's id; an older build doesn't
/// know the second kind and drops it, as it drops any control it doesn't know.
nonisolated enum StripEntry: Hashable, Sendable, Identifiable {
    case item(StripItem)
    case shortcut(UUID)

    static let shortcutPrefix = "shortcut:"

    init?(rawValue: String) {
        if rawValue.hasPrefix(Self.shortcutPrefix) {
            guard let id = UUID(uuidString: String(rawValue.dropFirst(Self.shortcutPrefix.count))) else { return nil }
            self = .shortcut(id)
        } else if let item = StripItem(rawValue: rawValue) {
            self = .item(item)
        } else {
            return nil
        }
    }

    var rawValue: String {
        switch self {
        case .item(let item): item.rawValue
        case .shortcut(let id): Self.shortcutPrefix + id.uuidString
        }
    }

    var id: String { rawValue }

    var item: StripItem? {
        if case .item(let item) = self { item } else { nil }
    }

    var shortcutID: UUID? {
        if case .shortcut(let id) = self { id } else { nil }
    }

    /// Your shortcuts group with the strip's shortcuts.
    var category: StripItem.Category { item?.category ?? .shortcuts }
}

/// Which controls the session strip shows, in order. Stored as the global default
/// (`vantage.controlStrip`) and optionally per Mac (`SavedDevice.controlStrip`), which syncs with
/// the device list.
///
/// Encodes as a plain array of raw values. Decoding drops values this build doesn't know and
/// repeats, so a layout saved by a newer build (with controls added since) still loads here.
nonisolated struct ControlStripLayout: Hashable, Sendable {
    private(set) var entries: [StripEntry]

    /// The controls, without your shortcuts.
    var items: [StripItem] { entries.compactMap(\.item) }

    init(entries: [StripEntry]) {
        var seen = Set<StripEntry>()
        self.entries = entries.filter { seen.insert($0).inserted }
    }

    init(items: [StripItem]) {
        self.init(entries: items.map(StripEntry.item))
    }

    /// Unknown raw values (from a newer build) and repeats are dropped.
    init(rawItems: [String]) {
        self.init(entries: rawItems.compactMap(StripEntry.init(rawValue:)))
    }

    /// Where `@AppStorage` keeps the default layout (Settings → Controls).
    static let defaultsKey = "vantage.controlStrip"

    /// What the strip shows on an iPad until someone customizes it: four compact floating pills —
    /// navigation, Undo/Redo + App Keys, ⌘, and input/session controls. Less frequent keys and
    /// actions (arrows, Type Password, Send Files, Mac Audio, Disconnect) stay in the session
    /// panel and Customize Control Strip. Start shows only for a PC, Apps only for a Mac.
    static let standard = ControlStripLayout(items: [
        .startMenu, .spotlight, .missionControl, .apps,
        .undo, .redo, .appKeys,
        .command,
        .dictate, .touchMode, .keyboard, .sendClipboard,
    ])

    /// What the strip shows on an iPhone until someone customizes it: two rows held upright,
    /// one sideways. The session panel has the rest (sound, Curtain, files, Type Password,
    /// Disconnect), the Apps rail the apps, and App Keys the front app's shortcuts and your own;
    /// the arrows are on the keyboard's row. Disconnect stays off the strip, out of the thumb's way.
    static let phoneStandard = ControlStripLayout(items: [
        .control, .option, .command, .shift,
        .escape, .tab,
        .spotlight, .apps,
        .appKeys,
        .dictate, .keyboard,
    ])

    /// Earlier iPhone standard layouts that move forward to `phoneStandard` on upgrade.
    static let earlierPhoneStandards: [ControlStripLayout] = [
        ControlStripLayout(items: [
            .control, .option, .command, .shift,
            .escape, .tab,
            .spotlight, .appKeys,
            .apps, .dictate, .keyboard,
        ]),
    ]

    /// What the strip shows on a Mac until someone customizes it. The Mac has a keyboard (and
    /// the menu bar and ⌃⌥⌘ shortcuts), so it starts with only what a keyboard can't easily do.
    static let macStandard = ControlStripLayout(items: [
        .startMenu, .spotlight, .missionControl, .applicationWindows, .showDesktop, .taskManager, .typePassword,
        .sendClipboard, .dictate,
    ])

    /// Every Mac-client standard that has shipped, oldest first; the last is `macStandard`.
    static let macStandardHistory: [ControlStripLayout] = [
        ControlStripLayout(items: [
            .spotlight, .missionControl, .applicationWindows, .showDesktop, .typePassword, .sendClipboard,
            .dictate,
        ]),
        macStandard, // + Start, Task Manager
    ]

    /// The standard layout for the device this runs on.
    @MainActor static var platformStandard: ControlStripLayout {
        #if os(macOS)
        macStandard
        #elseif os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone ? phoneStandard : standard
        #else
        standard
        #endif
    }

    /// What a saved layout that was an untouched iPad or iPhone standard becomes here: the
    /// iPhone's own standard on an iPhone, the iPad's elsewhere (the Mac's own history moves to
    /// `macStandard` separately).
    @MainActor static var upgradeTarget: ControlStripLayout {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone ? phoneStandard : standard
        #else
        standard
        #endif
    }

    /// Every standard layout that has shipped, oldest first; the last is `standard`. Append the
    /// new standard here whenever a control joins it. A saved layout that matches any of them
    /// moves to this device's own standard (`phoneStandard` on an iPhone).
    static let standardHistory: [ControlStripLayout] = [
        ControlStripLayout(items: [
            .control, .option, .command, .shift,
            .escape, .tab, .leftArrow, .upArrow, .downArrow, .rightArrow,
            .spotlight, .missionControl, .typePassword,
            .dictate, .keyboard, .disconnect,
        ]),
        ControlStripLayout(items: [ // + Mac Audio
            .control, .option, .command, .shift,
            .escape, .tab, .leftArrow, .upArrow, .downArrow, .rightArrow,
            .spotlight, .missionControl, .typePassword,
            .macAudio, .dictate, .keyboard, .disconnect,
        ]),
        ControlStripLayout(items: [ // + Send File
            .control, .option, .command, .shift,
            .escape, .tab, .leftArrow, .upArrow, .downArrow, .rightArrow,
            .spotlight, .missionControl, .typePassword,
            .sendFile, .macAudio, .dictate, .keyboard, .disconnect,
        ]),
        ControlStripLayout(items: [ // + Start, Task Manager (PCs)
            .control, .option, .command, .shift,
            .escape, .tab, .leftArrow, .upArrow, .downArrow, .rightArrow,
            .startMenu, .spotlight, .missionControl, .taskManager, .typePassword,
            .sendFile, .macAudio, .dictate, .keyboard, .disconnect,
        ]),
        ControlStripLayout(items: [ // + Apps (Macs)
            .control, .option, .command, .shift,
            .escape, .tab, .leftArrow, .upArrow, .downArrow, .rightArrow,
            .startMenu, .spotlight, .missionControl, .taskManager, .typePassword,
            .apps, .sendFile, .macAudio, .dictate, .keyboard, .disconnect,
        ]),
        ControlStripLayout(items: [ // + App Keys
            .control, .option, .command, .shift,
            .escape, .tab, .leftArrow, .upArrow, .downArrow, .rightArrow,
            .startMenu, .spotlight, .missionControl, .taskManager, .typePassword, .appKeys,
            .apps, .sendFile, .macAudio, .dictate, .keyboard, .disconnect,
        ]),
        standard, // leaner grouped-pill iPad default; iPhones move to `phoneStandard`
    ]

    /// Where `upgradeSavedLayouts` records the standard it last brought layouts up to.
    static let standardVersionKey = "vantage.controlStripStandardVersion"

    /// A saved layout that is exactly an earlier standard was never really customized: the editor
    /// saves the whole list even on Reset to Default. It moves to `current` (this device's
    /// standard), so new controls (Mac Audio, Send File, App Keys) show up for people who opened
    /// the editor. The Mac client's own standard moves the same way. Anything else is kept.
    func upgraded(fromStandardVersion version: Int, to current: ControlStripLayout = standard) -> ControlStripLayout {
        let earlier = Self.standardHistory.prefix(Self.standardHistory.count - 1).dropFirst(max(0, version))
        if earlier.contains(self) { return current }
        if current == Self.phoneStandard, Self.earlierPhoneStandards.contains(self) { return current }
        if current != Self.standard, self == Self.standard { return current }
        if Self.macStandardHistory.dropLast().contains(self) { return Self.macStandard }
        return self
    }

    /// Runs once per new standard: brings the default layout in `defaults` forward to `current`
    /// (this device's standard), and returns the per-computer layouts brought forward (nil for
    /// "use the default"). A computer's own layout syncs between devices, so one that was an
    /// untouched standard becomes nil, and each device then shows its own standard.
    @MainActor static func upgradeSavedLayouts(defaults: UserDefaults, perMac: [ControlStripLayout?],
                                               current: ControlStripLayout = upgradeTarget) -> [ControlStripLayout?] {
        let latest = standardHistory.count - 1
        let version = defaults.object(forKey: standardVersionKey) as? Int ?? 0
        guard version < latest else { return perMac }
        if let raw = defaults.string(forKey: defaultsKey), let saved = ControlStripLayout(rawValue: raw) {
            let upgraded = saved.upgraded(fromStandardVersion: version, to: current)
            if upgraded != saved { defaults.set(upgraded.rawValue, forKey: defaultsKey) }
        }
        defaults.set(latest, forKey: standardVersionKey)
        return perMac.map { layout in
            guard let layout else { return nil }
            let upgraded = layout.upgraded(fromStandardVersion: version)
            return upgraded == standard ? nil : upgraded
        }
    }

    /// Controls not on the strip, in their natural order.
    var hidden: [StripItem] { StripItem.allCases.filter { !items.contains($0) } }

    func contains(_ item: StripItem) -> Bool { entries.contains(.item(item)) }

    func contains(shortcut id: UUID) -> Bool { entries.contains(.shortcut(id)) }

    /// The controls this device shows, in order. A Mac's layout can come from an iPad through
    /// iCloud, so it may hold controls a Mac can't use; they're skipped here, never removed.
    func visibleItems(excluding unavailable: Set<StripItem> = StripItem.unavailableHere) -> [StripItem] {
        items.filter { !unavailable.contains($0) }
    }

    /// The places this device shows, in order: controls it can use, and your shortcuts that are
    /// in `known` (one deleted on another device, or not synced here yet, is skipped, never removed).
    func visibleEntries(excluding unavailable: Set<StripItem> = StripItem.unavailableHere, known: Set<UUID>) -> [StripEntry] {
        entries.filter { entry in
            switch entry {
            case .item(let item): !unavailable.contains(item)
            case .shortcut(let id): known.contains(id)
            }
        }
    }

    /// `hidden`, less the controls this device can't use.
    func hiddenItems(excluding unavailable: Set<StripItem> = StripItem.unavailableHere) -> [StripItem] {
        hidden.filter { !unavailable.contains($0) }
    }

    /// Takes `edited` as the new order of the controls this device shows, and keeps each one it
    /// can't show right after the control it followed before (or at the start), so editing a
    /// synced layout on the Mac leaves the iPad's Keyboard button where it was. Your shortcuts
    /// stay where they were.
    func replacingVisible(with edited: [StripItem], unavailable: Set<StripItem> = StripItem.unavailableHere) -> ControlStripLayout {
        replacingVisible(with: edited.map(StripEntry.item)) { entry in
            entry.item.map(unavailable.contains) ?? true
        }
    }

    /// The same for places: `isHidden` says which of the layout's places the edit couldn't see
    /// (controls this device can't use, shortcuts it doesn't know).
    func replacingVisible(with edited: [StripEntry], isHidden: (StripEntry) -> Bool) -> ControlStripLayout {
        var result = edited.filter { !isHidden($0) }
        var anchor: StripEntry?
        for entry in entries {
            if isHidden(entry) {
                let index = anchor.flatMap { result.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
                result.insert(entry, at: index)
                anchor = entry
            } else if result.contains(entry) {
                anchor = entry
            }
        }
        return ControlStripLayout(entries: result)
    }

    /// Appends to the end; an item already shown stays where it is.
    mutating func add(_ item: StripItem) { add(.item(item)) }

    mutating func add(_ entry: StripEntry) {
        guard !entries.contains(entry) else { return }
        entries.append(entry)
    }

    mutating func remove(_ item: StripItem) { remove(.item(item)) }

    mutating func remove(_ entry: StripEntry) {
        entries.removeAll { $0 == entry }
    }

    /// `List.onMove` semantics: `destination` is an index in the list before the move.
    mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().filter(entries.indices.contains).map { entries[$0] }
        guard !moving.isEmpty else { return }
        let before = source.filter { $0 < destination }.count
        var rest = entries
        for index in source.sorted(by: >) where rest.indices.contains(index) { rest.remove(at: index) }
        let insertAt = min(max(destination - before, 0), rest.count)
        rest.insert(contentsOf: moving, at: insertAt)
        entries = rest
    }

    /// Moves one item a step earlier (negative) or later (positive), for VoiceOver's Move Up and
    /// Move Down. Stops at the ends.
    mutating func move(_ item: StripItem, by offset: Int) { move(.item(item), by: offset) }

    mutating func move(_ entry: StripEntry, by offset: Int) {
        guard let index = entries.firstIndex(of: entry) else { return }
        let target = min(max(index + offset, 0), entries.count - 1)
        guard target != index else { return }
        entries.remove(at: index)
        entries.insert(entry, at: target)
    }

    /// Splits a strip into `count` rows for narrow windows: only where the category changes
    /// (where a separator would be), keeping the order, with the widest row as narrow as
    /// possible. Falls back to splitting anywhere when there are fewer groups than rows. Returns
    /// fewer rows when there aren't enough controls to fill them.
    ///
    /// `splittingGroups` lets a group carry on into the next row, for a phone too narrow for
    /// whole groups in few rows: the widest row is still as narrow as possible, then cuts land
    /// where the category changes wherever they can.
    ///
    /// Generic so the strip can include its fixed trailing buttons; `separatorWeight` is a
    /// separator's width as a fraction of a button's.
    static func rows<Element>(_ elements: [Element], count: Int, separatorWeight: Double = 0.2,
                              splittingGroups: Bool = false,
                              category: (Element) -> StripItem.Category) -> [[Element]] {
        guard count > 1, elements.count > 1 else { return elements.isEmpty ? [] : [elements] }
        var groups: [[Element]] = []
        for element in elements {
            if let last = groups.last?.last, category(last) == category(element) {
                groups[groups.count - 1].append(element)
            } else {
                groups.append([element])
            }
        }
        let chunks = groups.count >= count && !splittingGroups ? groups : elements.map { [$0] }
        let rowCount = min(count, chunks.count)

        func width(_ range: Range<Int>) -> Double {
            let row = chunks[range].flatMap { $0 }
            var total = Double(row.count)
            for (a, b) in zip(row, row.dropFirst()) where category(a) != category(b) { total += separatorWeight }
            return total
        }

        // Smallest widest row first, then the fewest cuts inside a group, then the most even
        // split. Small inputs (a strip has a few dozen controls at most), so plain memoised
        // search is plenty.
        typealias Cost = (widest: Double, splits: Int, squares: Double)
        /// Whether a cut before `chunk` lands inside a group.
        func splitsGroup(at chunk: Int) -> Int {
            category(chunks[chunk - 1].last!) == category(chunks[chunk].first!) ? 1 : 0
        }
        var memo: [Int: (Cost, [Int])] = [:]
        func best(from start: Int, rows: Int) -> (Cost, [Int]) {
            let key = start * 64 + rows
            if let cached = memo[key] { return cached }
            var result: (Cost, [Int])
            if rows == 1 {
                let w = width(start..<chunks.count)
                result = ((w, 0, w * w), [])
            } else {
                result = ((.infinity, .max, .infinity), [])
                for end in (start + 1)...(chunks.count - rows + 1) {
                    let w = width(start..<end)
                    let (rest, cuts) = best(from: end, rows: rows - 1)
                    let cost: Cost = (max(w, rest.widest), splitsGroup(at: end) + rest.splits, w * w + rest.squares)
                    if cost < result.0 { result = (cost, [end] + cuts) }
                }
            }
            memo[key] = result
            return result
        }
        let cuts = best(from: 0, rows: rowCount).1
        var rows: [[Element]] = []
        var start = 0
        for end in cuts + [chunks.count] {
            rows.append(chunks[start..<end].flatMap { $0 })
            start = end
        }
        return rows
    }

    /// The sizes a vertical strip is made of: square buttons in pills with `inset` at each end and
    /// `gap` between them (and between columns).
    struct ColumnMetrics {
        var button: CGFloat
        var inset: CGFloat = 4
        var gap: CGFloat = 8

        var columnWidth: CGFloat { button + 2 * inset }

        func width(columns: Int) -> CGFloat {
            CGFloat(columns) * columnWidth + CGFloat(max(0, columns - 1)) * gap
        }

        func length<Element>(of column: [Element], extra: (Element) -> CGFloat = { _ in 0 },
                             category: (Element) -> StripItem.Category) -> CGFloat {
            guard !column.isEmpty else { return 0 }
            let breaks = zip(column, column.dropFirst()).count { category($0) != category($1) }
            return CGFloat(column.count) * button + 2 * inset + CGFloat(breaks) * (gap + 2 * inset)
                + column.reduce(0) { $0 + extra($1) }
        }
    }

    /// A vertical strip's columns, from the leading edge to the trailing one, each from the top
    /// down. `fixed` (the session button, then collapse) sits at the docked end with collapse in
    /// the very corner, so it's in the same place expanded and collapsed; the controls keep their
    /// order from the top down either way. Another column is added only when they don't fit
    /// `maxLength`, split like `rows`, and the column with `fixed` stays against the edge.
    static func columns<Element>(_ controls: [Element], fixed: [Element], dock: ToolbarDock, maxLength: CGFloat,
                                 metrics: ColumnMetrics, extra: (Element) -> CGFloat = { _ in 0 },
                                 category: (Element) -> StripItem.Category) -> [[Element]] {
        let ordered = dock.isTop ? fixed.reversed() + controls : controls + fixed
        guard !ordered.isEmpty else { return [] }
        let breakWeight = Double((metrics.gap + 2 * metrics.inset) / metrics.button)
        var columns = [ordered]
        search: for count in 1...ordered.count {
            for splitting in [false, true] {
                let candidate = rows(ordered, count: count, separatorWeight: breakWeight,
                                     splittingGroups: splitting, category: category)
                guard candidate.count == count else { continue }
                columns = candidate
                if candidate.allSatisfy({ metrics.length(of: $0, extra: extra, category: category) <= maxLength }) { break search }
            }
        }
        // The first column holds `fixed` at the top, the last one at the bottom.
        return dock.isTop == dock.isLeading ? columns : columns.reversed()
    }
}

extension ControlStripLayout: Codable {
    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(rawItems: try container.decode([String].self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(entries.map(\.rawValue))
    }
}

/// Lets `@AppStorage` keep the default layout as a JSON string.
extension ControlStripLayout: RawRepresentable {
    init?(rawValue: String) {
        guard let data = rawValue.data(using: .utf8),
              let raw = try? JSONDecoder().decode([String].self, from: data) else { return nil }
        self.init(rawItems: raw)
    }

    var rawValue: String {
        guard let data = try? JSONEncoder().encode(entries.map(\.rawValue)) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }
}
