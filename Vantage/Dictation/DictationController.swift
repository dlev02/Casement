import AVFAudio
import Foundation
import Observation
import Speech
#if canImport(UIKit)
import UIKit
#endif
import VantageCore
import os

/// One dictation at a time for a session: records the mic, transcribes on this device (Apple's
/// model as you speak, or the optional Parakeet download, which previews as you speak and writes
/// the final text once you stop) or streams the audio to the Mac (MacWhisper or the host's
/// built-in Parakeet), and holds the text for review until Send or Cancel. Listening can be
/// paused and picked up again: the clip and the transcript stay open.
///
/// The Mac path only ever runs when the host advertised a Mac engine (`DictationRoute.resolve`),
/// so an older host never sees `dictationControl` or `micAudio`. Transcript text is never
/// logged except as `.private`.
@MainActor
@Observable
final class DictationController {
    enum Phase: Equatable {
        case idle
        /// Permissions, model download (0–1 when known), or engine warm-up.
        case preparing(progress: Double?)
        case listening
        /// The microphone is closed, the clip and the transcript so far are kept, and Resume
        /// carries on where it stopped.
        case paused
        /// Recording is over; waiting for the Mac's transcript or this device's Parakeet.
        case transcribing
        case review
        /// The text went to the computer. The panel stays a few seconds with Undo (the session
        /// knows whether it can be taken back), then closes, or at once on other input.
        case sent(pressedReturn: Bool)
        case failed(Failure)
    }

    struct Failure: Equatable {
        var title: String
        var message: String
        /// Offer a button to this privacy setting (a permission was denied).
        var settings: PrivacySetting?

        var opensSettings: Bool { settings != nil }
    }

    /// The permission a failure's Open Settings button leads to.
    enum PrivacySetting: Equatable {
        case microphone
        case speechRecognition

        /// iOS has one page per app; the Mac's System Settings has one pane per permission.
        var url: URL? {
            #if os(macOS)
            let anchor = self == .microphone ? "Privacy_Microphone" : "Privacy_SpeechRecognition"
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
            #elseif canImport(UIKit)
            return URL(string: UIApplication.openSettingsURLString)
            #else
            return nil
            #endif
        }
    }

    /// What to do once listening stops and the final text is known.
    enum Completion: Equatable {
        case review
        case send(pressReturn: Bool)
    }

    private let log = Log(.dictation)

    private(set) var phase: Phase = .idle
    private(set) var route: DictationRoute = .iPad
    private(set) var transcript = DictationTranscript()
    /// Editable text in review.
    var text = ""
    private(set) var level: Float = 0
    /// When the stretch being recorded now began (nil while paused).
    private(set) var startedAt: Date?
    /// Time recorded before the last pause.
    private(set) var elapsedBeforePause: TimeInterval = 0
    /// The engine that produced the text under review (the Mac may fall back to Apple's).
    private(set) var resultEngine: DictationEngineID?
    /// A live transcript is on screen while a clip engine records: Apple's model on this device
    /// when it's allowed and installed, else this device's Parakeet (`LiveClipPreview`).
    private(set) var hasLivePreview = false
    /// What was last sent, shown dimmed while `.sent`.
    private(set) var sentText = ""
    /// How long the panel stays after Send; VoiceOver users get longer to reach Undo.
    var sentLinger: Duration = .seconds(5)
    private var sentTask: Task<Void, Never>?

    var isActive: Bool { phase != .idle }
    var isSent: Bool { if case .sent = phase { true } else { false } }
    var isListening: Bool { phase == .listening }
    var isPaused: Bool { phase == .paused }

    /// How long this dictation has recorded, not counting pauses.
    func elapsed(at date: Date) -> TimeInterval {
        elapsedBeforePause + (startedAt.map { max(0, date.timeIntervalSince($0)) } ?? 0)
    }

    /// Sends a protocol message to the host (dictation control and audio).
    var send: ((Message) -> Void)?
    /// The computer can transcribe (MacWhisper or Parakeet there), so On the Mac is a way forward
    /// when this device can't.
    var computerTranscribes: () -> Bool = { false }
    /// Types final text on the Mac through the normal text path, optionally pressing Return.
    var deliver: ((String, Bool) -> Void)?
    /// True right before the microphone takes the audio session (`.playAndRecord`), false right
    /// after it has released it, so Mac audio can step aside instead of fighting over the category.
    var onMicrophoneActive: ((Bool) -> Void)?
    /// Called immediately before dictation begins so mutually exclusive modes (Live Mic) stop.
    var onWillStart: (() -> Void)?
    /// This device's Parakeet, when its model is downloaded and switched on (Settings → Dictation).
    var onDeviceParakeet: () -> (any OnDeviceSpeechEngine)? = { OnDeviceSpeechEngines.parakeet }

