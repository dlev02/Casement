import Accessibility
#if canImport(AppKit)
import AppKit
#endif
import Foundation
import os
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import GameController
#endif
#if os(iOS) || os(visionOS)
import VisionKit
#endif
import Observation
import VantageCore
#if canImport(VantageShared)
import VantageShared
#endif
import os

/// What a screen session reads and records about its saved computer. `DeviceStore` is the app's;
/// tests use one in memory.
protocol ScreenSessionStore: AnyObject {
    /// The saved computer as it is now (edits and what the host said arrive through the store).
    func savedDevice(_ id: UUID) -> SavedDevice?
    func markConnected(_ device: SavedDevice)
    func recordPlatform(_ platform: HostPlatform, for id: UUID)
    /// What the computer said it is (`AuthResult.hostModel`).
    func recordModel(_ model: String, for id: UUID)
    func recordHostKey(_ key: Data, for id: UUID)
    /// The person replaced a changed identity with a pairing link's, and the connection proved it.
    func replaceHostKey(_ key: Data, for id: UUID)
    /// A session with the computer just ended: its Last Connected time.
    func markLeft(_ id: UUID)
    /// The computer's own Natural Scrolling setting, kept unless the person chose one.
    func adoptHostNaturalScroll(_ natural: Bool, for id: UUID)
    func setPlayMacAudio(_ on: Bool, for id: UUID)
    func setCurtain(_ on: Bool, for id: UUID)
    func setUseVirtualDisplay(_ on: Bool, for id: UUID)
    func setQuality(_ preset: QualityPreset, for id: UUID)
    func setFillWindows(_ on: Bool, for id: UUID)
    /// `position` is the place on the slider (`DisplaySize.position`).
    func setDisplaySize(_ position: Double, for id: UUID)
}

extension ScreenSessionStore {
    func setFillWindows(_ on: Bool, for id: UUID) {}
    func setDisplaySize(_ position: Double, for id: UUID) {}
    func recordModel(_ model: String, for id: UUID) {}
    func replaceHostKey(_ key: Data, for id: UUID) {}
    func markLeft(_ id: UUID) {}
}

/// The session wants the software keyboard shown or hidden; `serial` makes each one new.
nonisolated struct KeyboardRequest: Equatable, Sendable {
    var show: Bool
    var serial: Int
}

/// Why there's no live picture, if the computer has said.
nonisolated enum ScreenNote: Equatable, Sendable {
    /// The Mac's display is asleep.
    case asleep
    /// The display is awake, but the host has had no picture for a few seconds; it keeps trying.
    case unavailable
}

/// A value shown for a while that then clears itself; a new value restarts the clock.
@MainActor @Observable
final class TimedNotice<Value> {
    private(set) var value: Value?
    @ObservationIgnored private var timer: Task<Void, Never>?

    func show(_ value: Value, for duration: Duration) {
        self.value = value
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            self?.value = nil
        }
    }

    func clear() {
        timer?.cancel()
        timer = nil
        value = nil
    }
}

/// One screen session with a saved computer: the connection, the picture, input, dictation and
/// the computer's sound, wired together once; the computer's saved choices (sound, Curtain,
/// scrolling, keys, control strip); what happens when the connection comes and goes; the notices
/// that clear themselves; and every action the session screen, the control strip, the session
/// menu, the Mac menu bar and toolbar offer. `RemoteSessionScreen` lays it out.
///
/// `start(viewport:)` connects and `stop()` lets go; `end()` is Disconnect, which the screen
/// answers by closing (`isEnded`). Files belong to the computer (`FileLink`), so they keep moving
/// after `stop()` on a current host.
@MainActor @Observable
final class ScreenSessionModel {
    enum Phase: Equatable { case idle, running, stopped }

    /// The saved computer as it was opened. `savedDevice` follows edits made meanwhile.
    let device: SavedDevice
    private let store: any ScreenSessionStore
    private let fileLink: FileLink?
    let session: ClientSession
    let video: VideoStreamController
    let pictureInPicture: PictureInPictureController
    let input = InputController()
    let dictation = DictationController()
    let liveMic = LiveMicController()
    let macAudio = MacAudioPlayer()
    /// Log In for a Mac that doesn't answer, on the connecting screen.
    let logInOffer = LogInOffer()
    /// The connection was open at the last state change (`markLeft`).
    @ObservationIgnored private var hadConnection = false
    /// The computer's running apps (the Apps rail and the strip's stack of icons).
    let apps = RemoteApps()
    /// Agents at work on the computer, for the banner and its approvals.
    let agents = AgentActivity()
    /// Permission/password prompt loupe and one-tap manual area zoom.
    let promptLoupe = PromptLoupe()
    /// What the user asked to open in App Mode (may be set before connecting or checking host
    /// capabilities). Distinct from `isAppModeActive`, which requires confirmed host support.
    private(set) var requestedAppBundleID: String?
    private(set) var requestedAppName: String?
    /// Active App Mode bundle ID only while App Mode is actually supported and active.
    var activeAppModeBundleID: String? { isAppModeActive ? requestedAppBundleID : nil }
    var activeAppModeName: String? { isAppModeActive ? requestedAppName : nil }
    /// Latest App Mode geometry and state from the Mac host.
    private(set) var appFocusSnapshot: AppFocusSnapshot?
    /// Cached physical Mac menu-bar height (in points), kept separate from `appFocusSnapshot`
    /// across app switches and `.launching` states so switching apps never bounces display height.
    @ObservationIgnored private var lastMeasuredMenuBarHeight: Double?
    /// True when a new connection started in App Mode and still needs its taller viewport once
    /// host capabilities confirm App Mode support (in-place App Mode switches keep the current display).
    @ObservationIgnored private var needsInitialAppModeViewport = false
    /// True once the initial App Mode viewport used the fallback menu-bar height before the host
    /// reported its measured menu bar; cleared after the first measurement.
    @ObservationIgnored private var pendingInitialMenuBarRefit = false
    /// Temporarily reveals the Mac's menu bar while in App Mode.
    var isPeekingMenuBar = false
    /// Whether this connected session can run native App Mode and pin Mac apps.
    var canOfferAppMode: Bool {
        !isWindowSession && !isInputOnly && hostPlatform == .macOS && isConnected
            && session.hostOffersApps && session.hostOffersAppMode
    }
    /// Whether pinning Mac apps to Casement should be offered on this connection.
    var canPinApps: Bool { isAppsAvailable && session.hostOffersApps && session.hostOffersAppMode }
    /// Whether this session is currently running in native App Mode.
    var isAppModeActive: Bool { requestedAppBundleID != nil && canOfferAppMode }
    /// Alias kept for existing callers; strictly requires verified host support.
    var isAppMode: Bool { isAppModeActive }
    /// Actionable notice when App Mode cannot run on this host (older Mac host or Windows PC).
    let appModeNotice = TimedNotice<String>()
    /// Tracks active remote gestures / Native Touch fingers reported by `RemoteInteractionView`.
    private(set) var isGestureActive = false
    /// Tracks bundle IDs awaiting a high-res (512 px) icon fetch after pinning.
    @ObservationIgnored private var pendingPinIconBundleIDs: Set<String> = []
    /// Tracks whether we already sent `.open` for the current App Mode target on this connection.
    @ObservationIgnored private var openedAppBundleOnConnection: String?
    /// Tracks whether App Mode auto-collapsed the control strip once live (without overwriting saved desktop defaults).
    @ObservationIgnored private var didAutoCollapseForAppMode = false
    /// Set by `RemoteSessionLayout` when App Mode goes live to collapse the strip for this session only.
    var appModeAutoCollapseRequest = 0

    private(set) var phase: Phase = .idle
    /// Disconnect was chosen (or confirmed): the screen closes.
    private(set) var isEnded = false
    /// The first frame of the current connection has been shown (on the fitted display, when the
    /// host fits it: `ClientSession.isAwaitingFittedStream`).
    private(set) var hasPicture = false
    /// Counts the points from which the next frame is the first again (a new connection, a fitted
    /// request before the first picture); a first frame reported for an earlier one is ignored.
    private(set) var pictureEpoch: UInt64 = 0
    private var framedEpoch: UInt64?
    @ObservationIgnored private var pictureWaitStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var pictureWaitReason = "connect"
    @ObservationIgnored private var pictureReadyLoggedEpoch: UInt64?
    /// Modifiers latched on the control strip, sent with the next key.
    var stickyModifiers: KeyModifiers = []
    /// The control strip is hidden (the pencil, the Mac's View menu).
    var areControlsHidden = false
    /// Files are being dragged over the picture.
    var isDropTargeted = ClientOptions.dropHintFixture

    // What the actions open.
    /// The Connection card over the picture (the session menu shows and hides it).
    var isShowingConnection = false {
        didSet { if isShowingConnection != oldValue { measuringChanged() } }
    }
    /// The session panel (iPhone and iPad): the strip's session button opens it in place of the
    /// session menu, and it keeps the Connection details folded inside.
    var isShowingSessionPanel = false {
        didSet {
            guard isShowingSessionPanel != oldValue else { return }
            if !isShowingSessionPanel { isShowingConnection = false }
            if isShowingSessionPanel {
                isShowingAppKeys = false // both sit by the strip
                textFocusKeyboard.clearPress()
            }
            measuringChanged()
        }
    }
    /// The connection's figures are wanted: the card, or the panel's status line, is on screen.
    var measuresConnection: Bool { isShowingConnection || isShowingSessionPanel }
    @ObservationIgnored private var wasMeasuring = false

    /// The meter starts fresh whenever something starts or stops showing its figures.
    private func measuringChanged() {
        guard measuresConnection != wasMeasuring else { return }
        wasMeasuring = measuresConnection
        connectionMeter = ConnectionMeter()
        connectionDetails = nil
    }
    /// The card's figures, once a second while it's open; nil while it's closed or until the
    /// first second has been measured.
    private(set) var connectionDetails: ConnectionDetails?
    @ObservationIgnored private var connectionMeter = ConnectionMeter()
    var passwordPrompt: PasswordPrompt? {
        didSet { if passwordPrompt == nil { sheetTarget = nil } }
    }
    private nonisolated struct PasswordTarget: Equatable, Sendable {
        let revision: UInt64
        let promptTargetRevision: UInt64
        let host: String
        let port: UInt16
        let hostKey: Data?
        let focus: PasswordFocus
        let promptID: String?
    }
    @ObservationIgnored private var sheetTarget: PasswordTarget?
    @ObservationIgnored private var activeTarget: PasswordTarget?
    @ObservationIgnored private var pendingPressReturnOverride: Bool?
    @ObservationIgnored private var pendingFromLoupe = false
    @ObservationIgnored private var sendingPasswordStroke = false
    var isPickingFiles = false
    var isPickingPhotos = false
    var isShowingTransfers = false
    var isShowingDictationHistory = false
    var isEditingControls = false
    /// The app keys row by the control strip (the strip's App Keys); on an iPhone the keyboard's
    /// row carries the same keys while the keyboard is up.
    var isShowingAppKeys = false
    /// A shortcut of your own being made or changed from the session (touch and hold an app key).
    var shortcutEditor: ShortcutEditorRequest?
    /// The software keyboard is up (`keyboardShownChanged`).
    private(set) var isKeyboardUp = false
    /// "Files are still transferring. Disconnect anyway?" (an older host would stop them).
    var isConfirmingDisconnect = false
    /// A shortcut that opens an administrator app on a PC that can't control one, waiting for
    /// the person to confirm (`sendShortcut`).
    var adminShortcutToConfirm: HostShortcut?

    // Notices.
    /// The file just received, for the notice at the top.
    let receivedNotice = TimedNotice<FileTransferController.Transfer>()
    /// Why the computer's sound stopped or couldn't start (also a refused Curtain).
    let macAudioNotice = TimedNotice<String>()
    /// Why Send Clipboard sent nothing, or less than was copied.
    let clipboardNotice = TimedNotice<String>()
    /// "Send Clipboard to ⟨computer⟩", offered when the app comes back with something new copied
    /// (`ClipboardOffer`); it clears itself, and on the next input.
    let clipboardOffer = TimedNotice<ClipboardOfferKind>()
    /// Where to make iOS stop asking "Allow Paste?": every time it was declined (true), and once
    /// the first time it asked (false).
    let pastePermissionNote = TimedNotice<PasteNote>()
    /// The last dictation typed on the computer, while it can still be taken back: nothing else
    /// has gone to the computer since.
    private(set) var sentDictation: DictationUndo?
    /// The computer has lowered the picture's bitrate for the connection (`streamStats` against
    /// the stream's start; `PictureHoldback`).
    private(set) var isPictureHeldBack = false
    @ObservationIgnored private var holdback = PictureHoldback()
    /// Counts refits of the display that a Display Size change asked for, for its haptic.
    private(set) var displaySizeApplied = 0
    @ObservationIgnored private var awaitingDisplaySize = false
    private let wakeRequest = TimedNotice<Bool>()
    private(set) var screenSharingTyping: ScreenSharingTypingState?
    var screenSharingError: String?
    /// What the Keychain holds for this computer, read when the session starts, when the host's
    /// status changes and after saving (not on every redraw).
    private(set) var hasSavedPassword = false
    private(set) var hasSavedAccountName = false
    /// Unlocking a Mac that the session found locked, without the banner's button (`AutoUnlock`).
    private(set) var autoUnlock = AutoUnlock()
    /// When unlocking began and ended on this connection, for the connecting card's Unlock step.
    private var unlockStartedAt: Date?
    private var unlockEndedAt: Date?
    /// VoiceOver is on, so notices stay long enough to reach their buttons.
    var usesVoiceOver = false {
        didSet { dictation.sentLinger = .seconds(usesVoiceOver ? 15 : 5) }
    }

    /// Show or hide the software keyboard because focus on the computer moved into or out of a
    /// text field just after a tap (`TextFocusKeyboard`); the layout applies each new one.
    private(set) var keyboardRequest: KeyboardRequest?
    @ObservationIgnored private var textFocusKeyboard = TextFocusKeyboard()
    /// Where the active single-finger touch or button press began (display points), so a swipe,
    /// drag or multi-touch gesture cancels `textFocusKeyboard`'s tap window instead of popping up
    /// the software keyboard mid-scroll.
    @ObservationIgnored private var activePressOrigin: (touchID: UInt8?, point: CGPoint)?
    private static let tapSlop: Double = 14
    @ObservationIgnored private var isKeyboardShown = false
    /// What this connection last told the computer (`sendWindowOptions`).
    @ObservationIgnored private var sentWindowOptions: WindowOptions?

    // Settings that apply to every session, read from the defaults and refreshed when they change.
    private(set) var keyboardForTextFields = true
    private(set) var autoPiPEnabled = true
    private(set) var trackpadSensitivity = InputController.defaultTrackpadSensitivity
    private(set) var globalPointerPreferences = PointerPreferences()
    private(set) var keyboardMode = SoftwareKeyboardMode.unicode
    private(set) var dictationEngine = DictationEnginePreference.mac
    private(set) var defaultStripLayout = ControlStripLayout.platformStandard
    var touchMode = InputController.TouchMode.direct {
        didSet {
            guard touchMode != oldValue else { return }
            input.mode = touchMode
            UserDefaults.standard.set(touchMode.rawValue, forKey: Self.touchModeKey)
        }
    }
    #if os(macOS)
    /// "Send keyboard shortcuts to the Mac" (Settings, the Session menu, the toolbar).
    var capturesShortcuts = true {
        didSet {
            guard capturesShortcuts != oldValue else { return }
            UserDefaults.standard.set(capturesShortcuts, forKey: MacKeyboardSettings.captureShortcutsKey)
        }
    }
    /// Watch without sending the pointer or keys. On by default when the Mac is this one.
    var isViewOnly = false {
        didSet {
            guard isViewOnly != oldValue else { return }
            if isViewOnly { cancelPendingClipboardSend(flushHeldInput: false) }
        }
    }
    /// The session's Mac is the one this app runs on (see `ThisMac`).
    private(set) var viewsThisMac = false
    private var checkedThisMac = false
    /// Full screen's own way out is up: the pointer rested at the top while the keyboard capture
    /// keeps the menu bar, and with it the toolbar, hidden (`TopEdgeReveal`).
    var showsFullScreenExit = false
    /// "Press ⌃⌥⌘F to leave full screen", for a few seconds after entering it while capturing.
    let fullScreenNotice = TimedNotice<String>()

    /// Full screen began with the keyboard captured, so the system's toolbar won't come down.
    func fullScreenEntered() {
        fullScreenNotice.show("Press ⌃⌥⌘F to leave full screen", for: .seconds(4))
    }
    #endif

    /// `-VantageMacAudio` (DEBUG) until the user flips the toggle.
    private var macAudioOverride = ClientOptions.macAudio
    private var viewport: Viewport
    @ObservationIgnored private var viewportResizes = ViewportResizeCoalescer()
    private var viewportDebounce: Task<Void, Never>?
    private var feedbackTask: Task<Void, Never>?
    private var heldTicks = 0
    private var screenSharingTask: Task<Void, Never>?
    @ObservationIgnored private var idleUnlock: ScreenSharingTyper.IdleConnection?
    @ObservationIgnored private var unlockDeadline: Task<Void, Never>?
    private var confirmationTask: Task<Void, Never>?
    private var autoUnlockTask: Task<Void, Never>?
    private var dictationReturnTask: Task<Void, Never>?
    private var clipboardSendTask: Task<Void, Never>?
    /// Input messages queued behind an in-flight async clipboard paste so typing, Return,
    /// clicks, or modifier releases arrive after the paste rather than before it.
    private var isHoldingInputForPaste = false
    private var pendingInputAfterPaste: [Message] = []
    /// Suppresses clearing the `.sent(pressedReturn: true)` card when the dictation's own delayed
    /// Return fires through `input.send`.
    private var sendingDictationReturn = false
    /// How long Send + Return waits after `textInput` before pressing Return, so Electron and
    /// Chromium apps finish committing typed or pasted text before Return submits it.
    static let dictationReturnDelay: Duration = .milliseconds(150)
    private var watchers: [Task<Void, Never>] = []
    /// Keeps the computer's last screen for the list while the picture is live (`LastScreenStore`).
    @ObservationIgnored private var lastScreen: LastScreenRecorder?
    private var defaultsObserver: (any NSObjectProtocol)?
    private var queuedTestFile = false
    #if os(iOS)
    @ObservationIgnored private var clipboardWatch = ClipboardOffer()
    #endif
    #if DEBUG
    /// Feedback windows sent so far, for `-VantageReportLoss`.
    @ObservationIgnored private var feedbackWindows = 0
    #endif

    nonisolated static let touchModeKey = "vantage.touchMode"
    static let autoStartLiveMicKey = "vantage.liveMic.autoStart"
    private static let log = Log(.session)
    static let trackpadSensitivityKey = "vantage.trackpadSensitivity"
    static let keyboardModeKey = "vantage.softwareKeyboardMode"
    static let dictationEngineKey = "vantage.dictationEngine"
    static let threeFingerSwipesKey = "vantage.threeFingerSwipes"
    /// Settings → Connection → Picture in Picture (iPhone and iPad; on by default).
    static let pictureInPictureKey = "vantage.pictureInPicture"
    /// Settings → Controls → Show Keyboard for Text Fields (iPhone and iPad; on by default).
    static let keyboardForTextFieldsKey = "vantage.keyboardForTextFields"
    /// Background App Lock hooks, wired by `AppLock` on iOS/visionOS and injectable in tests.
    static var isAppLockEnabled: @MainActor () -> Bool = { false }
    static var appLockDelay: @MainActor () -> Duration = { .zero }
    static var lockAppIfNeeded: @MainActor () -> Void = {}
    /// Injectable policy hooks so tests avoid mutating global `UserDefaults` or `AppLock`.
    var backgroundGraceProvider: @MainActor () -> Duration = { ScreenSessionModel.backgroundGrace }
    var isAppLockedProvider: @MainActor () -> Bool = { AutoUnlock.isAppLocked() }
    var isAppLockEnabledProvider: @MainActor () -> Bool = { ScreenSessionModel.isAppLockEnabled() }
    var appLockDelayProvider: @MainActor () -> Duration = { ScreenSessionModel.appLockDelay() }
    var lockAppProvider: @MainActor () -> Void = { ScreenSessionModel.lockAppIfNeeded() }
    /// Grace window waiting for AVKit's `willStartPictureInPicture` after `.background`.
    static let defaultPiPStartGrace: Duration = .milliseconds(500)
    var pipStartGrace: Duration = ScreenSessionModel.defaultPiPStartGrace

