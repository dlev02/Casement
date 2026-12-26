import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import Synchronization
import VantageCore
import os

/// One authenticated client session: authenticates the peer, negotiates a display, then runs the
/// capture → encode → send pipeline and applies incoming input, clipboard, and commands.
///
/// Everything platform-specific comes through its `HostEnvironment` (real Mac or synthetic), so
/// the session never reads launch options or a singleton and can run over loopback in a test.
///
/// A files-only session (`ClientFeatures.filesOnly`) stops after authenticating: it hands out a
/// file channel token and answers pings, and never touches displays, capture, input, audio, the
/// clipboard, the lock monitor, or power assertions, whatever the client sends.
///
/// An input-only session (`ClientFeatures.inputOnly`) is the device as this Mac's trackpad and
/// keyboard: input, typed text, dictation and the clipboard, and never a display list, capture,
/// video, audio or curtain.
///
/// A connection from outside the tailnet (`PeerReach.privateNetwork`) is sealed from the challenge
/// on (`SessionCrypto`), and so is its file channel.
actor HostSession {
    enum State: Equatable { case handshaking, streaming, filesOnly, closed }

    private let log = Log(.session)
    private let channel: MessageChannel
    private let identity: DeviceIdentity
    private let trust: any HostTrust
    private let env: HostEnvironment
    private let peerDescription: String
    /// Where the peer connected from; decides encryption and pairing (`SessionAdmission.begin`).
    private let reach: PeerReach
    /// This connection's keys when it's encrypted; its file channel's come from them.
    private var sessionKeys: SessionKeys?
    /// The file channel's token, for its keys.
    private var fileToken: Data?
    /// An input-only session: no capture, input from wherever the pointer is.
    private var isInputOnly = false
    /// Non-nil for the entire lifetime of a window session, including its empty picker.
    private var windowSession: (any HostWindowSession)? { didSet { held.withLock { $0.window = windowSession }; fastPath.setWindowSession(windowSession != nil) } }
    private var windowID: UUID? { didSet { fastPath.setHasSelectedWindow(windowID != nil) } }
    private var pendingResize: Viewport?
    private var windowAudio: (@Sendable () -> any AudioSource)?
    private var windowEnding = false { didSet { fastPath.setWindowEnding(windowEnding) } }
    private var windowPaused = false { didSet { fastPath.setWindowPaused(windowPaused) } }
    private var windowStillVisible: (@Sendable () -> Bool)? { didSet { fastPath.setWindowStillVisible(windowStillVisible) } }
    private var windowIconSender: Task<Void, Never>?
    private var windowInputPaused: Bool { windowSession != nil && (isPaused || windowPaused || windowEnding) }
    private let onEnded: @Sendable (HostSession) -> Void

    private var state: State = .handshaking {
        didSet {
            fastPath.setSessionState(streaming: state == .streaming, filesOnly: state == .filesOnly)
            videoPipeline.setStreaming(state == .streaming)
        }
    }
    private var capture: (any FrameSource)? { didSet { if let capture { held.withLock { $0.capture = capture } } } }
    /// Whether the picture shows the pointer (`WindowOptions.showsCursor`): off while the device
    /// is in Direct Touch, where the finger is the pointer. Every capture starts with it.
    private var wantsShowsCursor = true
    private var encoder: (any VideoEncoding)? { didSet { if let encoder { held.withLock { $0.encoder = encoder } } } }
    /// Bumped by every `stopCapture`; frame, encoder and stall callbacks carry the epoch they were
    /// made in, so a late one from a stopped capture or encoder can't touch its replacement's state.
    private var captureEpoch: UInt64 = 0
    private var injector: (any InputSink)? {
        didSet {
            held.withLock { $0.injector = injector }
            fastPath.setInjector(injector)
        }
    }
    /// The injector, clipboard, capture and encoder again, where `abandon` reaches them without
    /// the actor. Capture and encoder stay until `stopCapture` has finished stopping them, so a
    /// session frozen halfway through a stop can still have them stopped from outside.
    private nonisolated struct Resources: Sendable {
        var injector: (any InputSink)?
        var clipboard: (any HostClipboard)?
        var capture: (any FrameSource)?
        var encoder: (any VideoEncoding)?
        var window: (any HostWindowSession)?
        var audio: (any AudioSource)?
    }
    private let held = Mutex(Resources())
    /// Off-actor capture → pacer → encoder → send hot path: eliminates per-frame unstructured Tasks
    /// and `HostSession` actor hops while preserving strict FIFO order and epoch fencing.
    private let videoPipeline: VideoPipeline
    /// Nonisolated inbound fast-path gate installed on `MessageChannel`: handles high-rate
    /// `.pointerEvent` (`.move`/`.moveBy`), `.scrollEvent`, and `.ping` inline on `vantage.channel`
    /// only when zero slow-path messages are ahead of them, preserving strict wire FIFO order.
    private let fastPath: InboundFastPath
    /// `Authenticate.selectDisplay`, until the message loop starts on it.
    private var askedAtSignIn: SelectDisplay?
    /// What is streaming now and the last sample of the pacer's counters, for `liveStats`.
    private var streamFacts: (display: DisplayInfo, codec: VideoCodec, quality: QualityPreset)?
    /// The bitrate this stream started at (its `streamConfig`), what `streamStats` is measured against.
    private var streamStartBitrateKbps = 0
    private var statsSample: (frames: UInt64, bytes: UInt64, at: ContinuousClock.Instant)?
    /// Video frames handed to the network stack that it hasn't taken yet, across the session.
    private let videoBacklog = SendBacklog()
    /// Wakes the pacer when the encode in flight reaches its deadline (`VideoPacer.outstanding`),
    /// so a lost encoder answer is written off even while the screen is still. One task per
    /// capture, alive only while the encoder owes an answer (`watchStall`).
    private var stallWatch: Task<Void, Never>?
    /// Waits for the still screen's sharper re-encode (`watchSharpen`).
    private var sharpenWatch: Task<Void, Never>?
    /// The client shows a full-RGB still over the video until the next frame (`Hello.features.stillFrame`).
    private var clientTakesStillFrame = false
    /// Waits for `stillDueAt` and sends the still (`watchStill`).
    private var stillWatch: Task<Void, Never>?
    /// Off-actor clipboard read/fit task; cancelled on newer copy or teardown.
    private var clipboardTask: Task<Void, Never>?
    private let power: any HostPowerControl
    private var clipboard: (any HostClipboard)? { didSet { held.withLock { $0.clipboard = clipboard } } }
    private let lockMonitor: any HostStatusMonitor
    /// What the device wants streamed and how the picture is kept coming: events in, decisions
    /// out (`dispatch`), executed here.
    private var lifecycle: CaptureLifecycle
    /// Runs the lifecycle's 250 ms ticks while it wants them (`syncTicker`).
    private var ticker: Task<Void, Never>?
    /// Dictation audio waiting for `commit`. Only filled for clients that asked for dictation.
    private var dictationClips = DictationClipStore()
    private var dictationEngines: [DictationEngineID] = []
    /// The client said it understands `audioConfig`/`audioPacket`; audio kinds go to no one else.
    private var clientTakesAudio = false
    /// The client said it understands `liveMicStatus` and streams live mic audio to a desktop session.
    private var clientTakesLiveMic = false { didSet { fastPath.setClientTakesLiveMic(clientTakesLiveMic) } }
    private var activeLiveMicStreamID: UUID? { didSet { fastPath.setActiveLiveMic(activeLiveMicStreamID != nil) } }
    private var audioSource: (any AudioSource)? { didSet { held.withLock { $0.audio = audioSource } } }
    private var audioStartup: Task<Void, Never>?
    private var audioEncoder: AudioEncoder?
    private var audioStartedAt: UInt64 = 0
    /// The device is away for a moment (`streamPause`): no video or sound goes out until it's back.
    private var isPaused = false { didSet { fastPath.setPaused(isPaused) } }
    /// Sound was on (or asked for) when the pause began, so the resume starts it again, fresh.
    private var audioResumes = false
    /// The clipboard as the session started has gone to the device (once; capture restarts don't resend it).
    private var sentInitialClipboard = false
    /// The client said it can open a file channel; only then is a token issued.
    private var clientTakesFiles = false
    private let attachTokens: AttachTokenRegistry<HostSession>
    /// The address the session came from; the file channel must come from the same one.
    let peerHost: String
    private var fileEngine: FileTransferEngine?
    private var clientName = "iPad"
    /// The client's hardware model from its hello ("iPad16,6", "Mac16,1"): a Mac client keeps
    /// received files in Downloads, an iPad in Files.
    private var clientModel = ""
    /// The client's key fingerprint: which iPad this is across connections.
    private var clientKey = ""
    /// The same fingerprint from the moment the device says hello, before it has signed in, so a
    /// device removed mid-handshake is found too.
    private var helloKey = ""
    /// Tells the controller a file channel is up (for the menu, notifications, and sending).
    private let onFileChannel: @Sendable (HostFileChannel) -> Void
    /// Tells the controller who is watching once a screen session is authenticated (for the menu).
    private let onStreaming: @Sendable (HostSession, _ name: String, _ model: String, _ key: String) -> Void
    /// Tells the controller the handshake is over, so it stops counting this session as pending.
    private let onAuthenticated: @Sendable (HostSession) -> Void
    /// One screen at a time (`ScreenHandoff`): nil leaves other devices' screens alone (tests).
    private let handoff: ScreenHandoff?
    /// `--capture-fails-for` (DEBUG): capture fails until then.
    private var captureFailsUntil: ContinuousClock.Instant?
    /// The device subscribed to the running apps (`appCommand`).
    private var appsSubscribed = false
    /// The device asked for Fill Windows, text focus, or window traffic-light buttons (`windowOptions`).
    private var usesWindowAssist = false
    /// Where the active single-finger touch or button press began (display points), so a drag,
    /// scroll or multi-touch gesture cancels `WindowAssist`'s click-focus check instead of popping
    /// up the device's keyboard mid-scroll.
    private var activePressOrigin: (touchID: UInt8?, point: CGPoint)? {
        didSet { fastPath.setTracksPress(activePressOrigin != nil) }
    }
    private static let tapSlop: Double = 14
    /// The device asked for visible traffic-light button rects (`windowOptions.reportWindowButtons`).
    private var wantsWindowButtons = false
    private var wantsPrompts = false
    private var focusedAppBundleID: String?
    private var supportsAppMode: Bool { env.platform == .macOS && env.apps != nil && env.windows != nil && env.accessibilityGranted() }
    /// Sends the icons the device asked for, one at a time behind the video (`sendIcons`).
    private var iconSender: Task<Void, Never>?
    private var sizedIconSender: Task<Void, Never>?
    private var sizedIconQueue: [(id: String, pixels: Int)] = []
    /// The device hears about agents (`agentState`).
    private var agentsSubscribed = false
    /// When the next key press may go out after a `textInput`: typed text travels on CGEvents while
    /// keys can travel on Virtual HID, and pasted text triggers an async ⌘V read in Electron apps.
    private var textSettleDeadline: ContinuousClock.Instant?
    /// When typed text may go out after a key, for the same reason: text posted right behind a
    /// Virtual HID Backspace reaches the app first, and the Backspace then deletes the new text.
    private var keySettleDeadline: ContinuousClock.Instant?
    static let typeTextSettleDelay: Duration = .milliseconds(60)
    static let pasteSettleDelay: Duration = .milliseconds(150)
    /// The device or Mac ended this session deliberately (`.disconnect`, Disconnect in the menu,
    /// or device revoked), so a virtual display goes away immediately instead of holding `releaseGrace`.
    private var endedDeliberately = false
    /// Suppresses repeated `admitsInput` rejections per session while preserving first drop,
    /// 1/min reminder, and recovery with suppressed count.
    private var inputRejectSuppressor = LogRepeatSuppressor()

    init(channel: MessageChannel, identity: DeviceIdentity, trust: any HostTrust, environment: HostEnvironment,
         peerDescription: String, peerHost: String, reach: PeerReach = .tailnet,
         attachTokens: AttachTokenRegistry<HostSession>, onFileChannel: @escaping @Sendable (HostFileChannel) -> Void,
         onStreaming: @escaping @Sendable (HostSession, String, String, String) -> Void = { _, _, _, _ in },
         onAuthenticated: @escaping @Sendable (HostSession) -> Void = { _ in },
         handoff: ScreenHandoff? = nil,
         onEnded: @escaping @Sendable (HostSession) -> Void) {
        self.channel = channel
        self.handoff = handoff
        self.onAuthenticated = onAuthenticated
        self.identity = identity
        self.trust = trust
        self.env = environment
        let power = environment.makePower()
        self.power = power
        self.lockMonitor = environment.makeStatusMonitor()
        self.lifecycle = CaptureLifecycle(restartsByDisplayID: environment.screen.canRestartByDisplayID)
        self.peerDescription = peerDescription
        self.reach = reach
        self.peerHost = peerHost
        self.attachTokens = attachTokens
        self.onFileChannel = onFileChannel
        self.onStreaming = onStreaming
        self.onEnded = onEnded
        let pipeline = VideoPipeline(channel: channel, backlog: videoBacklog, clock: environment.clock)
        self.videoPipeline = pipeline
        self.fastPath = InboundFastPath(channel: channel, videoPipeline: pipeline, power: power, agents: environment.agents, liveMic: environment.liveMic)
        self.fastPath.setHolder(ObjectIdentifier(self))
    }

    private var now: ContinuousClock.Instant { env.clock.now }

    /// Runs the session on a started channel whose first message, `hello`, the controller has
    /// already read (it reads one message to tell sessions from file channels).
    func run(hello: Hello) async {
        videoPipeline.setSessionCallbacks(
            onFrameArrived: { [weak self] epoch in
                guard let self else { return }
                Task { await self.firstFrameArrived(epoch: epoch) }
            },
            onEncoderWorked: { [weak self] epoch in
                guard let self else { return }
                Task { await self.encoderWorked(epoch: epoch) }
            },
            onEncoderFailed: { [weak self] reason, epoch in
                guard let self else { return }
                Task { await self.encoderFailed(reason: reason, epoch: epoch) }
            },
            onStartStallWatch: { [weak self] epoch in
                guard let self else { return }
                Task { await self.watchStall(epoch: epoch) }
            },
            onStartSharpenWatch: { [weak self] epoch in
                guard let self else { return }
                Task { await self.watchSharpen(epoch: epoch) }
            },
            onStartStillWatch: { [weak self] epoch in
                guard let self else { return }
                Task { await self.watchStill(epoch: epoch) }
            }
        )
        // A peer that says hello and then nothing (or never signs in) would otherwise hold a
        // session, and its buffers, open for as long as it liked; the whole handshake gets one limit.
        let deadline = Task { [channel, clock = env.clock] in
            do { try await clock.sleep(for: Self.handshakeLimit) } catch { return }
            await channel.close()
        }
        do {
            log.info("channel ready; handshaking")
            let authenticated = try await handshake(hello)
            deadline.cancel()
            if authenticated {
                onAuthenticated(self)
                if state == .filesOnly { try await filesOnlyLoop() } else { try await receiveLoop() }
            }
        } catch {
            deadline.cancel()
            log.error("session error: \(error)")
        }
        log.notice("session ended (\(String(describing: self.state), privacy: .public))")
        let immediate = endedDeliberately || fastPath.sawPeerDisconnect || channel.hasPendingDisconnect()
        await teardown(immediateDisplayRelease: immediate)
    }

    /// How long a connection has from its `hello` to a successful `authResult`.
    static let handshakeLimit: Duration = .seconds(15)

    // MARK: Handshake

    /// `SessionAdmission` judges the hello and the device's answer; this sends what it says and
    /// sets up the kind of session it admitted.
    private func handshake(_ hello: Hello) async throws -> Bool {
        // Known from the first moment, with nothing awaited before the trust store is asked: a
        // removal either finds this session by it (`endIfClient`) or has already happened.
        helloKey = DeviceIdentity.fingerprint(of: hello.clientPublicKey)
        let begin = try SessionAdmission.begin(hello: hello, identity: identity, hostName: env.hostName, platform: env.platform,
                                               isPaired: trust.isTrusted(hello.clientPublicKey), peer: reach,
                                               linkStatus: hello.pairingLink.map { trust.pairingLinkStatus(id: $0) } ?? .unavailable,
                                               peerTailnetName: { reach == .tailnet ? env.peers?.userName(ofPeer: peerDescription) : nil })
        guard case .challenged(let challenge, let pending) = begin else {
            if case .refused(let result) = begin {
                try await channel.send(.authResult(result))
                log.error("refused a \(String(describing: self.reach), privacy: .public) connection: \(result.message ?? "", privacy: .public)")
            }
            throw SessionError.versionMismatch
        }
        // Install the inline fast-path gate before sending the challenge: the client cannot send
        // `authenticate` or any post-auth traffic until it receives `challenge.nonce`, so every
        // subsequent message is tracked by `fastPath` in strict wire FIFO order.
        let fastPath = self.fastPath
        channel.setFastPathHandler { message in fastPath.tryConsume(message) }
        if let keys = pending.sessionKeys {
            // Everything after the challenge is sealed; the device's answer already is.
            sessionKeys = keys
            try await channel.send(.challenge(challenge), thenEncryptWith: keys)
        } else {
            try await channel.send(.challenge(challenge))
        }
        let authMessage = try await channel.receive()
        fastPath.finishSlowMessage()
        guard case let .authenticate(auth)? = authMessage else { throw SessionError.badHandshake }
        let kind: SessionAdmission.Kind
        switch pending.finish(auth, pairing: trust) {
        case .refused(let result, let delay):
            if delay > .zero { try? await env.clock.sleep(for: delay) }
            try await channel.send(.authResult(result))
            if result.status == .pairingRequired || result.status == .badPairingCode { return false }
            throw SessionError.authFailed
        case .admitted(let admitted, _):
            kind = admitted
        }
        // Signed in: full-size frames from here (clipboard, files).
        await channel.liftFrameLimit()
        if kind != .availabilityCheck { nameFromTailnet(DeviceIdentity.fingerprint(of: hello.clientPublicKey)) }
        // Dictation kinds are new, so they're advertised only to a client that said it knows them.
        if kind == .screen || kind == .inputOnly, hello.features?.dictation == true, let dictation = env.dictation {
            dictationEngines = await dictation.availableEngines()
        }
        if kind == .screen, env.platform == .macOS, env.windows != nil, !env.accessibilityGranted() {
            log.notice("App Mode unavailable: Accessibility permission is required for window filling and tracking")
        }
        let abilities = SessionAdmission.HostAbilities(platform: env.platform, screenRecordingGranted: env.screenRecordingGranted(),
                                                       accessibilityGranted: env.accessibilityGranted(),
                                                       canManageVirtualDisplay: env.screen.canManageVirtualDisplay, dictationEngines: dictationEngines,
                                                       naturalScroll: env.naturalScroll(), inputOnlyAndStylus: true, streamPause: true,
                                                       appsAndWindows: env.apps != nil && env.windows != nil, siri: env.openSiri != nil,
                                                       search: env.openSearch != nil,
                                                       agents: env.agents?.isOn == true, cursorVisibility: env.platform == .macOS,
                                                       stillFrame: env.platform == .macOS, touch: env.takesTouch(isLoopbackPeer),
                                                       windowButtons: env.platform == .macOS && env.windows != nil,
                                                       promptFocus: env.platform == .macOS && env.windows != nil,
                                                       appMode: supportsAppMode,
                                                       liveMic: env.platform == .macOS && env.liveMic != nil,
                                                       model: env.model)

        switch kind {
        case .availabilityCheck:
            try await channel.send(.authResult(SessionAdmission.availabilityResult(host: abilities)))
            return false // Never enumerate displays, start capture, or access the clipboard for a probe.

        case .filesOnly:
            // Files need no Screen Recording grant and no display: just the file channel's ticket.
            clientTakesFiles = true
            clientName = hello.clientName
            clientModel = hello.deviceModel
            clientKey = DeviceIdentity.fingerprint(of: hello.clientPublicKey)
            let token = attachTokens.issue(for: self, peer: peerHost)
            fileToken = token
            let caps = SessionAdmission.capabilities(for: .filesOnly, hello: hello, host: abilities)
            try await channel.send(.authResult(AuthResult(status: .ok, sessionToken: token,
                                                          capabilities: caps,
                                                          hostModel: env.model)))
            // Removed from this Mac while the answer was going out: the channel is closing.
            guard state == .handshaking else { return false }
            state = .filesOnly
            log.info("files-only session authenticated (\(caps.diagnosticSummary(sessionKind: "filesOnly"), privacy: .public))")
            return true

        case .screen, .window:
            if let refusal = SessionAdmission.screenRefusal(host: abilities) {
                try await channel.send(.authResult(refusal))
                throw SessionError.authFailed
            }
            // One screen at a time: another device's screen session hands over to this one and
            // releases its display before this session picks one.
            if kind == .window {
                guard let make = env.makeWindowSession else {
                    try await channel.send(.authResult(AuthResult(status: .denied, message: "Update Casement Host on the Mac to open a window.")))
                    return false
                }
                windowSession = make()
                lifecycle = CaptureLifecycle(restartsByDisplayID: false)
            } else if let handoff {
                guard await handoff.claim(self, name: hello.clientName, model: hello.deviceModel),
                      state == .handshaking else { return false }
            }
            // A sleeping display lists no displays or windows at all, so wake it before looking.
            // Window sessions still skip `power.keepAwake()` so an idle window allows display sleep.
            if power.isDisplayAsleep { await wakeDisplayForStreaming() }
            let displays = kind == .screen ? try await env.screen.displays() : nil
            guard state == .handshaking else { return false }
            clientTakesAudio = hello.features?.macAudio == true
            clientTakesLiveMic = kind == .screen && hello.features?.liveMic == true && abilities.liveMic
            clientTakesFiles = hello.features?.fileTransfer == true
            clientTakesStillFrame = hello.features?.stillFrame == true && abilities.stillFrame
            clientName = hello.clientName
            clientModel = hello.deviceModel
            clientKey = DeviceIdentity.fingerprint(of: hello.clientPublicKey)
            // The file channel's ticket in: single use, from this address only, gone with the session.
            let token = clientTakesFiles ? attachTokens.issue(for: self, peer: peerHost) : nil
            fileToken = token
            let caps = SessionAdmission.capabilities(for: kind, hello: hello, host: abilities)
            if kind == .screen, let asked = auth.selectDisplay {
                askedAtSignIn = asked
                fastPath.beginSlowMessage() // before the device can send anything that must land after it
            }
            try await channel.send(.authResult(AuthResult(status: .ok, sessionToken: token, displays: displays,
                                                          capabilities: caps,
                                                          hostModel: env.model, displaySelected: askedAtSignIn == nil ? nil : true)))
            // Removed from this Mac while the answer was going out: the channel is closing.
            guard state == .handshaking else { return false }
            state = .streaming
            onStreaming(self, trust.name(ofFingerprint: clientKey) ?? hello.clientName, hello.deviceModel, clientKey)
            log.info("client authenticated (\(caps.diagnosticSummary(sessionKind: kind == .window ? "window" : "screen"), privacy: .public))")
            if kind == .window { return true }
            if clientTakesLiveMic, let liveMic = env.liveMic {
                let channel = self.channel
                liveMic.subscribe(ObjectIdentifier(self)) { status in
                    channel.sendDetached(.liveMicStatus(status))
                }
                channel.sendDetached(.liveMicStatus(liveMic.status(for: ObjectIdentifier(self))))
            }
            if hello.features?.curtain == true, let curtain = env.curtain {
                let channel = self.channel
                let adopted = await curtain.adopt(ObjectIdentifier(self)) { status in
                    channel.sendDetached(.curtainStatus(status))
                }
                guard state == .streaming else { // removed while adopting
                    if adopted { await curtain.sessionEnded(ObjectIdentifier(self)) }
                    return false
                }
                if adopted { channel.sendDetached(.curtainStatus(CurtainStatus(isUp: true))) }
            }
            if hello.features?.agents == true, let agents = env.agents, agents.isOn {
                agentsSubscribed = true
                let channel = self.channel
                await agents.subscribe(ObjectIdentifier(self)) { state in channel.sendDetached(.agentState(state)) }
                if state != .streaming { await agents.unsubscribe(ObjectIdentifier(self)) } // ended meanwhile
            }
            return true

        case .inputOnly:
            if let refusal = SessionAdmission.inputOnlyRefusal(host: abilities) {
                try await channel.send(.authResult(refusal))
                throw SessionError.authFailed
            }
            clientName = hello.clientName
            clientModel = hello.deviceModel
            clientKey = DeviceIdentity.fingerprint(of: hello.clientPublicKey)
            isInputOnly = true
            fastPath.setInputOnly(true)
            // No display list (that would need Screen Recording) and no capture: positions are
            // the pointer's own from here on.
            if let makeInputSink = env.makeInputSink {
                let sink = makeInputSink(.zero, isLoopbackPeer)
                sink.followPointer()
                injector = sink
            }
            startClipboard()
            let caps = SessionAdmission.capabilities(for: .inputOnly, hello: hello, host: abilities)
            try await channel.send(.authResult(AuthResult(status: .ok,
                                                          capabilities: caps,
                                                          hostModel: env.model)))
            // Removed from this Mac while the answer was going out: the channel is closing.
            guard state == .handshaking else { return false }
            state = .streaming
            onStreaming(self, trust.name(ofFingerprint: clientKey) ?? hello.clientName, hello.deviceModel, clientKey)
            log.info("input-only session authenticated (\(caps.diagnosticSummary(sessionKind: "inputOnly"), privacy: .public))")
            return true
        }
    }

    // MARK: Message loop

    private func deviceSelected(_ select: SelectDisplay) async {
        if captureFailsUntil == nil, let failsFor = env.captureFailsFor {
            captureFailsUntil = now + failsFor
            log.info("--capture-fails-for: capture fails for \(failsFor.components.seconds, privacy: .public) s")
        }
        await dispatch(.selectionRequested(select))
    }

    /// Every message is handled only while the session is streaming: a teardown from elsewhere
    /// (the device was removed) closes the channel first, and anything this loop was in the middle
    /// of awaiting checks the state again before it acts.
    private func receiveLoop() async throws {
        if let asked = askedAtSignIn {
            // As if the selectDisplay had been the first message.
            askedAtSignIn = nil
            defer { fastPath.finishSlowMessage() }
            await deviceSelected(asked)
        }
        while state == .streaming, let message = try await channel.receive() {
            defer { fastPath.finishSlowMessage() }
            guard state == .streaming, !windowEnding else { return }
            if windowSession != nil {
                // No desktop commands, display requests, agent approvals, virtual touch, apps,
                // dictation or other present or future desktop features on this connection.
                switch message {
                case .windowRequest, .ping, .disconnect: break
                case .hostCommand(let command) where command.command == .releaseAllInput: break
                case .keyEvent, .textInput, .pointerEvent, .scrollEvent, .clipboard, .qualityFeedback,
                     .requestKeyframe, .windowOptions, .streamPause, .audioRequest:
                    guard windowID != nil else { continue }
                default: continue
                }
            }
            switch message {
            case .windowRequest(let request):
                try await handleWindowRequest(request)
            case .selectDisplay where isInputOnly, .curtainRequest where isInputOnly, .audioRequest where isInputOnly,
                 .appCommand where isInputOnly, .windowOptions where isInputOnly, .windowButtonAction where isInputOnly,
                 .liveMicControl where isInputOnly, .liveMicAudio where isInputOnly:
                break // nothing to show or hear
            case .selectDisplay(let select):
                await deviceSelected(select)
            case .pointerEvent(let event):
                videoPipeline.noteInput()
                env.agents?.humanInput()
                if admitsInput(isRelease: event.action == .up) { injector?.handle(event) }
                if usesWindowAssist {
                    switch event.action {
                    case .down:
                        activePressOrigin = (nil, CGPoint(x: Double(event.x), y: Double(event.y)))
                        // Where the injector presses: the display's origin plus the event's display points.
                        let point = streamFacts.map { CGPoint(x: $0.display.originX + Double(event.x), y: $0.display.originY + Double(event.y)) }
                        env.windows?.clicked(ObjectIdentifier(self), at: point)
                    case .move:
                        if let origin = activePressOrigin, origin.touchID == nil,
                           hypot(Double(event.x) - origin.point.x, Double(event.y) - origin.point.y) > Self.tapSlop {
                            activePressOrigin = nil
                            env.windows?.cancelClick(ObjectIdentifier(self))
                        }
                    case .up:
                        if activePressOrigin?.touchID == nil { activePressOrigin = nil }
                    case .moveBy:
                        break
                    }
                }
            case .scrollEvent(let event):
                videoPipeline.noteInput()
                env.agents?.humanInput()
                if admitsInput(isRelease: false) { injector?.handle(event) }
                if usesWindowAssist {
                    activePressOrigin = nil
                    env.windows?.cancelClick(ObjectIdentifier(self))
                }
            case .keyEvent(let event):
                videoPipeline.noteInput()
                env.agents?.humanInput()
                if event.isDown, let deadline = textSettleDeadline {
                    textSettleDeadline = nil
                    if deadline > now {
                        try? await env.clock.sleep(for: deadline - now)
                        guard state == .streaming else { return }
                    }
                }
                if admitsInput(isRelease: !event.isDown) {
                    injector?.handle(event)
                    keySettleDeadline = now + Self.typeTextSettleDelay
                    if event.mayMoveFocus, usesWindowAssist {
                        env.windows?.keyPressed(ObjectIdentifier(self), checkFocus: true)
                    }
                }
                #if DEBUG
                // A synthetic host has no injector: say what arrived, so a test can check the keys
                // a device sent (its shortcuts and app keys).
                if injector == nil {
                    log.info("synthetic key \(String(format: "0x%02X", event.keyCode), privacy: .public) \(event.isDown ? "down" : "up", privacy: .public) modifiers \(event.modifiers.rawValue, privacy: .public)")
                }
                #endif
            case .stylusEvent(let event):
                videoPipeline.noteInput()
                env.agents?.humanInput()
                if admitsInput(isRelease: event.phase == .up || event.phase == .leave) { injector?.handle(event) }
            case .touchEvent(let event):
                videoPipeline.noteInput()
                env.agents?.humanInput()
                let lifting = event.contacts.allSatisfy { $0.phase == .up || $0.phase == .cancel }
                if admitsInput(isRelease: lifting) { injector?.handle(event) }
                if usesWindowAssist {
                    if event.contacts.count > 1 {
                        // Multi-finger gesture (scroll, pinch): never a single-finger tap into a field.
                        activePressOrigin = nil
                        env.windows?.cancelClick(ObjectIdentifier(self))
                    } else if let contact = event.contacts.first {
                        switch contact.phase {
                        case .down:
                            activePressOrigin = (contact.id, CGPoint(x: Double(contact.x), y: Double(contact.y)))
                            // A finger landing is a press for the text-field keyboard and window assist.
                            let point = streamFacts.map { CGPoint(x: $0.display.originX + Double(contact.x), y: $0.display.originY + Double(contact.y)) }
                            env.windows?.clicked(ObjectIdentifier(self), at: point)
                        case .move:
                            if let origin = activePressOrigin, origin.touchID == contact.id,
                               hypot(Double(contact.x) - origin.point.x, Double(contact.y) - origin.point.y) > Self.tapSlop {
                                activePressOrigin = nil
                                env.windows?.cancelClick(ObjectIdentifier(self))
                            }
                        case .up:
                            if activePressOrigin?.touchID == contact.id { activePressOrigin = nil }
                        case .cancel:
                            activePressOrigin = nil
                            env.windows?.cancelClick(ObjectIdentifier(self))
                        }
                    }
                }
                #if DEBUG
                // A synthetic host has no touchscreen: say what arrived, so a test can check it.
                if injector == nil {
                    let summary = event.contacts.map { "\($0.id):\($0.phase)@\(String(format: "%.1f,%.1f", $0.x, $0.y))" }.joined(separator: " ")
                    log.info("synthetic touch [\(summary, privacy: .public)] modifiers \(event.modifiers.rawValue, privacy: .public)")
                }
                #endif
            case .textInput(let input):
                env.agents?.humanInput()
                videoPipeline.interruptStill()
                guard admitsInput(isRelease: false), let injector else { break }
                // More than one key event's worth (a dictation, a paste from the iPad) is pasted:
                // Chromium and Electron apps drop keys from a fast burst of typed text.
                if input.text.utf16.count > 16, let clipboard {
                    await clipboard.paste(input.text) { injector.pressPaste() }
                    textSettleDeadline = now + Self.pasteSettleDelay
                } else {
                    if let deadline = keySettleDeadline {
                        keySettleDeadline = nil
                        if deadline > now {
                            try? await env.clock.sleep(for: deadline - now)
                            guard state == .streaming else { return }
                            // The window may have paused meanwhile, and typing would raise it.
                            guard admitsInput(isRelease: false) else { break }
                        }
                    }
                    injector.typeText(input.text)
                    textSettleDeadline = now + Self.typeTextSettleDelay
                }
            case .clipboard(let payload):
                // Awaited, so a ⌘V the client sends right behind its clipboard pastes this one.
                if !windowInputPaused, let clipboard {
                    let written = await clipboard.apply(payload)
                    if !written, windowSession != nil {
                        // Never let the queued ⌘V paste an earlier, unrelated item.
                        await endBecause(WindowEndReason.pasteRefused.rawValue)
                        return
                    }
                }
            case .qualityFeedback(let feedback):
                let waiting = videoBacklog.takePeak()
                let backlogged = waiting >= SendBacklog.fullAt
                if backlogged { log.info("send backlog: \(waiting) video frames waiting for the network") }
                if let stats = videoPipeline.apply(feedback: feedback, backlogged: backlogged) {
                    reportBitrate(stats)
                }
            case .requestKeyframe:
                requestKeyframe()
            case .hostCommand(let command):
                await handle(command.command)
            case .viewportChanged:
                // Geometry is immutable for the life of a connection; a viewport change forces a keyframe.
                requestKeyframe()
            case .ping(let ping):
                channel.sendDetached(.pong(Pong(echoNanos: ping.sentAtNanos)))
            case .dictationControl(let control):
                handleDictation(control)
            case .micAudio(let audio):
                _ = dictationClips.append(audio)
            case .liveMicControl(let control):
                handleLiveMicControl(control)
            case .liveMicAudio(let audio):
                guard clientTakesLiveMic, windowSession == nil, !isInputOnly, let liveMic = env.liveMic else { break }
                if lockMonitor.currentStatus().isScreenLocked {
                    stopLiveMic(notify: true, state: .unavailable, message: "Unlock the Mac to use Live Mic.")
                    break
                }
                liveMic.write(audio, for: ObjectIdentifier(self))
            case .audioRequest(let request):
                guard clientTakesAudio else { break } // never send audio kinds to a client that didn't ask for them
                if isPaused {
                    // Kept for the resume; nothing plays to a device that's away.
                    audioResumes = request.enabled
                    if !request.enabled { await stopAudio() }
                } else if request.enabled { startAudio() } else { await stopAudio() }
            case .curtainRequest(let request):
                await handleCurtain(request.enabled)
            case .streamPause(let pause):
                guard !isInputOnly else { break } // nothing streams to pause
                await setPaused(pause.paused)
            case .appCommand(let command):
                await handleApps(command)
            case .windowOptions(let options):
                await handleWindowOptions(options)
            case .windowButtonAction(let action):
                guard windowSession == nil, !isInputOnly, wantsWindowButtons, let windows = env.windows else { break }
                await windows.performWindowButtonAction(action, for: ObjectIdentifier(self))
            case .agentControl(let control):
                // Pause, Resume and approvals come from the people at their devices, never an agent.
                if let agents = env.agents, agents.isOn { await agents.control(control, from: clientName) }
            case .disconnect:
                endedDeliberately = true
                return
            default:
                break
            }
        }
    }

    /// Raises or lowers the curtain and says how that went. A host with no curtain (synthetic)
    /// only pretends: there's no real desktop behind its picture.
    private func handleCurtain(_ enabled: Bool) async {
        var status = CurtainStatus(isUp: enabled)
        if let curtain = env.curtain {
            let channel = self.channel
            let problem = await curtain.set(enabled, for: ObjectIdentifier(self), fromThisComputer: isLoopbackPeer) { status in
                channel.sendDetached(.curtainStatus(status))
            }
            guard state == .streaming else {
                // The session ended while the curtain was going up: nobody's left to hold it.
                await curtain.sessionEnded(ObjectIdentifier(self))
                return
            }
            if let problem { status = CurtainStatus(isUp: false, unavailable: problem) }
        }
        guard state == .streaming else { return }
        log.info("curtain request \(enabled): up \(status.isUp)")
        channel.sendDetached(.curtainStatus(status))
    }

    /// The Apps rail: the list while the device is subscribed, icons it lacks, and activating,
    /// hiding or quitting an app. Nothing without `env.apps` (never advertised then).
    private func handleApps(_ command: AppCommand) async {
        guard let apps = env.apps else { return }
        let holder = ObjectIdentifier(self)
        switch command.action {
        case .subscribe:
            guard !appsSubscribed else { return }
            appsSubscribed = true
            let channel = self.channel
            await apps.subscribe(holder) { list in channel.sendDetached(.appList(AppList(apps: list))) }
            if state != .streaming { await apps.unsubscribe(holder) } // ended meanwhile
        case .unsubscribe:
            guard appsSubscribed else { return }
            appsSubscribed = false
            await apps.unsubscribe(holder)
        case .icons:
            var ids = command.iconIDs ?? []
            if ids.isEmpty, supportsAppMode, let id = command.bundleID, !id.isEmpty { ids = [id] }
            sendIcons(ids, pixels: supportsAppMode ? command.pixels : nil)
        case .open:
            guard supportsAppMode, let id = command.bundleID, !id.isEmpty else { return }
            let result = await apps.open(bundleID: id)
            guard state == .streaming, focusedAppBundleID == id else { return }
            await env.windows?.appOpened(id, state: result, for: holder)
        case .activate, .hide, .quit:
            guard let pid = command.pid else { return }
            log.info("app \(command.action.rawValue, privacy: .public) pid \(pid) \(command.bundleID ?? "", privacy: .public)")
            await apps.perform(command.action, pid: pid, bundleID: command.bundleID)
            if state == .streaming, focusedAppBundleID != nil { await updateFocusReporting() }
        default:
            break // a newer device's action
        }
    }

    /// Icons go one at a time, each awaited into the connection before the next, so a rail of
    /// thirty never queues ahead of video. Large icons have their own bounded serial queue
    /// so a pinned app can request its icon while the rail is still loading.
    private func sendIcons(_ ids: [String], pixels: Int?) {
        guard let apps = env.apps, !ids.isEmpty else { return }
        if let pixels, pixels > 120 {
            for id in ids.prefix(4) where sizedIconQueue.count < 8 {
                if !sizedIconQueue.contains(where: { $0.id == id && $0.pixels == pixels }) {
                    sizedIconQueue.append((id, pixels))
                }
            }
            if sizedIconSender == nil {
                sizedIconSender = Task { [weak self] in await self?.drainSizedIcons() }
            }
            return
        }
        iconSender?.cancel()
        let channel = self.channel
        iconSender = Task { [clock = env.clock] in
            for id in ids.prefix(64) {
                guard !Task.isCancelled else { return }
                guard let png = await apps.icon(id, pixels: pixels) else { continue }
                guard !Task.isCancelled else { return }
                do {
                    try await channel.send(.appIcon(AppIcon(iconID: id, png: png)))
                    try await clock.sleep(for: .milliseconds(8))
                } catch { return }
            }
        }
    }

    private func drainSizedIcons() async {
        defer { sizedIconSender = nil }
        while !sizedIconQueue.isEmpty, !Task.isCancelled, state == .streaming {
            let (id, pixels) = sizedIconQueue.removeFirst()
            guard let png = await env.apps?.icon(id, pixels: pixels) else { continue }
            guard !Task.isCancelled, state == .streaming else { return }
            do {
                try await channel.send(.appIcon(AppIcon(iconID: id, png: png)))
                try await env.clock.sleep(for: .milliseconds(8))
            } catch { return }
        }
    }

    private func updateFocusReporting(forcePromptSnapshot: Bool = false, forceAppSnapshot: Bool = false) async {
        guard state == .streaming, let windows = env.windows, let display = streamFacts?.display else { return }
        let channel = self.channel
        let status = lockMonitor.currentStatus()
        let report = wantsPrompts && !isPaused && status.isDisplayAsleep != true
        let request = HostFocusRequest(display: display, reportPrompts: report, forcePromptSnapshot: forcePromptSnapshot,
                                       forceAppSnapshot: forceAppSnapshot,
                                       secureInput: status.isSecureInputActive,
                                       bundleID: focusedAppBundleID,
                                       onPrompts: { channel.sendDetached(.promptFocus($0)) },
                                       onApp: { channel.sendDetached(.appFocus($0)) })
        let holder = ObjectIdentifier(self)
        await windows.setFocus(report || focusedAppBundleID != nil ? request : nil, for: holder)
        if state != .streaming { await windows.sessionEnded(holder) }
    }

    private func handleWindowOptions(_ options: WindowOptions) async {
        if let shows = options.showsCursor, shows != wantsShowsCursor {
            wantsShowsCursor = shows
            log.info("pointer \(shows ? "shown" : "hidden", privacy: .public) in the picture")
            capture?.updateShowsCursor(shows)
            // A still already on the device shows the pointer as it was: take another.
            videoPipeline.clearStillTakenOverAndInterrupt()
        }
        guard windowSession == nil, let windows = env.windows else { return }
        var options = options
        if !supportsAppMode {
            options.ignoreStageManager = nil
            options.focusedAppBundleID = nil
        }
        if env.platform != .macOS { options.reportPromptFocus = nil }
        let hadFocus = wantsPrompts || focusedAppBundleID != nil
        wantsPrompts = options.reportPromptFocus ?? wantsPrompts
        focusedAppBundleID = options.focusedAppBundleID.flatMap { $0.isEmpty ? nil : $0 }
        usesWindowAssist = true
        log.info("window options: ignoreStageManager \(options.ignoreStageManager.map { $0 ? "on" : "off" } ?? "unchanged", privacy: .public), focusedAppBundleID \(focusedAppBundleID ?? "", privacy: .private(mask: .hash)), reportPromptFocus \(wantsPrompts)")
        log.info("window options: fill \(options.fillWindows.map { $0 ? "on" : "off" } ?? "unchanged", privacy: .public) text focus \(options.reportTextFocus.map { $0 ? "on" : "off" } ?? "unchanged", privacy: .public) window buttons \(options.reportWindowButtons.map { $0 ? "on" : "off" } ?? "unchanged", privacy: .public)")
        let channel = self.channel
        await windows.set(options, for: ObjectIdentifier(self)) { focused in
            channel.sendDetached(.textFocus(TextFocus(isTextField: focused)))
        }
        guard state == .streaming else { await windows.sessionEnded(ObjectIdentifier(self)); return }
        if hadFocus || wantsPrompts || focusedAppBundleID != nil {
            await updateFocusReporting(forcePromptSnapshot: wantsPrompts, forceAppSnapshot: focusedAppBundleID != nil)
        }
        guard state == .streaming else { return }
        if let reportButtons = options.reportWindowButtons {
            wantsWindowButtons = reportButtons
            let display = reportButtons ? streamFacts?.display : nil
            await windows.setWindowButtons(display: display, enabled: reportButtons, for: ObjectIdentifier(self)) { snapshot in
                channel.sendDetached(.windowButtons(snapshot))
            }
        }
        if state != .streaming { await windows.sessionEnded(ObjectIdentifier(self)) }
    }

    /// The curtain's windows came or went: the capture's filter follows.
    func curtainWindowsChanged() async {
        await capture?.refreshFilter()
    }

    private var isLoopbackPeer: Bool { peerHost == "::1" || peerHost.hasPrefix("127.") }

    /// A files-only session's primary connection: it only keeps the session (and its token) alive.
    /// Anything that would touch the screen, input, audio, or clipboard is ignored.
    private func filesOnlyLoop() async throws {
        var ignored = 0
        while state == .filesOnly, let message = try await channel.receive() {
            defer { fastPath.finishSlowMessage() }
            switch message {
            case .ping(let ping):
                channel.sendDetached(.pong(Pong(echoNanos: ping.sentAtNanos)))
            case .disconnect:
                endedDeliberately = true
                return
            default:
                ignored += 1
                if ignored == 1 { log.error("files-only session ignoring \(String(describing: message.kind), privacy: .public)") }
            }
        }
    }

    // MARK: Streaming

    private func handleWindowRequest(_ request: WindowRequest) async throws {
        guard let windowSession else { return }
        do {
            if let iconIDs = request.iconIDs, request.id == nil, request.launchAppID == nil {
                guard windowID == nil else { return }
                sendWindowIcons(iconIDs, from: windowSession)
                return
            }
            if let appID = request.launchAppID, request.id == nil {
                guard windowID == nil, (1...120).contains(request.targetFPS) else {
                    throw WindowSessionError.unavailable
                }
                windowIconSender?.cancel()
                windowIconSender = nil
                if power.isDisplayAsleep { await wakeDisplayForStreaming() }
                let opened = try await windowSession.launch(appID)
                guard state == .streaming, !windowEnding else { return }
                if opened {
                    windowID = appID
                    pendingResize = request.resize
                    let selection = SelectDisplay(selection: .display(0), targetFPS: request.targetFPS, quality: request.quality,
                                                  preferredCodec: request.preferredCodec)
                    await dispatch(.selectionRequested(selection))
                } else {
                    let list = try await windowSession.list()
                    guard state == .streaming, !windowEnding else { return }
                    try await channel.send(.windowList(list))
                }
                return
            }
            guard let id = request.id else {
                guard windowID == nil else { return }
                windowIconSender?.cancel()
                windowIconSender = nil
                if power.isDisplayAsleep { await wakeDisplayForStreaming() }
                let list = try await windowSession.list()
                guard state == .streaming, !windowEnding else { return }
                try await channel.send(.windowList(list))
                return
            }
            guard windowID == nil || windowID == id, (1...120).contains(request.targetFPS) else {
                throw WindowSessionError.unavailable
            }
            if request.bringForward == true {
                guard windowID == id, windowPaused else { return }
                await windowSession.bringForward()
                return
            }
            windowIconSender?.cancel()
            windowIconSender = nil
            windowID = id
            pendingResize = request.resize
            // The lifecycle still manages retries and encoder pressure. Its display selector
            // never reaches HostScreen in this mode, including on a wake or watchdog retry.
            let selection = SelectDisplay(selection: .display(0), targetFPS: request.targetFPS, quality: request.quality,
                                          preferredCodec: request.preferredCodec)
            await dispatch(.selectionRequested(selection))
        } catch is WindowSessionError {
            await windowChanged(.unavailable)
        }
    }

    private func sendWindowIcons(_ ids: [String], from windowSession: any HostWindowSession) {
        windowIconSender?.cancel()
        guard !ids.isEmpty else { windowIconSender = nil; return }
        let channel = self.channel
        windowIconSender = Task { [clock = env.clock] in
            for id in ids.prefix(24) {
                guard !Task.isCancelled else { return }
                guard let png = await windowSession.icon(id) else { continue }
                guard !Task.isCancelled else { return }
                do {
                    try await channel.send(.appIcon(AppIcon(iconID: id, png: png)))
                    try await clock.sleep(for: .milliseconds(6))
                } catch { return }
            }
        }
    }

    private func windowChanged(_ change: WindowChange) async {
        guard state == .streaming, !windowEnding, windowSession != nil else { return }
        switch change {
        case .resized:
            if let wanted = lifecycle.wanted { await dispatch(.selectionRequested(wanted)) }
        case .paused(let paused):
            guard windowPaused != paused else { return }
            windowPaused = paused
            if paused {
                injector?.releaseAll()
                videoPipeline.interruptStill()
            } else {
                requestKeyframe()
            }
            var status = lockMonitor.currentStatus()
            status.isWindowPaused = paused
            channel.sendDetached(.hostStatus(status))
        case .unavailable:
            windowEnding = true
            injector?.releaseAll()
            videoPipeline.pause()
            let status = lockMonitor.currentStatus()
            let reason: WindowEndReason
            if status.isScreenLocked { reason = .locked }
            else if status.isDisplayAsleep == true { reason = .asleep }
            else if windowID == nil { reason = .pickerUnavailable }
            else { reason = .unavailable }
            await endBecause(reason.rawValue)
        }
    }

    /// Sets up capture and encoding for `select`. Throws when there's nothing to capture (the
    /// display is asleep: SCK lists none) or capture won't start; callers keep the session.
    @discardableResult
    private func startStreaming(_ select: SelectDisplay) async throws -> (display: DisplayInfo, codec: VideoCodec) {
        let startedAt = MonotonicClock.nanos()
        defer { log.info("stream setup took \((MonotonicClock.nanos() - startedAt) / 1_000_000) ms") }
        await stopCapture()
        guard state == .streaming else { throw SessionError.closed }
        // From here every frame is this target's: a frame from a target before it (which failed)
        // is no credit to this one.
        _ = lifecycle.handle(.captureAttemptBegan, now: now)
        if let captureFailsUntil, now < captureFailsUntil { throw CaptureError.displayNotFound }
        let resolvingEpoch = captureEpoch
        let chosen: DisplayInfo
        let window: WindowTarget?
        if let windowSession {
            guard let windowID, !windowEnding else { throw WindowSessionError.unavailable }
            let resize = pendingResize
            pendingResize = nil
            let target = try await windowSession.resolve(windowID, resize: resize) { [weak self] change in
                Task { await self?.windowChanged(change) }
            }
            guard state == .streaming, !windowEnding else {
                await windowSession.stop()
                throw SessionError.closed
            }
            window = target
            chosen = target.geometry
            windowAudio = target.makeAudio
            windowStillVisible = target.stillVisible
        } else {
            window = nil
            windowStillVisible = nil
            chosen = try await env.screen.resolve(select, for: ObjectIdentifier(self))
        }
        guard state == .streaming else {
            // Ended while displays were listed: the teardown's release ran before this session
            // took the virtual display, so let it go here, or it outlives every session.
            let immediate = endedDeliberately || fastPath.sawPeerDisconnect || channel.hasPendingDisconnect()
            if usesWindowAssist { await env.windows?.sessionEnded(ObjectIdentifier(self)) }
            await env.screen.sessionEnded(ObjectIdentifier(self), immediate: immediate)
            throw SessionError.closed
        }

        guard resolvingEpoch == captureEpoch else { throw CaptureError.stoppedWhileStarting }
        let codec: VideoCodec = select.preferredCodec ?? .hevc
        let fpsCap = AdaptiveController.fpsCap(requested: select.targetFPS, displayRefresh: chosen.refreshRate)
        let adaptive = AdaptiveController(limits: .init(preset: select.quality),
                                          startBitrateKbps: VideoPacer.startingBitrateKbps(pixels: chosen.pixelWidth * chosen.pixelHeight, fps: min(fpsCap, 60)),
                                          fpsCap: fpsCap)
        let startFPS = adaptive.fps()

        let epoch = captureEpoch
        let encoder = env.makeVideoEncoder(.init(codec: codec, width: chosen.pixelWidth, height: chosen.pixelHeight, fps: startFPS,
                                                 bitrateKbps: adaptive.bitrateKbps, maxQP: adaptive.maxQP,
                                                 isRealTime: !VideoEncoder.Configuration.encodesAtFullSpeed(codec: codec, fpsCap: fpsCap, isWindow: window != nil)))
        let pipeline = videoPipeline
        self.encoder = encoder
        pipeline.prepare(epoch: epoch, encoder: encoder, adaptive: adaptive, fps: startFPS,
                         quality: select.quality,
                         startBitrateKbps: adaptive.bitrateKbps,
                         clientTakesStillFrame: clientTakesStillFrame, isPaused: isPaused)
        // A frame may arrive before `start` returns; the lifecycle credits it to this start.

        let frame = CGRect(x: chosen.originX, y: chosen.originY, width: Double(chosen.pointWidth), height: Double(chosen.pointHeight))
        // The injector (and whatever keys it holds) survives capture restarts.
        let capture: any FrameSource
        if let window {
            injector = window.input
            capture = window.makeCapture(startFPS)
        } else {
            if let makeInputSink = env.makeInputSink {
                if injector == nil { injector = makeInputSink(frame, isLoopbackPeer) }
                injector?.updateDisplay(id: chosen.id, frame: frame)
            }
            capture = env.screen.makeCapture(for: chosen, fps: startFPS, excludingClientOnThisComputer: isLoopbackPeer,
                                             holder: ObjectIdentifier(self))
        }

        let captureID = ObjectIdentifier(capture)
        // Known as the current capture before it starts, so a stop that fires while it's starting
        // (`captureStopped` checks the id) isn't lost.
        self.capture = capture
        pipeline.attachCapture(capture, epoch: epoch)
        capture.updateShowsCursor(wantsShowsCursor)
        // Both take a while and neither needs the other, so they start together: `pipeline` keeps
        // what the capture gives until `beginEmitting`. VideoToolbox makes the session on the
        // encoder's own thread, and outcomes flow straight into `pipeline` without actor hops.
        async let encoderStart: Void = encoder.start { outcome in
            pipeline.emit(outcome, epoch: epoch)
        }
        var failure: (any Error)?
        do {
            try await capture.start(onFrame: { frame in
                pipeline.ingest(frame, epoch: epoch)
            }, onStop: { [weak self] error in
                guard let self else { return }
                let reason = error.map { Self.describe($0) } ?? "stopped"
                Task { await self.captureStopped(captureID, reason: reason) }
            })
        } catch {
            failure = error
        }
        do {
            try await encoderStart
            pipeline.encoderStarted(epoch: epoch)
        } catch {
            failure = error // the one the lifecycle counts
        }
        // Detached (`stopCapture` by a teardown, a sleep notice or the stream's own stop) while
        // they were starting: that stop let go of the encoder, but ran before the capture existed
        // (ScreenCaptureKit has a stream to stop only once `startCapture` returns), so it is
        // stopped here, now that it does. A replacement's fields are left alone.
        guard epoch == captureEpoch, self.capture === capture else {
            await capture.stop()
            throw state == .streaming ? CaptureError.stoppedWhileStarting : SessionError.closed
        }
        // Ended, or one of the two failed: both go.
        if failure != nil || state != .streaming {
            await stopCapture()
            guard state == .streaming else { throw SessionError.closed }
            throw failure ?? CaptureError.stoppedWhileStarting
        }

        startClipboard(scopedTo: window)

        streamStartBitrateKbps = adaptive.bitrateKbps
        try await channel.send(.streamConfig(StreamConfig(display: chosen, codec: codec, fps: startFPS, bitrateKbps: adaptive.bitrateKbps,
                                                         windowControl: window?.canControl, windowResize: window?.canResize)))
        guard state == .streaming, epoch == captureEpoch, self.capture === capture else {
            throw CaptureError.stoppedWhileStarting
        }
        streamFacts = (chosen, codec, select.quality)
        if wantsPrompts || focusedAppBundleID != nil {
            await updateFocusReporting()
            guard state == .streaming, epoch == captureEpoch else { throw CaptureError.stoppedWhileStarting }
        }
        if wantsWindowButtons, windowSession == nil, let windows = env.windows {
            let channel = self.channel
            await windows.setWindowButtons(display: chosen, enabled: true, for: ObjectIdentifier(self)) { snapshot in
                channel.sendDetached(.windowButtons(snapshot))
            }
        }
        pipeline.beginEmitting(epoch: epoch)
        log.info("streaming display \(chosen.id) at \(chosen.pixelWidth)x\(chosen.pixelHeight), up to \(fpsCap) fps (asked \(select.targetFPS), display \(Int(chosen.refreshRate)) Hz) (\(chosen.isVirtual ? "virtual" : chosen.isMain ? "main" : "secondary", privacy: .public), origin \(Int(chosen.originX)),\(Int(chosen.originY)))")
        return (chosen, codec)
    }

    /// Both ways from here: the Mac's pasteboard as it is now, then each change.
    private func startClipboard(scopedTo window: WindowTarget? = nil) {
        clipboard?.stop()
        if let window { clipboard = window.clipboard }
        else if clipboard == nil { clipboard = env.makeClipboard?() }
        guard let clipboard else { return }
        clipboard.onLocalChange = { [weak self] payload in
            guard let self else { return }
            Task { await self.sendClipboard(payload) }
        }
        clipboard.start()
        // Once per session, not per capture restart: every resend overwrote what the person had
        // copied on the device since.
        guard !sentInitialClipboard, windowSession == nil else { return }
        sentInitialClipboard = true
        clipboardTask?.cancel()
        clipboardTask = Task { [weak self] in
            let initial = await Self.readAndFitInitialClipboard(clipboard)
            guard !Task.isCancelled, let self, let initial else { return }
            await self.deliverFittedClipboard(initial.payload, trimmed: initial.trimmed)
        }
    }

    private func firstFrameArrived(epoch: UInt64) async {
        guard epoch == captureEpoch, state == .streaming else { return }
        let decisions = lifecycle.handle(.frameArrived, now: now)
        fastPath.setDisplayAsleep(lifecycle.isDisplayAsleep)
        if !decisions.isEmpty { await apply(decisions) }
        if !lifecycle.wantsTicks { syncTicker() }
    }

    private func encoderWorked(epoch: UInt64) async {
        guard epoch == captureEpoch, state == .streaming else { return }
        await dispatch(.encoderWorked)
    }

    private func encoderFailed(reason: String, epoch: UInt64) async {
        guard epoch == captureEpoch, state == .streaming else { return }
        log.error("the video encoder failed: \(reason, privacy: .public)")
        await dispatch(.encoderFailed(reason: reason))
    }

    /// Tells the device the stream's bitrate whenever it moves (the connection lost frames, or a
    /// quality change moved its floor), measured against what the stream started at, so the
    /// device can say honestly when the picture is held back for the connection. Devices before
    /// this ignore the kind, which they have always decoded.
    private func reportBitrate(_ change: VideoPipeline.BitrateChange) {
        guard streamStartBitrateKbps > 0 else { return }
        channel.sendDetached(.streamStats(StreamStats(captureFPS: Double(change.frameRate), encodeMillis: 0,
                                                      bitrateKbps: change.bitrateKbps, targetBitrateKbps: streamStartBitrateKbps,
                                                      framesSent: change.framesSent, framesSkipped: 0)))
    }

    private func requestKeyframe() {
        videoPipeline.requestKeyframe()
    }

    // MARK: Full-RGB still

    /// How long a settled screen waits for its full-RGB still: soon on Sharp Text, longer on
    /// Balanced (a pause between keystrokes shouldn't pay for one); Fluid never sends one.
    nonisolated static func stillDelay(for quality: QualityPreset) -> Duration? {
        switch quality {
        case .text, .maximum: .milliseconds(350)
        case .auto: .milliseconds(600)
        case .motion: nil
        }
    }

    /// Keeps one timer on `stillDueAt`. Input moves the time on without waking it more than once
    /// per delay; it ends once nothing is waiting.
    private func watchStill(epoch: UInt64) {
        guard epoch == captureEpoch, state == .streaming else { return }
        stillWatch?.cancel()
        let pipeline = videoPipeline
        stillWatch = Task { [weak self, clock = env.clock] in
            while !Task.isCancelled {
                guard let due = pipeline.stillToWatch(epoch: epoch) else { return }
                try? await clock.sleep(for: due - clock.now)
                guard !Task.isCancelled, let self else { return }
                await self.sendStillIfDue(epoch: epoch)
            }
        }
    }

    /// The still is due: the screen in full RGB, compressed off the actor, sent only if nothing
    /// changed meanwhile (the generation, the capture, the last frame sent, the link). One that
    /// can't be taken or won't fit is given up on until the screen changes.
    private func sendStillIfDue(epoch: UInt64) async {
        guard epoch == captureEpoch, let plan = videoPipeline.beginStillCapture(epoch: epoch) else { return }
        let maxBytes = StillFrameEncoder.byteBudget(forBitrateKbps: plan.bitrateKbps)
        let started = MonotonicClock.nanos()
        let image = await plan.capture.captureStillImage()
        guard videoPipeline.isStillCurrent(epoch: epoch, generation: plan.generation, sequence: plan.sequence) else { return }
        guard let image else {
            videoPipeline.markStillTakenOver(epoch: epoch, generation: plan.generation, sequence: plan.sequence)
            return
        }
        let captured = MonotonicClock.nanos()
        let (encoded, photo) = await Self.compressStill(image, maxBytes: maxBytes, photo: plan.photo)
        videoPipeline.rememberStill(photo, epoch: epoch)
        guard videoPipeline.completeStillCapture(epoch: epoch, generation: plan.generation, sequence: plan.sequence) else { return }
        let millis = { (from: UInt64, to: UInt64) in (to - from) / 1_000_000 }
        guard let encoded else {
            log.info("still of \(image.width)x\(image.height) not sent: over \(maxBytes) bytes (capture \(millis(started, captured)) ms, compress \(millis(captured, MonotonicClock.nanos())) ms)")
            return
        }
        let still = StillFrame(sequence: plan.sequence, width: UInt32(image.width), height: UInt32(image.height), format: encoded.format, data: encoded.data)
        let backlog = videoBacklog
        let pipeline = videoPipeline
        backlog.sent()
        channel.send(.stillFrame(still)) { _ in
            if backlog.taken() {
                pipeline.linkDrained()
            }
        }
        log.debug("still \(encoded.format == .png ? "PNG" : "JPEG", privacy: .public) \(encoded.data.count) bytes over frame \(plan.sequence) (capture \(millis(started, captured)) ms, compress \(millis(captured, MonotonicClock.nanos())) ms)")
    }

    /// PNG or 4:4:4 JPEG, on a background thread: a 5K PNG takes a third of a second.
    @concurrent
    private nonisolated static func compressStill(_ image: CGImage, maxBytes: Int, photo: StillFrameEncoder.PhotoMemory) async
        -> (StillFrameEncoder.Encoded?, StillFrameEncoder.PhotoMemory) {
        var photo = photo
        let encoded = StillFrameEncoder.encode(image, maxBytes: maxBytes, photo: &photo)
        return (encoded, photo)
    }

    /// Keeps one timer on the still screen's sharper re-encode (`VideoPacer.sharpenDeadline`).
    /// While frames keep changing the deadline keeps moving and the timer just sleeps again, at
    /// most once per `sharpenDelay`; it ends once nothing is owed or an encode is in flight (the
    /// encoder's answer starts it again).
    private func watchSharpen(epoch: UInt64) {
        guard epoch == captureEpoch, state == .streaming else { return }
        sharpenWatch?.cancel()
        let pipeline = videoPipeline
        let log = self.log
        sharpenWatch = Task { [clock = env.clock] in
            while !Task.isCancelled {
                guard let deadline = pipeline.sharpenToWatch(epoch: epoch) else { return }
                try? await clock.sleep(for: deadline - clock.now)
                guard !Task.isCancelled else { return }
                if let qp = pipeline.sharpenIfDue(epoch: epoch) {
                    log.debug("still screen re-encoded at max QP \(qp)")
                }
            }
        }
    }

    /// Keeps one timer on the encode the pacer is waiting for. The watch sleeps until the deadline
    /// of the encode in flight and names it when it fires, so a timeout that lands after that
    /// encode was answered does nothing (the pacer checks the id and the deadline); it then
    /// sleeps for the next encode, and ends once the pacer owes nothing. Nothing is made per
    /// frame: one task serves every encode of a capture.
    private func watchStall(epoch: UInt64) {
        guard epoch == captureEpoch, state == .streaming else { return }
        stallWatch?.cancel()
        let pipeline = videoPipeline
        stallWatch = Task { [clock = env.clock] in
            while !Task.isCancelled {
                guard let watch = pipeline.encodeToWatch(epoch: epoch) else { return }
                try? await clock.sleep(for: watch.deadline - clock.now)
                guard !Task.isCancelled else { return }
                pipeline.encodeTimedOut(watch.encodeID, epoch: epoch)
            }
        }
    }

    /// Holds or brings back the stream for a device that left its screen for a moment. Capture
    /// keeps running, so frames still reach the lifecycle (its watchdog sees a live capture) and the
    /// resume has the screen as it is now; the pacer encodes nothing meanwhile, so the stall watch
    /// has nothing to wait on. Sound stops and starts over on the resume (a new `audioConfig`), so
    /// nothing queued while away plays late.
    private func setPaused(_ paused: Bool) async {
        guard paused != isPaused else { return }
        isPaused = paused
        if paused {
            videoPipeline.pause()
            sharpenWatch?.cancel()
            sharpenWatch = nil
            audioResumes = audioSource != nil
            await stopAudio()
            if activeLiveMicStreamID != nil {
                stopLiveMic(notify: true, state: .ready)
            }
            log.info("stream paused: the device is away")
        } else {
            videoPipeline.resume()
            log.info("stream resumed with a keyframe")
            if audioResumes, clientTakesAudio, state == .streaming {
                audioResumes = false
                startAudio()
            }
        }
        if wantsPrompts { await updateFocusReporting(forcePromptSnapshot: !paused) }
    }

    /// Made to fit one frame off the session actor first: large images can take tens of
    /// milliseconds to size/encode, and an oversized frame would close the connection at the device.
    private func sendClipboard(_ payload: ClipboardPayload) {
        guard !windowInputPaused, windowSession == nil || state == .streaming else { return }
        clipboardTask?.cancel()
        clipboardTask = Task { [weak self] in
            let (fitted, trimmed) = await Self.fitClipboard(payload)
            guard !Task.isCancelled, let self else { return }
            await self.deliverFittedClipboard(fitted, trimmed: trimmed)
        }
    }

    private func deliverFittedClipboard(_ fitted: ClipboardPayload, trimmed: ClipboardPayload.Trimmed) {
        guard !windowInputPaused, windowSession == nil || state == .streaming else { return }
        if !trimmed.isEmpty { log.info("clipboard too large for one message; left out \(trimmed.rawValue, privacy: .public) (1 image, 2 rich text, 4 text)") }
        guard !fitted.isEmpty else { return }
        channel.sendDetached(.clipboard(fitted))
    }

    @concurrent
    private nonisolated static func fitClipboard(_ payload: ClipboardPayload) async -> (payload: ClipboardPayload, trimmed: ClipboardPayload.Trimmed) {
        payload.fittingTheWire()
    }

    @concurrent
    private nonisolated static func readAndFitInitialClipboard(_ clipboard: any HostClipboard) async -> (payload: ClipboardPayload, trimmed: ClipboardPayload.Trimmed)? {
        let initial = clipboard.currentPayload()
        guard !initial.isEmpty else { return nil }
        return initial.fittingTheWire()
    }

    private func handle(_ command: HostCommand) async {
        switch command {
        case .sleepDisplay:
            await dispatch(.sleepRequested)
        case .wakeDisplay:
            await dispatch(.wakeRequested) // Wake doubles as Retry while the picture is missing
        case .lockScreen:
            power.lockScreen()
        case .releaseAllInput:
            injector?.releaseAll()
        case .refreshDisplays:
            if let displays = try? await env.screen.displays() {
                channel.sendDetached(.displayList(DisplayList(displays: displays)))
            }
        case .restoreDisplays:
            await env.screen.restoreDisplays()
        case .openSiri:
            guard let openSiri = env.openSiri else { return } // never advertised, so never sent
            log.info("open Siri")
            openSiri()
        case .openSearch:
            guard let openSearch = env.openSearch else { return } // never advertised, so never sent
            guard admitsInput(isRelease: false) else { return }
            env.agents?.humanInput()
            videoPipeline.interruptStill()
            switch openSearch() {
            case .handled:
                log.info("open search (launcher)")
            case .pressChord(let keyCode, let modifiers):
                log.info("open search (chord 0x\(String(keyCode, radix: 16), privacy: .public))")
                injector?.handle(KeyEvent(keyCode: keyCode, isDown: true, modifiers: modifiers))
                injector?.handle(KeyEvent(keyCode: keyCode, isDown: false, modifiers: modifiers))
            }
        }
    }

    // MARK: Dictation

    private func handleDictation(_ control: DictationControl) {
        guard !dictationEngines.isEmpty, let dictation = env.dictation else { return } // Never advertised, so never answer.
        switch control.action {
        case .begin:
            dictationClips.begin(control)
        case .cancel:
            dictationClips.cancel(control.id)
        case .commit:
            guard let clip = dictationClips.commit(control.id) else {
                channel.sendDetached(.dictationResult(DictationResult(id: control.id, text: "", error: "The Mac didn't receive that recording. Try again.")))
                return
            }
            log.info("dictation clip committed: \(clip.samples.count, privacy: .public) bytes, \(clip.droppedPackets, privacy: .public) packets missing")
            // Transcription takes seconds; run it off the session so input keeps flowing.
            Task.detached { [channel] in
                let result: DictationResult
                switch await dictation.transcribe(samples: clip.samples, requested: clip.engine, language: clip.language) {
                case .text(let text, let engine):
                    let incomplete = clip.isTruncated || clip.droppedPackets > 0
                    let warning = incomplete ? "The Mac only received part of the recording. Check the text before sending." : nil
                    result = DictationResult(id: control.id, text: text, engine: engine, error: warning)
                case .failed(let message):
                    result = DictationResult(id: control.id, text: "", error: message)
                }
                channel.sendDetached(.dictationResult(result))
            }
        }
    }

    // MARK: Live microphone passthrough

    private func handleLiveMicControl(_ control: LiveMicControl) {
        guard clientTakesLiveMic, windowSession == nil, !isInputOnly, let liveMic = env.liveMic else { return }
        let holder = ObjectIdentifier(self)
        switch control.action {
        case .start:
            guard !lockMonitor.currentStatus().isScreenLocked else {
                channel.sendDetached(.liveMicStatus(LiveMicStatus(state: .unavailable, streamID: control.streamID,
                                                                  message: "Unlock the Mac before using Live Mic.")))
                return
            }
            let status = liveMic.start(streamID: control.streamID, for: holder)
            if status.state == .active, let activeID = status.streamID {
                activeLiveMicStreamID = activeID
            } else {
                activeLiveMicStreamID = nil
            }
            channel.sendDetached(.liveMicStatus(status))
        case .stop:
            liveMic.stop(streamID: control.streamID, for: holder)
            if activeLiveMicStreamID == control.streamID { activeLiveMicStreamID = nil }
            channel.sendDetached(.liveMicStatus(liveMic.status(for: holder)))
        }
    }

    private func stopLiveMic(notify: Bool, state: LiveMicState = .ready, message: String? = nil) {
        let hadStream = activeLiveMicStreamID != nil
        let previousID = activeLiveMicStreamID
        activeLiveMicStreamID = nil
        env.liveMic?.stop(streamID: nil, for: ObjectIdentifier(self))
        if notify && hadStream && clientTakesLiveMic {
            channel.sendDetached(.liveMicStatus(LiveMicStatus(state: state, streamID: previousID, message: message)))
        }
    }

    // MARK: Mac audio

    /// Starts the audio stream: `audioConfig` first (awaited, so it is on the wire before any
    /// packet), then the source feeding the encoder, whose packets go out with `sendDetached`.
    /// Any failure answers with `audioConfig.unavailable` instead.
    private func startAudio() {
        guard state == .streaming, !isPaused, audioSource == nil else { return }
        let started = MonotonicClock.nanos()
        guard let encoder = AudioEncoder(onPacket: { [channel] packet in channel.sendDetached(.audioPacket(packet)) }) else {
            log.error("Opus encoder unavailable")
            channel.sendDetached(.audioConfig(.unavailable("This Mac couldn't set up its audio encoder.")))
            return
        }
        let source: any AudioSource
        if windowSession != nil {
            guard let windowAudio, !windowEnding else { return }
            source = windowAudio()
        } else {
            source = env.audio.makeSource()
        }
        audioSource = source
        audioEncoder = encoder
        // Opening the system audio device can take seconds. Keep receiving input, pings
        // and display changes while it opens. A stop owns the source once it detaches it.
        audioStartup = Task { await openAudio(source, encoder: encoder, started: started) }
    }

    private func openAudio(_ source: any AudioSource, encoder: AudioEncoder, started: UInt64) async {
        defer { if audioSource === source { audioStartup = nil } }
        do {
            try Task.checkCancellation()
            try await channel.send(.audioConfig(encoder.config))
            try Task.checkCancellation()
            try await source.start(onBlock: { encoder.encode($0) }, onStop: { [weak self] reason in
                guard let self else { return }
                Task { await self.audioStopped(source, reason: reason) }
            })
        } catch {
            guard audioSource === source, !Task.isCancelled else { return }
            let reason = env.audio.message(for: error)
            log.error("audio didn't start: \(error.localizedDescription, privacy: .public)")
            audioSource = nil
            audioEncoder = nil
            audioStartup = nil
            channel.sendDetached(.audioConfig(.unavailable(reason)))
            await source.stop()
            return
        }
        guard audioSource === source else { return }
        audioStartedAt = MonotonicClock.nanos()
        log.info("audio started in \((self.audioStartedAt - started) / 1_000_000, privacy: .public) ms")
    }

    private func stopAudio() async {
        guard let source = audioSource else { return }
        let packets = audioEncoder?.packetCount ?? 0
        audioSource = nil
        audioEncoder = nil
        let opening = audioStartup
        audioStartup = nil
        opening?.cancel()
        await opening?.value
        await source.stop()
        log.info("audio stopped after \(packets, privacy: .public) packets")
    }

    /// Capture stopped on its own (SCK error): tell the client why.
    private func audioStopped(_ source: any AudioSource, reason: String) async {
        guard audioSource === source else { return }
        await stopAudio()
        channel.sendDetached(.audioConfig(.unavailable(reason)))
    }

    // MARK: Files

    /// A second connection presented this session's token: run file transfers on it. Anything
    /// but a live, file-capable session with no file channel yet closes it. Once attached, the
    /// channel belongs to the controller and outlives this session: the client closes it when its
    /// files are done.
    func attachFileChannel(_ fileChannel: MessageChannel) async {
        guard state == .streaming || state == .filesOnly, clientTakesFiles, fileEngine == nil else {
            log.error("refusing a file channel (session \(String(describing: self.state), privacy: .public), files \(self.clientTakesFiles, privacy: .public))")
            await fileChannel.close()
            return
        }
        if let sessionKeys, let fileToken {
            // An encrypted session's file channel is sealed too, with keys only this device has.
            await fileChannel.encrypt(with: sessionKeys.fileChannelKeys(token: fileToken))
        }
        let destination = env.fileDestination()
        var configuration = destination.configuration
        // A file cut off earlier keeps writing to its partial, even if Settings → Files moved the
        // receive folder since.
        configuration.partialDirectory = env.resumeFolder
        let engine = FileTransferEngine(channel: fileChannel, role: .host, configuration: configuration)
        fileEngine = engine
        log.info("file channel attached; receiving into \(destination.directory.path(percentEncoded: false), privacy: .private)")
        let host = peerHost, fallback = clientName, peers = env.peers
        Task { await engine.run() }
        // The name it has under Paired Devices, unless that's still iOS's "iPad"; then the
        // tailnet's, which knows which iPad.
        let chosen = trust.name(ofFingerprint: clientKey).flatMap { Self.isGenericName($0) ? nil : $0 }
        let name: String
        if let chosen { name = chosen } else { name = await Task.detached { peers?.deviceName(ofPeer: host) }.value ?? fallback }
        onFileChannel(HostFileChannel(session: self, engine: engine, clientName: name, clientKey: clientKey,
                                      receiveDirectory: destination.directory, clientIsMac: clientModel.hasPrefix("Mac"),
                                      isFilesOnly: state == .filesOnly))
    }

    /// What iOS and visionOS call every device, now that apps can't read the name its owner gave it.
    nonisolated static func isGenericName(_ name: String) -> Bool {
        ["iPad", "iPhone", "iPod touch", "Apple Vision Pro"].contains(name)
    }

    /// iOS tells every app the device is "iPad", so two iPads would pair under one name; ask the
    /// tailnet which one this is, off the handshake path.
    private func nameFromTailnet(_ fingerprint: String) {
        guard let peers = env.peers, let current = trust.name(ofFingerprint: fingerprint), Self.isGenericName(current) else { return }
        let host = peerHost, trust = trust
        Task.detached {
            guard let name = peers.deviceName(ofPeer: host) else { return }
            trust.adoptTailnetName(name, fingerprint: fingerprint)
        }
    }

    // MARK: Keeping the picture coming

    /// Hands the lifecycle an event and carries out what it decides.
    private func dispatch(_ event: CaptureLifecycle.Event) async {
        guard state == .streaming else { return }
        // ScreenCaptureKit intentionally sends no frames for a Stage Manager tile.
        if case .tick = event, windowPaused { return }
        let decisions = lifecycle.handle(event, now: now)
        fastPath.setDisplayAsleep(lifecycle.isDisplayAsleep)
        await apply(decisions)
        syncTicker()
    }

    private func apply(_ decisions: [CaptureLifecycle.Decision]) async {
        for decision in decisions {
            guard state == .streaming else { return }
            switch decision {
            case .startCapture(let request):
                await execute(request)
            case .stopCapture(let reason):
                await stopCapture()
                log.info("capture stopped (\(reason, privacy: .public)); display \(self.power.isDisplayAsleep ? "asleep" : "awake", privacy: .public)")
            case .sendStatus(var status):
                if windowSession != nil { status.isWindowPaused = windowPaused }
                channel.sendDetached(.hostStatus(status))
            case .refreshLiveMicStatus:
                if clientTakesLiveMic, windowSession == nil, !isInputOnly, let liveMic = env.liveMic {
                    channel.sendDetached(.liveMicStatus(liveMic.status(for: ObjectIdentifier(self))))
                }
            case .wakeDisplay(let reason):
                if windowSession == nil { power.wakeDisplay(reason: reason, minimumInterval: .zero) }
            case .sleepDisplay:
                power.sleepDisplay()
            case .refreshStatus:
                lockMonitor.refresh()
            case .beginMonitoring:
                // Session-long pieces, set up with the first stream and kept through capture restarts.
                // An idle build log can stay open for hours. Only a desktop session
                // keeps the display awake for its lifetime.
                if windowSession == nil { power.keepAwake() }
                lockMonitor.onChange = { [weak self] _ in
                    guard let self else { return }
                    Task { await self.hostStatusChanged() }
                }
                lockMonitor.start()
                await hostStatusChanged()
            case .requestKeyframe:
                requestKeyframe()
            case .abandonVirtualDisplay(let reason):
                log.error("giving up on the virtual display for this session (\(reason, privacy: .public)); streaming the main display")
                await env.screen.restoreDisplays()
            case .applyQuality(let preset):
                if let change = videoPipeline.setQuality(preset) {
                    reportBitrate(change)
                }
                streamFacts?.quality = preset
                log.info("quality \(preset.rawValue, privacy: .public)")
            case .note(let text):
                log.info("\(text, privacy: .public)")
            case .endSession(let reason):
                await endBecause(reason)
                return
            }
        }
    }

    /// One capture start: the targets in order until one comes up, then the lifecycle hears
    /// which display and codec it got, or that every target failed.
    private func execute(_ request: CaptureLifecycle.StartRequest) async {
        // The lifecycle counts nothing as running from here on; the old capture goes before the
        // wait for the display, so none of its frames can pass for the new capture's first.
        await stopCapture()
        if windowSession == nil, request.wakesSleepingDisplay, power.isDisplayAsleep { await wakeDisplayForStreaming() }
        if windowSession == nil, request.wakesDarkPanel {
            let panel = power.panel
            log.error("\(request.reason, privacy: .public): \(panel.text, privacy: .public); trying again")
            if panel.isOff { power.wakeDisplay(reason: "capture unavailable, display still off", minimumInterval: .seconds(2)) }
        } else {
            log.info("starting capture: \(request.reason, privacy: .public)")
        }
        var failure = ""
        var encoderFailed = false
        for target in request.targets {
            guard state == .streaming else { return }
            do {
                let started = try await startStreaming(target)
                await dispatch(.captureStarted(display: started.display, codec: started.codec))
                return
            } catch is WindowSessionError {
                await windowChanged(.unavailable)
                return
            } catch {
                failure = Self.describe(error)
                encoderFailed = error is EncoderError
                log.error("capture didn't start: \(failure, privacy: .public)\(self.power.isDisplayAsleep ? " (display asleep)" : "", privacy: .public)")
            }
        }
        await dispatch(.captureFailed(reason: failure, encoder: encoderFailed))
    }

    /// Runs the lifecycle's ticks (every 250 ms) only while it has something to watch.
    private func syncTicker() {
        if lifecycle.wantsTicks {
            guard ticker == nil else { return }
            ticker = Task { [weak self, clock = env.clock] in
                while !Task.isCancelled {
                    try? await clock.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled, let self else { return }
                    await self.dispatch(.tick)
                }
            }
        } else {
            ticker?.cancel()
            ticker = nil
        }
    }

    /// Lock, secure input, or display sleep changed, as the monitor saw it.
    private func hostStatusChanged() async {
        let status = lockMonitor.currentStatus()
        fastPath.setScreenLocked(status.isScreenLocked)
        if status.isScreenLocked, activeLiveMicStreamID != nil {
            stopLiveMic(notify: true, state: .unavailable, message: "The Mac locked, so Live Mic stopped.")
        }
        if windowSession != nil, status.isScreenLocked || status.isDisplayAsleep == true {
            await windowChanged(.unavailable)
            return
        }
        if wantsPrompts, status.isSecureInputActive != lifecycle.lastSentStatus?.isSecureInputActive
            || status.isDisplayAsleep != lifecycle.lastSentStatus?.isDisplayAsleep {
            await updateFocusReporting()
            guard state == .streaming else { return }
        }
        await dispatch(.statusChanged(status))
    }

    /// Whether input may reach the screen: while the display is asleep it wakes it (at most once
    /// a second) instead, except releases, which still go through so nothing stays held.
    private func admitsInput(isRelease: Bool) -> Bool {
        if !isRelease, windowInputPaused {
            noteInputRejected(reason: "windowPaused")
            return false
        }
        if !isRelease, windowSession != nil, windowStillVisible?() == false {
            noteInputRejected(reason: "windowUnavailable")
            return false
        }
        if isInputOnly {
            // No capture watches the display here; posted events don't light it, so input does.
            if !isRelease, power.isDisplayAsleep { _ = power.wakeDisplay(reason: "input-only session", minimumInterval: .seconds(1)) }
            noteInputAdmitted()
            return true
        }
        switch lifecycle.admitsInput(isRelease: isRelease, now: now) {
        case .deliver:
            if windowSession != nil, !isRelease, injector != nil { power.noteWindowInput() }
            noteInputAdmitted()
            return true
        case .drop:
            noteInputRejected(reason: "lifecycle")
            return false
        case .wakeThenDrop:
            guard windowSession == nil else {
                noteInputRejected(reason: "windowUnavailable")
                return false
            }
            if power.wakeDisplay(reason: "input while asleep", minimumInterval: .seconds(1)) { lockMonitor.refresh() }
            noteInputRejected(reason: "wakeThenDrop")
            return false
        }
    }

    private func noteInputRejected(reason: String) {
        let decision = inputRejectSuppressor.recordFailure(reason: reason, now: now)
        guard decision.shouldLog else { return }
        if decision.suppressedCount > 0 {
            log.info("input rejected (\(reason, privacy: .public), suppressed \(decision.suppressedCount, privacy: .public))")
        } else {
            log.info("input rejected (\(reason, privacy: .public))")
        }
    }

    private func noteInputAdmitted() {
        guard let recovery = inputRejectSuppressor.recordRecovery() else { return }
        log.info("input admitted again (was \(recovery.reason, privacy: .public), suppressed \(recovery.suppressedCount, privacy: .public))")
    }

    /// Wakes the display and waits (up to ~3 s) for ScreenCaptureKit to list it again.
    private func wakeDisplayForStreaming() async {
        power.wakeDisplay(reason: "client connected", minimumInterval: .zero)
        let started = now
        while now - started < .seconds(3) {
            if !power.isDisplayAsleep, let displays = try? await env.screen.displays(), !displays.isEmpty { break }
            try? await env.clock.sleep(for: .milliseconds(150))
        }
        log.info("display \(self.power.isDisplayAsleep ? "still asleep" : "awake", privacy: .public) after \((self.now - started).formatted(.units(allowed: [.milliseconds])), privacy: .public)")
    }

    /// ScreenCaptureKit stopped the stream by itself: the display went to sleep (it then lists
    /// no displays: "Failed to find any displays or windows to capture") or changed. The
    /// session, input, and power state carry on; only capture waits.
    private func captureStopped(_ id: ObjectIdentifier, reason: String) async {
        guard let capture, ObjectIdentifier(capture) == id else { return }
        // The encoder goes too (a late result from it would be a frame of a stopped capture);
        // the restart makes a new one.
        await stopCapture()
        log.info("capture stopped (\(reason, privacy: .public)); display \(self.power.isDisplayAsleep ? "asleep" : "awake", privacy: .public)")
        await dispatch(.captureStopped(reason: reason))
    }

    /// The controller saw the displays wake: rebuild capture so it follows.
    func restartCapture() async {
        await dispatch(.displaysChanged)
    }

    /// Screen parameters changed: rebuild capture only if we aren't streaming yet or the display
    /// we're streaming actually changed dimensions, origin, or disappeared (ignoring trailing
    /// WindowServer notifications after a virtual display swap when the live display is unchanged).
    func restartCaptureIfDisplayChanged() async {
        if lifecycle.isCapturing, windowSession == nil, let current = streamFacts?.display,
           let displays = try? await env.screen.displays(),
           let live = displays.first(where: { $0.id == current.id }),
           live.pixelWidth == current.pixelWidth, live.pixelHeight == current.pixelHeight,
           live.pointWidth == current.pointWidth, live.pointHeight == current.pointHeight,
           live.originX == current.originX, live.originY == current.originY {
            return
        }
        await dispatch(.displaysChanged)
    }

    /// Stops capture and encoding only; input, power, and status monitoring stay. The capture,
    /// encoder and pacer leave the session's state before anything is awaited: a replacement
    /// started while the old capture is still stopping (a wake during a slow stop) is then never
    /// mistaken for it, and only the detached objects are stopped.
    private func stopCapture() async {
        captureEpoch &+= 1
        let capture = self.capture, encoder = self.encoder
        self.capture = nil
        self.encoder = nil
        windowStillVisible = nil
        videoPipeline.reset(toEpoch: captureEpoch)
        stallWatch?.cancel()
        stallWatch = nil
        sharpenWatch?.cancel()
        sharpenWatch = nil
        stillWatch?.cancel()
        stillWatch = nil
        encoder?.stop()
        await capture?.stop()
        held.withLock { $0.capture = self.capture; $0.encoder = self.encoder }
    }

    private func stopStreaming() async {
        ticker?.cancel()
        ticker = nil
        clipboardTask?.cancel()
        clipboardTask = nil
        // Release local Mac state (held input, clipboard watcher, lock monitor, power assertion)
        // before awaiting ScreenCaptureKit teardown so a slow capture stop can never leak them.
        injector?.releaseAll()
        injector = nil
        clipboard?.stop()
        lockMonitor.stop()
        power.releaseKeepAwake()
        await stopCapture()
    }

    nonisolated private static func describe(_ error: any Error) -> String {
        Log.safeError(error)
    }

    /// The device was just revoked: tell it why and end the session, screen or files-only.
    func endIfClient(_ key: String) async {
        guard clientKey == key || helloKey == key else { return }
        // A file channel still being attached isn't on the controller's list yet.
        await fileEngine?.close()
        guard state != .closed else { return }
        endedDeliberately = true
        try? await channel.send(.disconnect(DisconnectMessage(reason: "This device was removed from the Mac.")))
        await teardown(immediateDisplayRelease: true)
    }

    /// Casement Host is on its way out: tell a screen session why, so the device knows whether
    /// the Mac stays logged in. The connection closes as the app quits.
    func sayGoingAway(_ reason: HostGoingAway) async {
        guard state == .streaming else { return }
        var status = lifecycle.lastSentStatus ?? HostStatus(isScreenLocked: false, isSecureInputActive: false, inputPath: .native)
        status.goingAway = reason
        try? await channel.send(.hostStatus(status))
    }

    /// Another device took the screen over (`ScreenHandoff`): tell this one where it went, so it
    /// says so and doesn't reconnect by itself, and end the session.
    func endMovedTo(name: String, model: String) async {
        guard state != .closed else { return }
        log.info("the screen moved to another device; ending this session")
        try? await channel.send(.disconnect(DisconnectMessage(reason: "Now on \(name).", movedToName: name, movedToModel: model)))
        await teardown()
    }

    /// Something on this Mac keeps the session from going on (`CaptureLifecycle.Decision.endSession`):
    /// tell the device why, so it says so and doesn't reconnect by itself, and end the session.
    private func endBecause(_ reason: String) async {
        guard state != .closed else { return }
        log.error("ending the session: \(reason, privacy: .public)")
        endedDeliberately = true
        try? await channel.send(.disconnect(DisconnectMessage(reason: reason)))
        await teardown(immediateDisplayRelease: true)
    }

    /// Disconnect in the menu: tell the device and end the session.
    func endFromThisMac() async {
        guard state != .closed else { return }
        endedDeliberately = true
        try? await channel.send(.disconnect(DisconnectMessage(reason: "Disconnected from the Mac.")))
        await teardown(immediateDisplayRelease: true)
    }

    /// What the menu shows while it's open (`HostController.followSessionStats`, once a second):
    /// the display, codec and quality streaming now, how the device reaches this Mac, and the
    /// frames and bits a second sent since the last call (nil on the first call or after a
    /// capture restart, which starts the pacer's counts over). Nil while nothing streams.
    func liveStats() -> HostSessionStats? {
        guard state == .streaming, let facts = streamFacts, let counts = videoPipeline.liveCounts() else { statsSample = nil; return nil }
        let sample = (frames: counts.framesSent, bytes: counts.bytesSent, at: now)
        defer { statsSample = sample }
        var rates: (fps: Double, kbps: Double)?
        if let last = statsSample, sample.frames >= last.frames, sample.bytes >= last.bytes {
            let seconds = (sample.at - last.at) / .seconds(1)
            if seconds > 0.2 {
                rates = (Double(sample.frames - last.frames) / seconds, Double(sample.bytes - last.bytes) * 8 / 1000 / seconds)
            }
        }
        return HostSessionStats(display: facts.display, codec: facts.codec, quality: facts.quality, reach: reach,
                                framesPerSecond: rates?.fps, kilobitsPerSecond: rates?.kbps, targetKbps: counts.bitrateKbps)
    }

    /// Whether the session's actor answers within `limit`. A call that blocks its thread for good
    /// (VideoToolbox did, in an encoder stop) takes everything queued on the actor with it: the
    /// session can't end, and nothing awaited on it returns. Waking from sleep doesn't count
    /// against it (the suspending clock stops while the Mac sleeps).
    nonisolated func answers(within limit: Duration) async -> Bool {
        let once = OSAllocatedUnfairLock(initialState: false)
        return await withCheckedContinuation { (answered: CheckedContinuation<Bool, Never>) in
            let answer: @Sendable (Bool) -> Void = { value in
                if once.withLock({ let first = !$0; $0 = true; return first }) { answered.resume(returning: value) }
            }
            Task.detached { await self.acknowledge(answer) }
            Task.detached {
                try? await Task.sleep(for: limit, clock: .suspending)
                answer(false)
            }
        }
    }

    // The reply must run on this actor. In optimized builds the compiler can remove
    // an empty actor call, letting the detached task report success even when we're stuck.
    private func acknowledge(_ answer: @Sendable (Bool) -> Void) {
        answer(true)
    }

    /// Ends a session whose actor has stopped answering, from outside it: the connection closes
    /// and everything it holds on the Mac is let go (held keys, the clipboard watch, the display
    /// kept awake, Curtain, filled windows, the virtual display), as `teardown` would. Safe beside a
    /// teardown that runs after all: every step here can be done twice.
    nonisolated func abandon() async {
        let holder = ObjectIdentifier(self)
        attachTokens.revoke(owner: self)
        channel.setFastPathHandler(nil)
        videoPipeline.markClosed()
        await channel.close()
        let resources = held.withLock { $0 }
        resources.injector?.releaseAll()
        resources.clipboard?.stop()
        await resources.window?.stop()
        // On their own: whatever froze the session may be one of these.
        Task.detached { resources.encoder?.stop() }
        Task.detached { await resources.audio?.stop() }
        Task.detached { await resources.capture?.stop() }
        lockMonitor.stop()
        power.releaseKeepAwake()
        await env.curtain?.sessionEnded(holder)
        await env.apps?.unsubscribe(holder)
        await env.windows?.sessionEnded(holder)
        await env.agents?.unsubscribe(holder)
        env.liveMic?.unsubscribe(holder)
        env.liveMic?.sessionEnded(holder)
        await env.screen.sessionEnded(holder, immediate: true)
        await handoff?.release(self)
        onEnded(self)
    }

    private func teardown(immediateDisplayRelease: Bool = false) async {
        guard state != .closed else { return }
        let immediate = immediateDisplayRelease || endedDeliberately || fastPath.sawPeerDisconnect || channel.hasPendingDisconnect()
        let wasFilesOnly = state == .filesOnly
        state = .closed
        attachTokens.revoke(owner: self)
        channel.setFastPathHandler(nil)
        videoPipeline.markClosed()
        clipboardTask?.cancel()
        clipboardTask = nil
        // The channel goes first, so a receive loop still running ends now and nothing it was
        // about to do (a curtain request, a display change, input) lands on a dead session.
        await channel.close()
        await windowSession?.stop()
        windowAudio = nil
        if let curtain = env.curtain {
            await curtain.sessionEnded(ObjectIdentifier(self))
        }
        iconSender?.cancel()
        iconSender = nil
        windowIconSender?.cancel()
        windowIconSender = nil
        sizedIconSender?.cancel()
        sizedIconSender = nil
        sizedIconQueue.removeAll()
        if appsSubscribed { await env.apps?.unsubscribe(ObjectIdentifier(self)) }
        if usesWindowAssist { await env.windows?.sessionEnded(ObjectIdentifier(self)) }
        if agentsSubscribed { await env.agents?.unsubscribe(ObjectIdentifier(self)) }
        // The file channel, if any, carries on without the session (see `attachFileChannel`); a
        // files-only session never started anything else.
        if !wasFilesOnly {
            dictationClips.removeAll()
            activeLiveMicStreamID = nil
            env.liveMic?.unsubscribe(ObjectIdentifier(self))
            env.liveMic?.sessionEnded(ObjectIdentifier(self))
            async let audioStopped: Void = stopAudio()
            await stopStreaming()
            await env.screen.sessionEnded(ObjectIdentifier(self), immediate: immediate)
            await audioStopped
        }
        await handoff?.release(self)
        onEnded(self)
    }
}

