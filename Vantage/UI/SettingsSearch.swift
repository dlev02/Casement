import SwiftUI

// Settings' front page on iPhone, iPad and Vision Pro: a header saying whether this device syncs
// with iCloud, each page as a row with a plain SF Symbol, and a search
// field that finds a setting by name on any page and opens that page at its row.

/// One page of Settings, as the front page lists it.
enum SettingsPage: String, CaseIterable, Identifiable {
    case appearance, controls, dictation, externalDisplay, connection, privacy, help, report, whatsNew, about

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .appearance: "Appearance"
        case .controls: "Controls"
        case .dictation: "Dictation"
        case .externalDisplay: "External Display"
        case .connection: "Connection"
        case .privacy: "Privacy & Security"
        case .help: "Help & FAQ"
        case .report: "Report a Problem"
        case .whatsNew: "What's New"
        case .about: "About Casement"
        }
    }

    /// The name as plain text, for search results' paths.
    var name: String {
        switch self {
        case .appearance: String(localized: "Appearance")
        case .controls: String(localized: "Controls")
        case .dictation: String(localized: "Dictation")
        case .externalDisplay: String(localized: "External Display")
        case .connection: String(localized: "Connection")
        case .privacy: String(localized: "Privacy & Security")
        case .help: String(localized: "Help & FAQ")
        case .report: String(localized: "Report a Problem")
        case .whatsNew: String(localized: "What's New")
        case .about: String(localized: "About Casement")
        }
    }

    var symbol: String {
        switch self {
        case .appearance: "circle.lefthalf.filled"
        case .controls: "hand.tap"
        case .dictation: "mic"
        case .externalDisplay: "display"
        case .connection: "network"
        case .privacy: "hand.raised"
        case .help: "questionmark.circle"
        case .report: "exclamationmark.bubble"
        case .whatsNew: "sparkles"
        case .about: "info.circle"
        }
    }

    var destination: some View { page.settingsPickers() }

    @ViewBuilder private var page: some View {
        switch self {
        case .appearance: AppearanceSettings()
        case .controls: ControlSettings()
        case .dictation: DictationSettings()
        case .externalDisplay:
            #if os(iOS)
            ExternalDisplaySettings()
            #else
            EmptyView()
            #endif
        case .connection: ConnectionSettings()
        case .privacy: SecuritySettings()
        case .help: HelpScreen()
        case .report: ReportProblemScreen()
        case .whatsNew: UpdateLogView()
        case .about: AboutScreen()
        }
    }
}

/// A page's row: its symbol and its name.
struct SettingsPageLabel: View {
    let page: SettingsPage

    var body: some View {
        Label {
            Text(page.title)
        } icon: {
            SettingsRowIcon(symbol: page.symbol)
        }
        .labelStyle(.settingsRow)
    }
}

/// A Settings row's tile beside its words, or above them at the accessibility sizes: beside them,
/// "Appearance" at the largest size broke inside the word ("Appear-ance").
struct SettingsRowLabelStyle: LabelStyle {
    @Environment(\.dynamicTypeSize) private var typeSize

    func makeBody(configuration: Configuration) -> some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                configuration.icon
                configuration.title
            }
        } else {
            Label { configuration.title } icon: { configuration.icon }
        }
    }
}

extension View {
    /// Settings' menu pickers at the accessibility sizes open a list of their own instead: in the
    /// row, the chosen value was cut to a few letters ("Unic…e Text"). A picker that sets its own
    /// style (the inline ones) keeps it.
    func settingsPickers() -> some View { modifier(SettingsPickers()) }
}

private struct SettingsPickers: ViewModifier {
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        #if os(iOS)
        if typeSize.isAccessibilitySize {
            content.pickerStyle(.navigationLink)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

extension LabelStyle where Self == SettingsRowLabelStyle {
    static var settingsRow: SettingsRowLabelStyle { SettingsRowLabelStyle() }
}

/// A plain SF Symbol tinted with the app accent for a Settings row.
struct SettingsRowIcon: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .foregroundStyle(Color.accentColor)
            .accessibilityHidden(true)
    }
}