    private var recording: DictationRecording?
    private var localEngine: (any OnDeviceSpeechEngine)?
    /// A recording that ended early must be reviewed before it can be sent.
    private(set) var interruption: String?
    private var capture: MicrophoneCapture?
    /// Mutes the microphone a moment after Pause (the same tail as stopping), then closes it.
    private var pauseTask: Task<Void, Never>?
    /// Mic audio for the Mac, in capture order, drained on the main actor.
    private var uplink: AsyncStream<Data>.Continuation?
    private var uplinkTask: Task<Void, Never>?
    private var transcriber: LiveTranscriber?
    private var completion: Completion = .review
    private var startTask: Task<Void, Never>?
    private var interruptionObserver: (any NSObjectProtocol)?
    /// Bumped by every reset, so work that outlives its dictation (a preview that finished
    /// preparing late, the tail after release) can tell it no longer applies.
    private var attempt = 0
    /// When the current dictation was requested, for the startup timing log.
    private var requestedAt = ContinuousClock.now
    /// Mac engine: the on-iPad preview transcriber still being prepared.
    private var previewTask: Task<Void, Never>?
    /// Mac engine: uplink audio recorded while the preview is getting ready, replayed into it
    /// when it attaches so it doesn't miss the first words.
    private var previewBacklog = Data()
    /// This device's Parakeet previewing the clip as it's recorded: always on its own route, and
    /// on the Mac's when Apple's model isn't allowed or installed here.
    private var parakeetPreview: LiveClipPreview?
    private var parakeetPreviewEngine: (any OnDeviceSpeechEngine)?
    private var parakeetPreviewTask: Task<Void, Never>?
    /// The unsettled audio stays independent of final clip boundaries on both routes.
    private var parakeetPreviewAudio = Data()
    private var parakeetPreviewBase = 0
    /// The press that is down began this dictation (hold to talk vs tap to toggle).
    private var pressStartedDictation = false
    /// The language changed while recording: once this stretch has its text, listening starts
    /// again in the new language, carrying on from that text.
    private var restartRoute: DictationRoute?

    /// How long the microphone stays open after the user stops: push-to-talk fingers lift while
    /// the last word is still sounding.
    static let captureTail: Duration = .milliseconds(400)
    /// How long a paused dictation keeps the microphone open (muted) before letting it go.
    static let pauseHold: Duration = .seconds(15)
    /// Uplink audio held for a preview that isn't ready yet (60 s of 16 kHz PCM16); past this
    /// the preview is skipped.
    static let previewBacklogLimit = 60 * 16_000 * 2

    // MARK: Control-strip gesture

    /// Finger down on the mic button. Starts dictation if nothing is running.
    func pressBegan(route: DictationRoute) {
        switch phase {
        case .idle, .review, .failed, .sent:
            pressStartedDictation = true
            start(route: route)
        default:
            pressStartedDictation = false
        }
    }

    /// Finger up. A hold of ~0.3 s or more is push-to-talk and stops on release; a quick tap
    /// leaves dictation running (toggle), and the next tap stops it.
    func pressEnded(held: Bool) {
        defer { pressStartedDictation = false }
        if pressStartedDictation {
            if held { stop(then: .review) }
        } else if phase == .paused {
            resume()
        } else if phase == .listening || isPreparing {
            stop(then: .review)
        }
    }

    /// The press turned into a drag of the control strip: drop the dictation it started.
    func pressCancelled() {
        if pressStartedDictation { cancel() }
        pressStartedDictation = false
    }

    /// VoiceOver and keyboard: one action that starts or stops.
    func toggle(route: DictationRoute) {
        if phase == .paused {
            resume()
        } else if phase == .listening || isPreparing {
            stop(then: .review)
        } else {
            start(route: route)
        }
    }

    var isPreparing: Bool {
        if case .preparing = phase { true } else { false }
    }

    // MARK: Lifecycle

    /// Starts listening. Text already under review is kept and the new speech is appended.
    func start(route: DictationRoute) {
        onWillStart?()
        let keep = phase == .review ? text : ""
        sentText = ""
        reset(keepingPhase: true)
        self.route = route
        transcript = DictationTranscript(prefix: keep)
        text = keep
        completion = .review
        phase = .preparing(progress: nil)
        requestedAt = .now
        startTask = Task {
            guard !Task.isCancelled else { return }
            await begin()
        }
    }

    /// Stops listening and either shows the text for review or sends it.
    func stop(then completion: Completion) {
        switch phase {
        case .preparing:
            cancel()
        case .listening, .paused:
            self.completion = completion
            let attempt = self.attempt
            Task {
                guard attempt == self.attempt, phase == .listening || phase == .paused else { return }
                await finishListening()
            }
        case .review:
            if case .send(let pressReturn) = completion { sendText(pressReturn: pressReturn) }
        default:
            break
        }
    }

    /// The language was changed on the panel. Nothing recorded yet starts over in it; a recording
    /// under way is finished first (its words kept) and listening goes on in the new language.
    func languageChanged(route: DictationRoute) {
        switch phase {
        case .preparing:
            start(route: route)
        case .listening where transcript.display.isEmpty && elapsed(at: .now) < 3:
            let keep = transcript.prefix
            cancel()
            start(route: route)
            if !keep.isEmpty { transcript.prefix = keep; text = keep }
        case .listening, .paused:
            restartRoute = route
            stop(then: .review)
        case .transcribing:
            restartRoute = route
        default:
            break
        }
    }

