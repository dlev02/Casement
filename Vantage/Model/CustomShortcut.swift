import Foundation
import Observation
import VantageCore

/// Where one of your own shortcuts applies: in every app, or only while one app on the computer is
/// in front (by bundle id, with its name for the lists).
nonisolated enum ShortcutScope: Hashable, Sendable {
    case everyApp
    case app(bundleID: String, name: String)

    var bundleID: String? {
        if case .app(let bundleID, _) = self { bundleID } else { nil }
    }

    /// "Every App" or the app's name.
    var label: String {
        switch self {
        case .everyApp: "Every App"
        case .app(_, let name): name
        }
    }

    /// Whether a shortcut with this scope belongs in the keys for `frontBundleID`.
    func applies(toFront frontBundleID: String?) -> Bool {
        switch self {
        case .everyApp: true
        case .app(let bundleID, _): frontBundleID.map { $0.caseInsensitiveCompare(bundleID) == .orderedSame } ?? false
        }
    }
}

/// A shortcut of your own: a name, a symbol, a key with modifiers, and where it applies. It can go
/// on the control strip and shows among the app keys (`AppKeys`). Key codes are macOS virtual key
/// codes, the wire's format; on a PC the Windows host reads ⌘ as the Windows key, ⌥ as Alt and ⌃
/// as Ctrl, and a shortcut always goes out as written, never through "⌘ Acts as Ctrl".
///
/// Stored as JSON (`ShortcutLibrary`). Decoding ignores fields it doesn't know and the modifier
/// names it doesn't know, so a shortcut saved by a newer build still loads here.
nonisolated struct CustomShortcut: Hashable, Identifiable, Sendable {
    var id: UUID
    var name: String
    /// An SF Symbol; nil shows the chord itself ("⇧F").
    var symbol: String?
    var keyCode: UInt16
    var modifiers: KeyModifiers
    var scope: ShortcutScope
    var keepWhenCollapsed = false
    /// The kind of computer it was made for, so Settings writes it the way it was written ("Ctrl+D"
    /// for one made in a PC's session); nil is a Mac. It still applies to every computer.
    var madeFor: HostPlatform?

    /// A new shortcut before a key is chosen: the editor shows no keys and won't save it.
    static let noKey: UInt16 = 0xFFFF

    init(id: UUID = UUID(), name: String, symbol: String? = nil, keyCode: UInt16, modifiers: KeyModifiers,
         scope: ShortcutScope = .everyApp, madeFor: HostPlatform? = nil) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.keyCode = keyCode
        self.modifiers = modifiers.intersection(ShortcutNotation.recordable)
        self.scope = scope
        self.madeFor = madeFor == .windows ? .windows : nil
    }

    /// A new shortcut with nothing chosen yet, for `platform`'s kind of computer.
    static func blank(scope: ShortcutScope = .everyApp, for platform: HostPlatform?) -> CustomShortcut {
        CustomShortcut(name: "", keyCode: noKey, modifiers: [], scope: scope, madeFor: platform)
    }

    /// Ready-made shortcuts offered in Settings → Controls → Shortcuts, opened in the editor so
    /// anyone who remapped an app's default keys can adjust them before saving.
    static func suggestedPresets(for platform: HostPlatform?) -> [CustomShortcut] {
        [
            CustomShortcut(name: "Skydive", symbol: "waveform", keyCode: 0x31,
                           modifiers: platform == .windows ? .control : .command,
                           scope: .everyApp, madeFor: platform),
        ]
    }

    var hasKey: Bool { keyCode != Self.noKey }

    /// "⇧⌘T" for a Mac, "Ctrl+Shift+T" for a PC.
    func notation(for platform: HostPlatform?) -> String {
        ShortcutNotation.text(keyCode: keyCode, modifiers: modifiers, platform: platform)
    }

    /// The name, or the chord when it has none.
    func displayName(for platform: HostPlatform?) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? notation(for: platform) : trimmed
    }
}

