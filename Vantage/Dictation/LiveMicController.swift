import AVFAudio
import Foundation
import Observation
import os
import VantageCore

/// Bounded FIFO uplink buffer for live microphone PCM16LE packets.
/// Holds at most `maxPackets` chunks (6 × 20 ms = 120 ms by default); when full, drops the
/// oldest stale packet so uplink backpressure never stalls TCP or input.
nonisolated struct LiveMicUplinkQueue: Sendable {
    let maxPackets: Int
    private(set) var packets: [LiveMicAudio] = []
    private(set) var droppedCount = 0

    init(maxPackets: Int = 6) {
        self.maxPackets = max(1, maxPackets)
    }

    var count: Int { packets.count }
    var isEmpty: Bool { packets.isEmpty }

    mutating func enqueue(_ packet: LiveMicAudio) {
        if packets.count >= maxPackets {
            let overflow = (packets.count - maxPackets) + 1
            packets.removeFirst(overflow)
            droppedCount += overflow
        }
        packets.append(packet)
    }

    mutating func dequeue() -> LiveMicAudio? {
        guard !packets.isEmpty else { return nil }
        return packets.removeFirst()
    }

    mutating func flush() {
        packets.removeAll(keepingCapacity: true)
    }
}

/// Abstract capture surface so `LiveMicController` can be exercised deterministically in tests.
nonisolated protocol LiveMicCapturing: AnyObject, Sendable {
    func start(onChunk: @escaping @Sendable (Data) -> Void,
               onLevel: @escaping @Sendable (Float) -> Void,
               onFailure: @escaping @Sendable (String) -> Void) throws
    func stop()
}

/// Foreground-only Live Mic passthrough controller for desktop sessions.
///
/// State transitions require the host to acknowledge `.liveMicStatus(.active, streamID:)` with
/// the matching `streamID` before capturing or sending microphone audio. Mutually exclusive with
/// `DictationController`, and stopped by backgrounding, PiP entry, App Lock and disconnecting.
///
/// With `autoStartEnabled`, it also starts by itself while an app on the computer listens to
/// Casement Microphone (`LiveMicStatus.hostListening`) and stops when nothing does, but only the
/// Live Mic it started: one the person started is theirs to stop. Stop pressed while an app is
/// listening holds until that app stops and one starts again.
@MainActor
@Observable
final class LiveMicController {
    enum State: Equatable {
        case idle
        case starting
        case live
        case unavailable(String)
        case failed(String)
    }

    nonisolated static let sampleRate: UInt32 = 48_000
    nonisolated static let channels = 1
    nonisolated static let chunkFrames = 960 // 20 ms at 48 kHz
    nonisolated static let chunkBytes = chunkFrames * 2 // 1,920 bytes PCM16LE mono
    nonisolated static let maxQueuedPackets = 6
    nonisolated static let maxConsecutiveSendFailures = 5

    private let log = Log(.audio)

    private(set) var state: State = .idle
    private(set) var hostStatus: LiveMicStatus?
    private(set) var isMuted = false
    private(set) var level: Float = 0
    private(set) var startedAt: Date?
    private(set) var currentStreamID: UUID?
    /// A stream acknowledgement can omit the listener flag. Keep the last explicit report
    /// for this connection, distinguishing an idle input from a host that never reports it.
    private var hostListening: Bool?
    private(set) var startedAutomatically = false
    /// Stopped by the person, or refused, while an app was listening: not started by itself again
    /// until nothing listens. Kept through a reconnect, so a dropped connection doesn't undo Stop.
    private(set) var suppressedForCurrentListeningBurst = false
    /// Settings → Dictation → Auto-Start Live Mic.
    var autoStartEnabled = true {
        didSet { if autoStartEnabled, !oldValue { startAutomaticallyIfNeeded() } }
    }

    /// Exposed for diagnostics and tests.
    private(set) var uplinkQueue = LiveMicUplinkQueue(maxPackets: maxQueuedPackets)
    private(set) var nextSequence: UInt32 = 0

    var isActive: Bool {
        state == .starting || state == .live
    }