    /// Mutes the microphone and freezes the clock. The clip, the transcript and (on the Mac
    /// route) the Mac's open clip all stay as they are until Resume, Stop, Send or Cancel. The
    /// microphone itself stays open, its audio dropped, for `pauseHold`, so a quick Resume carries
    /// on at once: reopening it restarts the audio session, which takes a second or more when a
    /// Bluetooth headset has to switch to its microphone.
    func pause() {
        guard phase == .listening else { return }
        elapsedBeforePause = elapsed(at: .now)
        startedAt = nil
        phase = .paused
        level = 0
        schedulePauseRelease()
    }

    private func schedulePauseRelease() {
        let attempt = self.attempt
        pauseTask?.cancel()
        pauseTask = Task { [weak self] in
            // The same tail as stopping: the tap lands while the last word is still sounding.
            try? await Task.sleep(for: Self.captureTail)
            guard let self, !Task.isCancelled, attempt == self.attempt, self.phase == .paused else { return }
            self.capture?.setMuted(true)
            do { try await Task.sleep(for: Self.pauseHold) } catch { return }
            guard attempt == self.attempt, self.phase == .paused else { return }
            self.stopObservingInterruptions()
            self.releaseMicrophone()
        }
    }

    /// Unmutes the microphone, or opens it again after a long pause, and carries on with the same
    /// clip and transcript.
    func resume() {
        guard phase == .paused else { return }
        pauseTask?.cancel()
        pauseTask = nil
        startedAt = .now
        phase = .listening
        if let capture {
            capture.setMuted(false)
            return
        }
        let attempt = self.attempt
        Task { [weak self] in
            guard let self, attempt == self.attempt, self.phase == .listening else { return }
            do {
                try await self.openMicrophone()
            } catch is CancellationError {
                return
            } catch {
                guard attempt == self.attempt else { return }
                self.log.error("dictation couldn't resume: \(error)")
                self.handleCaptureFailure(error)
                return
            }
            switch self.phase {
            case .listening:
                break
            case .paused:
                // Paused again while the microphone was opening.
                self.capture?.setMuted(true)
                self.schedulePauseRelease()
            default:
                // Stopped while it was opening: the stop has already taken what was heard.
                self.releaseMicrophone()
            }
        }
    }

    func cancel() {
        if phase != .idle {
            log.info("dictation dismissed (reason=cancelled, was=\(Self.phaseLabel(self.phase), privacy: .public))")
        }
        reset(keepingPhase: false)
    }

    /// Types the reviewed text on the Mac. The panel stays a moment, saying it went, with Undo.
    func sendText(pressReturn: Bool) {
        let final = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !final.isEmpty else { return }
        deliver?(final, pressReturn)
        reset(keepingPhase: false)
        sentText = final
        phase = .sent(pressedReturn: pressReturn)
        log.info("dictation outcome: sent (return=\(pressReturn ? "yes" : "no", privacy: .public), route=\(Self.routeLabel(self.route), privacy: .public))")
        let attempt = self.attempt
        let linger = sentLinger
        sentTask = Task { [weak self] in
            do { try await Task.sleep(for: linger) } catch { return }
            guard let self, attempt == self.attempt, self.isSent else { return }
            self.closeSent(reason: "lingerExpired")
        }
    }

    /// Closes the panel if it's only saying the text went (other input reached the computer, or
    /// its time ran out).
    func closeSent(reason: String = "otherInput") {
        guard isSent else { return }
        log.info("dictation dismissed (reason=\(reason, privacy: .public), was=sent)")
        reset(keepingPhase: false)
    }

    /// The text was taken back off the computer: it's back in the panel to change and send again.
    func takeBack(_ sent: String) {
        log.info("dictation dismissed (reason=undo, was=\(Self.phaseLabel(self.phase), privacy: .public))")
        reset(keepingPhase: false)
        text = sent
        phase = .review
    }

    /// The session dropped. Audio in flight to the Mac is lost; text under review is kept.
    func connectionLost() {
        switch phase {
        case .listening, .paused, .preparing, .transcribing:
            log.info("dictation outcome: connectionLost (was=\(Self.phaseLabel(self.phase), privacy: .public), route=\(Self.routeLabel(self.route), privacy: .public))")
            if case .mac = route {
                let preview = recoveredText(recording?.transcript.text ?? "")
                reset(keepingPhase: false)
                phase = .failed(Failure(title: "Connection Lost",
                                        message: preview.isEmpty ? "The connection to the Mac dropped before it could transcribe the recording." :
                                            "The connection to the Mac dropped before \(route.label) finished. The words we have are below."))
                if !preview.isEmpty { text = preview }
            } else {
                completion = .review
                restartRoute = nil
                stop(then: .review)
            }
        default:
            break
        }
    }

    /// The Mac's answer to a committed clip.
    func handle(_ result: DictationResult) {
        if case .mac = route { recording?.receive(result) }
    }

    private func recoveredText(_ partial: String) -> String {
        let settled = DictationTranscript.join(transcript.prefix, partial)
        let preview = transcript.display
        return settled.count >= preview.count ? settled : preview
    }

