import Foundation

// What's New: the update log in Settings (Help on a Mac), and the sheet that shows the newest release
// once after an update. The words live here, the views in `UI/WhatsNewView.swift`.

/// Where an entry applies, so nobody reads about a feature their device doesn't have.
nonisolated struct WhatsNewPlatforms: OptionSet, Sendable, Equatable, Hashable {
    let rawValue: Int

    static let iOS = WhatsNewPlatforms(rawValue: 1 << 0)
    static let macOS = WhatsNewPlatforms(rawValue: 1 << 1)
    static let visionOS = WhatsNewPlatforms(rawValue: 1 << 2)
    static let all: WhatsNewPlatforms = [.iOS, .macOS, .visionOS]

    static var current: WhatsNewPlatforms {
        #if os(macOS)
        .macOS
        #elseif os(visionOS)
        .visionOS
        #else
        .iOS
        #endif
    }
}

nonisolated enum WhatsNewSectionKind: Sendable, Equatable {
    case new, improved, fixed

    var title: String {
        switch self {
        case .new: String(localized: "New")
        case .improved: String(localized: "Improved")
        case .fixed: String(localized: "Fixed")
        }
    }
}

nonisolated struct WhatsNewEntry: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let detail: String
    let symbolName: String
    var platforms: WhatsNewPlatforms = .all
    /// Who reported or built it ("Thanks to @someone (#12)"), and the issue or pull request.
    var credit: String?
    var creditURL: URL?
}

nonisolated struct WhatsNewSection: Identifiable, Sendable, Equatable {
    let id: String
    let kind: WhatsNewSectionKind
    let entries: [WhatsNewEntry]

    func entries(for platform: WhatsNewPlatforms) -> [WhatsNewEntry] {
        entries.filter { !$0.platforms.isDisjoint(with: platform) }
    }
}

nonisolated struct WhatsNewRelease: Identifiable, Sendable, Equatable {
    /// What "seen" is remembered by: a new id shows the sheet once more.
    let id: String
    let version: String
    let dateLabel: String
    let title: String
    let subtitle: String
    let sections: [WhatsNewSection]
    var releaseNotesURL: URL = WhatsNewCatalog.releasesURL
    /// Off for a release worth listing but not worth a sheet.
    var isAutoPresentEnabled = true

    /// The sections with something to say on `platform`, holding only its entries.
    func visibleSections(for platform: WhatsNewPlatforms = .current) -> [WhatsNewSection] {
        sections.compactMap { section in
            let entries = section.entries(for: platform)
            return entries.isEmpty ? nil : WhatsNewSection(id: section.id, kind: section.kind, entries: entries)
        }
    }
}