    var isLive: Bool {
        state == .live
    }

    var needsInputSelection: Bool { isLive && hostListening == false }

    var unavailableReason: String? {
        guard let hostStatus else { return nil }
        switch hostStatus.state {
        case .ready, .active: return nil
        case .driverMissing: return hostStatus.message ?? "Install Casement Microphone in Casement Host Settings."
        case .driverOutdated: return hostStatus.message ?? "Update Casement Microphone in Casement Host Settings."
        case .unavailable: return hostStatus.message ?? "Casement Microphone isn't available right now."
        case .busy: return hostStatus.message ?? "Another device is using Casement Microphone right now."
        }
    }

    /// Sends control and binary audio messages to the host.
    var send: ((Message) -> Void)?
    /// Sends live mic audio packets asynchronously, awaiting network `.contentProcessed` completion
    /// for real uplink backpressure. When nil, `send` is used directly (sync test fallback).
    var sendAsync: ((Message) async -> Bool)?
    /// Whether the connected host advertised `HostCapabilities.liveMic == true`.
    var hostSupportsLiveMic: () -> Bool = { false }
    /// Called immediately before sending `.start` so dictation cancels/stops first.
    var onWillStart: (() -> Void)?
    /// Notifies `MacAudioPlayer` before/after Live Mic claims duplex audio.
    var onSessionActive: ((Bool) -> Void)?
    /// Requests microphone permission (injectable for tests).
    var requestMicrophonePermission: () async -> Bool = {
        await AVAudioApplication.requestRecordPermission()
    }
    /// Whether the person has already said no to the microphone, so nothing starts by itself.
    var isMicrophoneDenied: () -> Bool = { AVAudioApplication.shared.recordPermission == .denied }
    /// The session is on screen, unlocked and not dictating (`ScreenSessionModel`).
    var canStartAutomatically: () -> Bool = { false }
    /// Creates the low-latency 48 kHz mono capture engine (injectable for tests).
    var makeCapture: () -> any LiveMicCapturing = { LiveMicAudioCapture() }
    /// Timeout waiting for `.liveMicStatus(.active, streamID:)` after sending `.start`.
    var startTimeout: Duration = .seconds(5)

    @ObservationIgnored private var capture: (any LiveMicCapturing)?
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var drainGeneration: UInt64 = 0
    @ObservationIgnored private var consecutiveSendFailures = 0
    @ObservationIgnored private var startTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var activateTask: Task<Void, Never>?
    @ObservationIgnored private var drainTask: Task<Void, Never>?

    init() {}

    // MARK: Actions

    func toggle() {
        if isActive {
            stopByPerson()
        } else {
            start()
        }
    }

    /// The person turned Live Mic on.
    func start() {
        guard !isActive else { return }
        suppressedForCurrentListeningBurst = false
        begin(automatically: false)
    }

    /// The person pressed Stop: the app still listening doesn't bring it back.
    func stopByPerson() {
        if hostListening == true { suppressedForCurrentListeningBurst = true }
        stop()
    }

    /// Starts Live Mic if an app on the computer is listening and nothing stands in the way. Called
    /// whenever one of those may have changed: a host status, or the session coming back on screen.
    func startAutomaticallyIfNeeded() {
        guard autoStartEnabled, hostListening == true, !isActive, !suppressedForCurrentListeningBurst,
              hostStatus?.state == .ready, hostSupportsLiveMic(), canStartAutomatically(), !isMicrophoneDenied() else { return }
        log.info("live mic starting by itself: an app on the computer is listening")
        begin(automatically: true)
    }

