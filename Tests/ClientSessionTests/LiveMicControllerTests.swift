import Foundation
import Synchronization
import Testing
@testable import VantageHostSession
@testable import VantageClientLogic
import VantageCore

@MainActor
@Suite(.timeLimit(.minutes(2))) struct LiveMicControllerTests {
    /// Waits for as long as it takes; only the suite's time limit gives up. A deadline here would
    /// race the controller's own tasks: every test shares the main actor, and on a loaded CI
    /// machine one stall outlasts any short deadline before those tasks get a turn.
    private func waitUntil(_ condition: () -> Bool) async throws {
        while !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private final class StubCapture: LiveMicCapturing, @unchecked Sendable {
        var startCount = 0
        var stopCount = 0
        var onChunk: (@Sendable (Data) -> Void)?
        var onLevel: (@Sendable (Float) -> Void)?
        var onFailure: (@Sendable (String) -> Void)?

        func start(onChunk: @escaping @Sendable (Data) -> Void,
                   onLevel: @escaping @Sendable (Float) -> Void,
                   onFailure: @escaping @Sendable (String) -> Void) throws {
            startCount += 1
            self.onChunk = onChunk
            self.onLevel = onLevel
            self.onFailure = onFailure
        }

        func stop() {
            stopCount += 1
        }
    }

    private func makeController(stub: StubCapture, hostSupports: Bool = true) -> (LiveMicController, [Message]) {
        let box = MessageLog()
        let controller = LiveMicController()
        controller.hostSupportsLiveMic = { hostSupports }
        controller.requestMicrophonePermission = { true }
        controller.makeCapture = { stub }
        controller.send = { box.messages.append($0) }
        return (controller, box.messages)
    }

    private final class MessageLog {
        var messages: [Message] = []
    }

    @Test func requiresMatchingHostAckBeforeGoingLiveAndIgnoresStaleStreamIDs() async throws {
        let stub = StubCapture()
        let log = MessageLog()
        let controller = LiveMicController()
        controller.hostSupportsLiveMic = { true }
        controller.requestMicrophonePermission = { true }
        controller.makeCapture = { stub }
        controller.send = { log.messages.append($0) }
        controller.startTimeout = .seconds(600) // never what ends this test

        controller.start()
        #expect(controller.state == .starting)
        #expect(stub.startCount == 0)

        let streamID = try #require(controller.currentStreamID)
        #expect(log.messages.count == 1)
        guard case .liveMicControl(let startMsg) = log.messages[0] else {
            Issue.record("expected liveMicControl start")
            return
        }
        #expect(startMsg.action == .start)
        #expect(startMsg.streamID == streamID)

        // Mismatched streamID must not start capture or transition to live.
        let staleID = UUID()
        controller.handle(LiveMicStatus(state: .active, streamID: staleID))
        try await Task.sleep(for: .milliseconds(20))
        #expect(controller.state == .starting)
        #expect(stub.startCount == 0)

        // Matching streamID transitions to live and starts capture.
        controller.handle(LiveMicStatus(state: .active, streamID: streamID))
        try await waitUntil { controller.state != .starting }
        #expect(controller.state == .live)
        #expect(stub.startCount == 1)

        // Stale unavailable/ready status while live must be ignored.
        controller.handle(LiveMicStatus(state: .unavailable, streamID: staleID, message: "stale"))
        controller.handle(LiveMicStatus(state: .ready, streamID: staleID))
        #expect(controller.state == .live)
        #expect(stub.stopCount == 0)
    }

    @Test func mutuallyExclusiveWithDictation() async throws {
        let stub = StubCapture()
        let controller = LiveMicController()
        let dictation = DictationController()
        var cancelledDictation = false
        controller.hostSupportsLiveMic = { true }
        controller.requestMicrophonePermission = { true }
        controller.makeCapture = { stub }
        controller.onWillStart = {
            cancelledDictation = true
            dictation.cancel()
        }
        dictation.onWillStart = {
            controller.stop()
        }

        controller.start()
        let streamID = try #require(controller.currentStreamID)
        #expect(cancelledDictation)

        controller.handle(LiveMicStatus(state: .active, streamID: streamID))
        try await waitUntil { controller.state != .starting }
        #expect(controller.state == .live)

        // Starting dictation immediately stops Live Mic.
        dictation.start(route: .iPad)
        #expect(controller.state == .idle)
        #expect(controller.currentStreamID == nil)
        #expect(stub.stopCount == 1)
        dictation.cancel()
    }

    @Test func stopsOnBackgroundAndDisconnectWithoutAutoResuming() async throws {
        let stub = StubCapture()
        let log = MessageLog()
        let controller = LiveMicController()
        controller.hostSupportsLiveMic = { true }
        controller.requestMicrophonePermission = { true }
        controller.makeCapture = { stub }
        controller.send = { log.messages.append($0) }

        // Background stop sends .stop to host and stays idle.
        controller.start()
        let firstID = try #require(controller.currentStreamID)
        controller.handle(LiveMicStatus(state: .active, streamID: firstID))
        try await waitUntil { controller.state != .starting }
        #expect(controller.state == .live)

        controller.stopForBackgroundOrLock()
        #expect(controller.state == .idle)
        #expect(controller.currentStreamID == nil)
        #expect(stub.stopCount == 1)
        if case .liveMicControl(let stopMsg) = log.messages.last {
            #expect(stopMsg.action == .stop)
            #expect(stopMsg.streamID == firstID)
        } else {
            Issue.record("expected liveMicControl stop")
        }

        // Disconnect stops without sending on dead socket and does not auto-resume on host ready.
        log.messages.removeAll()
        controller.start()
        let secondID = try #require(controller.currentStreamID)
        controller.handle(LiveMicStatus(state: .active, streamID: secondID))
        try await waitUntil { controller.state != .starting }
        #expect(controller.state == .live)
        log.messages.removeAll()

        controller.connectionLost()
        #expect(controller.state == .idle)
        #expect(log.messages.isEmpty)

        // Reconnect status does not auto-resume.
        controller.handle(LiveMicStatus(state: .ready))
        #expect(controller.state == .idle)
        #expect(controller.currentStreamID == nil)
    }

    private func makeAutomatic(_ stub: StubCapture) -> LiveMicController {
        let controller = LiveMicController()
        controller.hostSupportsLiveMic = { true }
        controller.requestMicrophonePermission = { true }
        controller.isMicrophoneDenied = { false }
        controller.canStartAutomatically = { true }
        controller.makeCapture = { stub }
        return controller
    }

    private func goLive(_ controller: LiveMicController) async throws {
        let streamID = try #require(controller.currentStreamID)
        controller.handle(LiveMicStatus(state: .active, streamID: streamID, hostListening: true))
        for _ in 0..<500 where controller.state != .live { try await Task.sleep(for: .milliseconds(10)) }
        #expect(controller.state == .live)
    }

    @Test func unlockRestartsMutedWithoutAChangeOfListener() async throws {
        let controller = makeAutomatic(StubCapture())
        let ready = LiveMicStatus(state: .ready, hostListening: true)
        controller.handle(ready)
        try await goLive(controller)
        controller.setMuted(true)
        controller.canStartAutomatically = { false }
        controller.handle(LiveMicStatus(state: .unavailable, streamID: controller.currentStreamID))
        #expect(!controller.isActive)
        controller.canStartAutomatically = { true }
        controller.startAutomaticallyIfNeeded()
        #expect(!controller.isActive)
        controller.handle(ready)
        try await goLive(controller)
        #expect(controller.isMuted && controller.startedAutomatically)
        controller.stopByPerson()
        controller.handle(ready)
        #expect(!controller.isActive)
        controller.start()
        try await goLive(controller)
        #expect(!controller.isMuted)
        controller.stop()
    }

    @Test func automaticReturnKeepsMuteThroughBackgroundAndReconnect() async throws {
        let controller = makeAutomatic(StubCapture())
        let ready = LiveMicStatus(state: .ready, hostListening: true)
        controller.handle(ready)
        try await goLive(controller)
        controller.toggleMute()
        controller.canStartAutomatically = { false }
        controller.stopForBackgroundOrLock()
        controller.handle(ready)
        #expect(!controller.isActive)
        controller.canStartAutomatically = { true }
        controller.startAutomaticallyIfNeeded()
        try await goLive(controller)
        #expect(controller.isMuted)
        controller.connectionLost()
        controller.handle(ready)
        try await goLive(controller)
        #expect(controller.isMuted)
        controller.stop()
    }

    @Test func manualFeedNeedsAListenerEvenWhenTheMeterMoves() async throws {
        let stub = StubCapture()
        let controller = makeAutomatic(stub)
        let suite = "LiveMicTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let input = Mutex("built-in")
        let route = DefaultInputSwitch(inputs: AudioInputs(
            defaultInput: { input.withLock { $0 } },
            setDefaultInput: { uid in input.withLock { $0 = uid }; return true },
            builtInInput: { "built-in" }), defaults: defaults)

        func opensCasementInput() -> Bool {
            input.withLock { $0 == VirtualMicManager.inputDeviceUID }
        }

        // A default-following app opens the Mac mic. The stream ack says nothing about listeners.
        route.refresh(connected: true, ready: true)
        #expect(input.withLock { $0 } == "built-in")
        controller.handle(LiveMicStatus(state: .ready, hostListening: opensCasementInput()))
        controller.start()
        let id = try #require(controller.currentStreamID)
        controller.handle(LiveMicStatus(state: .active, streamID: id))
        try await waitUntil { controller.isLive }
        stub.onLevel?(0.6)
        try await waitUntil { controller.level > 0 }
        #expect(controller.needsInputSelection)

        // Opting in mid-session changes the default. Only reopening the app input clears the warning.
        defaults.set(true, forKey: VirtualMicManager.autoSwitchDefaultInputKey)
        route.refresh(connected: true, ready: true)
        #expect(input.withLock { $0 } == VirtualMicManager.inputDeviceUID)
        #expect(controller.needsInputSelection)
        controller.handle(LiveMicStatus(state: .active, streamID: id, hostListening: opensCasementInput()))
        #expect(!controller.needsInputSelection)
        controller.handle(LiveMicStatus(state: .active, streamID: id, hostListening: false))
        #expect(controller.isLive && controller.needsInputSelection)
        controller.connectionLost()
        route.refresh(connected: false, ready: false)
        #expect(input.withLock { $0 } == "built-in")

        // Older hosts don't report listening. A manual input change must survive disconnect.
        route.refresh(connected: true, ready: true)
        input.withLock { $0 = "headset" }
        route.refresh(connected: true, ready: true)
        route.refresh(connected: false, ready: false)
        #expect(input.withLock { $0 } == "headset")
        controller.start()
        controller.handle(LiveMicStatus(state: .active, streamID: controller.currentStreamID))
        try await waitUntil { controller.isLive }
        #expect(!controller.needsInputSelection)
        controller.stop()
    }

    @Test func startsAndStopsWithTheAppListeningOnTheHost() async throws {
        let controller = makeAutomatic(StubCapture())
        controller.handle(LiveMicStatus(state: .ready)) // an older host, or a PC, doesn't say
        #expect(controller.state == .idle)

        controller.handle(LiveMicStatus(state: .ready, hostListening: true))
        #expect(controller.state == .starting && controller.startedAutomatically)
        try await goLive(controller)
        controller.handle(LiveMicStatus(state: .active, streamID: controller.currentStreamID, hostListening: false))
        #expect(controller.state == .idle)

        // One the person started is theirs to stop.
        controller.start()
        try await goLive(controller)
        #expect(!controller.startedAutomatically)
        controller.handle(LiveMicStatus(state: .active, streamID: controller.currentStreamID, hostListening: false))
        #expect(controller.state == .live)
    }

    @Test func stopHoldsUntilTheAppStopsListening() async throws {
        let controller = makeAutomatic(StubCapture())
        controller.handle(LiveMicStatus(state: .ready, hostListening: true))
        try await goLive(controller)
        controller.stopByPerson()
        controller.handle(LiveMicStatus(state: .ready, hostListening: true)) // the host's answer
        #expect(controller.state == .idle && controller.suppressedForCurrentListeningBurst)

        // A dropped connection isn't a new app listening.
        controller.connectionLost()
        controller.handle(LiveMicStatus(state: .ready, hostListening: true))
        #expect(controller.state == .idle)

        controller.handle(LiveMicStatus(state: .ready, hostListening: false))
        controller.handle(LiveMicStatus(state: .ready, hostListening: true))
        #expect(controller.state == .starting)
    }

    @Test func staysQuietWhenItMayNotStartByItself() async throws {
        let controller = makeAutomatic(StubCapture())
        let listening = LiveMicStatus(state: .ready, hostListening: true)
        controller.isMicrophoneDenied = { true }
        controller.handle(listening)
        #expect(controller.state == .idle)
        controller.isMicrophoneDenied = { false }
        controller.canStartAutomatically = { false } // in the background, locked, dictating
        controller.handle(listening)
        #expect(controller.state == .idle)
        controller.canStartAutomatically = { true }
        controller.autoStartEnabled = false
        controller.handle(listening)
        #expect(controller.state == .idle)

        // Refused in the permission prompt: no notice, and not asked again for the same app.
        controller.requestMicrophonePermission = { false }
        controller.autoStartEnabled = true
        let streamID = try #require(controller.currentStreamID)
        controller.handle(LiveMicStatus(state: .active, streamID: streamID, hostListening: true))
        for _ in 0..<500 where controller.isActive { try await Task.sleep(for: .milliseconds(10)) }
        controller.handle(listening)
        #expect(controller.state == .idle)
    }

    @Test func boundedUplinkQueueDropsOldestPackets() {
        let streamID = UUID()
        var queue = LiveMicUplinkQueue(maxPackets: 5)
        for seq: UInt32 in 0..<8 {
            queue.enqueue(LiveMicAudio(streamID: streamID, sequence: seq, sampleRate: 48_000, pcm16: Data([0, 0])))
        }
        #expect(queue.count == 5)
        #expect(queue.droppedCount == 3)
        let remaining = (0..<5).compactMap { _ in queue.dequeue()?.sequence }
        #expect(remaining == [3, 4, 5, 6, 7])
        #expect(queue.isEmpty)

        queue.enqueue(LiveMicAudio(streamID: streamID, sequence: 99, sampleRate: 48_000, pcm16: Data([0, 0])))
        queue.flush()
        #expect(queue.isEmpty)
    }

    @Test func completionDrivenBackpressureDropsOldestAndMuteFlushes() async throws {
        let stub = StubCapture()
        let controller = LiveMicController()
        var inFlight: CheckedContinuation<Bool, Never>?
        var startedSeqs: [UInt32] = []

        controller.hostSupportsLiveMic = { true }
        controller.requestMicrophonePermission = { true }
        controller.makeCapture = { stub }
        controller.sendAsync = { message in
            guard case .liveMicAudio(let audio) = message else { return true }
            startedSeqs.append(audio.sequence)
            return await withCheckedContinuation { cont in
                inFlight = cont
            }
        }

        controller.start()
        let streamID = try #require(controller.currentStreamID)
        controller.handle(LiveMicStatus(state: .active, streamID: streamID))
        try await waitUntil { controller.state != .starting }
        #expect(controller.state == .live)

        // Emit chunk 0 and wait until the serial pump is blocked awaiting its completion.
        let sampleChunk = Data(repeating: 0, count: LiveMicController.chunkBytes)
        stub.onChunk?(sampleChunk)
        try await waitUntil { inFlight != nil }

        // Now emit 9 more chunks while packet 0 is blocked waiting for network completion.
        for _ in 1..<10 {
            stub.onChunk?(sampleChunk)
        }
        try await waitUntil { controller.nextSequence == 10 }

        // Only packet 0 should be in flight; packets 1..3 were dropped and 4..9 remain bounded (capacity 6).
        #expect(startedSeqs == [0])
        #expect(controller.uplinkQueue.count == LiveMicController.maxQueuedPackets)
        #expect(controller.uplinkQueue.packets.map(\.sequence) == [4, 5, 6, 7, 8, 9])

        // Muting flushes all stale queued packets immediately.
        controller.setMuted(true)
        #expect(controller.uplinkQueue.isEmpty)
        inFlight?.resume(returning: true)
        inFlight = nil
        try await Task.sleep(for: .milliseconds(20))
        #expect(startedSeqs == [0])
    }

    @Test func captureFailureTransitionsToFailedAndReleasesSession() async throws {
        let stub = StubCapture()
        var sessionActiveTransitions: [Bool] = []
        let controller = LiveMicController()
        controller.hostSupportsLiveMic = { true }
        controller.requestMicrophonePermission = { true }
        controller.makeCapture = { stub }
        controller.onSessionActive = { sessionActiveTransitions.append($0) }

        controller.start()
        let streamID = try #require(controller.currentStreamID)
        controller.handle(LiveMicStatus(state: .active, streamID: streamID))
        try await waitUntil { controller.state != .starting }
        #expect(controller.state == .live)
        #expect(sessionActiveTransitions == [true])

        stub.onFailure?("The microphone stopped after an audio route change.")
        try await waitUntil { controller.state != .live }
        #expect(controller.state == .failed("The microphone stopped after an audio route change."))
        #expect(sessionActiveTransitions == [true, false])
        #expect(stub.stopCount == 1)

        // Retrying start after failure/unavailable succeeds immediately.
        controller.handle(LiveMicStatus(state: .busy, message: "Busy"))
        controller.handle(LiveMicStatus(state: .ready))
        controller.start()
        #expect(controller.state == .starting)
    }

    @Test func liveMicPreservesUnsentDictationReviewText() async throws {
        let stub = StubCapture()
        let dictation = DictationController()
        dictation.showFixture("review")
        #expect(dictation.phase == .review)
        let savedText = dictation.text
        #expect(!savedText.isEmpty)

        let controller = LiveMicController()
        controller.hostSupportsLiveMic = { true }
        controller.requestMicrophonePermission = { true }
        controller.makeCapture = { stub }
        controller.onWillStart = { [weak dictation] in
            guard let dictation, dictation.isListening || dictation.isPaused || dictation.isPreparing else { return }
            dictation.cancel()
        }

        controller.start()
        #expect(controller.state == .starting)
        #expect(dictation.phase == .review)
        #expect(dictation.text == savedText)
    }

    @Test func startTimeoutAndReadyPreemptionStopCleanly() async throws {
        let stub = StubCapture()
        let controller = LiveMicController()
        controller.hostSupportsLiveMic = { true }
        controller.requestMicrophonePermission = { true }
        controller.makeCapture = { stub }
        controller.startTimeout = .milliseconds(80)

        controller.start()
        #expect(controller.state == .starting)
        try await waitUntil { controller.state != .starting }
        #expect(controller.state == .failed("Casement Host didn't respond to Live Mic. Try again in a moment."))
        #expect(controller.currentStreamID == nil)

        // Matching .ready status while starting stops instead of streaming into a dead lease.
        controller.startTimeout = .seconds(5)
        controller.start()
        let streamID = try #require(controller.currentStreamID)
        controller.handle(LiveMicStatus(state: .ready, streamID: streamID))
        #expect(controller.state == .idle)
        #expect(controller.currentStreamID == nil)
    }

    @Test func stopsAndFailsAfterFiveConsecutiveSendFailures() async throws {
        let stub = StubCapture()
        let controller = LiveMicController()
        var attempts = 0
        controller.hostSupportsLiveMic = { true }
        controller.requestMicrophonePermission = { true }
        controller.makeCapture = { stub }
        controller.sendAsync = { _ in
            attempts += 1
            return false
        }

        controller.start()
        let streamID = try #require(controller.currentStreamID)
        controller.handle(LiveMicStatus(state: .active, streamID: streamID))
        try await waitUntil { controller.state != .starting }
        #expect(controller.state == .live)

        let chunk = Data(repeating: 0, count: LiveMicController.chunkBytes)
        for _ in 0..<5 {
            stub.onChunk?(chunk)
        }
        try await waitUntil { controller.state != .live }
        #expect(attempts == 5)
        #expect(controller.state == .failed("Live Mic couldn't send audio to the computer."))
        #expect(stub.stopCount == 1)
    }
}
