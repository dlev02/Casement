import Foundation
import Network
import Testing
import VantageCore
@testable import VantageClientLogic
@testable import VantageHostSession

// MARK: A loopback host for the screen session model

/// What the mock host's screen connection does once it's up.
private enum ScreenBehaviour: Sendable {
    case stay
    /// Drop the screen once the client has sent `count` messages after the stream request, then
    /// take the next connection and stay.
    case dropAfter(Int)
}

private final class MockOwner: Sendable {}

/// Stands in for Casement Host on loopback: authenticates, offers files (keeping them without the
/// screen or not, like a current or an older host), takes the file channel, and answers Curtain
/// as told.
private final class MockScreenHost: @unchecked Sendable {
    private let listener: NWListener
    private let registry = AttachTokenRegistry<MockOwner>()
    private let lock = NSLock()
    private let directory: URL
    private let keepsFiles: Bool
    private let behaviour: ScreenBehaviour
    /// Answer every `curtainRequest` with this (nil: the curtain goes up as asked).
    private let curtainRefusal: String?
    private let canManageVirtualDisplay: Bool
    private let platform: HostPlatform?
    private let supportsSearch: Bool
    enum DisplayEvent: Equatable, Sendable {
        case select(SelectDisplay)
        case restoreDisplays
    }

    private var screens = 0
    private var dropped = false
    private var engines: [FileTransferEngine] = []
    private var displayEvents: [DisplayEvent] = []
    private var inputEvents: [(message: Message, at: ContinuousClock.Instant)] = []
    private var screenChannel: MessageChannel?

    /// Answers the last stream request, as a host does once its display is fitted.
    func sendStreamConfig() async throws {
        let display = DisplayInfo(id: 1, name: "Display", pixelWidth: 2732, pixelHeight: 2048, pointWidth: 1366, pointHeight: 1024, scale: 2,
                                  originX: 0, originY: 0, isMain: true, isBuiltIn: false, isVirtual: false, refreshRate: 60)
        try await lock.withLock { screenChannel }?.send(.streamConfig(StreamConfig(display: display, codec: .hevc, fps: 60, bitrateKbps: 20_000)))
    }

    var port: UInt16 { listener.port!.rawValue }
    var screenCount: Int { lock.withLock { screens } }
    var receivedDisplayEvents: [DisplayEvent] { lock.withLock { displayEvents } }
    var receivedInputEvents: [(message: Message, at: ContinuousClock.Instant)] { lock.withLock { inputEvents } }

    init(keepsFiles: Bool, behaviour: ScreenBehaviour = .stay, curtainRefusal: String? = nil,
         canManageVirtualDisplay: Bool = false, platform: HostPlatform? = nil, supportsSearch: Bool = false) async throws {
        self.keepsFiles = keepsFiles
        self.behaviour = behaviour
        self.curtainRefusal = curtainRefusal
        self.canManageVirtualDisplay = canManageVirtualDisplay
        self.platform = platform
        self.supportsSearch = supportsSearch
        directory = FileManager.default.temporaryDirectory.appending(path: "screen-mock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        listener = try NWListener(using: VantageNetwork.tcpParameters(), on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            Task { await self.accept(MessageChannel(connection: connection, label: "mock.host", maxBufferedMessages: 64)) }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            listener.stateUpdateHandler = { [listener] state in
                if case .ready = state { listener.stateUpdateHandler = nil; continuation.resume() }
                else if case .failed(let error) = state { listener.stateUpdateHandler = nil; continuation.resume(throwing: error) }
            }
            listener.start(queue: .global())
        }
    }

    func stop() {
        listener.cancel()
        let running = lock.withLock { engines }
        Task { for engine in running { await engine.close() } }
        try? FileManager.default.removeItem(at: directory)
    }

    private func accept(_ channel: MessageChannel) async {
        do {
            try await channel.start()
            guard let first = try await channel.receive() else { return }
            let peer = Self.host(channel.remoteEndpoint)
            switch first {
            case .hello(let hello):
                try await screen(channel, hello: hello, peer: peer)
            case .attachMedia(let attach):
                guard registry.claim(attach.sessionToken, peer: peer) != nil else { await channel.close(); return }
                let engine = FileTransferEngine(channel: channel, role: .host, configuration: .init(receiveDirectory: directory))
                lock.withLock { engines.append(engine) }
                await engine.run()
            default:
                await channel.close()
            }
        } catch {
            await channel.close()
        }
    }

    private func screen(_ channel: MessageChannel, hello: Hello, peer: String) async throws {
        let number = lock.withLock { screens += 1; screenChannel = channel; return screens }
        try await channel.send(.challenge(MockHost.challenge(for: hello, identity: MockHost.identity, hostName: "Mock Mac", isPaired: true,
                                                             hostPlatform: platform).0))
        guard case .authenticate? = try await channel.receive() else { throw ChannelError.closed }
        let owner = MockOwner()
        let token = registry.issue(for: owner, peer: peer)
        let capabilities = HostCapabilities(codecs: [.hevc], canManageVirtualDisplay: canManageVirtualDisplay, clipboard: true, maxFPS: 60,
                                            fileTransfer: true, filesOnlySessions: keepsFiles ? true : nil, platform: platform, curtain: true,
                                            search: supportsSearch ? true : nil)
        try await channel.send(.authResult(AuthResult(status: .ok, sessionToken: token, capabilities: capabilities)))
        guard case .selectDisplay(let initial)? = try await channel.receive() else { throw ChannelError.closed }
        lock.withLock { displayEvents.append(.select(initial)) }
        var received = 0
        while let message = try await channel.receive() {
            received += 1
            switch message {
            case .curtainRequest(let request):
                let status = curtainRefusal.map { CurtainStatus(isUp: false, unavailable: $0) } ?? CurtainStatus(isUp: request.enabled)
                try await channel.send(.curtainStatus(status))
            case .selectDisplay(let select):
                lock.withLock { displayEvents.append(.select(select)) }
            case .hostCommand(let command) where command.command == .restoreDisplays:
                lock.withLock { displayEvents.append(.restoreDisplays) }
            case .hostCommand(let command) where command.command == .openSearch:
                lock.withLock { inputEvents.append((message, .now)) }
            case .textInput, .keyEvent:
                lock.withLock { inputEvents.append((message, .now)) }
            default:
                break
            }
            if case .dropAfter(let count) = behaviour, number == 1, received >= count, !lock.withLock({ dropped }) {
                lock.withLock { dropped = true }
                break
            }
        }
        registry.revoke(owner: owner)
        await channel.close()
    }

    private static func host(_ endpoint: NWEndpoint?) -> String {
        guard case .hostPort(let host, _)? = endpoint else { return "?" }
        switch host {
        case .ipv4(let a): return a.debugDescription
        case .ipv6(let a): return a.debugDescription
        case .name(let n, _): return n
        @unknown default: return "?"
        }
    }
}