/// Where each file cut off mid-receive left its partial, so whichever channel resumes it (a new
/// one, maybe after the receive folder changed) keeps writing to the same file. Set when a
/// receive pauses, cleared when it finishes, is cancelled, or expires.
nonisolated final class ResumeFolders: Sendable {
    static let shared = ResumeFolders()
    private let folders = Mutex<[UUID: URL]>([:])

    func folder(for id: UUID) -> URL? { folders.withLock { $0[id] } }
    func set(_ folder: URL?, for id: UUID) { folders.withLock { $0[id] = folder } }
}

/// A session's live file channel, as the controller and menu see it.
struct HostFileChannel: Sendable, Identifiable {
    let session: HostSession
    let engine: FileTransferEngine
    /// Who is on the other end ("Alex's iPad Pro").
    let clientName: String
    /// The iPad's key fingerprint, the same on every connection it makes.
    let clientKey: String
    /// Where its engine saves received files (the Settings choice when it attached).
    let receiveDirectory: URL
    /// A Mac client keeps what it receives in Downloads; an iPad in Files › Vantage.
    var clientIsMac = false
    /// Where the other end will find a file the Mac sends it, for the panel and the notification.
    var clientDestination: String { clientIsMac ? "Downloads" : "Files, in the Casement folder" }
    /// Opened by a files-only session (no screen), e.g. Send Files from the iPad's device list.
    var isFilesOnly = false
    /// The session that issued the token has ended; the channel carries on until the iPad closes
    /// it (or it sits idle for `HostController.detachedIdleLimit`).
    var sessionEnded = false
    var id: ObjectIdentifier { ObjectIdentifier(session) }
}

