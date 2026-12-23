import Foundation
import VantageCore

/// Launch-argument driven options for headless testing (DEBUG only):
/// `-VantageSeedHost <host>` adds a device, `-VantageAutoConnect <host>` opens a session to it,
/// `-VantagePairingCode 123456` supplies the pairing code automatically, and `-VantageInputOnly 1`
/// opens the auto-connected session as Trackpad & Keyboard.
enum ClientOptions {
    static var seedHost: String? { value(for: "-VantageSeedHost") }
    /// `-VantageLockPreview 1`: the lock screen stays up without asking for Face ID, for screenshots.
    /// `session` starts unlocked, so it can be reached from a session by leaving the app and coming back.
    static var lockPreview: Bool { value(for: "-VantageLockPreview") != nil }
    static var lockPreviewStartsUnlocked: Bool { value(for: "-VantageLockPreview") == "session" }
    static var autoConnectHost: String? { value(for: "-VantageAutoConnect") }
    /// `autoConnectHost` the first time it's asked for, then nil: the launch opens the session
    /// once, and Disconnect really goes back to the list.
    static func takeAutoConnectHost() -> String? {
        guard !autoConnectTaken else { return nil }
        autoConnectTaken = true
        return autoConnectHost
    }
    private static var autoConnectTaken = false

    /// The computer a `-VantageSeedHost`/`-VantageAutoConnect` value names: `host` or `host:port`,
    /// split as Add Computer splits it, so the port never ends up inside the saved address.
    static func seedDevice(_ text: String) -> SavedDevice? {
        (try? ConnectionAddress(host: text, port: String(VantageProtocol.defaultPort)))
            .map { SavedDevice(name: "My Mac", host: $0.host, port: $0.port) }
    }

    /// The saved computer a debug flag's `host[:port]` names.
    static func savedDevice(_ text: String, in devices: [SavedDevice]) -> SavedDevice? {
        seedDevice(text).flatMap { seed in devices.first { DeviceMerge.hasSameAddress($0, seed) } }
    }
    static var pairingCode: String? { value(for: "-VantagePairingCode") }
    static var autoConnectInputOnly: Bool { value(for: "-VantageInputOnly") == "1" }
    static var autoConnectWindow: Bool { value(for: "-VantageWindow") == "1" }
    /// `-VantageAutoConnectApp <bundleID>` opens the auto-connected session directly in App Mode.
    static var autoConnectAppBundleID: String? { value(for: "-VantageAutoConnectApp") }
    /// `-VantageIgnoreHardwareKeyboard 1`: Show Keyboard for Text Fields acts as if no keyboard
    /// were attached. A simulator reports the Mac's keyboard as attached, so without this the
    /// keyboard for text fields can't be seen there; the deck (Trackpad & Keyboard, a connected
    /// display) then shows its keys and mode switch too.
    static var ignoresHardwareKeyboard: Bool { value(for: "-VantageIgnoreHardwareKeyboard") == "1" }
    /// `-VantageReadOnlyDevices 1`: the device list (from defaults, or an argument-domain
    /// `-vantage.savedDevices`) changes in memory only and is never written back, so screenshots
    /// and manual checks leave alone the real list every Debug build shares.
    static var readOnlyDevices: Bool { value(for: "-VantageReadOnlyDevices") == "1" }
    /// `-VantageTailscaleFixture 1` serves a fictional tailnet instead of calling the API.
    static var tailscaleFixture: [TailscaleDevice]? {
        #if DEBUG
        guard ProcessInfo.processInfo.arguments.contains("-VantageTailscaleFixture") else { return nil }
        return [
            TailscaleDevice(id: "1", name: "studio-mac.example.ts.net.", hostname: "Studio Mac", os: "macOS", addresses: ["100.64.0.10", "fd7a:115c:a1e0::1"], clientVersion: "1.90.0", lastSeen: ISO8601DateFormatter().string(from: Date()), authorized: true, user: "you@example.com", tags: nil),
            TailscaleDevice(id: "2", name: "office-mac.example.ts.net.", hostname: "Office Mac", os: "macOS", addresses: ["100.64.0.11"], clientVersion: "1.90.0", lastSeen: ISO8601DateFormatter().string(from: Date().addingTimeInterval(-86_400)), authorized: true, user: "you@example.com", tags: nil),
            TailscaleDevice(id: "3", name: "desk-pc.example.ts.net.", hostname: "Desk-PC", os: "windows", addresses: ["100.64.0.20"], clientVersion: "1.90.0", lastSeen: ISO8601DateFormatter().string(from: Date()), authorized: true, user: "you@example.com", tags: nil),
            TailscaleDevice(id: "4", name: "homelab.example.ts.net.", hostname: "homelab", os: "linux", addresses: ["100.64.0.30"], clientVersion: "1.90.0", lastSeen: ISO8601DateFormatter().string(from: Date()), authorized: true, user: "you@example.com", tags: ["tag:server"]),
            TailscaleDevice(id: "5", name: "alexs-ipad.example.ts.net.", hostname: "Alex's iPad Pro", os: "iOS", addresses: ["100.64.0.40"], clientVersion: "1.90.0", lastSeen: ISO8601DateFormatter().string(from: Date()), authorized: true, user: "you@example.com", tags: nil),
        ]
        #else
        return nil
        #endif
    }