/// The top of Settings: the app, and whether this device's computers sync with iCloud. Opens
/// Privacy & Security, where the switch is.
struct SettingsHeaderRow: View {
    @Environment(DeviceStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationLink {
            SecuritySettings()
                .environment(\.settingsSearchTarget, "Sync with iCloud")
        } label: {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 14))
            layout {
                CasementIconImage(size: 60)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Casement")
                        .font(.title3.weight(.semibold))
                    // One text, so the glyph wraps with the words instead of standing beside a column.
                    Text("\(Image(systemName: syncSymbol)) \(syncLine)")
                        .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
        .accessibilityElement(children: .combine)
        // Said in words: the glyph in the line read as its name ("Casement, Iphone On this iPhone only").
        .accessibilityLabel("Casement, \(syncLine)")
        .accessibilityHint("Opens Privacy & Security.")
        .accessibilityIdentifier("settings.header")
    }

    private var syncs: Bool { store.cloud.isEnabled && store.cloud.deviceListAvailability == .available }

    private var syncLine: String {
        // `-VantageDemoICloud 1`: the header reads as on a device signed in to iCloud, which a
        // simulator can't be (update-log pictures).
        if ClientOptions.demoICloud { return String(localized: "Synced with iCloud") }
        return Self.syncLine(store.cloud)
    }

    /// "Synced with iCloud", or why not.
    static func syncLine(_ cloud: CloudSync) -> String {
        guard cloud.isEnabled else { return String(localized: "On \(LocalDevice.this) only") }
        switch cloud.deviceListAvailability {
        case .available: return String(localized: "Synced with iCloud")
        case .noiCloudAccount: return String(localized: "Not signed in to iCloud")
        case .notEntitled: return String(localized: "Passwords sync with iCloud")
        }
    }

    private var syncSymbol: String {
        if ClientOptions.demoICloud { return "icloud.fill" }
        guard store.cloud.isEnabled else { return LocalDevice.symbol }
        return syncs ? "icloud.fill" : "exclamationmark.icloud"
    }
}

// MARK: Search

/// A setting that search can find: its name, the page and section it's on, other words people use
/// for it, and the row it lands on (the same string as the row's `settingsAnchor`).
struct SettingsSearchItem: Identifiable {
    let title: String
    let page: SettingsPage
    let section: String?
    let keywords: String
    /// Set for something chosen per computer or in a session rather than here ("In the session
    /// panel and Edit Computer"): the result says where, and opens the help about it.
    let elsewhere: String?
    var id: String { "\(page.rawValue)|\(title)" }

    init(_ title: String, _ page: SettingsPage, section: String? = nil, keywords: String = "") {
        self.title = title
        self.page = page
        self.section = section
        self.keywords = keywords
        elsewhere = nil
    }

    init(_ title: String, elsewhere: String, keywords: String) {
        self.title = title
        page = .help
        section = nil
        self.keywords = keywords
        self.elsewhere = elsewhere
    }

    /// "Controls › Touch", or where else it's set.
    var path: String { elsewhere ?? [page.name, section].compactMap { $0 }.joined(separator: " › ") }

