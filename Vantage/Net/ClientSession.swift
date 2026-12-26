import Foundation
import Network
import Observation
import Synchronization
import VantageCore
import os

/// This device's own identity: read from the Keychain once a launch and shared, rather than read
/// again by every session, check and sheet. It never changes while the app runs. A failed read
/// isn't kept, so the next caller tries the Keychain again.
nonisolated enum ClientIdentity {
    static let keychainService = "com.benjaminlevinson.vantage.client"
    private static let loaded = OSAllocatedUnfairLock<DeviceIdentity?>(initialState: nil)

    static var current: DeviceIdentity {
        loaded.withLock { cached in
            if let cached { return cached }
            guard let identity = try? KeychainStore(service: keychainService).loadOrCreateIdentity() else {
                return DeviceIdentity()
            }
            cached = identity
            return identity
        }
    }
}

/// Drives a client connection: TCP connect (over the local network when the computer is
/// advertising there under the key this device paired with, else over Tailscale), Ed25519
/// handshake/pairing, then the bidirectional message loop. Publishes connection state and hands
/// decoded messages to observers.
@MainActor
@Observable
final class ClientSession {
    enum State: Equatable {
        case idle
        case connecting
        case pairingRequired
        case authenticating
        case connected
        case reconnecting
        case suspended
        case failed(String)
        /// Another device took the computer's screen over. Nothing reconnects by itself, not even
        /// coming back to the app, so two devices never take it back and forth; connecting again
        /// (Use Here) takes it back on purpose.
        case handedOff(SessionHandoff)
    }

    private let log = Log(.client)
    private let identity: DeviceIdentity
    private let deviceName: String
    private let deviceModel: String

    private(set) var state: State = .idle
    private(set) var pairingError: String?
    /// Why the last attempt didn't get through, in the terms a person can act on; nil once a
    /// session is up, and before the first attempt has ended.
    private(set) var lastFailure: ConnectFailure?
    /// When attempts started failing since the last open session (or since Connect).
    private(set) var failingSince: Date?
    /// A session was open on this computer since it was chosen, so a later attempt is a
    /// reconnection rather than a first connection.
    private(set) var hasConnected = false
    /// When this attempt reached the computer and signed in, for the connecting card's steps.
    private(set) var progress = ConnectProgress()

    /// Why an attempt failed, coarse enough to say in one sentence.
    enum ConnectFailure: Equatable, Sendable {
        /// No route opened a connection in time: asleep, off, or not on the network.
        case noAnswer
        /// The computer turned the connection away: nothing listening on Casement Host's port.
        case refused
        /// A connection opened but ended before it was ready (Casement Host quit or closed it).
        case dropped
    }
    private(set) var displays: [DisplayInfo] = []
    private(set) var capabilities: HostCapabilities?
    private(set) var activeConfig: StreamConfig?
    /// The host's word on the stream's bitrate, sent whenever it moves (current hosts); nil until
    /// then, and again with each new stream.
    private(set) var streamStats: StreamStats?
    private(set) var hostName: String = ""
    private(set) var peerTailnetName: String?
    /// What the host runs: from the challenge as soon as it arrives, then from its capabilities.
    /// Nil from older hosts, which are all Macs.
    private(set) var hostPlatform: HostPlatform?
    /// What the computer is, as its host said once this device signed in (`AuthResult.hostModel`).
    private(set) var hostModel: String?
    /// The host's verified Ed25519 public key, once its challenge checked out. The session
    /// screen remembers it on the saved device (`DeviceStore.recordHostKey`), and every later
    /// connection must present the same one.
    private(set) var hostPublicKey: Data?
    /// How this device paired on this connection (a code, a link, the Apple Account); nil when it
    /// was already paired. The session screen keeps it in `ConnectionHistory` for Info.
    private(set) var pairedBy: PairingMethod?
    /// The computer's new identity, when the person chose to replace a changed one with a pairing
    /// link's (`PairingLinkInbox.remember(_:for:replacesIdentity:)`) and this connection proved it:
    /// the computer signed with the link's key and then took the link's proof (or already trusted
    /// this device). The session screen writes it over the saved key (`DeviceStore.replaceHostKey`).
    /// Never set for a link whose key or proof failed: the saved identity stays as it was.
    private(set) var replacedHostKey: Data?
    /// Why the session failed, when the connecting card can offer something better than Try Again.
    private(set) var refusal: Refusal?

    enum Refusal: Equatable, Sendable {
        /// The computer proved a key other than the saved one.
        case identityChanged
        /// Too many wrong pairing codes: pairing opens again at `until`.
        case pairingPaused(until: Date)
        /// Too many wrong pairing codes: someone at the computer must allow pairing again.
        case pairingLocked
    }
    private struct FastPathState: Sendable {
        var isHeldInBackground = false
        var awaitingResumedFrame = false
        var holdGeneration: UInt64 = 0
        var needsStreamAnswerNotification = false
        var lastRTTMillis: Double = 0
    }

    private nonisolated final class FastPathStateBox: Sendable {
        private let lock = Mutex(FastPathState())
        func withLock<R: Sendable>(_ body: (inout FastPathState) -> R) -> R { lock.withLock { body(&$0) } }
    }

    @ObservationIgnored private let fastPathState = FastPathStateBox()

    /// Latest round-trip time measured from ping/pong, stored off `@Observable` so 4 Hz pongs
    /// never invalidate SwiftUI views; `ConnectionDetails` snapshots it at 1 Hz.
    var lastRTTMillis: Double {
        fastPathState.withLock { $0.lastRTTMillis }
    }
    /// How the current connection reaches the computer; nil until one is open.
    private(set) var route: HostRoute?
    /// Where the current connection actually goes (Tailscale, a private network, …); nil until one is open.
    private(set) var path: HostRoute.PathReach?
    /// The connection is outside Tailscale: the local network, a cable or the person's own VPN.
    /// (`-VantageDemoRoutes 1` counts a DEBUG test host on loopback as Tailscale, for pictures.)
    var isOffTailnet: Bool? { path.map { $0 != .tailnet && !($0 == .loopback && ClientOptions.demoRoutes) } }
    /// The address the current connection reached, as the path resolved it (an IP for a name or a
    /// Bonjour service); nil until one is open.
    private(set) var remoteAddress: String?
    /// This connection is an input-only session: the device is the computer's trackpad and
    /// keyboard, and nothing asks for a picture.
    private(set) var isInputOnly = false
    private(set) var isWindowSession = false
    private(set) var windowChoices: WindowList?
    private(set) var selectedWindow: SharedWindow?
    private(set) var launchingApp: LaunchableApp?
    private(set) var windowLaunchNotice: String?
    private(set) var windowIcon: Data?
    /// Lazy PNG icons fetched for `windowChoices.apps` while the picker is open.
    private(set) var windowAppIcons: [String: Data] = [:]
    @ObservationIgnored private var requestedWindowIcons: Set<String> = []
    @ObservationIgnored private var pendingWindowIconIDs: [String] = []
    @ObservationIgnored private var windowIconBatchTask: Task<Void, Never>?
    private var windowFPS: Int?
    @ObservationIgnored private var windowCopyDeadline: ContinuousClock.Instant?
    var windowPaused: Bool { isWindowSession && hostStatus?.isWindowPaused == true }
    var mayControlWindow: Bool { !isWindowSession || activeConfig?.windowControl == true && !windowPaused }
    var mayResizeWindow: Bool { isWindowSession && !windowPaused && activeConfig?.windowResize == true }
    private(set) var hostStatus: HostStatus?
    /// A receipt for the current connection and input focus. Change it on the receive
    /// path so an observer coalescing two status updates cannot miss a dismissed prompt.
    private(set) var inputTargetRevision: UInt64 = 0
    /// Monotonic receipt incremented synchronously inside the `.promptFocus` receive handler
    /// whenever the frontmost prompt ID changes (including clearing to nil or A -> B -> A).
    private(set) var promptTargetRevision: UInt64 = 0
    @ObservationIgnored private var lastFrontPromptID: String?
    /// Synchronous hook fired whenever `promptTargetRevision` advances, so active password
    /// typing and pending confirmation sheets cancel immediately rather than waiting for an
    /// asynchronous observation tick.
    var onPromptTargetChange: (() -> Void)?
    /// What the host said as it closed the last connection (`HostStatus.goingAway`): quitting, or
    /// the Mac restarting, logging out or shutting down. Nil when it said nothing (a crash or a
    /// power cut looks the same), and again once a connection is open.
    private(set) var goingAway: HostGoingAway?

    private var channel: MessageChannel?
    private var device: SavedDevice?
    private var pairingCode: String?
    /// Reconnects since the last healthy connection. A connection is healthy once the host
    /// answers the stream request (status, stream config, or video) or it has lasted a while, not
    /// merely once the handshake passes: an older host whose display is asleep accepts, then
    /// drops every stream request, and resetting at the handshake retried it every 1.6 s forever.
    private(set) var reconnectAttempts = 0 {
        didSet {
            if reconnectAttempts == 0 {
                fastPathState.withLock { $0.needsStreamAnswerNotification = false }
            }
        }
    }
    /// Wait before reconnect attempt `n` (tests shorten it).
    var reconnectDelay: (Int) -> Duration = { attempt in .seconds(min(pow(1.6, Double(attempt)), 15)) }
    /// How long a connection must last before its end counts as a passing drop: the backoff starts
    /// over and the first attempt goes out after `quickReconnectDelay` (tests shorten both).
    var healthyAfter: Duration = .seconds(10)
    var quickReconnectDelay: Duration = .milliseconds(200)
    /// The least time between two reconnects a changing network may trigger (tests shorten it).
    var pathRetrySpacing: Duration = .seconds(2)
    /// How long the computer may stay silent after the network changed before the route is taken
    /// for dead (tests shorten it).
    var routeCheckLimit: Duration = .seconds(2)
    /// Reconnects in a row before giving up.
    private static let reconnectLimit = 40
    /// Waiting for the next attempt, which `reconnectAttempts` already counts; none is under way.
    private var isBetweenAttempts = false
    private var lastPathRetry: ContinuousClock.Instant?
    private var pathRetry: Task<Void, Never>?
    private var routeCheck: Task<Void, Never>?
    private var connectionTask: Task<Void, Never>?
    private var connectionID = UUID()
    /// The `connectionID` whose handshake succeeded, even before `state` flips to `.connected`
    /// (while sending `selectDisplay`, audio, and curtain requests) or while paused/held.
    private var authenticatedConnectionID: UUID?
    private var viewport = Viewport(widthPoints: 1210, heightPoints: 834, scale: 2)