    /// `-VantageOpenTailscaleDevices 1` presents the Tailscale picker on launch (screenshots/tests).
    static var openTailscaleDevices: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-VantageOpenTailscaleDevices")
        #else
        false
        #endif
    }

    /// `-VantageOpenScreen settings|controls|…|widgets|controlStrip|controlStripMac` presents that screen
    /// on launch so it can be screenshotted without driving the UI.
    static var openScreen: DebugScreen? {
        #if DEBUG
        value(for: "-VantageOpenScreen").flatMap(DebugScreen.init(rawValue:))
        #else
        nil
        #endif
    }

    /// `-VantageOpenScreen greeting|welcome|setup` opens the first-launch flow at that screen,
    /// whatever has been seen before and whether or not computers are saved (nothing is written).
    static var firstRunScreen: String? {
        value(for: "-VantageOpenScreen").flatMap { ["greeting", "welcome", "setup"].contains($0) ? $0 : nil }
    }
    /// `-VantageFirstLaunch 1` forgets the welcome and setup were ever seen and starts from the
    /// greeting, as a fresh install would (saved computers stay).
    static var forcesFirstLaunch: Bool { value(for: "-VantageFirstLaunch") == "1" }
    /// `-VantageTailscaleOff 1` reports Tailscale as off on this device until the app next comes
    /// back to the front, as if it had been turned on in the Tailscale app meanwhile (setup walks).
    static var tailscaleStartsOff: Bool { value(for: "-VantageTailscaleOff") == "1" }

    /// `-VantageDictationFixture listening|paused|review|interrupted|sent|sentReturn|macTranscribing|macReview|failed|download` shows the
    /// dictation panel in that state once connected, without opening the microphone (screenshots).
    static var dictationFixture: String? { value(for: "-VantageDictationFixture") }
    /// `-VantageDictationSpeak "text"` dictates synthesized speech to the Mac engine once connected.
    static var dictationSpeech: String? { value(for: "-VantageDictationSpeak") }
    /// `-VantageMacAudio 1|0` overrides the saved Mac Audio choice for this launch (tests).
    static var macAudio: Bool? { value(for: "-VantageMacAudio").map { $0 == "1" } }
    /// `-VantageSendTestFile <bytes>` queues a file of random bytes for the Mac once the file
    /// channel is up (the Files picker can't be scripted in UI tests).
    static var sendTestFileBytes: Int? { value(for: "-VantageSendTestFile").flatMap(Int.init) }
    /// `sendTestFileBytes` once per launch (the device list queues it when there's no session).
    static func takeSendTestFileBytes() -> Int? {
        guard !sendTestFileTaken else { return nil }
        sendTestFileTaken = true
        return sendTestFileBytes
    }
    private static var sendTestFileTaken = false
    /// `-VantageSlowFiles <ms>` pauses that long before each 256 KiB chunk the app sends.
    static var slowFilesMillis: Int? { value(for: "-VantageSlowFiles").flatMap(Int.init) }
    /// `-VantageDropHint 1` shows the "Drop to send" hint without a drag (screenshots).
    static var dropHintFixture: Bool { value(for: "-VantageDropHint") == "1" }
    /// `-VantagePointerProbe 1` exposes the Mac pointer position the app last sent as the value of
    /// an invisible `session.pointerProbe` element, so UI tests can check edges with a hover.
    static var pointerProbe: Bool { value(for: "-VantagePointerProbe") == "1" }
    /// `-VantageHapticProbe 1` lists the haptics played so far as the value of an invisible
    /// `session.hapticProbe` element. Pair it with `-VantageForceHaptics 1` on iPad.
    static var hapticProbe: Bool { value(for: "-VantageHapticProbe") == "1" }
    /// `-VantageReportLoss <seconds>`: the session reports a lost frame in every feedback window for
    /// that long after connecting, so the host lowers the picture as it would on a bad link and the
    /// session panel's status line can be seen saying so, then clearing.
    static var reportLossSeconds: Int? { value(for: "-VantageReportLoss").flatMap(Int.init) }
    /// `-VantageDropFirstKeyframe 1`: the first keyframe never reaches the decoder, which then draws
    /// the frames after it on blank grey as one that lost its reference picture would, so the
    /// picture's own repair (`PictureCheck`) can be watched.
    static var dropsFirstKeyframe: Bool { value(for: "-VantageDropFirstKeyframe") == "1" }
    /// `-VantageSkipPasswordConfirmation 1` types saved passwords without asking for Face ID
    /// (simulators and UI tests, which can't answer the prompt).
    /// `-VantageHostStatus locked` (or `secure`) shows every status the host sends as a lock screen
    /// (or a secure field), for the status banner's Unlock and Approve with a synthetic host;
    /// `lockscreen` as a lock screen Casement Host can type at (a PC with its service).
    static var hostStatusFixture: String? { value(for: "-VantageHostStatus") }
    static var skipsPasswordConfirmation: Bool { value(for: "-VantageSkipPasswordConfirmation") == "1" }
    /// `-VantageLogInFixture 1`: Screen Sharing answers on every computer (port 5900 isn't
    /// checked), and Log In types nothing and succeeds after a second. With no host listening yet,
    /// a session's connecting screen then offers Log In; start the host to see it connect by itself.
    static var logInFixture: Bool { value(for: "-VantageLogInFixture") == "1" }

    /// `-VantageLoopbackIsPrivate 1`: a computer saved at 127.0.0.1 meets the rules of a home-network
    /// or VPN address (encryption required, no six-digit code, no key learned from the network), so a
    /// test against a synthetic host started with `--loopback-as-private` runs them.
    static var loopbackIsPrivate: Bool { value(for: "-VantageLoopbackIsPrivate") == "1" }

    /// `-VantageDemoRoutes 1`: a test host on loopback is named by its route (Tailscale) wherever a
    /// route shows, instead of "This Mac", so update-log pictures read as a real computer's.
    nonisolated static var demoRoutes: Bool {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-VantageDemoRoutes"), index + 1 < args.count else { return false }
        return args[index + 1] == "1"
        #else
        return false
        #endif
    }
    /// `-VantageDemoICloud 1`: Settings' header says "Synced with iCloud", as on a device signed in
    /// to iCloud (a simulator isn't); nothing else changes.
    static var demoICloud: Bool { value(for: "-VantageDemoICloud") == "1" }
    /// A DEBUG test host on loopback that `-VantageDemoRoutes 1` names as a Tailscale computer.
    nonisolated static func isDemoLoopback(_ host: String) -> Bool {
        demoRoutes && ["127.0.0.1", "::1", "localhost"].contains(host)
    }
    /// An address as the connection figures show it: with `-VantageDemoRoutes 1`, a loopback test
    /// host's reads as a made-up Tailscale address.
    static func shownAddress(_ address: String?) -> String? {
        guard let address, isDemoLoopback(address) else { return address }
        return "100.64.0.10"
    }
    /// `-VantageAddressTestFixture <ms>`: Edit Computer's Private Address test answers "Reached in
    /// <ms> ms" without going to the network, and stays on it instead of saving (pictures).
    static var addressTestFixtureMillis: Int? { value(for: "-VantageAddressTestFixture").flatMap(Int.init) }

    #if DEBUG
    /// `-VantageAccountPairingItem <token>`: the Apple Account pairing item a synthetic host printed
    /// (`--account-pairing --print-account-pairing`), read in place of iCloud Keychain, so a
    /// simulator pairs without a code over loopback (`AccountPairingItems`).
    static var accountPairingItem: AccountPairingSecret? { value(for: "-VantageAccountPairingItem").flatMap(AccountPairingSecret.init(debugToken:)) }
    #endif

    static var seedSampleDevices: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-VantageSeedSamples")
        #else
        false
        #endif
    }

    private static func value(for flag: String) -> String? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
        return args[index + 1]
        #else
        return nil
        #endif
    }
}

/// Screens that `-VantageOpenScreen` can present directly (DEBUG only).
enum DebugScreen: String, Identifiable {
    case settings, controls, security, help, about, tailscale, tailscaleOAuth, tailscaleToken, addDevice, widgets
    /// The controls editor for the default layout, and for the first saved Mac.
    case controlStrip, controlStripMac
    /// The controls editor and the Edit sheet for the first saved PC (`-VantageSeedSamples 1` has one).
    case controlStripPC, editPC
    /// The Transfers sheet with one row in each state.
    case transfers
    /// Settings › Help › Report a Problem (with `-VantageWriteReport 1` it also writes the report to tmp/Report).
    case report
    /// Settings › What's New, the whole update log (`-VantageWhatsNew` shows the sheet after an update).
    case whatsNew
    /// The other Settings pages, and the Edit sheet for the first saved Mac.
    case appearance, connection, dictation, externalDisplay, editMac
    /// The pairing prompt over black, for a Mac (`pairing`) and a PC (`pairingPC`).
    case pairing, pairingPC
    var id: String { rawValue }
}
