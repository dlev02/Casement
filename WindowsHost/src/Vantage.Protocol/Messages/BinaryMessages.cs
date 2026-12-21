using Vantage.Protocol.Wire;

namespace Vantage.Protocol.Messages;

// Hot-path binary messages (Messages/BinaryMessages.swift, spec §6). Little-endian throughout;
// decoders ignore trailing bytes and throw WireFormatException on truncation or an unknown enum byte.

/// <summary>A message with a packed binary layout.</summary>
public interface IBinaryMessage : IMessage
{
    /// <summary>Payload size in bytes (no frame header).</summary>
    int EncodedLength { get; }

    /// <summary>Writes exactly <see cref="EncodedLength"/> bytes.</summary>
    void Encode(Span<byte> destination);
}

/// <summary>
/// Kind 100: one encoded access unit. 25-byte header, then the AU in AVCC form: each NAL unit
/// behind a 4-byte <em>big-endian</em> length, no start codes, no SPS/PPS/AUD (those travel in
/// <c>videoConfig</c>).
/// </summary>
public sealed record VideoFrame : IBinaryMessage
{
    public const int HeaderLength = 25;
    /// <summary>Total leading header bytes on the wire (<c>Frame.HeaderLength + VideoFrame.HeaderLength</c>).</summary>
    public const int WireHeaderLength = Frame.HeaderLength + HeaderLength;
    MessageKind IMessage.Kind => MessageKind.VideoFrame;

    /// <summary>Per encoder, from 0, +1 per frame.</summary>
    public required ulong Sequence { get; init; }
    /// <summary>Host monotonic nanoseconds (the client ignores it today).</summary>
    public required ulong CaptureNanos { get; init; }
    /// <summary>The AU holds an IDR (H.264 NAL type 5).</summary>
    public required bool IsKeyframe { get; init; }
    public required uint Width { get; init; }
    public required uint Height { get; init; }
    public required ReadOnlyMemory<byte> Data { get; init; }

    public int EncodedLength => HeaderLength + Data.Length;

    /// <summary>Writes the 25-byte <c>VideoFrame</c> payload header (without the AVCC data).</summary>
    public void WritePayloadHeader(Span<byte> destination)
    {
        var writer = new LittleEndianWriter(destination);
        writer.Write(Sequence);
        writer.Write(CaptureNanos);
        writer.Write(IsKeyframe);
        writer.Write(Width);
        writer.Write(Height);
    }

    /// <summary>Writes the 8-byte wire frame header plus 25-byte <c>VideoFrame</c> header into the first 33 bytes of a pre-framed buffer.</summary>
    public void WriteWireHeaders(Span<byte> destination)
    {
        Frame.WriteHeader(destination, (byte)MessageKind.VideoFrame, (uint)EncodedLength);
        WritePayloadHeader(destination.Slice(Frame.HeaderLength, HeaderLength));
    }

    public void Encode(Span<byte> destination)
    {
        WritePayloadHeader(destination);
        Data.Span.CopyTo(destination[HeaderLength..]);
    }

    /// <summary>Decodes; <see cref="Data"/> slices <paramref name="payload"/> (no copy).</summary>
    public static VideoFrame Decode(ReadOnlyMemory<byte> payload)
    {
        var reader = new LittleEndianReader(payload.Span);
        return new VideoFrame
        {
            Sequence = reader.ReadUInt64(),
            CaptureNanos = reader.ReadUInt64(),
            IsKeyframe = reader.ReadBool(),
            Width = reader.ReadUInt32(),
            Height = reader.ReadUInt32(),
            Data = payload[reader.Offset..],
        };
    }
}

/// <summary>How a <see cref="StillFrame"/>'s image is compressed.</summary>
public enum StillFrameFormat : byte
{
    /// <summary>Lossless.</summary>
    Png = 0,
    /// <summary>Full-resolution chroma (4:4:4).</summary>
    Jpeg = 1,
}

/// <summary>
/// Kind 104: the screen in full RGB once it has gone still, covering the video until the next video
/// frame (Swift <c>StillFrame</c>). 17-byte header, then the image. <see cref="Sequence"/> is the
/// <see cref="VideoFrame.Sequence"/> of the last frame sent before it was taken. Only the Mac host
/// sends it; this host knows it for the golden vectors.
/// </summary>
public sealed record StillFrame : IBinaryMessage
{
    public const int HeaderLength = 17;
    MessageKind IMessage.Kind => MessageKind.StillFrame;

    public required ulong Sequence { get; init; }
    public required uint Width { get; init; }
    public required uint Height { get; init; }
    public required StillFrameFormat Format { get; init; }
    public required ReadOnlyMemory<byte> Data { get; init; }