/// Every release the app describes, newest first.
///
/// Adding one: put a `WhatsNewRelease` at the top of `releases` with a new `id` (the version, or
/// "1.8-22" when a later TestFlight build of the same version deserves its own sheet). Only merged
/// work goes in: an open pull request waits until it lands. The writing rules are in
/// `docs/guide/releases.md`, What's New.
nonisolated enum WhatsNewCatalog {
    static let releasesURL = URL(string: "https://github.com/dlev02/Casement/releases")!
    static let thankYouNote = "Thanks to everyone using Casement, testing builds on TestFlight, opening issues, and sending pull requests on GitHub. Your bug reports and ideas make every release sharper."

    static var current: WhatsNewRelease { releases[0] }

    static let releases: [WhatsNewRelease] = [
        WhatsNewRelease(
            id: "1.7-23", version: "1.7", dateLabel: "December 2026",
            title: "Skydive on Mac",
            subtitle: "New Mac shortcuts for Skydive use ⌘Space. If you saved ⌃Space in build 22, change it in Settings › Controls › Shortcuts › Skydive. Update Casement Host to 1.24 if you also use Raycast.",
            sections: [
                WhatsNewSection(id: "1.7-new", kind: .new, entries: [
                    WhatsNewEntry(
                        id: "1.7-apple-watch", title: "Apple Watch Companion App",
                        detail: "Wake, unlock, lock, and sleep any of your saved Macs or PCs right from your wrist. If it doesn't appear on your watch automatically, open the Watch app on iPhone to install Casement.",
                        symbolName: "applewatch", platforms: [.iOS]),
                    WhatsNewEntry(
                        id: "1.7-pip", title: "Picture in Picture",
                        detail: "Keep a live floating window of your computer open when you switch apps. It starts automatically when leaving Casement (Settings › Connection › Picture in Picture) or from the session panel, and stops right away when App Lock engages.",
                        symbolName: "pip.enter", platforms: [.iOS]),
                    WhatsNewEntry(
                        id: "1.7-live-mic", title: "Live Mic and Auto-Start",
                        detail: "Stream your iPhone or iPad mic into apps like OpenAI Skydive, Zoom, or Discord from the session panel, with a live meter, Mute, and Stop. Auto-Start Live Mic (Settings › Dictation › Auto-Start Live Mic) begins when a Mac app uses Casement Microphone or a Windows app uses VB-CABLE or Steam Streaming Microphone, and stops when it finishes (needs Casement Host 1.23). Set up Casement Host on Mac during first-run setup or Settings › Dictation (with optional Switch Default Input While Connected), or pick a cable on Windows in General › Live microphone.",
                        symbolName: "waveform.circle", platforms: [.iOS]),
                    WhatsNewEntry(
                        id: "1.7-skydive-shortcut", title: "Skydive Shortcut Preset",
                        detail: "Add a ready-made Skydive shortcut (⌘Space on Mac, Ctrl+Space on Windows) in Settings › Controls › Shortcuts. It shows up in App Keys and can be pinned to your control strip in Settings › Controls › Customize Control Strip.",
                        symbolName: "waveform"),
                    WhatsNewEntry(
                        id: "1.7-window-buttons", title: "Enlarged Mac Window Buttons",
                        detail: "In Direct Touch, tap near a Mac window's red, yellow, or green buttons to open a larger floating bubble for Close, Minimize, and Zoom or Exit Full Screen. Needs Casement Host 1.22 or later on the Mac.",
                        symbolName: "macwindow", platforms: [.iOS]),
                    WhatsNewEntry(
                        id: "1.7-system-keyboard", title: "System Keyboard in Trackpad & Keyboard",
                        detail: "Portrait iPhone now defaults to the native System Keyboard—with swipe typing, autocorrect, and Casement's modifier row—in Trackpad & Keyboard and Laptop Layout. Tap the selected keyboard button again, touch and hold it, or open the session panel to switch between System Keyboard and Mac/PC Keys.",
                        symbolName: "keyboard", platforms: [.iOS]),
                    WhatsNewEntry(
                        id: "1.7-option-tab-space", title: "⌥Tab and ⌥Space for Mac",
                        detail: "Turn on ⌥Tab and ⌥Space Send ⌘Tab and ⌘Space in Edit Computer for a Mac so hardware keyboards can switch apps and open Spotlight or launchers without iPadOS intercepting ⌘Tab and ⌘Space.",
                        symbolName: "command", platforms: [.iOS, .visionOS],
                        credit: "Thanks to @jainnam-1993 (#62)", creditURL: URL(string: "https://github.com/dlev02/Casement/pull/62")),
                    WhatsNewEntry(
                        id: "1.7-password-return", title: "Optional Return After Passwords",
                        detail: "Turn off Press Return After Typing Passwords in Settings › Privacy & Security when you need to click Always Allow or another button in a macOS Keychain prompt. Lock screens still submit automatically.",
                        symbolName: "return"),
                ]),
                WhatsNewSection(id: "1.7-improved", kind: .improved, entries: [
                    WhatsNewEntry(
                        id: "1.7-default-display-audio", title: "Virtual Display and Sound On by Default",
                        detail: "Virtual Display for Macs and Mac/PC Audio are now on by default—including for existing installs that hadn't turned them off. Turn Virtual Display off per Mac in the session panel, Session menu, or Edit Computer, and mute audio anytime in the session panel, control strip, or Edit Computer.",
                        symbolName: "slider.horizontal.3"),
                    WhatsNewEntry(
                        id: "1.7-default-direct-touch", title: "Direct Touch Is Now the Default",
                        detail: "iPhone and iPad now default to Direct Touch—including for existing installs that hadn't chosen Trackpad—and Touch settings note which toggles Native Touch replaces. Switch back to Trackpad anytime in the session panel or Settings › Controls › Touch.",
                        symbolName: "hand.tap", platforms: [.iOS]),
                    WhatsNewEntry(
                        id: "1.7-ipad-more-space", title: "Sharper Mac Display on iPadOS More Space",
                        detail: "At Default Display Size, a Mac's virtual display now matches an iPad's exact physical pixels when iPadOS More Space is on.",
                        symbolName: "aspectratio", platforms: [.iOS],
                        credit: "Thanks to @jainnam-1993 (#63)", creditURL: URL(string: "https://github.com/dlev02/Casement/pull/63")),
                    WhatsNewEntry(
                        id: "1.7-pc-touch-and-speeds", title: "Windows Native Touch, Live Mic & Faster Startup",
                        detail: "PCs running Casement Host 1.23 get native multi-touch with cursor hiding (Settings › Controls › Touch › Native Touch), Trackpad & Keyboard mode, Mac-matched scroll speed, automatic Live Mic on paired cables, faster startup, and cleaner handoffs. On iPhone and iPad, override speeds per computer in Edit Computer › Controls › Speeds.",
                        symbolName: "hand.draw"),
                    WhatsNewEntry(
                        id: "1.7-dictate-label", title: "Microphone Renamed to Dictate",
                        detail: "The session panel's dictation tile is now labeled Dictate so it's easier to tell apart from Live Mic.",
                        symbolName: "mic.fill", platforms: [.iOS]),
                    WhatsNewEntry(
                        id: "1.7-hover-and-disconnect", title: "Hover Highlights and Cleaner Disconnects",
                        detail: "The session panel and control strip now highlight on pointer hover on iPad, with a new Hover Moves Pointer toggle in Settings › Controls › Apple Pencil. Mac connections start faster, Disconnect is now red, and disconnecting on purpose removes the virtual display right away (with Restore Display in Casement Host if one stays active).",
                        symbolName: "cursorarrow.rays"),
                ]),
                WhatsNewSection(id: "1.7-fixed", kind: .fixed, entries: [
                    WhatsNewEntry(
                        id: "1.7-direct-touch-timing", title: "Faster Direct Touch Scrolling, Drags & Stability",
                        detail: "Direct Touch scrolling and dragging start sooner with less lag, long presses no longer crash Mac apps, and swiping across the screen no longer triggers Dictate by mistake. Needs Casement Host 1.23 on the Mac.",
                        symbolName: "hand.point.up.left", platforms: [.iOS],
                        credit: "Thanks to @Jingyan-Hsu (#66)", creditURL: URL(string: "https://github.com/dlev02/Casement/issues/66")),
                    WhatsNewEntry(
                        id: "1.7-pointer-modifiers", title: "No More Accidental Zooming After ⌘Tab on iPad",
                        detail: "Trackpad and mouse-wheel scrolling on iPad no longer get stuck holding modifiers and zooming pages after switching apps with ⌘Tab.",
                        symbolName: "computermouse", platforms: [.iOS],
                        credit: "Thanks to @jainnam-1993 (#61)", creditURL: URL(string: "https://github.com/dlev02/Casement/pull/61")),
                    WhatsNewEntry(
                        id: "1.7-live-mic-stall", title: "Live Mic Audio Stall Recovery",
                        detail: "Live Mic now recovers cleanly on both Mac and Windows after an audio stall or interruption instead of going silent until restarted. Needs Casement Host 1.23.",
                        symbolName: "waveform.path", platforms: [.iOS]),
                    WhatsNewEntry(
                        id: "1.7-host-menu-wrapping", title: "Menu Bar Alert Wrapping",
                        detail: "Needs Attention alerts in Casement Host on your Mac—such as \"Virtual display is still active\" beside Restore Display—now wrap cleanly instead of cutting off.",
                        symbolName: "menubar.rectangle", platforms: [.macOS]),
                    WhatsNewEntry(
                        id: "1.7-ime-composition", title: "International Typing on iPhone & iPad",
                        detail: "Japanese, Chinese, Korean, and dead-key input now compose cleanly and commit properly on the on-screen keyboard.",
                        symbolName: "globe", platforms: [.iOS],
                        credit: "Thanks to @8ega4 (#57)", creditURL: URL(string: "https://github.com/dlev02/Casement/issues/57")),
                    WhatsNewEntry(
                        id: "1.7-ipad-scroll-right-click", title: "iPad Scrolling and Right-Clicks",
                        detail: "Swiping and scrolling on iPad no longer pop up the keyboard by mistake, and two-finger tap right-clicks in Direct Touch are more reliable.",
                        symbolName: "keyboard.chevron.compact.down", platforms: [.iOS]),
                    WhatsNewEntry(
                        id: "1.7-mac-keychain-prompts", title: "Fewer Keychain Prompts on Mac",
                        detail: "Stopped repeated macOS Keychain access prompts when running Casement on a Mac.",
                        symbolName: "key.radiowaves.forward", platforms: [.macOS]),
                ]),
            ]),
        WhatsNewRelease(
            id: "1.6", version: "1.6", dateLabel: "December 2026",
            title: "Single Windows & Faster Streaming",
            subtitle: "Open individual Mac windows on any device, share one in a browser with a relay you run, and stream with lower latency and faster file transfers. (Builds 18–20)",
            sections: [
                WhatsNewSection(id: "1.6-new", kind: .new, entries: [
                    WhatsNewEntry(
                        id: "1.6-open-window", title: "Open a Single Mac Window",
                        detail: "Choose Open a Window… on a paired Mac to control just one app window while the rest of the desktop stays put, complete with App Audio and Resize to Fit on iPhone and iPad. Search from the toolbar, navigate with arrow keys and Return, refresh with ⌘R, and use the red Disconnect button to leave the window running. Needs Casement Host 1.18 or later.",
                        symbolName: "macwindow.on.rectangle"),
                    WhatsNewEntry(
                        id: "1.6-share-window", title: "Browser Window Sharing",
                        detail: "Choose Share a Window… in Casement Host on a Mac to send a temporary browser link through a Casement Relay server you run yourself (with guided Quick Setup over Tailscale Funnel in Host 1.19). Guests start in View Only until you confirm their six-digit code to allow clicks.",
                        symbolName: "person.badge.plus", platforms: [.macOS]),
                    WhatsNewEntry(
                        id: "1.6-clipboard-menu", title: "Clearer Paste Menu",
                        detail: "The Clipboard button now lets you choose Paste from Mac (or PC), Paste from This Device, or Send Clipboard without pasting. You'll find the same choices under Files & Clipboard in the session panel and in the Mac's Session menu.",
                        symbolName: "doc.on.clipboard"),
                ]),
                WhatsNewSection(id: "1.6-improved", kind: .improved, entries: [
                    WhatsNewEntry(
                        id: "1.6-faster-streaming", title: "Faster Streaming, Audio, and Transfers",
                        detail: "Leaner decoding, steadier frame pacing, and better audio jitter handling keep motion smoother up to 120 fps, while file transfers keep more data in flight and run at full speed in files-only sessions. Pairs best with Casement Host 1.20 on Mac and Windows.",
                        symbolName: "bolt.fill"),
                    WhatsNewEntry(
                        id: "1.6-unlimited-dictation", title: "Dictate Without Time Limits",
                        detail: "Dictation no longer stops after five or ten minutes—it records in pieces at natural pauses and keeps everything heard so far if interrupted, with warnings kept visible above the keyboard on sideways iPhone and iPad.",
                        symbolName: "waveform"),
                    WhatsNewEntry(
                        id: "1.6-rotation-and-strip", title: "Faster iPhone Rotation and Tighter Strip",
                        detail: "Rotating an iPhone with Fit Display and Fill Windows resizes the front Mac window before the new frame arrives (needs Host 1.19). In landscape, the floating control strip now hugs the open screen edge cleanly while clearing the Dynamic Island.",
                        symbolName: "aspectratio", platforms: [.iOS]),
                    WhatsNewEntry(
                        id: "1.6-safer-unlock", title: "Faster, Safer Unlock and Hidden PC Prompts",
                        detail: "Face ID unlock starts sooner and stops typing if focus moves to a different field, and the connecting card stays up until unlocked. On a PC, hidden prompts (such as passkey dialogs) explain what's happening and offer an Esc button to cancel.",
                        symbolName: "lock.shield"),
                ]),
                WhatsNewSection(id: "1.6-fixed", kind: .fixed, entries: [
                    WhatsNewEntry(
                        id: "1.6-paste-and-polish", title: "Paste Ordering and Large Text Layout",
                        detail: "Pasting images or rich clipboard content on Mac now preserves shortcut modifiers and keystroke order if you keep typing right away. Password and Windows prompt banners stack cleanly at the largest text sizes.",
                        symbolName: "checkmark.circle"),
                ]),
            ]),
        WhatsNewRelease(
            id: "1.5", version: "1.5", dateLabel: "December 2026",
            title: "Send Photos & Reliable Dictation",
            subtitle: "Pick photos and videos straight from Photos, send dictated messages whole in chat apps, and enjoy a smoother Mac app. (Build 17)",
            sections: [
                WhatsNewSection(id: "1.5-new", kind: .new, entries: [
                    WhatsNewEntry(
                        id: "1.5-send-photos", title: "Send Photos Straight from Photos",
                        detail: "Send Photos… now sits beside Send Files… in the control strip, session panel, computer menu, Info, and Transfers. Pick several photos or videos at once—each keeps its original name and format and resumes if interrupted.",
                        symbolName: "photo.on.rectangle", platforms: [.iOS]),
                ]),
                WhatsNewSection(id: "1.5-improved", kind: .improved, entries: [
                    WhatsNewEntry(
                        id: "1.5-dictation-send", title: "Dictation That Sends Whole Messages",
                        detail: "Send ⏎ now waits for typed text to settle so Slack, Discord, and other Electron apps submit the whole message (needs Casement Host 1.15). On iPad, Mac, and Vision Pro the buttons are labelled Send ⏎ and Send, and the iPad minimap steps aside while dictating with the keyboard up.",
                        symbolName: "mic.fill"),
                    WhatsNewEntry(
                        id: "1.5-mac-polish", title: "Cleaner Computer List and Sidebar",
                        detail: "Casement on a Mac no longer lists itself as a computer to control, Sort shows Name, Last Connected, and Most Used directly without a submenu, and opening or closing the Mac sidebar is smooth.",
                        symbolName: "sidebar.left", platforms: [.macOS]),
                    WhatsNewEntry(
                        id: "1.5-smaller-polish", title: "Banner and Settings Polish",
                        detail: "The \"… is ready\" banner after Log In with Screen Sharing has a rounded Connect button and an × to dismiss it, and Settings rows now use clean accent-colored icons.",
                        symbolName: "slider.horizontal.3"),
                ]),
                WhatsNewSection(id: "1.5-fixed", kind: .fixed, entries: [
                    WhatsNewEntry(
                        id: "1.5-home-reconnect", title: "First-Try Home Network Reconnects",
                        detail: "Reconnecting on your local network right after disconnecting now works on the first try, giving a Mac finishing handoff or waking its display enough time to answer.",
                        symbolName: "arrow.clockwise"),
                ]),
            ]),
        WhatsNewRelease(
            id: "1.4", version: "1.4", dateLabel: "December 2026",
            title: "Native Touch & Select Text",
            subtitle: "Send real multi-touch to macOS 27, copy text straight off the frozen screen, and move sessions cleanly between devices. (Builds 15–16)",
            sections: [
                WhatsNewSection(id: "1.4-new", kind: .new, entries: [
                    WhatsNewEntry(
                        id: "1.4-native-touch", title: "Native Touch on macOS 27",
                        detail: "On a Mac running macOS 27 with Casement Host 1.13 or later, Direct Touch sends your fingers as real touches—drag title bars, resize edges, pinch to zoom, and touch and hold for context menus. Toggle it under Settings › Controls › Touch › Native Touch.",
                        symbolName: "hand.tap", platforms: [.iOS]),
                    WhatsNewEntry(
                        id: "1.4-select-text", title: "Select Text",
                        detail: "Freeze the computer's screen and copy unselectable text—like serial numbers, dialog labels, or words in images—on your device with Apple's Live Text. Find it in the session panel under Files & Clipboard, add it in Customize Control Strip, press ⌃⌥⌘S on a hardware keyboard, or open it from the session menu on Vision Pro.",
                        symbolName: "text.viewfinder", platforms: [.iOS, .visionOS]),
                    WhatsNewEntry(
                        id: "1.4-handoff", title: "One Device per Screen",
                        detail: "Opening a computer's screen on a second device hands it over cleanly. The previous device shows Now on ⟨device⟩ with a Use Here button to take it back, while file transfers and availability checks never interrupt the screen. Needs Casement Host 1.13.",
                        symbolName: "rectangle.on.rectangle"),
                ]),
                WhatsNewSection(id: "1.4-improved", kind: .improved, entries: [
                    WhatsNewEntry(
                        id: "1.4-connecting-card", title: "One Connecting Card",
                        detail: "While connecting, a single centered card over a blurred last screen shows each step and how long it took, with Cancel as the one button until the picture arrives.",
                        symbolName: "desktopcomputer"),
                    WhatsNewEntry(
                        id: "1.4-dictation-search", title: "Instant Dictation Unmute and Search Toggle",
                        detail: "Paused dictation microphones stay ready for 15 seconds so unmuting is instant, especially with AirPods. Tapping Search again now closes Raycast on a Mac and Windows Search on a PC (needs Host 1.13).",
                        symbolName: "waveform"),
                ]),
                WhatsNewSection(id: "1.4-fixed", kind: .fixed, entries: [
                    WhatsNewEntry(
                        id: "1.4-connecting-and-unlock", title: "Stuck Connections and First-Try Unlock",
                        detail: "Heavy video traffic can no longer starve Mac status messages and leave a phone stuck on Connecting, and unlocking waits long enough after Screen Sharing starts so the first try succeeds. Needs Casement Host 1.14.",
                        symbolName: "lock.shield"),
                    WhatsNewEntry(
                        id: "1.4-dictation-airpods", title: "AirPods Dictation Fallback",
                        detail: "Switching to AirPods or another Bluetooth headset mid-dictation now keeps recording—and falls back to the device microphone if the headset sends silence.",
                        symbolName: "mic.fill"),
                    WhatsNewEntry(
                        id: "1.4-keyboard-and-strip", title: "Keyboard Opening and Control Strip",
                        detail: "Opening Spotlight, Raycast, Search, Start, or shortcuts like ⌘L and ⌘F brings up the keyboard automatically (unless you dismissed it). On iPhone, the collapsed control strip keeps the ⋯ button and banners sit cleanly beneath it.",
                        symbolName: "keyboard", platforms: [.iOS]),
                ]),
            ]),
    ]
}