    private func begin(automatically: Bool) {
        guard hostSupportsLiveMic() else {
            state = .unavailable("Live Mic isn't available on this computer.")
            return
        }

        // Strict mutual exclusion: cancel/stop dictation before asking the host for the mic lease.
        onWillStart?()

        attempt &+= 1
        let myAttempt = attempt
        let streamID = UUID()
        currentStreamID = streamID
        nextSequence = 0
        consecutiveSendFailures = 0
        uplinkQueue.flush()
        // Only an explicit Start opens a new stream unmuted. A temporary stop must not undo Mute.
        if !automatically { isMuted = false }
        level = 0
        startedAt = nil
        startedAutomatically = automatically
        state = .starting
        log.info("live mic requesting start (stream \(streamID.uuidString, privacy: .public))")
        send?(.liveMicControl(LiveMicControl(
            action: .start,
            streamID: streamID,
            sampleRate: Int(Self.sampleRate),
            channels: Self.channels
        )))
        scheduleStartTimeout(streamID: streamID, attempt: myAttempt)
    }

    private func scheduleStartTimeout(streamID: UUID, attempt myAttempt: Int) {
        startTimeoutTask?.cancel()
        let timeout = startTimeout
        startTimeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.attempt == myAttempt,
                  self.state == .starting,
                  self.currentStreamID == streamID else {
                return
            }
            self.log.error("live mic start timed out waiting for host ack (stream \(streamID.uuidString, privacy: .public))")
            self.stop(sendStopToHost: true)
            self.state = .failed("Casement Host didn't respond to Live Mic. Try again in a moment.")
        }
    }

    func toggleMute() {
        guard isActive else { return }
        isMuted.toggle()
        if isMuted {
            cancelDrain()
            uplinkQueue.flush()
            level = 0
        }
    }

    func setMuted(_ muted: Bool) {
        guard isActive, muted != isMuted else { return }
        isMuted = muted
        if muted {
            cancelDrain()
            uplinkQueue.flush()
            level = 0
        }
    }

    /// Stops Live Mic immediately, flushes queued audio, releases the audio session claim, and
    /// optionally informs the host.
    func stop(sendStopToHost: Bool = true) {
        let previousStreamID = currentStreamID
        let sentPackets = nextSequence
        let droppedPackets = uplinkQueue.droppedCount
        let wasActiveOrStarting = isActive || capture != nil || activateTask != nil
        attempt &+= 1
        startTimeoutTask?.cancel()
        startTimeoutTask = nil
        activateTask?.cancel()
        activateTask = nil
        cancelDrain()
        consecutiveSendFailures = 0
        uplinkQueue.flush()

        let activeCapture = capture
        capture = nil
        activeCapture?.stop()
        if wasActiveOrStarting {
            onSessionActive?(false)
        }

        currentStreamID = nil
        level = 0
        startedAt = nil
        startedAutomatically = false
        if state != .idle {
            state = .idle
        }
        if wasActiveOrStarting {
            log.info("live mic stopped (sent \(sentPackets, privacy: .public), queueDropped \(droppedPackets, privacy: .public))")
        }
        if sendStopToHost, let previousStreamID {
            log.info("live mic sending stop (stream \(previousStreamID.uuidString, privacy: .public))")
            send?(.liveMicControl(LiveMicControl(action: .stop, streamID: previousStreamID)))
        }
    }

    /// Stops immediately on disconnect without attempting to write `.stop` on a dead socket.
    func connectionLost() {
        hostStatus = nil
        hostListening = nil
        stop(sendStopToHost: false)
    }

    /// Foreground-only enforcement: stops on backgrounding, PiP entry, App Lock, or leaving.
    func stopForBackgroundOrLock() {
        stop(sendStopToHost: true)
    }

    // MARK: Host status handling

    func handle(_ status: LiveMicStatus) {
        if let listening = status.hostListening { hostListeningChanged(listening) }
        apply(status)
        startAutomaticallyIfNeeded()
    }

    private func hostListeningChanged(_ listening: Bool) {
        hostListening = listening
        guard !listening else { return }
        suppressedForCurrentListeningBurst = false
        if isActive, startedAutomatically {
            log.info("live mic stopping by itself: nothing on the computer is listening")
            stop()
        }
    }

    /// Ends a Live Mic that couldn't go on. One that started by itself says nothing (the person
    /// didn't ask for it). Either way it isn't tried again by itself for the app now listening,
    /// unless another device had the microphone, which may free up.
    private func refuse(_ failure: State, tellHost: Bool, mayRetry: Bool = false) {
        let quietly = startedAutomatically
        stop(sendStopToHost: tellHost)
        if hostListening == true, !mayRetry { suppressedForCurrentListeningBurst = true }
        if !quietly { state = failure }
    }

    private func apply(_ status: LiveMicStatus) {
        switch state {
        case .idle, .unavailable, .failed:
            // Record host readiness updates so the session panel displays accurate status.
            if status.streamID == nil {
                hostStatus = status
                if case .unavailable = state, status.state == .ready {
                    state = .idle
                }
            }
            return

        case .starting:
            switch status.state {
            case .active:
                // Only transition to live for an ack that matches the exact in-flight streamID.
                guard let currentStreamID, status.streamID == currentStreamID else {
                    log.info("live mic ignoring stale active ack")
                    return
                }
                hostStatus = status
                startTimeoutTask?.cancel()
                startTimeoutTask = nil
                let myAttempt = attempt
                activateTask?.cancel()
                activateTask = Task { [weak self] in
                    await self?.beginCapture(streamID: currentStreamID, attempt: myAttempt)
                }

            case .driverMissing, .driverOutdated, .unavailable, .busy:
                guard status.streamID == nil || status.streamID == currentStreamID else {
                    return
                }
                hostStatus = status
                refuse(.unavailable(status.message ?? Self.defaultMessage(for: status.state)), tellHost: false,
                       mayRetry: status.state == .busy)

            case .ready:
                if status.streamID == currentStreamID {
                    // Host stopped or preempted this stream while the client was starting.
                    hostStatus = status
                    stop(sendStopToHost: false)
                } else if status.streamID == nil {
                    hostStatus = status
                }
            }

        case .live:
            // Ignore any status carrying a mismatched streamID.
            if let incomingID = status.streamID, incomingID != currentStreamID {
                log.info("live mic ignoring status for stale stream \(incomingID.uuidString, privacy: .public)")
                return
            }
            hostStatus = status
            switch status.state {
            case .active:
                break
            case .ready:
                stop(sendStopToHost: false)
            case .driverMissing, .driverOutdated, .unavailable, .busy:
                let message = status.message ?? Self.defaultMessage(for: status.state)
                stop(sendStopToHost: false)
                state = .unavailable(message)
            }
        }
    }

    // MARK: Capture & uplink

    private func beginCapture(streamID: UUID, attempt myAttempt: Int) async {
        let granted = await requestMicrophonePermission()
        guard !Task.isCancelled, attempt == myAttempt, currentStreamID == streamID, state == .starting else { return }
        guard granted else {
            log.info("live mic denied microphone permission")
            refuse(.failed("Allow Microphone access in Settings to use Live Mic."), tellHost: true)
            return
        }

        onSessionActive?(true)
        let newCapture = makeCapture()
        capture = newCapture
        do {
            try newCapture.start(
                onChunk: { [weak self] chunk in
                    Task { @MainActor [weak self] in
                        self?.enqueueChunk(chunk, streamID: streamID, attempt: myAttempt)
                    }
                },
                onLevel: { [weak self] value in
                    Task { @MainActor [weak self] in
                        guard let self, self.attempt == myAttempt, self.state == .live, !self.isMuted else { return }
                        self.level = value
                    }
                },
                onFailure: { [weak self] message in
                    Task { @MainActor [weak self] in
                        guard let self, self.attempt == myAttempt, self.isActive else { return }
                        self.log.error("live mic capture failed: \(message, privacy: .public)")
                        if self.hostListening == true { self.suppressedForCurrentListeningBurst = true }
                        self.stop(sendStopToHost: true)
                        self.state = .failed(message)
                    }
                }
            )
        } catch {
            guard attempt == myAttempt, currentStreamID == streamID else {
                newCapture.stop()
                return
            }
            capture = nil
            onSessionActive?(false)
            log.error("live mic failed to start capture: \(error.localizedDescription, privacy: .public)")
            refuse(.failed("Casement couldn't start the microphone. Try again in a moment."), tellHost: true)
            return
        }

        guard attempt == myAttempt, currentStreamID == streamID, state == .starting else {
            newCapture.stop()
            return
        }
        startedAt = Date()
        state = .live
        log.info("live mic streaming active (stream \(streamID.uuidString, privacy: .public))")
    }

    private func enqueueChunk(_ pcm16: Data, streamID: UUID, attempt myAttempt: Int) {
        guard attempt == myAttempt, state == .live, currentStreamID == streamID else { return }
        guard !isMuted, !pcm16.isEmpty else { return }
        guard pcm16.count <= LiveMicAudio.maxPCMBytes, pcm16.count % 2 == 0 else { return }

        let seq = nextSequence
        nextSequence &+= 1
        uplinkQueue.enqueue(LiveMicAudio(streamID: streamID, sequence: seq, sampleRate: Self.sampleRate, pcm16: pcm16))
        startDrainIfNeeded(streamID: streamID, attempt: myAttempt)
    }

    private func startDrainIfNeeded(streamID: UUID, attempt myAttempt: Int) {
        guard drainTask == nil else { return }
        guard let sendAsync else {
            while let packet = uplinkQueue.dequeue() {
                send?(.liveMicAudio(packet))
            }
            return
        }
        drainGeneration &+= 1
        let myDrainGen = drainGeneration
        drainTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.drainGeneration == myDrainGen {
                    self.drainTask = nil
                }
            }
            while !Task.isCancelled {
                guard let self,
                      self.attempt == myAttempt,
                      self.drainGeneration == myDrainGen,
                      self.state == .live,
                      self.currentStreamID == streamID,
                      !self.isMuted,
                      let packet = self.uplinkQueue.dequeue() else {
                    return
                }
                let ok = await sendAsync(.liveMicAudio(packet))
                guard self.attempt == myAttempt,
                      self.drainGeneration == myDrainGen,
                      self.state == .live,
                      self.currentStreamID == streamID else {
                    return
                }
                if ok {
                    self.consecutiveSendFailures = 0
                } else {
                    self.consecutiveSendFailures += 1
                    if self.consecutiveSendFailures >= Self.maxConsecutiveSendFailures {
                        self.log.error("live mic stopping after \(self.consecutiveSendFailures, privacy: .public) consecutive send failures")
                        self.stop(sendStopToHost: true)
                        self.state = .failed("Live Mic couldn't send audio to the computer.")
                        return
                    }
                }
            }
        }
    }

    private func cancelDrain() {
        drainGeneration &+= 1
        drainTask?.cancel()
        drainTask = nil
    }

    private static func defaultMessage(for state: LiveMicState) -> String {
        switch state {
        case .driverMissing: "Install Casement Microphone in Casement Host Settings."
        case .driverOutdated: "Update Casement Microphone in Casement Host Settings."
        case .busy: "Another device is using Casement Microphone right now."
        case .unavailable: "Casement Microphone isn't available right now."
        case .ready, .active: ""
        }
    }
}