    private func startRecording(_ destination: DictationRecording.Destination) {
        let attempt = self.attempt
        let recording = DictationRecording(destination, send: send)
        recording.onInterruption = { [weak self] in
            guard let self, attempt == self.attempt, self.isListening || self.isPaused else { return }
            self.interruption = "Transcription couldn't keep up. Check the words before sending."
            self.stop(then: .review)
        }
        self.recording = recording
    }

    // MARK: Private

    private func begin() async {
        let attempt = self.attempt
        let signpost = LiveTranscriber.signposter.beginInterval("dictation start")
        defer { LiveTranscriber.signposter.endInterval("dictation start", signpost) }
        guard await ensureMicrophonePermission() else { return }
        logStage("microphone permission")
        guard attempt == self.attempt, !Task.isCancelled else { return }
        do {
            switch route {
            case .iPad:
                guard await ensureSpeechPermission() else { return }
                let transcriber = try await LiveTranscriber.make(locale: DictationLanguage.locale, allowDownload: true) { [weak self] fraction in
                    guard let self, self.attempt == attempt, self.isPreparing else { return }
                    self.phase = .preparing(progress: fraction)
                }
                guard attempt == self.attempt, !Task.isCancelled else {
                    LiveTranscriber.recycle(transcriber)
                    return
                }
                logStage("speech transcriber")
                try await startCapture(transcriber: transcriber, uplink: false)
            case .mac(let engine):
                // Nothing to wait for: the Mac transcribes after the fact, so the mic opens and
                // the clip begins right away. The on-iPad preview is a bonus that joins when its
                // model is ready (the first preparation after launch can take many seconds).
                startRecording(.mac(engine))
                try await startCapture(transcriber: nil, uplink: true)
                if SFSpeechRecognizer.authorizationStatus() == .authorized {
                    attachPreview()
                } else {
                    startParakeetPreview()
                }
            case .onDeviceParakeet:
                // Parakeet writes the final text over each completed clip, like the Mac's
                // engines, so the mic opens at once; its model loads while you speak, and it
                // previews what it hears as you go, with no speech-recognition permission.
                guard let engine = onDeviceParakeet() else {
                    fail(Failure(title: "Parakeet Isn't Ready", message: "Download Parakeet again in Settings → Dictation, or turn it off to use Apple's speech recognition."))
                    return
                }
                localEngine = engine
                startRecording(.local(engine))
                Task { await engine.prepare() }
                try await startCapture(transcriber: nil, uplink: true)
                startParakeetPreview(engine)
            }
            logStage("listening")
        } catch is CancellationError {
            return
        } catch let failure as LiveTranscriber.Failure {
            guard attempt == self.attempt else { return }
            fail(failure)
        } catch {
            guard attempt == self.attempt else { return }
            log.error("dictation couldn't start: \(error)")
            fail(plainFailure(for: error))
        }
    }

    private static func routeLabel(_ route: DictationRoute) -> String {
        switch route {
        case .iPad: "local"
        case .onDeviceParakeet: "localParakeet"
        case .mac(let engine): "host:\(engine.rawValue)"
        }
    }

    private static func phaseLabel(_ phase: Phase) -> String {
        switch phase {
        case .idle: "idle"
        case .preparing: "preparing"
        case .listening: "listening"
        case .paused: "paused"
        case .transcribing: "transcribing"
        case .review: "review"
        case .sent: "sent"
        case .failed: "failed"
        }
    }

    /// Startup timing, measured from the tap (no transcript content).
    private func logStage(_ stage: String) {
        let route = switch route {
        case .iPad: LocalDevice.noun
        case .onDeviceParakeet: "parakeet on \(LocalDevice.noun)"
        case .mac(let engine): engine.rawValue
        }
        log.info("dictation start (\(route, privacy: .public)): \(stage, privacy: .public) after \(LiveTranscriber.milliseconds(since: self.requestedAt), privacy: .public) ms")
    }

    /// Mac engine: prepares the on-iPad preview alongside the recording and attaches it when
    /// ready, replaying what was already said. Never delays the recording itself.
    private func attachPreview() {
        let attempt = self.attempt
        previewBacklog = Data()
        previewTask = Task { [weak self] in
            let transcriber: LiveTranscriber
            do {
                transcriber = try await LiveTranscriber.make(locale: DictationLanguage.locale, allowDownload: false) { _ in }
            } catch {
                // No Apple model on this device (or not now): Parakeet previews if it's here,
                // starting from what was already said; otherwise record without a preview.
                guard let self, attempt == self.attempt else { return }
                let said = self.previewBacklog
                self.dropPreview(attempt: attempt)
                if self.phase == .listening { self.startParakeetPreview(replaying: said) }
                return
            }
            guard let self, attempt == self.attempt, self.phase == .listening, self.previewTask != nil else {
                LiveTranscriber.recycle(transcriber)
                return
            }
            transcriber.onResult = { [weak self] text, isFinal in
                guard let self, attempt == self.attempt else { return }
                self.transcript.apply(text, isFinal: isFinal)
            }
            do {
                try await transcriber.start()
            } catch {
                self.log.error("dictation preview couldn't start: \(error)")
                await transcriber.cancel()
                self.dropPreview(attempt: attempt)
                return
            }
            guard attempt == self.attempt, self.previewTask != nil else {
                await transcriber.cancel()
                return
            }
            // Synchronous from here on: nothing else can reach `upload` until the preview owns the feed.
            transcriber.feed(pcm16: self.previewBacklog)
            self.log.info("dictation preview attached after \(LiveTranscriber.milliseconds(since: self.requestedAt), privacy: .public) ms, replaying \(self.previewBacklog.count, privacy: .public) bytes")
            self.previewBacklog = Data()
            self.previewTask = nil
            self.transcriber = transcriber
            self.hasLivePreview = true
        }
    }