    /// Called with each decoded video message (config/frame) so the renderer can consume it.
    var onVideo: ((Message) -> Void)?
    /// Inline fast-path for video messages (`.videoConfig`, `.videoFrame`, `.stillFrame`), invoked
    /// synchronously on the channel's serial receive queue without hopping to `@MainActor`. When
    /// nil, video messages fall through to `onVideo` on `@MainActor`.
    var onVideoFastPath: (@Sendable (Message) -> Void)?
    /// Where the host's pointer is and whether it shows (hosts with `cursorShapes` only).
    var onCursor: ((CursorPosition) -> Void)?
    /// The host's pointer for this view to draw itself, so it moves with the mouse at once instead
    /// of a video frame later; nil when the host draws it into the video (every Mac, older PCs).
    /// Reset to nil at each sign-in; a host with `cursorShapes` sends one when the stream starts.
    var onCursorShape: ((CursorShape?) -> Void)?
    var onClipboard: ((ClipboardPayload) -> Void)?
    var onDictationResult: ((DictationResult) -> Void)?
    var onLiveMicStatus: ((LiveMicStatus) -> Void)?
    /// Mac audio (`audioConfig`, then `audioPacket`s) for the player. Only flows after
    /// `setMacAudio(true)` on a host that offers audio.
    var onAudio: ((Message) -> Void)?
    /// Inline fast-path for audio messages (`.audioConfig`, `.audioPacket`), invoked synchronously
    /// on the channel's serial receive queue. When nil, audio falls through to `onAudio` on
    /// `@MainActor`.
    var onAudioFastPath: (@Sendable (Message) -> Void)?
    /// The Apps rail and text focus (`appList`, `appIcon`, `textFocus`). Only flows after the
    /// device subscribed or asked (`appCommand`, `windowOptions`).
    var onApps: ((Message) -> Void)?
    /// What agents on the computer are doing (`agentState`). Only flows from a host that offers agents.
    var onAgents: ((AgentState) -> Void)?
    /// Agents use the computer (`HostCapabilities.agents`); never send `agentControl` otherwise.
    var hostOffersAgents: Bool { capabilities?.agents == true }
    /// The host lists its apps (`HostCapabilities.apps`); never send `appCommand` otherwise.
    var hostOffersApps: Bool { capabilities?.apps == true }
    /// The host fills windows, reports text focus, controls cursor visibility, reports window
    /// traffic-light buttons, reports permission prompts, or supports App Mode.
    var hostOffersWindowOptions: Bool {
        capabilities?.windowFill == true || capabilities?.textFocus == true
            || capabilities?.cursorVisibility == true || capabilities?.windowButtons == true
            || capabilities?.promptFocus == true || capabilities?.appMode == true
    }
    var hostOffersPromptFocus: Bool { capabilities?.promptFocus == true }
    var hostOffersAppMode: Bool { capabilities?.appMode == true }

    /// Host transcription engines; nil for hosts that predate dictation (never send them its kinds).
    var dictationEngines: [DictationEngineID]? { capabilities?.dictationEngines }
    /// The host accepts live microphone passthrough on desktop Mac sessions.
    var hostOffersLiveMic: Bool { capabilities?.liveMic == true }
    /// The host can stream its audio. False for hosts that predate it: never send them `audioRequest`.
    var hostOffersAudio: Bool { capabilities?.audio == true }
    /// Whether this session wants the Mac's audio. Survives reconnects: every new connection asks
    /// again once the host has said it can.
    private(set) var wantsMacAudio = false

