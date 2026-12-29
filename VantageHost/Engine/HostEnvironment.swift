import CoreGraphics
import Foundation
import VantageCore

/// Everything platform-specific a `HostSession` needs, chosen once by the composition root
/// (`HostController`): the real Mac behind `MacHostEnvironment`, or the stand-ins in
/// `SyntheticHostEnvironment` for tests and screenshots. The session never reads `HostOptions`
/// or a platform singleton itself, so the same session code runs over loopback in a SwiftPM
/// test. The Windows host's `HostEnvironment` has the same shape.
nonisolated struct HostEnvironment: Sendable {
    /// `Challenge.hostName`: this computer's name as a person knows it.
    var hostName: String
    /// `Challenge.hostPlatform` and `HostCapabilities.platform`.
    var platform: HostPlatform
    /// `AuthResult.hostModel`: what this computer is ("MacBook Pro (14-inch, Nov 2023)"); nil sends none.
    var model: String? = nil
    /// Displays, display fitting, and frames.
    var screen: any HostScreen
    /// One per capture: the encoder its frames go through (VideoToolbox on a real or synthetic
    /// host; a test wraps it to lose an answer).
    var makeVideoEncoder: @Sendable (VideoEncoder.Configuration) -> any VideoEncoding = { VideoEncoder(configuration: $0) }
    /// Whether the grants a screen session needs are in place (always true on a synthetic host).
    var screenRecordingGranted: @Sendable () -> Bool
    var accessibilityGranted: @Sendable () -> Bool
    /// One per session: keep-awake, display sleep and wake, lock.
    var makePower: @Sendable () -> any HostPowerControl
    /// One per session: lock, secure input and display sleep, as `HostStatus`.
    var makeStatusMonitor: @Sendable () -> any HostStatusMonitor
    /// One per session, for the display being streamed; nil when the host can't inject input
    /// (synthetic), and then input is counted but goes nowhere.
    var makeInputSink: (@Sendable (_ displayFrame: CGRect, _ clientOnThisComputer: Bool) -> any InputSink)?
    /// Whether a screen session's input sink makes a touchscreen for the display it streams
    /// (`HostCapabilities.touch`); asked per session, with whether the device is on this computer.
    var takesTouch: @Sendable (_ clientOnThisComputer: Bool) -> Bool = { _ in false }
    /// One per session; nil when the host has no clipboard to share (synthetic): long text is
    /// then typed rather than pasted, and `clipboard` messages are ignored.
    var makeClipboard: (@Sendable () -> any HostClipboard)?
    /// The computer's sound, for a client that asks (`audioRequest`).
    var audio: any HostAudio
    /// The curtain; nil when the host has no desktop to cover (synthetic), and then a request is
    /// only answered.
    var curtain: (any HostCurtain)?
    /// Dictation engines; nil advertises none.
    var dictation: (any DictationService)?
    /// Tailscale names for peers; nil leaves `peerTailnetName` out and keeps the device's own name.
    var peers: (any PeerDirectory)?
    /// Where files from the device land, read when a file channel attaches (Settings can change it).
    var fileDestination: @Sendable () -> FileDestination
    /// Where a file cut off mid-receive left its partial (`ResumeFolders` on a running host), so a
    /// later channel keeps writing to it; nil means the receive folder.
    var resumeFolder: @Sendable (UUID) -> URL?
    /// DEBUG `--capture-fails-for`: each session's capture fails this long from its first stream request.
    var captureFailsFor: Duration?
    /// The session's clock: `now` for its timers, and `sleep` for its waits.
    var clock: any HostClock
    /// The computer's Natural Scrolling setting, read per session (`HostCapabilities.naturalScroll`);
    /// nil leaves it out.
    var naturalScroll: @Sendable () -> Bool? = { nil }
    /// The main display's refresh rate, for the glide in an input-only session, which streams none.
    var mainDisplayRefreshRate: @Sendable () -> Double = { 60 }
    /// The running apps for the Apps rail; nil advertises no `apps` (and no Fill Windows or text
    /// focus, which come with it).
    var apps: (any HostApps)? = nil
    /// Fill Windows and text-field focus; nil when `apps` is nil.
    var windows: (any HostWindowAssist)? = nil
    /// A private picker for one authenticated connection. This is deliberately separate from
    /// HostScreen so it can neither enumerate nor fall back to a display.
    var makeWindowSession: (@Sendable () -> any HostWindowSession)? = nil
    /// Starts Siri on this computer (`HostCommand.openSiri`); nil advertises no `siri`.
    var openSiri: (@Sendable () -> Void)? = nil
    /// Agents on this computer (Settings → Agents); nil on a host without them.
    var agents: (any HostAgents)? = nil
    /// Live microphone virtual device feed (`Casement Microphone`); nil advertises no `liveMic`.
    var liveMic: (any HostLiveMic)? = nil
}

