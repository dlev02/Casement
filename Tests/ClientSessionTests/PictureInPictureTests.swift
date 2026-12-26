import Foundation
import Network
import Testing
import VantageCore
@testable import VantageClientLogic

/// Minimal loopback host recording background pause, keyframe, and input-release commands.
private final class PiPMockHost: @unchecked Sendable {
    private let listener: NWListener
    private let lock = NSLock()
    private var commands: [HostCommand] = []
    private var pauses: [Bool] = []
    private var keyframeRequests = 0

    var port: UInt16 { listener.port!.rawValue }
    var receivedCommands: [HostCommand] { lock.withLock { commands } }
    var receivedPauses: [Bool] { lock.withLock { pauses } }
    var receivedKeyframeRequests: Int { lock.withLock { keyframeRequests } }

    init() async throws {
        listener = try NWListener(using: VantageNetwork.tcpParameters(), on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            Task { await self.accept(MessageChannel(connection: connection, label: "mock.pip.host", maxBufferedMessages: 64)) }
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
    }

    private func accept(_ channel: MessageChannel) async {
        do {
            try await channel.start()
            guard case .hello(let hello)? = try await channel.receive() else { await channel.close(); return }
            try await channel.send(.challenge(MockHost.challenge(for: hello, identity: MockHost.identity, hostName: "Mock Mac", isPaired: true,
                                                                 hostPlatform: .macOS).0))
            guard case .authenticate? = try await channel.receive() else { await channel.close(); return }
            let capabilities = HostCapabilities(codecs: [.hevc], canManageVirtualDisplay: false, clipboard: true, maxFPS: 60, streamPause: true)
            try await channel.send(.authResult(AuthResult(status: .ok, sessionToken: Data(repeating: 7, count: 16), capabilities: capabilities)))
            while let message = try await channel.receive() {
                switch message {
                case .hostCommand(let command):
                    lock.withLock { commands.append(command.command) }
                case .streamPause(let pause):
                    lock.withLock { pauses.append(pause.paused) }
                case .requestKeyframe:
                    lock.withLock { keyframeRequests += 1 }
                default:
                    break
                }
            }
        } catch {
            await channel.close()
        }
    }
}

private final class PiPFakeStore: ScreenSessionStore {
    var device: SavedDevice
    init(device: SavedDevice) { self.device = device }
    func savedDevice(_ id: UUID) -> SavedDevice? { id == device.id ? device : nil }
    func markConnected(_ device: SavedDevice) {}
    func recordPlatform(_ platform: HostPlatform, for id: UUID) {}
    func recordHostKey(_ key: Data, for id: UUID) {}
    func adoptHostNaturalScroll(_ natural: Bool, for id: UUID) {}
    func setPlayMacAudio(_ on: Bool, for id: UUID) { device.playMacAudio = on; device.playMacAudioChosen = true }
    func setCurtain(_ on: Bool, for id: UUID) { device.curtain = on }
    func setUseVirtualDisplay(_ on: Bool, for id: UUID) { device.useVirtualDisplay = on }
    func setQuality(_ preset: QualityPreset, for id: UUID) { device.quality = preset }
}

private func waitUntil(_ what: String, seconds: Double = 5, _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < deadline {
        if await MainActor.run(body: condition) { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("timed out waiting for \(what)")
}

@MainActor
private func makePiPModel(host: PiPMockHost, autoPiP: Bool = true) -> (ScreenSessionModel, PictureInPictureController) {
    let device = SavedDevice(name: "Studio Mac", host: "127.0.0.1", port: host.port, os: "macOS", hostPublicKey: MockHost.identity.publicKeyData)
    let store = PiPFakeStore(device: device)
    let files = FileTransferController(receiveDirectory: FileManager.default.temporaryDirectory.appending(path: "pip-received-\(UUID().uuidString)"))
    let session = ClientSession(identity: DeviceIdentity(), files: files)
    let pip = PictureInPictureController(isSupported: true)
    let model = ScreenSessionModel(device: device, store: store, session: session, pictureInPicture: pip)
    model.pipStartGrace = .milliseconds(250)
    if !autoPiP {
        pip.updateEligibility(.init(isEnabled: false, isConnected: false, isInputOnly: false, isWindowSession: false,
                                    isUsingExternalDisplay: false, hasPicture: false, isAppLocked: false))
    }
    return (model, pip)
}

@Suite(.serialized)
struct PictureInPictureTests {
    @Test @MainActor func automaticStartRaceKeepsStreamLiveAndRunsCleanup() async throws {
        let host = try await PiPMockHost()
        defer { host.stop() }
        let (model, pip) = makePiPModel(host: host)
        defer { model.stop() }
        // Give the loopback releaseAllInput check headroom under busy CI runners before AVKit starts.
        model.pipStartGrace = .milliseconds(800)

        var claimTransitions: [Bool] = []
        pip.onAudioClaimChanged = { claimTransitions.append($0) }

        model.start(viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2))
        try await waitUntil("connected") { model.isConnected }

        model.video.onFirstFrame?(model.pictureEpoch)
        try await waitUntil("first frame") { model.hasPicture }
        #expect(pip.canStartAutomaticPiP)
        #expect(claimTransitions.last == true)

        model.stickyModifiers = [.command, .shift]
        model.dictation.showFixture("listening")
        #expect(model.dictation.isListening)

        var bgEnded = 0
        model.leave { _ in
            ({ bgEnded += 1 }, { nil })
        }

        // Security/input cleanup runs immediately even when PiP is about to start.
        #expect(model.stickyModifiers.isEmpty)
        try await waitUntil("dictation stopped") { !model.dictation.isListening }
        try await waitUntil("releaseAllInput sent") { host.receivedCommands.contains(.releaseAllInput) }

        // AVKit reports willStart inside the grace window.
        pip.handleWillStart()
        pip.handleDidStart()
        #expect(bgEnded == 1)

        // Wait past the grace window: stream must remain live without hold or streamPause(true).
        try await Task.sleep(for: .milliseconds(900))
        #expect(model.session.state == .connected)
        #expect(!model.session.isHeldInBackground)
        #expect(host.receivedPauses.isEmpty)
        #expect(host.receivedKeyframeRequests >= 1)
    }

    @Test @MainActor func failedStartAndCloseInBackgroundFallBackExactlyOnce() async throws {
        // Case 1: backgroundGrace > 0 holds once.
        do {
            let host = try await PiPMockHost()
            defer { host.stop() }
            let (model, pip) = makePiPModel(host: host)
            defer { model.stop() }
            model.backgroundGraceProvider = { .seconds(30) }

            model.start(viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2))
            try await waitUntil("connected") { model.isConnected }
            model.video.onFirstFrame?(model.pictureEpoch)
            try await waitUntil("first frame") { model.hasPicture }

            model.leave(beginBackgroundTime: nil)
            // Failed start followed by a duplicate stop/timeout must only hold once.
            pip.handleFailedToStart(NSError(domain: "test", code: 1))
            pip.handleDidStop()
            try await Task.sleep(for: .milliseconds(350))

            #expect(model.session.isHeldInBackground)
            #expect(model.session.state == .connected)
            try await waitUntil("single streamPause(true)") { host.receivedPauses.count == 1 }
            #expect(host.receivedPauses == [true])
        }

        // Case 2: backgroundGrace == 0 suspends immediately when PiP closes in background.
        do {
            let host = try await PiPMockHost()
            defer { host.stop() }
            let (model, pip) = makePiPModel(host: host)
            defer { model.stop() }
            model.backgroundGraceProvider = { .zero }

            model.start(viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2))
            try await waitUntil("connected") { model.isConnected }
            model.video.onFirstFrame?(model.pictureEpoch)
            try await waitUntil("first frame") { model.hasPicture }

            model.leave(beginBackgroundTime: nil)
            pip.handleWillStart()
            pip.handleDidStart()
            #expect(model.session.state == .connected)
            #expect(!model.session.isHeldInBackground)

            pip.handleDidStop()
            #expect(model.session.state == .suspended)
            #expect(host.receivedPauses.isEmpty)
        }
    }

