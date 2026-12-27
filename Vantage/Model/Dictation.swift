import Foundation
import VantageCore

/// Where dictated speech is turned into text (Settings → Dictation). Which engine the Mac uses is
/// the Mac's choice (Casement Host → Settings → Dictation), so the client only picks a side.
/// A saved "parakeet" from before that falls back to `.mac`, which still reaches Parakeet when the
/// Mac puts it first.
nonisolated enum DictationEnginePreference: String, CaseIterable, Identifiable {
    /// The engine the Mac lists first, when it has MacWhisper or Parakeet; otherwise this device.
    case mac
    /// Apple's on-device speech model on this device (the case keeps its name on the Mac client).
    /// Works offline and when the Mac is busy.
    case iPad
    var id: String { rawValue }

    var label: String {
        switch self {
        case .mac: "On the Mac"
        case .iPad: "On \(LocalDevice.this)"
        }
    }
}

/// The engine one dictation actually uses.
nonisolated enum DictationRoute: Equatable {
    /// This device (iPad, or the Mac the client runs on), with Apple's speech model.
    case iPad
    /// This device, with the Parakeet model it downloaded (Settings → Dictation).
    case onDeviceParakeet
    /// Stream audio to the host, which transcribes it with this engine.
    case mac(DictationEngineID)

    /// Picks the engine for a session. The Mac is used only when the host advertised MacWhisper
    /// or Parakeet: an older host (nil engines) would drop the session on the new message kinds,
    /// and a Mac with only Apple's engine offers nothing the iPad doesn't already have. Then it's
    /// the engine the host lists first, which is the one chosen in its Settings (older hosts list
    /// MacWhisper first). Whatever stays on this device (a PC, a Mac with only Apple's engine,
    /// "On this iPad") goes to this device's Parakeet when it has one, else Apple's model.
    static func resolve(preference: DictationEnginePreference, hostEngines: [DictationEngineID]?,
                        hasOnDeviceParakeet: Bool = false) -> DictationRoute {
        guard preference == .mac, let hostEngines, let first = hostEngines.first,
              hostEngines.contains(where: { $0 == .macWhisper || $0 == .parakeet }) else {
            return hasOnDeviceParakeet ? .onDeviceParakeet : .iPad
        }
        return .mac(first)
    }

    var label: String {
        switch self {
        #if os(macOS)
        case .iPad: "This Mac" // "On Mac" names the remote Mac's engine
        #else
        case .iPad: "On \(LocalDevice.this)"
        #endif
        case .onDeviceParakeet: "Parakeet"
        case .mac(let engine): Self.label(for: engine)
        }
    }

    /// The name shown for a Mac engine in the dictation panel.
    static func label(for engine: DictationEngineID) -> String {
        switch engine {
        case .macWhisper: "MacWhisper"
        case .parakeet: "Parakeet"
        case .apple: "Apple on Mac"
        default: "On Mac"
        }
    }

    var symbol: String {
        switch self {
        case .iPad, .onDeviceParakeet: LocalDevice.symbol
        case .mac: "macbook"
        }
    }
}

/// A speech engine on this device that transcribes a whole clip once it ends (the optional
/// Parakeet download), and can give a quick pass over the audio recorded so far for the live
/// preview. The app's implementation links FluidAudio, which the root package and the visionOS
/// build leave out, so the dictation controller only knows this.
nonisolated protocol OnDeviceSpeechEngine: Sendable {
    /// Starts loading the model, so it's ready by the time the clip ends.
    func prepare() async
    /// Transcribes 16 kHz mono PCM16.
    func transcribe(samples: Data, language: String?) async throws -> String
    /// A quick pass over part of a clip still being recorded (16 kHz mono PCM16), with when each
    /// word starts and ends. Nil when there's no pass to give right now: the model is still
    /// loading, the final pass has it, or the engine has no live preview at all.
    func preview(samples: Data, language: String?) async throws -> LiveClipPreview.Pass?
}

extension OnDeviceSpeechEngine {
    func preview(samples: Data, language: String?) async throws -> LiveClipPreview.Pass? { nil }
}

