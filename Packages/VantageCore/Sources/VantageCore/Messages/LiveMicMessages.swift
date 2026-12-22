import Foundation

// MARK: - Live microphone passthrough
//
// Streams low-latency mono PCM16LE audio from the client's microphone directly to Casement Host's
// Casement Microphone virtual input driver (`me.drewlevinson.casement.mic.feed`). Every kind here
// is gated to desktop sessions: the client sends `liveMicControl`/`liveMicAudio` only when
// `HostCapabilities.liveMic == true`, and the host sends `liveMicStatus` only to clients whose
// `ClientFeatures.liveMic == true`. `VantageProtocol.version` stays at 2.

public enum LiveMicAction: String, Codable, Sendable, Equatable {
    case start
    case stop
}

public enum LiveMicState: String, Codable, Sendable, Equatable {
    case ready
    case active
    case driverMissing
    case driverOutdated
    case unavailable
    case busy
}

/// Client → host: start or stop a live microphone stream.
public struct LiveMicControl: Codable, Sendable, Equatable {
    public var action: LiveMicAction
    public var streamID: UUID
    public var sampleRate: Int?
    public var channels: Int?

    public init(action: LiveMicAction, streamID: UUID, sampleRate: Int? = nil, channels: Int? = nil) {
        self.action = action
        self.streamID = streamID
        self.sampleRate = sampleRate
        self.channels = channels
    }
}

/// Host → client: readiness or active state of the host's virtual microphone.
public struct LiveMicStatus: Codable, Sendable, Equatable {
    public var state: LiveMicState
    public var streamID: UUID?
    public var message: String?
    /// Whether an app on the computer is using the virtual microphone right now, so the device can
    /// start Live Mic by itself. Nil says nothing about it: from hosts that predate it, from an unrecognized cable,
    /// and in answers about one stream.
    public var hostListening: Bool?

    public init(state: LiveMicState, streamID: UUID? = nil, message: String? = nil, hostListening: Bool? = nil) {
        self.state = state
        self.streamID = streamID
        self.message = message
        self.hostListening = hostListening
    }
}

/// Client → host binary fast-path packet of mono PCM16LE audio.
///
/// Wire layout (little-endian): `streamID 16 B | sequence u32 | sampleRate u32 | pcm16le mono bytes`.
public struct LiveMicAudio: Sendable, Equatable {
    public static let headerLength = 24
    /// Maximum wire payload size for a single `liveMicAudio` packet (header + PCM bytes).
    public static let maxPayloadBytes = 16_384
    /// Maximum PCM byte count inside a single packet.
    public static let maxPCMBytes = maxPayloadBytes - headerLength

    public var streamID: UUID
    public var sequence: UInt32
    public var sampleRate: UInt32
    public var pcm16: Data

    public init(streamID: UUID, sequence: UInt32, sampleRate: UInt32, pcm16: Data) {
        self.streamID = streamID
        self.sequence = sequence
        self.sampleRate = sampleRate
        self.pcm16 = pcm16
    }

    var encodedLength: Int { Self.headerLength + pcm16.count }

    func encode(into writer: inout BinaryWriter) {
        writer.write(streamID)
        writer.write(sequence)
        writer.write(sampleRate)
        writer.writeRaw(pcm16)
    }

    func encode() -> Data {
        var writer = BinaryWriter(capacity: encodedLength)
        encode(into: &writer)
        return writer.data
    }

    public static func decode(_ payload: Data) throws -> LiveMicAudio {
        guard payload.count <= maxPayloadBytes else {
            throw LiveMicDecodeError.payloadTooLarge(payload.count)
        }
        var reader = BinaryReader(payload)
        let streamID = try reader.readUUID()
        let sequence = try reader.readUInt32()
        let sampleRate = try reader.readUInt32()
        let pcm16 = reader.readRemaining()
        guard pcm16.count % 2 == 0 else {
            throw LiveMicDecodeError.oddPCMByteCount(pcm16.count)
        }
        return LiveMicAudio(streamID: streamID, sequence: sequence, sampleRate: sampleRate, pcm16: pcm16)
    }
}

public enum LiveMicDecodeError: Error, Sendable, Equatable {
    case payloadTooLarge(Int)
    case oddPCMByteCount(Int)
}