    private func dropPreview(attempt: Int) {
        guard attempt == self.attempt else { return }
        previewTask?.cancel()
        previewTask = nil
        previewBacklog = Data()
    }

    /// Starts this device's Parakeet previewing the clip (`engine`, or the installed one), from
    /// the audio already `replaying` when it joins late. No-op without Parakeet.
    private func startParakeetPreview(_ engine: (any OnDeviceSpeechEngine)? = nil, replaying said: Data = Data()) {
        guard parakeetPreview == nil, let engine = engine ?? onDeviceParakeet() else { return }
        parakeetPreviewEngine = engine
        parakeetPreview = LiveClipPreview()
        parakeetPreviewAudio = said
        parakeetPreviewBase = 0
        hasLivePreview = true
        if localEngine == nil { Task { await engine.prepare() } }
        log.info("dictation preview: Parakeet on \(LocalDevice.noun, privacy: .public)")
    }

    /// Runs a Parakeet preview pass over the clip so far when one is due (`LiveClipPreview`
    /// decides; a pass still running means this one is skipped). Called as audio arrives.
    private func previewWithParakeetIfDue() {
        guard phase == .listening, let engine = parakeetPreviewEngine, var preview = parakeetPreview else { return }
        let audio = parakeetPreviewAudio
        let base = parakeetPreviewBase
        guard let window = preview.nextWindow(clipBytes: base + audio.count, now: .now) else { return }
        parakeetPreview = preview
        let from = audio.startIndex + window.lowerBound - base
        let samples = Data(audio[from..<from + window.count])
        let language = DictationLanguage.code()
        let attempt = self.attempt
        parakeetPreviewTask = Task { [weak self] in
            let pass = try? await engine.preview(samples: samples, language: language)
            guard let self, attempt == self.attempt, !Task.isCancelled, var preview = self.parakeetPreview else { return }
            preview.finish(pass, window: window)
            self.parakeetPreview = preview
            self.parakeetPreviewTask = nil
            guard !Task.isCancelled, pass != nil else { return }
            // Settled words read as heard; the window still being re-read stays a guess.
            self.transcript.finalized = preview.settled
            self.transcript.volatile = preview.latest
            self.releaseSettledPreviewAudio(upTo: preview.windowStart)
        }
    }

    /// Mac engine: lets go of preview audio before the current window once there's a second of it.
    private func releaseSettledPreviewAudio(upTo windowStart: Int) {
        let settled = windowStart - parakeetPreviewBase
        guard settled >= LiveClipPreview.bytesPerSecond, settled <= parakeetPreviewAudio.count else { return }
        parakeetPreviewAudio = Data(parakeetPreviewAudio.dropFirst(settled))
        parakeetPreviewBase = windowStart
    }

    private func stopParakeetPreview() {
        parakeetPreviewTask?.cancel()
        parakeetPreviewTask = nil
        parakeetPreview = nil
        parakeetPreviewEngine = nil
        parakeetPreviewAudio = Data()
        parakeetPreviewBase = 0
    }

    private func startCapture(transcriber: LiveTranscriber?, uplink: Bool) async throws {
        let attempt = self.attempt
        self.transcriber = transcriber
        hasLivePreview = transcriber != nil
        transcriber?.onResult = { [weak self] text, isFinal in
            guard let self, attempt == self.attempt else { return }
            self.transcript.apply(text, isFinal: isFinal)
        }
        transcriber?.onUnexpectedEnd = { [weak self] in
            guard let self, attempt == self.attempt else { return }
            self.interruption = "Speech recognition stopped. Check the last words before sending."
            if self.isListening || self.isPaused { self.stop(then: .review) }
        }
        try await transcriber?.start()
        guard attempt == self.attempt, !Task.isCancelled else { throw CancellationError() }
        if let interruption {
            fail(Failure(title: "Dictation Interrupted", message: interruption))
            throw CancellationError()
        }
        if uplink {
            let (samples, continuation) = AsyncStream<Data>.makeStream()
            self.uplink = continuation
            uplinkTask = Task { [weak self] in
                for await chunk in samples {
                    guard let self, attempt == self.attempt, !Task.isCancelled else { return }
                    self.upload(chunk)
                }
            }
        }
        try await openMicrophone()
        if let interruption {
            fail(Failure(title: "Dictation Interrupted", message: interruption))
            throw CancellationError()
        }
        logStage("microphone started")
        elapsedBeforePause = 0
        startedAt = .now
        phase = .listening
    }