/// The saved computer and what the session records about it, in memory.
@MainActor private final class FakeStore: ScreenSessionStore {
    var device: SavedDevice
    var connections = 0
    init(device: SavedDevice) { self.device = device }
    func savedDevice(_ id: UUID) -> SavedDevice? { device.id == id ? device : nil }
    func markConnected(_ device: SavedDevice) { connections += 1 }
    func recordPlatform(_ platform: HostPlatform, for id: UUID) { device.os = platform.savedOS }
    func recordHostKey(_ key: Data, for id: UUID) { device.hostPublicKey = key }
    func adoptHostNaturalScroll(_ natural: Bool, for id: UUID) { if device.naturalScrollChosen != true { device.naturalScroll = natural } }
    func setPlayMacAudio(_ on: Bool, for id: UUID) { device.playMacAudio = on; device.playMacAudioChosen = true }
    func setCurtain(_ on: Bool, for id: UUID) { device.curtain = on }
    func setUseVirtualDisplay(_ on: Bool, for id: UUID) { device.useVirtualDisplay = on; device.fitDisplayChosen = true }
    func setQuality(_ preset: QualityPreset, for id: UUID) { device.quality = preset }
}

private enum Failure: Error { case timedOut(String) }

@MainActor
private func waitUntil(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw Failure.timedOut(what) }
        try await Task.sleep(for: .milliseconds(20))
    }
}

private func scratchFile(bytes: Int) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: "screen-session-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: "Holiday.mov")
    try Data(count: bytes).write(to: url)
    return url
}

private let viewport = Viewport(widthPoints: 800, heightPoints: 600, scale: 2)

/// A model on a fresh identity and its own files, against `host`.
@MainActor
private func makeModel(host: MockScreenHost, store: FakeStore) throws -> ScreenSessionModel {
    let files = FileTransferController(receiveDirectory: FileManager.default.temporaryDirectory.appending(path: "screen-received-\(UUID().uuidString)"))
    let session = ClientSession(identity: DeviceIdentity(), files: files)
    session.reconnectDelay = { _ in .milliseconds(50) }
    return ScreenSessionModel(device: store.device, store: store, session: session, viewport: viewport)
}

// MARK: Tests

