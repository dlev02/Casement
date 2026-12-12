import AVFAudio
import Foundation
import os
import VantageCore

/// Microphone capture for dictation: one `AVAudioEngine` input tap, converted on the audio thread
/// into the formats the consumers want: the on-device analyzer's format, 16 kHz mono PCM16 for
/// the Mac, and a 0–1 level for the meter.
///
/// Everything here runs on the tap's real-time thread or `lifecycleQueue`, so the class is
/// nonisolated and hands results out through `@Sendable` callbacks. On iOS/iPadOS (and macOS),
/// hardware route changes (such as AirPods switching between A2DP 48 kHz and HFP 24 kHz, or
/// bouncing to an iPhone) stop `AVAudioEngine` and invalidate the tap format; this automatically
/// rebuilds the engine and resamplers for the new route, and recovers if a Bluetooth route stalls
/// with zero tap callbacks.
nonisolated final class MicrophoneCapture: @unchecked Sendable {
    enum CaptureError: LocalizedError {
        case noInput
        case converterUnavailable
        case noAudio

        var errorDescription: String? {
            switch self {
            case .noInput: "This \(LocalDevice.noun) has no microphone input available."
            case .converterUnavailable: "Casement couldn't read the microphone's audio format."
            case .noAudio: "No audio came from the microphone. Try again."
            }
        }
    }

    /// 16 kHz mono PCM16: MacWhisper's input rate and the Speech models' native format.
    static var uplinkFormat: AVAudioFormat { PCM16.format }
    /// A healthy tap delivers its first buffer within ~100 ms; if nothing arrives in this long,
    /// the audio route stalled (e.g. Bluetooth HFP mid-handoff) and needs a restart.
    private static let tapWatchdogDelay: DispatchTimeInterval = .milliseconds(1_500)

    private let log = Log(.dictation)
    /// Serializes engine start, reconfiguration, watchdog recovery, and stop. Never entered while
    /// holding `lock` (and `engine.stop()` / `removeTap` never run under `lock`).
    private let lifecycleQueue = DispatchQueue(label: "vantage.dictation.mic", qos: .userInitiated)
    private let analyzerFormat: AVAudioFormat?
    private let wantsUplink: Bool
    private let onAnalyzerBuffer: @Sendable (AVAudioPCMBuffer) -> Void
    private let onUplink: @Sendable (Data) -> Void
    private let onLevel: @Sendable (Float) -> Void
    private let onFailure: @Sendable (any Error) -> Void

    /// Guards only what the real-time audio tap touches: resamplers and running/muted/tap flags.
    private let lock = NSLock()
    private var analyzerResampler: AudioResampler?
    private var uplinkResampler: AudioResampler?
    private var isRunning = false
    /// Paused: the engine keeps running so Resume is instant, but its audio goes nowhere.
    private var isMuted = false
    private var receivedTap = false
    private var tapSinceCheck = false
    private var loggedTapSize = false

    // Owned exclusively by `lifecycleQueue`.
    private var engine: AVAudioEngine?
    private var configObserver: (any NSObjectProtocol)?
    private var sessionObservers: [any NSObjectProtocol] = []
    private var restartWork: DispatchWorkItem?
    private var watchdogWork: DispatchWorkItem?
    private var activeSampleRate: Double = 0
    private var activeInputPort = ""
    private var stallRestarts = 0
    private var configRetries = 0
    private var overrodePreferredInput = false
    private var interrupted = false

    init(analyzerFormat: AVAudioFormat?, wantsUplink: Bool,
         onAnalyzerBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
         onUplink: @escaping @Sendable (Data) -> Void,
         onLevel: @escaping @Sendable (Float) -> Void,
         onFailure: @escaping @Sendable (any Error) -> Void = { _ in }) {
        self.analyzerFormat = analyzerFormat
        self.wantsUplink = wantsUplink
        self.onAnalyzerBuffer = onAnalyzerBuffer
        self.onUplink = onUplink
        self.onLevel = onLevel
        self.onFailure = onFailure
    }

    /// Activates a record-capable audio session and starts the tap.
    func start() throws {
        try lifecycleQueue.sync {
            #if !os(macOS) // macOS has no audio session; the engine talks to the device directly
            let session = AVAudioSession.sharedInstance()
            // playAndRecord (not record) so a later Mac-audio stream can share the session; other
            // apps' audio ducks while the mic is live.
            try session.setCategory(.playAndRecord, mode: .default, options: [.duckOthers, .defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
            #endif

            do {
                try startEngine(reason: nil)
                #if !os(macOS)
                observeSessionNotifications()
                #endif
            } catch {
                tearDownEngineAndObservers()
                lock.withLock { isRunning = false }
                #if !os(macOS)
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                #endif
                throw error
            }
        }
    }

    /// Stops the tap, then hands out what the resamplers still hold (the last ~30 ms), so the
    /// callbacks have delivered every captured sample by the time this returns.
    func stop() {
        let wasRunning = lock.withLock {
            defer { isRunning = false }
            return isRunning
        }
        guard wasRunning else { return }
        let resetPreferredInput = lifecycleQueue.sync {
            tearDownEngineAndObservers()
            defer { overrodePreferredInput = false }
            return overrodePreferredInput
        }
        // Any tap callback in flight finished before `removeTap` returned, and any later one sees
        // `isRunning == false`, so draining the resamplers now is exclusive.
        lock.withLock {
            drainResamplersLocked()
            analyzerResampler = nil
            uplinkResampler = nil
        }
        #if !os(macOS)
        let session = AVAudioSession.sharedInstance()
        if resetPreferredInput { try? session.setPreferredInput(nil) }
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    /// Drops the microphone's audio (and its level) until unmuted, leaving the engine and the
    /// audio session as they are.
    func setMuted(_ muted: Bool) {
        lock.withLock {
            isMuted = muted
            tapSinceCheck = false
        }
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            if muted {
                self.cancelWatchdog()
            } else if self.lock.withLock({ self.isRunning }), !self.interrupted {
                self.armTapWatchdog()
            }
        }
    }

    // MARK: Engine lifecycle (`lifecycleQueue`)

    private func startEngine(reason: String?) throws {
        let newEngine = AVAudioEngine()
        let input = newEngine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else { throw CaptureError.noInput }

        var newAnalyzerResampler: AudioResampler?
        if let analyzerFormat {
            guard let resampler = AudioResampler(from: inputFormat, to: analyzerFormat) else { throw CaptureError.converterUnavailable }
            newAnalyzerResampler = resampler
        }
        var newUplinkResampler: AudioResampler?
        if wantsUplink {
            guard let resampler = AudioResampler(from: inputFormat, to: Self.uplinkFormat) else { throw CaptureError.converterUnavailable }
            newUplinkResampler = resampler
        }

        // Observe configuration changes before `engine.start()` so a Bluetooth route transition
        // settling during startup is never missed.
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: newEngine, queue: nil) { [weak self] _ in
            self?.lifecycleQueue.async { [weak self] in
                guard let self, self.engine === newEngine, !self.interrupted,
                      self.lock.withLock({ self.isRunning }) else { return }
                self.log.info("microphone engine configuration changed; scheduling restart")
                self.scheduleRestart(reason: "configuration change", delay: .milliseconds(100))
            }
        }

        input.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        lock.withLock {
            analyzerResampler = newAnalyzerResampler
            uplinkResampler = newUplinkResampler
            receivedTap = false
            tapSinceCheck = false
            loggedTapSize = false
            isRunning = true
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

        configObserver = observer
        engine = newEngine
        activeSampleRate = inputFormat.sampleRate

        #if !os(macOS)
        let session = AVAudioSession.sharedInstance()
        let port = session.currentRoute.inputs.first?.portType.rawValue ?? "none"
        activeInputPort = port
        if let reason {
            log.info("microphone restarted (\(reason, privacy: .public)) at \(inputFormat.sampleRate, privacy: .public) Hz (session \(session.sampleRate, privacy: .public) Hz, route \(port, privacy: .public))")
        } else {
            log.info("microphone started at \(inputFormat.sampleRate, privacy: .public) Hz (session \(session.sampleRate, privacy: .public) Hz, route \(port, privacy: .public))")
        }
        #else
        if let reason {
            log.info("microphone restarted (\(reason, privacy: .public)) at \(inputFormat.sampleRate, privacy: .public) Hz")
        } else {
            log.info("microphone started at \(inputFormat.sampleRate, privacy: .public) Hz")
        }
        #endif

        if !lock.withLock({ isMuted }) { armTapWatchdog() }
    }

    #if !os(macOS)
    private func observeSessionNotifications() {
        guard sessionObservers.isEmpty else { return }
        let center = NotificationCenter.default
        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            self?.lifecycleQueue.async { [weak self] in
                self?.handleRouteChange(reason)
            }
        })
        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            guard type == .began else { return }
            self?.lifecycleQueue.async { [weak self] in
                guard let self else { return }
                self.interrupted = true
                self.restartWork?.cancel()
                self.restartWork = nil
                self.cancelWatchdog()
            }
        })
    }

    private func handleRouteChange(_ reason: AVAudioSession.RouteChangeReason?) {
        guard !interrupted, lock.withLock({ isRunning }) else { return }
        let session = AVAudioSession.sharedInstance()
        let port = session.currentRoute.inputs.first?.portType.rawValue ?? "none"
        let rate = session.sampleRate
        let engineRunning = engine?.isRunning ?? false
        log.info("microphone route changed (reason \(reason?.rawValue ?? 0, privacy: .public)): \(port, privacy: .public), session \(rate, privacy: .public) Hz, engine running \(engineRunning, privacy: .public)")
        if !engineRunning || port != activeInputPort || rate != activeSampleRate {
            scheduleRestart(reason: "route change to \(port)", delay: .milliseconds(100))
        }
    }
    #endif

    private func scheduleRestart(reason: String, delay: DispatchTimeInterval) {
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.restartEngine(reason: reason)
        }
        restartWork = work
        lifecycleQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func restartEngine(reason: String) {
        restartWork = nil
        cancelWatchdog()
        guard !interrupted, lock.withLock({ isRunning }) else { return }
        tearDownEngineOnly()
        // Flush any tail from the previous route's resamplers before building new ones.
        lock.withLock {
            guard isRunning else { return }
            drainResamplersLocked()
            analyzerResampler = nil
            uplinkResampler = nil
        }
        guard !interrupted, lock.withLock({ isRunning }) else { return }
        do {
            try startEngine(reason: reason)
            configRetries = 0
        } catch {
            if configRetries < 2 {
                configRetries += 1
                log.info("microphone restart failed (\(error.localizedDescription, privacy: .public)); retrying (\(self.configRetries, privacy: .public))")
                scheduleRestart(reason: "retry after \(reason)", delay: .milliseconds(300))
            } else {
                log.error("microphone couldn't recover (\(reason, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                failCapture(error)
            }
        }
    }

    private func armTapWatchdog() {
        cancelWatchdog()
        let work = DispatchWorkItem { [weak self] in
            self?.handleTapWatchdog()
        }
        watchdogWork = work
        lifecycleQueue.asyncAfter(deadline: .now() + Self.tapWatchdogDelay, execute: work)
    }

    private func cancelWatchdog() {
        watchdogWork?.cancel()
        watchdogWork = nil
    }

    private func handleTapWatchdog() {
        watchdogWork = nil
        let (running, muted, gotTap, started) = lock.withLock {
            defer { tapSinceCheck = false }
            return (isRunning, isMuted, tapSinceCheck, receivedTap)
        }
        guard running, !muted, !interrupted else { return }
        // The engine can keep reporting "running" after buffers stop. Check delivery, not
        // volume: even a silent room produces buffers. Never splice a lost stretch into Send.
        if gotTap {
            armTapWatchdog()
            return
        }
        if started {
            log.error("microphone stopped delivering audio while recording")
            failCapture(CaptureError.noAudio)
            return
        }

        #if !os(macOS)
        let session = AVAudioSession.sharedInstance()
        let portType = session.currentRoute.inputs.first?.portType
        let port = portType?.rawValue ?? "none"
        let rate = session.sampleRate
        log.info("microphone tap silent after 1.5 s (engine running \(self.engine?.isRunning ?? false, privacy: .public), route \(port, privacy: .public), session \(rate, privacy: .public) Hz)")
        #else
        log.info("microphone tap silent after 1.5 s (engine running \(self.engine?.isRunning ?? false, privacy: .public))")
        #endif

        stallRestarts += 1
        if stallRestarts == 1 {
            restartEngine(reason: "no audio after start")
            return
        }
        #if !os(macOS)
        if stallRestarts == 2, portType == .bluetoothHFP,
           let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            do {
                try session.setPreferredInput(builtIn)
                overrodePreferredInput = true
                log.info("Bluetooth microphone delivered no audio; switching to built-in microphone")
                restartEngine(reason: "built-in mic fallback")
                return
            } catch {
                log.error("couldn't switch to built-in microphone: \(error.localizedDescription, privacy: .public)")
            }
        }
        #endif
        log.error("microphone delivered no audio after restart; giving up")
        failCapture(CaptureError.noAudio)
    }

    private func failCapture(_ error: any Error) {
        let wasRunning = lock.withLock {
            defer { isRunning = false }
            return isRunning
        }
        let resetPreferredInput = overrodePreferredInput
        overrodePreferredInput = false
        tearDownEngineAndObservers()
        lock.withLock {
            drainResamplersLocked()
            analyzerResampler = nil
            uplinkResampler = nil
        }
        #if !os(macOS)
        if wasRunning {
            let session = AVAudioSession.sharedInstance()
            if resetPreferredInput { try? session.setPreferredInput(nil) }
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
        guard wasRunning else { return }
        onFailure(error)
    }

    private func tearDownEngineOnly() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
    }

    private func tearDownEngineAndObservers() {
        restartWork?.cancel()
        restartWork = nil
        cancelWatchdog()
        sessionObservers.forEach(NotificationCenter.default.removeObserver)
        sessionObservers.removeAll()
        tearDownEngineOnly()
    }

    private func drainResamplersLocked() {
        if let tail = analyzerResampler?.finish() { onAnalyzerBuffer(tail) }
        if let tail = uplinkResampler?.finish(), let data = PCM16.data(from: tail) { onUplink(data) }
    }

    // MARK: Audio thread

    private func process(_ buffer: AVAudioPCMBuffer) {
        var firstTap = false
        lock.lock()
        defer { lock.unlock() }
        guard isRunning, !isMuted, buffer.frameLength > 0 else { return }
        tapSinceCheck = true
        if !receivedTap {
            receivedTap = true
            firstTap = true
        }
        if !loggedTapSize {
            // What a stop can lose at most: the tap buffer that was still filling.
            loggedTapSize = true
            log.info("microphone tap delivers \(buffer.frameLength, privacy: .public) frames per buffer")
        }
        if firstTap {
            lifecycleQueue.async { [weak self] in
                self?.stallRestarts = 0
            }
        }
        onLevel(Self.level(of: buffer))
        if let converted = analyzerResampler?.convert(buffer) {
            onAnalyzerBuffer(converted)
        }
        if let converted = uplinkResampler?.convert(buffer), let data = PCM16.data(from: converted) {
            onUplink(data)
        }
    }

    /// RMS of the first channel mapped from −55…−15 dBFS onto 0…1: speech near the device sits
    /// around −35…−20 dBFS, so it fills most of the meter, and only shouting clips it.
    private static func level(of buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for index in 0..<Int(buffer.frameLength) { sum += samples[index] * samples[index] }
        let rms = (sum / Float(buffer.frameLength)).squareRoot()
        let decibels = 20 * log10(max(rms, 0.000_01))
        return min(1, max(0, (decibels + 55) / 40))
    }
}