    public int EncodedLength => HeaderLength + Data.Length;

    public void Encode(Span<byte> destination)
    {
        var writer = new LittleEndianWriter(destination);
        writer.Write(Sequence);
        writer.Write(Width);
        writer.Write(Height);
        writer.Write((byte)Format);
        writer.WriteBytes(Data.Span);
    }

    /// <summary>Decodes; <see cref="Data"/> slices <paramref name="payload"/> (no copy).</summary>
    public static StillFrame Decode(ReadOnlyMemory<byte> payload)
    {
        var reader = new LittleEndianReader(payload.Span);
        return new StillFrame
        {
            Sequence = reader.ReadUInt64(),
            Width = reader.ReadUInt32(),
            Height = reader.ReadUInt32(),
            Format = reader.ReadEnum<StillFrameFormat>(),
            Data = payload[reader.Offset..],
        };
    }
}

/// <summary>Kind 101, 9 bytes. Not sent by Windows v1.</summary>
public sealed record CursorPosition : IBinaryMessage
{
    MessageKind IMessage.Kind => MessageKind.CursorPosition;
    public required float X { get; init; }
    public required float Y { get; init; }
    public required bool IsVisible { get; init; }

    public int EncodedLength => 9;

    public void Encode(Span<byte> destination)
    {
        var writer = new LittleEndianWriter(destination);
        writer.Write(X);
        writer.Write(Y);
        writer.Write(IsVisible);
    }

    public static CursorPosition Decode(ReadOnlySpan<byte> payload)
    {
        var reader = new LittleEndianReader(payload);
        return new CursorPosition { X = reader.ReadSingle(), Y = reader.ReadSingle(), IsVisible = reader.ReadBool() };
    }
}

public enum PointerButton : byte
{
    Left = 0,
    Right = 1,
    Middle = 2,
    Back = 3,
    Forward = 4,
}

public enum PointerAction : byte
{
    /// <summary>Move, or drag the held button.</summary>
    Move = 0,
    Down = 1,
    Up = 2,
    /// <summary>Move by X, Y points from wherever the pointer is (input-only sessions; never sent to this host).</summary>
    MoveBy = 3,
}

/// <summary>
/// Kind 120, 15 bytes. <see cref="X"/>/<see cref="Y"/> are in the streamed display's point space
/// (0…pointWidth, 0…pointHeight, origin top-left).
/// </summary>
public sealed record PointerEvent : IBinaryMessage
{
    MessageKind IMessage.Kind => MessageKind.PointerEvent;
    public required PointerAction Action { get; init; }
    public PointerButton Button { get; init; } = PointerButton.Left;
    public required float X { get; init; }
    public required float Y { get; init; }
    /// <summary>Informational (≥ 1); Windows derives double-clicks from timing.</summary>
    public byte ClickCount { get; init; } = 1;
    public KeyModifiers Modifiers { get; init; }

    public int EncodedLength => 15;

    public void Encode(Span<byte> destination)
    {
        var writer = new LittleEndianWriter(destination);
        writer.Write((byte)Action);
        writer.Write((byte)Button);
        writer.Write(X);
        writer.Write(Y);
        writer.Write(ClickCount);
        writer.Write((uint)Modifiers);
    }

    public static PointerEvent Decode(ReadOnlySpan<byte> payload)
    {
        var reader = new LittleEndianReader(payload);
        return new PointerEvent
        {
            Action = reader.ReadEnum<PointerAction>(),
            Button = reader.ReadEnum<PointerButton>(),
            X = reader.ReadSingle(),
            Y = reader.ReadSingle(),
            ClickCount = reader.ReadByte(),
            Modifiers = (KeyModifiers)reader.ReadUInt32(),
        };
    }
}

public enum ScrollPhase : byte
{
    None = 0,
    Began = 1,
    Changed = 2,
    Ended = 3,
    Cancelled = 4,
}

public enum MomentumPhase : byte
{
    None = 0,
    Began = 1,
    Changed = 2,
    Ended = 3,
}

/// <summary>
/// Kind 121, 31 bytes. Continuous (trackpad) deltas are points; discrete (wheel) deltas are lines
/// (translation ÷ 10 points). Natural scrolling is already applied by the client.
/// </summary>
public sealed record ScrollEvent : IBinaryMessage
{
    MessageKind IMessage.Kind => MessageKind.ScrollEvent;
    public required ScrollPhase Phase { get; init; }
    public MomentumPhase Momentum { get; init; }
    public required bool IsContinuous { get; init; }
    public required float DeltaX { get; init; }
    public required float DeltaY { get; init; }
    public required float X { get; init; }
    public required float Y { get; init; }
    /// <summary>Points per second, only on <see cref="ScrollPhase.Ended"/>.</summary>
    public float VelocityX { get; init; }
    public float VelocityY { get; init; }
    public KeyModifiers Modifiers { get; init; }