/// What the screen session model decides by itself: where Type Password goes, when Disconnect
/// asks, what a refused Curtain does to the saved choice, and what a lost connection resets.
@Suite(.timeLimit(.minutes(1)), .serialized)
struct ScreenSessionModelTests {
    private static let unlocked = HostStatus(isScreenLocked: false, isSecureInputActive: false, inputPath: .native)
    private static let locked = HostStatus(isScreenLocked: true, isSecureInputActive: false, inputPath: .native)
    private static let secureField = HostStatus(isScreenLocked: false, isSecureInputActive: true, inputPath: .native)

    /// The whole routing table for the key button.
    @Test func typePasswordRouting() {
        let pc = HostNoun(.windows), mac = HostNoun.mac
        #expect(TypePasswordDecision.decide(host: pc, hasPassword: true, hasAccountName: false, status: Self.locked) == .nothing,
                "a PC's lock screen is out of reach without Casement Host Service")
        var reachable = Self.locked
        reachable.controlsSecureDesktop = true
        #expect(TypePasswordDecision.decide(host: pc, hasPassword: true, hasAccountName: false, status: reachable) == .lockScreen)
        #expect(TypePasswordDecision.decide(host: pc, hasPassword: false, hasAccountName: false, status: reachable) == .ask(.missing))
        #expect(TypePasswordDecision.decide(host: pc, hasPassword: true, hasAccountName: false, status: Self.unlocked) == .type)
        #expect(TypePasswordDecision.decide(host: pc, hasPassword: true, hasAccountName: false, status: Self.secureField) == .nothing)
        #expect(TypePasswordDecision.decide(host: mac, hasPassword: false, hasAccountName: true, status: nil) == .ask(.missing))
        #expect(TypePasswordDecision.decide(host: mac, hasPassword: true, hasAccountName: false, status: nil) == .type,
                "before the host has said anything, plain typing")
        #expect(TypePasswordDecision.decide(host: mac, hasPassword: true, hasAccountName: false, status: Self.unlocked) == .type)
        #expect(TypePasswordDecision.decide(host: mac, hasPassword: true, hasAccountName: false, status: Self.locked) == .ask(.needsAccount))
        #expect(TypePasswordDecision.decide(host: mac, hasPassword: true, hasAccountName: false, status: Self.secureField) == .ask(.needsAccount))
        #expect(TypePasswordDecision.decide(host: mac, hasPassword: true, hasAccountName: true, status: Self.locked) == .screenSharing)
        #expect(TypePasswordDecision.decide(host: mac, hasPassword: true, hasAccountName: true, status: Self.secureField) == .screenSharing)
    }

    /// When a session unlocks its Mac by itself: a lock it found, once, and never one that began
    /// in front of the person. A password typed at the wrong moment lands in whatever has the keyboard.
    @Test func automaticUnlockFiresOncePerFoundLock() {
        var unlock = AutoUnlock()
        // Found locked at connect, with a password saved: due, then one try.
        unlock.statusChanged(.locked, inFront: true, canUnlock: true)
        #expect(unlock.phase == .due)
        let began = unlock.begin(), again = unlock.begin()
        #expect(began && !again, "one try")
        unlock.ended()
        #expect(unlock.phase == .left && !unlock.isInProgress, "still locked: the banner's button takes over")
        // Reconnecting to the same locked Mac doesn't ask again.
        unlock.statusChanged(.none, inFront: true, canUnlock: true)
        unlock.statusChanged(.locked, inFront: true, canUnlock: true)
        #expect(unlock.phase == .left)
        // Seen unlocked, then locked in front of the person (Lock in the session menu): theirs.
        unlock.statusChanged(.unlocked, inFront: true, canUnlock: true)
        unlock.statusChanged(.locked, inFront: true, canUnlock: true)
        #expect(unlock.phase == .left)
        // Locked while the session was held in the background: found on return.
        unlock.statusChanged(.unlocked, inFront: true, canUnlock: true)
        unlock.statusChanged(.locked, inFront: false, canUnlock: true)
        #expect(unlock.phase == .due)
        // A lock that clears before the try (display sleep's false lock) is forgotten.
        unlock.statusChanged(.unlocked, inFront: true, canUnlock: true)
        let afterClearing = unlock.begin()
        #expect(unlock.phase == .idle && !afterClearing)
        // The connection dropped before the try: the next one looks again.
        unlock.statusChanged(.none, inFront: true, canUnlock: true)
        unlock.statusChanged(.locked, inFront: true, canUnlock: true)
        unlock.statusChanged(.none, inFront: true, canUnlock: true)
        #expect(unlock.phase == .idle)
        // A parked PC says locked before its lock screen can be reached: that isn't yet the
        // status that tells a found lock from a watched one, so the lock that follows is found.
        unlock.statusChanged(.none, inFront: true, canUnlock: true)
        unlock.statusChanged(.unreachable, inFront: true, canUnlock: true)
        #expect(unlock.phase == .idle)
        unlock.statusChanged(.locked, inFront: true, canUnlock: true)
        #expect(unlock.phase == .due)
        unlock.statusChanged(.unlocked, inFront: true, canUnlock: true)
        // Nothing saved or the setting off: never.
        unlock.statusChanged(.locked, inFront: true, canUnlock: false)
        let withNothingSaved = unlock.begin()
        #expect(unlock.phase == .left && !withNothingSaved)
    }

    /// Disconnect asks only when an older Mac, which keeps no file channel without the screen,
    /// would stop a file still moving; a current Mac keeps the files, so it ends at once.
    @Test @MainActor func disconnectAsksOnlyWhenAnOlderMacWouldStopFiles() async throws {
        for keepsFiles in [false, true] {
            let host = try await MockScreenHost(keepsFiles: keepsFiles)
            defer { host.stop() }
            let store = FakeStore(device: SavedDevice(name: "Mock Mac", host: "127.0.0.1", port: host.port))
            let model = try makeModel(host: host, store: store)
            model.session.files.chunkDelayForTesting = .milliseconds(40) // read when the file channel comes up
            model.start(viewport: viewport)
            try await waitUntil("file channel") { model.session.files.isConnected }
            #expect(model.session.fileLink.macKeepsFiles == keepsFiles)
            #expect(!model.disconnectWouldStopFiles, "nothing is moving yet")

            model.session.files.send([try scratchFile(bytes: 3 << 20)], securityScoped: false)
            try await waitUntil("under way") { (model.session.files.transfers.first?.bytesDone ?? 0) > 0 }
            #expect(model.disconnectWouldStopFiles == !keepsFiles)
            model.disconnect()
            if keepsFiles {
                #expect(model.isEnded && !model.isConfirmingDisconnect, "a current Mac keeps the files moving")
                #expect(model.phase == .stopped)
            } else {
                #expect(model.isConfirmingDisconnect && !model.isEnded, "an older Mac gets the one confirmation")
                #expect(model.phase == .running, "still connected while it asks")
                model.end()
                #expect(model.isEnded && model.phase == .stopped)
            }
            model.session.files.cancelAll()
        }
    }

    /// The saved Curtain choice asks on connect; a host that can't do it answers why, and the
    /// choice is cleared so the next connection doesn't ask again.
    @Test @MainActor func refusedCurtainClearsTheSavedChoice() async throws {
        let host = try await MockScreenHost(keepsFiles: true, curtainRefusal: "The Mac's displays can't be blacked out.")
        defer { host.stop() }
        var device = SavedDevice(name: "Mock Mac", host: "127.0.0.1", port: host.port)
        device.curtain = true
        let store = FakeStore(device: device)
        let model = try makeModel(host: host, store: store)
        #expect(model.wantsCurtain && model.isCurtainOn, "the saved choice, until the host answers")
        model.start(viewport: viewport)
        try await waitUntil("the host's answer") { model.session.curtainStatus != nil }
        try await waitUntil("the choice cleared") { store.device.curtain == false }
        #expect(!model.isCurtainOn)
        #expect(model.macAudioNotice.value == "The Mac's displays can't be blacked out.")
        #expect(store.connections == 1, "connecting was recorded")
        // Retry takes the saved choices as they are now, not as the session started.
        store.device.playMacAudio = false
        store.device.playMacAudioChosen = true
        model.retry()
        #expect(!model.session.wantsCurtain && !model.session.wantsMacAudio)
        model.stop()
    }

    /// A dropped connection forgets the first frame (the overlay comes back until the next
    /// one) and tells dictation, which loses the recording on its way to the Mac; the
    /// reconnection starts clean.
    /// Forget Identity on the identity-changed card is the person's decision that the next
    /// connection is a first one: the retry connects without the key the session opened with and
    /// learns the computer's new one. Before 2026-11-29 the retry still carried the old key and met
    /// the same refusal. Without forgetting, a retry still refuses the other key.
    @Test @MainActor func forgettingTheIdentityLetsTheRetryConnect() async throws {
        let host = try await MockScreenHost(keepsFiles: true)
        defer { host.stop() }
        var device = SavedDevice(name: "Mock Mac", host: "127.0.0.1", port: host.port)
        device.hostPublicKey = DeviceIdentity().publicKeyData // the identity before a reinstall
        let store = FakeStore(device: device)
        let model = try makeModel(host: host, store: store)
        model.start(viewport: viewport)
        try await waitUntil("refused") { model.session.refusal == .identityChanged }

        model.retry()
        try await waitUntil("refused again") { model.session.refusal == .identityChanged }
        #expect(!model.isConnected, "a plain retry keeps the identity on record")

        store.device.hostPublicKey = nil // Forget Identity
        model.retry()
        try await waitUntil("connected and recorded new identity") {
            model.isConnected && store.device.hostPublicKey == MockHost.identity.publicKeyData
        }
        #expect(store.device.hostPublicKey == MockHost.identity.publicKeyData, "the new identity is learned and recorded")
        model.stop()
    }

    @Test @MainActor func reconnectResetsTheFirstFrameAndDictation() async throws {
        let host = try await MockScreenHost(keepsFiles: true, behaviour: .dropAfter(3))
        defer { host.stop() }
        let store = FakeStore(device: SavedDevice(name: "Mock Mac", host: "127.0.0.1", port: host.port))
        let model = try makeModel(host: host, store: store)
        model.start(viewport: viewport)
        try await waitUntil("connected") { model.isConnected }
        model.video.onFirstFrame?(model.pictureEpoch)
        try await waitUntil("first frame") { model.hasPicture }
        #expect(model.isLive)
        model.dictation.showFixture("macTranscribing") // a clip on its way to the Mac
        #expect(model.dictation.phase == .transcribing)

        // The next pings make the mock drop the screen; the session reconnects on its own.
        try await waitUntil("dropped and cleared picture") { !model.isConnected && !model.hasPicture }
        #expect(!model.hasPicture && !model.isLive)
        // The recording in flight is lost (text under review would be kept).
        guard case .failed(let failure) = model.dictation.phase else { Issue.record("\(model.dictation.phase)"); return }
        #expect(failure.title == "Connection Lost")
        try await waitUntil("reconnected") { model.isConnected && host.screenCount == 2 }
        #expect(!model.hasPicture, "no picture until the new connection's first frame")
        #expect(store.connections == 2)
        model.dictation.showFixture("macTranscribing") // a clip on its way when the screen closes
        model.stop()
        #expect(model.phase == .stopped && !model.isEnded, "stopping isn't Disconnect")
        #expect(model.dictation.phase == .idle, "closing the screen drops the clip, so the mic can't open later")
    }

    /// With the display fitted, the first picture waits for the host's answer to the fitted
    /// request: a frame before it stays hidden, a view that changed shape meanwhile is asked for
    /// once more after the answer (one request at a time), and the picture shows only with a
    /// frame of that stream.
    @Test @MainActor func theFirstPictureWaitsForTheFittedDisplay() async throws {
        let host = try await MockScreenHost(keepsFiles: true, canManageVirtualDisplay: true, platform: .windows)
        defer { host.stop() }
        var device = SavedDevice(name: "Desk PC", host: "127.0.0.1", port: host.port, os: "Windows")
        device.useVirtualDisplay = true
        let model = try makeModel(host: host, store: FakeStore(device: device))
        model.start(viewport: viewport)
        try await waitUntil("connected") { model.isConnected && host.receivedDisplayEvents.count == 1 }
        #expect(model.session.isAwaitingFittedStream)
        model.video.onFirstFrame?(model.pictureEpoch) // a frame before the host answered
        let settled = Viewport(widthPoints: 1366, heightPoints: 1024, scale: 2)
        model.viewportChanged(settled) // the view settles into another shape meanwhile
        try await Task.sleep(for: .milliseconds(200))
        #expect(host.receivedDisplayEvents.count == 1 && !model.hasPicture)

        try await host.sendStreamConfig()
        try await waitUntil("refit after the answer") { host.receivedDisplayEvents.count == 2 }
        guard case .select(let refit) = host.receivedDisplayEvents[1] else { Issue.record("expected the refit"); return }
        #expect(refit.selection == .fitViewport(settled) && refit.useVirtualDisplay == true)
        #expect(model.session.isAwaitingFittedStream && !model.hasPicture)

        try await host.sendStreamConfig()
        try await waitUntil("answered") { !model.session.isAwaitingFittedStream }
        model.video.onFirstFrame?(model.pictureEpoch - 1) // a late word from before the refit
        try await Task.sleep(for: .milliseconds(100))
        #expect(!model.hasPicture)
        model.video.onFirstFrame?(model.pictureEpoch)
        try await waitUntil("picture") { model.hasPicture && model.isLive }
        model.stop()
    }

    /// Simulate the outer and inner panels changing size and scale without replacing the scene.
    @Test @MainActor func foldingAndUnfoldingRefitsTheSameLiveSession() async throws {
        let host = try await MockScreenHost(keepsFiles: true, canManageVirtualDisplay: true, platform: .windows)
        defer { host.stop() }
        var device = SavedDevice(name: "Desk PC", host: "127.0.0.1", port: host.port, os: "Windows")
        device.useVirtualDisplay = true
        let store = FakeStore(device: device)
        let model = try makeModel(host: host, store: store)
        defer { model.stop() }
        let outer = Viewport(widthPoints: 390, heightPoints: 844, scale: 3)
        let inner = Viewport(widthPoints: 884, heightPoints: 768, scale: 2)
        let mic = model.liveMic
        model.start(viewport: outer)
        for (index, panel) in [outer, inner, outer].enumerated() {
            if index > 0 { model.viewportChanged(panel) }
            try await waitUntil("panel refit") { host.receivedDisplayEvents.count > index }
            guard case .select(let request) = host.receivedDisplayEvents[index] else {
                Issue.record("expected a fitted display request")
                return
            }
            // Standard sizing fits a phone to 640 points while preserving its pixel width.
            let fittedOuter = Viewport(widthPoints: 640, heightPoints: 1386, scale: 1.828125)
            #expect(request.selection == .fitViewport(index == 1 ? inner : fittedOuter))
            try await host.sendStreamConfig()
            try await waitUntil("panel configured") { !model.session.isAwaitingFittedStream }
            model.video.onFirstFrame?(model.pictureEpoch)
            try await waitUntil("live picture") { model.hasPicture && model.isLive }
            #expect(model.liveMic === mic)
            #expect(store.connections == 1)
        }
    }

    /// Toggling Fit Display / Virtual Display live updates the saved device, asks the host to fit
    /// or restore in the right order (a PC restores on `selectDisplay(useVirtualDisplay: false)`
    /// alone; a Mac switches capture back to the main display first and then sends
    /// `restoreDisplays`), and gates whether later viewport changes resend `selectDisplay`.
    @Test @MainActor func fitDisplayTogglesLiveAndGatesViewportRefits() async throws {
        // PC host: Fit Display on -> viewport refit -> Fit Display off (no `restoreDisplays`).
        do {
            let host = try await MockScreenHost(keepsFiles: true, canManageVirtualDisplay: true, platform: .windows)
            defer { host.stop() }
            // Turned off by the person (a PC's default is on, see `fitDisplayDefaultsOnForAPC`).
            var pc = SavedDevice(name: "Desk PC", host: "127.0.0.1", port: host.port, os: "Windows")
            pc.useVirtualDisplay = false
            pc.fitDisplayChosen = true
            let store = FakeStore(device: pc)
            let model = try makeModel(host: host, store: store)
            #expect(!model.isFitDisplayAvailable && !model.fitDisplayToggle.isAvailable, "disabled before connect")
            model.start(viewport: viewport)
            try await waitUntil("connected") { model.isConnected && host.receivedDisplayEvents.count == 1 }
            #expect(model.isFitDisplayAvailable && model.fitDisplayToggle.isAvailable && !model.isFittingDisplay)
            guard case .select(let initial) = host.receivedDisplayEvents[0] else { Issue.record("expected initial select"); return }
            #expect(initial.useVirtualDisplay == false)

            model.toggleFitDisplay()
            try await waitUntil("fit requested") { host.receivedDisplayEvents.count == 2 }
            #expect(store.device.useVirtualDisplay == true && model.isFittingDisplay)
            guard case .select(let turnedOn) = host.receivedDisplayEvents[1] else { Issue.record("expected select on"); return }
            #expect(turnedOn.useVirtualDisplay == true)

            let fullScreen = Viewport(widthPoints: 1728, heightPoints: 1080, scale: 2)
            model.viewportChanged(fullScreen)
            try await waitUntil("refit sent") { host.receivedDisplayEvents.count == 3 }
            guard case .select(let refit) = host.receivedDisplayEvents[2] else { Issue.record("expected refit"); return }
            #expect(refit.selection == .fitViewport(fullScreen) && refit.useVirtualDisplay == true)

            model.toggleFitDisplay()
            try await waitUntil("fit turned off") { host.receivedDisplayEvents.count == 4 }
            #expect(store.device.useVirtualDisplay == false && !model.isFittingDisplay)
            guard case .select(let turnedOff) = host.receivedDisplayEvents[3] else { Issue.record("expected select off"); return }
            #expect(turnedOff.useVirtualDisplay == false)

            // Later resizes while off stay quiet (`session.updateViewport` directly avoids a debounce sleep).
            model.session.updateViewport(Viewport(widthPoints: 1280, heightPoints: 800, scale: 2))
            model.stop()
            #expect(host.receivedDisplayEvents.count == 4)
        }

        // Mac host: turning Virtual Display off switches capture back to the main display BEFORE
        // sending `restoreDisplays` to disconnect the virtual display.
        do {
            let host = try await MockScreenHost(keepsFiles: true, canManageVirtualDisplay: true, platform: .macOS)
            defer { host.stop() }
            var device = SavedDevice(name: "Studio Mac", host: "127.0.0.1", port: host.port, os: "macOS")
            device.useVirtualDisplay = true
            let store = FakeStore(device: device)
            let model = try makeModel(host: host, store: store)
            model.start(viewport: viewport)
            try await waitUntil("connected") { model.isConnected && host.receivedDisplayEvents.count == 1 }
            #expect(model.isFittingDisplay)

            model.toggleFitDisplay()
            try await waitUntil("select off then restoreDisplays") { host.receivedDisplayEvents.count == 3 }
            guard case .select(let switchedToMain) = host.receivedDisplayEvents[1] else {
                Issue.record("expected selectDisplay before restoreDisplays, got \(host.receivedDisplayEvents)")
                return
            }
            #expect(switchedToMain.useVirtualDisplay == false)
            #expect(host.receivedDisplayEvents[2] == .restoreDisplays)
            model.stop()
        }
    }

    /// Dictation Send + Return waits after `textInput` before sending Return so Electron and
    /// Chromium apps finish committing the text first, while keeping the `.sent(pressedReturn: true)`
    /// state and disabled Undo intact.
    @Test @MainActor func dictationSendAndReturnWaitsBeforePressingReturn() async throws {
        let host = try await MockScreenHost(keepsFiles: true, platform: .macOS)
        defer { host.stop() }
        let store = FakeStore(device: SavedDevice(name: "Studio Mac", host: "127.0.0.1", port: host.port, os: "macOS"))
        let model = try makeModel(host: host, store: store)
        model.start(viewport: viewport)
        try await waitUntil("connected") { model.isConnected }

        model.dictation.text = "Ship it"
        model.dictation.sendText(pressReturn: true)

        #expect(model.dictation.phase == .sent(pressedReturn: true))
        #expect(model.sentDictation?.text == "Ship it" && model.sentDictation?.method == nil)

        try await waitUntil("text and Return received") { host.receivedInputEvents.count == 3 }
        let events = host.receivedInputEvents
        guard case .textInput(let typed) = events[0].message,
              case .keyEvent(let down) = events[1].message,
              case .keyEvent(let up) = events[2].message else {
            Issue.record("unexpected input sequence: \(events.map(\.message))")
            model.stop()
            return
        }
        #expect(typed.text == "Ship it")
        #expect(down.keyCode == 0x24 && down.isDown)
        #expect(up.keyCode == 0x24 && !up.isDown)
        #expect(events[1].at - events[0].at >= ScreenSessionModel.dictationReturnDelay - .milliseconds(30))
        // The delayed Return belongs to this dictation and must not dismiss its sent card.
        #expect(model.dictation.phase == .sent(pressedReturn: true))
        #expect(model.sentDictation?.method == nil)
        model.stop()
    }

    /// Spotlight uses `HostCommand.openSearch` on a Mac host that advertises it (so Raycast can
    /// open even when Skydive owns ⌘Space), and falls back to ⌘Space on older hosts.
    @Test @MainActor func spotlightUsesOpenSearchWhenAdvertisedAndFallsBackToCommandSpace() async throws {
        do {
            let host = try await MockScreenHost(keepsFiles: true, platform: .macOS, supportsSearch: true)
            defer { host.stop() }
            let store = FakeStore(device: SavedDevice(name: "Studio Mac", host: "127.0.0.1", port: host.port, os: "macOS"))
            let model = try makeModel(host: host, store: store)
            model.start(viewport: viewport)
            try await waitUntil("connected") { model.isConnected }
            model.sendShortcut(.spotlight)
            try await waitUntil("openSearch received") { host.receivedInputEvents.count == 1 }
            guard case .hostCommand(let cmd) = host.receivedInputEvents[0].message else {
                Issue.record("expected openSearch host command, got \(host.receivedInputEvents)")
                model.stop()
                return
            }
            #expect(cmd.command == .openSearch)
            model.stop()
        }

        do {
            let host = try await MockScreenHost(keepsFiles: true, platform: .macOS, supportsSearch: false)
            defer { host.stop() }
            let store = FakeStore(device: SavedDevice(name: "Studio Mac", host: "127.0.0.1", port: host.port, os: "macOS"))
            let model = try makeModel(host: host, store: store)
            model.start(viewport: viewport)
            try await waitUntil("connected") { model.isConnected }
            model.sendShortcut(.spotlight)
            try await waitUntil("⌘Space received") { host.receivedInputEvents.count == 2 }
            guard case .keyEvent(let down) = host.receivedInputEvents[0].message,
                  case .keyEvent(let up) = host.receivedInputEvents[1].message else {
                Issue.record("expected ⌘Space fallback, got \(host.receivedInputEvents)")
                model.stop()
                return
            }
            #expect(down.keyCode == 0x31 && down.modifiers == .command && down.isDown)
            #expect(up.keyCode == 0x31 && up.modifiers == .command && !up.isDown)
            model.stop()
        }
    }

    /// End-to-end `ClientSession` ↔ `HostSession` window launch: wakes a sleeping display, fetches
    /// lazy app icons, shows a notice if an app opens no window, and promotes a launched app into a
    /// live window stream when it opens one.
    @Test @MainActor func windowSessionWakesDisplayFetchesIconsAndLaunchesAppEndToEnd() async throws {
        let hostIdentity = DeviceIdentity()
        final class MemoryTrust: HostTrust, @unchecked Sendable {
            private let lock = NSLock()
            private var trusted: Set<String> = []
            private var code: String? = "246810"
            func isTrusted(_ publicKey: Data) -> Bool { lock.withLock { trusted.contains(DeviceIdentity.fingerprint(of: publicKey)) } }
            func consumePairingCode(_ code: String) -> PairingCheck {
                lock.withLock {
                    guard let active = self.code else { return .unavailable }
                    guard active == code else { return .incorrect }
                    self.code = nil
                    return .accepted
                }
            }
            func trust(_ publicKey: Data, name: String, model: String?) {
                lock.withLock { _ = trusted.insert(DeviceIdentity.fingerprint(of: publicKey)) }
            }
            func name(ofFingerprint fingerprint: String) -> String? { nil }
            func adoptTailnetName(_ name: String, fingerprint: String) {}
        }
        let display = FakeDisplay(asleep: true)
        let apps = SyntheticApps()
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "window-e2e-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        var env = SyntheticHostEnvironment.make(hostName: "Sleepy Mac", display: display, fileDestination: {
            FileDestination(directory: folder, configuration: FileTransferConfiguration(receiveDirectory: folder))
        }, apps: apps)
        env.makeWindowSession = { SyntheticWindowSession(apps: apps, picture: nil, unopenableAppName: "Preview") }
        let environment = env

        let trust = MemoryTrust()
        let attachTokens = AttachTokenRegistry<HostSession>()
        let handoff = ScreenHandoff()
        let listener = try NWListener(using: VantageNetwork.tcpParameters(), on: .any)
        listener.newConnectionHandler = { connection in
            let channel = MessageChannel(connection: connection)
            let session = HostSession(channel: channel, identity: hostIdentity, trust: trust, environment: environment,
                                      peerDescription: "127.0.0.1", peerHost: "127.0.0.1", attachTokens: attachTokens,
                                      onFileChannel: { _ in }, handoff: handoff, onEnded: { _ in })
            Task {
                do {
                    try await channel.start()
                    guard case .hello(let hello)? = try await channel.receive() else { return await channel.close() }
                    await session.run(hello: hello)
                } catch {
                    await channel.close()
                }
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            listener.stateUpdateHandler = { [listener] state in
                if case .ready = state { listener.stateUpdateHandler = nil; continuation.resume() }
                else if case .failed(let error) = state { listener.stateUpdateHandler = nil; continuation.resume(throwing: error) }
            }
            listener.start(queue: .global())
        }
        defer { listener.cancel() }

        let port = listener.port!.rawValue
        let device = SavedDevice(name: "Sleepy Mac", host: "127.0.0.1", port: port, os: "macOS")
        let session = ClientSession(identity: DeviceIdentity())
        session.connect(to: device, viewport: viewport, pairingCode: "246810", window: true)

        try await waitUntil("window picker loaded after wake") { session.windowChoices != nil }
        #expect(!display.isAsleep)
        let choices = try #require(session.windowChoices)
        let messages = try #require(choices.apps?.first { $0.name == "Messages" })
        let preview = try #require(choices.apps?.first { $0.name == "Preview" })

        session.requestWindowIcon(messages.iconID)
        try await waitUntil("lazy app icon received") { session.windowAppIcons[messages.iconID] != nil }

        // App that opens no window refreshes the picker and sets a notice without disconnecting.
        session.launchApp(preview)
        #expect(session.launchingApp == preview)
        try await waitUntil("fallback refresh returned") { session.launchingApp == nil && session.windowLaunchNotice != nil }
        #expect(session.state == .connected && session.selectedWindow == nil)

        // Launching an app that opens a window promotes it into the live window stream.
        let messagesAgain = try #require(session.windowChoices?.apps?.first { $0.name == "Messages" })
        session.launchApp(messagesAgain)
        try await waitUntil("launched app streaming") { session.selectedWindow != nil && session.activeConfig != nil }
        #expect(session.selectedWindow?.id == messagesAgain.id)
        #expect(session.selectedWindow?.app == "Messages")
        #expect(session.launchingApp == nil && session.windowLaunchNotice == nil)
        session.disconnect()
    }
}
