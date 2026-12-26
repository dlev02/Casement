import Foundation
import VantageCore

/// Launch-argument driven options, mostly for headless testing.
///
/// - `--synthetic-capture`: stream a rendered test pattern instead of the real display.
/// - `--pairing-code 123456`: use a fixed pairing code instead of a random one.
/// - `--open-settings dictation|files`: open the Settings window on that tab at launch (screenshots).
/// - `--send-file-on-connect /path`: send that file to each client whose file channel attaches
///   (tests the Mac → iPad direction without the open panel).
/// - `--receive-folder /path`: save received files there instead of Downloads (or the synthetic
///   temp folder), so tests never touch the real Downloads.
/// - `--arrival-actions`: run the real arrival path (notification, on-screen notice, Finder) for a
///   synthetic host too; it's skipped there otherwise.
/// - `--preview-arrival /path[,/path…]`: show the on-screen arrival notice for those files at launch.
/// - `--appearance light|dark`: force the host's own windows into one appearance (screenshots).
/// - `--open-setup`: show the first-run setup window at launch as a preview: nothing it shows is
///   saved (setup isn't marked done, Start at Login isn't changed). Screenshots.
/// - `--open-menu`: show the menu bar popover's content in a window too (screenshots when the
///   menu bar is too crowded to show the item).
/// - `--menu-shot /path.png`: with `--open-menu`, write that window's content to the file every
///   two seconds, drawn by the app itself: a look at the menu from a terminal that has no Screen
///   Recording permission (the glass behind it isn't in the picture).
/// - `--log-input-events`: log the key and click events reaching the session (`InputEventLog`)
///   and the path the injector sent each one by (virtual HID or CGEvent).
/// - `--input-path hid|cgevent`: send input only through CGEvents, or say loudly when the virtual
///   HID devices can't be made (`InputPathChoice`; on its own the host uses them when it can).
/// - `--input-script /path`: play a file of pointer and key steps through a real injector at
///   launch, then quit (`InputScript`): checks the input paths without a device or a session.
/// - `--exit-after 300`: quit after that many seconds, so a test host never outlives its run.
/// - `--display-asleep`: with `--synthetic-capture`, the pretend display (`FakeDisplay`) starts
///   asleep, so the synthetic host behaves like a Mac whose screen is off until something wakes it.
/// - `--capture-fails-for 6`: each session's capture can't start for that many seconds after its
///   first stream request, as when ScreenCaptureKit lists no displays while the Mac is awake.
/// - `--synthetic-image /path.png`: a synthetic host streams that picture instead of the test
///   pattern, and its pretend display takes the picture's size at 2x (README screenshots).
/// - `--synthetic-refresh 120`: a synthetic host's pretend display refreshes that many times a
///   second instead of 60, so a stream can run above 60 fps without a real display.
/// - `--synthetic-fits-display`: a synthetic host offers to fit its pretend display to the device
///   (`canManageVirtualDisplay`), as a real Mac does, so Virtual Display and Display
///   Size can be tried without one.
/// - `--virtual-hid`: try to create a virtual touchscreen and gamepad (`VirtualHIDProbe`) and log
///   whether the build's entitlement allows it.
/// - `--touch-test`: real touches for a test device. A synthetic host offers `touch` and logs every
///   `touchEvent` it gets (it has no touchscreen); a real host offers it to a device on this same
///   Mac too (loopback), which it otherwise never does.
/// - `--local-network`: take local and VPN connections and advertise over Bonjour, as Settings →
///   General → Local and VPN Connections does, without writing that setting.
/// - `--print-pairing-link`: write each pairing link to standard output as it's made, for a test
///   to open on a simulator (`simctl openurl`). Only the person who launched the host sees it.
/// - `--loopback-as-private`: a loopback peer meets the rules of a home-network or VPN peer (key
///   share required, paired already or bringing the pairing link), so those rules run in a test.
/// - `--agents`: Let Agents Use This Mac is on, without writing the setting. A synthetic host's
///   agents work on a pretend desktop (`SyntheticAgentDesktop`) and keep their list, log and
///   reports in `Vantage Host/Synthetic/Agents-<port>/`, never the Keychain.
/// - `--agents-port 47873`: the agent endpoint listens there instead of 47810.
/// - `--agent-token cas_…` (synthetic only; may repeat): an agent with that fixed token exists, for
///   tests that configure a real MCP client.
/// - `--agents-desktop-log /path.jsonl`: a synthetic host's pretend desktop appends what agents did
///   to it (presses, values, clicks, keys, typing), one JSON object per line.
/// - `--agents-demo`: a pretend agent works on the pretend desktop, asks one approval and files
///   one report (device and Mac screenshots without a model); an idle Codex sits beside it, and
///   Settings shows the default address (127.0.0.1:47810) whatever `--agents-port` says.
/// - `--account-pairing`: Apple Account pairing is available and on, with its secret kept in memory
///   instead of iCloud Keychain (a synthetic or unprofiled host has none otherwise). Settings'
///   switch then changes it for this run only, writing nothing.
/// - `--print-account-pairing`: with `--account-pairing`, write the secret's test token to standard
///   output whenever one is made, for a simulator test to pass as `-VantageAccountPairingItem`.
/// - `--remove-device <fingerprint>`: at launch, remove that paired device as Settings › Devices'
///   Remove does (so it's remembered as removed), on a host whose windows a test mustn't touch.
/// - `--synthetic-app-cycle 4`: a synthetic host brings another of its pretend apps to the front
///   that often while a device watches the Apps rail.
/// - `--synthetic-text-focus`: a synthetic host reports a text field focused a moment after one
///   click and unfocused after the next, so the keyboard for text fields can be seen on a simulator.
/// - `--platform windows|macos`: the platform the host tells clients it runs (`HostPlatform`), so
///   the client can be tried against a pretend Windows PC. Any other value is sent as given.
/// - `--keep-awake`: Keep This Mac Awake is on and holds its assertion, even on a synthetic host
///   (which otherwise never takes it), without writing the setting (`pmset -g assertions` checks).
/// - `--synthetic-name "Office PC"`: what a synthetic host calls itself instead of "Studio", so two
///   test hosts can be told apart on a device.
/// - `--fresh-identity`: a synthetic host makes a throwaway identity for this launch instead of
///   reading its key file, so a simulator that saved the shared synthetic host doesn't refuse it.
/// - `--demo-names`: the menu and Settings call this Mac "Studio" on `studio.tail1234.ts.net`
///   instead of its real names (publishable screenshots). Always on for a synthetic host, whose
///   local addresses are only 127.0.0.1 (`LocalAddresses`), so its pairing link carries nothing real.
/// - `--demo-routes`: a device on loopback is named as on Tailscale wherever a route shows (the
///   menu's live session, Settings › Devices), instead of "This Mac" (update-log pictures).
/// - `--show-pairing-code`: press Pair a Device at launch, so the menu shows a fresh random code
///   with its real ten-minute countdown, QR code and Copy Link (update-log pictures; a fixed
///   `--pairing-code` shows "Test code" instead).
/// - `--allow-pairing-again`: press Allow Pairing Again at launch (`HostController.allowPairingAgain`,
///   what the menu's and Settings' buttons call), for lockout walk-throughs without a click.
///
/// Updates (none of this exists in a release build, and a Debug or synthetic host doesn't update
/// at all without a feed). Sparkle reads its public key only from Info.plist, so a test key is a
/// build setting (`CASEMENT_UPDATE_PUBLIC_KEY=…` on the xcodebuild line), not a flag.
/// - `--update-feed URL`: run the updater for real against this appcast.
/// - `--update-soon`: skip the waits (first check, five quiet minutes), not what they wait for.
/// - `--update-check-now`: check at launch as if Check for Updates had been pressed.
/// - `--update-restart-when-ready`: press Restart to Update as soon as it appears.
/// - `--preview-update uptodate|checking|downloading|preparing|ready|installing|manual|failed|off|none`:
///   show that state, with no updater running (screenshots). `none` is a copy that doesn't update.
///
/// A relaunch after an update loses the command line, so a DEBUG host also reads one argument per
/// line from `casement-host-test-arguments` beside its bundle, if that file exists.
nonisolated final class HostOptions: @unchecked Sendable {
    static let shared = HostOptions()

    let syntheticCapture: Bool
    /// Where a synthetic or self-curtain test host keeps its paired devices, pairing pause and
    /// settings: one suite per port, as its log and agent data are, so hosts from several worktrees
    /// no longer overwrite each other's lists (an older build also dropped fields it didn't know).
    var testDefaults: UserDefaults { UserDefaults(suiteName: "com.benjaminlevinson.vantage.synthetic.\(port)")! }
    /// Take local-network connections whatever Settings says (DEBUG only).
    let localNetwork: Bool
    /// Treat a loopback peer as a private-network one (key share required, paired or a pairing
    /// link), so a test over loopback meets the rules a VPN or home-network peer does (DEBUG only).
    let loopbackAsPrivate: Bool
    /// Print each pairing link to standard output (DEBUG only).
    let printPairingLink: Bool
    /// Apple Account pairing with an in-memory secret (DEBUG only).
    let accountPairingInMemory: Bool
    /// Print the in-memory Apple Account pairing secret's test token (DEBUG only).
    let printAccountPairing: Bool
    /// A paired device to remove at launch (DEBUG only).
    let removeDeviceAtLaunch: String?
    /// Probe virtual HID device creation at launch (DEBUG only).
    let virtualHID: Bool
    /// `--touch-test` (DEBUG only).
    let touchTest: Bool
    let fixedPairingCode: String?
    let port: UInt16
    /// A client on this same Mac may raise the curtain (DEBUG only; for testing it). Real capture
    /// and input, with a throwaway identity and trust list, so a test never touches the Keychain.
    let allowsSelfCurtain: Bool
    /// Settings tab to show at launch (DEBUG only).
    let openSettingsTab: String?
    /// File to send to every client once its file channel attaches (DEBUG only).
    let sendFileOnConnect: String?
    /// Folder received files go to, overriding Settings (DEBUG only).
    let receiveFolder: String?
    /// Arrival actions run even in synthetic mode (DEBUG only).
    let arrivalActions: Bool
    /// Files to show the arrival notice for at launch (DEBUG only).
    let previewArrival: [String]
    /// "light" or "dark" (DEBUG only).
    let appearance: String?
    /// Also host the menu's content in a window at launch (DEBUG only).
    let openMenu: Bool
    let menuShot: String?
    /// Show the setup window as a preview at launch (DEBUG only).
    let openSetup: Bool
    /// Log key events with their flags through a listen-only tap (DEBUG only).
    let logInputEvents: Bool
    /// `--input-path` (DEBUG only): "hid", "cgevent", or nil for the automatic choice.
    let inputPath: String?
    /// A file of input steps to play at launch (DEBUG only).
    let inputScript: String?
    /// Quit this long after launch (DEBUG only).
    let exitAfterSeconds: Double?
    /// Write the bound port to this file atomically once the listener is ready (DEBUG only).
    let readyFile: String?
    /// A pretend display that starts asleep (DEBUG only).
    let fakeDisplaySleep: Bool
    /// Seconds each session's capture fails for, from its first stream request (DEBUG only).
    let captureFailsForSeconds: Double?
    /// What the host tells clients it runs (`--platform`, DEBUG only; always macOS in release).
    let platform: HostPlatform
    /// A still picture a synthetic host streams instead of its test pattern (DEBUG only).
    let syntheticImage: String?
    /// The model a synthetic host reports (`--host-model "Mac mini (2024)"`; none without it).
    let syntheticModel: String?
    /// What a synthetic host calls itself (`--synthetic-name "Office PC"`; "Studio" without it).
    let syntheticName: String?
    /// A synthetic host uses a throwaway identity for this launch (`--fresh-identity`).
    let freshIdentity: Bool
    /// The pretend display's refresh rate (`--synthetic-refresh`, DEBUG only; 60 otherwise).
    let syntheticRefresh: Double
    /// `--synthetic-fits-display` (DEBUG only).
    let syntheticFitsDisplay: Bool
    /// The appcast to update from instead of the release feed (DEBUG only).
    let updateFeed: String?
    /// Skip the updater's waits (DEBUG only).
    let updateSoon: Bool
    /// Check for updates at launch as if asked (DEBUG only).
    let updateCheckNow: Bool
    /// Press Restart to Update when it appears (DEBUG only).
    let updateRestartWhenReady: Bool
    /// The Updates state to show, with no updater running (DEBUG only).
    let previewUpdate: String?
    /// Hold Keep This Mac Awake's assertion whatever the setting says (DEBUG only).
    let keepAwakeForTesting: Bool
    /// Press Allow Pairing Again at launch (DEBUG only).
    let allowPairingAgainAtLaunch: Bool
    /// Press Pair a Device at launch (DEBUG only).
    let showPairingCodeAtLaunch: Bool
    /// Name a loopback device's route as Tailscale (DEBUG only).
    let demoRoutes: Bool
    /// Show made-up names for this Mac (DEBUG only).
    let demoNames: Bool
    /// Seconds between a synthetic host's front-app changes (DEBUG only).
    let syntheticAppCycleSeconds: Double?
    /// A synthetic host's text focus follows clicks (DEBUG only).
    let syntheticTextFocus: Bool
    /// Nil disables the fixture. True requests a password, false shows a permission prompt.
    let syntheticPrompt: Bool?
    /// Agents are on whatever Settings says (DEBUG only).
    let agentsForTesting: Bool
    /// The agent endpoint's port; nil for the default (DEBUG only).
    let agentsPort: UInt16?
    /// Fixed agent tokens for tests (DEBUG, synthetic only).
    let agentTokens: [String]
    /// Where a synthetic host's pretend desktop logs agents' actions (DEBUG only).
    let agentsDesktopLog: String?
    /// A pretend agent runs (DEBUG only).
    let agentsDemo: Bool

    private init() {
        #if DEBUG
        var args = ProcessInfo.processInfo.arguments
        let survivesRelaunch = Bundle.main.bundleURL.deletingLastPathComponent().appending(path: "casement-host-test-arguments")
        if let extra = try? String(contentsOf: survivesRelaunch, encoding: .utf8) {
            args += extra.split(whereSeparator: \.isNewline).map(String.init)
        }
        syntheticCapture = args.contains("--synthetic-capture")
        localNetwork = args.contains("--local-network")
        loopbackAsPrivate = args.contains("--loopback-as-private")
        printPairingLink = args.contains("--print-pairing-link")
        accountPairingInMemory = args.contains("--account-pairing")
        printAccountPairing = args.contains("--print-account-pairing")
        if let index = args.firstIndex(of: "--remove-device"), index + 1 < args.count {
            removeDeviceAtLaunch = args[index + 1]
        } else {
            removeDeviceAtLaunch = nil
        }
        virtualHID = args.contains("--virtual-hid")
        touchTest = args.contains("--touch-test")
        if let index = args.firstIndex(of: "--port"), index + 1 < args.count,
           let value = UInt16(args[index + 1]), value > 0 { port = value }
        else { port = 47820 }
        if let index = args.firstIndex(of: "--pairing-code"), index + 1 < args.count {
            fixedPairingCode = args[index + 1]
        } else {
            fixedPairingCode = nil
        }
        allowsSelfCurtain = args.contains("--allow-self-curtain")
        if let index = args.firstIndex(of: "--open-settings"), index + 1 < args.count {
            openSettingsTab = args[index + 1]
        } else {
            openSettingsTab = nil
        }
        if let index = args.firstIndex(of: "--send-file-on-connect"), index + 1 < args.count {
            sendFileOnConnect = args[index + 1]
        } else {
            sendFileOnConnect = nil
        }
        if let index = args.firstIndex(of: "--receive-folder"), index + 1 < args.count {
            receiveFolder = args[index + 1]
        } else {
            receiveFolder = nil
        }
        arrivalActions = args.contains("--arrival-actions")
        if let index = args.firstIndex(of: "--preview-arrival"), index + 1 < args.count {
            previewArrival = args[index + 1].split(separator: ",").map(String.init)
        } else {
            previewArrival = []
        }
        if let index = args.firstIndex(of: "--appearance"), index + 1 < args.count {
            appearance = args[index + 1]
        } else {
            appearance = nil
        }
        openMenu = args.contains("--open-menu")
        if let index = args.firstIndex(of: "--menu-shot"), index + 1 < args.count {
            menuShot = args[index + 1]
        } else {
            menuShot = nil
        }
        openSetup = args.contains("--open-setup")
        logInputEvents = args.contains("--log-input-events")
        if let index = args.firstIndex(of: "--input-path"), index + 1 < args.count {
            inputPath = args[index + 1].lowercased()
        } else {
            inputPath = nil
        }
        if let index = args.firstIndex(of: "--input-script"), index + 1 < args.count {
            inputScript = args[index + 1]
        } else {
            inputScript = nil
        }
        if let index = args.firstIndex(of: "--exit-after"), index + 1 < args.count,
           let seconds = Double(args[index + 1]), seconds > 0 {
            exitAfterSeconds = seconds
        } else {
            exitAfterSeconds = nil
        }
        if let index = args.firstIndex(of: "--ready-file"), index + 1 < args.count, !args[index + 1].isEmpty {
            readyFile = args[index + 1]
        } else {
            readyFile = nil
        }
        fakeDisplaySleep = args.contains("--display-asleep")
        if let index = args.firstIndex(of: "--capture-fails-for"), index + 1 < args.count,
           let seconds = Double(args[index + 1]), seconds > 0 {
            captureFailsForSeconds = seconds
        } else {
            captureFailsForSeconds = nil
        }
        if let index = args.firstIndex(of: "--platform"), index + 1 < args.count, !args[index + 1].isEmpty {
            platform = HostPlatform(rawValue: args[index + 1].lowercased())
        } else {
            platform = .macOS
        }
        if let index = args.firstIndex(of: "--synthetic-image"), index + 1 < args.count {
            syntheticImage = args[index + 1]
        } else {
            syntheticImage = nil
        }
        if let index = args.firstIndex(of: "--host-model"), index + 1 < args.count, !args[index + 1].isEmpty {
            syntheticModel = args[index + 1]
        } else {
            syntheticModel = nil
        }
        if let index = args.firstIndex(of: "--synthetic-name"), index + 1 < args.count, !args[index + 1].isEmpty {
            syntheticName = args[index + 1]
        } else {
            syntheticName = nil
        }
        freshIdentity = args.contains("--fresh-identity")
        if let index = args.firstIndex(of: "--synthetic-refresh"), index + 1 < args.count, let hz = Double(args[index + 1]), hz >= 1 {
            syntheticRefresh = hz
        } else {
            syntheticRefresh = 60
        }
        syntheticFitsDisplay = args.contains("--synthetic-fits-display")
        if let index = args.firstIndex(of: "--update-feed"), index + 1 < args.count {
            updateFeed = args[index + 1]
        } else {
            updateFeed = nil
        }
        updateSoon = args.contains("--update-soon")
        updateCheckNow = args.contains("--update-check-now")
        updateRestartWhenReady = args.contains("--update-restart-when-ready")
        if let index = args.firstIndex(of: "--preview-update"), index + 1 < args.count {
            previewUpdate = args[index + 1]
        } else {
            previewUpdate = nil
        }
        keepAwakeForTesting = args.contains("--keep-awake")
        allowPairingAgainAtLaunch = args.contains("--allow-pairing-again")
        showPairingCodeAtLaunch = args.contains("--show-pairing-code")
        demoRoutes = args.contains("--demo-routes")
        // A synthetic host never shows or sends this Mac's real names (its pairing link reached a
        // test device with them, and its screenshots get published).
        demoNames = args.contains("--demo-names") || syntheticCapture
        if let index = args.firstIndex(of: "--synthetic-app-cycle"), index + 1 < args.count, let seconds = Double(args[index + 1]), seconds > 0 {
            syntheticAppCycleSeconds = seconds
        } else {
            syntheticAppCycleSeconds = nil
        }
        syntheticTextFocus = args.contains("--synthetic-text-focus")
        syntheticPrompt = args.firstIndex(of: "--synthetic-prompt").map { index in
            index + 1 == args.count || args[index + 1] != "permission"
        }
        agentsDemo = args.contains("--agents-demo")
        agentsForTesting = args.contains("--agents") || agentsDemo
        if let index = args.firstIndex(of: "--agents-port"), index + 1 < args.count, let value = UInt16(args[index + 1]), value > 0 {
            agentsPort = value
        } else {
            agentsPort = nil
        }
        agentTokens = syntheticCapture
            ? args.indices.filter { args[$0] == "--agent-token" && $0 + 1 < args.count }.map { args[$0 + 1] } : []
        if let index = args.firstIndex(of: "--agents-desktop-log"), index + 1 < args.count {
            agentsDesktopLog = args[index + 1]
        } else {
            agentsDesktopLog = nil
        }
        #else
        syntheticCapture = false
        localNetwork = false
        loopbackAsPrivate = false
        printPairingLink = false
        accountPairingInMemory = false
        printAccountPairing = false
        removeDeviceAtLaunch = nil
        virtualHID = false
        touchTest = false
        fixedPairingCode = nil
        port = 47820
        allowsSelfCurtain = false
        openSettingsTab = nil
        sendFileOnConnect = nil
        receiveFolder = nil
        arrivalActions = false
        previewArrival = []
        appearance = nil
        openMenu = false
        menuShot = nil
        openSetup = false
        logInputEvents = false
        inputPath = nil
        inputScript = nil
        exitAfterSeconds = nil
        readyFile = nil
        fakeDisplaySleep = false
        captureFailsForSeconds = nil
        platform = .macOS
        syntheticImage = nil
        syntheticModel = nil
        syntheticName = nil
        freshIdentity = false
        syntheticRefresh = 60
        syntheticFitsDisplay = false
        updateFeed = nil
        updateSoon = false
        updateCheckNow = false
        updateRestartWhenReady = false
        previewUpdate = nil
        keepAwakeForTesting = false
        allowPairingAgainAtLaunch = false
        showPairingCodeAtLaunch = false
        demoRoutes = false
        demoNames = false
        syntheticAppCycleSeconds = nil
        syntheticTextFocus = false
        syntheticPrompt = nil
        agentsForTesting = false
        agentsPort = nil
        agentTokens = []
        agentsDesktopLog = nil
        agentsDemo = false
        #endif
    }
}
