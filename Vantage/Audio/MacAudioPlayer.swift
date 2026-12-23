import AVFAudio
import Foundation
import Observation
import Synchronization
import VantageCore
import os

/// Plays the Mac's audio: Opus packets from the session are decoded on a queue of their own into
/// `AudioJitterBuffer`, and an `AVAudioEngine` source node pulls from it on the render thread.
///
/// Audio session: coordinated through `AudioSessionCoordinator` (`.playback` with `.mixWithOthers`
/// while playing, shared with Picture in Picture so stopping Mac audio never deactivates PiP).
/// Dictation owns `.playAndRecord` while it listens: `DictationController` reports the microphone
/// opening before it switches categories, output stops (the iPad's speaker would otherwise feed the
/// Mac's sound into the transcript), and once the microphone releases its claim this takes it back.
///
/// macOS has no audio session: the engine plays straight to the output device, and an output
/// device change arrives as `AVAudioEngineConfigurationChange` (the engine stops; this restarts
/// it). Output still pauses while dictation's microphone is open, so the speakers don't feed the
/// Mac's sound into the transcript.
@MainActor
@Observable
final class MacAudioPlayer {
    enum Status: Equatable {
        case off
        /// Asked for; waiting for the host's `audioConfig`.
        case starting
        case playing
        /// Dictation has the audio session.
        case paused
        /// The host (or this device) can't play audio right now; the text says why.
        case unavailable(String)
    }

    private(set) var status: Status = .off