    /// Starts a microphone capture feeding this dictation: at the start, and again after a pause
    /// (a stopped capture has flushed its converters and can't be started twice).
    private func openMicrophone() async throws {
        let attempt = self.attempt
        let uplink = self.uplink
        let transcriber = self.transcriber
        let capture = MicrophoneCapture(
            analyzerFormat: uplink == nil ? transcriber?.audioFormat : nil,
            wantsUplink: uplink != nil,
            onAnalyzerBuffer: { [transcriber] buffer in transcriber?.feed(buffer) },
            onUplink: { chunk in uplink?.yield(chunk) },
            onLevel: { [weak self] level in
                Task { @MainActor in
                    // The mic stays open a moment after Pause and Stop; the meter doesn't.
                    guard let self, attempt == self.attempt, self.phase == .listening else { return }
                    self.level = level
                }
            },
            onFailure: { [weak self] error in
                Task { @MainActor in
                    guard let self, attempt == self.attempt else { return }
                    self.handleCaptureFailure(error)
                }
            })
        onMicrophoneActive?(true)
        do {
            // Activating the audio session can block for a second or more (a Bluetooth headset
            // switching to its microphone), so it happens off the main actor.
            try await Task.detached(priority: .userInitiated) { try capture.start() }.value
        } catch {
            if self.capture == nil { onMicrophoneActive?(false) }
            throw error
        }
        guard attempt == self.attempt else {
            // Cancelled while the microphone was starting.
            Task.detached(priority: .userInitiated) { capture.stop() }
            if self.capture == nil { onMicrophoneActive?(false) }
            throw CancellationError()
        }
        self.capture = capture
        observeInterruptions()
    }

    private func handleCaptureFailure(_ error: any Error) {
        guard phase == .listening || phase == .paused else { return }
        let heardSomething = !transcript.display.isEmpty || recording?.hasAudio == true
        if heardSomething {
            interruption = "The microphone stopped. Check the last words before sending."
            log.info("microphone stopped mid-dictation (\(error)); keeping what was heard")
            stop(then: .review)
        } else {
            log.error("microphone failed while listening: \(error)")
            fail(plainFailure(for: error))
        }
    }

    /// 16 kHz audio in capture order: to the Mac, or into this device's clip for Parakeet.
    private func upload(_ samples: Data) {
        guard let recording else { return }
        recording.append(samples)
        // The preview listens to the same 16 kHz audio the engine gets.
        if let transcriber {
            transcriber.feed(pcm16: samples)
        } else if previewTask != nil {
            previewBacklog.append(samples)
            if previewBacklog.count > Self.previewBacklogLimit { dropPreview(attempt: attempt) }
        } else if parakeetPreview != nil {
            guard parakeetPreviewAudio.count + samples.count <= Self.previewBacklogLimit else {
                stopParakeetPreview()
                hasLivePreview = false
                return
            }
            parakeetPreviewAudio.append(samples)
            previewWithParakeetIfDue()
        }
    }

    private func finishListening() async {
        let attempt = self.attempt
        // Say so at once, but keep recording a moment: the finger lifts while the last word is
        // still sounding.
        phase = .transcribing
        level = 0
        elapsedBeforePause = elapsed(at: .now)
        startedAt = nil
        pauseTask?.cancel()
        pauseTask = nil
        if capture != nil { try? await Task.sleep(for: Self.captureTail) }
        guard attempt == self.attempt else { return } // Cancelled during the tail.
        // Stopping flushes the resamplers, so every captured sample has been handed out after this.
        releaseMicrophone()
        switch route {
        case .iPad:
            await transcriber?.finish()
            guard attempt == self.attempt else { return }
            transcriber = nil
            if !transcript.volatile.isEmpty {
                interruption = interruption ?? "Speech recognition didn't finish. Check the last words before sending."
            }
            text = transcript.display
            complete()
        case .mac, .onDeviceParakeet:
            previewTask?.cancel()
            previewTask = nil
            previewBacklog = Data()
            stopParakeetPreview()
            // Drain the resampler's tail before asking for the final answer. Earlier clips may
            // already have returned while the microphone was open.
            uplink?.finish()
            uplink = nil
            await uplinkTask?.value
            guard attempt == self.attempt, let recording else { return }
            uplinkTask = nil
            let preview = transcriber
            transcriber = nil
            recording.finish { [weak self] result in
                guard let self, attempt == self.attempt, self.phase == .transcribing else { return }
                self.recording = nil
                self.resultEngine = result.engine
                if let error = result.error {
                    self.text = self.recoveredText(result.text)
                    guard !self.text.isEmpty else {
                        self.fail(Failure(title: "Transcription Failed", message: error))
                        return
                    }
                    self.interruption = error
                } else {
                    self.text = DictationTranscript.join(self.transcript.prefix, result.text)
                }
                self.complete()
            }
            await preview?.finish()
        }
    }