    /// This Mac's files and the channel that moves them. The session screen hands over the Mac's
    /// shared one (`FileTransferCenter`, see `useFileLink`) so transfers carry on after it closes;
    /// until then, and in tests, it's one of the session's own.
    private(set) var fileLink: FileLink
    /// Files to and from the Mac.
    var files: FileTransferController { fileLink.files }
    /// The host can take a file channel. False for hosts that predate file transfer.
    var hostOffersFiles: Bool { capabilities?.fileTransfer == true }
    /// The host said Windows drops its input to apps running as administrator (it isn't elevated).
    /// False for Macs and hosts that don't say.
    var hostBlocksAdminApps: Bool { capabilities?.canControlAdminApps == false }

    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    init(identity: DeviceIdentity? = nil, files: FileTransferController? = nil) {
        let identity = identity ?? ClientIdentity.current
        self.identity = identity
        self.deviceName = ClientSession.localDeviceName
        self.deviceModel = ClientSession.hardwareModel()
        self.fileLink = FileLink(files: files ?? FileTransferController(), identity: identity,
                                 clientName: deviceName, clientModel: deviceModel)
        for name in DisplayFrameRate.changeNotifications {
            let observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.frameRateMayHaveChanged() }
            }
            observers.append(observer)
        }
        NetworkPathWatch.start()
        observers.append(NotificationCenter.default.addObserver(forName: NetworkPathWatch.changed, object: nil, queue: .main) { [weak self] note in
            let isUsable = note.userInfo?[NetworkPathWatch.usableKey] as? Bool ?? false
            MainActor.assumeIsolated { self?.networkPathChanged(isUsable: isUsable) }
        })
    }

    isolated deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
    }

    /// Moves files to `link` (the Mac's shared one) before connecting.
    func useFileLink(_ link: FileLink) {
        guard link !== fileLink else { return }
        fileLink.screenDidEnd(ObjectIdentifier(self))
        fileLink = link
    }

    private func adopt(_ link: FileLink) {
        // An older Mac's file channel dropping mid-session takes the session with it, so both
        // come back together.
        link.onLegacyChannelLost = { [weak self] in
            guard let channel = self?.channel else { return }
            Task { await channel.close() }
        }
    }

    /// What the Mac shows for this device ("iPad" on iOS, which hides the user's device name;
    /// the computer name from Sharing settings on a Mac).
    static var localDeviceName: String {
        #if DEBUG
        // `-VantageDeviceName <name>`: what the Mac shows for this device. A simulator gives its own
        // name ("Casement Dec iPad") where a real iPad gives "iPad" (update-log pictures).
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "-VantageDeviceName"), index + 1 < args.count { return args[index + 1] }
        #endif
        #if canImport(UIKit)
        return UIDevice.current.name
        #elseif os(macOS)
        return MacComputer.name
        #else
        return "iPad"
        #endif
    }

    var fingerprint: String { identity.fingerprint }

    func connect(to device: SavedDevice, viewport: Viewport, pairingCode: String? = nil, inputOnly: Bool? = nil,
                 window: Bool? = nil) {
        if self.device?.id != device.id { hasConnected = false }
        disconnect()
        if let window { isWindowSession = window }
        if let inputOnly { isInputOnly = inputOnly && !isWindowSession }
        pairingError = nil
        lastFailure = nil
        failingSince = nil
        refusal = nil
        replacedHostKey = nil
        self.device = device
        fileLink.update(device)
        log.notice("connecting to \(device.name, privacy: .private(mask: .hash)) (\(String(describing: device.platform), privacy: .public), \(ReportRedactor.addressKind(device.host), privacy: .public)\(self.isInputOnly ? ", trackpad and keyboard only" : "", privacy: .public))")
        do {
            let address = try ConnectionAddress(host: device.host, port: String(device.port))
            self.device?.host = address.host
            self.device?.port = address.port
        } catch {
            log.error("can't connect: the saved address doesn't work: \(error)")
            state = .failed(error.localizedDescription)
            return
        }
        self.viewport = viewport
        self.pairingCode = pairingCode
        reconnectAttempts = 0
        let id = connectionID
        state = .connecting
        connectionTask = Task { await self.runConnection(id: id) }
    }

    /// Retries immediately when returning to the foreground after a failure.
    func retryNow() {
        guard let device else { return }
        switch state {
        case .failed, .suspended, .reconnecting:
            connect(to: device, viewport: viewport, pairingCode: pairingCode, inputOnly: isInputOnly)
        default: break
        }
    }

    // MARK: A changing network

    /// This device's network changed (`NetworkPathWatch`). A session waiting to reconnect tries at
    /// once; a connected one checks that its route still carries anything. The connection is never
    /// dropped for the change alone: Tailscale often carries it across without a gap.
    func networkPathChanged(isUsable: Bool) {
        routeCheck?.cancel()
        routeCheck = nil
        guard isUsable else {
            pathRetry?.cancel()
            pathRetry = nil
            return
        }
        switch state {
        case .connected where !isHeldInBackground: checkRoute()
        default: retryAfterPathChange()
        }
    }

    /// Waiting to reconnect, or trying on a route the change may have replaced. Not a first
    /// connection, and not one that already reached the computer (`.authenticating`).
    private var isRetryableOnPathChange: Bool {
        state == .reconnecting || state == .connecting && hasConnected
    }

    /// At most one reconnect per `pathRetrySpacing`, so a flapping network can't spin. A change
    /// inside that time is answered when it ends: Wi-Fi comes up a moment before Tailscale does,
    /// and only the second change makes the computer reachable.
    private func retryAfterPathChange() {
        guard isRetryableOnPathChange, pathRetry == nil else { return }
        let wait = lastPathRetry.map { pathRetrySpacing - $0.duration(to: .now) } ?? .zero
        guard wait > .zero else { return reconnectForPathChange() }
        pathRetry = Task { [weak self] in
            do { try await Task.sleep(for: wait) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.pathRetry = nil
            self.reconnectForPathChange()
        }
    }

    private func reconnectForPathChange() {
        guard isRetryableOnPathChange, let device else { return }
        // Nobody asked for this one, so the count goes on, and an attempt cut short is spent: a
        // flapping network reaches the limit too. The last attempt is left to run its course.
        let attempts = isBetweenAttempts ? reconnectAttempts : reconnectAttempts + 1
        guard attempts <= Self.reconnectLimit else { return }
        lastPathRetry = .now
        log.info("the network changed; reconnecting now")
        connect(to: device, viewport: viewport, pairingCode: pairingCode, inputOnly: isInputOnly)
        reconnectAttempts = attempts
    }

    /// Pings the computer and lets go of the connection when nothing at all comes back, instead of
    /// waiting about 11 s for TCP to notice. Any byte counts, so a large keyframe still arriving
    /// over a slow link isn't taken for silence.
    private func checkRoute() {
        guard let channel else { return }
        let generation = holdGeneration
        routeCheck = Task { [weak self, limit = routeCheckLimit] in
            // What was already on its way when the route changed lands first and proves nothing.
            do { try await Task.sleep(for: limit / 8) } catch { return }
            let received = channel.receivedByteCount
            self?.ping()
            // A computer changing its display may answer nothing until that is done.
            for _ in 0 ..< 5 {
                do { try await Task.sleep(for: limit) } catch { return }
                guard let self, self.channel === channel, self.holdGeneration == generation, self.state == .connected,
                      !self.isHeldInBackground, channel.receivedByteCount == received else { return }
                if !self.isStreamSettingUp { break }
            }
            guard let self else { return }
            self.log.notice("nothing from the computer since the network changed; reconnecting")
            await channel.close()
        }
    }

    /// The computer was asked for a stream and hasn't said anything about it yet.
    private var isStreamSettingUp: Bool {
        fitRequestedViewport != nil || lastRequest != nil && activeConfig == nil && hostStatus == nil
    }

    /// Release capture and held input while backgrounded; preserve the user's session intent.
    /// The socket is cancelled at once: the app may be suspended before an awaited close runs.
    func suspendForBackground() {
        switch state {
        case .connecting, .authenticating, .connected, .reconnecting:
            channel?.cancelNow()
            log.info("leaving for the background: connection let go (was \(String(describing: self.state), privacy: .public))")
            disconnect()
            state = .suspended
        default: break // Keep a pairing prompt or explicit error intact.
        }
    }

    // MARK: Away for a moment

    /// The app went to the background and kept this connection (Settings → Connection → Stay
    /// Connected After Leaving): the state stays `connected`, so nothing on screen changes, and
    /// the host is asked to hold the stream. Ended by `resumeFromHold` (back in time) or
    /// `suspendForBackground` (the time ran out).
    private(set) var isHeldInBackground = false {
        didSet {
            fastPathState.withLock { $0.isHeldInBackground = isHeldInBackground }
        }
    }
    /// The host holds video and sound on request (`streamPause`). False for older hosts and a PC.
    var hostOffersStreamPause: Bool { capabilities?.streamPause == true }
    /// Since the resume, no frame has come yet; checked by `watchForResumedPicture`.
    private var awaitingResumedFrame = false {
        didSet {
            fastPathState.withLock { $0.awaitingResumedFrame = awaitingResumedFrame }
        }
    }
    /// Monotonic generation bumped on every hold/resume/disconnect transition so a delayed fast-path
    /// completion from an earlier resume cannot clear a newer `watchForResumedPicture()`.
    @ObservationIgnored private var holdGeneration: UInt64 = 0
    private var resumedPictureCheck: Task<Void, Never>?
    /// How long the picture may stay as it was left after a resume before the connection is
    /// taken for dead and made again (tests shorten it).
    var resumedPictureLimit: Duration = .seconds(4)

    /// Keeps the connection while the app is away. A host that offers it holds the stream (no
    /// video or sound); an older one keeps sending, and what arrives is dropped here, with its
    /// sound turned off meanwhile. Keys and buttons held on the computer are let go. Returns false
    /// when there's no connected session to keep (the caller suspends as before).
    func holdForBackground() -> Bool {
        guard state == .connected, !isHeldInBackground else { return false }
        holdGeneration &+= 1
        let generation = holdGeneration
        isHeldInBackground = true
        if isWindowSession {
            inputTargetRevision &+= 1
            windowCopyDeadline = nil
        }
        resumedPictureCheck?.cancel()
        resumedPictureCheck = nil
        awaitingResumedFrame = false
        fastPathState.withLock { s in
            s.isHeldInBackground = true
            s.awaitingResumedFrame = false
            s.holdGeneration = generation
        }
        if !isInputOnly, !isWindowSession || selectedWindow != nil {
            if hostOffersStreamPause {
                send(.streamPause(StreamPause(paused: true)))
            } else if wantsMacAudio, hostOffersAudio {
                send(.audioRequest(AudioRequest(enabled: false)))
            }
        }
        send(.hostCommand(HostCommandMessage(command: .releaseAllInput)))
        log.info("away: holding the connection (host pauses: \(self.hostOffersStreamPause, privacy: .public))")
        return true
    }

    /// Back before the time ran out: the stream picks up where it was, with a keyframe at once and
    /// no new handshake. The last picture stays until that keyframe lands; if none comes within
    /// `resumedPictureLimit` (and the host hasn't said its display is asleep), the connection is
    /// made again. Returns false when there was nothing held (the caller reconnects as before).
    @discardableResult
    func resumeFromHold() -> Bool {
        guard isHeldInBackground else { return false }
        holdGeneration &+= 1
        let generation = holdGeneration
        isHeldInBackground = false
        guard state == .connected else {
            fastPathState.withLock { s in
                s.isHeldInBackground = false
                s.awaitingResumedFrame = false
                s.holdGeneration = generation
            }
            return false
        }
        log.info("back: resuming the held connection")
        guard !isInputOnly, !isWindowSession || selectedWindow != nil else {
            fastPathState.withLock { s in
                s.isHeldInBackground = false
                s.awaitingResumedFrame = false
                s.holdGeneration = generation
            }
            return true
        }
        // Arm the resumed-picture watch and publish `awaitingResumedFrame` + `holdGeneration`
        // before sending `streamPause(false)` / `requestKeyframe` so an immediate keyframe on
        // the receive fast path cannot arrive before the watch is armed.
        watchForResumedPicture(generation: generation)
        if hostOffersStreamPause {
            send(.streamPause(StreamPause(paused: false)))
        } else {
            send(.requestKeyframe)
            if wantsMacAudio, hostOffersAudio { send(.audioRequest(AudioRequest(enabled: true))) }
        }
        // The view may have changed shape meanwhile (the app switcher's snapshots rotate it), and
        // Low Power Mode may have come or gone.
        requestLatestFitIfNeeded()
        frameRateMayHaveChanged()
        return true
    }

    private func watchForResumedPicture(generation: UInt64) {
        awaitingResumedFrame = true
        fastPathState.withLock { s in
            s.isHeldInBackground = false
            s.awaitingResumedFrame = true
            s.holdGeneration = generation
        }
        resumedPictureCheck?.cancel()
        let id = connectionID
        resumedPictureCheck = Task { [weak self, limit = resumedPictureLimit] in
            do { try await Task.sleep(for: limit) } catch { return }
            guard let self, self.connectionID == id, self.holdGeneration == generation,
                  self.awaitingResumedFrame, self.state == .connected else { return }
            self.awaitingResumedFrame = false
            // A sleeping display or a missing picture is already explained on screen.
            guard !self.isDisplayAsleep, !self.isScreenUnavailable, let device = self.device else { return }
            self.log.info("no picture since resuming; connecting again")
            self.connect(to: device, viewport: self.viewport, pairingCode: self.pairingCode, inputOnly: self.isInputOnly)
        }
    }

    /// Lets go of the connection. `endingSession`: the screen is closing for good, so the host
    /// hears `disconnect` first and puts a fitted PC display back (or removes a Mac's virtual
    /// display) at once, instead of holding it for a reconnect (a dropped connection, or the app
    /// going to the background).
    func disconnect(endingSession: Bool = false) {
        let oldChannel = channel
        let saysGoodbye = endingSession && authenticatedConnectionID == connectionID && oldChannel != nil
        if saysGoodbye {
            // Claim graceful shutdown synchronously before cancelling `connectionTask` so no
            // task-cancellation cleanup path can race in and cancel the socket early.
            _ = oldChannel?.beginGracefulClose()
        }
        authenticatedConnectionID = nil
        connectionID = UUID()
        pathRetry?.cancel()
        pathRetry = nil
        routeCheck?.cancel()
        routeCheck = nil
        connectionTask?.cancel()
        connectionTask = nil
        isBetweenAttempts = false
        holdGeneration &+= 1
        let generation = holdGeneration
        isHeldInBackground = false
        awaitingResumedFrame = false
        fastPathState.withLock { s in
            s.isHeldInBackground = false
            s.awaitingResumedFrame = false
            s.holdGeneration = generation
        }
        resumedPictureCheck?.cancel()
        resumedPictureCheck = nil
        fileLink.screenDidEnd(ObjectIdentifier(self)) // files keep moving on a Mac that allows it
        channel = nil
        oldChannel?.setFastPathHandler(nil)
        state = .idle
        clearWindow()
        recordPromptFocus(nil)
        activeConfig = nil
        hostStatus = nil
        stopAwaitingFittedStream()
        route = nil
        path = nil
        Task {
            if saysGoodbye {
                await oldChannel?.sendAndClose(.disconnect(DisconnectMessage(reason: "closed")))
            } else {
                await oldChannel?.close()
            }
        }
    }

    // MARK: Sending

    func send(_ message: Message) {
        if isWindowSession {
            switch message {
            case .pointerEvent, .scrollEvent, .keyEvent, .textInput, .clipboard:
                guard mayControlWindow, !isHeldInBackground else { return }
                if case .keyEvent(let key) = message, key.isDown, !key.isRepeat,
                   (key.keyCode == 0x08 || key.keyCode == 0x07),
                   key.modifiers.intersection([.command, .control, .option, .shift]) == .command {
                    // Only the window asked to Copy or Cut can replace this device's clipboard.
                    windowCopyDeadline = .now + .seconds(3)
                }
            case .hostCommand(let command) where command.command == .releaseAllInput: break
            case .requestKeyframe, .streamPause, .windowOptions, .qualityFeedback, .audioRequest:
                guard selectedWindow != nil else { return }
            case .windowRequest, .ping: break
            default: return
            }
        }
        channel?.sendDetached(message)
    }

    /// Sends a live microphone audio packet and waits for `.contentProcessed` network completion
    /// so `LiveMicController` applies real backpressure to its bounded uplink queue.
    func sendLiveMicAudio(_ message: Message) async -> Bool {
        guard !isWindowSession, !isHeldInBackground, state == .connected, let channel else { return false }
        do {
            try await channel.send(message)
            return true
        } catch {
            return false
        }
    }

    private func clearWindow() {
        windowChoices = nil
        selectedWindow = nil
        launchingApp = nil
        windowLaunchNotice = nil
        windowIcon = nil
        windowAppIcons.removeAll()
        requestedWindowIcons.removeAll()
        pendingWindowIconIDs.removeAll()
        windowIconBatchTask?.cancel()
        windowIconBatchTask = nil
        windowFPS = nil
        windowCopyDeadline = nil
    }

    func refreshWindows() {
        guard isWindowSession, state == .connected, selectedWindow == nil, launchingApp == nil else { return }
        windowChoices = nil
        windowLaunchNotice = nil
        windowAppIcons.removeAll()
        requestedWindowIcons.removeAll()
        pendingWindowIconIDs.removeAll()
        windowIconBatchTask?.cancel()
        windowIconBatchTask = nil
        send(.windowRequest(WindowRequest()))
    }

    func chooseWindow(_ choice: SharedWindow) {
        guard isWindowSession, state == .connected, selectedWindow == nil, launchingApp == nil,
              let windowChoices, windowChoices.windows.contains(choice) else { return }
        windowIconBatchTask?.cancel()
        windowIconBatchTask = nil
        pendingWindowIconIDs.removeAll()
        windowLaunchNotice = nil
        selectedWindow = choice
        windowIcon = windowChoices.icons[choice.iconID]
        self.windowChoices = nil
        windowAppIcons.removeAll()
        requestedWindowIcons.removeAll()
        requestWindow()
        if wantsMacAudio, hostOffersAudio { send(.audioRequest(AudioRequest(enabled: true))) }
    }

    func launchApp(_ app: LaunchableApp) {
        guard isWindowSession, state == .connected, selectedWindow == nil, launchingApp == nil,
              let windowChoices, windowChoices.apps?.contains(app) == true else { return }
        windowIconBatchTask?.cancel()
        windowIconBatchTask = nil
        pendingWindowIconIDs.removeAll()
        launchingApp = app
        windowLaunchNotice = nil
        windowIcon = windowChoices.icons[app.iconID] ?? windowAppIcons[app.iconID]
        let fps = min(120, max(1, DisplayFrameRate.current()))
        windowFPS = fps
        send(.windowRequest(WindowRequest(quality: wantsQuality, targetFPS: fps,
                                          preferredCodec: device?.preferredCodec, launchAppID: app.id)))
    }

    /// Requests an icon for a `LaunchableApp` in the current picker list, coalescing visible rows
    /// into small batches so scrolling doesn't flood the connection.
    func requestWindowIcon(_ iconID: String) {
        guard isWindowSession, state == .connected, selectedWindow == nil, launchingApp == nil,
              windowChoices?.icons[iconID] == nil, windowAppIcons[iconID] == nil,
              requestedWindowIcons.insert(iconID).inserted else { return }
        pendingWindowIconIDs.append(iconID)
        guard windowIconBatchTask == nil else { return }
        windowIconBatchTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.flushPendingWindowIcons()
        }
    }

    private func flushPendingWindowIcons() {
        windowIconBatchTask = nil
        guard isWindowSession, state == .connected, selectedWindow == nil, launchingApp == nil,
              !pendingWindowIconIDs.isEmpty else {
            pendingWindowIconIDs.removeAll()
            return
        }
        let batch = Array(pendingWindowIconIDs.prefix(24))
        pendingWindowIconIDs.removeFirst(batch.count)
        send(.windowRequest(WindowRequest(iconIDs: batch)))
        if !pendingWindowIconIDs.isEmpty {
            windowIconBatchTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.flushPendingWindowIcons()
            }
        }
    }

    func bringWindowForward() {
        guard windowPaused, let selectedWindow, state == .connected, !isHeldInBackground else { return }
        send(.windowRequest(WindowRequest(id: selectedWindow.id, bringForward: true)))
    }

    func resizeWindow(to size: Viewport) {
        guard mayResizeWindow else { return }
        requestWindow(size)
    }

    private func requestWindow(_ size: Viewport? = nil) {
        guard state == .connected, !isHeldInBackground, let selectedWindow else { return }
        let fps = min(120, max(1, DisplayFrameRate.current()))
        windowFPS = fps
        send(.windowRequest(WindowRequest(id: selectedWindow.id, resize: size, quality: wantsQuality, targetFPS: fps,
                                          preferredCodec: device?.preferredCodec)))
    }

    /// "100.64.0.7" or "fd7a:115c:a1e0::7" from a resolved endpoint, without the port or an
    /// interface suffix.
    nonisolated static func address(of endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let address): return "\(address)".components(separatedBy: "%").first
        case .ipv6(let address): return "\(address)".components(separatedBy: "%").first
        case .name(let name, _): return name
        @unknown default: return nil
        }
    }

    /// The session view changed size: an iPhone Duo folding or unfolding, a rotation, Split View,
    /// a resized window. Reconnects use the new size, and a host that is fitting its display to
    /// this view is asked for one in the new shape, so the picture fills the screen again instead
    /// of keeping the old one's shape inside black bars. A host streaming its fixed display has
    /// its own shape whatever this view's is, so nothing is sent for it.
    func updateViewport(_ viewport: Viewport) {
        guard viewport.widthPoints > 0, viewport.heightPoints > 0, viewport.scale > 0,
              viewport != self.viewport else { return }
        self.viewport = viewport
        requestLatestFitIfNeeded()
    }

    /// Keep one resize in flight while a display mode changes. A fold or a rapid live
    /// resize only needs the last shape once the host answers the previous request.
    private func requestLatestFitIfNeeded() {
        guard !isWindowSession, state == .connected, !isInputOnly, !isHeldInBackground, wantsFitDisplay, hostOffersDisplayFitting,
              fitRequestedViewport == nil, case .fitViewport(let asked)? = lastRequest?.selection,
              asked != viewport else { return }
        awaitFittedStream(for: viewport, holdPicture: false)
        sendStreamRequest(useVirtualDisplay: true)
    }

    /// The stream this session asks for: the current view, quality and codec.
    private func streamRequest(useVirtualDisplay: Bool) -> SelectDisplay {
        SelectDisplay(selection: .fitViewport(viewport), targetFPS: DisplayFrameRate.current(), quality: wantsQuality,
                      preferredCodec: device?.preferredCodec, useVirtualDisplay: useVirtualDisplay)
    }

    private func sendStreamRequest(useVirtualDisplay: Bool) {
        let request = streamRequest(useVirtualDisplay: useVirtualDisplay)
        lastRequest = request
        send(.selectDisplay(request))
    }

    /// Low Power Mode or the device's temperature changed what its screen shows: the running
    /// stream is asked for again at the new rate (the host restarts it), so a phone held to 60 Hz
    /// isn't sent 120 fps, and gets 120 back once it can show them.
    private func frameRateMayHaveChanged() {
        let fps = DisplayFrameRate.current()
        if isWindowSession {
            if min(120, fps) != windowFPS { requestWindow() }
            return
        }
        guard state == .connected, !isHeldInBackground, !isAwaitingFittedStream, var request = lastRequest, request.targetFPS != fps else { return }
        log.info("asking for \(fps) fps (was \(request.targetFPS))")
        request.targetFPS = fps
        lastRequest = request
        send(.selectDisplay(request))
    }

    /// The last stream request sent on this connection; a quality change resends it as it was,
    /// so the host can tell nothing else changed and keep the stream running.
    private var lastRequest: SelectDisplay?
    /// The quality this session asks for. Survives reconnects, like `wantsFitDisplay`; nil falls
    /// back to the saved device's choice.
    private var qualityOverride: QualityPreset?
    var wantsQuality: QualityPreset { qualityOverride ?? device?.quality ?? .auto }

    /// Fluid, Balanced or Sharp Text for this session (and every reconnect), applied to the
    /// running stream at once.
    func setQuality(_ preset: QualityPreset) {
        let changed = wantsQuality != preset
        qualityOverride = preset
        if isWindowSession {
            if changed { requestWindow() }
            return
        }
        guard changed, state == .connected, var request = lastRequest else { return }
        request.quality = preset
        lastRequest = request
        send(.selectDisplay(request))
    }

    /// True from a fitted stream request at the start of a connection until the host answers it
    /// (`streamConfig`): the screen holds back the picture until then, so it opens on the fitted
    /// display instead of showing it change shape. A view that changed shape meanwhile (a window
    /// settling, a rotation) is asked for once more first. Later refits keep the current picture
    /// until the new one comes.
    private(set) var isAwaitingFittedStream = false
    /// A fitted request went out before the first picture: frames before it don't count.
    var onFitRequested: ((String) -> Void)?
    private var fitRequestedViewport: Viewport?
    private var fitWaitLimit: Task<Void, Never>?

    private func awaitFittedStream(for viewport: Viewport, holdPicture: Bool = true, reason: String = "refit") {
        isAwaitingFittedStream = holdPicture
        fitRequestedViewport = viewport
        if holdPicture { onFitRequested?(reason) }
        limitFitWait(holdPicture: holdPicture)
    }

    /// Starts the time the host has to answer a fitted request, from now.
    private func limitFitWait(holdPicture: Bool) {
        fitWaitLimit?.cancel()
        let id = connectionID
        // A host that never answers (an older one, a capture that won't start) still gets its
        // picture shown once it has one.
        fitWaitLimit = Task { [weak self] in
            // A Mac virtual display swap on rotation can take ~2-3 s; give refits enough headroom
            // so a live rotation never times out and triggers a duplicate virtual display rebuild.
            do { try await Task.sleep(for: holdPicture ? .seconds(8) : .seconds(5)) } catch { return }
            guard let self, self.connectionID == id else { return }
            self.stopAwaitingFittedStream()
            // A rotated viewport might otherwise be forgotten if the old request never answered.
            self.requestLatestFitIfNeeded()
            self.frameRateMayHaveChanged()
        }
    }

    private func stopAwaitingFittedStream() {
        isAwaitingFittedStream = false
        fitRequestedViewport = nil
        fitWaitLimit?.cancel()
        fitWaitLimit = nil
    }

    /// The host answered the fitted request: ask again if the view has changed shape since, else
    /// let the picture show.
    private func fittedStreamAnswered() {
        if wantsFitDisplay, hostOffersDisplayFitting, !isHeldInBackground, viewport != fitRequestedViewport {
            awaitFittedStream(for: viewport, holdPicture: isAwaitingFittedStream, reason: "refit")
            sendStreamRequest(useVirtualDisplay: true)
        } else {
            stopAwaitingFittedStream()
            frameRateMayHaveChanged()
        }
    }

    /// The host can fit its display to this device's screen (a virtual display on a Mac, mode and
    /// scale fitting on a PC).
    var hostOffersDisplayFitting: Bool { capabilities?.canManageVirtualDisplay == true }
    /// Whether this session wants the host's display fitted to this view. Survives reconnects,
    /// like `wantsMacAudio` and `wantsCurtain`; nil falls back to the saved device, read for the
    /// platform the host said it runs (from its challenge, before the first stream request), so
    /// a PC added by hand and never connected before still opens fitted.
    private var fitDisplayOverride: Bool?
    var wantsFitDisplay: Bool {
        fitDisplayOverride ?? device.map { $0.fitsDisplay(on: hostPlatform ?? $0.platform) } ?? false
    }

    /// Turns display fitting on or off for this session (and every reconnect); nil follows the
    /// saved device's default for the host's platform. On a live session whose host supports it,
    /// a change asks the host to fit to the current viewport or put its own display back right away.
    func setFitDisplay(_ choice: Bool?) {
        let before = wantsFitDisplay
        fitDisplayOverride = choice
        let enabled = wantsFitDisplay
        let changed = before != enabled
        if !enabled { stopAwaitingFittedStream() }
        guard changed, state == .connected, !isInputOnly, hostOffersDisplayFitting else { return }
        sendStreamRequest(useVirtualDisplay: enabled)
        // On a Mac host, switch capture back to the main display first, then disconnect the now-
        // unused virtual display so capture isn't yanked out from under itself. A PC restores its
        // display mode and scale on `selectDisplay(useVirtualDisplay: false)` alone.
        if !enabled, hostPlatform != .windows {
            send(.hostCommand(HostCommandMessage(command: .restoreDisplays)))
        }
    }

    func selectDisplay(_ selection: DisplaySelection, targetFPS: Int, quality: QualityPreset) {
        let codec = device?.preferredCodec
        send(.selectDisplay(SelectDisplay(selection: selection, targetFPS: targetFPS, quality: quality, preferredCodec: codec)))
    }

    /// Turns the Mac's audio on or off for this session (and every reconnect). Sends nothing to a
    /// host that doesn't offer audio.
    func setMacAudio(_ enabled: Bool) {
        let changed = wantsMacAudio != enabled
        wantsMacAudio = enabled
        guard changed || enabled, state == .connected, hostOffersAudio else { return }
        send(.audioRequest(AudioRequest(enabled: enabled)))
    }

    /// The host can black out its own screen. False for hosts that predate it: never send them
    /// `curtainRequest`.
    var hostOffersCurtain: Bool { capabilities?.curtain == true }
    /// Whether this session wants the curtain. Survives reconnects, like `wantsMacAudio`.
    private(set) var wantsCurtain = false
    /// What the host last said about the curtain; nil until it has answered this connection.
    private(set) var curtainStatus: CurtainStatus?

    /// Raises or lowers the curtain for this session (and every reconnect). Sends nothing to a
    /// host that doesn't offer it, and nothing while it's already as asked.
    func setCurtain(_ enabled: Bool) {
        let changed = wantsCurtain != enabled
        wantsCurtain = enabled
        guard changed || enabled, state == .connected, hostOffersCurtain else { return }
        send(.curtainRequest(CurtainRequest(enabled: enabled)))
    }

    /// The Mac says its display is asleep (hosts that predate this never say so).
    var isDisplayAsleep: Bool { state == .connected && hostStatus?.isDisplayAsleep == true }

    /// The Mac's display is awake but the host has had no picture of it for a few seconds.
    var isScreenUnavailable: Bool {
        state == .connected && hostStatus?.isScreenUnavailable == true && hostStatus?.isDisplayAsleep != true
    }

    /// Asks the Mac to turn its display on (and, while the picture is missing, to try capture
    /// again). Any input would wake it too; this is the explicit button.
    func wakeDisplay() {
        send(.hostCommand(HostCommandMessage(command: .wakeDisplay)))
    }

    func sendFeedback(_ feedback: QualityFeedback) {
        send(.qualityFeedback(feedback))
    }

    func ping() {
        send(.ping(Ping(sentAtNanos: DispatchTime.now().uptimeNanoseconds)))
    }

    // MARK: Connection lifecycle

    private func runConnection(id: UUID) async {
        guard let device else { return }
        while !Task.isCancelled, connectionID == id {
            var connectedAt: ContinuousClock.Instant?
            authenticatedConnectionID = nil
            progress = ConnectProgress(started: .now)
            state = reconnectAttempts == 0 ? .connecting : .reconnecting
            clearWindow()
            activeConfig = nil
            hostStatus = nil
            lastRequest = nil
            stopAwaitingFittedStream()
            guard let port = NWEndpoint.Port(rawValue: device.port) else {
                state = .failed("Invalid port")
                return
            }
            var remaining = HostRoute.candidates(for: device, port: port)
            var channel: MessageChannel?
            var timeout: Task<Void, Never>?
            do {
                // The local service, then the private address, then Tailscale, each started if the
                // one before hasn't connected in a moment (`HostRoute.connectFirst`); a handshake
                // that goes wrong on any but the last (gone a moment ago, Local and VPN Connections
                // off on the computer, a device that can't prove the key) falls through to the next.
                var opened: (authenticated: Bool, fileToken: Data?, keys: SessionKeys?, selected: SelectDisplay?)?
                // A computer that proved another identity on any route: a fact about the computer,
                // not the route. The other routes are still tried (a private address may now lead
                // to another machine while Tailscale reaches the right one), but if none gets
                // through, this is what the person hears: the identity-changed card, no retries.
                var identityChanged: ProtocolErrorMessage?
                while opened == nil, !remaining.isEmpty {
                    var refused = false
                    guard let (index, connected) = await HostRoute.connectFirst(remaining, label: "vantage.client.session",
                                                                                maxBufferedMessages: 128, refused: &refused) else {
                        if let identityChanged { throw identityChanged }
                        // Logged, so no name: "refused" is what `failure(of:)` looks for.
                        throw ChannelError.connectionFailed(refused ? "the computer refused the connection" : "no route to the computer answered")
                    }
                    let candidate = remaining[index]
                    channel = connected
                    self.channel = connected
                    guard connectionID == id, !Task.isCancelled else { await connected.close(); return }
                    if progress.reached == nil { progress.reached = .now }
                    // Also bound the handshake: an accepted socket need not send a challenge, but give
                    // an already-connected host enough time to hand off a prior session or wake its display.
                    let handshakeLimit = candidate.handshakeTimeout
                    log.info("trying the \(candidate.description, privacy: .public) route (\(ReportRedactor.addressKind("\(candidate.endpoint)"), privacy: .public), \(index + 1) of \(remaining.count), attempt \(self.reconnectAttempts + 1), timeout \(handshakeLimit.components.seconds) s)")
                    timeout = Task {
                        do { try await Task.sleep(for: handshakeLimit) } catch { return }
                        await connected.close()
                    }
                    do {
                        opened = try await handshake(channel: connected, viewport: viewport, id: id, route: candidate)
                        route = candidate
                        log.info("handshake done over the \(candidate.description, privacy: .public) route: \(opened?.authenticated == true ? "signed in" : "waiting for a pairing code", privacy: .public), \(opened?.keys != nil ? "encrypted by Casement" : "Tailscale's encryption", privacy: .public)")
                    } catch {
                        if let refusal = error as? ProtocolErrorMessage, refusal.code == Self.identityChangedCode { identityChanged = refusal }
                        guard index + 1 < remaining.count, connectionID == id, !Task.isCancelled else {
                            // The last route went wrong without a refusal of its own.
                            if let identityChanged, !(error is ProtocolErrorMessage) { throw identityChanged }
                            throw error
                        }
                        timeout?.cancel()
                        await connected.close()
                        let routeName = candidate.description
                        log.info("\(routeName, privacy: .public) route didn't work (\(Self.loggable(error), privacy: .public)); trying the next")
                        remaining.removeFirst(index + 1)
                    }
                }
                guard let channel else { throw ClientHandshakeError.badHandshake }
                guard let opened else { throw ClientHandshakeError.badHandshake }
                let (authenticated, fileToken, keys, selected) = opened
                timeout?.cancel()
                guard connectionID == id, !Task.isCancelled else {
                    await channel.close(); return
                }
                guard authenticated else {
                    await channel.close()
                    self.channel = nil
                    return // Leave the pairing prompt visible until the user submits a code.
                }
                authenticatedConnectionID = id
                curtainStatus = nil
                if selected == nil { installFastPath(on: channel, connectionID: id) }
                if isWindowSession {
                    guard capabilities?.windowSharing == true, hostPlatform == .macOS, displays.isEmpty else {
                        throw ProtocolErrorMessage(code: "window", message: "Update Casement Host on the Mac to open a window.")
                    }
                    try await channel.send(.windowRequest(WindowRequest()))
                } else if isInputOnly {
                    // A host that predates input-only sessions would sit waiting for a display.
                    guard capabilities?.inputOnlySessions == true else {
                        throw ProtocolErrorMessage(code: "inputOnly",
                                                   message: "Update Casement Host on \(device.name) to use this device as its trackpad and keyboard.")
                    }
                } else {
                    // Every new connection needs its own stream request, including reconnects.
                    var request = streamRequest(useVirtualDisplay: wantsFitDisplay)
                    // The host took the one sent with the sign-in, unless it has changed since (a new
                    // shape alone is asked for once the host has answered, as any resize).
                    var alreadyAsked = false
                    if let selected {
                        var unchanged = request
                        unchanged.selection = selected.selection
                        alreadyAsked = unchanged == selected
                        if alreadyAsked { request = selected }
                    }
                    lastRequest = request
                    if !alreadyAsked {
                        if wantsFitDisplay, hostOffersDisplayFitting {
                            awaitFittedStream(for: viewport, reason: self.hasConnected ? "reconnect" : "connect")
                        }
                    } else if !hostOffersDisplayFitting {
                        stopAwaitingFittedStream()
                    } else if isAwaitingFittedStream {
                        limitFitWait(holdPicture: true)
                    }
                    // Windows can open loopback while its display driver settles. Older Macs
                    // open sound on the receive loop, so their display request stays first.
                    let audio = wantsMacAudio && hostOffersAudio
                    if audio, hostPlatform == .windows {
                        try await channel.send(.audioRequest(AudioRequest(enabled: true)))
                    }
                    if !alreadyAsked { try await channel.send(.selectDisplay(request)) }
                    if audio, hostPlatform != .windows {
                        try await channel.send(.audioRequest(AudioRequest(enabled: true)))
                    }
                    if wantsCurtain, hostOffersCurtain {
                        try await channel.send(.curtainRequest(CurtainRequest(enabled: true)))
                    }
                }
                guard connectionID == id, !Task.isCancelled else {
                    channel.setFastPathHandler(nil)
                    await channel.close()
                    return
                }
                remoteAddress = channel.remoteEndpoint.flatMap(Self.address(of:))
                let routeName = route?.description ?? "?", pathName = path?.description ?? "?"
                log.info("signed in over the \(routeName, privacy: .public) route (\(pathName, privacy: .public)\(keys == nil ? "" : ", sealed by Casement", privacy: .public))")
                goingAway = nil
                progress.signedIn = .now
                inputTargetRevision &+= 1
                state = .connected
                hasConnected = true
                lastFailure = nil
                failingSince = nil
                let sessionKind = self.isWindowSession ? "window" : self.isInputOnly ? "inputOnly" : "screen"
                let capsSummary = self.capabilities?.diagnosticSummary(sessionKind: sessionKind) ?? "sessionKind=\(sessionKind) capabilities=-"
                log.notice("connected: \(self.isInputOnly ? "trackpad and keyboard" : "screen", privacy: .public) session, host \(self.hostPlatform.map { String(describing: $0) } ?? "unknown", privacy: .public), codecs \(self.capabilities?.codecs.map(\.rawValue).joined(separator: ",") ?? "?", privacy: .public), max \(self.capabilities?.maxFPS ?? 0) fps (\(capsSummary, privacy: .public))")
                connectedAt = .now
                if !isInputOnly {
                    // The file channel goes to the address this connection resolved to, so the
                    // host sees it come from the same place as the session (its token is bound
                    // to that) even when the route was a Bonjour service.
                    let fileEndpoint = channel.remoteEndpoint ?? HostRoute.saved(host: device.host, port: port).endpoint
                    if capabilities?.filesOnlySessions != true { adopt(fileLink) }
                    fileLink.screenDidConnect(ObjectIdentifier(self), token: fileToken, capabilities: capabilities, endpoint: fileEndpoint, keys: keys)
                }
                // No video for a while (the Mac's display asleep, a static screen) is normal:
                // only the connection itself ending brings a reconnect.
                while let message = try await channel.receive() {
                    guard connectionID == id, !Task.isCancelled else { break }
                    if case .disconnect(let goodbye) = message {
                        channel.setFastPathHandler(nil)
                        await channel.close()
                        self.channel = nil
                        authenticatedConnectionID = nil
                        isHeldInBackground = false
                        fileLink.screenDidEnd(ObjectIdentifier(self)) // files keep moving on a computer that allows it
                        if let handoff = SessionHandoff(goodbye) {
                            log.notice("the screen moved to another device; not reconnecting")
                            state = .handedOff(handoff)
                        } else {
                            log.notice("the computer ended the session")
                            if isWindowSession {
                                let reason = WindowEndReason(rawValue: goodbye.reason) ?? .unavailable
                                state = .failed(reason.rawValue)
                            } else {
                                state = .failed("\(HostNoun(hostPlatform ?? .macOS).theCapitalized) ended the session.")
                            }
                        }
                        return
                    }
                    if reconnectAttempts > 0, Self.answersStream(message) { reconnectAttempts = 0 }
                    route(message)
                }
                if connectionID == id, !Task.isCancelled { log.notice("the connection closed (the computer quit, slept or went away)") }
            } catch let handedOff as HandedOff {
                // Another device's screen signed in while this one was still signing in.
                timeout?.cancel()
                channel?.setFastPathHandler(nil)
                await channel?.close()
                guard connectionID == id, !Task.isCancelled else { return }
                log.notice("the screen moved to another device while signing in; not reconnecting")
                self.channel = nil
                authenticatedConnectionID = nil
                fileLink.screenDidEnd(ObjectIdentifier(self))
                state = .handedOff(handedOff.handoff)
                return
            } catch let error as ProtocolErrorMessage {
                timeout?.cancel()
                channel?.setFastPathHandler(nil)
                await channel?.close()
                guard connectionID == id, !Task.isCancelled else { return }
                // The words name the computer ("Studio Mac's identity has changed…"); the code says which refusal.
                log.error("refused (\(error.code, privacy: .public)): \(error.message, privacy: .private)")
                self.channel = nil
                authenticatedConnectionID = nil
                fileLink.screenDidEnd(ObjectIdentifier(self))
                refusal = Self.refusal(of: error)
                state = .failed(error.message)
                return
            } catch {
                if connectionID == id, !Task.isCancelled {
                    lastFailure = Self.failure(of: error, opened: channel != nil)
                    if failingSince == nil { failingSince = Date() }
                }
                log.error("connection error: \(error)\(connectedAt.map { " after \(($0.duration(to: .now)).components.seconds) s connected" } ?? "", privacy: .public)")
            }
            timeout?.cancel()
            channel?.setFastPathHandler(nil)
            await channel?.close()
            guard connectionID == id, !Task.isCancelled else { return }
            self.channel = nil
            authenticatedConnectionID = nil
            route = nil
            path = nil
            remoteAddress = nil
            fileLink.screenDidDrop(ObjectIdentifier(self)) // an older Mac's file channel goes too; files wait for the next one
            if isHeldInBackground {
                // Dropped while the app is away: nothing retries in the background; coming back does.
                isHeldInBackground = false
                fileLink.screenDidEnd(ObjectIdentifier(self))
                state = .suspended
                log.info("away: the held connection dropped; reconnecting on return")
                return
            }
            // A session that had been running is most likely back at once. One that keeps ending
            // early waits longer each time, or an older host that accepts and drops would spin.
            let wasHealthy = connectedAt.map { $0.duration(to: .now) > healthyAfter } == true
            if wasHealthy { reconnectAttempts = 0 }
            reconnectAttempts += 1
            guard reconnectAttempts <= Self.reconnectLimit else {
                log.error("gave up reconnecting after \(Self.reconnectLimit) attempts")
                fileLink.screenDidEnd(ObjectIdentifier(self))
                state = .failed("Couldn’t reach the Mac. Check that Casement Host and Tailscale are running on both devices.")
                return
            }
            state = .reconnecting
            let delay = wasHealthy ? quickReconnectDelay : reconnectDelay(reconnectAttempts)
            log.info("reconnecting: attempt \(self.reconnectAttempts) of \(Self.reconnectLimit) in \(Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18, format: .fixed(precision: 1)) s")
            isBetweenAttempts = true
            do { try await Task.sleep(for: delay) }
            catch { return }
            guard connectionID == id else { return }
            isBetweenAttempts = false
        }
    }

    /// What a failed attempt means for the person: no answer at all, a refusal, or a connection
    /// that ended early. `opened` is whether any route connected.
    /// An error as a log line may write it: a refusal by its code, since its words name the computer.
    nonisolated static func loggable(_ error: any Error) -> String {
        if let refusal = error as? ProtocolErrorMessage { return "refused (\(refusal.code))" }
        return error.localizedDescription
    }

    nonisolated static func failure(of error: any Error, opened: Bool) -> ConnectFailure {
        let text = "\(error)".lowercased()
        if text.contains("refused") || text.contains("econnrefused") { return .refused }
        return opened ? .dropped : .noAnswer
    }

    /// Returns whether the session is authenticated, the host's file channel token if it gave one,
    /// the keys sealing this connection when it's encrypted, and the stream request the host took
    /// with the sign-in (then the fast path is already installed).
    private func handshake(channel: MessageChannel, viewport: Viewport, id: UUID,
                           route: HostRoute) async throws -> (authenticated: Bool, fileToken: Data?, keys: SessionKeys?, selected: SelectDisplay?) {
        // Where this connection really goes decides what it may do: only over Tailscale may a key
        // this device has never seen be accepted, or the six-digit code sent.
        let path = HostRoute.pathReach(of: channel)
        let rules: HostRoute.Rules
        do {
            rules = try route.rules(on: path)
            if device?.hostPublicKey == nil, !rules.mayLearnKey { throw HostRoute.Refusal.needsPairing }
        } catch let refusal as HostRoute.Refusal {
            let pathName = path.description, routeName = route.description
            log.error("not signing in over \(pathName, privacy: .public) (\(routeName, privacy: .public)): \(String(describing: refusal), privacy: .public)")
            throw ProtocolErrorMessage(code: "route", message: refusal.message(deviceName: device?.name ?? "the computer",
                                                                                 host: device?.hostNoun ?? HostNoun(.macOS)))
        }
        self.path = path
        let exchange = ClientHandshake(clientPublicKey: identity.publicKeyData, offersEncryption: rules.offersEncryption,
                                       requiresEncryption: rules.requiresEncryption)
        let features: ClientFeatures
        if isWindowSession {
            features = ClientFeatures(macAudio: true, fileTransfer: true, stillFrame: true, windowSharing: true)
        } else if isInputOnly {
            features = ClientFeatures(dictation: true, inputOnly: true)
        } else {
            features = ClientFeatures(dictation: true, macAudio: true, fileTransfer: true, localCursor: true, curtain: true, agents: true, stillFrame: true, liveMic: true)
        }
        let hello = Hello(clientName: deviceName, deviceModel: deviceModel, appVersion: "1.0",
                          clientPublicKey: identity.publicKeyData, supportedCodecs: isInputOnly ? [] : [.hevc, .h264],
                          maxDecodeWidth: isInputOnly ? 0 : 4096, maxDecodeHeight: isInputOnly ? 0 : 2304, viewport: isInputOnly ? nil : viewport,
                          features: features)
        // A pairing link scanned or pasted for this computer: the hello names it, so a computer
        // off Tailscale lets this unpaired device get as far as a challenge.
        let link = device.flatMap { PairingLinkInbox.shared.link(for: $0.id) }
        // The person chose to replace this computer's changed identity with the link's: the link's
        // key is the one the computer must prove, instead of the saved one.
        let replacing = link != nil && device.map { PairingLinkInbox.shared.replacesIdentity(for: $0.id) } == true
        // Off Tailscale an unpaired device must also name an Apple Account pairing secret before
        // any challenge: the one held for the key on record (never one learned here), and only
        // when this device has never signed in to the computer, so a paired device's hellos
        // don't carry it.
        let namedAccount = link == nil && !rules.mayLearnKey && device.map { ConnectionHistory.entry(for: $0.id)?.firstConnected == nil } == true
            ? device?.hostPublicKey.flatMap(AccountPairingItems.secret(for:)) : nil
        var prepared = exchange.prepare(hello)
        prepared.pairingLink = link?.id ?? namedAccount?.id
        pairedBy = nil
        try await channel.send(.hello(prepared))

        let first = try await channel.receive()
        if case .disconnect(let goodbye)? = first, let handoff = SessionHandoff(goodbye) { throw HandedOff(handoff: handoff) }
        if case .authResult(let refused)? = first {
            // Turned away before a challenge (off Tailscale and not paired, or a link it no longer shows).
            if link != nil, let device { PairingLinkInbox.shared.done(for: device.id) }
            throw ProtocolErrorMessage(code: refused.status.rawValue, message: Self.earlyRefusal(refused, sentLink: link != nil,
                                                                                                sentAccount: namedAccount != nil, device: device))
        }
        guard case let .challenge(challenge)? = first else { throw ClientHandshakeError.badHandshake }
        guard connectionID == id, !Task.isCancelled else { throw CancellationError() }
        hostName = challenge.hostName
        peerTailnetName = challenge.peerTailnetName
        hostPlatform = challenge.hostPlatform
        state = .authenticating
        log.info("challenge from a \(String(describing: challenge.hostPlatform ?? .macOS), privacy: .public) host: \(challenge.isPaired ? "already paired" : "not paired yet", privacy: .public), \(self.device?.hostPublicKey == nil ? "first connection" : "identity on record", privacy: .public)")

        // The host proves it holds the key it names, and that key must be the one this device was
        // first connected to. Only then is anything signed or a pairing code sent.
        do {
            let expected = replacing ? link?.hostPublicKey : device?.hostPublicKey
            let proved = try exchange.verify(challenge, expected: expected)
            // A computer never connected to before that proves another saved computer's identity
            // is that computer, reached through this address: nothing is signed for it
            // (`SavedIdentities`).
            if expected == nil, let owner = SavedIdentities.shared.owner(of: proved, otherThan: device?.id) {
                log.error("the computer proved an identity already saved for another computer; not signing in")
                throw ProtocolErrorMessage(code: "hostIdentity", message: SavedIdentities.refusal(name: device?.name ?? challenge.hostName, owner: owner))
            }
            hostPublicKey = proved
            // A key learned on this first connection holds for the rest of the session too: a
            // reconnection used to compare against the copy taken before it was learned (none) and
            // accepted whatever key answered next.
            if device?.hostPublicKey == nil { device?.hostPublicKey = hostPublicKey }
        } catch let failure as HostIdentityCheck.Failure {
            log.error("the computer's identity check failed: \(String(describing: failure), privacy: .public)")
            throw ProtocolErrorMessage(code: failure == .changed ? Self.identityChangedCode : "hostIdentity", message: failure.message(deviceName: device?.name ?? challenge.hostName,
                                                                                      host: HostNoun(challenge.hostPlatform ?? .macOS)))
        }
        // Not paired yet and no link: the Apple Account pairing secret the person's iCloud Keychain
        // holds for exactly the key this computer just proved it has. On Tailscale with no key on
        // record, that item is what authenticates a never-seen computer's key; off Tailscale the
        // key is the one on record. A code the person typed (over Tailscale) goes instead.
        if isWindowSession, challenge.windowSharing != true || challenge.hostPlatform != .macOS {
            throw ProtocolErrorMessage(code: "window", message: "Update Casement Host on the Mac to open a window.")
        }
        let typedCode = challenge.isPaired || !rules.mayLearnKey ? nil : pairingCode
        let account = challenge.isPaired || link != nil || typedCode != nil ? nil
            : namedAccount.flatMap { $0.hostPublicKey == hostPublicKey ? $0 : nil } ?? hostPublicKey.flatMap(AccountPairingItems.secret(for:))
        // Off Tailscale the code would only go to a computer this device can't tell from one in
        // the middle, so it stays here; that computer pairs this device over Tailscale.
        // A pairing link or Apple Account secret proves itself anywhere: its key was pinned.
        if !challenge.isPaired, !rules.mayLearnKey, link == nil, account == nil {
            throw ProtocolErrorMessage(code: "route", message: HostRoute.Refusal.needsPairing.message(
                deviceName: device?.name ?? challenge.hostName, host: HostNoun(challenge.hostPlatform ?? .macOS)))
        }
        let transcript = exchange.transcript(for: challenge, purpose: AuthPurpose(hello: prepared))
        let signature = try identity.sign(transcript)
        // Unpaired: a code the person typed (over Tailscale) goes as before; otherwise the link's or
        // the account secret's proof over exactly what was signed. The secret never leaves this device.
        let proof = challenge.isPaired || typedCode != nil ? nil
            : link.map { PairingLink.proof(secret: $0.secret, id: $0.id, clientBytes: transcript) }
                ?? account.map { AccountPairing.proof($0, clientBytes: transcript) }
        if account != nil, proof != nil { log.info("pairing through the Apple Account") }
        // A paired device says what it wants to see now, so the host starts on it a round trip sooner.
        let asked = challenge.isPaired && !isWindowSession && !isInputOnly ? streamRequest(useVirtualDisplay: wantsFitDisplay) : nil
        let auth = Authenticate(signature: signature, pairingCode: typedCode, pairingProof: proof, selectDisplay: asked)
        // Sealed from here when the host answered the key share; the pairing code with it.
        let keys = try exchange.sessionKeys(for: challenge)
        if let keys { await channel.encrypt(with: keys) }
        var selected: SelectDisplay?
        if let asked, case .fitViewport(let askedViewport) = asked.selection {
            // The picture may be right behind the answer: be ready for it before asking. Whether
            // the host can fit its display is only known from that answer.
            installFastPath(on: channel, connectionID: id)
            if asked.useVirtualDisplay == true {
                awaitFittedStream(for: askedViewport, reason: hasConnected ? "reconnect" : "connect")
            }
        }
        defer {
            if asked != nil, selected == nil {
                channel.setFastPathHandler(nil)
                if connectionID == id { stopAwaitingFittedStream() }
            }
        }
        try await channel.send(.authenticate(auth))

        let answer = try await channel.receive()
        if case .disconnect(let goodbye)? = answer, let handoff = SessionHandoff(goodbye) { throw HandedOff(handoff: handoff) }
        guard case let .authResult(result)? = answer else { throw ClientHandshakeError.badHandshake }
        guard connectionID == id, !Task.isCancelled else { throw CancellationError() }
        log.info("sign-in answer: \(result.status.rawValue, privacy: .public)\(result.message == nil ? "" : ": ", privacy: .public)\(result.message ?? "", privacy: .private)")
        // A link that paired, or one the computer refused, is spent either way.
        if link != nil, proof != nil, result.status == .ok || result.status == .denied, let device { PairingLinkInbox.shared.done(for: device.id) }
        switch result.status {
        case .ok:
            if !challenge.isPaired { pairedBy = typedCode != nil ? .code : link != nil ? .link : account != nil ? .appleAccount : nil }
            // The link's key, proved by its signature above, and its secret by the host's answer
            // (or the computer already trusted this device under that key).
            if replacing, let key = hostPublicKey, key == link?.hostPublicKey, challenge.isPaired || pairedBy == .link {
                replacedHostKey = key
                device?.hostPublicKey = key // reconnections in this session expect it from now on
                log.notice("replaced the computer's identity with the pairing link's")
            }
            displays = result.displays ?? []
            capabilities = result.capabilities
            if let platform = result.capabilities?.platform { hostPlatform = platform }
            hostModel = result.hostModel
            onCursorShape?(nil) // until the host sends the pointer it leaves out of the video
            if result.displaySelected == true { selected = asked }
            return (true, result.sessionToken, keys, selected)
        case .pairingRequired, .badPairingCode:
            // The host says why (wrong, or expired); older hosts' wording was always one of those.
            pairingError = result.status == .badPairingCode
                ? result.message ?? "Incorrect pairing code. Check the code in Casement Host on \(HostNoun(hostPlatform ?? .macOS).the) and try again."
                : nil
            state = .pairingRequired
            return (false, nil, nil, nil)
        default:
            throw ProtocolErrorMessage(code: result.status.rawValue, message: result.message ?? "Authentication failed")
        }
    }

    private static let identityChangedCode = "hostIdentityChanged"

    private static func refusal(of error: ProtocolErrorMessage) -> Refusal? {
        if error.code == identityChangedCode { return .identityChanged }
        guard error.code == AuthStatus.denied.rawValue else { return nil }
        if let minutes = SessionAdmission.pausedMinutes(in: error.message) {
            return .pairingPaused(until: Date().addingTimeInterval(TimeInterval(minutes * 60)))
        }
        return error.message == SessionAdmission.lockedResult.message ? .pairingLocked : nil
    }

    /// What to say when the computer turns the hello away. A Casement Host from before pairing
    /// links refuses an unpaired device off Tailscale with its own words about Tailscale.
    private static func earlyRefusal(_ result: AuthResult, sentLink: Bool, sentAccount: Bool, device: SavedDevice?) -> String {
        let message = result.message ?? "\(device?.name ?? "The computer") refused the connection."
        if sentLink, message.hasPrefix("Pair this device over Tailscale first") {
            return "Update Casement Host on \(device?.hostNoun.the ?? "the computer") to pair this way."
        }
        // The computer doesn't take the Apple Account secret this device holds (turned off there,
        // replaced and not synced yet, or this device was removed): its words are about links.
        if sentAccount, result.status == .denied, !message.hasPrefix("Too many") {
            return HostRoute.Refusal.needsPairing.message(deviceName: device?.name ?? "the computer", host: device?.hostNoun ?? HostNoun(.macOS))
        }
        return message
    }

    /// The host took the stream request: it said how it's doing or started sending.
    private static func answersStream(_ message: Message) -> Bool {
        switch message {
        case .hostStatus, .streamConfig, .videoConfig, .videoFrame, .windowList: true
        default: false
        }
    }

    /// Records the frontmost prompt identity synchronously and advances `promptTargetRevision`
    /// whenever it changes (including clearing to nil or returning from B back to A).
    @discardableResult
    func recordPromptFocus(_ snapshot: PromptFocusSnapshot?) -> Bool {
        let nextID = snapshot?.prompts.first?.id
        guard nextID != lastFrontPromptID else { return false }
        lastFrontPromptID = nextID
        promptTargetRevision &+= 1
        onPromptTargetChange?()
        return true
    }

    private func route(_ message: Message) {
        switch message {
        case .videoFrame where isHeldInBackground, .stillFrame where isHeldInBackground,
             .audioConfig where isHeldInBackground, .audioPacket where isHeldInBackground:
            break // an older host still sending while the app is away
        case .videoConfig, .videoFrame, .stillFrame:
            // One path, so the decode queue sees them in the order they came.
            if case .videoFrame = message { awaitingResumedFrame = false }
            onVideo?(message)
        case .cursorPosition(let position):
            onCursor?(position)
        case .cursorShape(let shape):
            onCursorShape?(shape)
        case .clipboard(let payload):
            if isWindowSession {
                let deadline = windowCopyDeadline
                windowCopyDeadline = nil
                guard mayControlWindow, !isHeldInBackground, let deadline, deadline > .now else { return }
            }
            onClipboard?(payload)
        case .windowList(let list):
            if isWindowSession, selectedWindow == nil {
                if let failed = launchingApp {
                    launchingApp = nil
                    windowIcon = nil
                    windowLaunchNotice = "\(failed.name) didn’t open a window. Refresh if it’s still starting."
                }
                windowIconBatchTask?.cancel()
                windowIconBatchTask = nil
                pendingWindowIconIDs.removeAll()
                requestedWindowIcons.removeAll()
                let validIDs = Set((list.apps ?? []).map(\.iconID))
                windowAppIcons = windowAppIcons.filter { validIDs.contains($0.key) }
                windowChoices = list
            }
        case .streamConfig(let config):
            if isWindowSession {
                guard config.windowControl != nil else { return }
                if selectedWindow == nil {
                    guard let launching = launchingApp else { return }
                    selectedWindow = SharedWindow(id: launching.id, app: launching.name, title: launching.name, iconID: launching.iconID)
                    if windowIcon == nil {
                        windowIcon = windowChoices?.icons[launching.iconID] ?? windowAppIcons[launching.iconID]
                    }
                    launchingApp = nil
                    windowLaunchNotice = nil
                    windowChoices = nil
                    windowAppIcons.removeAll()
                    requestedWindowIcons.removeAll()
                    pendingWindowIconIDs.removeAll()
                    windowIconBatchTask?.cancel()
                    windowIconBatchTask = nil
                    if wantsMacAudio, hostOffersAudio { send(.audioRequest(AudioRequest(enabled: true))) }
                }
            }
            if let previousDisplay = activeConfig?.display.id, previousDisplay != config.display.id {
                recordPromptFocus(nil)
            }
            activeConfig = config
            streamStats = nil // a new stream starts at its own bitrate
            if fitRequestedViewport != nil { fittedStreamAnswered() }
        case .streamStats(let stats):
            streamStats = stats
        case .hostStatus(var status):
            #if DEBUG
            switch ClientOptions.hostStatusFixture {
            case "locked"?: status.isScreenLocked = true
            case "lockscreen"?: // a PC whose Casement Host Service reaches its lock screen
                status.isScreenLocked = true
                status.controlsSecureDesktop = true
            case "secure"?: status.isSecureInputActive = true
            default: break
            }
            #endif
            let noun = HostNoun(hostPlatform ?? .macOS)
            if PasswordFocus(hostStatus, host: noun) != PasswordFocus(status, host: noun) ||
                (isWindowSession && windowPaused != (status.isWindowPaused == true)) {
                inputTargetRevision &+= 1
                windowCopyDeadline = nil
            }
            if let reason = status.goingAway {
                goingAway = reason
                log.notice("the computer is going away: \(reason.rawValue, privacy: .public)")
            } else {
                hostStatus = status
            }
        case .curtainStatus(let status):
            curtainStatus = status
        case .promptFocus(let snapshot):
            if !isHeldInBackground {
                let matchesDisplay = activeConfig.map { snapshot.displayID == $0.display.id } ?? true
                if matchesDisplay {
                    recordPromptFocus(snapshot)
                }
            }
            onApps?(message)
        case .appIcon(let icon):
            if isWindowSession, selectedWindow == nil {
                windowAppIcons[icon.iconID] = icon.png
                if launchingApp?.iconID == icon.iconID { windowIcon = icon.png }
            } else {
                onApps?(message)
            }
        case .appList, .textFocus, .windowButtons, .appFocus:
            onApps?(message)
        case .agentState(let state):
            onAgents?(state)
        case .dictationResult(let result):
            onDictationResult?(result)
        case .liveMicStatus(let status):
            onLiveMicStatus?(status)
        case .audioConfig, .audioPacket:
            onAudio?(message)
        case .displayList(let list):
            displays = list.displays
        case .pong(let pong):
            let now = DispatchTime.now().uptimeNanoseconds
            let rtt = Double(now &- pong.echoNanos) / 1_000_000
            fastPathState.withLock { $0.lastRTTMillis = rtt }
        default:
            break
        }
    }

    /// Installs the inline fast-path handler on `channel` right after sign-in and before streaming
    /// begins so hot-path video, audio, and pong messages bypass `@MainActor` while keeping strict
    /// wire FIFO order and falling back cleanly when fast-path hooks are nil.
    private func installFastPath(on channel: MessageChannel, connectionID id: UUID) {
        let onVideo = onVideoFastPath
        let onAudio = onAudioFastPath
        let state = fastPathState
        state.withLock { s in
            s.isHeldInBackground = isHeldInBackground
            s.awaitingResumedFrame = awaitingResumedFrame
            s.holdGeneration = holdGeneration
            s.needsStreamAnswerNotification = reconnectAttempts > 0
        }
        channel.setFastPathHandler { [weak self] message in
            switch message {
            case .pong(let pong):
                let now = DispatchTime.now().uptimeNanoseconds
                let rtt = Double(now &- pong.echoNanos) / 1_000_000
                state.withLock { $0.lastRTTMillis = rtt }
                return true
            case .videoConfig, .videoFrame, .stillFrame:
                guard let onVideo else { return false }
                let (drop, clearResumedGeneration, clearReconnect): (Bool, UInt64?, Bool) = state.withLock { s in
                    if s.isHeldInBackground {
                        switch message {
                        case .videoFrame, .stillFrame:
                            return (true, nil, false)
                        default:
                            break
                        }
                    }
                    var clearResumedGeneration: UInt64?
                    if case .videoFrame = message, s.awaitingResumedFrame {
                        s.awaitingResumedFrame = false
                        clearResumedGeneration = s.holdGeneration
                    }
                    var clearReconnect = false
                    if s.needsStreamAnswerNotification {
                        switch message {
                        case .videoConfig, .videoFrame:
                            s.needsStreamAnswerNotification = false
                            clearReconnect = true
                        default:
                            break
                        }
                    }
                    return (false, clearResumedGeneration, clearReconnect)
                }
                if drop { return true }
                if clearResumedGeneration != nil || clearReconnect {
                    Task { @MainActor [weak self] in
                        self?.noteFastPathActivity(connectionID: id, clearedResumedGeneration: clearResumedGeneration, answeredStream: clearReconnect)
                    }
                }
                onVideo(message)
                return true
            case .audioConfig, .audioPacket:
                guard let onAudio else { return false }
                if state.withLock({ $0.isHeldInBackground }) {
                    return true
                }
                onAudio(message)
                return true
            default:
                return false
            }
        }
    }

    private func noteFastPathActivity(connectionID id: UUID, clearedResumedGeneration: UInt64?, answeredStream: Bool) {
        guard connectionID == id else { return }
        if let generation = clearedResumedGeneration, generation == holdGeneration {
            awaitingResumedFrame = false
            resumedPictureCheck?.cancel()
            resumedPictureCheck = nil
        }
        if answeredStream, reconnectAttempts > 0 {
            reconnectAttempts = 0
        }
    }

    #if canImport(UIKit)
    static func hardwareModel() -> String {
        // A simulator's `uname` says "arm64", which gave every simulator an iPad's glyph on the Mac.
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated }
        var systemInfo = utsname()
        uname(&systemInfo)
        let mirror = Mirror(reflecting: systemInfo.machine)
        return mirror.children.reduce(into: "") { result, element in
            if let value = element.value as? Int8, value != 0 {
                result.append(Character(UnicodeScalar(UInt8(value))))
            }
        }
    }
    #elseif os(macOS)
    /// The Mac's model identifier ("Mac15,6"); `uname` only says "arm64" there.
    static func hardwareModel() -> String { MacComputer.model }
    #else
    static func hardwareModel() -> String { "iPad" }
    #endif
}