extension CustomShortcut: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, name, symbol, key, modifiers, app, appName, platform, keepWhenCollapsed
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        symbol = try container.decodeIfPresent(String.self, forKey: .symbol)
        keyCode = try container.decode(UInt16.self, forKey: .key)
        let names = try container.decodeIfPresent([String].self, forKey: .modifiers) ?? []
        modifiers = ShortcutNotation.modifiers(named: names)
        if let bundleID = try container.decodeIfPresent(String.self, forKey: .app), !bundleID.isEmpty {
            scope = .app(bundleID: bundleID, name: try container.decodeIfPresent(String.self, forKey: .appName) ?? bundleID)
        } else {
            scope = .everyApp
        }
        keepWhenCollapsed = try container.decodeIfPresent(Bool.self, forKey: .keepWhenCollapsed) ?? false
        madeFor = try container.decodeIfPresent(String.self, forKey: .platform) == "windows" ? .windows : nil
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if keepWhenCollapsed { try container.encode(true, forKey: .keepWhenCollapsed) }
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(symbol, forKey: .symbol)
        try container.encode(keyCode, forKey: .key)
        try container.encode(ShortcutNotation.names(of: modifiers), forKey: .modifiers)
        if case .app(let bundleID, let name) = scope {
            try container.encode(bundleID, forKey: .app)
            try container.encode(name, forKey: .appName)
        }
        if madeFor == .windows { try container.encode("windows", forKey: .platform) }
    }
}

/// Decodes a list of shortcuts one at a time, dropping any this build can't read (a newer build's,
/// or a damaged entry) rather than losing the whole list, as the control strip's layout drops
/// unknown controls.
nonisolated struct LossyShortcutList: Decodable {
    let shortcuts: [CustomShortcut]

    init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var result: [CustomShortcut] = []
        var seen = Set<UUID>()
        while !container.isAtEnd {
            if let shortcut = try? container.decode(CustomShortcut.self) {
                if seen.insert(shortcut.id).inserted { result.append(shortcut) }
            } else {
                _ = try? container.decode(SkippedEntry.self)
            }
        }
        shortcuts = result
    }

    private struct SkippedEntry: Decodable {}

    static func decode(_ data: Data) -> [CustomShortcut]? {
        (try? JSONDecoder().decode(LossyShortcutList.self, from: data))?.shortcuts
    }
}

// MARK: - Keys and notation