    /// `fileLink`: the computer's shared link (`FileTransferCenter`), so files keep moving after
    /// the screen closes; nil keeps the session's own (tests).
    /// This device is the computer's trackpad and keyboard, with no picture (Trackpad & Keyboard
    /// in a computer's menu).
    let isInputOnly: Bool
    let isWindowSession: Bool
    let initialAppBundleID: String?
    let initialAppName: String?
    var isChoosingWindow: Bool { isWindowSession && isConnected && session.selectedWindow == nil }
    var windowIsViewOnly: Bool { isWindowSession && session.activeConfig?.windowControl == false }
    var windowTitle: String {
        guard let selected = session.selectedWindow else { return isWindowSession ? "Open a Window" : device.name }
        return selected.title.isEmpty ? selected.app : "\(selected.title) — \(selected.app)"
    }

    func fitWindowToViewer() {
        session.resizeWindow(to: viewport)
    }

    init(device: SavedDevice, store: any ScreenSessionStore, fileLink: FileLink? = nil,
         session: ClientSession = ClientSession(), viewport: Viewport = Viewport(widthPoints: 1210, heightPoints: 834, scale: 2),
         inputOnly: Bool = false, window: Bool = false,
         initialAppBundleID: String? = nil, initialAppName: String? = nil,
         pictureInPicture: PictureInPictureController = PictureInPictureController()) {
        isWindowSession = window
        #if os(macOS)
        // A remote app has its own toolbar. Leave the whole picture free for the app.
        areControlsHidden = window || UserDefaults.standard.bool(forKey: "vantage.mac.controlsHidden")
        #endif
        self.isInputOnly = inputOnly && !window
        self.initialAppBundleID = (!window && !inputOnly) ? initialAppBundleID : nil
        self.initialAppName = (!window && !inputOnly) ? initialAppName : nil
        self.requestedAppBundleID = self.initialAppBundleID
        self.requestedAppName = self.initialAppName
        self.needsInitialAppModeViewport = self.initialAppBundleID != nil
        self.device = device
        self.store = store
        self.fileLink = fileLink
        self.session = session
        self.viewport = viewport
        self.pictureInPicture = pictureInPicture
        video = VideoStreamController()
        readPreferences()
        wire()
    }

    isolated deinit {
        ActiveSessionTracker.shared.end(ObjectIdentifier(self))
    }

    // MARK: The computer

    /// The saved computer as it is now (edits and what the host said arrive through the store).
    var savedDevice: SavedDevice { store.savedDevice(device.id) ?? device }
    /// What the host runs: what it said in this session, else what the saved computer remembers.
    var hostPlatform: HostPlatform { session.hostPlatform ?? savedDevice.platform }
    /// "Mac" or "PC", for everything the session says about the computer.
    var host: HostNoun { HostNoun(hostPlatform) }
    /// "⌘ acts as Ctrl" for a PC; "⌥Tab and ⌥Space send ⌘Tab and ⌘Space" for a Mac, when turned on.
    var keyRemap: KeyRemap {
        KeyRemap.forHost(hostPlatform, commandSendsControl: savedDevice.commandSendsControl,
                         optionTabSendsCommand: savedDevice.optionTabSendsCommand)
    }
    /// This computer's saved Natural Scrolling (an edit mid-session applies).
    var naturalScroll: Bool { savedDevice.naturalScroll }
    /// Effective Tracking Speed: this computer's override, else the global Controls setting.
    var effectiveTrackpadSensitivity: Double { savedDevice.trackpadSensitivity ?? trackpadSensitivity }
    /// Effective pointer preferences, substituting this computer's Scrolling Speed override when set.
    var effectivePointerPreferences: PointerPreferences {
        var prefs = globalPointerPreferences
        if let speed = savedDevice.scrollSpeed { prefs.scrollSpeed = ScrollSpeed.clamped(speed) }
        return prefs
    }
    /// This computer's own control strip if it has one, else the default, less what this device
    /// or the host can't use. Edits made mid-session (or synced in) show up straight away.
    var stripItems: [StripItem] {
        (savedDevice.controlStrip ?? defaultStripLayout).visibleItems(excluding: stripUnavailable)
    }

    /// `stripItems` with your own shortcuts in their places: those this device knows
    /// (`ShortcutLibrary`); one it doesn't is skipped, never removed.
    var stripEntries: [StripEntry] {
        let known = Set(shortcutLibrary.shortcuts.map(\.id))
        return (savedDevice.controlStrip ?? defaultStripLayout).visibleEntries(excluding: stripUnavailable, known: known)
    }

    /// What this session's strip leaves out, beyond what the device and host can't use.
    private var stripUnavailable: Set<StripItem> {
        var unavailable = StripItem.unavailable(on: hostPlatform)
        if !(isConnected && session.hostOffersApps) { unavailable.insert(.apps) } // a PC, an older host
        if !isSiriAvailable { unavailable.insert(.siri) } // a PC, an older host
        if appKeysHaveNothing { unavailable.insert(.appKeys) }
        if isInputOnly { unavailable.insert(.touchMode) } // the whole screen is the trackpad
        if isWindowSession {
            unavailable.formUnion([.spotlight, .missionControl, .applicationWindows, .showDesktop, .typePassword,
                                   .curtain, .siri, .apps, .appKeys])
            if windowIsViewOnly {
                unavailable.formUnion(Set(StripItem.allCases).subtracting([.sendFile, .macAudio, .selectText, .disconnect]))
            }
        }
        if isAppMode {
            unavailable.formUnion([.missionControl, .applicationWindows, .showDesktop, .siri, .spotlight])
        }
        if !offersSelectText { unavailable.insert(.selectText) } // no picture here, or no Live Text
        return unavailable
    }

    /// Trackpad & Keyboard on a Mac knows no front app, so App Keys could hold only your shortcuts
    /// for every app; with none it was a row with only +, so the item stays off the strip until
    /// there's one. A PC's App Keys works without a front app (+ makes an Every App shortcut).
    var appKeysHaveNothing: Bool {
        isInputOnly && hostPlatform != .windows && appKeys.isEmpty
    }

    /// Your own shortcuts (shared by every session; edits in Settings show up here at once).
    let shortcutLibrary = ShortcutLibrary.shared

    // MARK: Connection

    var isConnected: Bool { session.state == .connected }
    var isLive: Bool { isConnected && (hasPicture || isInputOnly) }
    /// Another device took the computer's screen over (`ClientSession.State.handedOff`).
    var handoff: SessionHandoff? {
        if case .handedOff(let handoff) = session.state { handoff } else { nil }
    }

    /// The steps the connecting card lists until the picture is up (`ConnectingStages`).
    var connectingStages: [ConnectingStages.Stage] {
        ConnectingStages.make(progress: session.progress, isConnected: isConnected, unlock: unlockStage)
    }

    /// How far unlocking a computer found locked has gone; nil while it isn't locked and wasn't
    /// unlocked on the way.
    private var unlockStage: ConnectingStages.Unlock? {
        guard isConnected else { return nil }
        let locked = session.hostStatus?.isScreenLocked == true
        let since = unlockStartedAt ?? session.progress.signedIn ?? .now
        if isUnlocking {
            return confirmationTask != nil && screenSharingTyping != .typing ? .confirming(since: since) : .typing(since: since)
        }
        if locked { return .needsYou }
        if let started = unlockStartedAt, let ended = unlockEndedAt { return .done(seconds: ended.timeIntervalSince(started)) }
        return nil
    }

    /// Face ID before the password, or the password going in, for a lock (by itself or from Unlock).
    private var isUnlocking: Bool {
        let locked = session.hostStatus?.isScreenLocked == true
        return isUnlockingAutomatically || (locked && (confirmationTask != nil || screenSharingTyping == .typing))
    }

    /// The card's Unlock step is waiting on Face ID (Touch ID, Optic ID, the passcode).
    var isConfirmingUnlock: Bool {
        if case .confirming? = unlockStage { true } else { false }
    }
    /// Why there's no live picture, if the computer has said.
    var screenNote: ScreenNote? {
        if session.isDisplayAsleep { return .asleep }
        if session.isScreenUnavailable { return .unavailable }
        return nil
    }
    /// Wake was tapped and the display hasn't come on yet (clears itself after a while so the
    /// button works again if the computer didn't answer).
    var isWakeRequested: Bool { wakeRequest.value != nil }

    /// Connects, and keeps the collaborators in step with the connection from here on.
    func start(viewport: Viewport, panelNativeScale: Double? = nil) {
        guard phase == .idle else { return }
        phase = .running
        ActiveSessionTracker.shared.begin(ObjectIdentifier(self))
        self.viewport = viewport
        self.panelNativeScale = panelNativeScale
        if let fileLink { session.useFileLink(fileLink) }
        session.files.onReceived = { [weak self] transfer in self?.showReceived(transfer) }
        #if DEBUG
        if let millis = ClientOptions.slowFilesMillis { session.files.chunkDelayForTesting = .milliseconds(millis) }
        #endif
        applySavedChoices()
        input.mode = touchMode
        input.naturalScroll = naturalScroll
        input.trackpadSensitivity = effectiveTrackpadSensitivity
        input.preferences = effectivePointerPreferences
        input.keyRemap = keyRemap
        input.moveCoalescingInterval = .milliseconds(8)
        refreshSavedSignIn()
        input.relativeOnly = isInputOnly
        input.hostPlatform = hostPlatform
        input.onPencilHoverChange = { [weak self] in
            guard let self, isPencilHovering != input.isPencilHovering else { return }
            isPencilHovering = input.isPencilHovering
        }
        watchDefaults()
        startWatching()
        updatePictureInPictureEligibility()
        connect(pairingCode: ClientOptions.pairingCode)
        startFeedbackLoop()
        startLastScreen()
    }

    /// A Trackpad & Keyboard session has no picture to keep.
    private func startLastScreen() {
        guard !isInputOnly, !isWindowSession else { return }
        let recorder = LastScreenRecorder(deviceID: device.id, video: video) { [weak self] in
            guard let self else { return false }
            return isLive && store.savedDevice(device.id) != nil
        }
        recorder.start()
        lastScreen = recorder
    }

    /// Lets go of the connection and everything the session was doing. The computer's transfers
    /// outlive this screen; they just stop being reported here.
    func stop() {
        guard phase == .running else { return }
        phase = .stopped
        ActiveSessionTracker.shared.end(ObjectIdentifier(self))
        endSelectText(returningToSession: false)
        promptLoupe.reset()
        pendingPinIconBundleIDs.removeAll()
        lastMeasuredMenuBarHeight = nil
        needsInitialAppModeViewport = false
        pendingInitialMenuBarRefit = false
        appFocusSnapshot = nil
        isGestureActive = false
        // Before the picture is still there.
        lastScreen?.finish()
        lastScreen = nil
        // Before the watchers go: a clip being prepared, recorded or transcribed is dropped (and
        // the computer told, while the connection is still up), so the mic never opens afterwards.
        dictation.cancel()
        liveMic.stop()
        feedbackTask?.cancel()
        feedbackTask = nil
        pipStartGraceTask?.cancel()
        pipStartGraceTask = nil
        appLockTimeoutTask?.cancel()
        appLockTimeoutTask = nil
        holdLimit?.cancel()
        holdLimit = nil
        endBackgroundTime?()
        endBackgroundTime = nil
        activeBeginBackgroundTime = nil
        activeBackgroundTimeRemaining = nil
        backgroundedAt = nil
        isPiPStreamPaused = false
        pictureInPicture.invalidate()
        viewportDebounce?.cancel()
        releaseUnlock()
        cancelPasswordEntry()
        autoUnlockTask?.cancel()
        autoUnlockTask = nil
        dictationReturnTask?.cancel()
        dictationReturnTask = nil
        cancelPendingClipboardSend(flushHeldInput: false)
        for watcher in watchers { watcher.cancel() }
        watchers = []
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        defaultsObserver = nil
        logInOffer.stop()
        ScreenSharingLogIn.shared.cancelSessionRequest(for: device.id)
        clipboardNotice.clear()
        pastePermissionNote.clear()
        receivedNotice.clear()
        macAudioNotice.clear()
        appModeNotice.clear()
        wakeRequest.clear()
        #if os(macOS)
        fullScreenNotice.clear()
        showsFullScreenExit = false
        #endif
        macAudio.setWanted(false)
        session.files.onReceived = nil
        input.cancelPendingMoves()
        session.disconnect(endingSession: true)
    }

    /// Disconnect from the strip, the menu, or the overlay. Files keep moving without the screen
    /// on a current host (the device list shows them). Only an older host, which would stop
    /// them, gets the one confirmation Disconnect ever asks for.
    func disconnect() {
        if disconnectWouldStopFiles { isConfirmingDisconnect = true } else { end() }
    }

    /// Ending the screen session would cut files still moving (an older host keeps no file
    /// channel without the screen).
    var disconnectWouldStopFiles: Bool {
        session.files.hasActiveTransfers && session.fileLink.macKeepsFiles == false
    }

    /// Disconnects for good: the screen closes.
    func end() {
        Self.log.notice("session ended by the person (\(String(describing: self.session.state), privacy: .public))")
        if hadConnection { store.markLeft(device.id) }
        hadConnection = false
        stop()
        isEnded = true
    }

    /// Retry after a failure: the same wiring, with the saved choices as they are now (a refused
    /// Curtain cleared its choice; sound or Curtain may have changed while the session was down).
    func retry() {
        Self.log.notice("retry after: \(String(describing: self.session.state), privacy: .public)")
        applySavedChoices()
        connect(pairingCode: ClientOptions.pairingCode)
    }

    /// The saved computer's sound, Curtain and display-fitting choices, applied to the player and
    /// the connection.
    private func applySavedChoices() {
        applyAudioChoice()
        session.setCurtain(wantsCurtain)
        // Until the person chooses, the session decides from the platform its host names in the
        // handshake (a PC added by hand is saved as a Mac until it first answers).
        session.setFitDisplay(savedDevice.fitDisplayChosen == true ? wantsFitDisplay : nil)
        session.setQuality(quality)
    }

    func submitPairingCode(_ code: String) { connect(pairingCode: code) }

    private func connect(pairingCode: String?) {
        session.connect(to: deviceToConnect, viewport: requestedViewport, pairingCode: pairingCode, inputOnly: isInputOnly, window: isWindowSession)
    }

    /// The computer as opened, with the identity on record now. Forget Identity (the identity-changed
    /// card, Edit Computer) is the person's decision that the next connection is a first one, so a
    /// retry may not carry the key the session opened with; a key learned or replaced during this
    /// session is recorded the moment it connects, so it holds here too. Reconnections inside one
    /// connection keep `ClientSession`'s own copy and still refuse any other key.
    var deviceToConnect: SavedDevice {
        var target = device
        if let saved = store.savedDevice(device.id) { target.hostPublicKey = saved.hostPublicKey }
        return target
    }

    /// Cancels pending input, releases held keys/buttons on the computer, stops active dictation
    /// for review, exits Select Text, clears sticky modifiers, and notes leaving. Runs every time
    /// the app leaves the foreground, including when entering Picture in Picture.
    private func cleanUpInputAndSecurityForBackground(releasingOnHost: Bool) {
        dictationReturnTask?.cancel()
        dictationReturnTask = nil
        cancelPendingClipboardSend(flushHeldInput: false)
        promptLoupe.cancelManualFocus()
        input.cancelPendingMoves()
        if releasingOnHost, session.state == .connected {
            sendHostCommand(.releaseAllInput)
        }
        if dictation.isListening { dictation.stop(then: .review) }
        liveMic.stopForBackgroundOrLock()
        stickyModifiers = []
        noteLeaving()
    }

    /// The app left the screen (background, the Mac going to sleep): let go of the connection
    /// and anything held, keeping the intent to come back.
    func suspend() {
        pipStartGraceTask?.cancel()
        pipStartGraceTask = nil
        appLockTimeoutTask?.cancel()
        appLockTimeoutTask = nil
        holdLimit?.cancel()
        holdLimit = nil
        didEnterBackgroundFallback = true
        cleanUpInputAndSecurityForBackground(releasingOnHost: false)
        session.suspendForBackground()
    }

    /// Settings → Connection → Stay Connected After Leaving, in seconds (0 is Off).
    static let backgroundGraceKey = "vantage.backgroundGrace"
    static let standardBackgroundGrace = 30
    static var backgroundGrace: Duration {
        let defaults = UserDefaults.standard
        let seconds = defaults.object(forKey: backgroundGraceKey) == nil ? standardBackgroundGrace : defaults.integer(forKey: backgroundGraceKey)
        return .seconds(max(0, seconds))
    }

    private(set) var isInBackground = false
    @ObservationIgnored private var isPiPStreamPaused = false
    @ObservationIgnored private var backgroundedAt: ContinuousClock.Instant?
    @ObservationIgnored private var didEnterBackgroundFallback = false
    @ObservationIgnored private var pipStartGraceTask: Task<Void, Never>?
    @ObservationIgnored private var appLockTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var activeBeginBackgroundTime: ((_ expired: @escaping @MainActor @Sendable () -> Void) -> (end: () -> Void, remaining: () -> Duration?)?)?
    @ObservationIgnored private var activeBackgroundTimeRemaining: (() -> Duration?)?
    private var holdLimit: Task<Void, Never>?
    /// How long before the system's background deadline the held connection is let go.
    static let backgroundTimeMargin: Duration = .seconds(5)
    private static let clientLog = Log(.client)
    private var endBackgroundTime: (() -> Void)?

    /// The iPhone or iPad app went to the background. Input and security cleanup always run
    /// immediately. When PiP is starting, active, or eligible to auto-start, the stream stays
    /// live (or waits briefly for AVKit's `willStartPictureInPicture`) without calling
    /// `holdForBackground()` or `streamPause(true)`. Otherwise — or once the grace window expires,
    /// PiP fails to start, or PiP closes while still in background — this falls back to
    /// `holdForBackground()` / `suspend()` exactly once.
    func leave(beginBackgroundTime: ((_ expired: @escaping @MainActor @Sendable () -> Void) -> (end: () -> Void, remaining: () -> Duration?)?)? = nil) {
        isInBackground = true
        pictureInPicture.leftApp()
        backgroundedAt = ContinuousClock.now
        didEnterBackgroundFallback = false
        activeBeginBackgroundTime = beginBackgroundTime
        cleanUpInputAndSecurityForBackground(releasingOnHost: true)

        if isAppLockedProvider() {
            didEnterBackgroundFallback = true
            pictureInPicture.stop(reason: "app locked")
            suspend()
            return
        }

        updatePictureInPictureEligibility()

        if pictureInPicture.isActiveOrStarting {
            pipStartGraceTask?.cancel()
            pipStartGraceTask = nil
            endBackgroundTime?()
            endBackgroundTime = nil
            activeBackgroundTimeRemaining = nil
            scheduleAppLockTimeoutIfNeeded()
            return
        }

        if phase == .running, session.state == .connected, pictureInPicture.canStartAutomaticPiP {
            beginBackgroundTimeIfNeeded()
            let grace = pipStartGrace
            pipStartGraceTask?.cancel()
            pipStartGraceTask = Task { [weak self] in
                do { try await Task.sleep(for: grace) } catch { return }
                guard let self, self.isInBackground, !self.pictureInPicture.isActiveOrStarting,
                      !self.didEnterBackgroundFallback else { return }
                self.pipStartGraceTask = nil
                self.enterBackgroundFallback(systemExpired: false)
            }
            return
        }

        enterBackgroundFallback(systemExpired: false)
    }