enum SessionError: Error {
    case badHandshake
    case versionMismatch
    case authFailed
    case pairingRequired
    /// The session ended (the device was removed, the connection closed) while something was starting.
    case closed
}

/// Video frames handed to the connection that the network stack hasn't taken yet
/// (`.contentProcessed`). Over TCP an overloaded link shows up as delay rather than loss, so the
/// device's report can't show it; frames piling up here can. The most waiting at once since the
/// last feedback is what counts.
nonisolated final class SendBacklog: Sendable {
    /// This many frames waiting at once means the link is full: one is normal, two can be a
    /// keyframe's burst, three is a queue (25 ms at 120 fps).
    static let fullAt = 3
    /// Hard ceiling on frames waiting on the network at once. Above this the pacer holds new
    /// encodes (coalescing to the newest frame) until a frame drains: high enough that
    /// `AdaptiveController` still sees `fullAt` and lowers bitrate, low enough that video never
    /// head-of-line blocks control messages (`hostStatus`, `streamConfig`) for seconds.
    static let maxWaiting = 6

    private let counts = Mutex((waiting: 0, peak: 0))

    /// Frames handed to the network that it hasn't taken yet.
    var waiting: Int { counts.withLock { $0.waiting } }
    /// Whether the send queue has reached its ceiling and new encodes should wait.
    var isCapped: Bool { counts.withLock { $0.waiting >= Self.maxWaiting } }

    func sent() {
        counts.withLock { $0.waiting += 1; $0.peak = max($0.peak, $0.waiting) }
    }

    /// Records that one frame was taken by the network stack; returns true when the queue just
    /// dropped below `maxWaiting`, so the session can wake the pacer to encode whatever waited.
    @discardableResult
    func taken() -> Bool {
        counts.withLock { counts in
            let wasCapped = counts.waiting >= Self.maxWaiting
            counts.waiting = max(0, counts.waiting - 1)
            return wasCapped && counts.waiting < Self.maxWaiting
        }
    }

    /// The most frames that waited at once since the last call; starts the next window from now.
    func takePeak() -> Int {
        counts.withLock { counts in
            defer { counts.peak = counts.waiting }
            return counts.peak
        }
    }
}