    private let log = Log(.audio)
    @ObservationIgnored private let pipeline = MacAudioPipeline()
    @ObservationIgnored private let setup = AudioOutputSetup()
    @ObservationIgnored private var engine: AVAudioEngine?
    /// A start is running on `setup` and hasn't come back yet.
    @ObservationIgnored private var isStartingOutput = false
    /// Bumped by every start and every stop, so a start that comes back after a stop is ignored.
    @ObservationIgnored private var outputAttempt = 0
    #if DEBUG && targetEnvironment(simulator)
    /// Some simulators can't reach an audio device at all (CoreAudio: "there is no system
    /// object"); this pulls from the buffer on a timer instead, so the rest of the path can
    /// still be tested there.
    @ObservationIgnored private var nullOutput: NullAudioOutput?
    #endif
    private var isOutputRunning: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if nullOutput != nil { return true }
        #endif
        return engine != nil
    }
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored private var loggedInitialStats = false
    @ObservationIgnored private var statsUnhealthy = false
    @ObservationIgnored private var lastStatsLogAt: ContinuousClock.Instant?
    @ObservationIgnored private var lastStatsCounters: StatsCounters?
    @ObservationIgnored private var wanted = false

    private struct StatsCounters: Equatable {
        let underruns: Int
        let idleGaps: Int
        let drops: Int
        let duplicates: Int
        let skips: Int
        let startTrims: Int
        let overflows: Int
    }
    @ObservationIgnored private let wantedMirror = Atomic<Bool>(false)
    @ObservationIgnored private var microphoneActive = false
    @ObservationIgnored private var liveMicActive = false
    @ObservationIgnored private var pipPaused = false
    @ObservationIgnored private var interrupted = false

    var stats: AudioJitterBuffer.Stats { pipeline.buffer.stats }

    init() {}

    // MARK: Control

    /// The user turned Mac audio on or off (or the session connected with it on). Off stops
    /// output and releases the audio session.
    func setWanted(_ on: Bool) {
        guard on != wanted else { return }
        wanted = on
        wantedMirror.store(on, ordering: .releasing)
        if on {
            status = .starting
            resetStatsLogState()
            observeSession()
            startStatsLog()
        } else {
            pipPaused = false
            stopOutput()
            pipeline.stop()
            stopObserving()
            statsTask?.cancel()
            statsTask = nil
            resetStatsLogState()
            status = .off
        }
    }

    /// The connection dropped or the app went to the background: the host's stream is gone, and
    /// the next connection starts a new one (with a new `audioConfig`).
    func connectionLost() {
        stopOutput()
        pipeline.stop()
        resetStatsLogState()
        if wanted { status = .starting }
    }

    /// Called by `DictationController` right before the microphone takes the audio session and
    /// right after it has given it back.
    func setMicrophoneActive(_ active: Bool) {
        guard active != microphoneActive else { return }
        microphoneActive = active
        if active {
            if isOutputRunning || isStartingOutput {
                stopOutput(releaseSession: false) // the microphone is about to reconfigure it
                status = .paused
            }
            setup.finishPending() // nothing of ours may change the session once the microphone has it
        } else if status == .paused && !liveMicActive && !pipPaused {
            startOutput()
        }
    }

    /// Pauses or resumes audio output for Picture in Picture playback controls without
    /// deactivating the shared audio session claim.
    func setPlaybackPaused(_ paused: Bool) {
        guard paused != pipPaused else { return }
        pipPaused = paused
        if paused {
            if isOutputRunning || isStartingOutput {
                stopOutput(releaseSession: false)
                if wanted { status = .paused }
            }
        } else if wanted, !microphoneActive, !interrupted, !isOutputRunning, !isStartingOutput, pipeline.isConfigured {
            startOutput()
        }
    }

    /// Coordinates with Live Mic duplex `.playAndRecord` (`.voiceChat`) mode. Unlike dictation,
    /// Mac audio can remain playing alongside Live Mic; we wait for any in-flight output setup
    /// before Live Mic reconfigures the session so the two never race or leave the session wedged.
    func setLiveMicActive(_ active: Bool) {
        guard active != liveMicActive else { return }
        liveMicActive = active
        if active {
            setup.finishPending()
            pipeline.buffer.reset()
        } else if wanted, !microphoneActive, !isOutputRunning, !isStartingOutput, pipeline.isConfigured {
            startOutput()
        }
    }

    /// Thread-safe fast-path entry point invoked directly on the transport receive queue.
    /// Steady-state `.audioPacket` messages decode straight on `MacAudioPipeline` with zero
    /// `@MainActor` hops; `.audioConfig` configures the decoder inline (preserving FIFO order
    /// before following packets) and dispatches output setup to `@MainActor`.
    nonisolated func consumeFastPath(_ message: Message) {
        switch message {
        case .audioPacket(let packet):
            guard wantedMirror.load(ordering: .acquiring) else { return }
            pipeline.enqueue(packet)
        case .audioConfig(let config):
            let generation = pipeline.currentGeneration
            guard wantedMirror.load(ordering: .acquiring) else { return }
            if config.unavailable != nil {
                Task { @MainActor [weak self] in
                    guard let self, self.pipeline.currentGeneration == generation else { return }
                    self.handle(.audioConfig(config))
                }
                return
            }
            pipeline.configureAsync(config, generation: generation) { [weak self] configured in
                Task { @MainActor [weak self] in
                    self?.finishFastPathAudioConfig(config, configured: configured, generation: generation)
                }
            }
        default:
            break
        }
    }

    private func finishFastPathAudioConfig(_ config: AudioConfig, configured: Bool, generation: UInt64) {
        guard wanted, pipeline.currentGeneration == generation else { return }
        guard configured else {
            stopOutput()
            status = .unavailable("This version of Casement can't play the computer's audio (\(config.codec)). Update Casement.")
            return
        }
        log.info("Mac audio: \(config.codec, privacy: .public) \(config.sampleRate, privacy: .public) Hz, \(config.channels, privacy: .public) ch, \(config.framesPerPacket, privacy: .public) frames/packet, \(config.bitrate / 1000, privacy: .public) kbps")
        if microphoneActive { status = .paused } else { startOutput() }
    }

    /// `audioConfig` and `audioPacket` from `ClientSession.onAudio`.
    func handle(_ message: Message) {
        switch message {
        case .audioConfig(let config):
            guard wanted else { return }
            if let reason = config.unavailable {
                log.info("Mac audio unavailable: \(reason, privacy: .public)")
                stopOutput()
                pipeline.stop()
                status = .unavailable(reason)
                return
            }
            guard pipeline.configure(config) else {
                stopOutput()
                status = .unavailable("This version of Casement can't play the computer's audio (\(config.codec)). Update Casement.")
                return
            }
            log.info("Mac audio: \(config.codec, privacy: .public) \(config.sampleRate, privacy: .public) Hz, \(config.channels, privacy: .public) ch, \(config.framesPerPacket, privacy: .public) frames/packet, \(config.bitrate / 1000, privacy: .public) kbps")
            if microphoneActive { status = .paused } else { startOutput() }
        case .audioPacket(let packet):
            pipeline.enqueue(packet, playing: isOutputRunning)
        default:
            break
        }
    }

    // MARK: Output

    /// Activating the audio session and starting the engine take 100–200 ms, so they run on
    /// `setup`'s queue rather than here. Every message reaches the player through the main
    /// actor, and while a start held it up the Mac's first audio queued behind it, then landed
    /// in one burst just after playback began and had to be cut back: a skip you could hear, and
    /// the session's picture froze meanwhile. Packets that arrive before the engine runs are
    /// decoded but not buffered, so buffering starts with audio arriving as it plays.
    private func startOutput() {
        guard wanted, !microphoneActive, !pipPaused, !interrupted, !isOutputRunning, !isStartingOutput, pipeline.isConfigured else { return }
        isStartingOutput = true
        outputAttempt += 1
        let attempt = outputAttempt
        let requested = DispatchTime.now().uptimeNanoseconds
        setup.start(buffer: pipeline.buffer) { [weak self] in
            Task { @MainActor in self?.outputStarted(attempt, requested: requested) }
        }
    }

    private func outputStarted(_ attempt: Int, requested: UInt64) {
        // A stop since then has already taken (and undone) this start.
        guard attempt == outputAttempt, isStartingOutput, let result = setup.take() else { return }
        isStartingOutput = false
        let milliseconds = (DispatchTime.now().uptimeNanoseconds - requested) / 1_000_000
        switch result {
        case .running(let engine, let details):
            self.engine = engine
            pipeline.setOutputRunning(true)
            status = .playing
            log.info("Mac audio playing: \(details, privacy: .public), started in \(milliseconds, privacy: .public) ms")
        case .failed(let step, let error):
            log.error("Mac audio couldn't start (\(step, privacy: .public)): \(error)")
            #if DEBUG && targetEnvironment(simulator)
            log.info("Mac audio: no audio device in this simulator; playing into a null output")
            pipeline.buffer.reset()
            nullOutput = NullAudioOutput(buffer: pipeline.buffer)
            pipeline.setOutputRunning(true)
            status = .playing
            #else
            status = .unavailable("This \(LocalDevice.noun) couldn't start playing the computer's sound.")
            #endif
        }
    }

    private func stopOutput(releaseSession: Bool = true) {
        pipeline.setOutputRunning(false)
        #if DEBUG && targetEnvironment(simulator)
        nullOutput?.stop()
        nullOutput = nil
        #endif
        var running = engine
        engine = nil
        if isStartingOutput {
            // Let the start finish rather than have it change the session after this (the
            // microphone may be about to take it), then undo it.
            isStartingOutput = false
            outputAttempt += 1
            setup.finishPending()
            if case .running(let started, _)? = setup.take() { running = started }
        }
        guard let running else {
            if releaseSession { setup.deactivateSession() }
            return
        }
        running.stop()
        pipeline.buffer.reset()
        if releaseSession { setup.deactivateSession() }
    }

    // MARK: Session events

    private func observeSession() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        #if !os(macOS)
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            MainActor.assumeIsolated { self?.handleInterruption(began: type == .began, shouldResume: options.contains(.shouldResume)) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            MainActor.assumeIsolated { self?.handleRouteChange(reason) }
        })
        #endif
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
            let changed = note.object as? AVAudioEngine
            MainActor.assumeIsolated {
                guard let self, let engine = self.engine, changed === engine else { return }
                // The hardware format changed under the engine (a new route or, on the Mac, a
                // new output device); it has stopped.
                self.log.info("Mac audio: engine configuration changed; restarting")
                self.stopOutput(releaseSession: false)
                self.startOutput()
            }
        })
    }

    private func stopObserving() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    #if !os(macOS)
    private func handleInterruption(began: Bool, shouldResume: Bool) {
        // Dictation's own session changes aren't interruptions of ours to handle.
        guard !microphoneActive else { return }
        if began {
            interrupted = true
            log.info("Mac audio interrupted")
            stopOutput(releaseSession: false)
            if wanted, pipeline.isConfigured { status = .paused }
        } else {
            interrupted = false
            log.info("Mac audio interruption ended (resume: \(shouldResume, privacy: .public))")
            if shouldResume, status == .paused { startOutput() }
        }
    }

    private func handleRouteChange(_ reason: AVAudioSession.RouteChangeReason?) {
        guard engine != nil else { return }
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .override, .routeConfigurationChange:
            // AirPods in or out: the new route has its own latency, so rebuild the cushion.
            log.info("Mac audio: route changed to \(AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType.rawValue ?? "none", privacy: .public); resetting the jitter buffer")
            resetStatsLogState()
            pipeline.buffer.reset()
        default:
            break
        }
    }
    #endif

    // MARK: Stats

    private func startStatsLog() {
        statsTask?.cancel()
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard let self, self.isOutputRunning else { continue }
                self.logStats()
            }
        }
    }

    private func resetStatsLogState() {
        loggedInitialStats = false
        statsUnhealthy = false
        lastStatsLogAt = nil
        lastStatsCounters = nil
    }

    private func logStats() {
        let stats = pipeline.buffer.stats
        let transit = pipeline.transitSnapshot()
        let counters = StatsCounters(
            underruns: stats.underruns,
            idleGaps: stats.idleGaps,
            drops: stats.drops,
            duplicates: stats.duplicates,
            skips: stats.skips,
            startTrims: stats.startTrims,
            overflows: stats.overflows
        )
        let depthMs = stats.milliseconds(stats.depthFrames)
        let targetMs = stats.milliseconds(stats.targetFrames)
        let degraded = transit.jitterP95Ms >= 15.0
            || (targetMs > 0 && (depthMs > targetMs * 1.6 || depthMs < targetMs * 0.4))
        let countersChanged = lastStatsCounters.map { $0 != counters } ?? false
        let now = ContinuousClock.now
        let isInitial = !loggedInitialStats
        let recovered = statsUnhealthy && !degraded && !countersChanged
        let reminderDue = degraded && (lastStatsLogAt.map { now - $0 >= .seconds(60) } ?? true)
        guard isInitial || countersChanged || (degraded && !statsUnhealthy) || recovered || reminderDue else { return }

        loggedInitialStats = true
        statsUnhealthy = degraded
        lastStatsCounters = counters
        lastStatsLogAt = now

        let state: String = isInitial ? "initial" : recovered ? "recovered" : degraded || countersChanged ? "change" : "reminder"
        let outputMs = AudioOutputSetup.outputLatency(of: engine) * 1000
        log.info("Mac audio stats (\(state, privacy: .public)): packets \(transit.packets, privacy: .public), depth \(Int(depthMs), privacy: .public) ms (smoothed \(Int(stats.milliseconds(stats.smoothedDepthFrames)), privacy: .public)), target \(Int(targetMs), privacy: .public) ms, underruns \(stats.underruns, privacy: .public), idle gaps \(stats.idleGaps, privacy: .public), drops \(stats.drops, privacy: .public), repeats \(stats.duplicates, privacy: .public), skips \(stats.skips, privacy: .public), start trims \(stats.startTrims, privacy: .public), overflows \(stats.overflows, privacy: .public), frames in/out \(stats.framesPushed, privacy: .public)/\(stats.framesPlayed, privacy: .public), arrival jitter p95 \(String(format: "%.1f", transit.jitterP95Ms), privacy: .public) ms, output \(Int(outputMs), privacy: .public) ms")
        #if DEBUG
        // Host and client share a clock only on loopback (the simulator on the host's Mac).
        log.info("Mac audio transit (loopback clock): p50 \(String(format: "%.1f", transit.p50Ms), privacy: .public) ms, p95 \(String(format: "%.1f", transit.p95Ms), privacy: .public) ms; capture → speaker ≈ \(Int(transit.p50Ms + depthMs + outputMs), privacy: .public) ms")
        #endif
    }
}