/// The live preview an on-device engine that only transcribes whole clips (Parakeet) gives while
/// you speak: it runs that engine again and again over the audio recorded so far, one pass at a
/// time and no more often than `interval`, and shows the latest answer. A pass still running when
/// the next is due means the next is skipped, never queued, so a slow device just updates less
/// often.
///
/// A long clip would make each pass slower, so once the audio being re-read passes `windowLimit`
/// the words that ended more than `keptTail` before its end are settled: they stay as they are
/// and the next pass starts where the last of them ended. Each pass then reads little more than
/// `windowLimit` of audio, inside Parakeet's single-chunk limit of 15 seconds, so it takes the
/// same short time however long the clip runs. The final transcript is still one clean pass per completed clip.
nonisolated struct LiveClipPreview: Equatable {
    struct Word: Equatable, Sendable {
        var text: String
        /// Seconds from the start of the audio the pass read.
        var start: TimeInterval
        var end: TimeInterval
    }

    struct Pass: Equatable, Sendable {
        var text: String
        var words: [Word]
    }

    /// 16 kHz mono PCM16.
    static let bytesPerSecond = 32_000
    /// No pass until this much new audio is there (FluidAudio pads anything shorter).
    static let minimumAudio: TimeInterval = 0.6
    static let interval: Duration = .milliseconds(800)
    static let windowLimit: TimeInterval = 12
    static let keptTail: TimeInterval = 4

    /// Words settled out of earlier windows.
    private(set) var settled = ""
    /// The latest pass over the current window.
    private(set) var latest = ""
    /// Where the current window starts in the clip, in bytes.
    private(set) var windowStart = 0
    private(set) var isRunning = false
    private var lastStarted: ContinuousClock.Instant?

    /// Everything the preview has heard so far.
    var text: String { DictationTranscript.join(settled, latest) }

    /// The bytes of the clip to read now, or nil when no pass is due (one is running, the last
    /// began less than `interval` ago, or there isn't enough new audio). A range it returns
    /// counts as running until `finish`.
    mutating func nextWindow(clipBytes: Int, now: ContinuousClock.Instant) -> Range<Int>? {
        let end = clipBytes & ~1
        guard !isRunning, end - windowStart >= Self.bytes(Self.minimumAudio) else { return nil }
        if let lastStarted, now - lastStarted < Self.interval { return nil }
        isRunning = true
        lastStarted = now
        return windowStart..<end
    }

    /// The answer for a window `nextWindow` gave (nil when the engine had none, or it failed).
    mutating func finish(_ pass: Pass?, window: Range<Int>) {
        isRunning = false
        guard let pass, window.lowerBound == windowStart else { return }
        latest = pass.text
        let duration = Double(window.count) / Double(Self.bytesPerSecond)
        guard duration > Self.windowLimit else { return }
        let cut = duration - Self.keptTail
        let done = pass.words.prefix { $0.end <= cut }
        if let last = done.last {
            settled = DictationTranscript.join(settled, done.map(\.text).joined(separator: " "))
            latest = pass.words.dropFirst(done.count).map(\.text).joined(separator: " ")
            windowStart += Self.bytes(last.end)
        } else {
            // Nothing said in the first part of the window (a long silence): skip past it.
            let resume = pass.words.first.map { max(0, $0.start - 0.2) } ?? cut
            windowStart += Self.bytes(min(resume, cut))
        }
    }

    /// Seconds of audio as a whole number of samples' bytes.
    static func bytes(_ seconds: TimeInterval) -> Int {
        Int(seconds * Double(bytesPerSecond)) & ~1
    }
}

/// The on-device engines that are ready to use right now.
@MainActor
enum OnDeviceSpeechEngines {
    /// Set while Parakeet's model is downloaded and switched on.
    static var parakeet: (any OnDeviceSpeechEngine)?
}

/// Live transcript assembly: finalized text is kept; the latest volatile guess replaces the last.
nonisolated struct DictationTranscript: Equatable {
    /// Text the user already had (a second dictation continues the first).
    var prefix = ""
    var finalized = ""
    var volatile = ""

    mutating func apply(_ text: String, isFinal: Bool) {
        if isFinal {
            finalized += text
            volatile = ""
        } else {
            volatile = text
        }
    }

    /// What Send types: the prefix and the finalized text, whitespace-normalized at the join.
    var committed: String { Self.join(prefix, finalized) }
    /// Everything on screen, including the volatile tail.
    var display: String { Self.join(committed, volatile) }

    static func join(_ head: String, _ tail: String) -> String {
        let head = head.trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        if head.isEmpty { return tail }
        if tail.isEmpty { return head }
        return head + " " + tail
    }
}

/// Slices 16 kHz PCM16 into 20 ms `micAudio` packets (640 bytes) for one clip.
nonisolated struct MicPacketizer {
    static let packetBytes = 640

    let dictationID: UUID
    private(set) var sequence: UInt32 = 0
    private var pending = Data()

    init(dictationID: UUID) {
        self.dictationID = dictationID
    }

    mutating func push(_ samples: Data) -> [MicAudio] {
        pending.append(samples)
        var packets: [MicAudio] = []
        while pending.count >= Self.packetBytes {
            packets.append(packet(Data(pending.prefix(Self.packetBytes))))
            pending.removeFirst(Self.packetBytes)
        }
        return packets
    }

    /// The final partial packet, if any audio is left over.
    mutating func flush() -> MicAudio? {
        guard !pending.isEmpty else { return nil }
        defer { pending = Data() }
        return packet(pending)
    }

    private mutating func packet(_ samples: Data) -> MicAudio {
        defer { sequence &+= 1 }
        return MicAudio(dictationID: dictationID, sequence: sequence, format: .pcm16LE16k, samples: samples)
    }
}