    public int EncodedLength => 31;

    public void Encode(Span<byte> destination)
    {
        var writer = new LittleEndianWriter(destination);
        writer.Write((byte)Phase);
        writer.Write((byte)Momentum);
        writer.Write(IsContinuous);
        writer.Write(DeltaX);
        writer.Write(DeltaY);
        writer.Write(X);
        writer.Write(Y);
        writer.Write(VelocityX);
        writer.Write(VelocityY);
        writer.Write((uint)Modifiers);
    }

    public static ScrollEvent Decode(ReadOnlySpan<byte> payload)
    {
        var reader = new LittleEndianReader(payload);
        return new ScrollEvent
        {
            Phase = reader.ReadEnum<ScrollPhase>(),
            Momentum = reader.ReadEnum<MomentumPhase>(),
            IsContinuous = reader.ReadBool(),
            DeltaX = reader.ReadSingle(),
            DeltaY = reader.ReadSingle(),
            X = reader.ReadSingle(),
            Y = reader.ReadSingle(),
            VelocityX = reader.ReadSingle(),
            VelocityY = reader.ReadSingle(),
            Modifiers = (KeyModifiers)reader.ReadUInt32(),
        };
    }
}

public enum StylusPhase : byte
{
    Hover = 0,
    Down = 1,
    Move = 2,
    Up = 3,
    Leave = 4,
}

/// <summary>
/// Kind 125, 26 bytes: an Apple Pencil sample with pressure (0…1), altitude and azimuth (radians).
/// Only sent to hosts with <see cref="HostCapabilities.Stylus"/>, which this one doesn't offer.
/// </summary>
public sealed record StylusEvent : IBinaryMessage
{
    MessageKind IMessage.Kind => MessageKind.StylusEvent;
    public required StylusPhase Phase { get; init; }
    public required float X { get; init; }
    public required float Y { get; init; }
    public required float Pressure { get; init; }
    public required float Altitude { get; init; }
    public required float Azimuth { get; init; }
    public byte ClickCount { get; init; } = 1;
    public KeyModifiers Modifiers { get; init; }

    public int EncodedLength => 26;

    public void Encode(Span<byte> destination)
    {
        var writer = new LittleEndianWriter(destination);
        writer.Write((byte)Phase);
        writer.Write(X);
        writer.Write(Y);
        writer.Write(Pressure);
        writer.Write(Altitude);
        writer.Write(Azimuth);
        writer.Write(ClickCount);
        writer.Write((uint)Modifiers);
    }

    public static StylusEvent Decode(ReadOnlySpan<byte> payload)
    {
        var reader = new LittleEndianReader(payload);
        return new StylusEvent
        {
            Phase = reader.ReadEnum<StylusPhase>(),
            X = reader.ReadSingle(),
            Y = reader.ReadSingle(),
            Pressure = reader.ReadSingle(),
            Altitude = reader.ReadSingle(),
            Azimuth = reader.ReadSingle(),
            ClickCount = reader.ReadByte(),
            Modifiers = (KeyModifiers)reader.ReadUInt32(),
        };
    }
}

public enum TouchPhase : byte
{
    Down = 0,
    Move = 1,
    Up = 2,
    Cancel = 3,
}

/// <summary>One finger in a <see cref="TouchEvent"/>, in display points (top-left origin).</summary>
public readonly record struct TouchContact(byte Id, TouchPhase Phase, float X, float Y);

/// <summary>Optional trailing sample timing on a <see cref="TouchEvent"/> (12 bytes).</summary>
public readonly record struct TouchTiming(ulong SampleTimeMicros, uint SampleAgeMicros);

/// <summary>
/// Kind 126, 5 + 10 × count (+ 12 when timed) bytes: every finger down on the picture, each with
/// its phase, the modifiers, and optional <c>sampleTimeMicros u64 | sampleAgeMicros u32</c>.
/// Only sent to hosts with <see cref="HostCapabilities.Touch"/>, which this one doesn't offer.
/// </summary>
public sealed record TouchEvent : IBinaryMessage
{
    /// <summary>More fingers than this in one event is refused as malformed.</summary>
    public const int MaxContacts = 10;
    public const int TimingByteLength = 12;