    private func complete() {
        stopObservingInterruptions()
        if interruption != nil {
            restartRoute = nil
            phase = .review
            return
        }
        if let route = restartRoute, completion == .review {
            restartRoute = nil
            phase = .review
            start(route: route) // keeps the text under review and adds to it
            return
        }
        switch completion {
        case .review:
            phase = .review
        case .send(let pressReturn):
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                phase = .review // Nothing recognized; say so instead of sending nothing.
            } else {
                sendText(pressReturn: pressReturn)
            }
        }
    }

    private func fail(_ failure: LiveTranscriber.Failure) {
        let onTheMac = computerTranscribes()
        switch failure {
        case .unsupportedLocale(let name):
            fail(Failure(title: "Language Not Supported",
                         message: onTheMac ? "Choose On the Mac in Settings → Dictation to dictate in \(name)."
                                           : "Dictation on \(LocalDevice.this) doesn't support \(name)."))
        case .assetsUnavailable:
            fail(Failure(title: "Speech Model Unavailable",
                         message: onTheMac ? "Choose On the Mac in Settings → Dictation to transcribe there instead."
                                           : "This \(LocalDevice.noun) has no speech model for this language."))
        case .needsDownload, .downloadFailed:
            fail(Failure(title: "Couldn't Download the Speech Model",
                         message: onTheMac ? "Connect to the internet and try again, or choose On the Mac in Settings → Dictation."
                                           : "Connect to the internet and try again."))
        }
    }

    /// Anything else that stops dictation, in plain words; the system's own text is only logged.
    private func plainFailure(for error: any Error) -> Failure {
        if let capture = error as? MicrophoneCapture.CaptureError, let words = capture.errorDescription {
            return Failure(title: "Microphone Unavailable", message: words)
        }
        return Failure(title: "Dictation Unavailable", message: "Dictation couldn't start. Try again in a moment.")
    }

    private func fail(_ failure: Failure) {
        let keep = transcript.display
        let was = Self.phaseLabel(phase)
        let routeName = Self.routeLabel(route)
        let reason = failure.settings.map { $0 == .microphone ? "micPermission" : "speechPermission" } ?? "failed"
        log.info("dictation outcome: failed (reason=\(reason, privacy: .public), was=\(was, privacy: .public), route=\(routeName, privacy: .public))")
        reset(keepingPhase: false)
        phase = .failed(failure)
        text = keep
    }

    private func reset(keepingPhase: Bool) {
        attempt += 1
        startTask?.cancel()
        startTask = nil
        previewTask?.cancel()
        previewTask = nil
        previewBacklog = Data()
        stopParakeetPreview()
        recording?.cancel()
        recording = nil
        interruption = nil
        pauseTask?.cancel()
        pauseTask = nil
        localEngine = nil
        releaseMicrophone()
        uplink?.finish()
        uplink = nil
        uplinkTask?.cancel()
        uplinkTask = nil
        if let transcriber { Task { await transcriber.cancel() } }
        transcriber = nil
        stopObservingInterruptions()
        level = 0
        startedAt = nil
        elapsedBeforePause = 0
        resultEngine = nil
        hasLivePreview = false
        sentTask?.cancel()
        sentTask = nil
        if !keepingPhase {
            restartRoute = nil
            phase = .idle
            text = ""
            sentText = ""
            transcript = DictationTranscript()
        }
    }

    /// Stops the microphone (which deactivates the audio session) and says so.
    private func releaseMicrophone() {
        guard let capture else { return }
        capture.stop()
        self.capture = nil
        onMicrophoneActive?(false)
    }

    // MARK: Permissions

    private func ensureMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .undetermined:
            if await OwnSystemPrompt.during({ await AVAudioApplication.requestRecordPermission() }) { return true }
        default:
            break
        }
        guard !Task.isCancelled else { return false }
        fail(Failure(title: "Microphone Access Is Off",
                     message: "Allow Casement to use the microphone in \(LocalDevice.settingsApp) to dictate to your Mac.", settings: .microphone))
        return false
    }

    private func ensureSpeechPermission() async -> Bool {
        var status = SFSpeechRecognizer.authorizationStatus()
        if status == .notDetermined { status = await Self.requestSpeechAuthorization() }
        guard !Task.isCancelled else { return false }
        guard status == .authorized else {
            fail(Failure(title: "Speech Recognition Is Off",
                         message: "Allow Speech Recognition for Casement in \(LocalDevice.settingsApp), or choose On the Mac in Settings → Dictation.",
                         settings: .speechRecognition))
            return false
        }
        return true
    }

    /// Nonisolated so the completion handler, which runs on an arbitrary queue, isn't
    /// main-actor-isolated.
    private nonisolated static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
    }

    // MARK: Interruptions

    /// A phone call or Siri takes the mic (iOS): stop and keep what was heard. Audio route and
    /// device changes (`AVAudioEngineConfigurationChange`, `routeChangeNotification`) are handled
    /// inside `MicrophoneCapture` by restarting the engine on the new format.
    private func observeInterruptions() {
        #if !os(macOS)
        guard interruptionObserver == nil else { return }
        let attempt = self.attempt
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            guard type == .began else { return }
            Task { @MainActor in
                guard let self, self.attempt == attempt, self.phase == .listening else { return }
                self.interruption = "Dictation was interrupted. Check the last words before sending."
                self.log.info("dictation interrupted; stopping with what was heard")
                self.stop(then: .review)
            }
        }
        #endif
    }

    private func stopObservingInterruptions() {
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        interruptionObserver = nil
    }

    // MARK: Debug fixtures

    #if DEBUG
    /// Runs the Mac engine end to end on synthesized speech instead of the microphone, so the
    /// whole upload → MacWhisper → review path can be tested in the simulator without recording
    /// anything real (`-VantageDictationSpeak "text"`).
    func speakForTesting(_ phrase: String, route: DictationRoute) {
        reset(keepingPhase: false)
        switch route {
        case .mac(let engine):
            startRecording(.mac(engine))
        case .onDeviceParakeet:
            // The same speech into this device's own Parakeet (its model has to be downloaded).
            guard let engine = onDeviceParakeet() else {
                phase = .failed(Failure(title: "Parakeet Isn't Ready", message: "Download it in Settings → Dictation first."))
                return
            }
            localEngine = engine
            startRecording(.local(engine))
            Task { await engine.prepare() }
        case .iPad:
            phase = .failed(Failure(title: "No Clip Engine", message: "Neither the Mac nor this device has MacWhisper or Parakeet, so there is nothing to test."))
            return
        }
        self.route = route
        completion = .review
        requestedAt = .now
        startedAt = .now
        phase = .listening
        // Exercises the preview's cold start too (its stage timings land in the log), without
        // the speech-permission gate the simulator can't grant.
        if route == .onDeviceParakeet {
            startParakeetPreview(localEngine)
        } else {
            attachPreview()
        }
        let attempt = self.attempt
        Task {
            let samples = await SyntheticSpeech.render(phrase)
            guard attempt == self.attempt, phase == .listening else { return }
            log.info("synthetic dictation: \(samples.count, privacy: .public) bytes of speech")
            upload(samples)
            await finishListening()
        }
    }

    /// Shows the panel in a given state without touching the microphone (screenshots).
    func showFixture(_ fixture: String) {
        reset(keepingPhase: false)
        route = fixture.hasPrefix("mac") ? .mac(.macWhisper) : .iPad
        transcript = DictationTranscript(finalized: "Please move the design review to Thursday at three and send the updated", volatile: "agenda to the team")
        switch fixture {
        case "macTranscribing":
            startedAt = .now.addingTimeInterval(-7)
            phase = .transcribing
        case "review", "macReview", "interrupted":
            text = "Please move the design review to Thursday at three and send the updated agenda to the team."
            if fixture == "interrupted" {
                interruption = "The microphone stopped. Check the last words before sending."
            }
            resultEngine = route == .iPad ? nil : .macWhisper
            phase = .review
        case "failed":
            phase = .failed(Failure(title: "Microphone Access Is Off",
                                    message: "Allow Casement to use the microphone in \(LocalDevice.settingsApp) to dictate to your Mac.", settings: .microphone))
        case "download":
            transcript = DictationTranscript()
            phase = .preparing(progress: 0.42)
        case "sent", "sentReturn":
            sentText = "Please move the design review to Thursday at three and send the updated agenda to the team."
            phase = .sent(pressedReturn: fixture == "sentReturn")
        case "paused":
            elapsedBeforePause = 7
            hasLivePreview = true
            phase = .paused
        default:
            startedAt = .now.addingTimeInterval(-7)
            level = 0.6
            hasLivePreview = true
            phase = .listening
            // A speech-like level at the microphone's ~23 Hz, so the meter moves as it would.
            Task { [weak self] in
                var tick = 0.0
                while let self, self.phase == .listening {
                    let syllables = abs(sin(tick * 0.9)) * (0.55 + 0.45 * sin(tick * 0.23))
                    self.level = Float(max(0.05, min(1, syllables + .random(in: -0.08...0.08))))
                    tick += 1
                    try? await Task.sleep(for: .milliseconds(43))
                }
            }
        }
    }
    #endif
}