nonisolated enum WhatsNewDecision: Equatable, Sendable {
    /// Show the sheet.
    case present
    /// A new install: nothing changed for this person, so the release counts as seen.
    case recordFreshInstall
    case skip
}

/// When the sheet shows by itself: once per release, on each device. Pure, so it can be tested.
nonisolated enum WhatsNewPolicy {
    /// In this device's own defaults, never iCloud: each device is updated, and says so, by itself.
    static let lastSeenReleaseIDKey = "vantage.whatsNew.lastSeenReleaseID"
    /// `-VantageWhatsNew` (DEBUG): shows the sheet on this launch, whatever was seen before.
    static let forceLaunchFlag = "-VantageWhatsNew"

    /// Keys Casement writes by itself on a first launch, which say nothing about earlier use.
    private static let launchWrittenKeys: Set<String> = [
        lastSeenReleaseIDKey, "vantage.controlStripStandardVersion", "vantage.iCloudSync", "vantage.secretsFilledIn",
        "vantage.defaultsMigrated.directTouchV1",
    ]
    private static let launchWrittenPrefix = "vantage.firstRun."

    static func evaluate(currentReleaseID: String, lastSeenReleaseID: String?, hasExistingUserData: Bool,
                         isAutoPresentEnabled: Bool = true, forcePresentation: Bool = false,
                         suppressAutoPresentation: Bool = false) -> WhatsNewDecision {
        let current = currentReleaseID.trimmingCharacters(in: .whitespacesAndNewlines)
        if current.isEmpty { return .skip }
        if forcePresentation { return .present }
        if suppressAutoPresentation || !isAutoPresentEnabled { return .skip }
        if let lastSeenReleaseID { return lastSeenReleaseID == current ? .skip : .present }
        return hasExistingUserData ? .present : .recordFreshInstall
    }

    /// A launch that a test or a screenshot set up with another debug flag or an overridden setting.
    static func hasCompetingLaunchArgument(in arguments: [String]) -> Bool {
        arguments.contains { ($0.hasPrefix("-Vantage") || $0.hasPrefix("-vantage.")) && $0 != forceLaunchFlag }
    }

    /// Whether Casement was used on this device before: a saved computer, or any setting chosen.
    static func hasPriorPersistedPreference(in keys: some Sequence<String>) -> Bool {
        keys.contains { $0.hasPrefix("vantage.") && !launchWrittenKeys.contains($0) && !$0.hasPrefix(launchWrittenPrefix) }
    }
}