    MessageKind IMessage.Kind => MessageKind.TouchEvent;
    public required IReadOnlyList<TouchContact> Contacts { get; init; }
    public KeyModifiers Modifiers { get; init; }
    public TouchTiming? Timing { get; init; }

    private int Listed => Math.Min(Contacts.Count, MaxContacts);

    public int EncodedLength => 5 + 10 * Listed + (Timing is null ? 0 : TimingByteLength);

    public void Encode(Span<byte> destination)
    {
        var writer = new LittleEndianWriter(destination);
        writer.Write((byte)Listed);
        for (var index = 0; index < Listed; index++)
        {
            var contact = Contacts[index];
            writer.Write(contact.Id);
            writer.Write((byte)contact.Phase);
            writer.Write(contact.X);
            writer.Write(contact.Y);
        }
        writer.Write((uint)Modifiers);
        if (Timing is { } timing)
        {
            writer.Write(timing.SampleTimeMicros);
            writer.Write(timing.SampleAgeMicros);
        }
    }

    public static TouchEvent Decode(ReadOnlySpan<byte> payload)
    {
        var reader = new LittleEndianReader(payload);
        var count = reader.ReadByte();
        if (count > MaxContacts) throw new WireFormatException($"TouchEvent lists {count} contacts; at most {MaxContacts}.");
        var contacts = new TouchContact[count];
        for (var index = 0; index < count; index++)
            contacts[index] = new TouchContact(reader.ReadByte(), reader.ReadEnum<TouchPhase>(), reader.ReadSingle(), reader.ReadSingle());
        var modifiers = (KeyModifiers)reader.ReadUInt32();
        TouchTiming? timing = reader.Remaining switch
        {
            0 => null,
            TimingByteLength => new TouchTiming(reader.ReadUInt64(), reader.ReadUInt32()),
            _ => throw new WireFormatException($"TouchEvent has {reader.Remaining} trailing bytes; expected 0 or {TimingByteLength}."),
        };
        return new TouchEvent { Contacts = contacts, Modifiers = modifiers, Timing = timing };
    }
}

/// <summary>Kind 122, 8 bytes. <see cref="KeyCode"/> is a <b>macOS virtual key code (kVK)</b>, not a HID usage.</summary>
public sealed record KeyEvent : IBinaryMessage
{
    MessageKind IMessage.Kind => MessageKind.KeyEvent;
    public required ushort KeyCode { get; init; }
    public required bool IsDown { get; init; }
    public KeyModifiers Modifiers { get; init; }
    public bool IsRepeat { get; init; }

    public int EncodedLength => 8;

    public void Encode(Span<byte> destination)
    {
        var writer = new LittleEndianWriter(destination);
        writer.Write(KeyCode);
        writer.Write(IsDown);
        writer.Write((uint)Modifiers);
        writer.Write(IsRepeat);
    }

    public static KeyEvent Decode(ReadOnlySpan<byte> payload)
    {
        var reader = new LittleEndianReader(payload);
        return new KeyEvent
        {
            KeyCode = reader.ReadUInt16(),
            IsDown = reader.ReadBool(),
            Modifiers = (KeyModifiers)reader.ReadUInt32(),
            IsRepeat = reader.ReadBool(),
        };
    }
}

/// <summary>Kind 102: <c>seq u64 | captureNanos u64 | frameCount u16 | opus…</c>. The PC's sound, 10 ms per packet.</summary>
public sealed record AudioPacket : IBinaryMessage
{
    public const int HeaderLength = 18;
    MessageKind IMessage.Kind => MessageKind.AudioPacket;
    public required ulong Sequence { get; init; }
    public required ulong CaptureNanos { get; init; }
    public required ushort FrameCount { get; init; }
    public required ReadOnlyMemory<byte> Data { get; init; }

    public int EncodedLength => HeaderLength + Data.Length;

    public void Encode(Span<byte> destination)
    {
        var writer = new LittleEndianWriter(destination);
        writer.Write(Sequence);
        writer.Write(CaptureNanos);
        writer.Write(FrameCount);
        writer.WriteBytes(Data.Span);
    }

    public static AudioPacket Decode(ReadOnlyMemory<byte> payload)
    {
        var reader = new LittleEndianReader(payload.Span);
        return new AudioPacket
        {
            Sequence = reader.ReadUInt64(),
            CaptureNanos = reader.ReadUInt64(),
            FrameCount = reader.ReadUInt16(),
            Data = payload[reader.Offset..],
        };
    }
}