/// Displays and the frames captured from them.
nonisolated protocol HostScreen: Sendable {
    /// Displays a device may choose from (the `authResult` list, `refreshDisplays`).
    func displays() async throws -> [DisplayInfo]
    /// The display a stream request lands on: an existing one by id, or the one fitted to the
    /// device's viewport (a virtual display when asked for and available, else the main display).
    /// Throws `CaptureError.displayNotFound` when there is nothing to capture (display asleep).
    /// `holder` is the session asking, so a virtual display stays while any session streams it.
    func resolve(_ select: SelectDisplay, for holder: ObjectIdentifier) async throws -> DisplayInfo
    /// A frame source for that display at that rate. `excludingClientOnThisComputer` leaves the
    /// device's own app out of the picture (a client connected to the Mac it runs on).
    func makeCapture(for display: DisplayInfo, fps: Int, excludingClientOnThisComputer: Bool) -> any FrameSource
    /// Same as `makeCapture(for:fps:excludingClientOnThisComputer:)`, scoped to the calling session
    /// so a real Mac host can reuse that session's resolved `SCShareableContent` snapshot once.
    func makeCapture(for display: DisplayInfo, fps: Int, excludingClientOnThisComputer: Bool, holder: ObjectIdentifier) -> any FrameSource
    /// Whether a display chosen by id can be asked for again after a capture restart: real
    /// displays persist; a synthetic display is made to each request's viewport.
    var canRestartByDisplayID: Bool { get }
    /// `HostCapabilities.canManageVirtualDisplay`.
    var canManageVirtualDisplay: Bool { get }
    /// `restoreDisplays`: disconnect a virtual display this host provisioned.
    func restoreDisplays() async
    /// The session ended: a virtual display it was streaming may go once no session uses it.
    func sessionEnded(_ holder: ObjectIdentifier) async
    /// The session ended; `immediate` skips the reconnect grace period (explicit disconnect).
    func sessionEnded(_ holder: ObjectIdentifier, immediate: Bool) async
}

nonisolated extension HostScreen {
    func makeCapture(for display: DisplayInfo, fps: Int, excludingClientOnThisComputer: Bool, holder: ObjectIdentifier) -> any FrameSource {
        makeCapture(for: display, fps: fps, excludingClientOnThisComputer: excludingClientOnThisComputer)
    }

    func sessionEnded(_ holder: ObjectIdentifier, immediate: Bool) async {
        await sessionEnded(holder)
    }
}

/// Keep-awake, display sleep and wake, and the lock screen, for one session.
nonisolated protocol HostPowerControl: Sendable {
    /// Holds the display awake while the session lasts.
    func keepAwake()
    func releaseKeepAwake()
    /// Count input to a single window as activity only while the Mac is awake.
    func noteWindowInput()
    /// Turns the display on; `minimumInterval` limits how often input may do so. False when the
    /// interval hasn't passed.
    @discardableResult
    func wakeDisplay(reason: String, minimumInterval: Duration) -> Bool
    func sleepDisplay()
    func lockScreen()
    var isDisplayAsleep: Bool { get }
    /// Whether any panel is lit at all, with a description for the log.
    var panel: (isOff: Bool, text: String) { get }
}

/// Lock, secure input and display sleep, as the client hears them.
nonisolated protocol HostStatusMonitor: AnyObject, Sendable {
    var onChange: (@Sendable (HostStatus) -> Void)? { get set }
    func start()
    func stop()
    func currentStatus() -> HostStatus
    /// Checks again now (after a sleep or wake command) instead of waiting for the next tick.
    func refresh()
}

/// Where a session's input goes.
nonisolated protocol InputSink: AnyObject, Sendable {
    func updateDisplayFrame(_ frame: CGRect)
    /// The streamed display by id as well: a touchscreen belongs to one display.
    func updateDisplay(id: UInt32, frame: CGRect)
    /// An input-only session: clicks land where the pointer is, and `moveBy` moves it.
    func followPointer()
    /// How many steps a second the glide after a flick takes: the display's refresh rate, unless the
    /// device asked for 60 frames a second or fewer.
    func setGlideRate(_ stepsPerSecond: Double)
    func handle(_ event: PointerEvent)
    /// Apple Pencil samples, as tablet events.
    func handle(_ event: StylusEvent)
    /// Fingers, as real touches on the streamed display.
    func handle(_ event: TouchEvent)
    func handle(_ event: ScrollEvent)
    func handle(_ event: KeyEvent)
    func typeText(_ text: String)
    @MainActor func pressPaste()
    func releaseAll()
}

