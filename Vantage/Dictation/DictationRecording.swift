import Foundation
import VantageCore

/// A single press of the microphone can span many bounded clips. Each travels through the
/// existing begin/audio/commit protocol (including to older Macs), or the local speech engine.
/// Only the text is carried forward. A late or failed clip must never reorder or auto-send it.
@MainActor
final class DictationRecording {
    enum Destination {
        case mac(DictationEngineID)
        case local(any OnDeviceSpeechEngine)
    }

    struct Transcript {
        var text: String
        var engine: DictationEngineID?
        var error: String?
    }

    private static let bytesPerSecond = 16_000 * 2
    /// Prefer a pause between words. Stay safely under the five-minute host buffer even
    /// with a noisy microphone, tracking actual samples so time spent paused doesn't count.
    private static let lookForPause = 180 * bytesPerSecond
    private static let clipLimit = 240 * bytesPerSecond
    private static let pauseBytes = bytesPerSecond / 4

    private let destination: Destination
    private let language: String?
    private let send: ((Message) -> Void)?
    private var packetizer: MicPacketizer?
    private var localAudio = Data()
    private var clipBytes = 0
    private var quietBytes = 0
    private var order: [UUID] = []
    private var pending: [UUID: Task<Void, Never>] = [:]
    private var results: [UUID: DictationResult] = [:]
    private var completion: ((Transcript) -> Void)?
    private var ended = false
    var onInterruption: (() -> Void)?

    init(_ destination: Destination, send: ((Message) -> Void)? = nil) {
        self.destination = destination
        self.language = DictationLanguage.code()
        self.send = send
    }

    var hasAudio: Bool { clipBytes > 0 || !order.isEmpty }

    func append(_ samples: Data) {
        guard !ended else { return }
        var remaining = samples
        while !remaining.isEmpty {
            if clipBytes == 0, case .mac(let engine) = destination {
                let id = UUID()
                packetizer = MicPacketizer(dictationID: id)
                send?(.dictationControl(DictationControl(action: .begin, id: id, engine: engine,
                                                         language: language, format: .pcm16LE16k)))
            }
            let part = remaining.prefix(Self.clipLimit - clipBytes)
            switch destination {
            case .mac:
                for packet in packetizer?.push(part) ?? [] { send?(.micAudio(packet)) }
            case .local:
                localAudio.append(part)
            }
            remaining = remaining.dropFirst(part.count)
            clipBytes += part.count
            if clipBytes >= Self.lookForPause {
                quietBytes = Self.isQuiet(part) ? quietBytes + part.count : 0
                if quietBytes >= Self.pauseBytes || clipBytes == Self.clipLimit { commit() }
            }
        }
    }

    private static func isQuiet(_ audio: Data) -> Bool {
        audio.withUnsafeBytes { bytes in
            for offset in stride(from: 0, to: bytes.count - 1, by: 2) {
                let sample = bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)
                if abs(Int(sample)) > 500 { return false }
            }
            return true
        }
    }

    private func commit() {
        guard clipBytes > 0 else { return }
        let id = packetizer?.dictationID ?? UUID()
        order.append(id)
        switch destination {
        case .mac:
            if let tail = packetizer?.flush() { send?(.micAudio(tail)) }
            packetizer = nil
            // MacWhisper alone can run for the clip's duration plus 30 seconds.
            let timeout = max(90, 45 + clipBytes / Self.bytesPerSecond)
            pending[id] = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                self?.receive(DictationResult(id: id, text: "", error: "The Mac didn't return the transcript in time."))
            }
            send?(.dictationControl(DictationControl(action: .commit, id: id)))
        case .local(let engine):
            let audio = localAudio
            localAudio = Data()
            // One earlier pass may still be finishing when Stop arrives just after a split.
            // A full second section behind means transcription has stalled.
            if !pending.isEmpty && !ended { onInterruption?() }
            pending[id] = Task { [weak self, language] in
                guard !Task.isCancelled else { return }
                do {
                    let text = try await engine.transcribe(samples: audio, language: language)
                    guard !Task.isCancelled else { return }
                    self?.receive(DictationResult(id: id, text: text, engine: .parakeet))
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.receive(DictationResult(id: id, text: "", error: "Parakeet couldn't transcribe the recording on \(LocalDevice.this). Try again or switch to Apple in Settings → Dictation."))
                }
            }
        }
        clipBytes = 0
        quietBytes = 0
    }

    func receive(_ result: DictationResult) {
        guard result.isFinal, let work = pending.removeValue(forKey: result.id) else { return }
        work.cancel()
        results[result.id] = result
        if !ended, result.error != nil { onInterruption?() }
        completeIfReady()
    }

    var transcript: Transcript {
        let clips = order.compactMap { results[$0] }
        let text = clips.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return Transcript(text: text, engine: clips.last?.engine, error: clips.first { $0.error != nil }?.error)
    }

    func finish(_ completion: @escaping (Transcript) -> Void) {
        guard !ended else { return }
        ended = true
        commit()
        self.completion = completion
        completeIfReady()
    }

    private func completeIfReady() {
        guard pending.isEmpty, let completion else { return }
        self.completion = nil
        completion(transcript)
    }

    func cancel() {
        ended = true
        completion = nil
        for work in pending.values { work.cancel() }
        pending.removeAll()
        if let packetizer {
            send?(.dictationControl(DictationControl(action: .cancel, id: packetizer.dictationID)))
            self.packetizer = nil
        }
        localAudio = Data()
    }
}