/// A key a shortcut can use, named for a Mac and for a PC.
nonisolated struct ShortcutKey: Hashable, Identifiable, Sendable {
    enum Group: String, CaseIterable, Sendable {
        case letters, digits, punctuation, arrows, navigation, function

        var label: String {
            switch self {
            case .letters: "Letters"
            case .digits: "Numbers"
            case .punctuation: "Punctuation"
            case .arrows: "Arrows"
            case .navigation: "Navigation"
            case .function: "Function Keys"
            }
        }
    }

    let keyCode: UInt16
    /// As a Mac shows it in a menu ("T", "←", "⌫").
    let mac: String
    /// As Windows writes it ("T", "Left", "Backspace").
    let pc: String
    /// What VoiceOver and the key picker call it ("Left Arrow", "Delete").
    let spoken: String
    let group: Group

    var id: UInt16 { keyCode }

    static let all: [ShortcutKey] = letters + digits + punctuation + arrows + navigation + function

    static func key(for keyCode: UInt16) -> ShortcutKey? { byCode[keyCode] }

    private static let byCode: [UInt16: ShortcutKey] = Dictionary(all.map { ($0.keyCode, $0) }, uniquingKeysWith: { first, _ in first })

    private static let letters: [ShortcutKey] = [
        ("A", 0x00), ("B", 0x0B), ("C", 0x08), ("D", 0x02), ("E", 0x0E), ("F", 0x03), ("G", 0x05), ("H", 0x04),
        ("I", 0x22), ("J", 0x26), ("K", 0x28), ("L", 0x25), ("M", 0x2E), ("N", 0x2D), ("O", 0x1F), ("P", 0x23),
        ("Q", 0x0C), ("R", 0x0F), ("S", 0x01), ("T", 0x11), ("U", 0x20), ("V", 0x09), ("W", 0x0D), ("X", 0x07),
        ("Y", 0x10), ("Z", 0x06),
    ].map { ShortcutKey(keyCode: $0.1, mac: $0.0, pc: $0.0, spoken: $0.0, group: .letters) }

    private static let digits: [ShortcutKey] = [
        ("1", 0x12), ("2", 0x13), ("3", 0x14), ("4", 0x15), ("5", 0x17), ("6", 0x16), ("7", 0x1A), ("8", 0x1C),
        ("9", 0x19), ("0", 0x1D),
    ].map { ShortcutKey(keyCode: $0.1, mac: $0.0, pc: $0.0, spoken: $0.0, group: .digits) }

    private static let punctuation: [ShortcutKey] = [
        ("-", "Minus", 0x1B), ("=", "Equals", 0x18), ("[", "Left Bracket", 0x21), ("]", "Right Bracket", 0x1E),
        ("\\", "Backslash", 0x2A), (";", "Semicolon", 0x29), ("'", "Quote", 0x27), (",", "Comma", 0x2B),
        (".", "Period", 0x2F), ("/", "Slash", 0x2C), ("`", "Grave Accent", 0x32),
    ].map { ShortcutKey(keyCode: $0.2, mac: $0.0, pc: $0.0, spoken: $0.1, group: .punctuation) }

    private static let arrows: [ShortcutKey] = [
        ShortcutKey(keyCode: 0x7B, mac: "←", pc: "Left", spoken: "Left Arrow", group: .arrows),
        ShortcutKey(keyCode: 0x7C, mac: "→", pc: "Right", spoken: "Right Arrow", group: .arrows),
        ShortcutKey(keyCode: 0x7E, mac: "↑", pc: "Up", spoken: "Up Arrow", group: .arrows),
        ShortcutKey(keyCode: 0x7D, mac: "↓", pc: "Down", spoken: "Down Arrow", group: .arrows),
    ]

    private static let navigation: [ShortcutKey] = [
        ShortcutKey(keyCode: 0x24, mac: "↩", pc: "Enter", spoken: "Return", group: .navigation),
        ShortcutKey(keyCode: 0x30, mac: "⇥", pc: "Tab", spoken: "Tab", group: .navigation),
        ShortcutKey(keyCode: 0x31, mac: "Space", pc: "Space", spoken: "Space", group: .navigation),
        ShortcutKey(keyCode: 0x35, mac: "⎋", pc: "Esc", spoken: "Escape", group: .navigation),
        ShortcutKey(keyCode: 0x33, mac: "⌫", pc: "Backspace", spoken: "Delete", group: .navigation),
        ShortcutKey(keyCode: 0x75, mac: "⌦", pc: "Delete", spoken: "Forward Delete", group: .navigation),
        ShortcutKey(keyCode: 0x73, mac: "↖", pc: "Home", spoken: "Home", group: .navigation),
        ShortcutKey(keyCode: 0x77, mac: "↘", pc: "End", spoken: "End", group: .navigation),
        ShortcutKey(keyCode: 0x74, mac: "⇞", pc: "PgUp", spoken: "Page Up", group: .navigation),
        ShortcutKey(keyCode: 0x79, mac: "⇟", pc: "PgDn", spoken: "Page Down", group: .navigation),
    ]

    private static let function: [ShortcutKey] = [
        (1, 0x7A), (2, 0x78), (3, 0x63), (4, 0x76), (5, 0x60), (6, 0x61), (7, 0x62), (8, 0x64),
        (9, 0x65), (10, 0x6D), (11, 0x67), (12, 0x6F), (13, 0x69), (14, 0x6B), (15, 0x71), (16, 0x6A),
        (17, 0x40), (18, 0x4F), (19, 0x50), (20, 0x5A),
    ].map { ShortcutKey(keyCode: $0.1, mac: "F\($0.0)", pc: "F\($0.0)", spoken: "F\($0.0)", group: .function) }
}