    func matches(_ words: [String]) -> Bool {
        let text = [title, path, keywords].joined(separator: " ")
        return words.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}

extension SettingsSearchItem {
    /// Every setting search can find, page by page, in the order the pages show them. A row added
    /// to Settings gets an entry here and `settingsAnchor(title)` on the row.
    @MainActor static var all: [SettingsSearchItem] {
        var items: [SettingsSearchItem] = []
        #if !os(visionOS)
        items += [
            .init("Appearance", .appearance, keywords: "light dark automatic theme mode"),
        ]
        #endif
        #if os(iOS)
        items += [
            .init("Computer List", .appearance, keywords: "grid list layout cards rows"),
            .init("Touch", .controls, keywords: "direct trackpad mode finger pointer tap click"),
            .init("Direct Touch with a Mouse or Trackpad", .controls, section: "Touch", keywords: "mouse trackpad pointer"),
            .init("One-Finger Scroll in Direct Touch", .controls, section: "Touch", keywords: "scroll swipe finger drag direct touch"),
            .init("Native Touch", .controls, section: "Touch", keywords: "touch touchscreen macos 27 windows tablet pinch resize title bar real touches"),
            .init("Three-Finger Swipes", .controls, section: "Touch", keywords: "spaces desktops mission control task view gestures"),
            .init("Auto-Zoom Permission Prompts", .controls, section: "Touch", keywords: "prompt loupe zoom permission password dialog"),
            .init("Touch and Hold", .controls, keywords: "drag secondary click right click long press hold"),
            .init("Tracking Speed", .controls, section: "Trackpad", keywords: "sensitivity pointer speed fast slow"),
            .init("Scrolling Speed", .controls, section: "Trackpad", keywords: "scroll wheel fast slow"),
            .init("Reset Speeds", .controls, section: "Trackpad", keywords: "reset default tracking scrolling speed sensitivity"),
            .init("Natural Scrolling", .controls, section: "Trackpad", keywords: "scroll direction reverse"),
        ]
        #elseif os(visionOS)
        items += [
            .init("Pointer", .controls, keywords: "pinch look click drag right click scrolling speed"),
        ]
        #endif
        items += [
            .init("On-Screen Keyboard", .controls, section: "Keyboard", keywords: "unicode text keystrokes typing layout emoji"),
        ]
        #if os(iOS)
        items += [
            .init("Show Keyboard for Text Fields", .controls, section: "Keyboard", keywords: "typing automatic keyboard"),
        ]
        #endif
        items += [
            .init("Customize Control Strip", .controls, section: "Control Strip", keywords: "toolbar buttons controls edit layout"),
            .init("Shortcuts", .controls, section: "Control Strip", keywords: "keyboard shortcut hotkey keys app keys custom command skydive keep when collapsed"),
        ]
        #if os(visionOS)
        items.append(.init("Start Collapsed", .controls, section: "Control Strip", keywords: "hide minimise minimize"))
        #elseif os(macOS)
        items += [
            .init("Layout", .controls, section: "Control Strip", keywords: "vertical horizontal orientation column row dock"),
            .init("Collapse Automatically", .controls, section: "Control Strip", keywords: "hide minimise minimize collapse live mic skydive automatic"),
        ]
        #else
        items += [
            .init("Collapse Automatically", .controls, section: "Control Strip", keywords: "hide minimise minimize collapse keyboard mouse trackpad live mic skydive automatic"),
            .init("Position", .controls, section: "Control Strip", keywords: "corner move dock top bottom left right"),
            .init("Layout", .controls, section: "Control Strip", keywords: "vertical horizontal orientation column row dock"),
        ]
        if UIDevice.current.userInterfaceIdiom == .phone {
            items += [
                .init("Laptop Layout", .controls, section: "Folded Like a Laptop", keywords: "fold duo tabletop half lower half"),
            ]
        }
        if Haptics.isSupported {
            items += [.init("Haptics", .controls, keywords: "vibration feedback taps trackpad click")]
        }
        if UIDevice.current.userInterfaceIdiom == .phone {
            items += [.init("Set Up a Mouse on iPhone", .controls, section: "Mouse", keywords: "assistivetouch bluetooth")]
        }
        items += [
            .init("Middle Button", .controls, section: "Mouse", keywords: "mouse buttons wheel click"),
            .init("Back Button", .controls, section: "Mouse", keywords: "mouse side buttons"),
            .init("Forward Button", .controls, section: "Mouse", keywords: "mouse side buttons"),
            .init("Hover Moves Pointer", .controls, section: "Apple Pencil", keywords: "pencil hover pointer cursor"),
            .init("Squeeze", .controls, section: "Apple Pencil", keywords: "pencil pro"),
            .init("Double-Tap", .controls, section: "Apple Pencil", keywords: "pencil double tap"),
        ]
        #endif
        items += [
            .init("Transcribe", .dictation, keywords: "dictation speech voice macwhisper parakeet apple speech engine microphone"),
        ]
        #if canImport(FluidAudio)
        items += [
            .init("Parakeet", .dictation, keywords: "speech model download offline transcription"),
        ]
        #endif
        items += [
            .init("Save Dictation History", .dictation, keywords: "history recent dictations clear"),
            .init("Auto-Start Live Mic", .dictation, keywords: "live microphone automatic automatically casement microphone skydive zoom call mic mac windows pc vb-cable steam"),
        ]
        #if os(iOS)
        items += [
            .init("Show the Computer on a Connected Display", .externalDisplay,
                  keywords: "external display monitor tv airplay cable hdmi screen mirroring"),
        ]
        #endif
        items += [
            .init("Tailscale Account", .connection, keywords: "sign in key oauth token api devices"),
            .init("Tailscale", .connection, section: "Network", keywords: "vpn connected open tailscale manage devices"),
            .init("Local Network", .connection, keywords: "wi-fi wifi home cable lan bonjour without tailscale"),
        ]
        #if os(iOS)
        items += [
            .init("Stay Connected After Leaving", .connection, keywords: "background switch apps keep session"),
            .init("Picture in Picture", .connection, keywords: "pip floating window background multitasking video"),
            .init("Offer to Send What I Copy", .connection, section: "Clipboard", keywords: "clipboard copy paste send"),
            .init("Paste from Other Apps", .connection, section: "Clipboard", keywords: "clipboard paste permission allow"),
        ]
        #endif
        items += [
            .init("Check Availability", .connection, section: "Computer List", keywords: "status reachable online offline"),
        ]
        #if !os(macOS)
        items += [
            .init(SecuritySettings.lockTitle, .privacy, keywords: "app lock face id touch id optic id passcode lock"),
            .init("Lock", .privacy, keywords: "app lock delay immediately after minutes timeout when"),
        ]
        #endif
        items += [
            .init("Require \(PasswordConfirmation.biometryName ?? "Passcode") to Type Passwords", .privacy,
                  keywords: "type password confirm"),
            .init("Press Return After Typing Passwords", .privacy,
                  keywords: "type password return enter submit keychain always allow"),
            .init("Unlock Computers Automatically", .privacy, keywords: "unlock locked lock screen password automatic connect"),
            .init("Show Last Screen", .privacy, keywords: "last screen pictures thumbnails previews list"),
            .init("Sync with iCloud", .privacy, section: "iCloud", keywords: "icloud sync keychain devices"),
            .init("Clear Logs", .privacy, section: "Logs", keywords: "logs diagnostics delete"),
        ]
        #if !os(macOS)
        items += [
            .init("Set Up a Computer", .help, keywords: "setup install casement host pair first"),
            .init("Report a Problem", .report, keywords: "bug feedback logs report send"),
            .init("What's New", .whatsNew, keywords: "update log changelog release notes version history updates"),
            .init("About Casement", .about, keywords: "version website source code privacy policy"),
        ]
        #endif
        items += elsewhereItems
        return items
    }