    private func beginBackgroundTimeIfNeeded() {
        guard endBackgroundTime == nil,
              let time = activeBeginBackgroundTime?({ [weak self] in self?.holdRanOut(systemExpired: true) }) else { return }
        endBackgroundTime = time.end
        activeBackgroundTimeRemaining = time.remaining
    }

    /// Enters ordinary background hold/suspend at most once per `leave(...)`.
    private func enterBackgroundFallback(systemExpired: Bool) {
        guard isInBackground, !didEnterBackgroundFallback else { return }
        didEnterBackgroundFallback = true
        pipStartGraceTask?.cancel()
        pipStartGraceTask = nil
        appLockTimeoutTask?.cancel()
        appLockTimeoutTask = nil

        if systemExpired {
            holdRanOut(systemExpired: true)
            return
        }

        let grace = backgroundGraceProvider()
        guard phase == .running, grace > .zero, session.state == .connected else {
            suspend()
            if let end = endBackgroundTime {
                endBackgroundTime = nil
                activeBackgroundTimeRemaining = nil
                end()
            }
            return
        }
        guard session.holdForBackground() else {
            suspend()
            if let end = endBackgroundTime {
                endBackgroundTime = nil
                activeBackgroundTimeRemaining = nil
                end()
            }
            return
        }
        macAudio.connectionLost() // starts again from the host's next audioConfig
        beginBackgroundTimeIfNeeded()
        let remaining = activeBackgroundTimeRemaining
        holdLimit?.cancel()
        holdLimit = Task { [weak self] in
            // Once a second: the setting's time, or a little before the system's own deadline,
            // whichever comes first, while the goodbye can still leave.
            let deadline = ContinuousClock.now + grace
            while ContinuousClock.now < deadline {
                if let left = remaining?(), left <= Self.backgroundTimeMargin {
                    Self.clientLog.info("away: the system's background time is nearly up (\(left.components.seconds, privacy: .public) s)")
                    break
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            self?.holdRanOut(systemExpired: false)
        }
    }

    private func scheduleAppLockTimeoutIfNeeded() {
        appLockTimeoutTask?.cancel()
        appLockTimeoutTask = nil
        guard isInBackground, isAppLockEnabledProvider() else { return }
        let configuredDelay = appLockDelayProvider()
        let remaining: Duration
        if let backgroundedAt {
            let elapsed = ContinuousClock.now - backgroundedAt
            remaining = max(.zero, configuredDelay - elapsed)
        } else {
            remaining = configuredDelay
        }
        if remaining <= .zero {
            appLockTimeoutFired()
            return
        }
        appLockTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: remaining) } catch { return }
            self?.appLockTimeoutFired()
        }
    }

    private func appLockTimeoutFired() {
        appLockTimeoutTask = nil
        guard isInBackground, !didEnterBackgroundFallback else { return }
        didEnterBackgroundFallback = true
        Self.clientLog.info("away: App Lock timeout elapsed during PiP; stopping PiP and suspending")
        lockAppProvider()
        pictureInPicture.stop(reason: "app lock timeout")
        suspend()
        if let end = endBackgroundTime {
            endBackgroundTime = nil
            activeBackgroundTimeRemaining = nil
            end()
        }
    }

    /// The time away ran out (or the system took it back): let go as `suspend()` always has. The
    /// socket is cancelled at once; the system's own expiry must hear back before it returns,
    /// while our own limit gives the goodbye a moment to leave.
    private func holdRanOut(systemExpired: Bool) {
        pipStartGraceTask?.cancel()
        pipStartGraceTask = nil
        appLockTimeoutTask?.cancel()
        appLockTimeoutTask = nil
        holdLimit?.cancel()
        holdLimit = nil
        didEnterBackgroundFallback = true
        if session.isHeldInBackground || (isInBackground && !pictureInPicture.isActiveOrStarting) {
            suspend()
        }
        guard let end = endBackgroundTime else { return }
        endBackgroundTime = nil
        activeBackgroundTimeRemaining = nil
        if systemExpired {
            end()
        } else {
            Task { try? await Task.sleep(for: .seconds(1)); end() }
        }
    }

    /// The app is back: the held connection picks up where it was, or the connection is made again.
    /// Picture in Picture ends here, however the person came back. AVKit ends it by itself only
    /// from the floating window's own buttons, and until it ends the picture is in that window and
    /// the session behind it is empty.
    func resume() {
        let isReturning = isInBackground
        isInBackground = false
        backgroundedAt = nil
        didEnterBackgroundFallback = false
        activeBeginBackgroundTime = nil
        activeBackgroundTimeRemaining = nil
        pipStartGraceTask?.cancel()
        pipStartGraceTask = nil
        appLockTimeoutTask?.cancel()
        appLockTimeoutTask = nil
        holdLimit?.cancel()
        holdLimit = nil
        endBackgroundTime?()
        endBackgroundTime = nil
        let wasFloating = pictureInPicture.isActiveOrStarting
        pictureInPicture.returnedToApp(fromBackground: isReturning)
        if !pictureInPicture.isActiveOrStarting {
            macAudio.setPlaybackPaused(false)
            if isPiPStreamPaused {
                isPiPStreamPaused = false
                if session.state == .connected, !session.isHeldInBackground {
                    session.send(.streamPause(StreamPause(paused: false)))
                    session.send(.requestKeyframe)
                }
            }
        }
        #if os(iOS)
        clipboardWatch.cameBack(at: .now)
        offerClipboardIfDue()
        #endif
        if session.isHeldInBackground {
            // Arm the next picture epoch before releasing the hold so an immediate resumed frame
            // isn't tagged with the old epoch and discarded while the connecting cover stays up.
            if session.state == .connected {
                pictureEpoch &+= 1
                pictureWaitStartedAt = .now
                pictureWaitReason = "resume"
                pictureReadyLoggedEpoch = nil
                video.resetFirstFrame(epoch: pictureEpoch, requiringNewConfig: false)
            }
            if session.resumeFromHold() { return }
        }
        if !pictureInPicture.isActiveOrStarting || !wasFloating { session.retryNow() }
    }

    /// The session view changed size (a fold, a rotation, a resize). Once it has settled, the
    /// host is asked to fit the new shape, so a live resize asks once, not per frame. Tiny safe-area
    /// jitter (<= 4 pt at the same scale while a picture is already live) is ignored so 1–2 pt
    /// Dynamic Island / home-indicator fluctuations never trigger a multi-second virtual display swap.
    func viewportChanged(_ viewport: Viewport) {
        guard viewport.widthPoints > 0, viewport.heightPoints > 0, viewport.scale > 0,
              viewport != self.viewport else { return }
        if hasPicture, viewport.scale == self.viewport.scale,
           abs(viewport.widthPoints - self.viewport.widthPoints) <= 4,
           abs(viewport.heightPoints - self.viewport.heightPoints) <= 4 {
            return
        }
        self.viewport = viewport
        scheduleViewportUpdate()
    }

    /// The session window's physical panel scale (`UIScreen.nativeScale` on iOS/iPadOS when on
    /// the built-in display; nil on external displays, Mac, and visionOS).
    @ObservationIgnored private var panelNativeScale: Double?

    func panelNativeScaleChanged(_ scale: Double?) {
        let normalized = scale.flatMap { $0 > 0 ? $0 : nil }
        guard normalized != panelNativeScale else { return }
        let previous = requestedViewport
        panelNativeScale = normalized
        guard phase == .running, requestedViewport != previous else { return }
        scheduleViewportUpdate()
    }

    private func scheduleViewportUpdate() {
        viewportDebounce?.cancel()
        // Select Text reads the picture as it was; the computer refits once it closes.
        if isSelectingText {
            viewportHeldForSelectText = true
            return
        }
        // Until the first picture the session hears the latest shape at once (it asks the host
        // at most once at a time), so the picture opens fitted to the view as it settled.
        guard hasPicture else {
            session.updateViewport(requestedViewport)
            return
        }
        let delay = viewportResizes.delay()
        viewportDebounce = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self else { return }
            if isSelectingText { viewportHeldForSelectText = true; return }
            session.updateViewport(requestedViewport)
        }
    }

    /// Where Display Size is on its slider (`DisplaySize.position`): under the finger while one moves
    /// it, else as saved for this computer.
    var displaySizePosition: Double { draggedDisplaySize ?? savedDevice.displaySizePosition }
    private var draggedDisplaySize: Double?

    /// A finger is on the Display Size slider. The computer is asked for the size once, when it lets
    /// go: on a Mac each one can be a new virtual display.
    var isDraggingDisplaySize = false {
        didSet {
            guard !isDraggingDisplaySize, let position = draggedDisplaySize else { return }
            draggedDisplaySize = nil
            setDisplaySize(position)
        }
    }

    /// The Display Size slider moved: under a finger, or a stop at a time without one (VoiceOver),
    /// when each stop counts at once.
    func moveDisplaySize(to position: Double) {
        let stop = DisplaySize.stop(nearest: position)
        if isDraggingDisplaySize { draggedDisplaySize = stop } else { setDisplaySize(stop) }
    }

    /// The viewport the computer is asked to fit: this device's, scaled by Display Size FIRST. In
    /// native App Mode, adds the cached physical Mac menu bar height afterwards so Display Size
    /// scaling never distorts the Mac's menu bar height.
    var requestedViewport: Viewport { requestedViewport(atDisplaySize: savedDevice.displaySizePosition) }

    private func requestedViewport(atDisplaySize position: Double) -> Viewport {
        if isWindowSession { return viewport }
        var scaled = DisplaySize.applied(at: position, to: viewport, on: hostPlatform, panelNativeScale: panelNativeScale)
        if isAppModeActive {
            let menuBar = lastMeasuredMenuBarHeight ?? 30
            scaled.heightPoints += max(0, menuBar)
        }
        return scaled
    }

    /// Display Size offers itself while the computer fits its display to this device.
    var isDisplaySizeAvailable: Bool { isConnected && isFittingDisplay && !isInputOnly }

    /// Saved for this computer, which is asked to refit.
    func setDisplaySize(_ position: Double) {
        store.setDisplaySize(position, for: device.id)
        session.updateViewport(requestedViewport)
    }

    /// The computer's display in points ("1336 × 700"): what it's asked for while the slider moves
    /// and until it answers, else what it has.
    var fittedDisplaySize: CGSize? {
        guard isFittingDisplay, let display = session.activeConfig?.display else { return nil }
        guard draggedDisplaySize != nil || session.isRefitting else { return CGSize(width: display.pointWidth, height: display.pointHeight) }
        let asked = requestedViewport(atDisplaySize: displaySizePosition)
        return CGSize(width: asked.widthPoints, height: asked.heightPoints)
    }

    /// Wake/Retry, or a tap on the computer's screen while there's no live picture.
    func wakeDisplay() {
        guard !isWakeRequested else { return }
        session.wakeDisplay()
        wakeRequest.show(true, for: .seconds(6))
    }

    // MARK: Actions

    func sendHostCommand(_ command: HostCommand) {
        session.send(.hostCommand(HostCommandMessage(command: command)))
    }

    /// A protected window on the regular Windows desktop can still take Escape.
    /// No other security prompt advertises this, including an inaccessible desktop.
    var canSendEscapeToHiddenWindow: Bool {
        guard host.isWindows, phase == .running, isLive, !session.isHeldInBackground,
              !isSelectingText, !AutoUnlock.isAppLocked(), session.goingAway == nil,
              let status = session.hostStatus, !status.isScreenLocked, status.isSecureInputActive,
              status.canSendEscape == true else { return false }
        #if os(macOS)
        if isViewOnly { return false }
        #endif
        return true
    }

    func sendEscapeToHiddenWindow() {
        guard canSendEscapeToHiddenWindow else { return }
        stickyModifiers = []
        input.tapChord(keyCode: 0x35, modifiers: [])
    }

    /// A chord from the control strip, the keyboard or the Mac's menus.
    func tapChord(keyCode: UInt16, modifiers: KeyModifiers) {
        input.tapChord(keyCode: keyCode, modifiers: modifiers)
    }

    /// Sends a shortcut, except one that opens an administrator app on a PC whose host can't
    /// control it (Task Manager would sit there, out of reach): that asks first.
    func sendShortcut(_ shortcut: HostShortcut) {
        if shortcut.opensAdminApp && session.hostBlocksAdminApps {
            adminShortcutToConfirm = shortcut
            return
        }
        input.tapChord(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers)
        if shortcut.expectsTextInput {
            noteShortcutForKeyboard(expectsTextInput: true)
        } else {
            // Desktop switches and undo/redo don't intend to raise the keyboard over what opens.
            textFocusKeyboard.clearPress()
        }
    }

    /// The person chose to open the administrator app anyway.
    func confirmAdminShortcut() {
        guard let shortcut = adminShortcutToConfirm else { return }
        adminShortcutToConfirm = nil
        input.tapChord(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers)
        if shortcut.expectsTextInput {
            noteShortcutForKeyboard(expectsTextInput: true)
        } else {
            textFocusKeyboard.clearPress()
        }
    }

    /// Choosing the computer's own clipboard needs only its normal Paste shortcut.
    /// In particular it never consults this device's pasteboard or replaces the remote one.
    func clipboardUnavailableReason(_ command: ClipboardCommand) -> String? {
        guard phase == .running, isLive, !session.isHeldInBackground, !isSelectingText, !AutoUnlock.isAppLocked(),
              session.goingAway == nil else { return "Wait for the session to resume." }
        #if os(macOS)
        if isViewOnly { return "Turn off View Only first." }
        #endif
        if !session.mayControlWindow { return "This window can’t take input right now." }
        if command != .pasteFromComputer, session.capabilities?.clipboard == false {
            return "This computer can't receive the clipboard."
        }
        let focus = PasswordFocus(session.hostStatus, host: host)
        switch focus {
        case .lockScreen: return "Unlock \(host.the) first."
        case .blocked: return "Wait until \(host.the) can take input."
        case .secureField where command != .sendClipboard: return "Paste is unavailable in a secure field."
        default: return nil
        }
    }

    func performClipboardCommand(_ command: ClipboardCommand) {
        guard clipboardUnavailableReason(command) == nil else { return }
        switch command {
        case .sendClipboard: sendClipboard()
        case .pasteFromDevice: sendClipboard(paste: true)
        case .pasteFromComputer: pasteOnComputer()
        }
    }

    private func pasteOnComputer(modifiers: KeyModifiers? = nil) {
        pastePermissionNote.clear()
        stickyModifiers = []
        input.tapChord(keyCode: 0x09, modifiers: modifiers ?? (host.isWindows ? .control : .command))
    }

    private func beginHoldingInputForPaste() {
        input.flushPendingMoves()
        isHoldingInputForPaste = true
    }

    private func releaseHeldInputAfterPaste(send: Bool) {
        if send { input.flushPendingMoves() }
        isHoldingInputForPaste = false
        let queued = pendingInputAfterPaste
        pendingInputAfterPaste.removeAll()
        if !queued.isEmpty {
            let willFlush = send && !isSelectingText
            Self.log.info("paste input hold released: \(willFlush ? "flushed" : "dropped", privacy: .public) \(queued.count, privacy: .public) message(s) (send=\(send ? "yes" : "no", privacy: .public), selectingText=\(self.isSelectingText ? "yes" : "no", privacy: .public))")
        }
        if send && !isSelectingText {
            for message in queued { session.send(message) }
        }
    }

    private func cancelPendingClipboardSend(flushHeldInput: Bool) {
        clipboardSendTask?.cancel()
        clipboardSendTask = nil
        if isHoldingInputForPaste {
            releaseHeldInputAfterPaste(send: flushHeldInput)
        }
    }

    /// Send Clipboard: whatever is on the clipboard here, now, and a word when that isn't what the
    /// person expects (nothing there, a file, the paste prompt declined, too large). Large image
    /// PNG encoding runs off `@MainActor` so the stream and UI never hitch.
    @discardableResult
    func sendClipboard(paste: Bool = false, onSent: (() -> Void)? = nil) -> Bool {
        let command: ClipboardCommand = paste ? .pasteFromDevice : .sendClipboard
        guard clipboardUnavailableReason(command) == nil else { return false }
        let target = session.inputTargetRevision
        pastePermissionNote.clear()
        clipboardOffer.clear()
        cancelPendingClipboardSend(flushHeldInput: true)

        let started = ContinuousClock.now
        let prepared = ClipboardSync.preparePayloadForSending()
        let waited = ContinuousClock.now - started
        // The system paste prompt can outlive this session or its input target.
        guard target == session.inputTargetRevision, clipboardUnavailableReason(command) == nil else { return false }

        if !prepared.needsBackgroundWork {
            #if os(macOS)
            let finished = prepared.finish()
            ClipboardSync.recordSent(finished.raw, changeCount: prepared.changeCount)
            return finishClipboardSend(payload: finished.payload, problem: finished.problem, waited: waited,
                                       command: command, paste: paste, target: target, onSent: onSent)
            #else
            let finished = prepared.finish()
            if prepared.immediateProblem == nil { ClipboardSync.logSendResult(finished, waited: prepared.waited) }
            return finishClipboardSend(payload: finished.payload, problem: finished.problem, waited: waited,
                                       command: command, paste: paste, target: target, onSent: onSent)
            #endif
        }

        if paste { beginHoldingInputForPaste() }
        clipboardSendTask = Task { [weak self] in
            #if os(macOS)
            let finished = await Task.detached(priority: .userInitiated) { prepared.finish() }.value
            guard let self, !Task.isCancelled else { return }
            self.clipboardSendTask = nil
            guard target == self.session.inputTargetRevision, self.clipboardUnavailableReason(command) == nil else {
                if paste { self.releaseHeldInputAfterPaste(send: false) }
                return
            }
            guard ClipboardSync.recordSent(finished.raw, changeCount: prepared.changeCount) else {
                if paste { self.releaseHeldInputAfterPaste(send: true) }
                return
            }
            if paste {
                self.input.flushPendingMoves()
                self.isHoldingInputForPaste = false
            }
            self.finishClipboardSend(payload: finished.payload, problem: finished.problem, waited: waited,
                                     command: command, paste: paste, target: target, onSent: onSent)
            if paste { self.releaseHeldInputAfterPaste(send: true) }
            #else
            let finished = await Task.detached(priority: .userInitiated) { prepared.finish() }.value
            guard let self, !Task.isCancelled else { return }
            self.clipboardSendTask = nil
            guard target == self.session.inputTargetRevision, self.clipboardUnavailableReason(command) == nil else {
                if paste { self.releaseHeldInputAfterPaste(send: false) }
                return
            }
            if prepared.immediateProblem == nil { ClipboardSync.logSendResult(finished, waited: prepared.waited) }
            if paste {
                self.input.flushPendingMoves()
                self.isHoldingInputForPaste = false
            }
            self.finishClipboardSend(payload: finished.payload, problem: finished.problem, waited: waited,
                                     command: command, paste: paste, target: target, onSent: onSent)
            if paste { self.releaseHeldInputAfterPaste(send: true) }
            #endif
        }
        return false
    }

    @discardableResult
    private func finishClipboardSend(payload: ClipboardPayload, problem: ClipboardProblem?, waited: Duration,
                                     command: ClipboardCommand, paste: Bool, target: UInt64,
                                     onSent: (() -> Void)?) -> Bool {
        if !payload.isEmpty {
            session.send(.clipboard(payload))
            #if canImport(UIKit)
            ClipboardHistory(device.id).noteSent(payload)
            #endif
            if paste { pasteOnComputer() }
            onSent?()
        }
        #if os(iOS)
        if problem == .notAllowed || problem == .unreadable {
            // Declined, or read nothing without asking: the note says which, with the way to Settings.
            let note: PasteNote = problem == .notAllowed ? .declined : .unreadable(command, revision: target, id: UUID())
            pastePermissionNote.show(note, for: .seconds(usesVoiceOver ? 20 : 10))
        } else if let problem {
            clipboardNotice.show(problem.message(host: host), for: .seconds(usesVoiceOver ? 10 : 5))
        }
        // Reading another app's copy waits on iOS's "Allow Paste?" while it's up; a read that took
        // this long was that prompt. Once, say where to make it stop asking.
        if !payload.isEmpty, waited > ClipboardOffer.promptedReadTime {
            Self.clipboardLog.info("send: the read waited \(waited.components.seconds * 1000 + waited.components.attoseconds / 1_000_000_000_000_000) ms (the paste prompt)")
            if !UserDefaults.standard.bool(forKey: ClipboardOffer.noteShownKey) {
                UserDefaults.standard.set(true, forKey: ClipboardOffer.noteShownKey)
                pastePermissionNote.show(.allowTip, for: .seconds(usesVoiceOver ? 20 : 10))
            }
        }
        clipboardWatch.noteRead()
        #else
        if let problem { clipboardNotice.show(problem.message(host: host), for: .seconds(usesVoiceOver ? 10 : 5)) }
        #endif
        return !payload.isEmpty
    }

    #if os(iOS)
    /// iOS can return nothing without offering "Allow Paste". A second, explicit tap on
    /// Apple's Paste button supplies the copy. Never paste after the notice or target changed.
    func acceptSystemPaste(_ item: SystemClipboardItem?, for note: PasteNote) {
        guard pastePermissionNote.value == note, case let .unreadable(command, target, _) = note else { return }
        pastePermissionNote.clear()
        guard target == session.inputTargetRevision, clipboardUnavailableReason(command) == nil else { return }
        guard let payload = item?.payload.fittingTheWire().payload, !payload.isEmpty else {
            let problem: ClipboardProblem = item == nil ? .unreadable : .tooLarge
            clipboardNotice.show(problem.message(host: host), for: .seconds(usesVoiceOver ? 10 : 5))
            return
        }
        clipboardWatch.noteRead()
        session.send(.clipboard(payload))
        if command == .pasteFromDevice { pasteOnComputer() }
    }
    #endif

    private static let clipboardLog = Log(.clipboard)

    #if os(macOS)
    /// Just before a paste chord goes to the computer: something copied here since the last sync
    /// goes over first, so the paste there has it (the host writes it before it posts the key).
    /// When a large TIFF needs PNG conversion, encoding runs off `@MainActor` and the paste chord
    /// is sent right after the clipboard payload arrives on the send queue.
    @discardableResult func pasteThroughClipboard(allowFiles: Bool = false, modifiers: KeyModifiers? = nil) -> Bool {
        cancelPendingClipboardSend(flushHeldInput: true)
        if isWindowSession {
            guard session.mayControlWindow, !isViewOnly else { return true }
            let paste = ClipboardSync.prepareWindowPaste()
            if !paste.files.isEmpty {
                if allowFiles && canSendFiles { session.files.send(paste.files, securityScoped: true) }
                return true
            }
            guard let prepared = paste.send else { return true }
            if !prepared.needsBackgroundWork {
                let finished = prepared.finish()
                guard ClipboardSync.recordSent(finished.raw, changeCount: prepared.changeCount),
                      !finished.payload.isEmpty else { return true }
                session.send(.clipboard(finished.payload))
                return false
            }
            let target = session.inputTargetRevision
            beginHoldingInputForPaste()
            clipboardSendTask = Task { [weak self] in
                let finished = await Task.detached(priority: .userInitiated) { prepared.finish() }.value
                guard let self, !Task.isCancelled else { return }
                self.clipboardSendTask = nil
                guard target == self.session.inputTargetRevision, self.session.mayControlWindow, !self.isViewOnly else {
                    self.releaseHeldInputAfterPaste(send: false)
                    return
                }
                guard ClipboardSync.recordSent(finished.raw, changeCount: prepared.changeCount),
                      !finished.payload.isEmpty else {
                    self.releaseHeldInputAfterPaste(send: true)
                    return
                }
                self.input.flushPendingMoves()
                self.session.send(.clipboard(finished.payload))
                self.isHoldingInputForPaste = false
                self.pasteOnComputer(modifiers: modifiers)
                self.releaseHeldInputAfterPaste(send: true)
            }
            return true
        } else if let prepared = ClipboardSync.prepareChangedPayload() {
            if !prepared.needsBackgroundWork {
                let finished = prepared.finish()
                guard ClipboardSync.general.recordSent(finished.raw, changeCount: prepared.changeCount, skipEcho: true),
                      !finished.payload.isEmpty else { return false }
                session.send(.clipboard(finished.payload))
                return false
            }
            let target = session.inputTargetRevision
            beginHoldingInputForPaste()
            clipboardSendTask = Task { [weak self] in
                let finished = await Task.detached(priority: .userInitiated) { prepared.finish() }.value
                guard let self, !Task.isCancelled else { return }
                self.clipboardSendTask = nil
                guard target == self.session.inputTargetRevision, !self.isViewOnly, !self.session.isHeldInBackground else {
                    self.releaseHeldInputAfterPaste(send: false)
                    return
                }
                let isEcho = finished.raw == ClipboardSync.general.lastSynced
                guard ClipboardSync.recordSent(finished.raw, changeCount: prepared.changeCount) else {
                    self.releaseHeldInputAfterPaste(send: true)
                    return
                }
                self.input.flushPendingMoves()
                if !isEcho, !finished.payload.isEmpty {
                    self.session.send(.clipboard(finished.payload))
                }
                self.isHoldingInputForPaste = false
                self.pasteOnComputer(modifiers: modifiers)
                self.releaseHeldInputAfterPaste(send: true)
            }
            return true
        }
        return false
    }
    #endif

    /// A key typed on the software keyboard (iPad): Unicode text is the default. Keystrokes mode,
    /// or any held ⌘/⌥/⌃, sends real key presses so shortcuts like ⌘C work from it.
    func typeFromSoftwareKeyboard(_ text: String) {
        if keyboardMode == .keystrokes || !stickyModifiers.isEmpty {
            input.typeCharacters(text, modifiers: stickyModifiers)
            stickyModifiers = []
        } else {
            input.typeText(text)
        }
    }

    /// A key from the software keyboard's accessory (Return, arrows): with the latched modifiers.
    func tapKeyWithStickyModifiers(_ keyCode: UInt16) {
        input.tapChord(keyCode: keyCode, modifiers: stickyModifiers)
        stickyModifiers = []
    }

    // MARK: Type Password

    /// The status banner's Unlock / Approve button, while the Mac's lock screen or a secure field
    /// blocks typing.
    var unlockOffer: HostUnlockOffer? {
        guard passwordTarget != nil else { return nil }
        return HostUnlockOffer.make(host: host, status: session.hostStatus, hasPassword: hasSavedPassword,
                             hasAccountName: hasSavedAccountName, isTyping: screenSharingTyping == .typing || confirmationTask != nil)
    }

    func refreshSavedSignIn() {
        guard !isWindowSession else { return }
        let device = savedDevice
        hasSavedPassword = DeviceSecrets.hasPassword(for: device)
        hasSavedAccountName = !host.isWindows && DeviceSecrets.hasUsername(for: device)
    }

    /// Approvals cannot follow focus across a reconnect, a host edit or a dismissed dialog.
    private var passwordTarget: PasswordTarget? {
        guard !isWindowSession, phase == .running, isConnected, !session.isHeldInBackground, !isSelectingText,
              !AutoUnlock.isAppLocked(), session.goingAway == nil else { return nil }
        #if os(macOS)
        guard !isViewOnly else { return nil }
        #endif
        let focus = PasswordFocus(session.hostStatus, host: host)
        let saved = savedDevice
        guard focus != .blocked, saved.host == device.host, saved.port == device.port,
              saved.hostPublicKey == nil || saved.hostPublicKey == session.hostPublicKey else { return nil }
        return PasswordTarget(revision: session.inputTargetRevision,
                              promptTargetRevision: session.promptTargetRevision,
                              host: saved.host,
                              port: saved.port, hostKey: saved.hostPublicKey, focus: focus,
                              promptID: promptLoupe.activePrompt?.id)
    }

    private func handlePromptTargetChange() {
        let latest = passwordTarget
        if let active = activeTarget, latest != active {
            cancelPasswordEntry()
        }
        if let sheet = sheetTarget, latest != sheet {
            passwordPrompt = nil
            pendingPressReturnOverride = nil
            pendingFromLoupe = false
        }
    }

    private func cancelPasswordEntry() {
        activeTarget = nil
        pendingPressReturnOverride = nil
        pendingFromLoupe = false
        screenSharingTask?.cancel()
        screenSharingTask = nil
        screenSharingTyping = nil
        confirmationTask?.cancel()
        confirmationTask = nil
        autoUnlock.ended()
    }

    private var canFillPasswordFromLoupe: Bool {
        session.hostStatus?.isSecureInputActive == true
            && session.hostStatus?.isScreenLocked != true
    }

    /// Look up presence while deciding which button or sheet to show. Only fetch the
    /// actual password for the approved action, and never reroute it after a prompt.
    func typePassword(pressReturnOverride: Bool? = nil, fromLoupe: Bool = false) {
        if fromLoupe, !canFillPasswordFromLoupe {
            cancelPasswordEntry()
            return
        }
        guard let target = passwordTarget else { return }
        requestPassword(at: target, justEntered: false, pressReturnOverride: pressReturnOverride, fromLoupe: fromLoupe)
    }

    private func requestPassword(at target: PasswordTarget, justEntered: Bool,
                                 pressReturnOverride: Bool? = nil, fromLoupe: Bool = false) {
        if fromLoupe, !canFillPasswordFromLoupe {
            cancelPasswordEntry()
            return
        }
        guard target == passwordTarget, confirmationTask == nil, screenSharingTyping != .typing else { return }
        refreshSavedSignIn()
        let decision = TypePasswordDecision.decide(host: host, hasPassword: hasSavedPassword,
                                                   hasAccountName: hasSavedAccountName, status: session.hostStatus)
        if fromLoupe {
            switch decision {
            case .ask, .screenSharing:
                break
            case .nothing, .type, .lockScreen:
                // Never let Prompt Loupe fall through to ordinary `.type` or lock-screen entry.
                cancelPasswordEntry()
                return
            }
        }
        switch decision {
        case .nothing: return
        case .ask(let prompt):
            sheetTarget = target
            pendingPressReturnOverride = pressReturnOverride
            pendingFromLoupe = fromLoupe
            passwordPrompt = prompt
        case .type, .screenSharing, .lockScreen:
            cancelPasswordEntry()
            activeTarget = target
            pendingPressReturnOverride = pressReturnOverride
            pendingFromLoupe = fromLoupe
            if justEntered {
                enterPassword(decision, at: target, pressReturnOverride: pressReturnOverride, fromLoupe: fromLoupe)
            } else {
                confirmThenType(decision, at: target, pressReturnOverride: pressReturnOverride, fromLoupe: fromLoupe)
            }
        }
    }

    private func enterPassword(_ decision: TypePasswordDecision, at target: PasswordTarget,
                               pressReturnOverride: Bool? = nil, fromLoupe: Bool = false) {
        let enforcedLoupe = fromLoupe || pendingFromLoupe
        if enforcedLoupe, (!canFillPasswordFromLoupe || decision != .screenSharing) {
            cancelPasswordEntry()
            return
        }
        guard target == passwordTarget, activeTarget == target else { cancelPasswordEntry(); return }
        let pressReturn = pressReturnOverride ?? pendingPressReturnOverride
        if decision == .screenSharing {
            typeThroughScreenSharing(at: target, pressReturnOverride: pressReturn)
            return
        }
        guard let password = DeviceSecrets.password(for: savedDevice) else {
            cancelPasswordEntry()
            screenSharingError = "Couldn't read the saved password. Check it in Edit Computer."
            return
        }
        stickyModifiers = []
        switch decision {
        case .type:
            activeTarget = nil
            pendingPressReturnOverride = nil
            pendingFromLoupe = false
            input.typeCharacters(password)
            if pressReturn ?? TypePasswordSettings.pressesReturn {
                input.tapChord(keyCode: 0x24, modifiers: [])
            }
        case .lockScreen: typeAtLockScreen(password, target: target)
        default: cancelPasswordEntry()
        }
    }

    private var confirmationReason: String {
        session.hostStatus?.isScreenLocked == true ? "Unlock \(device.name)" : "Type your password on \(device.name)"
    }

    private func confirmThenType(_ decision: TypePasswordDecision, at target: PasswordTarget,
                                 pressReturnOverride: Bool? = nil, fromLoupe: Bool = false) {
        confirmationTask = Task { [weak self, reason = confirmationReason] in
            let outcome = await PasswordConfirmation.confirm(reason)
            guard let self, !Task.isCancelled else { return }
            confirmationTask = nil
            guard outcome == .confirmed, passwordTarget == target, activeTarget == target else {
                if case .failed(let message) = outcome { screenSharingError = message }
                cancelPasswordEntry()
                return
            }
            enterPassword(decision, at: target, pressReturnOverride: pressReturnOverride, fromLoupe: fromLoupe)
        }
    }

    // MARK: Unlocking automatically

    /// Show the same connecting card through an automatic sign-in, including Face ID.
    /// A cancelled or unsuccessful attempt gives the lock screen back immediately.
    var isUnlockingAutomatically: Bool { autoUnlock.phase == .trying || isAutoUnlockReady }
    private var coversAutomaticUnlock: Bool {
        !isInputOnly && isUnlockingAutomatically && isConnected && screenNote == nil
            && !session.isHeldInBackground && session.hostStatus?.isScreenLocked == true
    }

    private func unlockCoverChanged(_ covered: Bool) {
        if !covered, isConnected, session.hostStatus?.isScreenLocked == false,
           !session.isAwaitingFittedStream, framedEpoch == pictureEpoch {
            // The renderer may still be holding a lock-screen frame when the unlock status
            // arrives. Reveal the next picture, asking for one even on an idle desktop.
            expectFirstFrame(requiringNewConfig: false, reason: session.hasConnected ? "reconnect" : "connect")
            session.send(.requestKeyframe)
        } else {
            updatePicture()
        }
    }

    /// A lock is due its try and nothing is in the way: the display is awake (connecting wakes
    /// it), the session is in front, and App Lock has cleared.
    private var isAutoUnlockReady: Bool {
        autoUnlock.phase == .due && passwordTarget?.focus == .lockScreen && passwordPrompt == nil
            && canUnlockAutomatically
    }

    /// The computer's lock as `AutoUnlock` reads it: a PC's counts once Casement Host reaches its
    /// lock screen.
    private var lockForAutoUnlock: AutoUnlock.Lock {
        guard let status = session.hostStatus else { return .none }
        guard status.isScreenLocked else { return .unlocked }
        return host.isWindows && status.controlsSecureDesktop != true ? .unreachable : .locked
    }

    /// The setting is on and what this computer's lock screen needs is saved.
    private var canUnlockAutomatically: Bool {
        !isWindowSession && AutoUnlock.isOn && hasSavedPassword && (host.isWindows || hasSavedAccountName)
    }

    private func autoUnlockReadinessChanged(_ target: PasswordTarget?) {
        autoUnlockTask?.cancel()
        autoUnlockTask = nil
        guard let target else { return }
        let delay = host.isWindows ? AutoUnlock.windowsSettle : AutoUnlock.settle
        autoUnlockTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            autoUnlockTask = nil
            guard isAutoUnlockReady, target == passwordTarget, confirmationTask == nil,
                  screenSharingTyping == nil, autoUnlock.begin() else { return }
            Self.log.info("unlocking by itself: the session found the computer locked")
            activeTarget = target
            confirmThenType(host.isWindows ? .lockScreen : .screenSharing, at: target)
        }
    }

    /// The password sheet was saved: keeps what it gave (a password, an account name, or both)
    /// and types, without asking for Face ID about a password just typed. Returns why the
    /// Keychain didn't take it, and then the sheet stays.
    func savePasswordAndType(password: String?, accountName: String?) -> String? {
        let device = savedDevice
        guard let target = sheetTarget, target.host == device.host, target.port == device.port,
              target.hostKey == device.hostPublicKey else {
            return "The computer changed. Close this sheet and try again."
        }
        do {
            if let password, !password.isEmpty { try DeviceSecrets.setPassword(password, for: device) }
            if let accountName, !accountName.isEmpty { try DeviceSecrets.setUsername(accountName, for: device) }
        } catch {
            return error.localizedDescription
        }
        let savedOverride = pendingPressReturnOverride
        let savedFromLoupe = pendingFromLoupe
        pendingPressReturnOverride = nil
        pendingFromLoupe = false
        passwordPrompt = nil
        refreshSavedSignIn()
        if target == passwordTarget {
            requestPassword(at: target, justEntered: password?.isEmpty == false,
                            pressReturnOverride: savedOverride, fromLoupe: savedFromLoupe)
        } else {
            screenSharingError = "The input field changed. Select it again to type the password."
        }
        return nil
    }

    // MARK: Log In

    /// The connecting screen's Log In: types the saved password at the Mac's login window through
    /// Screen Sharing after Face ID, then the session connects once Casement Host answers.
    func logInFromConnectingScreen() {
        ScreenSharingLogIn.shared.start(savedDevice, fromSession: true)
    }

    /// The connecting screen's Save Password…: the sheet asks for both, then logs in.
    func savePasswordForLogIn() { passwordPrompt = .logIn }

    /// The sheet's Save & Log In: keeps both, then logs in without asking for Face ID about a
    /// password just typed. Returns why the Keychain didn't take them, and then the sheet stays.
    func savePasswordAndLogIn(password: String?, accountName: String?) -> String? {
        let device = savedDevice
        do {
            if let password, !password.isEmpty { try DeviceSecrets.setPassword(password, for: device) }
            if let accountName, !accountName.isEmpty { try DeviceSecrets.setUsername(accountName, for: device) }
        } catch {
            return error.localizedDescription
        }
        passwordPrompt = nil
        refreshSavedSignIn()
        logInOffer.refresh(savedDevice)
        if !isConnected {
            ScreenSharingLogIn.shared.start(savedDevice, fromSession: true, confirmed: password?.isEmpty == false)
        }
        return nil
    }

    // Unlock changes the input target. It must still cancel typing, but closing Screen Sharing
    // with it can make macOS restore the lock. Bind the idle socket to the session instead.
    private nonisolated struct UnlockScope: Sendable, Equatable {
        let revision: UInt64
        let foreground: UInt64
        let key: Data?
    }

    @ObservationIgnored private var foregroundRevision: UInt64 = 0

    private var unlockScope: UnlockScope? {
        guard phase == .running, isConnected, !isInBackground, !session.isHeldInBackground,
              !isAppLockedProvider(), session.goingAway == nil, !host.isWindows,
              let saved = store.savedDevice(device.id), saved.host == device.host, saved.port == device.port,
              saved.hostPublicKey == nil || saved.hostPublicKey == session.hostPublicKey else { return nil }
        return UnlockScope(revision: session.unlockRevision, foreground: foregroundRevision, key: saved.hostPublicKey)
    }

    private func holdUnlock(_ connection: ScreenSharingTyper.IdleConnection, in scope: UnlockScope) {
        guard scope == unlockScope else { return }
        releaseUnlock()
        idleUnlock = connection
        // Independent of the typing task and its cancellation on focus changes.
        unlockDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3.5)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            if session.hostStatus?.isScreenLocked != false { releaseUnlock() }
        }
    }

    private func releaseUnlock() {
        unlockDeadline?.cancel()
        unlockDeadline = nil
        idleUnlock = nil
    }

    /// Keep the same secure prompt selected from approval through the last keystroke.
    private func typeThroughScreenSharing(at target: PasswordTarget, pressReturnOverride: Bool? = nil) {
        stickyModifiers = []
        screenSharingTyping = .typing
        let atLockScreen = target.focus == .lockScreen
        let pressReturn = pressReturnOverride ?? (atLockScreen || TypePasswordSettings.pressesReturn)
        let onReturn: (@Sendable (ScreenSharingTyper.IdleConnection) async -> Void)?
        if atLockScreen, pressReturn, let scope = unlockScope {
            releaseUnlock()
            onReturn = { [weak self] connection in await self?.holdUnlock(connection, in: scope) }
        } else {
            onReturn = nil
        }
        screenSharingTask = Task { [weak self, device = savedDevice] in
            do {
                try await ScreenSharingPassword.type(for: device, atLockScreen: atLockScreen, pressReturn: pressReturn,
                                                     onLockScreenReturn: onReturn) { [weak self] in
                    await self?.canContinueTyping(at: target) == true
                }
                guard let self, !Task.isCancelled else { return }
                await showPasswordSent()
            } catch {
                guard let self, !Task.isCancelled else { return }
                cancelPasswordEntry()
                if !(error is CancellationError) { screenSharingError = ScreenSharingPassword.message(for: error) }
            }
        }
    }

    private func canContinueTyping(at target: PasswordTarget) -> Bool {
        !Task.isCancelled && activeTarget == target && passwordTarget == target
    }

    private func showPasswordSent() async {
        screenSharingTyping = .sent
        let sentTime: Duration = session.hostStatus?.isScreenLocked == true ? .seconds(3.5) : .seconds(1.6)
        do { try await Task.sleep(for: sentTime) } catch { return }
        guard !Task.isCancelled else { return }
        screenSharingTyping = nil
        activeTarget = nil
        autoUnlock.ended()
    }

    /// A PC's PIN or password at its lock screen, as keys through Casement Host
    /// (`LockScreenTyping`): the field woken and cleared, one character at a time, and Return only
    /// while the PC still says locked. It stops the moment the PC unlocks or the connection goes,
    /// so nothing meant for the lock screen reaches the desktop. The banner shows it as it shows
    /// Screen Sharing's typing.
    private func typeAtLockScreen(_ secret: String, target: PasswordTarget) {
        screenSharingTyping = .typing
        screenSharingTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            @MainActor func send(_ stroke: () -> Void) -> Bool {
                guard canContinueTyping(at: target), target.focus == .lockScreen else { return false }
                sendingPasswordStroke = true
                defer { sendingPasswordStroke = false }
                stroke()
                return true
            }
            defer {
                if !Task.isCancelled, activeTarget == target { cancelPasswordEntry() }
            }
            guard send({ input.tapChord(keyCode: LockScreenTyping.wakeKey, modifiers: []) }) else { return }
            try? await Task.sleep(for: LockScreenTyping.wake)
            guard send({
                input.tapChord(keyCode: 0x00, modifiers: .control)
                input.tapChord(keyCode: 0x33, modifiers: [])
            }) else { return }
            try? await Task.sleep(for: LockScreenTyping.afterClearing)
            for character in secret {
                guard send({ input.typeCharacters(String(character)) }) else { return }
                try? await Task.sleep(for: LockScreenTyping.betweenKeys)
            }
            // A numeric PIN may have submitted itself. Only send Return at the same lock.
            try? await Task.sleep(for: LockScreenTyping.waitBeforeReturn(for: secret))
            guard send({ input.tapChord(keyCode: 0x24, modifiers: []) }) else { return }
            await showPasswordSent()
        }
    }

    // MARK: Files

    /// The computer takes files (the file channel comes up on demand).
    var canSendFiles: Bool { isConnected && !isChoosingWindow && session.hostOffersFiles }

    var sendFileAction: SendFileAction {
        SendFileAction(
            unavailableReason: isConnected && !session.hostOffersFiles
                ? "\(device.name)'s Casement Host can't receive files. Update Casement Host on \(host.the)." : nil,
            controller: session.files,
            onSend: { [weak self] in self?.isPickingFiles = true },
            onSendPhotos: { [weak self] in self?.isPickingPhotos = true },
            onShowTransfers: { [weak self] in self?.isShowingTransfers = true })
    }

    /// Shows "Received …" for a few seconds (long enough to reach its buttons with VoiceOver)
    /// and says it aloud, since the notice appears without focus moving to it. A run of several
    /// files is announced once, by the capsule, when it ends.
    private func showReceived(_ transfer: FileTransferController.Transfer) {
        receivedNotice.show(transfer, for: .seconds(usesVoiceOver ? 15 : 6))
        if session.files.summary.count <= 1 {
            AccessibilityNotification.Announcement("Received \(transfer.name) from \(device.name)").post()
        }
    }

    // MARK: Sound and Curtain

    /// This computer's saved choice (from the store, so it follows edits and iCloud), unless a
    /// debug launch flag says otherwise.
    var wantsMacAudio: Bool { macAudioOverride ?? (isWindowSession ? false : savedDevice.playsAudio) }

    var macAudioFailed: Bool {
        if case .unavailable = macAudio.status { return true }
        return false
    }

    var isMacAudioOn: Bool { wantsMacAudio && !macAudioFailed }
    var isMacAudioAvailable: Bool { isConnected && !isChoosingWindow && session.hostOffersAudio }

    var macAudioToggle: MacAudioToggle {
        MacAudioToggle(
            isOn: isMacAudioOn,
            unavailableReason: isConnected && !session.hostOffersAudio
                ? "\(device.name)'s Casement Host can't send sound. Update Casement Host on \(host.the)." : nil,
            onToggle: { [weak self] in self?.toggleMacAudio() })
    }

    /// Off → on, on → off, and a failed stream → try again (the choice itself stays on).
    func toggleMacAudio() {
        let on = macAudioFailed ? true : !wantsMacAudio
        macAudioOverride = isWindowSession ? on : nil
        if !isWindowSession { store.setPlayMacAudio(on, for: device.id) }
        macAudioNotice.clear()
        if on, macAudioFailed { macAudio.setWanted(false) } // start over
        applyAudioChoice(on)
    }

    /// Keep the user's choice, but stop both the player and the host stream behind App Lock.
    private func applyAudioChoice(_ choice: Bool? = nil) {
        let play = (choice ?? wantsMacAudio) && (!isWindowSession || !AutoUnlock.isAppLocked())
        macAudio.setWanted(play)
        session.setMacAudio(play)
    }

    var wantsCurtain: Bool { !isWindowSession && savedDevice.curtain == true }
    /// Once the host has answered, it says; a local lock at the computer lowers it.
    var isCurtainOn: Bool { session.curtainStatus?.isUp ?? wantsCurtain }
    var isCurtainAvailable: Bool { isConnected && session.hostOffersCurtain }

    var curtainToggle: CurtainToggle {
        CurtainToggle(
            isOn: isCurtainOn,
            unavailableReason: isConnected && !session.hostOffersCurtain
                ? "\(device.name)'s Casement Host can't do this. Update Casement Host on \(host.the)." : nil,
            onToggle: { [weak self] in self?.toggleCurtain() })
    }

    func toggleCurtain() {
        let on = !isCurtainOn
        store.setCurtain(on, for: device.id)
        session.setCurtain(on)
    }

    /// The person's choice, or on until they make one (`SavedDevice.fitsDisplay`).
    var wantsFitDisplay: Bool { !isWindowSession && savedDevice.fitsDisplay(on: hostPlatform) }
    var isFitDisplayAvailable: Bool { isConnected && session.hostOffersDisplayFitting }
    /// The host is fitting its display to this window, so the window shouldn't lock itself to the
    /// host's aspect ratio.
    var isFittingDisplay: Bool { wantsFitDisplay && session.hostOffersDisplayFitting }
    var fitDisplayLabel: String { host.isWindows ? "Fit Display" : "Virtual Display" }

    var fitDisplayToggle: FitDisplayToggle {
        FitDisplayToggle(
            isOn: wantsFitDisplay,
            isAvailable: isFitDisplayAvailable,
            unavailableReason: isConnected && !session.hostOffersDisplayFitting
                ? (host.isWindows
                    ? "Turn on \"Let devices change this PC's display mode\" in Casement Host on \(device.name)."
                    : "Update Casement Host on \(device.name) to use a virtual display.")
                : nil,
            onToggle: { [weak self] in self?.toggleFitDisplay() })
    }

    func toggleFitDisplay() {
        let on = !wantsFitDisplay
        store.setUseVirtualDisplay(on, for: device.id)
        session.setFitDisplay(on)
    }

    /// Fluid, Balanced (the default) or Sharp Text, saved for this computer.
    var quality: QualityPreset { savedDevice.quality ?? .auto }

    var qualityChoice: QualityChoice {
        QualityChoice(selection: quality, isAvailable: !isInputOnly, onSelect: { [weak self] in self?.setQuality($0) })
    }

    func setQuality(_ preset: QualityPreset) {
        store.setQuality(preset, for: device.id)
        session.setQuality(preset)
    }

    // MARK: Select Text

    /// Select Text (iPhone, iPad, Vision Pro): the picture frozen as it was, with Live Text over it,
    /// so text the computer won't let you select (a serial number in About This Mac, a label, a
    /// dialog, a video) can be selected and copied on this device. VisionKit reads it here; nothing
    /// is stored or sent, and nothing reaches the computer while it's open: input is held back
    /// (`wire`), the strip gives way to Done, and the computer's viewport waits until it closes.
    private(set) var isSelectingText = false
    /// The frozen picture, at most `selectTextLongSide` pixels on its longer side; nil while it's
    /// being taken. Kept only while Select Text is open.
    private(set) var selectTextImage: CGImage?
    /// The display the picture was frozen from: a switch to another one leaves.
    @ObservationIgnored private var selectTextDisplay: UInt32?
    /// A rotation or resize while frozen: the computer is asked to refit once it closes, so the
    /// picture being read doesn't change under it.
    @ObservationIgnored private var viewportHeldForSelectText = false
    @ObservationIgnored private var keyboardUpBeforeSelectText = false
    #if os(iOS)
    /// The pasteboard as Select Text opened, so a Copy inside it can be offered to the computer.
    @ObservationIgnored private var pasteboardBeforeSelectText: Int?
    #endif
    /// Big enough to read small text on a 4K screen; a 6K picture with its UIKit backing was
    /// about 160 MB.
    static let selectTextLongSide: CGFloat = 3840

    /// The picture is on a connected display (`SessionOnExternalDisplay`): this device is the
    /// deck, with no picture of its own to freeze.
    var isPictureOnExternalDisplay = false {
        didSet {
            guard isPictureOnExternalDisplay != oldValue else { return }
            if isPictureOnExternalDisplay {
                promptLoupe.reset()
                input.pictureFocusRect = nil
            }
        }
    }

    /// Whether manual Zoom to Area is offered right now.
    var offersZoomToArea: Bool { !isInputOnly && !isWindowSession && !isPictureOnExternalDisplay }

    /// Whether Prompt Loupe should hold off auto-zooming (active gesture, sheet, panel, etc.).
    var isLoupeBusy: Bool {
        isGestureActive || isShowingSessionPanel || isShowingConnection || isEditingControls
            || isSelectingText || isShowingTransfers || isShowingDictationHistory
            || isPickingFiles || isPickingPhotos || passwordPrompt != nil
            || shortcutEditor != nil || dictation.isActive || apps.isRailOpen
            || isShowingAppKeys || isPictureOnExternalDisplay
    }

    func setGestureActive(_ active: Bool) {
        if isGestureActive != active { isGestureActive = active }
    }

    // MARK: Picture in Picture

    /// Current PiP eligibility snapshot from live session, display, and App Lock state.
    var pictureInPictureEligibility: PictureInPictureController.Eligibility {
        PictureInPictureController.Eligibility(
            isEnabled: autoPiPEnabled,
            isConnected: isConnected,
            isInputOnly: isInputOnly,
            isWindowSession: isWindowSession,
            isUsingExternalDisplay: isPictureOnExternalDisplay,
            hasPicture: hasPicture,
            isAppLocked: isAppLockedProvider()
        )
    }

    /// True when the Session Panel should offer the manual Picture in Picture button.
    var canOfferPictureInPicture: Bool {
        pictureInPicture.isSupported && pictureInPictureEligibility.isEligibleForSession
    }

    /// Updates `pictureInPicture` with the latest eligibility snapshot.
    func updatePictureInPictureEligibility() {
        pictureInPicture.updateEligibility(pictureInPictureEligibility)
    }

    /// Starts Picture in Picture manually from the Session Panel.
    func startPictureInPicture() {
        updatePictureInPictureEligibility()
        pictureInPicture.start()
    }

    private func pictureInPictureWillStart() {
        liveMic.stopForBackgroundOrLock()
        pipStartGraceTask?.cancel()
        pipStartGraceTask = nil
        if isInBackground, isAppLockedProvider() {
            didEnterBackgroundFallback = true
            pictureInPicture.stop(reason: "app locked")
            suspend()
            return
        }
        if isInBackground, isAppLockEnabledProvider() {
            let configuredDelay = appLockDelayProvider()
            let elapsed = backgroundedAt.map { ContinuousClock.now - $0 } ?? .zero
            if configuredDelay - elapsed <= .zero {
                didEnterBackgroundFallback = false
                appLockTimeoutFired()
                return
            }
        }
        if isInBackground, didEnterBackgroundFallback {
            guard phase == .running, session.state == .connected else {
                pictureInPicture.stop(reason: "session unavailable after background fallback")
                return
            }
            didEnterBackgroundFallback = false
        }
        if let end = endBackgroundTime {
            endBackgroundTime = nil
            activeBackgroundTimeRemaining = nil
            end()
        }
        if session.isHeldInBackground {
            holdLimit?.cancel()
            holdLimit = nil
            _ = session.resumeFromHold()
        }
        if isInBackground {
            scheduleAppLockTimeoutIfNeeded()
        }
    }

    private func pictureInPictureDidFailOrStop() {
        appLockTimeoutTask?.cancel()
        appLockTimeoutTask = nil
        pipStartGraceTask?.cancel()
        pipStartGraceTask = nil
        macAudio.setPlaybackPaused(false)
        let wasPaused = isPiPStreamPaused
        isPiPStreamPaused = false
        if !isInBackground, session.state == .connected, !session.isHeldInBackground {
            if wasPaused { session.send(.streamPause(StreamPause(paused: false))) }
            // The layer is back in the session: a still screen sends nothing by itself to fill it.
            session.send(.requestKeyframe)
        }
        if isInBackground, !didEnterBackgroundFallback {
            enterBackgroundFallback(systemExpired: false)
        }
    }

    private func pictureInPicturePlaybackPausedChanged(_ paused: Bool) {
        isPiPStreamPaused = paused
        macAudio.setPlaybackPaused(paused)
        guard session.state == .connected, !session.isHeldInBackground else { return }
        session.send(.streamPause(StreamPause(paused: paused)))
        if !paused {
            session.send(.requestKeyframe)
        }
    }

    /// This device runs Live Text (`ImageAnalyzer.isSupported`); never the native Mac app.
    static let supportsSelectText: Bool = {
        #if os(iOS) || os(visionOS)
        ImageAnalyzer.isSupported
        #else
        false
        #endif
    }()

    /// Select Text belongs in this session's strip, panel and menu: a picture of its own here.
    var offersSelectText: Bool { Self.supportsSelectText && !isInputOnly && !isPictureOnExternalDisplay }

    /// There's a live picture to freeze now.
    var canSelectText: Bool { offersSelectText && isLive && screenNote == nil }

    /// The strip's item, the panel's row, the visionOS menu and ⌃⌥⌘S: in, or back out.
    func toggleSelectText() {
        if isSelectingText { endSelectText() } else { beginSelectText() }
    }

    /// Freezes the picture as it is now. Everything held on the computer is let go first, while
    /// input still reaches it (keys, buttons, the Pencil; the host lifts Mac Touchscreen fingers
    /// too), and whatever sat over the picture (the panel, App Keys, the Apps rail, the keyboard,
    /// dictation) steps aside.
    func beginSelectText() {
        guard !isSelectingText, canSelectText else { return }
        sendHostCommand(.releaseAllInput)
        stickyModifiers = []
        dictationReturnTask?.cancel()
        dictationReturnTask = nil
        if dictation.isListening { dictation.stop(then: .review) }
        isShowingSessionPanel = false
        isShowingAppKeys = false
        apps.isRailOpen = false
        textFocusKeyboard.clearPress()
        clipboardOffer.clear()
        keyboardUpBeforeSelectText = isKeyboardUp
        if isKeyboardUp { keyboardRequest = KeyboardRequest(show: false, serial: (keyboardRequest?.serial ?? 0) &+ 1) }
        #if os(iOS)
        pasteboardBeforeSelectText = ClipboardOffer.changeCount
        #endif
        selectTextDisplay = session.activeConfig?.display.id
        selectTextImage = nil
        isSelectingText = true
        let started = ContinuousClock.now
        video.captureDisplayedImage(longSide: Self.selectTextLongSide) { [weak self] image in
            Task { @MainActor in self?.selectTextPictureTaken(image, after: ContinuousClock.now - started) }
        }
    }

    private func selectTextPictureTaken(_ image: CGImage?, after elapsed: Duration) {
        guard isSelectingText, selectTextImage == nil else { return }
        guard let image else {
            Self.log.notice("select text: no picture on screen to freeze")
            endSelectText(returningToSession: true)
            return
        }
        Self.log.info("select text: froze \(image.width, privacy: .public)×\(image.height, privacy: .public) in \(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000, privacy: .public) ms")
        selectTextImage = image
    }

    /// Done, Escape, ⌃⌥⌘S, or the strip's item: back to the live picture. A Copy made meanwhile
    /// is offered to the computer as a copy made in another app is (`ClipboardOffer`).
    func endSelectText() {
        endSelectText(returningToSession: true)
    }

    /// `returningToSession` is false when the session itself is going (disconnect, the display
    /// asleep, the app leaving): nothing comes back up then.
    private func endSelectText(returningToSession: Bool) {
        guard isSelectingText else { return }
        isSelectingText = false
        selectTextImage = nil
        selectTextDisplay = nil
        Self.log.info("select text: closed\(returningToSession ? "" : " with the session", privacy: .public)")
        if viewportHeldForSelectText {
            viewportHeldForSelectText = false
            session.updateViewport(requestedViewport)
        }
        let keyboardWasUp = keyboardUpBeforeSelectText
        keyboardUpBeforeSelectText = false
        #if os(iOS)
        let pasteboardBefore = pasteboardBeforeSelectText
        pasteboardBeforeSelectText = nil
        #endif
        guard returningToSession else { return }
        if keyboardWasUp { keyboardRequest = KeyboardRequest(show: true, serial: (keyboardRequest?.serial ?? 0) &+ 1) }
        #if os(iOS)
        if Self.offersClipboard, let pasteboardBefore, let kind = clipboardWatch.takeCopyMadeHere(since: pasteboardBefore) {
            Self.clipboardLog.info("offer: \(String(describing: kind), privacy: .public) copied in Select Text")
            clipboardOffer.show(kind, for: .seconds(usesVoiceOver ? 15 : 6))
        }
        #endif
    }

    // MARK: Siri

    /// The computer starts Siri when asked (`HostCapabilities.siri`; a Mac with a current Casement Host).
    var isSiriAvailable: Bool { isConnected && session.capabilities?.siri == true }

    func openSiri() {
        guard isSiriAvailable else { return }
        sendHostCommand(.openSiri)
    }

    // MARK: Apps, windows and text fields

    /// Something on screen shows the computer's apps: the strip's Apps or App Keys item, the open
    /// rail, App Mode (so the switcher knows running apps and icons), or the app keys (by the strip,
    /// or above the keyboard), which follow the front app.
    var showsAppsList: Bool {
        isAppMode || apps.isRailOpen || isShowingAppKeys || isKeyboardUp
            || ((stripItems.contains(.apps) || stripItems.contains(.appKeys)) && !areControlsHidden)
    }

    // MARK: App keys and your own shortcuts

    /// The app in front on the computer, where the host lists its apps (a Mac).
    var frontApp: RunningApp? {
        guard isAppsAvailable else { return nil }
        return apps.apps.first { $0.isFront }
    }

    /// The keys for the front app: its built-in set, then your shortcuts for it, then yours for
    /// every app (`AppKeys`).
    var appKeys: [AppKey] {
        AppKeys.keys(frontBundleID: frontApp?.bundleID, platform: hostPlatform, shortcuts: shortcutLibrary.shortcuts)
    }

    /// Sends an app key or one of your shortcuts as written: held strip modifiers don't add to it,
    /// and they clear, the same as the strip's own shortcuts.
    func send(_ key: AppKey) {
        input.tapChord(keyCode: key.keyCode, modifiers: key.modifiers)
        stickyModifiers = []
    }

    func send(_ shortcut: CustomShortcut) {
        send(AppKey(shortcut, platform: hostPlatform))
    }

    /// The strip's App Keys item and your shortcuts on the strip.
    var appKeysAction: AppKeysAction {
        AppKeysAction(apps: isAppsAvailable ? apps : nil, frontApp: frontApp, isOpen: isShowingAppKeys,
                      onToggle: { [weak self] in self?.toggleAppKeys() },
                      onSend: { [weak self] in self?.send($0) })
    }

    /// Opens or closes the row by the strip; it shares that place with the Apps rail and the
    /// session panel, so opening it closes them.
    func toggleAppKeys() {
        textFocusKeyboard.clearPress()
        isShowingAppKeys.toggle()
        if isShowingAppKeys {
            apps.isRailOpen = false
            isShowingSessionPanel = false
        }
    }

    /// Touch and hold on an app key: change it (one of yours), or make one for the app in front.
    func editShortcut(_ id: UUID) {
        guard shortcutLibrary.shortcut(id) != nil else { return }
        shortcutEditor = ShortcutEditorRequest(kind: .edit(id), platform: hostPlatform)
    }

    /// A new shortcut for the app in front: a copy of `key`, or empty until a key is chosen. A PC
    /// lists no apps, so one made there is for every app.
    func addShortcutForFrontApp(startingFrom key: AppKey? = nil) {
        let scope: ShortcutScope = hostPlatform == .windows ? .everyApp
            : frontApp.flatMap { app in app.bundleID.map { .app(bundleID: $0, name: app.name) } } ?? .everyApp
        var draft = CustomShortcut.blank(scope: scope, for: hostPlatform)
        if let key {
            draft.name = key.name
            draft.symbol = key.symbol
            draft.keyCode = key.keyCode
            draft.modifiers = key.modifiers
        }
        shortcutEditor = ShortcutEditorRequest(kind: .new(draft), platform: hostPlatform)
    }

    /// The Apps rail's way in from the session menu (for people who took Apps off the strip).
    /// Never for a PC: the Apps rail and app keys are Mac ideas (the Windows host lists no apps; a
    /// pretend PC that did put Safari's keys and "For: Safari" in a PC's App Keys).
    var isAppsAvailable: Bool { isConnected && session.hostOffersApps && !isInputOnly && hostPlatform != .windows }

    /// Opens or closes the rail.
    func toggleAppsRail() {
        guard isAppsAvailable || apps.isRailOpen else { return }
        textFocusKeyboard.clearPress()
        apps.isRailOpen.toggle()
        if apps.isRailOpen { isShowingAppKeys = false }
    }

    /// An app chosen in the rail comes forward on the computer, and the rail closes: the picture
    /// is what the person wanted to get back to. In App Mode, switching routes through `switchToApp`.
    func bringForward(_ app: RunningApp) {
        textFocusKeyboard.clearPress()
        apps.isRailOpen = false
        if isAppModeActive, let bundleID = app.bundleID, !bundleID.isEmpty {
            switchToApp(bundleID: bundleID, name: app.name)
        } else {
            apps.activate(app)
        }
    }

    /// This computer's Fill Windows choice (iPhone and iPad only: the Mac and Vision Pro have room
    /// for the computer's windows as they are, and don't offer it).
    var wantsFillWindows: Bool {
        #if os(iOS)
        savedDevice.fillWindows ?? false
        #else
        false
        #endif
    }

    var isFillWindowsAvailable: Bool {
        #if os(iOS)
        isConnected && session.capabilities?.windowFill == true && !isInputOnly
        #else
        false
        #endif
    }

    /// The strip's Apps item and the session menu's Apps and Fill Windows rows.
    var appsAction: AppsAction {
        #if os(iOS)
        AppsAction(apps: isAppsAvailable ? apps : nil, isRailOpen: apps.isRailOpen,
                   onToggleRail: { [weak self] in self?.toggleAppsRail() },
                   fillsWindows: wantsFillWindows, isFillAvailable: isFillWindowsAvailable,
                   onToggleFill: { [weak self] in self?.toggleFillWindows() })
        #else
        AppsAction()
        #endif
    }

    func toggleFillWindows() {
        store.setFillWindows(!wantsFillWindows, for: device.id)
    }

    /// Direct Touch on an iPhone or iPad with no mouse or trackpad: the finger is the pointer, so
    /// the computer's pointer stays out of sight. Trackpad mode, a connected mouse or trackpad,
    /// the Mac and Vision Pro always show it.
    var hidesPointer: Bool {
        #if os(iOS)
        touchMode == .direct && !ConnectedInputDevices.shared.hasPointer && !isInputOnly
        #else
        false
        #endif
    }

    /// An Apple Pencil hovering shows the pointer where it will land, even in Direct Touch.
    private(set) var isPencilHovering = false

    var wantsPointerVisible: Bool { !hidesPointer || isPencilHovering }

    /// Latest visible traffic-light button clusters reported by a Mac host in Direct Touch.
    private(set) var windowButtonsSnapshot: WindowButtonsSnapshot?
    /// Active enlarged Liquid Glass traffic-lights bubble in Direct Touch.
    var trafficLightsBubble: TrafficLightsBubbleState?
    /// Whether this session asks the host for visible traffic-light button rects.
    var wantsWindowButtons: Bool {
        #if os(iOS)
        session.capabilities?.windowButtons == true && touchMode == .direct && !isInputOnly && !isWindowSession
            && !promptLoupe.isActive
        #else
        false
        #endif
    }

    /// Whether this session asks the host for permission/password prompt bounding boxes.
    var wantsPromptFocus: Bool {
        #if os(iOS)
        session.capabilities?.promptFocus == true && !isInputOnly && !isWindowSession && !isPictureOnExternalDisplay
        #else
        false
        #endif
    }

    /// Unified normalized `[0, 1] × [0, 1]` focus rect driving `PointerMapping` and `RemoteInteractionView`.
    /// Priority: Prompt Loupe / manual zoom > App Mode (when ready and not peeking menu bar) > full desktop.
    var activePictureFocusRect: CGRect? {
        #if os(iOS)
        guard !isPictureOnExternalDisplay else { return nil }
        let displaySize = session.activeConfig.map { CGSize(width: $0.display.pointWidth, height: $0.display.pointHeight) } ?? input.displayPointSize
        let viewSize = input.viewSize.width > 0 && input.viewSize.height > 0 ? input.viewSize : CGSize(width: viewport.widthPoints, height: viewport.heightPoints)
        if let loupeRect = promptLoupe.focusRect(displaySize: displaySize, viewportSize: viewSize) {
            return loupeRect
        }
        if isAppModeActive, !isPeekingMenuBar, let focus = appFocusSnapshot, focus.state == .ready,
           let x = focus.x, let y = focus.y, let w = focus.width, let h = focus.height {
            return PointerMapping.sanitizedFocusRect(CGRect(x: x, y: y, width: w, height: h))
        }
        return nil
        #else
        return nil
        #endif
    }

    func dismissPromptLoupe() {
        promptLoupe.dismiss()
    }

    func focusActivePrompt() {
        guard !isPictureOnExternalDisplay else { return }
        isShowingSessionPanel = false
        isShowingAppKeys = false
        apps.isRailOpen = false
        promptLoupe.focusNow()
    }

    func beginManualFocus() {
        guard offersZoomToArea else { return }
        isShowingSessionPanel = false
        isShowingAppKeys = false
        apps.isRailOpen = false
        promptLoupe.beginManualFocus()
    }

    func cancelManualFocus() {
        promptLoupe.cancelManualFocus()
    }

    func applyManualFocus(at displayPoint: CGPoint) {
        let displaySize = session.activeConfig.map { CGSize(width: $0.display.pointWidth, height: $0.display.pointHeight) } ?? input.displayPointSize
        let viewSize = input.viewSize.width > 0 && input.viewSize.height > 0 ? input.viewSize : CGSize(width: viewport.widthPoints, height: viewport.heightPoints)
        promptLoupe.applyManualFocus(at: displayPoint, displaySize: displaySize, viewportSize: viewSize)
    }

    // MARK: Native App Mode & Pinned Apps

    /// Display name for the active App Mode target (falls back to running app list or bundle ID).
    var activeAppDisplayName: String? {
        guard let bundleID = requestedAppBundleID, isAppModeActive else { return nil }
        if let name = requestedAppName, !name.isEmpty { return name }
        if let running = apps.apps.first(where: { $0.bundleID == bundleID }) { return running.name }
        if let pin = PinnedAppsStore.shared.pin(deviceID: device.id, bundleID: bundleID) { return pin.appName }
        return bundleID.components(separatedBy: ".").last ?? bundleID
    }

    /// Switches this desktop session into (or to another app in) App Mode without reconnecting.
    /// Keeps the existing fitted display during in-place App Mode <-> Full Desktop switches.
    @discardableResult
    func switchToApp(bundleID: String, name: String?) -> Bool {
        guard !isWindowSession, !isInputOnly else { return false }
        if isConnected && !canOfferAppMode {
            fallbackFromUnsupportedAppMode()
            return false
        }
        let wasAppMode = isAppModeActive
        requestedAppBundleID = bundleID
        requestedAppName = name
        isPeekingMenuBar = false
        appFocusSnapshot = nil
        promptLoupe.dismiss()
        if !wasAppMode {
            didAutoCollapseForAppMode = false
        }
        reconcileConnectionAndAppMode()
        if !wasAppMode, isLive, isAppModeActive {
            didAutoCollapseForAppMode = true
            appModeAutoCollapseRequest &+= 1
        }
        return true
    }

    func reopenActiveApp() {
        guard isAppModeActive, let bundleID = requestedAppBundleID else { return }
        apps.openBundle(bundleID: bundleID)
    }

    func exitAppMode() {
        guard requestedAppBundleID != nil else { return }
        requestedAppBundleID = nil
        requestedAppName = nil
        appFocusSnapshot = nil
        isPeekingMenuBar = false
        openedAppBundleOnConnection = nil
        needsInitialAppModeViewport = false
        pendingInitialMenuBarRefit = false
        didAutoCollapseForAppMode = false
        sendWindowOptions(force: true)
    }

    func togglePeekMenuBar() {
        guard isAppModeActive else { return }
        isPeekingMenuBar.toggle()
    }

    /// Clears a requested App Mode target when the connected host lacks `appMode` (or is a PC),
    /// falls back cleanly to Full Desktop, and shows an actionable notice.
    private func fallbackFromUnsupportedAppMode() {
        guard requestedAppBundleID != nil else { return }
        requestedAppBundleID = nil
        requestedAppName = nil
        openedAppBundleOnConnection = nil
        needsInitialAppModeViewport = false
        pendingInitialMenuBarRefit = false
        appFocusSnapshot = nil
        isPeekingMenuBar = false
        didAutoCollapseForAppMode = false
        let message = hostPlatform == .macOS
            ? "Update Casement Host on \(device.name) to open apps in App Mode."
            : "App Mode is only available on a Mac."
        appModeNotice.show(message, for: .seconds(usesVoiceOver ? 10 : 6))
        AccessibilityNotification.Announcement(message).post()
    }

    /// Single deterministic connection reconciliation path for capabilities, `WindowOptions`,
    /// and App Mode `.open` dispatch. Marks `openedAppBundleOnConnection` only after `openBundle`
    /// confirms dispatch.
    private func reconcileConnectionAndAppMode() {
        apps.setAvailable(isConnected && session.hostOffersApps)
        agents.setAvailable(isConnected && session.hostOffersAgents)
        guard isConnected else { return }
        if requestedAppBundleID != nil && !canOfferAppMode {
            fallbackFromUnsupportedAppMode()
        }
        if isAppModeActive, needsInitialAppModeViewport {
            needsInitialAppModeViewport = false
            pendingInitialMenuBarRefit = (lastMeasuredMenuBarHeight == nil)
            session.updateViewport(requestedViewport)
        } else if !isAppModeActive {
            needsInitialAppModeViewport = false
            pendingInitialMenuBarRefit = false
        }
        sendWindowOptions(force: true)
        if isAppModeActive, session.hostOffersApps, session.hostOffersAppMode,
           let bundleID = requestedAppBundleID, openedAppBundleOnConnection != bundleID {
            if apps.openBundle(bundleID: bundleID) {
                openedAppBundleOnConnection = bundleID
            }
        }
    }

    /// Pins a Mac app to Casement's Home screen, Widgets, Shortcuts, and Quick Actions, and asks
    /// the host for a crisp 512 px icon in the background.
    @discardableResult
    func pinApp(bundleID: String, name: String, iconID: String? = nil) -> PinnedMacApp? {
        guard canPinApps else { return nil }
        var initialPNG: Data?
        if let iconID, let cgImage = RemoteApps.icons.image(for: iconID) {
            initialPNG = Self.pngData(from: cgImage)
        }
        let pin = PinnedAppsStore.shared.pin(deviceID: device.id, deviceName: savedDevice.name,
                                             bundleID: bundleID, appName: name, iconPNG: initialPNG)
        if pin != nil { requestSharpPinIcon(bundleID: bundleID) }
        return pin
    }

    /// Asks the computer for a pinned app's 512 px icon, which replaces the stored one when it
    /// arrives. False when this session can't ask.
    @discardableResult
    func requestSharpPinIcon(bundleID: String) -> Bool {
        guard canPinApps, isConnected else { return false }
        pendingPinIconBundleIDs.insert(bundleID)
        apps.requestHighResIcon(bundleID: bundleID, pixels: 512)
        return true
    }

    func unpinApp(bundleID: String) {
        pendingPinIconBundleIDs.remove(bundleID)
        PinnedAppsStore.shared.unpin(deviceID: device.id, bundleID: bundleID)
    }

    private static func pngData(from image: CGImage) -> Data? {
        #if canImport(UIKit)
        return UIImage(cgImage: image).pngData()
        #elseif canImport(AppKit)
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        #else
        return nil
        #endif
    }

    /// What this session asks of the computer's windows: Fill Windows, focus reports for
    /// the keyboard (iPhone and iPad, where there is a software keyboard to show), whether a
    /// Mac draws its pointer into the picture, traffic-light buttons in Direct Touch, prompt
    /// focus for Prompt Loupe, and App Mode tracking.
    var windowOptions: WindowOptions {
        let showsCursor = session.capabilities?.cursorVisibility == true ? wantsPointerVisible : nil
        let reportButtons = session.capabilities?.windowButtons == true ? wantsWindowButtons : nil
        let reportPrompts = session.capabilities?.promptFocus == true ? wantsPromptFocus : nil
        let supportsAppMode = session.capabilities?.appMode == true && hostPlatform == .macOS
            && session.hostOffersApps
        let focusedBundle: String? = supportsAppMode ? (activeAppModeBundleID ?? "") : nil
        let ignoreStage: Bool? = supportsAppMode ? isAppModeActive : nil
        #if os(iOS)
        let fill = isAppModeActive && supportsAppMode ? true : wantsFillWindows
        return WindowOptions(fillWindows: fill, reportTextFocus: keyboardForTextFields && !isInputOnly,
                             showsCursor: showsCursor, reportWindowButtons: reportButtons,
                             ignoreStageManager: ignoreStage, focusedAppBundleID: focusedBundle,
                             reportPromptFocus: reportPrompts)
        #else
        return WindowOptions(fillWindows: isAppMode && supportsAppMode, reportTextFocus: false, showsCursor: showsCursor,
                             reportWindowButtons: reportButtons, ignoreStageManager: ignoreStage,
                             focusedAppBundleID: focusedBundle, reportPromptFocus: reportPrompts)
        #endif
    }

    /// Tells the computer at each connection and on each change; a host that can't do any of it
    /// never hears it, and a connection that asks for nothing a host doesn't already do sends nothing.
    private func sendWindowOptions(force: Bool = false) {
        guard isConnected, session.hostOffersWindowOptions else { return }
        let options = windowOptions
        guard force || (options != sentWindowOptions && (sentWindowOptions != nil || !Self.asksNothing(options))) else { return }
        sentWindowOptions = options
        session.send(.windowOptions(options))
    }

    /// What every host does before it hears from a device: no Fill Windows, no focus reports,
    /// the pointer in the picture, no traffic-light buttons, no prompt focus, and no App Mode.
    private static func asksNothing(_ options: WindowOptions) -> Bool {
        options.fillWindows != true && options.reportTextFocus != true && options.showsCursor != false
            && options.reportWindowButtons != true && options.reportPromptFocus != true
            && options.ignoreStageManager != true && (options.focusedAppBundleID ?? "").isEmpty
    }

    func dismissTrafficLightsBubble() {
        guard trafficLightsBubble != nil else { return }
        trafficLightsBubble = nil
    }

    func performWindowButtonAction(_ action: WindowButtonAction) {
        dismissTrafficLightsBubble()
        guard isConnected, wantsWindowButtons, !isSelectingText,
              session.capabilities?.windowButtons == true else { return }
        session.send(.windowButtonAction(action))
    }

    func performWindowButtonAction(_ cluster: WindowButtonCluster, button: WindowButtonKind) {
        guard let snapshot = windowButtonsSnapshot else { return }
        performWindowButtonAction(WindowButtonAction(token: cluster.token, revision: snapshot.revision,
                                                     displayID: snapshot.displayID, button: button))
    }

    /// The layout says whether the software keyboard is up.
    func keyboardShownChanged(_ shown: Bool) {
        isKeyboardShown = shown
        if isKeyboardUp != shown { isKeyboardUp = shown }
        if !shown { textFocusKeyboard.keyboardClosed() }
    }

    private func noteShortcutForKeyboard(expectsTextInput: Bool) {
        #if os(iOS)
        // Suppress automatic software keyboard during loupe-assisted password prompt focus
        // (explicit keyboard taps still open the keyboard as usual).
        if expectsTextInput,
           promptLoupe.isActive || (promptLoupe.activePrompt?.acceptsPassword == true && session.hostStatus?.isSecureInputActive == true) {
            Self.log.info("shortcut keyboard suppressed during prompt loupe")
            return
        }
        let hardwareKeyboard = GCKeyboard.coalesced != nil && !ClientOptions.ignoresHardwareKeyboard
        let canType = session.hostStatus?.isScreenLocked != true && session.hostStatus?.isSecureInputActive != true
        let action = textFocusKeyboard.noteShortcut(at: .now, expectsTextInput: expectsTextInput && canType,
                                                    isEnabled: keyboardForTextFields && !isInputOnly,
                                                    hasHardwareKeyboard: hardwareKeyboard,
                                                    isKeyboardShown: isKeyboardShown)
        if let action {
            Self.log.info("shortcut keyboard: \(action == .show ? "show" : "hide", privacy: .public) (expectsTextInput \(expectsTextInput), hardware keyboard \(hardwareKeyboard), shown \(self.isKeyboardShown), setting \(self.keyboardForTextFields))")
            keyboardRequest = KeyboardRequest(show: action == .show, serial: (keyboardRequest?.serial ?? 0) &+ 1)
        }
        #endif
    }

    private func appsMessage(_ message: Message) {
        if case .promptFocus(let snapshot) = message {
            guard wantsPromptFocus, !isAppLockedProvider() else {
                promptLoupe.reset()
                return
            }
            if let activeID = session.activeConfig?.display.id, snapshot.displayID != activeID { return }
            let previousID = promptLoupe.activePrompt?.id
            promptLoupe.setSnapshot(snapshot)
            if let prompt = snapshot.prompts.first, prompt.id != previousID {
                let announcement = prompt.acceptsPassword && session.hostStatus?.isSecureInputActive == true
                    ? "Password prompt detected"
                    : "Permission prompt detected"
                AccessibilityNotification.Announcement(announcement).post()
            }
            return
        }
        if case .appFocus(let snapshot) = message {
            guard isAppModeActive, session.hostOffersApps, session.hostOffersAppMode,
                  snapshot.bundleID == requestedAppBundleID, !isAppLockedProvider() else { return }
            if let activeID = session.activeConfig?.display.id, snapshot.displayID != activeID { return }
            let previousState = appFocusSnapshot?.state
            appFocusSnapshot = snapshot
            if let menuBar = snapshot.menuBarHeight, menuBar > 0, menuBar <= 120 {
                let previous = lastMeasuredMenuBarHeight
                lastMeasuredMenuBarHeight = menuBar
                if pendingInitialMenuBarRefit {
                    pendingInitialMenuBarRefit = false
                    if abs(menuBar - (previous ?? 30)) >= 2 {
                        session.updateViewport(requestedViewport)
                    }
                }
            }
            if previousState != snapshot.state {
                let appName = activeAppDisplayName ?? "App"
                switch snapshot.state {
                case .notInstalled:
                    AccessibilityNotification.Announcement("\(appName) isn’t installed on \(device.name)").post()
                case .noWindow:
                    AccessibilityNotification.Announcement("\(appName) has no open window").post()
                default:
                    break
                }
            }
            return
        }
        if case .windowButtons(let snapshot) = message {
            guard wantsWindowButtons, !isAppLockedProvider() else {
                windowButtonsSnapshot = nil
                trafficLightsBubble = nil
                return
            }
            if let activeID = session.activeConfig?.display.id, snapshot.displayID != activeID { return }
            windowButtonsSnapshot = snapshot
            if let open = trafficLightsBubble {
                if open.displayID != snapshot.displayID {
                    trafficLightsBubble = nil
                } else if let updated = snapshot.windows.first(where: { $0.token == open.cluster.token }) {
                    if !open.isTrackingSlide {
                        trafficLightsBubble?.cluster = updated
                        trafficLightsBubble?.revision = snapshot.revision
                    }
                } else if !open.isTrackingSlide {
                    trafficLightsBubble = nil
                }
            }
            return
        }
        guard case .textFocus(let focus) = message else {
            apps.handle(message)
            return
        }
        #if os(iOS)
        // Suppress automatic software keyboard during loupe-assisted password prompt focus
        // (explicit keyboard taps still open the keyboard as usual).
        if focus.isTextField,
           promptLoupe.isActive || (promptLoupe.activePrompt?.acceptsPassword == true && session.hostStatus?.isSecureInputActive == true) {
            Self.log.info("text focus true suppressed during prompt loupe")
            return
        }
        let hardwareKeyboard = GCKeyboard.coalesced != nil && !ClientOptions.ignoresHardwareKeyboard
        let action = textFocusKeyboard.focusChanged(isTextField: focus.isTextField, at: .now,
                                                    isEnabled: keyboardForTextFields && !isInputOnly,
                                                    hasHardwareKeyboard: hardwareKeyboard,
                                                    isKeyboardShown: isKeyboardShown)
        Self.log.info("text focus \(focus.isTextField): \(action.map { $0 == .show ? "show" : "hide" } ?? "nothing", privacy: .public) (hardware keyboard \(hardwareKeyboard), shown \(self.isKeyboardShown), setting \(self.keyboardForTextFields))")
        if let action {
            keyboardRequest = KeyboardRequest(show: action == .show, serial: (keyboardRequest?.serial ?? 0) &+ 1)
        }
        #endif
    }

    // MARK: Dictation

    /// The computer (MacWhisper, Parakeet) when the host advertised it and Settings allows it;
    /// otherwise this device.
    var dictationRoute: DictationRoute {
        DictationRoute.resolve(preference: dictationEngine, hostEngines: session.dictationEngines,
                               hasOnDeviceParakeet: OnDeviceSpeechEngines.parakeet != nil)
    }

    enum DictationSource: String {
        case toolbar
        case panel
        case shortcut
    }

    func dictationPressed(_ press: DictationPress, source: DictationSource = .toolbar) {
        stickyModifiers = []
        let route = dictationRoute
        let routeKind: String = switch route {
        case .iPad: "local"
        case .onDeviceParakeet: "localParakeet"
        case .mac(let engine): "host:\(engine.rawValue)"
        }
        let gesture: String = switch press {
        case .began: "began"
        case .ended(let held): held ? "hold" : "tap"
        case .toggle: "tap"
        case .cancelled: "cancelled"
        }
        Self.log.info("dictation trigger: source=\(source.rawValue, privacy: .public) gesture=\(gesture, privacy: .public) route=\(routeKind, privacy: .public)")
        switch press {
        case .began: dictation.pressBegan(route: route)
        case .ended(let held): dictation.pressEnded(held: held)
        case .toggle: dictation.toggle(route: route)
        case .cancelled: dictation.pressCancelled()
        }
    }

    /// Recent dictations, to copy or send again. Listening pauses while the list is up.
    func showDictationHistory() {
        dictation.pause()
        isShowingDictationHistory = true
    }

    /// Types a past dictation on the computer again, as it was sent the first time.
    func resendDictation(_ text: String) {
        stickyModifiers = []
        input.typeText(text)
        DictationHistory.shared.add(text, computer: savedDevice.name)
    }

    /// Takes the last dictation back off the computer (`DictationUndo`) and puts it back in the
    /// panel to change and send again.
    func undoDictation() {
        guard let sent = sentDictation, let method = sent.method else { return }
        sentDictation = nil
        stickyModifiers = []
        switch method {
        case .backspaces(let count):
            for _ in 0..<count { input.tapChord(keyCode: 0x33, modifiers: []) }
        case .undoShortcut(let modifiers):
            input.tapChord(keyCode: 0x06, modifiers: modifiers)
        }
        Self.log.info("dictation taken back (\(String(describing: method), privacy: .public))")
        dictation.takeBack(sent.text)
    }

    /// Something else went to the computer (a click, a key, typing): what was dictated can't be
    /// taken back any more, and the offers for the moment just past go away.
    private func inputSent(_ message: Message) {
        switch message {
        case .scrollEvent:
            activePressOrigin = nil
            textFocusKeyboard.clearPress()
            return
        case .pointerEvent(let event):
            switch event.action {
            case .down:
                activePressOrigin = (nil, CGPoint(x: Double(event.x), y: Double(event.y)))
                textFocusKeyboard.notePress(at: .now)
            case .move:
                if let origin = activePressOrigin, origin.touchID == nil,
                   hypot(Double(event.x) - origin.point.x, Double(event.y) - origin.point.y) > Self.tapSlop {
                    activePressOrigin = nil
                    textFocusKeyboard.clearPress()
                }
                return
            case .up:
                if activePressOrigin?.touchID == nil { activePressOrigin = nil }
                return
            case .moveBy:
                return
            }
        case .touchEvent(let event):
            if event.contacts.count > 1 {
                activePressOrigin = nil
                textFocusKeyboard.clearPress()
            } else if let contact = event.contacts.first {
                switch contact.phase {
                case .down:
                    activePressOrigin = (contact.id, CGPoint(x: Double(contact.x), y: Double(contact.y)))
                    textFocusKeyboard.notePress(at: .now)
                case .move:
                    if let origin = activePressOrigin, origin.touchID == contact.id,
                       hypot(Double(contact.x) - origin.point.x, Double(contact.y) - origin.point.y) > Self.tapSlop {
                        activePressOrigin = nil
                        textFocusKeyboard.clearPress()
                    }
                case .up:
                    if activePressOrigin?.touchID == contact.id { activePressOrigin = nil }
                case .cancel:
                    activePressOrigin = nil
                    textFocusKeyboard.clearPress()
                }
            }
            guard event.contacts.contains(where: { $0.phase == .down }) else { return }
        case .keyEvent(let event) where event.mayMoveFocus:
            textFocusKeyboard.notePress(at: .now) // a chord, Escape or Return can move focus in or out of a field
        case .keyEvent, .textInput, .stylusEvent:
            break
        default:
            return
        }
        if !sendingPasswordStroke, activeTarget != nil {
            switch message {
            case .pointerEvent, .touchEvent: cancelPasswordEntry()
            case .keyEvent(let key) where key.isDown: cancelPasswordEntry()
            default: break
            }
        }
        guard !sendingDictationReturn else { return }
        dictationReturnTask?.cancel()
        dictationReturnTask = nil
        if sentDictation != nil { sentDictation = nil }
        dictation.closeSent()
        clipboardOffer.clear()
        if case .unreadable = pastePermissionNote.value { pastePermissionNote.clear() }
    }

    /// Sends dictated text and, when asked, presses Return after a short settle pause so Electron
    /// and Chromium apps finish committing typed or pasted text before Return submits it.
    private func deliverDictation(_ text: String, pressReturn: Bool) {
        dictationReturnTask?.cancel()
        dictationReturnTask = nil
        input.typeText(text)
        DictationHistory.shared.add(text, computer: savedDevice.name)
        // After the send above, which clears the last one.
        sentDictation = DictationUndo(text: text, pressedReturn: pressReturn, host: hostPlatform)
        guard pressReturn else { return }
        dictationReturnTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.dictationReturnDelay) } catch { return }
            guard let self, isConnected, !isSelectingText else { return }
            dictationReturnTask = nil
            sendingDictationReturn = true
            input.tapChord(keyCode: 0x24, modifiers: [])
            sendingDictationReturn = false
        }
    }

    /// Dictated text copied rather than typed (a secure field on the Mac was in the way).
    func dictationCopied(_ text: String) {
        DictationHistory.shared.add(text, computer: savedDevice.name)
    }

    // MARK: Wiring

    /// Connects the collaborators to each other, once. Closures hold the collaborators or a weak
    /// self, never a cycle.
    private func wire() {
        session.onVideo = { [video] message in video.consume(message) }
        session.onVideoFastPath = { [video] message in video.consume(message) }
        session.onClipboard = { [weak self] payload in
            guard let self, !self.isWindowSession || self.clipboardUnavailableReason(.sendClipboard) == nil else { return }
            #if canImport(UIKit)
            ClipboardSync.apply(payload, from: self.device.id)
            #else
            ClipboardSync.apply(payload)
            #endif
        }
        session.onCursorShape = { [input] shape in input.setCursorShape(shape) }
        session.onCursor = { [input] position in input.setCursorVisible(position.isVisible) }
        session.onDictationResult = { [dictation] result in dictation.handle(result) }
        session.onLiveMicStatus = { [liveMic] status in liveMic.handle(status) }
        session.onAudio = { [macAudio] message in macAudio.handle(message) }
        session.onAudioFastPath = { [macAudio] message in macAudio.consumeFastPath(message) }
        video.onNeedsKeyframe = { [weak self] in
            Task { @MainActor in self?.session.send(.requestKeyframe) }
        }
        video.onFirstFrame = { [weak self] epoch in
            Task { @MainActor in self?.firstFrameShown(epoch: epoch) }
        }
        session.onFitRequested = { [weak self] reason in self?.expectFirstFrame(requiringNewConfig: true, reason: reason) }
        input.send = { [weak self] message in
            // Nothing reaches the computer while its picture is frozen for Select Text.
            guard let self, !isSelectingText else { return }
            inputSent(message)
            if isHoldingInputForPaste {
                pendingInputAfterPaste.append(message)
                return
            }
            session.send(message)
        }
        session.onApps = { [weak self] message in self?.appsMessage(message) }
        session.onPromptTargetChange = { [weak self] in self?.handlePromptTargetChange() }
        apps.send = { [weak self] message in self?.session.send(message) }
        apps.onIconPNG = { [weak self] iconID, png in
            guard let self else { return }
            if self.pendingPinIconBundleIDs.remove(iconID) != nil {
                PinnedAppsStore.shared.updateIcon(png, deviceID: self.device.id, bundleID: iconID)
            } else if let matching = self.apps.apps.first(where: { $0.iconID == iconID }),
                      let bundleID = matching.bundleID,
                      let pin = PinnedAppsStore.shared.pin(deviceID: self.device.id, bundleID: bundleID),
                      PinnedAppsStore.shared.iconPNG(for: pin.id) == nil {
                PinnedAppsStore.shared.updateIcon(png, for: pin.id)
            }
        }
        session.onAgents = { [agents] state in agents.apply(state) }
        agents.send = { [weak self] message in self?.session.send(message) }
        dictation.send = { [weak self] message in self?.session.send(message) }
        dictation.computerTranscribes = { [weak self] in
            self?.session.dictationEngines?.contains { $0 == .macWhisper || $0 == .parakeet } == true
        }
        dictation.deliver = { [weak self] text, pressReturn in
            self?.deliverDictation(text, pressReturn: pressReturn)
        }
        dictation.onMicrophoneActive = { [macAudio] active in macAudio.setMicrophoneActive(active) }
        dictation.onWillStart = { [weak liveMic] in liveMic?.stop() }
        liveMic.send = { [weak self] message in self?.session.send(message) }
        liveMic.sendAsync = { [weak self] message in
            guard let self else { return false }
            return await self.session.sendLiveMicAudio(message)
        }
        liveMic.hostSupportsLiveMic = { [weak self] in self?.session.hostOffersLiveMic == true }
        liveMic.onWillStart = { [weak dictation] in
            guard let dictation, dictation.isListening || dictation.isPaused || dictation.isPreparing else { return }
            dictation.cancel()
        }
        liveMic.canStartAutomatically = { [weak self] in self?.allowsAutomaticLiveMic == true }
        liveMic.onSessionActive = { [macAudio] active in macAudio.setLiveMicActive(active) }
        #if os(iOS)
        pictureInPicture.attach(displayLayer: video.displayLayer)
        #endif
        pictureInPicture.onNeedsKeyframe = { [weak self] in
            guard let self, self.session.state == .connected else { return }
            self.session.send(.requestKeyframe)
        }
        pictureInPicture.onPlaybackPausedChanged = { [weak self] paused in
            self?.pictureInPicturePlaybackPausedChanged(paused)
        }
        pictureInPicture.onWillStart = { [weak self] in
            self?.pictureInPictureWillStart()
        }
        pictureInPicture.onFailedToStart = { [weak self] in
            self?.pictureInPictureDidFailOrStop()
        }
        pictureInPicture.onDidStop = { [weak self] in
            self?.pictureInPictureDidFailOrStop()
        }
        pictureInPicture.onRestoreUI = { [weak self] in
            guard let self else { return false }
            return self.phase == .running && !self.isEnded && self.session.state == .connected
        }
    }

    /// Reacts to what changes while the session runs, the way the screen's `onChange` used to.
    private func startWatching() {
        watch({ $0.session.state }, same: { $0 == $1 }) { model, state in model.connectionStateChanged(state) }
        watch({ $0.session.activeConfig }) { model, config in
            if let config {
                model.input.displayPointSize = CGSize(width: config.display.pointWidth, height: config.display.pointHeight)
                if model.isWindowSession {
                    model.sentWindowOptions = nil
                    model.sendWindowOptions()
                }
            }
        }
        watch({ $0.session.curtainStatus }) { model, status in
            // A refused Curtain clears the saved choice, and says why.
            if let reason = status?.unavailable {
                model.store.setCurtain(false, for: model.device.id)
                model.showMacAudioNotice(reason)
            }
        }
        watch({ $0.macAudio.status }, same: { $0 == $1 }) { model, status in
            if case .unavailable(let reason) = status { model.showMacAudioNotice(reason) }
        }
        watch({ $0.liveMic.state }, same: { $0 == $1 }) { model, state in
            switch state {
            case .unavailable(let reason), .failed(let reason):
                model.showMacAudioNotice(reason)
            default:
                break
            }
        }
        // Back on screen, unlocked, or done dictating while an app on the computer still listens.
        watch({ $0.allowsAutomaticLiveMic }) { model, allowed in
            if allowed { model.liveMic.startAutomaticallyIfNeeded() }
        }
        if isWindowSession {
            watch({ _ in AutoUnlock.isAppLocked() }) { model, _ in model.applyAudioChoice() }
        }
        watch({ $0.screenNote }) { model, note in
            model.wakeRequest.clear()
            switch note {
            case .asleep?: AccessibilityNotification.Announcement("\(model.host.thePossessiveCapitalized) display is asleep").post()
            case .unavailable?: AccessibilityNotification.Announcement("Waiting for \(model.host.thePossessive) screen").post()
            case nil: break
            }
        }
        // A log-in through Screen Sharing finished and Casement Host answers: connect now rather
        // than at the next retry.
        watch({ ScreenSharingLogIn.shared.progress(for: $0.device.id)?.phase }, same: { $0 == $1 }) { model, phase in
            if phase == .ready, !model.isConnected { model.session.retryNow() }
        }
        watch({ $0.keyRemap }) { model, remap in model.input.keyRemap = remap }
        // A lock screen or secure field: the banner's button says what's saved (another device
        // may have synced a password in meanwhile).
        watch({ $0.session.hostStatus }) { model, _ in
            model.refreshSavedSignIn()
            if let target = model.activeTarget, model.passwordTarget != target { model.cancelPasswordEntry() }
            model.autoUnlock.statusChanged(model.lockForAutoUnlock, inFront: !model.session.isHeldInBackground,
                                           canUnlock: model.canUnlockAutomatically)
        }
        watch({ $0.session.inputTargetRevision }) { model, latest in
            if case .unreadable(_, let target, _) = model.pastePermissionNote.value, target != latest {
                model.pastePermissionNote.clear()
            }
        }
        watch({ $0.unlockScope }) { model, _ in model.releaseUnlock() }
        watch({ $0.passwordTarget }) { model, latest in
            if let target = model.activeTarget, latest != target { model.cancelPasswordEntry() }
        }
        watch({ $0.isAutoUnlockReady ? $0.passwordTarget : nil }) { model, target in
            model.autoUnlockReadinessChanged(target)
        }
        watch({ $0.coversAutomaticUnlock }) { model, covered in model.unlockCoverChanged(covered) }
        watch({ $0.isUnlocking }) { model, unlocking in
            if unlocking {
                if model.unlockStartedAt == nil || model.unlockEndedAt != nil { model.unlockStartedAt = .now }
                model.unlockEndedAt = nil
            } else if model.unlockStartedAt != nil {
                model.unlockEndedAt = .now
            }
        }
        watch({ $0.hostPlatform }) { model, platform in model.input.hostPlatform = platform }
        watch({ $0.naturalScroll }) { model, natural in model.input.naturalScroll = natural }
        watch({ $0.effectiveTrackpadSensitivity }) { model, speed in model.input.trackpadSensitivity = speed }
        watch({ $0.effectivePointerPreferences }) { model, prefs in model.input.preferences = prefs }
        watch({ $0.wantsFitDisplay }) { model, on in model.session.setFitDisplay(on) }
        watch({ $0.quality }) { model, quality in model.session.setQuality(quality) }
        watch({ $0.savedDevice.displaySizePosition }) { model, _ in
            model.awaitingDisplaySize = model.isFittingDisplay
            model.session.updateViewport(model.requestedViewport)
        }
        watch({ $0.session.activeConfig?.display }) { model, display in
            guard display != nil, model.awaitingDisplaySize else { return }
            model.awaitingDisplaySize = false
            model.displaySizeApplied &+= 1
        }
        watch({ $0.session.streamStats }) { model, stats in
            let heldBack = model.holdback.update(stats)
            if heldBack != model.isPictureHeldBack {
                model.isPictureHeldBack = heldBack
                Self.log.info("picture \(heldBack ? "held back" : "back to full", privacy: .public) for the connection (\(stats?.bitrateKbps ?? 0) of \(stats?.targetBitrateKbps ?? 0) kbps)")
            }
        }
        #if os(iOS)
        watch({ $0.isLive }) { model, live in if live { model.offerClipboardIfDue() } }
        #endif
        watch({ $0.session.isAwaitingFittedStream }) { model, _ in model.updatePicture() }
        // Select Text holds a picture of one display while it's live: a switch to another display,
        // a lost connection, the display asleep or the picture moving to a connected display leaves.
        watch({ $0.canSelectText }) { model, can in if !can { model.endSelectText(returningToSession: false) } }
        watch({ $0.session.activeConfig?.display.id }) { model, display in
            if model.isSelectingText, let frozen = model.selectTextDisplay, display != frozen { model.endSelectText(returningToSession: true) }
            if let snapshot = model.windowButtonsSnapshot, display != snapshot.displayID {
                model.windowButtonsSnapshot = nil
                model.trafficLightsBubble = nil
            }
            if let snapshot = model.promptLoupe.snapshot, display != snapshot.displayID {
                model.promptLoupe.reset()
            }
            model.appFocusSnapshot = nil
            model.lastMeasuredMenuBarHeight = nil
            if model.isAppModeActive { model.sendWindowOptions(force: true) }
        }
        watch({ $0.promptLoupe.activePrompt?.id }) { model, _ in
            model.handlePromptTargetChange()
        }
        watch({ $0.session.promptTargetRevision }) { model, _ in
            model.handlePromptTargetChange()
        }
        watch({ $0.isLoupeBusy }, initial: true) { model, busy in
            model.promptLoupe.setBusy(busy)
        }
        watch({ $0.isLive && $0.isAppModeActive }) { model, liveApp in
            if liveApp, !model.didAutoCollapseForAppMode {
                model.didAutoCollapseForAppMode = true
                model.appModeAutoCollapseRequest &+= 1
            }
        }
        watch({ $0.wantsWindowButtons }) { model, wants in
            if !wants {
                model.windowButtonsSnapshot = nil
                model.trafficLightsBubble = nil
            }
        }
        watch({ $0.isShowingSessionPanel || $0.isShowingConnection || $0.isEditingControls || $0.isSelectingText || $0.isInBackground }) { model, covered in
            if covered { model.trafficLightsBubble = nil }
        }
        watch({ $0.pictureInPictureEligibility }, initial: true) { model, eligibility in
            model.pictureInPicture.updateEligibility(eligibility)
        }
        watch({ $0.isAppLockedProvider() }) { model, locked in
            if locked {
                model.windowButtonsSnapshot = nil
                model.trafficLightsBubble = nil
                model.promptLoupe.reset()
                model.liveMic.stopForBackgroundOrLock()
            } else if model.isConnected {
                // Re-send windowOptions after unlock so snapshots dropped while locked are re-emitted.
                model.sendWindowOptions(force: true)
            }
            if locked, model.isInBackground, !model.didEnterBackgroundFallback {
                model.didEnterBackgroundFallback = true
                model.pictureInPicture.stop(reason: "app locked")
                model.suspend()
            }
            model.updatePictureInPictureEligibility()
        }
        watch({ $0.isConnected && $0.session.hostOffersApps }, initial: true) { model, _ in model.reconcileConnectionAndAppMode() }
        watch({ $0.isConnected && $0.session.hostOffersAppMode }, initial: true) { model, _ in model.reconcileConnectionAndAppMode() }
        watch({ $0.isConnected && $0.session.hostOffersAgents }, initial: true) { model, on in model.agents.setAvailable(on) }
        watch({ $0.showsAppsList }, initial: true) { model, wanted in model.apps.setWanted(wanted) }
        watch({ $0.windowOptions }) { model, _ in model.sendWindowOptions() }
        watch({ $0.hidesPointer }, initial: true) { model, hides in model.input.hidesLocalCursor = hides }
        // Files opened in Casement from other apps join this session's queue once approved.
        watch({ _ in SharedFileInbox.shared.pending.count }, initial: true) { model, count in
            guard count > 0 else { return }
            for copy in SharedFileInbox.shared.take() { model.session.files.sendOutboxCopy(copy) }
        }
        #if DEBUG
        watch({ $0.session.files.isConnected }) { model, connected in
            // Once per launch, not per session: a later session sent the file again.
            if connected, !model.queuedTestFile, let bytes = ClientOptions.takeSendTestFileBytes() {
                model.queuedTestFile = true
                model.session.files.queueTestFile(bytes: bytes)
            }
        }
        #endif
    }

    /// Runs `react` whenever what `read` observes changes to a different value (and first with
    /// the current value when `initial`), until `stop()`.
    private func watch<Value: Equatable & Sendable>(_ read: @escaping @MainActor (ScreenSessionModel) -> Value, initial: Bool = false,
                                                     _ react: @escaping @MainActor (ScreenSessionModel, Value) -> Void) {
        watch(read, initial: initial, same: { $0 == $1 }, react)
    }

    /// The same for a value whose `==` is main-actor isolated (an enum nested in a main-actor class).
    private func watch<Value: Sendable>(_ read: @escaping @MainActor (ScreenSessionModel) -> Value, initial: Bool = false,
                                         same: @escaping @MainActor (Value, Value) -> Bool,
                                         _ react: @escaping @MainActor (ScreenSessionModel, Value) -> Void) {
        watchers.append(Task { [weak self] in
            guard let self else { return }
            var previous: Value?
            for await value in Observations({ read(self) }) {
                guard !Task.isCancelled else { return }
                if let previous, same(previous, value) { continue }
                let first = previous == nil
                previous = value
                if first, !initial { continue }
                react(self, value)
            }
        })
    }

    /// What an earlier session or launch heard from this computer's Casement Host (`LogInOffer`).
    private static func earlierDeparture(of id: UUID) -> (seenAgo: Duration?, quit: Bool) {
        let entry = ConnectionHistory.entry(for: id)
        return LogInOffer.carriedOver(lastReached: entry?.hostLastReached, goingAway: entry?.hostGoingAway, now: Date())
    }

    /// What the computer's Casement Host said about going away: this session's word, else a quit an
    /// earlier session heard while it still holds. The connecting card's sentence follows it.
    var hostGoingAway: HostGoingAway? {
        session.goingAway ?? (Self.earlierDeparture(of: device.id).quit ? .quitting : nil)
    }

    /// How the open connection reached the computer, as the list's glyph names it.
    private var connectionRoute: ConnectionHistory.Route {
        switch session.route?.kind {
        case .bonjour: .localNetwork
        case .privateAddress: .privateAddress
        case .saved, nil: session.isOffTailnet == true ? .privateAddress : .tailscale
        }
    }

    private func connectionStateChanged(_ state: ClientSession.State) {
        // Last Connected is when the session ended, not when it began.
        if hadConnection, state != .connected {
            store.markLeft(device.id)
            // For the next session and the next launch: when Casement Host last answered, and why it went.
            ConnectionHistory.recordHostLeft(for: device.id, goingAway: session.goingAway)
        }
        hadConnection = state == .connected
        logInOffer.connectionChanged(state, device: { [weak self, device] in self?.savedDevice ?? device },
                                     platform: { [weak self] in self?.hostPlatform ?? .macOS },
                                     goingAway: { [weak self] in self?.session.goingAway },
                                     earlier: { [device] in Self.earlierDeparture(of: device.id) })
        if state == .connected {
            ScreenSharingLogIn.shared.cancelSessionRequest(for: device.id)
            openedAppBundleOnConnection = nil
            sentWindowOptions = nil
            store.markConnected(device)
            ConnectionHistory.recordConnection(for: device.id, route: connectionRoute, pairedBy: session.pairedBy)
            // Hosts before the platform field are all Macs.
            store.recordPlatform(session.hostPlatform ?? .macOS, for: device.id)
            if let key = session.replacedHostKey {
                store.replaceHostKey(key, for: device.id)
            } else if let key = session.hostPublicKey {
                store.recordHostKey(key, for: device.id)
            }
            if let model = session.hostModel { store.recordModel(model, for: device.id) }
            if let natural = session.capabilities?.naturalScroll { store.adoptHostNaturalScroll(natural, for: device.id) }
            reconcileConnectionAndAppMode()
            #if os(macOS)
            checkForThisMac()
            #endif
            #if DEBUG
            if let fixture = ClientOptions.dictationFixture {
                dictation.showFixture(fixture)
                if fixture == "sent" { sentDictation = DictationUndo(text: dictation.sentText, pressedReturn: false, host: hostPlatform) }
            }
            if let phrase = ClientOptions.dictationSpeech, !dictation.isActive {
                dictation.speakForTesting(phrase, route: dictationRoute)
            }
            #endif
        } else {
            windowButtonsSnapshot = nil
            trafficLightsBubble = nil
            promptLoupe.reset()
            appFocusSnapshot = nil
            lastMeasuredMenuBarHeight = nil
            needsInitialAppModeViewport = requestedAppBundleID != nil && !isWindowSession && !isInputOnly
            pendingInitialMenuBarRefit = false
            pendingPinIconBundleIDs.removeAll()
            openedAppBundleOnConnection = nil
            reconcileConnectionAndAppMode()
            cancelPendingClipboardSend(flushHeldInput: false)
            cancelPasswordEntry()
            announce(state)
            unlockStartedAt = nil
            unlockEndedAt = nil
            expectFirstFrame(requiringNewConfig: false, reason: session.hasConnected ? "reconnect" : "connect")
            dictation.connectionLost()
            liveMic.connectionLost()
            macAudio.connectionLost()
            sentDictation = nil
            clipboardOffer.clear()
            pastePermissionNote.clear()
        }
    }

    /// The app is leaving the screen: note the clipboard, to offer what's copied meanwhile.
    private func noteLeaving() {
        foregroundRevision &+= 1
        releaseUnlock()
        cancelPasswordEntry()
        endSelectText(returningToSession: false)
        sentDictation = nil
        dictation.closeSent()
        clipboardOffer.clear()
        pastePermissionNote.clear()
        #if os(iOS)
        clipboardWatch.leaving()
        #endif
    }

    #if os(iOS)
    /// Settings → Connection → Offer to Send What I Copy (on unless turned off).
    static var offersClipboard: Bool {
        UserDefaults.standard.object(forKey: ClipboardOffer.settingKey) as? Bool ?? true
    }

    /// Something new was copied while the app was away: once the session is live, offer it.
    private func offerClipboardIfDue() {
        guard Self.offersClipboard, isLive, session.mayControlWindow,
              let kind = clipboardWatch.takeOffer(at: .now) else { return }
        Self.clipboardLog.info("offer: \(String(describing: kind), privacy: .public) copied while away")
        clipboardOffer.show(kind, for: .seconds(usesVoiceOver ? 15 : 6))
    }
    #endif

    /// From here the next frame is the first: the picture hides until it comes.
    private func expectFirstFrame(requiringNewConfig: Bool, reason: String = "connect") {
        pictureEpoch &+= 1
        framedEpoch = nil
        pictureWaitStartedAt = .now
        pictureWaitReason = reason
        pictureReadyLoggedEpoch = nil
        hasPicture = false
        video.resetFirstFrame(epoch: pictureEpoch, requiringNewConfig: requiringNewConfig)
    }

    private func firstFrameShown(epoch: UInt64) {
        guard epoch == pictureEpoch else { return } // from before a newer stream request
        framedEpoch = epoch
        let elapsedMs = pictureWaitStartedAt.map { Self.elapsedMillis(since: $0) } ?? -1
        Self.log.info("first picture frame handed to renderer: gen=\(epoch, privacy: .public) reason=\(self.pictureWaitReason, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)")
        updatePicture()
    }

    /// The picture shows once its first frame is in and the host has fitted the display.
    private func updatePicture() {
        let ready = framedEpoch == pictureEpoch && !session.isAwaitingFittedStream && !coversAutomaticUnlock
        if ready, pictureReadyLoggedEpoch != pictureEpoch {
            pictureReadyLoggedEpoch = pictureEpoch
            let elapsedMs = pictureWaitStartedAt.map { Self.elapsedMillis(since: $0) } ?? -1
            Self.log.info("first picture ready: gen=\(self.pictureEpoch, privacy: .public) reason=\(self.pictureWaitReason, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)")
        }
        if ready != hasPicture { hasPicture = ready }
    }

    private static func elapsedMillis(since start: ContinuousClock.Instant) -> Int64 {
        let d = ContinuousClock.now - start
        return d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000
    }

    /// Says what the overlay now shows, since it appears without VoiceOver's focus moving to it.
    private func announce(_ state: ClientSession.State) {
        let text: String? = switch state {
        case .reconnecting: "Reconnecting to \(device.name)"
        case .pairingRequired: "Enter the pairing code shown on \(host.the)"
        case .failed(let message): message
        case .handedOff(let handoff): "Now on \(handoff.deviceName)"
        default: nil
        }
        if let text { AccessibilityNotification.Announcement(text).post() }
    }

    func showMacAudioNotice(_ message: String) {
        macAudioNotice.show(message, for: .seconds(5))
    }

    /// Every 250 ms while connected: a ping, and how the picture is doing, for the host's
    /// adaptive bitrate (and, while it's open, the Connection card).
    private func startFeedbackLoop() {
        feedbackTask?.cancel()
        feedbackTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self, session.state == .connected else { continue }
                // Away: a ping a second keeps the connection honest; no feedback (nothing's sent).
                if session.isHeldInBackground {
                    heldTicks &+= 1
                    if heldTicks % 4 == 0 { session.ping() }
                    continue
                }
                session.ping()
                var feedback = video.snapshotStats(windowSeconds: 0.25, rttMillis: session.lastRTTMillis)
                #if DEBUG
                // `-VantageReportLoss <seconds>`: report a lost frame in every window that long
                // after connecting, so the host lowers the picture as on a bad link.
                feedbackWindows &+= 1
                if let seconds = ClientOptions.reportLossSeconds, feedbackWindows <= seconds * 4 { feedback.framesDropped = max(1, feedback.framesDropped) }
                #endif
                session.sendFeedback(feedback)
                // Only while the card is open: nothing is kept or published otherwise.
                if measuresConnection, var details = connectionMeter.add(feedback) {
                    details.pictureSize = video.pictureSize()
                    if details != connectionDetails { connectionDetails = details }
                }
            }
        }
    }

    /// Live Mic may start by itself: the desktop is on screen here and in use. (`LiveMicController`
    /// decides the rest: the setting, an app listening, Stop pressed.)
    private var allowsAutomaticLiveMic: Bool {
        #if os(macOS)
        if viewsThisMac { return false } // this Mac's own microphone would feed itself
        #endif
        return phase == .running && isConnected && !isWindowSession && !isInputOnly
            && !isInBackground && !session.isHeldInBackground && !pictureInPicture.isActiveOrStarting
            && !isAppLockedProvider() && session.hostStatus?.isScreenLocked != true
            && !dictation.isListening && !dictation.isPaused && !dictation.isPreparing
    }

    // MARK: Settings

    /// What the defaults said last time, so only a key that has changed since is applied: a
    /// key pinned in the argument domain (UI tests, screenshots) outranks every write, and
    /// re-reading it must not undo a toggle made here.
    private var readDefaults = ReadDefaults()
    private struct ReadDefaults {
        var touchMode: InputController.TouchMode?
        var trackpadSensitivity: Double?
        var keyboardMode: SoftwareKeyboardMode?
        var dictationEngine: DictationEnginePreference?
        var threeFingerSwipes: Bool?
        var keyboardForTextFields: Bool?
        var autoPiP: Bool?
        var autoStartLiveMic: Bool?
        var mouseButtonActions: [PointerButton: MouseButtonAction]?
        var pointer: PointerPreferences?
        var defaultStripLayout: ControlStripLayout?
        var capturesShortcuts: Bool?
    }

    private func readPreferences() {
        let defaults = UserDefaults.standard
        let touch = defaults.string(forKey: Self.touchModeKey).flatMap(InputController.TouchMode.init(rawValue:)) ?? .direct
        if touch != readDefaults.touchMode {
            readDefaults.touchMode = touch
            if touch != touchMode { touchMode = touch }
        }
        let sensitivity = defaults.object(forKey: Self.trackpadSensitivityKey) as? Double ?? InputController.defaultTrackpadSensitivity
        if sensitivity != readDefaults.trackpadSensitivity {
            readDefaults.trackpadSensitivity = sensitivity
            trackpadSensitivity = sensitivity
            input.trackpadSensitivity = effectiveTrackpadSensitivity
        }
        let textFieldKeyboard = defaults.object(forKey: Self.keyboardForTextFieldsKey) as? Bool ?? true
        if textFieldKeyboard != readDefaults.keyboardForTextFields {
            readDefaults.keyboardForTextFields = textFieldKeyboard
            keyboardForTextFields = textFieldKeyboard
        }
        let autoPiP = defaults.object(forKey: Self.pictureInPictureKey) as? Bool ?? true
        if autoPiP != readDefaults.autoPiP {
            readDefaults.autoPiP = autoPiP
            autoPiPEnabled = autoPiP
            updatePictureInPictureEligibility()
        }
        let autoLiveMic = defaults.object(forKey: Self.autoStartLiveMicKey) as? Bool ?? true
        if autoLiveMic != readDefaults.autoStartLiveMic {
            readDefaults.autoStartLiveMic = autoLiveMic
            liveMic.autoStartEnabled = autoLiveMic
        }
        let swipes = defaults.object(forKey: Self.threeFingerSwipesKey) as? Bool ?? true
        if swipes != readDefaults.threeFingerSwipes {
            readDefaults.threeFingerSwipes = swipes
            input.threeFingerSwipes = swipes
        }
        var mouse: [PointerButton: MouseButtonAction] = [:]
        for button in MouseButtonAction.remappableButtons {
            mouse[button] = defaults.string(forKey: MouseButtonAction.defaultsKey(for: button)).flatMap(MouseButtonAction.init(rawValue:)) ?? .click
        }
        if mouse != readDefaults.mouseButtonActions {
            readDefaults.mouseButtonActions = mouse
            input.mouseButtonActions = mouse
        }
        let pointer = PointerPreferences.read(from: defaults)
        if pointer != readDefaults.pointer {
            readDefaults.pointer = pointer
            globalPointerPreferences = pointer
            input.preferences = effectivePointerPreferences
        }
        let keyboard = defaults.string(forKey: Self.keyboardModeKey).flatMap(SoftwareKeyboardMode.init(rawValue:)) ?? .unicode
        if keyboard != readDefaults.keyboardMode {
            readDefaults.keyboardMode = keyboard
            keyboardMode = keyboard
        }
        let engine = defaults.string(forKey: Self.dictationEngineKey).flatMap(DictationEnginePreference.init(rawValue:)) ?? .mac
        if engine != readDefaults.dictationEngine {
            readDefaults.dictationEngine = engine
            dictationEngine = engine
        }
        let layout = defaults.string(forKey: ControlStripLayout.defaultsKey).flatMap(ControlStripLayout.init(rawValue:)) ?? .platformStandard
        if layout != readDefaults.defaultStripLayout {
            readDefaults.defaultStripLayout = layout
            defaultStripLayout = layout
        }
        #if os(macOS)
        let captures = defaults.object(forKey: MacKeyboardSettings.captureShortcutsKey) == nil
            ? true : defaults.bool(forKey: MacKeyboardSettings.captureShortcutsKey)
        if captures != readDefaults.capturesShortcuts {
            readDefaults.capturesShortcuts = captures
            if captures != capturesShortcuts { capturesShortcuts = captures }
        }
        #endif
    }

    /// Settings changed elsewhere (Settings → Controls, the Mac's Settings window) apply mid-session.
    private func watchDefaults() {
        guard defaultsObserver == nil else { return }
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.readPreferences()
                self?.promptLoupe.refreshPreferenceFromDefaults()
            }
        }
    }

    #if os(macOS)
    /// The first time the session connects: is its Mac this one? Then it starts in View Only,
    /// since every move and key would come straight back through the host
    /// (`-VantageAllowSelfControl 1` treats it as another Mac: input on, no banner, for tests and
    /// screenshots).
    private func checkForThisMac() {
        viewsThisMac = !MacSessionOptions.allowSelfControl && ThisMac.isHost(address: device.host, hostName: session.hostName)
        guard !checkedThisMac else { return }
        checkedThisMac = true
        if viewsThisMac { isViewOnly = true }
    }
    #endif
}