/// Writes a chord the way the computer's own system does: ⌃⌥⇧⌘ before the key for a Mac (as in
/// its menus), Ctrl+Alt+Shift+Win+Key for a PC.
nonisolated enum ShortcutNotation {
    /// The modifiers a shortcut can carry. Caps Lock and Fn aren't chosen: hosts add Fn to the
    /// keys that need it.
    static let recordable: KeyModifiers = [.control, .option, .shift, .command]

    static func text(keyCode: UInt16, modifiers: KeyModifiers, platform: HostPlatform?) -> String {
        let key = ShortcutKey.key(for: keyCode)
        if platform == .windows {
            var parts: [String] = []
            if modifiers.contains(.control) { parts.append("Ctrl") }
            if modifiers.contains(.option) { parts.append("Alt") }
            if modifiers.contains(.shift) { parts.append("Shift") }
            if modifiers.contains(.command) { parts.append("Win") }
            parts.append(key?.pc ?? String(format: "Key %02X", keyCode))
            return parts.joined(separator: "+")
        }
        return macModifiers(modifiers) + (key?.mac ?? String(format: "Key %02X", keyCode))
    }

    /// "⌃⌥⇧⌘" in the Mac's order, only those held.
    static func macModifiers(_ modifiers: KeyModifiers) -> String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text
    }

    /// "Ctrl+Alt+" for a PC's modifiers before a key is chosen.
    static func pcModifiers(_ modifiers: KeyModifiers) -> String {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("Ctrl") }
        if modifiers.contains(.option) { parts.append("Alt") }
        if modifiers.contains(.shift) { parts.append("Shift") }
        if modifiers.contains(.command) { parts.append("Win") }
        return parts.map { $0 + "+" }.joined()
    }

    /// What VoiceOver reads: "Command Shift T", "Ctrl Shift T".
    static func spoken(keyCode: UInt16, modifiers: KeyModifiers, platform: HostPlatform?) -> String {
        let pc = platform == .windows
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append(pc ? "Ctrl" : "Control") }
        if modifiers.contains(.option) { parts.append(pc ? "Alt" : "Option") }
        if modifiers.contains(.shift) { parts.append("Shift") }
        if modifiers.contains(.command) { parts.append(pc ? "Windows" : "Command") }
        parts.append(ShortcutKey.key(for: keyCode)?.spoken ?? "key \(keyCode)")
        return parts.joined(separator: " ")
    }

    private static let named: [(String, KeyModifiers)] = [
        ("control", .control), ("option", .option), ("shift", .shift), ("command", .command),
    ]

    static func names(of modifiers: KeyModifiers) -> [String] {
        named.filter { modifiers.contains($0.1) }.map(\.0)
    }

    /// Unknown names (a newer build's) are skipped.
    static func modifiers(named names: [String]) -> KeyModifiers {
        var result: KeyModifiers = []
        for name in names { if let match = named.first(where: { $0.0 == name }) { result.insert(match.1) } }
        return result
    }
}

// MARK: - App keys

/// One key in the app keys row: a built-in key for the app in front, or one of your own.
nonisolated struct AppKey: Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let symbol: String?
    let keyCode: UInt16
    let modifiers: KeyModifiers
    /// Set for your own shortcuts, so touch and hold can edit them.
    let shortcutID: UUID?

    init(id: String, name: String, symbol: String?, keyCode: UInt16, modifiers: KeyModifiers, shortcutID: UUID? = nil) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.shortcutID = shortcutID
    }

    init(_ shortcut: CustomShortcut, platform: HostPlatform?) {
        self.init(id: "own." + shortcut.id.uuidString, name: shortcut.displayName(for: platform), symbol: shortcut.symbol,
                  keyCode: shortcut.keyCode, modifiers: shortcut.modifiers, shortcutID: shortcut.id)
    }

    var isOwn: Bool { shortcutID != nil }

    func notation(for platform: HostPlatform?) -> String {
        ShortcutNotation.text(keyCode: keyCode, modifiers: modifiers, platform: platform)
    }
}