    /// What's chosen for each computer, or while connected, rather than in Settings.
    private static var elsewhereItems: [SettingsSearchItem] {
        #if os(iOS)
        let session = "the session panel"
        #else
        let session = "the session menu"
        #endif
        #if os(macOS)
        let info = "Get Info"
        #else
        let info = "Info"
        #endif
        let both = "In \(session) and Edit Computer"
        return [
            .init("Open a Window", elsewhere: "In a Mac's menu and \(info)",
                  keywords: "window single app mac independent dock stage manager bring forward view only"),
            .init("App Audio", elsewhere: "In \(session) for a window",
                  keywords: "sound audio window app speakers"),
            .init("Share a Window", elsewhere: "In Casement Host on a Mac",
                  keywords: "guest browser link relay web share window clicks code server quick setup tailscale funnel safari firefox edge chrome websocket web crypto"),
            .init("Quality", elsewhere: both, keywords: "picture sharp text fluid balanced bitrate bit rate blurry smooth"),
            .init("Codec", elsewhere: "In Edit Computer", keywords: "hevc h.264 h264 video encoding"),
            .init("Curtain", elsewhere: both, keywords: "privacy black screen hide blank"),
            .init("Trackpad & Keyboard", elsewhere: "In a computer's menu and \(info)",
                  keywords: "input only companion remote keyboard trackpad iphone ipad mac pc windows system"),
            .init("System Keyboard", elsewhere: "In Trackpad & Keyboard and Laptop Layout",
                  keywords: "quickpath swipe autocorrect third-party mac keys pc keys ios keyboard"),
            .init("Live Mic", elsewhere: "In \(session)",
                  keywords: "live microphone passthrough virtual audio cable vb-cable steam streaming casement microphone skydive mac pc windows"),
            .init("Mac Audio", elsewhere: both, keywords: "sound audio speakers pc audio play music volume"),
            .init("Virtual Display", elsewhere: both, keywords: "fit display resolution betterdisplay screen size"),
            .init("Display Size", elsewhere: "In \(session)", keywords: "slider larger text more space scale zoom bigger smaller"),
            .init("Fill Windows", elsewhere: both, keywords: "window full maximize maximise"),
            .init("Siri", elsewhere: "In \(session), for a Mac", keywords: "siri voice assistant"),
            .init("Mac Password", elsewhere: "In Edit Computer", keywords: "log in login password account sign in screen sharing type password"),
            .init("Private Address", elsewhere: "In Edit Computer", keywords: "vpn address ip home network wireguard"),
            .init("Connect When Casement Opens", elsewhere: "In Edit Computer", keywords: "launch open start automatic auto connect"),
            .init("Disconnect", elsewhere: "In \(session)", keywords: "end close leave quit session"),
            .init("Sleep Display", elsewhere: "In \(session)", keywords: "wake sleep display screen off"),
            .init("Dictation Language", elsewhere: "In the dictation panel", keywords: "language speak spoken speech dictate english accent"),
        ] + selectTextItems(in: session) + windowResizeItems
    }