/// <summary>Kind 123: <c>dictationID 16 B | seq u32 | format u8 | pcm…</c>. Parse-only on Windows v1.</summary>
public sealed record MicAudio : IBinaryMessage
{
    public const int HeaderLength = 21;
    MessageKind IMessage.Kind => MessageKind.MicAudio;
    public required Guid DictationId { get; init; }
    public required uint Sequence { get; init; }
    public MicAudioFormat Format { get; init; } = MicAudioFormat.Pcm16LE16k;
    public required ReadOnlyMemory<byte> Samples { get; init; }

    public int EncodedLength => HeaderLength + Samples.Length;

    public void Encode(Span<byte> destination)
    {
        var writer = new LittleEndianWriter(destination);
        writer.WriteUuid(DictationId);
        writer.Write(Sequence);
        writer.Write((byte)Format);
        writer.WriteBytes(Samples.Span);
    }

    public static MicAudio Decode(ReadOnlyMemory<byte> payload)
    {
        var reader = new LittleEndianReader(payload.Span);
        return new MicAudio
        {
            DictationId = reader.ReadUuid(),
            Sequence = reader.ReadUInt32(),
            Format = reader.ReadEnum<MicAudioFormat>(),
            Samples = payload[reader.Offset..],
        };
    }
}

/// <summary>Kind 127: <c>streamID 16 B | seq u32 | sampleRate u32 | pcm16le mono…</c>. Parse-only on Windows v1.</summary>
public sealed record LiveMicAudio : IBinaryMessage
{
    public const int HeaderLength = 24;
    public const int MaxPayloadBytes = 16_384;
    public const int MaxPcmBytes = MaxPayloadBytes - HeaderLength;

    MessageKind IMessage.Kind => MessageKind.LiveMicAudio;
    public required Guid StreamId { get; init; }
    public required uint Sequence { get; init; }
    public required uint SampleRate { get; init; }
    public required ReadOnlyMemory<byte> Pcm16 { get; init; }

    public int EncodedLength => HeaderLength + Pcm16.Length;

    public void Encode(Span<byte> destination)
    {
        var writer = new LittleEndianWriter(destination);
        writer.WriteUuid(StreamId);
        writer.Write(Sequence);
        writer.Write(SampleRate);
        writer.WriteBytes(Pcm16.Span);
    }

    public static LiveMicAudio Decode(ReadOnlyMemory<byte> payload)
    {
        if (payload.Length > MaxPayloadBytes)
            throw new WireFormatException($"LiveMicAudio payload {payload.Length} exceeds {MaxPayloadBytes} bytes.");
        var reader = new LittleEndianReader(payload.Span);
        var streamId = reader.ReadUuid();
        var sequence = reader.ReadUInt32();
        var sampleRate = reader.ReadUInt32();
        var pcm = payload[reader.Offset..];
        if ((pcm.Length & 1) != 0)
            throw new WireFormatException($"LiveMicAudio PCM byte count {pcm.Length} must be even.");
        return new LiveMicAudio
        {
            StreamId = streamId,
            Sequence = sequence,
            SampleRate = sampleRate,
            Pcm16 = pcm,
        };
    }
}

/// <summary>
/// Kinds 103 (host → client) and 124 (client → host): <c>id 16 B (RFC order) | offset u64 | bytes</c>.
/// </summary>
public sealed record FileChunk : IBinaryMessage
{
    public const int HeaderLength = 24;
    /// <summary>What senders put in one chunk: 256 KiB, except the last.</summary>
    public const int StandardSize = 256 * 1024;

    /// <summary>True for <see cref="MessageKind.FileChunkToHost"/> (124), false for <see cref="MessageKind.FileChunkToClient"/> (103).</summary>
    public required bool ToHost { get; init; }
    public MessageKind Kind => ToHost ? MessageKind.FileChunkToHost : MessageKind.FileChunkToClient;
    public required Guid Id { get; init; }
    public required ulong Offset { get; init; }
    public required ReadOnlyMemory<byte> Data { get; init; }

    public int EncodedLength => HeaderLength + Data.Length;

    public void Encode(Span<byte> destination)
    {
        var writer = new LittleEndianWriter(destination);
        writer.WriteUuid(Id);
        writer.Write(Offset);
        writer.WriteBytes(Data.Span);
    }

    public static FileChunk Decode(ReadOnlyMemory<byte> payload, bool toHost)
    {
        var reader = new LittleEndianReader(payload.Span);
        return new FileChunk
        {
            ToHost = toHost,
            Id = reader.ReadUuid(),
            Offset = reader.ReadUInt64(),
            Data = payload[reader.Offset..],
        };
    }
}