/// The app keys for the app in front on the computer: a built-in set for the apps people use most
/// (only shortcuts that are each app's own defaults), then your own shortcuts for that app, then
/// yours for every app. A PC lists no apps, so it gets only your shortcuts for every app.
nonisolated enum AppKeys {
    struct BuiltInSet: Sendable {
        let bundleIDs: [String]
        let name: String
        let keys: [AppKey]
    }

    static func keys(frontBundleID: String?, platform: HostPlatform?, shortcuts: [CustomShortcut]) -> [AppKey] {
        let front = platform == .windows ? nil : frontBundleID
        let builtIn = front.flatMap(builtInSet(for:))?.keys ?? []
        let forApp = shortcuts.filter { $0.scope.bundleID != nil && $0.scope.applies(toFront: front) }
        let forEvery = shortcuts.filter { $0.scope == .everyApp }
        return builtIn + (forApp + forEvery).map { AppKey($0, platform: platform) }
    }

    static func builtInSet(for bundleID: String) -> BuiltInSet? {
        builtIn.first { set in set.bundleIDs.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame } }
    }

    // Key codes: macOS virtual keys (US layout positions).
    private static let leftBracket: UInt16 = 0x21, rightBracket: UInt16 = 0x1E

    private static func key(_ id: String, _ name: String, _ symbol: String, _ keyCode: UInt16, _ modifiers: KeyModifiers) -> AppKey {
        AppKey(id: id, name: name, symbol: symbol, keyCode: keyCode, modifiers: modifiers)
    }

    /// Back, forward, reload, new tab, close tab and the address bar: the same in every browser here.
    private static func browserKeys(_ app: String) -> [AppKey] {
        [
            key("\(app).back", "Back", "chevron.backward", leftBracket, .command),
            key("\(app).forward", "Forward", "chevron.forward", rightBracket, .command),
            key("\(app).reload", "Reload", "arrow.clockwise", 0x0F, .command),
            key("\(app).newTab", "New Tab", "plus.square.on.square", 0x11, .command),
            key("\(app).closeTab", "Close Tab", "xmark.square", 0x0D, .command),
            key("\(app).address", "Address Bar", "link", 0x25, .command),
        ]
    }

    static let builtIn: [BuiltInSet] = [
        BuiltInSet(bundleIDs: ["com.apple.Safari", "com.apple.SafariTechnologyPreview"], name: "Safari", keys: browserKeys("safari")),
        BuiltInSet(bundleIDs: ["com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary"], name: "Chrome",
                   keys: browserKeys("chrome")),
        BuiltInSet(bundleIDs: ["company.thebrowser.Browser"], name: "Arc", keys: browserKeys("arc")),
        BuiltInSet(bundleIDs: ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition"], name: "Firefox", keys: browserKeys("firefox")),
        BuiltInSet(bundleIDs: ["com.apple.finder"], name: "Finder", keys: [
            key("finder.back", "Back", "chevron.backward", leftBracket, .command),
            key("finder.forward", "Forward", "chevron.forward", rightBracket, .command),
            key("finder.up", "Enclosing Folder", "arrow.turn.left.up", 0x7E, .command),
            key("finder.newFolder", "New Folder", "folder.badge.plus", 0x2D, [.shift, .command]),
            key("finder.goTo", "Go to Folder", "arrow.right.to.line", 0x05, [.shift, .command]),
            key("finder.info", "Get Info", "info.circle", 0x22, .command),
        ]),
        BuiltInSet(bundleIDs: ["com.apple.mail"], name: "Mail", keys: [
            key("mail.new", "New Message", "square.and.pencil", 0x2D, .command),
            key("mail.reply", "Reply", "arrowshape.turn.up.left", 0x0F, .command),
            key("mail.replyAll", "Reply All", "arrowshape.turn.up.left.2", 0x0F, [.shift, .command]),
            key("mail.forward", "Forward", "arrowshape.turn.up.right", 0x03, [.shift, .command]),
            key("mail.archive", "Archive", "archivebox", 0x00, [.control, .command]),
            key("mail.send", "Send", "paperplane", 0x02, [.shift, .command]),
        ]),
        BuiltInSet(bundleIDs: ["com.apple.MobileSMS", "com.apple.iChat"], name: "Messages", keys: [
            key("messages.new", "New Message", "square.and.pencil", 0x2D, .command),
            key("messages.previous", "Previous Conversation", "chevron.up", 0x30, [.control, .shift]),
            key("messages.next", "Next Conversation", "chevron.down", 0x30, .control),
            key("messages.find", "Find", "magnifyingglass", 0x03, .command),
        ]),
        BuiltInSet(bundleIDs: ["com.apple.Notes"], name: "Notes", keys: [
            key("notes.new", "New Note", "square.and.pencil", 0x2D, .command),
            key("notes.checklist", "Checklist", "checklist", 0x25, [.shift, .command]),
            key("notes.title", "Title", "textformat.size.larger", 0x11, [.shift, .command]),
            key("notes.find", "Find", "magnifyingglass", 0x03, .command),
        ]),
        BuiltInSet(bundleIDs: ["com.apple.dt.Xcode"], name: "Xcode", keys: [
            key("xcode.build", "Build", "hammer", 0x0B, .command),
            key("xcode.run", "Run", "play", 0x0F, .command),
            key("xcode.stop", "Stop", "stop", 0x2F, .command),
            key("xcode.test", "Test", "checkmark.diamond", 0x20, .command),
            key("xcode.openQuickly", "Open Quickly", "magnifyingglass", 0x1F, [.shift, .command]),
            key("xcode.clean", "Clean Build Folder", "trash", 0x28, [.shift, .command]),
        ]),
        BuiltInSet(bundleIDs: ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"], name: "VS Code", keys: [
            key("vscode.palette", "Command Palette", "command", 0x23, [.shift, .command]),
            key("vscode.quickOpen", "Quick Open", "doc.text.magnifyingglass", 0x23, .command),
            key("vscode.sidebar", "Toggle Sidebar", "sidebar.left", 0x0B, .command),
            key("vscode.terminal", "Terminal", "terminal", 0x32, .control),
            key("vscode.search", "Search", "magnifyingglass", 0x03, [.shift, .command]),
            key("vscode.goToLine", "Go to Line", "arrow.down.to.line", 0x05, .control),
        ]),
        BuiltInSet(bundleIDs: ["com.apple.Terminal"], name: "Terminal", keys: [
            key("terminal.interrupt", "Interrupt", "stop.circle", 0x08, .control),
            key("terminal.newTab", "New Tab", "plus.square.on.square", 0x11, .command),
            key("terminal.closeTab", "Close Tab", "xmark.square", 0x0D, .command),
            key("terminal.clear", "Clear", "eraser", 0x28, .command),
            key("terminal.previousTab", "Previous Tab", "chevron.backward", leftBracket, [.shift, .command]),
            key("terminal.nextTab", "Next Tab", "chevron.forward", rightBracket, [.shift, .command]),
        ]),
        BuiltInSet(bundleIDs: ["com.tinyspeck.slackmacgap"], name: "Slack", keys: [
            key("slack.jump", "Jump To", "magnifyingglass", 0x28, .command),
            key("slack.back", "Back", "chevron.backward", leftBracket, .command),
            key("slack.forward", "Forward", "chevron.forward", rightBracket, .command),
            key("slack.unreads", "All Unreads", "tray.full", 0x00, [.shift, .command]),
            key("slack.threads", "Threads", "text.bubble", 0x11, [.shift, .command]),
        ]),
        BuiltInSet(bundleIDs: ["com.apple.Preview"], name: "Preview", keys: [
            key("preview.zoomIn", "Zoom In", "plus.magnifyingglass", 0x18, .command),
            key("preview.zoomOut", "Zoom Out", "minus.magnifyingglass", 0x1B, .command),
            key("preview.actualSize", "Actual Size", "1.magnifyingglass", 0x1D, .command),
            key("preview.rotate", "Rotate Left", "rotate.left", 0x25, .command),
            key("preview.markup", "Markup", "pencil.tip.crop.circle", 0x00, [.shift, .command]),
        ]),
    ]
}