/// Runs the capture → `VideoPacer` → `VideoEncoder` → `MessageChannel` hot path behind a `Mutex`
/// and a serial drain-owner loop, keeping per-frame capture/encode callbacks completely off the
/// `HostSession` actor (zero per-frame unstructured `Task`s during steady-state streaming).
///
/// Rare lifecycle transitions (first frame arrived, first encode succeeded, encoder failed, watch
/// timers arming from idle) are surfaced back to `HostSession` via callbacks.
private nonisolated final class VideoPipeline: @unchecked Sendable {
    struct BitrateChange: Sendable {
        let frameRate: Int
        let bitrateKbps: Int
        let framesSent: UInt64
    }

    struct StillPlan: Sendable {
        let capture: any FrameSource
        let sequence: UInt64
        let generation: UInt64
        let bitrateKbps: Int
        let photo: StillFrameEncoder.PhotoMemory
    }

    private struct SessionCallbacks: Sendable {
        var onFrameArrived: (@Sendable (UInt64) -> Void)?
        var onEncoderWorked: (@Sendable (UInt64) -> Void)?
        var onEncoderFailed: (@Sendable (String, UInt64) -> Void)?
        var onStartStallWatch: (@Sendable (UInt64) -> Void)?
        var onStartSharpenWatch: (@Sendable (UInt64) -> Void)?
        var onStartStillWatch: (@Sendable (UInt64) -> Void)?
    }

    private struct Signals: Sendable {
        var frameArrivedEpoch: UInt64?
        var encoderWorkedEpoch: UInt64?
        var encoderFailed: (reason: String, epoch: UInt64)?
        var startStallWatchEpoch: UInt64?
        var startSharpenWatchEpoch: UInt64?
        var startStillWatchEpoch: UInt64?
    }

    private enum Action: @unchecked Sendable {
        case encode(CVPixelBuffer, ptsNanos: UInt64, forceKeyframe: Bool, encodeID: UInt64)
        case setBitrate(Int)
        case setMaxQP(Int)
        case setExpectedFrameRate(Int)
        case sendMessage(Message)
        case updateCaptureFPS(Int)
    }

    private struct QueuedAction: @unchecked Sendable {
        let epoch: UInt64
        let action: Action
        let encoder: (any VideoEncoding)?
        let capture: (any FrameSource)?
    }

    /// Captures `VideoPacer`'s encoder/send calls synchronously while `VideoPipeline.state` is locked,
    /// so actual `VideoEncoding` / `MessageChannel` I/O executes immediately after lock release in
    /// strict FIFO order without ever holding the `Mutex` across external calls.
    private final class ActionCollector: VideoEncoding, @unchecked Sendable {
        var actions: [Action] = []

        func start(onOutcome: @escaping @Sendable (VideoEncoder.Outcome) -> Void) async throws {}
        func stop() {}

        func encode(_ pixelBuffer: CVPixelBuffer, ptsNanos: UInt64, forceKeyframe: Bool, encodeID: UInt64) {
            actions.append(.encode(pixelBuffer, ptsNanos: ptsNanos, forceKeyframe: forceKeyframe, encodeID: encodeID))
        }

        func setBitrate(kbps: Int) {
            actions.append(.setBitrate(kbps))
        }

        func setMaxQP(_ maxQP: Int) {
            actions.append(.setMaxQP(maxQP))
        }

        func setExpectedFrameRate(_ fps: Int) {
            actions.append(.setExpectedFrameRate(fps))
        }

        func recordSend(_ message: Message) {
            actions.append(.sendMessage(message))
        }

        func takeActions() -> [Action] {
            guard !actions.isEmpty else { return [] }
            let taken = actions
            actions.removeAll(keepingCapacity: true)
            return taken
        }
    }

    private struct State: @unchecked Sendable {
        var epoch: UInt64 = 0
        var isStreaming = false
        var isPaused = false
        var readyToEmit = false
        var preReadyFrames: [CapturedFrame] = []
        var pacer: VideoPacer?
        var collector: ActionCollector?
        var encoder: (any VideoEncoding)?
        var capture: (any FrameSource)?
        var encoderStarted = false
        var frameArrivedNoted = false
        var encoderWorkedNoted = false
        var encoderFailureNoted = false
        var stallWatchActive = false
        var sharpenWatchActive = false

        var clientTakesStillFrame = false
        var stillDelay: Duration?
        var streamStartBitrateKbps = 0
        var stillDueAt: ContinuousClock.Instant?
        var stillWatchActive = false
        var stillGeneration: UInt64 = 0
        var stillTakenOver: UInt64?
        var stillLinkWaited = 0
        var stillPhoto = StillFrameEncoder.PhotoMemory()

        var actionQueue: [QueuedAction] = []
        var isDraining = false
        var callbacks = SessionCallbacks()
    }

    private static let stillLinkWait: Duration = .milliseconds(100)
    private static let stillLinkWaits = 10
    private static let encodeThreadFlag = ThreadLocalFlag()

    private let channel: MessageChannel
    private let backlog: SendBacklog
    private let clock: any HostClock
    private let reentrancyQueue = DispatchQueue(label: "vantage.video.reentrant", qos: .userInteractive)
    private let state = Mutex(State())

    init(channel: MessageChannel, backlog: SendBacklog, clock: any HostClock) {
        self.channel = channel
        self.backlog = backlog
        self.clock = clock
    }

    func setSessionCallbacks(onFrameArrived: @escaping @Sendable (UInt64) -> Void,
                             onEncoderWorked: @escaping @Sendable (UInt64) -> Void,
                             onEncoderFailed: @escaping @Sendable (String, UInt64) -> Void,
                             onStartStallWatch: @escaping @Sendable (UInt64) -> Void,
                             onStartSharpenWatch: @escaping @Sendable (UInt64) -> Void,
                             onStartStillWatch: @escaping @Sendable (UInt64) -> Void) {
        state.withLock { s in
            s.callbacks = SessionCallbacks(onFrameArrived: onFrameArrived, onEncoderWorked: onEncoderWorked,
                                           onEncoderFailed: onEncoderFailed, onStartStallWatch: onStartStallWatch,
                                           onStartSharpenWatch: onStartSharpenWatch, onStartStillWatch: onStartStillWatch)
        }
    }

    func setStreaming(_ streaming: Bool) {
        state.withLock { $0.isStreaming = streaming }
    }

    func prepare(epoch: UInt64, encoder: any VideoEncoding, adaptive: AdaptiveController, fps: Int,
                 quality: QualityPreset, startBitrateKbps: Int,
                 clientTakesStillFrame: Bool, isPaused: Bool) {
        let backlog = self.backlog
        let collector = ActionCollector()
        var pacer = VideoPacer(encoder: collector, adaptive: adaptive, fps: fps, maxInFlight: 2,
                               isLinkFull: { backlog.isCapped }) { message in
            collector.recordSend(message)
        }
        if isPaused { pacer.pause() }
        state.withLock { s in
            s.epoch = epoch
            s.readyToEmit = false
            s.preReadyFrames.removeAll(keepingCapacity: true)
            s.encoder = encoder
            s.encoderStarted = false
            s.collector = collector
            s.pacer = pacer
            s.frameArrivedNoted = false
            s.encoderWorkedNoted = false
            s.encoderFailureNoted = false
            s.stallWatchActive = false
            s.sharpenWatchActive = false
            s.isPaused = isPaused
            s.clientTakesStillFrame = clientTakesStillFrame
            s.stillDelay = HostSession.stillDelay(for: quality)
            s.streamStartBitrateKbps = startBitrateKbps
            s.stillDueAt = nil
            s.stillWatchActive = false
            s.stillTakenOver = nil
            s.stillLinkWaited = 0
            s.stillPhoto.screenChanged()
            s.stillGeneration &+= 1
        }
    }

    func attachCapture(_ capture: any FrameSource, epoch: UInt64) {
        state.withLock { s in
            guard s.epoch == epoch else { return }
            s.capture = capture
        }
    }

    /// The encoder is up. Only from here does a frame count as the picture being back: one from a
    /// capture whose encoder then fails to start is no picture.
    func encoderStarted(epoch: UInt64) {
        let (signals, callbacks): (Signals, SessionCallbacks) = state.withLock { s in
            guard s.epoch == epoch else { return (Signals(), s.callbacks) }
            s.encoderStarted = true
            var signals = Signals()
            if !s.preReadyFrames.isEmpty, !s.frameArrivedNoted {
                s.frameArrivedNoted = true
                signals.frameArrivedEpoch = epoch
            }
            return (signals, s.callbacks)
        }
        deliver(signals, to: callbacks)
    }

    /// Called once `.streamConfig` has been sent: enables video emission and drains any frame that
    /// arrived while `.streamConfig` was in flight so `.streamConfig` always precedes `.videoConfig`.
    func beginEmitting(epoch: UInt64) {
        let now = clock.now
        let (shouldDrain, signals, callbacks): (Bool, Signals, SessionCallbacks) = state.withLock { s in
            guard s.epoch == epoch else { return (false, Signals(), s.callbacks) }
            s.readyToEmit = true
            var signals = Signals()
            let buffered = s.preReadyFrames
            s.preReadyFrames.removeAll(keepingCapacity: false)
            for frame in buffered {
                if frame.dirtyRatio > VideoPacer.idleDirtyRatio {
                    interruptStillLocked(&s, now: now, signals: &signals)
                }
                if let fps = s.pacer?.ingest(frame, now: now) {
                    s.actionQueue.append(QueuedAction(epoch: s.epoch, action: .updateCaptureFPS(fps), encoder: s.encoder, capture: s.capture))
                }
                collectPendingActions(&s)
                checkTransitionsLocked(&s, signals: &signals)
            }
            let drain = claimDrainLocked(&s)
            return (drain, signals, s.callbacks)
        }
        if shouldDrain { drainLoop() }
        deliver(signals, to: callbacks)
    }

    func ingest(_ frame: CapturedFrame, epoch: UInt64) {
        let now = clock.now
        let (shouldDrain, signals, callbacks): (Bool, Signals, SessionCallbacks) = state.withLock { s in
            guard s.epoch == epoch, s.isStreaming else { return (false, Signals(), s.callbacks) }
            var signals = Signals()
            if s.encoderStarted, !s.frameArrivedNoted {
                s.frameArrivedNoted = true
                signals.frameArrivedEpoch = epoch
            }
            guard s.readyToEmit else {
                // Keep at most 2 frames until `.streamConfig` finishes sending: preserves frame 1
                // and latest frame for short finite captures without ever queuing unbounded buffers.
                if s.preReadyFrames.count < 2 {
                    s.preReadyFrames.append(frame)
                } else {
                    s.preReadyFrames[1] = frame
                }
                return (false, signals, s.callbacks)
            }
            if frame.dirtyRatio > VideoPacer.idleDirtyRatio {
                interruptStillLocked(&s, now: now, signals: &signals)
            }
            if frame.dirtyRatio >= StillFrameEncoder.PhotoMemory.changedRatio { s.stillPhoto.screenChanged() }
            if let fps = s.pacer?.ingest(frame, now: now) {
                s.actionQueue.append(QueuedAction(epoch: s.epoch, action: .updateCaptureFPS(fps), encoder: s.encoder, capture: s.capture))
            }
            collectPendingActions(&s)
            checkTransitionsLocked(&s, signals: &signals)
            let drain = claimDrainLocked(&s)
            return (drain, signals, s.callbacks)
        }
        if shouldDrain { drainLoop() }
        deliver(signals, to: callbacks)
    }

    func emit(_ outcome: VideoEncoder.Outcome, epoch: UInt64) {
        if Self.encodeThreadFlag.isActive {
            // An encoder answered synchronously from inside `encode(...)` (e.g. FailingEncoder or a
            // synchronous VideoToolbox error): break recursion so `encode` unwinds before retry.
            reentrancyQueue.async { [weak self] in self?.emit(outcome, epoch: epoch) }
            return
        }
        let now = clock.now
        let (shouldDrain, signals, callbacks): (Bool, Signals, SessionCallbacks) = state.withLock { s in
            guard s.epoch == epoch, s.isStreaming else { return (false, Signals(), s.callbacks) }
            var signals = Signals()
            s.pacer?.encoderReported(outcome, now: now)
            if case .encoded = outcome, !s.encoderWorkedNoted {
                s.encoderWorkedNoted = true
                signals.encoderWorkedEpoch = epoch
            }
            collectPendingActions(&s)
            checkTransitionsLocked(&s, signals: &signals)
            armStillLocked(&s, now: now, signals: &signals)
            let drain = claimDrainLocked(&s)
            return (drain, signals, s.callbacks)
        }
        if shouldDrain { drainLoop() }
        deliver(signals, to: callbacks)
    }

    func linkDrained() {
        let now = clock.now
        let (shouldDrain, signals, callbacks): (Bool, Signals, SessionCallbacks) = state.withLock { s in
            guard s.isStreaming, s.pacer != nil else { return (false, Signals(), s.callbacks) }
            var signals = Signals()
            s.pacer?.linkDrained(now: now)
            collectPendingActions(&s)
            checkTransitionsLocked(&s, signals: &signals)
            let drain = claimDrainLocked(&s)
            return (drain, signals, s.callbacks)
        }
        if shouldDrain { drainLoop() }
        deliver(signals, to: callbacks)
    }

    /// Wakes target FPS immediately on input when throttled to text mode and interrupts any pending still.
    func noteInput() {
        let now = clock.now
        let (shouldDrain, signals, callbacks): (Bool, Signals, SessionCallbacks) = state.withLock { s in
            guard s.isStreaming else { return (false, Signals(), s.callbacks) }
            var signals = Signals()
            if let fps = s.pacer?.noteInput() {
                s.actionQueue.append(QueuedAction(epoch: s.epoch, action: .updateCaptureFPS(fps), encoder: s.encoder, capture: s.capture))
                collectPendingActions(&s)
            }
            interruptStillLocked(&s, now: now, signals: &signals)
            let drain = claimDrainLocked(&s)
            return (drain, signals, s.callbacks)
        }
        if shouldDrain { drainLoop() }
        deliver(signals, to: callbacks)
    }

    func interruptStill() {
        let now = clock.now
        let (signals, callbacks): (Signals, SessionCallbacks) = state.withLock { s in
            var signals = Signals()
            interruptStillLocked(&s, now: now, signals: &signals)
            return (signals, s.callbacks)
        }
        deliver(signals, to: callbacks)
    }

    func clearStillTakenOverAndInterrupt() {
        let now = clock.now
        let (signals, callbacks): (Signals, SessionCallbacks) = state.withLock { s in
            s.stillTakenOver = nil
            var signals = Signals()
            interruptStillLocked(&s, now: now, signals: &signals)
            return (signals, s.callbacks)
        }
        deliver(signals, to: callbacks)
    }

    func requestKeyframe() {
        let now = clock.now
        let (shouldDrain, signals, callbacks): (Bool, Signals, SessionCallbacks) = state.withLock { s in
            guard s.isStreaming else { return (false, Signals(), s.callbacks) }
            var signals = Signals()
            interruptStillLocked(&s, now: now, signals: &signals)
            s.pacer?.requestKeyframe(now: now)
            collectPendingActions(&s)
            checkTransitionsLocked(&s, signals: &signals)
            let drain = claimDrainLocked(&s)
            return (drain, signals, s.callbacks)
        }
        if shouldDrain { drainLoop() }
        deliver(signals, to: callbacks)
    }

    func pause() {
        let now = clock.now
        let (signals, callbacks): (Signals, SessionCallbacks) = state.withLock { s in
            s.isPaused = true
            s.pacer?.pause()
            s.sharpenWatchActive = false
            var signals = Signals()
            interruptStillLocked(&s, now: now, signals: &signals)
            return (signals, s.callbacks)
        }
        deliver(signals, to: callbacks)
    }

    func resume() {
        let now = clock.now
        let (shouldDrain, signals, callbacks): (Bool, Signals, SessionCallbacks) = state.withLock { s in
            s.isPaused = false
            var signals = Signals()
            s.pacer?.resume(now: now)
            collectPendingActions(&s)
            checkTransitionsLocked(&s, signals: &signals)
            let drain = claimDrainLocked(&s)
            return (drain, signals, s.callbacks)
        }
        if shouldDrain { drainLoop() }
        deliver(signals, to: callbacks)
    }

    func apply(feedback: QualityFeedback, backlogged: Bool) -> BitrateChange? {
        let (change, shouldDrain): (BitrateChange?, Bool) = state.withLock { s in
            guard var pacer = s.pacer else { return (nil, false) }
            let before = pacer.bitrateKbps
            pacer.apply(feedback: feedback, backlogged: backlogged)
            s.pacer = pacer
            collectPendingActions(&s)
            let drain = claimDrainLocked(&s)
            let change: BitrateChange? = pacer.bitrateKbps != before
                ? BitrateChange(frameRate: pacer.frameRate, bitrateKbps: pacer.bitrateKbps, framesSent: pacer.framesSent)
                : nil
            return (change, drain)
        }
        if shouldDrain { drainLoop() }
        return change
    }

    func setQuality(_ preset: QualityPreset) -> BitrateChange? {
        let now = clock.now
        let (change, shouldDrain, signals, callbacks): (BitrateChange?, Bool, Signals, SessionCallbacks) = state.withLock { s in
            s.stillDelay = HostSession.stillDelay(for: preset)
            s.stillTakenOver = nil
            var signals = Signals()
            var change: BitrateChange?
            if var pacer = s.pacer {
                let before = pacer.bitrateKbps
                if let fps = pacer.setQuality(preset, now: now) {
                    s.actionQueue.append(QueuedAction(epoch: s.epoch, action: .updateCaptureFPS(fps), encoder: s.encoder, capture: s.capture))
                }
                s.pacer = pacer
                collectPendingActions(&s)
                if pacer.bitrateKbps != before {
                    change = BitrateChange(frameRate: pacer.frameRate, bitrateKbps: pacer.bitrateKbps, framesSent: pacer.framesSent)
                }
            }
            checkTransitionsLocked(&s, signals: &signals)
            interruptStillLocked(&s, now: now, signals: &signals)
            let drain = claimDrainLocked(&s)
            return (change, drain, signals, s.callbacks)
        }
        if shouldDrain { drainLoop() }
        deliver(signals, to: callbacks)
        return change
    }

    func encodeToWatch(epoch: UInt64) -> (encodeID: UInt64, deadline: ContinuousClock.Instant)? {
        state.withLock { s in
            guard s.epoch == epoch, s.isStreaming else { return nil }
            guard let outstanding = s.pacer?.outstanding else {
                s.stallWatchActive = false
                return nil
            }
            return outstanding
        }
    }

    func encodeTimedOut(_ encodeID: UInt64, epoch: UInt64) {
        let now = clock.now
        let (shouldDrain, signals, callbacks): (Bool, Signals, SessionCallbacks) = state.withLock { s in
            guard s.epoch == epoch, s.isStreaming else { return (false, Signals(), s.callbacks) }
            var signals = Signals()
            s.pacer?.encodeTimedOut(encodeID, now: now)
            collectPendingActions(&s)
            checkTransitionsLocked(&s, signals: &signals)
            let drain = claimDrainLocked(&s)
            return (drain, signals, s.callbacks)
        }
        if shouldDrain { drainLoop() }
        deliver(signals, to: callbacks)
    }

    func sharpenToWatch(epoch: UInt64) -> ContinuousClock.Instant? {
        state.withLock { s in
            guard s.epoch == epoch, s.isStreaming else { return nil }
            guard let deadline = s.pacer?.sharpenDeadline else {
                s.sharpenWatchActive = false
                return nil
            }
            return deadline
        }
    }

    func sharpenIfDue(epoch: UInt64) -> Int? {
        let now = clock.now
        let (qp, shouldDrain, signals, callbacks): (Int?, Bool, Signals, SessionCallbacks) = state.withLock { s in
            guard s.epoch == epoch, s.isStreaming else { return (nil, false, Signals(), s.callbacks) }
            var signals = Signals()
            let qp = s.pacer?.sharpenIfDue(now: now)
            collectPendingActions(&s)
            checkTransitionsLocked(&s, signals: &signals)
            let drain = claimDrainLocked(&s)
            return (qp, drain, signals, s.callbacks)
        }
        if shouldDrain { drainLoop() }
        deliver(signals, to: callbacks)
        return qp
    }

    func stillToWatch(epoch: UInt64) -> ContinuousClock.Instant? {
        state.withLock { s in
            guard s.epoch == epoch, s.isStreaming, let due = s.stillDueAt else {
                if s.epoch == epoch { s.stillWatchActive = false }
                return nil
            }
            return due
        }
    }

    func beginStillCapture(epoch: UInt64) -> StillPlan? {
        let now = clock.now
        let linkClear = backlog.waiting == 0
        return state.withLock { s in
            guard s.epoch == epoch, let due = s.stillDueAt, now >= due else { return nil }
            s.stillDueAt = nil
            guard stillWantedLocked(s), let capture = s.capture, let pacer = s.pacer,
                  let sequence = pacer.lastSentVideoSequence else { return nil }
            guard linkClear else {
                s.stillLinkWaited += 1
                if s.stillLinkWaited <= Self.stillLinkWaits {
                    s.stillDueAt = now + Self.stillLinkWait
                } else {
                    s.stillTakenOver = sequence
                }
                return nil
            }
            s.stillLinkWaited = 0
            return StillPlan(capture: capture, sequence: sequence, generation: s.stillGeneration, bitrateKbps: pacer.bitrateKbps, photo: s.stillPhoto)
        }
    }

    /// What compressing a still taught, unless most of the screen has changed since.
    func rememberStill(_ photo: StillFrameEncoder.PhotoMemory, epoch: UInt64) {
        state.withLock { s in
            guard s.epoch == epoch, s.stillPhoto.isSameScreen(as: photo) else { return }
            s.stillPhoto = photo
        }
    }

    func isStillCurrent(epoch: UInt64, generation: UInt64, sequence: UInt64) -> Bool {
        let linkClear = backlog.waiting == 0
        return state.withLock { s in
            s.epoch == epoch && s.stillGeneration == generation && stillWantedLocked(s) && linkClear
                && s.pacer?.lastSentVideoSequence == sequence
        }
    }

    func markStillTakenOver(epoch: UInt64, generation: UInt64, sequence: UInt64) {
        state.withLock { s in
            guard s.epoch == epoch, s.stillGeneration == generation else { return }
            s.stillTakenOver = sequence
        }
    }

    func completeStillCapture(epoch: UInt64, generation: UInt64, sequence: UInt64) -> Bool {
        let linkClear = backlog.waiting == 0
        return state.withLock { s in
            guard s.epoch == epoch, s.stillGeneration == generation, stillWantedLocked(s), linkClear,
                  s.pacer?.lastSentVideoSequence == sequence else { return false }
            s.stillTakenOver = sequence
            return true
        }
    }

    func liveCounts() -> (framesSent: UInt64, bytesSent: UInt64, bitrateKbps: Int)? {
        state.withLock { s in
            guard let pacer = s.pacer else { return nil }
            return (pacer.framesSent, pacer.bytesSent, pacer.bitrateKbps)
        }
    }

    func reset(toEpoch nextEpoch: UInt64) {
        state.withLock { s in
            s.epoch = nextEpoch
            s.readyToEmit = false
            s.preReadyFrames.removeAll(keepingCapacity: false)
            s.pacer = nil
            s.collector = nil
            s.encoder = nil
            s.capture = nil
            s.frameArrivedNoted = false
            s.encoderWorkedNoted = false
            s.encoderFailureNoted = false
            s.stallWatchActive = false
            s.sharpenWatchActive = false
            s.stillDueAt = nil
            s.stillWatchActive = false
            s.stillTakenOver = nil
            s.stillLinkWaited = 0
            s.stillGeneration &+= 1
            s.actionQueue.removeAll(keepingCapacity: false)
        }
    }

    func markClosed() {
        state.withLock { s in
            s.isStreaming = false
            s.epoch &+= 1
            s.readyToEmit = false
            s.preReadyFrames.removeAll(keepingCapacity: false)
            s.pacer = nil
            s.collector = nil
            s.encoder = nil
            s.capture = nil
            s.stallWatchActive = false
            s.sharpenWatchActive = false
            s.stillDueAt = nil
            s.stillWatchActive = false
            s.stillGeneration &+= 1
            s.actionQueue.removeAll(keepingCapacity: false)
            s.callbacks = SessionCallbacks()
        }
    }

    // MARK: Lock-confined helpers

    private func collectPendingActions(_ s: inout State) {
        guard let collector = s.collector else { return }
        let actions = collector.takeActions()
        guard !actions.isEmpty else { return }
        let epoch = s.epoch
        let encoder = s.encoder
        let capture = s.capture
        for action in actions {
            s.actionQueue.append(QueuedAction(epoch: epoch, action: action, encoder: encoder, capture: capture))
        }
    }

    private func checkTransitionsLocked(_ s: inout State, signals: inout Signals) {
        if let pacer = s.pacer {
            if pacer.hasFailed, !s.encoderFailureNoted {
                s.encoderFailureNoted = true
                signals.encoderFailed = (pacer.failureReason, s.epoch)
            }
            if pacer.outstanding != nil, !s.stallWatchActive {
                s.stallWatchActive = true
                signals.startStallWatchEpoch = s.epoch
            }
            if pacer.sharpenDeadline != nil, !s.sharpenWatchActive {
                s.sharpenWatchActive = true
                signals.startSharpenWatchEpoch = s.epoch
            }
        }
    }

    private func stillWantedLocked(_ s: State) -> Bool {
        guard s.clientTakesStillFrame, !s.isPaused, s.isStreaming, let pacer = s.pacer, pacer.isSettled,
              let sequence = pacer.lastSentVideoSequence, sequence != s.stillTakenOver,
              s.stillDelay != nil else { return false }
        return pacer.bitrateKbps * 100 >= s.streamStartBitrateKbps * 80
    }

    private func armStillLocked(_ s: inout State, now: ContinuousClock.Instant, signals: inout Signals) {
        guard s.stillDueAt == nil, stillWantedLocked(s), let delay = s.stillDelay else { return }
        s.stillDueAt = now + delay
        if !s.stillWatchActive {
            s.stillWatchActive = true
            signals.startStillWatchEpoch = s.epoch
        }
    }

    private func interruptStillLocked(_ s: inout State, now: ContinuousClock.Instant, signals: inout Signals) {
        s.stillGeneration &+= 1
        s.stillDueAt = nil
        s.stillLinkWaited = 0
        armStillLocked(&s, now: now, signals: &signals)
    }

    private func claimDrainLocked(_ s: inout State) -> Bool {
        guard !s.isDraining, !s.actionQueue.isEmpty else { return false }
        s.isDraining = true
        return true
    }

    // MARK: Out-of-lock execution

    private func drainLoop() {
        while true {
            let batch: [QueuedAction] = state.withLock { s in
                if s.actionQueue.isEmpty {
                    s.isDraining = false
                    return []
                }
                let next = s.actionQueue
                s.actionQueue.removeAll(keepingCapacity: true)
                return next
            }
            if batch.isEmpty { return }
            for item in batch {
                execute(item)
            }
        }
    }

    private func execute(_ item: QueuedAction) {
        let stillValid: Bool = state.withLock { s in
            guard s.epoch == item.epoch, s.isStreaming else { return false }
            if case .sendMessage = item.action {
                return !s.isPaused && s.readyToEmit
            }
            return true
        }
        guard stillValid else { return }
        switch item.action {
        case .encode(let pixelBuffer, let ptsNanos, let forceKeyframe, let encodeID):
            guard let encoder = item.encoder else { return }
            Self.encodeThreadFlag.withActive {
                encoder.encode(pixelBuffer, ptsNanos: ptsNanos, forceKeyframe: forceKeyframe, encodeID: encodeID)
            }
        case .setBitrate(let kbps):
            item.encoder?.setBitrate(kbps: kbps)
        case .setMaxQP(let maxQP):
            item.encoder?.setMaxQP(maxQP)
        case .setExpectedFrameRate(let fps):
            item.encoder?.setExpectedFrameRate(fps)
        case .updateCaptureFPS(let fps):
            item.capture?.updateFPS(fps)
        case .sendMessage(let message):
            guard case .videoFrame = message else {
                channel.sendDetached(message)
                return
            }
            let backlog = self.backlog
            backlog.sent()
            channel.send(message) { [weak self] _ in
                if backlog.taken() {
                    self?.linkDrained()
                }
            }
        }
    }

    private func deliver(_ signals: Signals, to callbacks: SessionCallbacks) {
        if let epoch = signals.frameArrivedEpoch { callbacks.onFrameArrived?(epoch) }
        if let epoch = signals.encoderWorkedEpoch { callbacks.onEncoderWorked?(epoch) }
        if let failed = signals.encoderFailed { callbacks.onEncoderFailed?(failed.reason, failed.epoch) }
        if let epoch = signals.startStallWatchEpoch { callbacks.onStartStallWatch?(epoch) }
        if let epoch = signals.startSharpenWatchEpoch { callbacks.onStartSharpenWatch?(epoch) }
        if let epoch = signals.startStillWatchEpoch { callbacks.onStartStillWatch?(epoch) }
    }
}