/// Low-latency 48 kHz mono PCM16LE `AVAudioEngine` capture with iOS voice processing and
/// automatic route/configuration rebuild.
nonisolated final class LiveMicAudioCapture: LiveMicCapturing, @unchecked Sendable {
    private static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: Double(LiveMicController.sampleRate),
        channels: AVAudioChannelCount(LiveMicController.channels),
        interleaved: true
    )!

    private let log = Log(.audio)
    private let queue = DispatchQueue(label: "vantage.livemic.capture", qos: .userInteractive)

    private static let startupWatchdogDelay: DispatchTimeInterval = .seconds(2)

    // Guarded by `stateLock` so real-time tap reads are cheap and never deadlock with `stop()`.
    private let stateLock = NSLock()
    private var isRunning = false
    /// Tracked independently of `isRunning` so exhausted route-change retries or any error/stop
    /// path always releases `.liveMic` in `AudioSessionCoordinator` exactly once.
    private var holdsAudioClaim = false
    private var resampler: AudioResampler?
    private var pendingPCM = Data()
    private var receivedAnyBuffer = false
    private var loggedFirstChunk = false
    private var chunksProduced: UInt64 = 0
    private var captureInputSampleRate: Double = 0
    private var captureInputChannels: AVAudioChannelCount = 0
    private var onChunk: (@Sendable (Data) -> Void)?
    private var onLevel: (@Sendable (Float) -> Void)?
    private var onFailure: (@Sendable (String) -> Void)?

    // Confined to `queue`.
    private var engine: AVAudioEngine?
    private var configObserver: (any NSObjectProtocol)?
    private var sessionObservers: [any NSObjectProtocol] = []
    private var activeInputPort = ""
    private var activeInputSampleRate: Double = 0
    private var activeSessionSampleRate: Double = 0
    private var restartWork: DispatchWorkItem?
    private var watchdogWork: DispatchWorkItem?
    private var watchdogRetried = false
    private var configRetries = 0
    private var interrupted = false

    func start(onChunk: @escaping @Sendable (Data) -> Void,
               onLevel: @escaping @Sendable (Float) -> Void,
               onFailure: @escaping @Sendable (String) -> Void) throws {
        try queue.sync {
            stateLock.withLock {
                self.onChunk = onChunk
                self.onLevel = onLevel
                self.onFailure = onFailure
                self.pendingPCM.removeAll(keepingCapacity: true)
                self.receivedAnyBuffer = false
                self.loggedFirstChunk = false
                self.chunksProduced = 0
            }
            watchdogRetried = false
            #if !os(macOS)
            try AudioSessionCoordinator.shared.setClaimSync(.liveMic, active: true, forceActivate: true)
            stateLock.withLock { holdsAudioClaim = true }
            #endif
            do {
                try startEngineLocked()
                #if !os(macOS)
                observeSessionLocked()
                #endif
            } catch {
                tearDownLocked()
                let shouldRelease = stateLock.withLock {
                    isRunning = false
                    resampler = nil
                    pendingPCM.removeAll(keepingCapacity: false)
                    let held = holdsAudioClaim
                    holdsAudioClaim = false
                    return held
                }
                #if !os(macOS)
                if shouldRelease {
                    AudioSessionCoordinator.shared.setClaim(.liveMic, active: false)
                }
                #endif
                throw error
            }
        }
    }

    func stop() {
        let shouldRelease = stateLock.withLock {
            isRunning = false
            let held = holdsAudioClaim
            holdsAudioClaim = false
            return held
        }
        var totalChunks: UInt64 = 0
        queue.sync {
            tearDownLocked()
            stateLock.withLock {
                totalChunks = chunksProduced
                resampler = nil
                pendingPCM.removeAll(keepingCapacity: false)
                onChunk = nil
                onLevel = nil
                onFailure = nil
                receivedAnyBuffer = false
                loggedFirstChunk = false
                chunksProduced = 0
            }
        }
        log.info("live mic capture stopped (chunksProduced \(totalChunks, privacy: .public))")
        #if !os(macOS)
        if shouldRelease {
            AudioSessionCoordinator.shared.setClaim(.liveMic, active: false)
        }
        #endif
    }

    // MARK: Engine management (`queue`)

    private func startEngineLocked() throws {
        let newEngine = AVAudioEngine()
        let input = newEngine.inputNode
        #if os(iOS)
        // Enable hardware echo cancellation when available so Mac Audio plays cleanly in duplex.
        do {
            try input.setVoiceProcessingEnabled(true)
        } catch {
            log.info("live mic voice processing unavailable: \(error.localizedDescription, privacy: .public)")
        }
        #endif
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let newResampler = AudioResampler(from: inputFormat, to: Self.outputFormat) else {
            throw MicrophoneCapture.CaptureError.noInput
        }

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: newEngine, queue: nil
        ) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self, self.engine === newEngine, !self.interrupted,
                      self.stateLock.withLock({ self.isRunning }) else { return }
                self.log.info("live mic engine configuration changed; rebuilding")
                self.scheduleRestartLocked(reason: "configuration change", delay: .milliseconds(100))
            }
        }

        stateLock.withLock {
            resampler = newResampler
            pendingPCM.removeAll(keepingCapacity: true)
            receivedAnyBuffer = false
            captureInputSampleRate = inputFormat.sampleRate
            captureInputChannels = inputFormat.channelCount
            isRunning = true
        }

        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(LiveMicController.chunkFrames), format: inputFormat) { [weak self] buffer, _ in
            self?.handleTapBuffer(buffer)
        }

        newEngine.prepare()
        do {
            try newEngine.start()
        } catch {
            NotificationCenter.default.removeObserver(observer)
            input.removeTap(onBus: 0)
            newEngine.stop()
            throw error
        }

        engine = newEngine
        configObserver = observer
        activeInputSampleRate = inputFormat.sampleRate
        #if !os(macOS)
        let session = AVAudioSession.sharedInstance()
        activeInputPort = session.currentRoute.inputs.first?.portType.rawValue ?? "none"
        activeSessionSampleRate = session.sampleRate
        #endif
        scheduleStartupWatchdogLocked()
        log.info("live mic capture started (input \(inputFormat.sampleRate, privacy: .public) Hz, ch \(inputFormat.channelCount, privacy: .public), session \(self.activeSessionSampleRate, privacy: .public) Hz)")
    }

    private func scheduleStartupWatchdogLocked() {
        watchdogWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.watchdogWork = nil
            guard !self.interrupted, self.stateLock.withLock({ self.isRunning && !self.receivedAnyBuffer }) else { return }
            if !self.watchdogRetried {
                self.watchdogRetried = true
                self.log.warning("live mic startup watchdog: no audio buffers after 2 s; restarting engine once")
                self.scheduleRestartLocked(reason: "startup watchdog", delay: .milliseconds(50), reactivateSession: true)
            } else {
                self.log.error("live mic startup watchdog: still no audio buffers after restart")
                let (failure, shouldRelease) = self.stateLock.withLock { () -> ((@Sendable (String) -> Void)?, Bool) in
                    self.isRunning = false
                    let held = self.holdsAudioClaim
                    self.holdsAudioClaim = false
                    return (self.onFailure, held)
                }
                self.tearDownLocked()
                #if !os(macOS)
                if shouldRelease {
                    AudioSessionCoordinator.shared.setClaim(.liveMic, active: false)
                }
                #endif
                failure?("No audio came from the microphone. Try again.")
            }
        }
        watchdogWork = work
        queue.asyncAfter(deadline: .now() + Self.startupWatchdogDelay, execute: work)
    }

    #if !os(macOS)
    private func observeSessionLocked() {
        guard sessionObservers.isEmpty else { return }
        let center = NotificationCenter.default
        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
        ) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            self?.queue.async { [weak self] in
                self?.handleRouteChangeLocked(reason)
            }
        })
        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
        ) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            self?.queue.async { [weak self] in
                guard let self else { return }
                if type == .began {
                    self.interrupted = true
                    self.restartWork?.cancel()
                    self.restartWork = nil
                    self.watchdogWork?.cancel()
                    self.watchdogWork = nil
                } else {
                    self.interrupted = false
                    if self.stateLock.withLock({ self.isRunning }) {
                        self.scheduleRestartLocked(reason: "interruption ended", delay: .milliseconds(150), reactivateSession: true)
                    }
                }
            }
        })
    }

    private func handleRouteChangeLocked(_ reason: AVAudioSession.RouteChangeReason?) {
        guard !interrupted, stateLock.withLock({ isRunning }) else { return }
        let session = AVAudioSession.sharedInstance()
        let port = session.currentRoute.inputs.first?.portType.rawValue ?? "none"
        let rate = session.sampleRate
        let running = engine?.isRunning ?? false
        if !running || port != activeInputPort || rate != activeSessionSampleRate {
            log.info("live mic route changed (\(reason?.rawValue ?? 0, privacy: .public)): \(port, privacy: .public) \(rate, privacy: .public) Hz")
            scheduleRestartLocked(reason: "route change", delay: .milliseconds(100))
        }
    }
    #endif

    private func scheduleRestartLocked(reason: String, delay: DispatchTimeInterval, reactivateSession: Bool = false) {
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.restartLocked(reason: reason, reactivateSession: reactivateSession)
        }
        restartWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func restartLocked(reason: String, reactivateSession: Bool = false) {
        restartWork = nil
        guard !interrupted, stateLock.withLock({ isRunning }) else { return }
        tearDownEngineOnlyLocked()
        stateLock.withLock {
            resampler = nil
            pendingPCM.removeAll(keepingCapacity: true)
        }
        do {
            #if !os(macOS)
            if reactivateSession {
                try AudioSessionCoordinator.shared.setClaimSync(.liveMic, active: true, forceActivate: true)
                stateLock.withLock { holdsAudioClaim = true }
            }
            #endif
            try startEngineLocked()
            configRetries = 0
        } catch {
            if configRetries < 2 {
                configRetries += 1
                scheduleRestartLocked(reason: "retry after \(reason)", delay: .milliseconds(250), reactivateSession: reactivateSession)
            } else {
                let (failure, shouldRelease) = stateLock.withLock { () -> ((@Sendable (String) -> Void)?, Bool) in
                    isRunning = false
                    let held = holdsAudioClaim
                    holdsAudioClaim = false
                    return (onFailure, held)
                }
                tearDownLocked()
                #if !os(macOS)
                if shouldRelease {
                    AudioSessionCoordinator.shared.setClaim(.liveMic, active: false)
                }
                #endif
                failure?("The microphone stopped after an audio route change.")
            }
        }
    }

    private func tearDownEngineOnlyLocked() {
        watchdogWork?.cancel()
        watchdogWork = nil
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            self.engine = nil
        }
    }

    private func tearDownLocked() {
        restartWork?.cancel()
        restartWork = nil
        tearDownEngineOnlyLocked()
        for observer in sessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        sessionObservers.removeAll()
    }

    private func handleTapBuffer(_ buffer: AVAudioPCMBuffer) {
        var chunks: [Data] = []
        var chunkCallback: (@Sendable (Data) -> Void)?
        var levelCallback: (@Sendable (Float) -> Void)?
        var computedLevel: Float = 0

        var logFirstChunkInfo: (sampleRate: Double, channels: AVAudioChannelCount)?

        stateLock.withLock {
            guard isRunning else { return }
            receivedAnyBuffer = true
            guard let resampler, let converted = resampler.convert(buffer),
                  let pcm = PCM16.data(from: converted), !pcm.isEmpty else { return }
            computedLevel = Self.rmsLevel(of: pcm)
            pendingPCM.append(pcm)
            let chunkSize = LiveMicController.chunkBytes
            var offset = pendingPCM.startIndex
            while pendingPCM.endIndex - offset >= chunkSize {
                chunks.append(Data(pendingPCM[offset..<(offset + chunkSize)]))
                offset += chunkSize
            }
            if offset > pendingPCM.startIndex {
                pendingPCM = Data(pendingPCM[offset...])
            }
            if !chunks.isEmpty {
                chunksProduced &+= UInt64(chunks.count)
                if !loggedFirstChunk {
                    loggedFirstChunk = true
                    logFirstChunkInfo = (captureInputSampleRate, captureInputChannels)
                }
            }
            chunkCallback = onChunk
            levelCallback = onLevel
        }

        if let info = logFirstChunkInfo {
            log.info("live mic first chunk produced (input \(info.sampleRate, privacy: .public) Hz, ch \(info.channels, privacy: .public), chunk \(LiveMicController.chunkBytes, privacy: .public) B)")
        }

        if let levelCallback { levelCallback(computedLevel) }
        if let chunkCallback {
            for chunk in chunks { chunkCallback(chunk) }
        }
    }

    private static func rmsLevel(of pcm16LE: Data) -> Float {
        let count = pcm16LE.count / 2
        guard count > 0 else { return 0 }
        var sumSquares: Double = 0
        pcm16LE.withUnsafeBytes { raw in
            for i in 0..<count {
                let sample = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768.0
                sumSquares += sample * sample
            }
        }
        let rms = sqrt(sumSquares / Double(count))
        return Float(min(1.0, max(0.0, rms * 3.0)))
    }
}
