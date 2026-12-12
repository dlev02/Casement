import Foundation
import VantageCore

/// Buffers the PCM for dictation clips between `begin` and `commit`/`cancel`.
///
/// Audio is accepted only for a clip the client opened, packets are appended in arrival order
/// (TCP already orders them; the sequence number just flags a gap), and a clip is capped at five
/// minutes so a stuck client can't grow the host without bound.
nonisolated struct DictationClipStore {
    struct Clip {
        var engine: DictationEngineID?
        var language: String?
        var format: MicAudioFormat
        var samples = Data()
        var nextSequence: UInt32 = 0
        var droppedPackets = 0
        var isTruncated = false

        mutating func append(_ audio: MicAudio) -> AppendOutcome {
            guard audio.format == format else { return .unknownClip }
            guard !isTruncated else { return .truncated }
            if audio.sequence > nextSequence {
                droppedPackets += Int(audio.sequence - nextSequence)
            }
            nextSequence = audio.sequence &+ 1
            let space = DictationClipStore.maxBytes - samples.count
            samples.append(audio.samples.prefix(space))
            if audio.samples.count > space {
                isTruncated = true
                return .truncated
            }
            return .appended
        }
    }

    enum AppendOutcome: Equatable {
        case appended
        /// No open clip with that id (never begun, already committed, or cancelled).
        case unknownClip
        /// The clip hit `maxBytes`; later audio is dropped until it is committed.
        case truncated
    }

    /// 5 minutes of 16 kHz PCM16 mono: 9.6 MB.
    static let maxBytes = 5 * 60 * 16_000 * 2
    /// More simultaneous open clips than this is a misbehaving client.
    static let maxOpenClips = 2

    private(set) var clips: [UUID: Clip] = [:]

    /// Opens a clip. Reopening an id restarts it; beyond `maxOpenClips` the oldest is dropped.
    mutating func begin(_ control: DictationControl) {
        if clips[control.id] == nil, clips.count >= Self.maxOpenClips, let stale = clips.keys.first {
            clips[stale] = nil
        }
        clips[control.id] = Clip(engine: control.engine, language: control.language, format: control.format ?? .pcm16LE16k)
    }

    mutating func append(_ audio: MicAudio) -> AppendOutcome {
        // Mutate in place. Copying the clip out of the dictionary before each 20 ms packet
        // forces a full copy of all previously recorded audio on every append.
        clips[audio.dictationID]?.append(audio) ?? .unknownClip
    }

    /// Closes a clip and hands back its audio for transcription.
    mutating func commit(_ id: UUID) -> Clip? {
        clips.removeValue(forKey: id)
    }

    mutating func cancel(_ id: UUID) {
        clips[id] = nil
    }

    mutating func removeAll() {
        clips.removeAll()
    }
}