// MARK: - Library

/// An app the Apps rail has seen on a computer, offered when choosing which app a shortcut is for.
nonisolated struct SeenApp: Codable, Hashable, Identifiable, Sendable {
    let bundleID: String
    let name: String
    var id: String { bundleID }
}

/// Your own shortcuts, kept beside the control strip's default layout (`vantage.shortcuts`) and,
/// with iCloud sync on, synced through the same key-value store as the device list, so a
/// computer's own strip that names one finds it on every device. Last change wins, by time.
///
/// Also remembers the apps the Apps rail has listed (`vantage.seenApps`, this device only, the 40
/// most recent), to offer when choosing which app a shortcut is for.
@MainActor @Observable
final class ShortcutLibrary {
    static let shared = ShortcutLibrary()

    static let defaultsKey = "vantage.shortcuts"
    static let modifiedKey = "vantage.shortcutsModified"
    static let seenAppsKey = "vantage.seenApps"
    static let seenAppsLimit = 40

    private(set) var shortcuts: [CustomShortcut]
    private(set) var seenApps: [SeenApp]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var modified: Date
    /// Sends the list out (iCloud key-value store), when sync is on.
    @ObservationIgnored var onChange: ((Data, Date) -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        shortcuts = defaults.data(forKey: Self.defaultsKey).flatMap(LossyShortcutList.decode) ?? []
        modified = defaults.object(forKey: Self.modifiedKey) as? Date ?? .distantPast
        seenApps = defaults.data(forKey: Self.seenAppsKey).flatMap { try? JSONDecoder().decode([SeenApp].self, from: $0) } ?? []
    }