#if canImport(UIKit)
import UIKit
#endif

#if os(macOS)
import SystemConfiguration

/// This Mac's name and model, read once. `Host.current().localizedName` can wait on DNS, so it
/// never runs on the main actor; the computer name comes from configd instead.
nonisolated enum MacComputer {
    static let name: String = {
        let name = SCDynamicStoreCopyComputerName(nil, nil) as String?
        return name.flatMap { $0.isEmpty ? nil : $0 } ?? "Mac"
    }()

    static let model: String = {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 else { return "Mac" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return "Mac" }
        let model = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return model.isEmpty ? "Mac" : model
    }()
}
#endif

enum ClientHandshakeError: Error {
    case badHandshake
}

/// The computer handed its screen to another device before this one had signed in.
private struct HandedOff: Error {
    let handoff: SessionHandoff
}

extension HostIdentityCheck.Failure {
    /// What to tell the person, and what to do about it.
    func message(deviceName: String, host: HostNoun) -> String {
        switch self {
        case .unsigned:
            "Update Casement Host on \(deviceName). This version of Casement connects only to a host that proves its identity."
        case .badSignature:
            "\(deviceName) couldn't prove its identity, so Casement didn't sign in. Check that this is the right \(host.name) and try again."
        case .changed:
            "\(deviceName)'s identity has changed since Casement last connected to it. If Casement Host was reinstalled or reset there, scan its pairing QR code. Otherwise, don't connect."
        case .unencrypted:
            "Update Casement Host on \(deviceName) to connect over the local network."
        }
    }
}