#if DEBUG
/// Text-to-speech rendered straight to 16 kHz PCM16 for `speakForTesting`.
private nonisolated enum SyntheticSpeech {
    static func render(_ text: String) async -> Data {
        await withCheckedContinuation { continuation in
            let collector = Collector()
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
            collector.synthesizer.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    // The synthesizer can signal the end more than once; resume only the first time.
                    if let data = collector.finish() { continuation.resume(returning: data) }
                } else {
                    collector.append(pcm)
                }
            }
        }
    }

    private final class Collector: @unchecked Sendable {
        let synthesizer = AVSpeechSynthesizer()
        private var resampler: AudioResampler?
        private var data = Data()
        private let lock = NSLock()

        func append(_ buffer: AVAudioPCMBuffer) {
            lock.withLock {
                if resampler == nil { resampler = AudioResampler(from: buffer.format, to: PCM16.format) }
                guard let converted = resampler?.convert(buffer), let samples = PCM16.data(from: converted) else { return }
                data.append(samples)
            }
        }

        private var finished = false

        func finish() -> Data? {
            lock.withLock {
                guard !finished else { return nil }
                finished = true
                // The resampler holds the last ~55 ms of speech until told the input ended.
                if let tail = resampler?.finish(), let samples = PCM16.data(from: tail) { data.append(samples) }
                return data
            }
        }
    }
}
#endif