extension InputSink {
    /// Capture takes whole refreshes. At 90 fps on a 120 Hz display, 90 steps would
    /// alternate between one and two steps per picture.
    nonisolated func configureGlide(displayRefresh: Double, fpsCap: Int) {
        setGlideRate(fpsCap > 60 ? displayRefresh : 60)
    }
}

/// The computer's pasteboard, both ways.
nonisolated protocol HostClipboard: AnyObject, Sendable {
    var onLocalChange: (@Sendable (ClipboardPayload) -> Void)? { get set }
    func start()
    func stop()
    func currentPayload() -> ClipboardPayload
    /// Applies the device's clipboard; returns once the pasteboard holds it.
    @discardableResult func apply(_ payload: ClipboardPayload) async -> Bool
    /// Pastes long text through the pasteboard and puts the old contents back afterwards.
    func paste(_ text: String, pressPaste: @escaping @MainActor @Sendable () -> Void) async
}

/// The computer's sound.
nonisolated protocol HostAudio: Sendable {
    func makeSource() -> any AudioSource
    /// What to tell the device when the source fails to start.
    func message(for error: any Error) -> String
}

/// Live microphone virtual input feed (`Casement Microphone`).
nonisolated protocol HostLiveMic: Sendable {
    func status(for holder: ObjectIdentifier) -> LiveMicStatus
    func start(streamID: UUID, for holder: ObjectIdentifier) -> LiveMicStatus
    func write(_ audio: LiveMicAudio, for holder: ObjectIdentifier)
    func stop(streamID: UUID?, for holder: ObjectIdentifier)
    func sessionEnded(_ holder: ObjectIdentifier)
    func subscribe(_ holder: ObjectIdentifier, onChange: @escaping @Sendable (LiveMicStatus) -> Void)
    func unsubscribe(_ holder: ObjectIdentifier)
}

extension HostLiveMic {
    func subscribe(_ holder: ObjectIdentifier, onChange: @escaping @Sendable (LiveMicStatus) -> Void) {}
    func unsubscribe(_ holder: ObjectIdentifier) {}
}

/// The curtain: the computer's panels go black and its own input stops while a device wants it.
nonisolated protocol HostCurtain: Sendable {
    /// Joins a curtain still up from a session that just ended; true when there was one.
    func adopt(_ holder: ObjectIdentifier, notify: @escaping @Sendable (CurtainStatus) -> Void) async -> Bool
    /// Raises or lowers it for this holder. Returns why it couldn't go up, or nil.
    /// `fromThisComputer`: the device is a client running on this same computer.
    func set(_ wanted: Bool, for holder: ObjectIdentifier, fromThisComputer: Bool,
             notify: @escaping @Sendable (CurtainStatus) -> Void) async -> String?
    func sessionEnded(_ holder: ObjectIdentifier) async
}

/// The computer's running apps, one list shared by every session that subscribed.
nonisolated protocol HostApps: Sendable {
    /// Calls `onChange` with the whole list now and whenever it changes, until `unsubscribe`.
    func subscribe(_ holder: ObjectIdentifier, onChange: @escaping @Sendable ([RunningApp]) -> Void) async
    func unsubscribe(_ holder: ObjectIdentifier) async
    /// The icon's PNG (about 120 px), or nil when the id is no longer known.
    func icon(_ iconID: String, pixels: Int?) async -> Data?
    func open(bundleID: String) async -> AppFocusState
    /// Activate (as a Dock click does), hide or quit the app, if it is still `bundleID`.
    func perform(_ action: AppAction, pid: Int32, bundleID: String?) async
}

extension HostApps {
    nonisolated func icon(_ iconID: String) async -> Data? { await icon(iconID, pixels: nil) }
}

/// Window options and Open can both arrive before the first stream configuration.
nonisolated struct HostAppSelection: Sendable {
    private(set) var bundleID: String?
    var launchDeadline: ContinuousClock.Instant?

    mutating func select(_ id: String?) {
        let next = id.flatMap { $0.isEmpty ? nil : $0 }
        if next != bundleID { launchDeadline = nil }
        bundleID = next
    }

    mutating func opened(_ state: AppFocusState) {
        launchDeadline = state == .launching ? .now + .seconds(3) : nil
    }
}

/// Only sent by a subscribed Mac desktop session. A new display replaces the previous one.
nonisolated struct HostFocusRequest: Sendable {
    var display: DisplayInfo
    var reportPrompts: Bool
    var forcePromptSnapshot = false
    var forceAppSnapshot = false
    var secureInput: Bool
    var bundleID: String?
    var onPrompts: @Sendable (PromptFocusSnapshot) -> Void
    var onApp: @Sendable (AppFocusSnapshot) -> Void
}