/// `MacAudioPlayer`'s audio session and engine work, off the main actor on a serial queue of its
/// own: activating (or deactivating) the session and starting the engine block for 100–200 ms.
/// A start's result waits here until the player takes it. Safe to call from any thread.
nonisolated final class AudioOutputSetup: @unchecked Sendable {
    enum Result {
        /// Running; `details` describes the IO buffer, latency and route for the log.
        case running(AVAudioEngine, details: String)
        case failed(step: String, error: any Error)
    }

    private let queue = DispatchQueue(label: "vantage.audio.output", qos: .userInitiated)
    private let lock = NSLock()
    private var result: Result? // guarded by `lock`

    /// Starts on the queue and calls `completion` there once the result is ready to take.
    func start(buffer: AudioJitterBuffer, completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            let outcome = Self.run(buffer: buffer)
            lock.withLock { result = outcome }
            completion()
        }
    }

    /// The finished start's result, once.
    func take() -> Result? {
        lock.withLock {
            defer { result = nil }
            return result
        }
    }

    /// Waits for a start or deactivation in progress to finish.
    func finishPending() {
        queue.sync {}
    }

    /// Releases the playback audio-session claim through `AudioSessionCoordinator` after anything
    /// already queued. Nothing to do on the Mac.
    func deactivateSession() {
        #if !os(macOS)
        queue.async {
            AudioSessionCoordinator.shared.setClaim(.macAudioPlayback, active: false)
        }
        #endif
    }

    /// Seconds from the engine's output to the speaker: the session's output latency plus its IO
    /// buffer on iOS; the output node's presentation latency (device, safety offset and buffer)
    /// on the Mac.
    static func outputLatency(of engine: AVAudioEngine?) -> Double {
        #if os(macOS)
        return engine?.outputNode.presentationLatency ?? 0
        #else
        let session = AVAudioSession.sharedInstance()
        return session.outputLatency + session.ioBufferDuration
        #endif
    }

    private static func run(buffer: AudioJitterBuffer) -> Result {
        var step = "session"
        var engine: AVAudioEngine?
        do {
            #if !os(macOS)
            let session = AVAudioSession.sharedInstance()
            try AudioSessionCoordinator.shared.setClaimSync(.macAudioPlayback, active: true, forceActivate: true)
            #endif
            step = "engine"
            let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
            let started = AVAudioEngine()
            engine = started
            let node = makeSourceNode(buffer: buffer, format: format)
            started.attach(node)
            started.connect(node, to: started.mainMixerNode, format: format)
            started.prepare()
            buffer.reset()
            step = "start"
            try started.start()
            #if os(macOS)
            let details = "output latency \(Int(outputLatency(of: started) * 1000)) ms, \(Int(started.outputNode.outputFormat(forBus: 0).sampleRate)) Hz device"
            #else
            let details = "IO buffer \(Int(session.ioBufferDuration * 1000)) ms, output latency \(Int(session.outputLatency * 1000)) ms, route \(session.currentRoute.outputs.first?.portType.rawValue ?? "none")"
            #endif
            return .running(started, details: details)
        } catch {
            engine?.stop()
            return .failed(step: step, error: error)
        }
    }

    /// Renders on the audio thread.
    private static func makeSourceNode(buffer: AudioJitterBuffer, format: AVAudioFormat) -> AVAudioSourceNode {
        AVAudioSourceNode(format: format) { isSilence, _, frameCount, outputData in
            let list = UnsafeMutableAudioBufferListPointer(outputData)
            guard list.count >= 2,
                  let left = list[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = list[1].mData?.assumingMemoryBound(to: Float.self) else {
                isSilence.pointee = true
                return noErr
            }
            buffer.render(left: left, right: right, frames: Int(frameCount))
            return noErr
        }
    }
}