/// The language dictation listens for: chosen on the dictation panel's language button and kept
/// for this device (`vantage.dictationLanguage`, a locale identifier), else the device's own.
nonisolated enum DictationLanguage {
    static let key = "vantage.dictationLanguage"

    /// The chosen locale's identifier; nil follows the device's language.
    static var chosenIdentifier: String? {
        get { UserDefaults.standard.string(forKey: key).flatMap { $0.isEmpty ? nil : $0 } }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// What Apple's speech model is asked for.
    static var locale: Locale { chosenIdentifier.map(Locale.init(identifier:)) ?? .current }

    /// ISO 639-1 code for the Mac engines and Parakeet ("en" from en-US), or nil to use the
    /// engine's own setting.
    static func code(for locale: Locale = DictationLanguage.locale) -> String? {
        locale.language.languageCode?.identifier.lowercased()
    }

    /// The panel's button: the language's code in capitals ("EN").
    static var badge: String { (code() ?? "–").uppercased() }

    /// The language's name in the device's language ("French"), with its region when the
    /// identifier has one and it matters ("English (UK)").
    static func name(of identifier: String) -> String {
        Locale.current.localizedString(forIdentifier: identifier) ?? identifier
    }

    /// Languages MacWhisper takes (`mw transcribe --language`, Whisper's list).
    static let whisperCodes = ["af", "am", "ar", "as", "az", "ba", "be", "bg", "bn", "bo", "br", "bs", "ca", "cs", "cy", "da", "de",
                               "el", "en", "es", "et", "eu", "fa", "fi", "fo", "fr", "gl", "gu", "ha", "haw", "he", "hi", "hr", "ht",
                               "hu", "hy", "id", "is", "it", "ja", "jw", "ka", "kk", "km", "kn", "ko", "la", "lb", "ln", "lo", "lt",
                               "lv", "mg", "mi", "mk", "ml", "mn", "mr", "ms", "mt", "my", "ne", "nl", "nn", "no", "oc", "pa", "pl",
                               "ps", "pt", "ro", "ru", "sa", "sd", "si", "sk", "sl", "sn", "so", "sq", "sr", "su", "sv", "sw", "ta",
                               "te", "tg", "th", "tk", "tl", "tr", "tt", "uk", "ur", "uz", "vi", "yi", "yo", "yue", "zh"]

    /// Languages Parakeet v3 knows (FluidAudio's `Language`; the choice keeps its output to the
    /// language's script).
    static let parakeetCodes = ["bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it", "lt", "lv", "mt", "nl",
                                "pl", "pt", "ro", "ru", "sk", "sl", "sv", "uk"]

    /// The codes an engine that takes a plain language code accepts; nil for Apple's model, whose
    /// list comes from the system (`SpeechTranscriber.supportedLocales`).
    static func codes(for route: DictationRoute) -> [String]? {
        switch route {
        case .iPad: nil
        case .onDeviceParakeet, .mac(.parakeet): parakeetCodes
        case .mac(.macWhisper): whisperCodes
        case .mac: nil
        }
    }
}

/// How dictated text that went to the computer is taken back, from how the host delivered it.
/// Casement Host pastes text over 16 UTF-16 units (both hosts: `HostSession` on the Mac,
/// `ClipboardPaster` on a PC), which the computer's own Undo takes back. A shorter dictation is
/// typed by a PC and by an older Mac host and pasted by a current one; one Backspace per character
/// takes it back either way. A PC whose clipboard another app is holding types long text instead;
/// its Ctrl Z undoes typing in the same apps it undoes a paste. After Return the text may already
/// be gone (a message sent, a command run), so nothing can honestly take it back.
nonisolated struct DictationUndo: Equatable, Sendable {
    enum Method: Equatable, Sendable {
        /// This many Backspaces (one per character, as typed).
        case backspaces(Int)
        /// Z with these modifiers: ⌘ on a Mac, Ctrl on a PC (sent as written, never remapped).
        case undoShortcut(KeyModifiers)
    }

    var text: String
    /// Nil when it can't be taken back.
    var method: Method?

    /// Longer than this, every host pastes rather than types.
    static let typedLimit = 16

    init(text: String, pressedReturn: Bool, host: HostPlatform) {
        self.text = text
        guard !pressedReturn, !text.isEmpty else {
            method = nil
            return
        }
        method = text.utf16.count > Self.typedLimit
            ? .undoShortcut(host == .windows ? .control : .command)
            : .backspaces(text.count)
    }
}