    func shortcut(_ id: UUID) -> CustomShortcut? { shortcuts.first { $0.id == id } }

    /// Adds a new shortcut, or replaces the one with its id.
    func save(_ shortcut: CustomShortcut) {
        var list = shortcuts
        if let index = list.firstIndex(where: { $0.id == shortcut.id }) { list[index] = shortcut } else { list.append(shortcut) }
        commit(list)
    }

    func delete(_ id: UUID) {
        commit(shortcuts.filter { $0.id != id })
    }

    /// `List.onMove` semantics.
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        var list = shortcuts
        let moving = source.sorted().filter(list.indices.contains).map { list[$0] }
        let before = source.filter { $0 < destination }.count
        for index in source.sorted(by: >) where list.indices.contains(index) { list.remove(at: index) }
        list.insert(contentsOf: moving, at: min(max(destination - before, 0), list.count))
        commit(list)
    }

    /// Takes the list another device saved, if it changed later than this one's.
    func applyRemote(_ data: Data, modified remoteModified: Date) {
        guard remoteModified > modified, let list = LossyShortcutList.decode(data), list != shortcuts else { return }
        shortcuts = list
        modified = remoteModified
        persist()
    }

    /// The JSON the store and sync carry.
    var encoded: Data { (try? JSONEncoder().encode(shortcuts)) ?? Data("[]".utf8) }
    var lastModified: Date { modified }

    private func commit(_ list: [CustomShortcut]) {
        guard list != shortcuts else { return }
        shortcuts = list
        modified = .now
        persist()
        onChange?(encoded, modified)
    }

    private func persist() {
        defaults.set(encoded, forKey: Self.defaultsKey)
        defaults.set(modified, forKey: Self.modifiedKey)
    }

    /// Remembers the apps a computer listed; a name already known moves to the front.
    func noteSeen(_ apps: [RunningApp]) {
        let new = apps.compactMap { app in app.bundleID.map { SeenApp(bundleID: $0, name: app.name) } }
        guard !new.isEmpty else { return }
        let known = Set(seenApps)
        guard new.contains(where: { !known.contains($0) }) else { return }
        var list = new
        for app in seenApps where !list.contains(where: { $0.bundleID == app.bundleID }) { list.append(app) }
        seenApps = Array(list.prefix(Self.seenAppsLimit))
        if let data = try? JSONEncoder().encode(seenApps) { defaults.set(data, forKey: Self.seenAppsKey) }
    }

    /// Apps to offer when choosing a shortcut's app: those with a built-in set, then those seen,
    /// by name.
    var appChoices: [SeenApp] {
        var result: [SeenApp] = AppKeys.builtIn.compactMap { set in set.bundleIDs.first.map { SeenApp(bundleID: $0, name: set.name) } }
        for app in seenApps where AppKeys.builtInSet(for: app.bundleID) == nil && !result.contains(where: { $0.bundleID == app.bundleID }) {
            result.append(app)
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

/// Opens the shortcut editor from a session: one of yours to change, or a new one to finish.
nonisolated struct ShortcutEditorRequest: Identifiable, Sendable {
    enum Kind: Sendable {
        case edit(UUID)
        case new(CustomShortcut)
    }

    let id = UUID()
    let kind: Kind
    /// Writes the chord for this computer.
    let platform: HostPlatform?
}