/// What this device has seen, and whether this launch shows the sheet.
@MainActor
enum WhatsNewStore {
    private static var hadPriorPreferences = false
    /// Once per launch, over every window, so closing a session or the sheet doesn't bring it back.
    private static var hasPresented = false

    /// Called first thing at launch: what was saved before anything else in this launch writes.
    static func captureLaunchBaseline(in defaults: UserDefaults = .standard,
                                      domainName: String? = Bundle.main.bundleIdentifier) {
        let saved = domainName.flatMap { defaults.persistentDomain(forName: $0) } ?? [:]
        hadPriorPreferences = WhatsNewPolicy.hasPriorPersistedPreference(in: saved.keys)
    }

    static var lastSeenReleaseID: String? { UserDefaults.standard.string(forKey: WhatsNewPolicy.lastSeenReleaseIDKey) }

    static func markSeen(_ release: WhatsNewRelease, in defaults: UserDefaults = .standard) {
        defaults.set(release.id, forKey: WhatsNewPolicy.lastSeenReleaseIDKey)
    }

    /// The first-launch flow is ending: this release is where the person starts.
    static func recordFreshInstall(_ release: WhatsNewRelease, in defaults: UserDefaults = .standard) {
        markSeen(release, in: defaults)
    }

    static var shouldForcePresentation: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains(WhatsNewPolicy.forceLaunchFlag)
        #else
        false
        #endif
    }

    /// The release to show now, if any. A new install is recorded here instead of shown.
    static func evaluateAutoPresentation(hasComputers: Bool, isFirstRunActive: Bool, isSuppressed: Bool) -> WhatsNewRelease? {
        guard !hasPresented else { return nil }
        let release = WhatsNewCatalog.current
        let decision = WhatsNewPolicy.evaluate(
            currentReleaseID: release.id, lastSeenReleaseID: lastSeenReleaseID,
            hasExistingUserData: hasComputers || hadPriorPreferences,
            isAutoPresentEnabled: release.isAutoPresentEnabled, forcePresentation: shouldForcePresentation,
            suppressAutoPresentation: isSuppressed || isFirstRunActive
                || WhatsNewPolicy.hasCompetingLaunchArgument(in: ProcessInfo.processInfo.arguments))
        switch decision {
        case .present:
            hasPresented = true
            return release
        case .recordFreshInstall:
            recordFreshInstall(release)
            return nil
        case .skip:
            return nil
        }
    }
}