/// Nonisolated inbound fast-path handler for `MessageChannel.setFastPathHandler`: consumes
/// high-rate `.pointerEvent` (`.move` / `.moveBy`), `.scrollEvent`, moving fingers (`.touchEvent`
/// with nothing landing or lifting), a moving Pencil (`.stylusEvent`), and `.ping` inline on
/// `vantage.channel` ONLY when `pendingSlow == 0` (no earlier control, click, key, clipboard,
/// pause, or disconnect message is queued or executing on `HostSession`).
///
/// This guarantees strict wire FIFO ordering across every message kind while avoiding `HostSession`
/// actor hops for steady-state pointer motion, trackpad scrolling, and keepalive pings.
private nonisolated final class InboundFastPath: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var isStreaming = false
        var isFilesOnly = false
        var isInputOnly = false
        var isWindowSession = false
        var hasSelectedWindow = false
        var isPaused = false
        var windowPaused = false
        var windowEnding = false
        /// `HostSession` is measuring a press against `tapSlop`, so it has to see its moves.
        var tracksPress = false
        var displayAsleep = false
        var screenLocked = false
        var clientTakesLiveMic = false
        var activeLiveMic = false
        var holder: ObjectIdentifier?
        var injector: (any InputSink)?
        var windowStillVisible: (@Sendable () -> Bool)?
        /// Slow-path messages decoded on `vantage.channel` that `HostSession` has not finished yet.
        var pendingSlow = 0
        /// Latched when the peer sends `.disconnect`, even while the host is awaiting capture startup.
        var sawDisconnect = false
    }

    private let channel: MessageChannel
    private let videoPipeline: VideoPipeline
    private let power: any HostPowerControl
    private let agents: (any HostAgents)?
    private let liveMic: (any HostLiveMic)?
    private let state = Mutex(State())

    init(channel: MessageChannel, videoPipeline: VideoPipeline, power: any HostPowerControl, agents: (any HostAgents)?,
         liveMic: (any HostLiveMic)? = nil) {
        self.channel = channel
        self.videoPipeline = videoPipeline
        self.power = power
        self.agents = agents
        self.liveMic = liveMic
    }

    func setSessionState(streaming: Bool, filesOnly: Bool) {
        state.withLock { s in
            s.isStreaming = streaming
            s.isFilesOnly = filesOnly
        }
    }

    func setInputOnly(_ value: Bool) { state.withLock { $0.isInputOnly = value } }
    func setWindowSession(_ value: Bool) { state.withLock { $0.isWindowSession = value } }
    func setHasSelectedWindow(_ value: Bool) { state.withLock { $0.hasSelectedWindow = value } }
    func setWindowPaused(_ value: Bool) { state.withLock { $0.windowPaused = value } }
    func setWindowEnding(_ value: Bool) { state.withLock { $0.windowEnding = value } }
    func setTracksPress(_ value: Bool) { state.withLock { $0.tracksPress = value } }
    func setPaused(_ value: Bool) { state.withLock { $0.isPaused = value } }
    func setDisplayAsleep(_ value: Bool) { state.withLock { $0.displayAsleep = value } }
    func setScreenLocked(_ value: Bool) { state.withLock { $0.screenLocked = value } }
    func setClientTakesLiveMic(_ value: Bool) { state.withLock { $0.clientTakesLiveMic = value } }
    func setActiveLiveMic(_ value: Bool) { state.withLock { $0.activeLiveMic = value } }
    func setHolder(_ holder: ObjectIdentifier) { state.withLock { $0.holder = holder } }
    func setInjector(_ injector: (any InputSink)?) { state.withLock { $0.injector = injector } }
    func setWindowStillVisible(_ check: (@Sendable () -> Bool)?) { state.withLock { $0.windowStillVisible = check } }

    var sawPeerDisconnect: Bool { state.withLock { $0.sawDisconnect } }

    /// Something that isn't a message of its own is dealt with before the messages that follow;
    /// `finishSlowMessage` ends it.
    func beginSlowMessage() { state.withLock { $0.pendingSlow += 1 } }

    func finishSlowMessage() {
        state.withLock { s in
            s.pendingSlow = max(0, s.pendingSlow - 1)
        }
    }

    /// Runs synchronously on `MessageChannel`'s serial receive queue (`vantage.channel`).
    func tryConsume(_ message: Message) -> Bool {
        switch message {
        case .ping(let ping):
            let allowed = state.withLock { s -> Bool in
                guard s.pendingSlow == 0, s.isStreaming || s.isFilesOnly, !s.windowEnding else {
                    s.pendingSlow += 1
                    return false
                }
                return true
            }
            guard allowed else { return false }
            channel.sendDetached(.pong(Pong(echoNanos: ping.sentAtNanos)))
            return true

        case .pointerEvent(let event) where event.action == .move || event.action == .moveBy:
            guard let target = acquireInlineInputTarget() else { return false }
            videoPipeline.noteInput()
            agents?.humanInput()
            if target.isWindow {
                guard target.stillVisible?() != false else { return true }
                power.noteWindowInput()
            }
            target.injector.handle(event)
            return true

        case .scrollEvent(let event):
            guard let target = acquireInlineInputTarget() else { return false }
            videoPipeline.noteInput()
            agents?.humanInput()
            if target.isWindow {
                guard target.stillVisible?() != false else { return true }
                power.noteWindowInput()
            }
            target.injector.handle(event)
            return true

        case .touchEvent(let event) where !event.contacts.isEmpty && event.contacts.allSatisfy { $0.phase == .move }:
            guard let target = acquireInlineInputTarget(desktopOnly: true) else { return false }
            videoPipeline.noteInput()
            agents?.humanInput()
            target.injector.handle(event)
            return true

        case .stylusEvent(let event) where event.phase == .move || event.phase == .hover:
            guard let target = acquireInlineInputTarget(desktopOnly: true) else { return false }
            videoPipeline.noteInput()
            agents?.humanInput()
            target.injector.handle(event)
            return true

        case .disconnect:
            state.withLock { s in
                s.sawDisconnect = true
                s.pendingSlow += 1
            }
            return false

        case .liveMicAudio(let audio):
            guard let liveMic else { return true }
            enum Disposition { case write(ObjectIdentifier), drop, slowPath }
            let disposition = state.withLock { s -> Disposition in
                if s.pendingSlow > 0 {
                    s.pendingSlow += 1
                    return .slowPath
                }
                guard s.isStreaming, !s.isInputOnly, !s.isWindowSession,
                      !s.windowEnding, !s.screenLocked, s.clientTakesLiveMic, s.activeLiveMic,
                      let holder = s.holder else {
                    return .drop
                }
                return .write(holder)
            }
            switch disposition {
            case .write(let holder):
                liveMic.write(audio, for: holder)
                return true
            case .drop:
                return true
            case .slowPath:
                return false
            }

        default:
            state.withLock { $0.pendingSlow += 1 }
            return false
        }
    }

    /// `desktopOnly`: fingers and the Pencil, which a window session doesn't take and a press being
    /// measured (`tracksPress`) keeps on the actor.
    private func acquireInlineInputTarget(desktopOnly: Bool = false) -> (injector: any InputSink, isWindow: Bool, stillVisible: (@Sendable () -> Bool)?)? {
        state.withLock { s in
            guard s.pendingSlow == 0, s.isStreaming, !s.windowEnding, let injector = s.injector,
                  !desktopOnly || !s.isWindowSession && !s.tracksPress else {
                s.pendingSlow += 1
                return nil
            }
            if s.isInputOnly {
                guard !power.isDisplayAsleep else {
                    s.pendingSlow += 1
                    return nil
                }
            } else if s.displayAsleep {
                s.pendingSlow += 1
                return nil
            }
            if s.isWindowSession {
                guard s.hasSelectedWindow, !s.isPaused, !s.windowPaused else {
                    s.pendingSlow += 1
                    return nil
                }
            }
            return (injector, s.isWindowSession, s.windowStillVisible)
        }
    }
}

/// Per-thread boolean flag backed by a POSIX TLS slot; detects synchronous encoder callbacks
/// invoked from inside `VideoEncoding.encode(...)` without heap allocations.
private nonisolated final class ThreadLocalFlag: Sendable {
    private let key: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key, nil)
        return key
    }()

    var isActive: Bool {
        pthread_getspecific(key) != nil
    }

    func withActive<T>(_ body: () -> T) -> T {
        let previous = pthread_getspecific(key)
        pthread_setspecific(key, UnsafeRawPointer(bitPattern: 1))
        defer { pthread_setspecific(key, previous) }
        return body()
    }
}