/// The decode side of `MacAudioPlayer`: its own serial queue, the Opus decoder, and the jitter
/// buffer's producer end. Safe to call from any thread.
nonisolated final class MacAudioPipeline: @unchecked Sendable {
    struct Transit: Sendable {
        var packets = 0
        var p50Ms = 0.0
        var p95Ms = 0.0
        /// p95 minus the fastest packet: how uneven arrivals are, whatever the clocks.
        var jitterP95Ms = 0.0
    }

    /// Fixed-capacity O(1) ring buffer of packet transit times, replacing `Array.removeFirst` and
    /// allowing lock-free-of-decode-queue stats snapshots without `queue.sync` on `@MainActor`.
    private struct TransitRing: Sendable {
        static let capacity = 1_000
        var samples = [Double](repeating: 0, count: capacity)
        var writeIndex = 0
        var count = 0
        var packets = 0

        mutating func record(_ ms: Double) {
            packets += 1
            samples[writeIndex] = ms
            writeIndex += 1
            if writeIndex == Self.capacity { writeIndex = 0 }
            if count < Self.capacity { count += 1 }
        }
    }

    let buffer = AudioJitterBuffer()
    private let queue = DispatchQueue(label: "vantage.audio.decode", qos: .userInteractive)
    // Queue-confined.
    private var decoder: OpusDecoder?
    private var channels = 2
    private var lastSequence: UInt64?
    private let transitRing = Mutex(TransitRing())
    private let configured = Atomic(false)
    private let outputRunning = Atomic(false)
    private let generation = Atomic<UInt64>(0)

    var isConfigured: Bool { configured.load(ordering: .acquiring) }
    var currentGeneration: UInt64 { generation.load(ordering: .acquiring) }

    func setOutputRunning(_ running: Bool) {
        outputRunning.store(running, ordering: .releasing)
    }

    /// Nil-safe: returns false for a format this build can't decode.
    func configure(_ config: AudioConfig) -> Bool {
        guard let decoder = OpusDecoder(config: config) else { return false }
        queue.sync {
            self.decoder = decoder
            channels = config.channels
            lastSequence = nil
        }
        configured.store(true, ordering: .releasing)
        return true
    }

    /// Non-blocking configuration for the transport fast path: constructs `OpusDecoder` directly
    /// on the serial decode queue ahead of any subsequent `enqueue` packets and reports whether
    /// the format is supported (skipping if `stop()` bumped `generation` meanwhile).
    func configureAsync(_ config: AudioConfig, generation expectedGeneration: UInt64,
                        completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard generation.load(ordering: .acquiring) == expectedGeneration else { return }
            let maybeDecoder = OpusDecoder(config: config)
            guard generation.load(ordering: .acquiring) == expectedGeneration else { return }
            guard let decoder = maybeDecoder else {
                configured.store(false, ordering: .releasing)
                completion(false)
                return
            }
            self.decoder = decoder
            self.channels = config.channels
            self.lastSequence = nil
            configured.store(true, ordering: .releasing)
            completion(true)
        }
    }

    func stop() {
        let stopGeneration = generation.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
        configured.store(false, ordering: .releasing)
        queue.async { [self] in
            guard generation.load(ordering: .acquiring) == stopGeneration else { return }
            self.decoder = nil
            self.lastSequence = nil
        }
    }

    /// Decodes on the queue using the live `outputRunning` flag (fast path).
    func enqueue(_ packet: AudioPacket) {
        enqueue(packet, playingOverride: nil)
    }

    /// Decodes on the queue. While output is stopped the packet is still decoded (keeping the
    /// decoder's state continuous) but not buffered.
    func enqueue(_ packet: AudioPacket, playing: Bool) {
        enqueue(packet, playingOverride: playing)
    }

    private func enqueue(_ packet: AudioPacket, playingOverride: Bool?) {
        let arrival = DispatchTime.now().uptimeNanoseconds
        queue.async { [self] in
            guard let decoder else { return }
            if let last = lastSequence, packet.sequence != last &+ 1 {
                decoder.reset() // a gap (shouldn't happen over TCP): don't blend unrelated audio
            }
            lastSequence = packet.sequence
            let transitMs = Double(Int64(bitPattern: arrival &- packet.captureNanos)) / 1e6
            transitRing.withLock { $0.record(transitMs) }
            let playing = playingOverride ?? outputRunning.load(ordering: .acquiring)
            guard let pcm = decoder.decode(packet.data), playing else { return }
            buffer.push(pcm, channels: channels, captureNanos: packet.captureNanos)
        }
    }

    func transitSnapshot() -> Transit {
        let (packets, samples): (Int, [Double]) = transitRing.withLock { ring in
            (ring.packets, ring.count > 0 ? Array(ring.samples[0..<ring.count]) : [])
        }
        guard !samples.isEmpty else { return Transit(packets: packets) }
        let sorted = samples.sorted()
        let p50 = sorted[sorted.count / 2], p95 = sorted[sorted.count * 95 / 100]
        return Transit(packets: packets, p50Ms: p50, p95Ms: p95, jitterP95Ms: p95 - sorted[0])
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Pulls 5 ms at a time from the jitter buffer on a timer, paced by the clock like a sound card.
nonisolated final class NullAudioOutput: @unchecked Sendable {
    private let timer: DispatchSourceTimer
    private let buffer: AudioJitterBuffer
    private let started = DispatchTime.now().uptimeNanoseconds
    private var pulled = 0
    private var left = [Float](repeating: 0, count: 240)
    private var right = [Float](repeating: 0, count: 240)

    init(buffer: AudioJitterBuffer) {
        self.buffer = buffer
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "vantage.audio.null", qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
    }

    func stop() { timer.cancel() }

    private func tick() {
        let due = Int((DispatchTime.now().uptimeNanoseconds - started) * 48 / 1_000_000)
        while due - pulled >= 240 {
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in buffer.render(left: l.baseAddress!, right: r.baseAddress!, frames: 240) }
            }
            pulled += 240
        }
    }
}
#endif