/// Fill Windows, the front app's text focus, and visible traffic-light buttons, for the sessions that asked.
nonisolated protocol HostWindowAssist: Sendable {
    func setFocus(_ request: HostFocusRequest?, for holder: ObjectIdentifier) async
    func appOpened(_ bundleID: String, state: AppFocusState, for holder: ObjectIdentifier) async
    /// This session's choices; `onTextFocus` hears focus moving into or out of a text field while
    /// it asked for that (and the current state when it starts asking).
    func set(_ options: WindowOptions, for holder: ObjectIdentifier, onTextFocus: @escaping @Sendable (Bool) -> Void) async
    /// Enables/disables visible traffic-light button reporting for a desktop session's captured display.
    func setWindowButtons(display: DisplayInfo?, enabled: Bool, for holder: ObjectIdentifier,
                          onSnapshot: @escaping @Sendable (WindowButtonsSnapshot) -> Void) async
    /// Performs a verified `AXPress` on a window button referenced by an opaque session token.
    func performWindowButtonAction(_ action: WindowButtonAction, for holder: ObjectIdentifier) async
    /// The session pressed a button at `point`, in global display coordinates (the same as
    /// Accessibility's; nil before a display is streamed): focus that moves into a text field just
    /// after counts only if the press landed on that field.
    func clicked(_ holder: ObjectIdentifier, at point: CGPoint?)
    /// The press turned into a drag, scroll or multi-touch gesture: cancel any pending click focus
    /// check so swiping over a text field doesn't reopen a closed keyboard.
    func cancelClick(_ holder: ObjectIdentifier)
    /// The session pressed a key. Clears any earlier click's hit-rect filter so a shortcut right
    /// after a click isn't rejected for landing outside the new field; when `checkFocus` is true
    /// (a modified chord, Escape or Return), re-reads focus once the app handles the key.
    func keyPressed(_ holder: ObjectIdentifier, checkFocus: Bool)
    /// The session ended: windows it filled go back where they were if nobody else wants them filled.
    func sessionEnded(_ holder: ObjectIdentifier) async
}

extension HostWindowAssist {
    nonisolated func cancelClick(_ holder: ObjectIdentifier) {}
    nonisolated func keyPressed(_ holder: ObjectIdentifier, checkFocus: Bool) {}
    nonisolated func setWindowButtons(display: DisplayInfo?, enabled: Bool, for holder: ObjectIdentifier,
                                      onSnapshot: @escaping @Sendable (WindowButtonsSnapshot) -> Void) async {}
    nonisolated func performWindowButtonAction(_ action: WindowButtonAction, for holder: ObjectIdentifier) async {}
}

/// Agents using this computer, as a session sees them: input from the device pauses them, the
/// device hears what they're doing (`agentState`) and answers their approvals (`agentControl`).
nonisolated protocol HostAgents: Sendable {
    /// Agents are on: advertise `HostCapabilities.agents`.
    var isOn: Bool { get }
    /// The person touched, clicked or typed on a device. Cheap enough for every event.
    func humanInput()
    func subscribe(_ holder: ObjectIdentifier, send: @escaping @Sendable (AgentState) -> Void) async
    func unsubscribe(_ holder: ObjectIdentifier) async
    func control(_ control: AgentControl, from device: String) async
}

/// Dictation on the computer.
nonisolated protocol DictationService: Sendable {
    /// Engines this computer can run right now, best first.
    func availableEngines() async -> [DictationEngineID]
    func transcribe(samples: Data, requested: DictationEngineID?, language: String?) async -> DictationOutcome
}

nonisolated enum DictationOutcome: Sendable {
    case text(String, engine: DictationEngineID)
    /// A message for the person dictating.
    case failed(String)
}

/// Names for tailnet peers.
nonisolated protocol PeerDirectory: Sendable {
    /// The tailnet user behind a peer address, for `Challenge.peerTailnetName`.
    func userName(ofPeer address: String) -> String?
    /// The device's own name on the tailnet, where iOS reports "iPad".
    func deviceName(ofPeer host: String) -> String?
}

/// Where a file channel saves what arrives, and how.
nonisolated struct FileDestination: Sendable {
    var directory: URL
    var configuration: FileTransferConfiguration
}

/// Paired devices and the pairing code as `SessionAdmission` consults them (`PairingAuthority`),
/// plus the names the session shows (`TrustStore` on a real host).
nonisolated protocol HostTrust: PairingAuthority {
    func name(ofFingerprint fingerprint: String) -> String?
    /// Swaps a generic "iPad" for the device's tailnet name; a name someone chose stays.
    func adoptTailnetName(_ name: String, fingerprint: String)
}

/// The session's clock, so tests can run its timers without waiting.
nonisolated protocol HostClock: Sendable {
    var now: ContinuousClock.Instant { get }
    func sleep(for duration: Duration) async throws
}

nonisolated struct SystemHostClock: HostClock {
    var now: ContinuousClock.Instant { .now }
    func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
}