    private static var windowResizeItems: [SettingsSearchItem] {
        #if os(iOS)
        [.init("Resize to Fit", elsewhere: "In the session panel for a window",
               keywords: "resize fit window size shape")]
        #else
        []
        #endif
    }

    /// Select Text is for iPhone, iPad and Vision Pro, where Live Text runs.
    private static func selectTextItems(in session: String) -> [SettingsSearchItem] {
        #if os(macOS)
        []
        #else
        [
            .init("Select Text", elsewhere: "In \(session) and the control strip",
                  keywords: "copy text live text ocr recognize serial number read words picture"),
            .init("⌥Tab and ⌥Space Send ⌘Tab and ⌘Space", elsewhere: "In Edit Computer, for a Mac",
                  keywords: "option tab space command app switcher spotlight shortcut"),
        ]
        #endif
    }
}

/// What a search found: settings first, each opening its page at its row, then the help answers
/// that mention it.
struct SettingsSearchResults: View {
    let query: String
    let onSetUpComputer: () -> Void

    var body: some View {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let settings = SettingsSearchItem.all.filter { $0.matches(words) }
        let help = HelpScreen.matching(words)
        Group {
            if !settings.isEmpty {
                Section("Settings") {
                    ForEach(settings) { item in
                        if item.page == .help && item.title == "Set Up a Computer" {
                            Button(action: onSetUpComputer) { result(item) }
                                .foregroundStyle(.primary)
                        } else if item.elsewhere != nil {
                            NavigationLink {
                                HelpScreen(query: item.title)
                            } label: { result(item) }
                        } else {
                            NavigationLink {
                                item.page.destination
                                    .environment(\.settingsSearchTarget, item.title)
                            } label: { result(item) }
                        }
                    }
                }
            }
            if !help.isEmpty {
                Section("Help & FAQ") {
                    ForEach(help.prefix(6)) { entry in
                        NavigationLink {
                            HelpScreen(query: entry.question)
                        } label: {
                            Label {
                                Text(entry.question)
                            } icon: {
                                SettingsRowIcon(symbol: SettingsPage.help.symbol)
                            }
                            .labelStyle(.settingsRow)
                        }
                    }
                }
            }
        }
        .overlay {
            if settings.isEmpty && help.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    private func result(_ item: SettingsSearchItem) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                // A page found by its own name ("Report a Problem") doesn't say it twice.
                if item.path != item.title {
                    Text(item.path)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        } icon: {
            SettingsRowIcon(symbol: item.page.symbol)
        }
        .labelStyle(.settingsRow)
        .accessibilityElement(children: .combine)
    }
}

// MARK: Landing on a row

extension EnvironmentValues {
    /// The row a search result opened this page for (its `settingsAnchor`).
    @Entry var settingsSearchTarget: String?
}

extension View {
    /// Marks a Settings row that search can land on; it lights up briefly when it does.
    func settingsAnchor(_ id: String) -> some View { modifier(SettingsAnchor(id: id)) }

    /// On a Settings page: scrolls to the row a search result opened it for.
    func settingsSearchLanding() -> some View { modifier(SettingsSearchLanding()) }
}

private struct SettingsAnchor: ViewModifier {
    let id: String
    @Environment(\.settingsSearchTarget) private var target
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isLit = false

    func body(content: Content) -> some View {
        content
            .id(id)
            .listRowBackground(isLit ? Color.accentColor.opacity(0.16) : nil)
            .task(id: target) {
                guard target == id else { return }
                try? await Task.sleep(for: .milliseconds(450))
                withAnimation(reduceMotion ? nil : .easeIn(duration: 0.2)) { isLit = true }
                try? await Task.sleep(for: .seconds(1.6))
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.6)) { isLit = false }
            }
    }
}

private struct SettingsSearchLanding: ViewModifier {
    @Environment(\.settingsSearchTarget) private var target

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .task(id: target) {
                    guard let target else { return }
                    try? await Task.sleep(for: .milliseconds(300))
                    withAnimation(.smooth) { proxy.scrollTo(target, anchor: .center) }
                }
        }
    }
}