    @Test @MainActor func delayedAppLockTimeoutStopsPiPAndSuspends() async throws {
        let host = try await PiPMockHost()
        defer { host.stop() }
        let (model, pip) = makePiPModel(host: host)
        defer { model.stop() }

        var appLocked = false
        var lockCalls = 0
        model.isAppLockEnabledProvider = { true }
        model.isAppLockedProvider = { appLocked }
        model.appLockDelayProvider = { .milliseconds(120) }
        model.lockAppProvider = {
            lockCalls += 1
            appLocked = true
        }

        model.start(viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2))
        try await waitUntil("connected") { model.isConnected }
        model.video.onFirstFrame?(model.pictureEpoch)
        try await waitUntil("first frame") { model.hasPicture }

        model.leave(beginBackgroundTime: nil)
        pip.handleWillStart()
        pip.handleDidStart()
        #expect(pip.isActive)
        #expect(model.session.state == .connected)

        try await waitUntil("App Lock timeout stops PiP and suspends") {
            lockCalls == 1 && !pip.isActiveOrStarting && model.session.state == .suspended
        }
        #expect(host.receivedPauses.isEmpty)
    }

    @Test @MainActor func restoreCompletionRunsExactlyOnceAndStartTimeoutResets() async throws {
        let pip = PictureInPictureController(isSupported: true)
        pip.transitionTimeout = .milliseconds(80)
        var failedCount = 0
        pip.onFailedToStart = { failedCount += 1 }
        pip.startHandler = { true }
        pip.updateEligibility(.init(isEnabled: true, isConnected: true, isInputOnly: false, isWindowSession: false,
                                    isUsingExternalDisplay: false, hasPicture: true, isAppLocked: false))

        #expect(pip.start())
        #expect(pip.state == .starting)
        try await waitUntil("start timeout resets to inline") { pip.state == .inline && failedCount == 1 }

        pip.handleWillStart()
        pip.handleDidStart()
        #expect(pip.state == .active)

        var restoreCalls: [Bool] = []
        pip.onRestoreUI = { true }
        pip.handleRestoreUI { restoreCalls.append($0) }
        pip.handleDidStop()
        try await Task.sleep(for: .milliseconds(50))
        #expect(restoreCalls == [true])
    }

    @Test @MainActor func lateAutomaticPiPAfterFallbackResumesHoldAndUsesRemainingAppLockDelay() async throws {
        // Case 1: App Lock delay NOT yet elapsed when late PiP arrives -> resumes hold and locks after remaining time.
        do {
            let host = try await PiPMockHost()
            defer { host.stop() }
            let (model, pip) = makePiPModel(host: host)
            defer { model.stop() }
            model.backgroundGraceProvider = { .seconds(30) }
            model.pipStartGrace = .milliseconds(60)

            var appLocked = false
            var lockCalls = 0
            model.isAppLockEnabledProvider = { true }
            model.isAppLockedProvider = { appLocked }
            model.appLockDelayProvider = { .milliseconds(250) }
            model.lockAppProvider = {
                lockCalls += 1
                appLocked = true
            }

            model.start(viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2))
            try await waitUntil("connected") { model.isConnected }
            model.video.onFirstFrame?(model.pictureEpoch)
            try await waitUntil("first frame") { model.hasPicture }

            model.leave(beginBackgroundTime: nil)
            try await waitUntil("fallback holds connection") { model.session.isHeldInBackground }

            // Late automatic PiP arrives after grace fallback already ran.
            pip.handleWillStart()
            pip.handleDidStart()
            #expect(!model.session.isHeldInBackground)
            #expect(model.session.state == .connected)
            #expect(lockCalls == 0)

            try await waitUntil("remaining App Lock delay stops PiP and suspends") {
                lockCalls == 1 && !pip.isActiveOrStarting && model.session.state == .suspended
            }
        }

        // Case 2: App Lock delay ALREADY elapsed when late PiP arrives -> stops PiP and locks immediately.
        do {
            let host = try await PiPMockHost()
            defer { host.stop() }
            let (model, pip) = makePiPModel(host: host)
            defer { model.stop() }
            model.backgroundGraceProvider = { .seconds(30) }
            model.pipStartGrace = .milliseconds(60)

            var appLocked = false
            var lockCalls = 0
            model.isAppLockEnabledProvider = { true }
            model.isAppLockedProvider = { appLocked }
            model.appLockDelayProvider = { .milliseconds(40) }
            model.lockAppProvider = {
                lockCalls += 1
                appLocked = true
            }

            model.start(viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2))
            try await waitUntil("connected") { model.isConnected }
            model.video.onFirstFrame?(model.pictureEpoch)
            try await waitUntil("first frame") { model.hasPicture }

            model.leave(beginBackgroundTime: nil)
            try await waitUntil("fallback holds connection") { model.session.isHeldInBackground }
            try await Task.sleep(for: .milliseconds(30))

            pip.handleWillStart()
            #expect(lockCalls == 1)
            #expect(model.session.state == .suspended)
            #expect(!pip.isActiveOrStarting)
        }
    }

    @Test @MainActor func stopDuringStartingIssuesCompensatingStopOnLateDidStart() async throws {
        let pip = PictureInPictureController(isSupported: true)
        var stopCalls = 0
        pip.startHandler = { true }
        pip.stopHandler = { stopCalls += 1 }
        pip.updateEligibility(.init(isEnabled: true, isConnected: true, isInputOnly: false, isWindowSession: false,
                                    isUsingExternalDisplay: false, hasPicture: true, isAppLocked: false))

        #expect(pip.start())
        #expect(pip.state == .starting)

        pip.stop(reason: "app locked")
        #expect(pip.state == .stopping)
        #expect(stopCalls == 1)

        // AVKit delivers didStartPictureInPicture after stop() was requested during .starting.
        pip.handleDidStart()
        #expect(stopCalls == 2)
        #expect(pip.state == .inline)
        #expect(!pip.isActiveOrStarting)
    }

    /// Back by the icon, the app switcher or a link: AVKit says nothing, so the app ends PiP.
    @Test @MainActor func comingBackEndsPiPAndRefillsThePicture() async throws {
        let host = try await PiPMockHost()
        defer { host.stop() }
        let (model, pip) = makePiPModel(host: host)
        defer { model.stop() }
        var stopCalls = 0
        pip.stopHandler = { stopCalls += 1 }

        model.start(viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2))
        try await waitUntil("connected") { model.isConnected }
        model.video.onFirstFrame?(model.pictureEpoch)
        try await waitUntil("first frame") { model.hasPicture && pip.isEligibleForSession }

        pip.handleWillStart()
        pip.handleDidStart()
        model.leave(beginBackgroundTime: nil)
        pip.handleSetPlaying(false)
        try await waitUntil("paused from the PiP window") { host.receivedPauses == [true] }

        model.resume()
        #expect(stopCalls == 1)
        try await waitUntil("stream runs again") { host.receivedPauses == [true, false] }
        try await waitUntil("keyframes on start and resume") { host.receivedKeyframeRequests >= 2 }
        let keyframesBeforeStop = host.receivedKeyframeRequests

        pip.handleWillStop()
        pip.handleDidStop()
        #expect(pip.state == .inline)
        #expect(!pip.isPlaybackPaused)
        try await waitUntil("keyframe once the picture is inline") { host.receivedKeyframeRequests > keyframesBeforeStop }
        #expect(model.session.state == .connected)
        #expect(!model.session.isHeldInBackground)
        #expect(host.receivedPauses == [true, false])
    }

    /// Back before AVKit finished starting PiP (a swipe up let go, a quick there-and-back).
    @Test @MainActor func comingBackWhilePiPStartsCallsItOff() async throws {
        let host = try await PiPMockHost()
        defer { host.stop() }
        let (model, pip) = makePiPModel(host: host)
        defer { model.stop() }
        var stopCalls = 0
        pip.stopHandler = { stopCalls += 1 }

        model.start(viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2))
        try await waitUntil("connected") { model.isConnected }
        model.video.onFirstFrame?(model.pictureEpoch)
        try await waitUntil("first frame") { model.hasPicture && pip.isEligibleForSession }

        pip.handleWillStart()
        model.resume()
        #expect(!pip.isActiveOrStarting)
        let stopsBeforeStart = stopCalls
        pip.handleDidStart()
        #expect(stopCalls == stopsBeforeStart + 1)
        #expect(pip.state == .inline)
        // The start's own keyframe and the called-off start's.
        try await waitUntil("earlier keyframes") { host.receivedKeyframeRequests >= 2 }
        let keyframesBeforeStop = host.receivedKeyframeRequests

        pip.handleDidStop()
        try await waitUntil("keyframe once AVKit lets go") { host.receivedKeyframeRequests > keyframesBeforeStop }
        #expect(model.session.state == .connected)
        #expect(!model.session.isHeldInBackground)
        #expect(host.receivedPauses.isEmpty)
    }

    /// Manual PiP from the session panel survives incidental activations (Control Center), then
    /// ends once the person leaves Casement and comes back (rechecking if AVKit missed the stop).
    @Test @MainActor func manualPiPSurvivesControlCenterAndRechecksAfterReturn() async throws {
        let host = try await PiPMockHost()
        defer { host.stop() }
        let (model, pip) = makePiPModel(host: host)
        defer { model.stop() }
        pip.returnCheckDelay = .milliseconds(40)
        var stopCalls = 0
        pip.startHandler = { true }
        pip.stopHandler = { stopCalls += 1 }

        model.start(viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2))
        try await waitUntil("connected") { model.isConnected }
        model.video.onFirstFrame?(model.pictureEpoch)
        try await waitUntil("first frame") { model.hasPicture && pip.isEligibleForSession }

        #expect(pip.start())
        pip.handleWillStart()
        pip.handleDidStart()
        #expect(pip.state == .active)

        // Control Center open/close fires resume() without leave(): manual PiP stays floating.
        model.resume()
        #expect(stopCalls == 0)
        #expect(pip.state == .active)

        // Leaving and coming back ends it, and if AVKit stays active the delayed recheck retries.
        model.leave(beginBackgroundTime: nil)
        model.resume()
        #expect(stopCalls == 1)

        // Simulate AVKit starting late right after returning: the delayed recheck stops it.
        pip.handleDidStop()
        model.leave(beginBackgroundTime: nil)
        model.resume()
        pip.handleWillStart()
        pip.handleDidStart()
        try await waitUntil("delayed recheck stops late PiP") { stopCalls == 2 }
        pip.handleDidStop()
        #expect(pip.state == .inline)
    }

    @Test @MainActor func pipPauseControlAndOverlappingRestoreRequests() async throws {
        let host = try await PiPMockHost()
        defer { host.stop() }
        let (model, pip) = makePiPModel(host: host)
        defer { model.stop() }

        model.start(viewport: Viewport(widthPoints: 1210, heightPoints: 834, scale: 2))
        try await waitUntil("connected") { model.isConnected }
        model.video.onFirstFrame?(model.pictureEpoch)
        try await waitUntil("first frame") { model.hasPicture }

        pip.handleWillStart()
        pip.handleDidStart()
        pip.handleSetPlaying(false)
        try await waitUntil("streamPause(true) sent") { host.receivedPauses.contains(true) }
        let keyframesBeforeResume = host.receivedKeyframeRequests
        pip.handleSetPlaying(true)
        try await waitUntil("streamPause(false) and keyframe sent") {
            host.receivedPauses == [true, false] && host.receivedKeyframeRequests > keyframesBeforeResume
        }

        var first: [Bool] = []
        var second: [Bool] = []
        pip.onRestoreUI = { true }
        pip.handleRestoreUI { first.append($0) }
        pip.handleRestoreUI { second.append($0) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(first == [false])
        #expect(second == [true])
    }
}
