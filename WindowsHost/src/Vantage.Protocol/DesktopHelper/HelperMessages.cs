using System.Buffers;
using System.Buffers.Binary;
using System.Text;
using Vantage.Protocol.Input;
using Vantage.Protocol.Messages;

namespace Vantage.Protocol.DesktopHelper;

/// <summary>
/// The local pipe between Casement Host (in the signed-in user's session) and the desktop helper
/// that Casement Host Service starts as SYSTEM in the same session. The helper shows and controls
/// Windows' secure desktop (the lock screen, administrator prompts, Ctrl+Alt+Del) and apps that run
/// as administrator, which Windows keeps out of reach of a process running as the user.
/// </summary>
/// <remarks>
/// Framing: a little-endian <c>u32</c> payload length, a <c>u8</c> kind, then the payload. Strings
/// are a <c>u16</c> byte count and UTF-8. Nothing here is on the network: the host is the only
/// thing devices talk to, and it relays.
/// <list type="number">
/// <item>The host connects to <see cref="PipeName"/> and sends <see cref="HelperHello"/> with a fresh
/// nonce. The helper answers <see cref="HelperWelcome"/>, signing the nonce with the key Casement
/// Host Service made when it was installed (<see cref="HelperProof"/>); the host checks it against
/// the public half in Program Files, which a program running as the user can't change, so nothing
/// else can pose as the helper by taking the pipe's name first.</item>
/// <item>The helper sends <see cref="HelperDesktop"/> at once and whenever the input desktop
/// changes.</item>
/// <item>The host sends <see cref="HelperInput"/> (the same events it would give <c>SendInput</c>),
/// and <see cref="HelperStartCapture"/>/<see cref="HelperStopCapture"/> while the secure desktop is
/// up; the helper answers with <see cref="HelperFrame"/>s (only the changed areas after the first)
/// until it stops or <see cref="HelperCaptureStopped"/>.</item>
/// <item>From version 2, the host sends <see cref="HelperBringToConsole"/> when a device is connected
/// and the session is parked (Remote Desktop took it off the PC's screen and left); the helper puts
/// it back on the console, locked. There is no answer: the host sees where its session is.</item>
/// <item>From version 4, the host sends <see cref="HelperTouch"/> for fingers that land on the secure
/// desktop or an administrator app; the helper keeps resting fingers alive itself.</item>
/// </list>
/// Versions: the host says the newest it speaks, the helper answers with the lower of that and its
/// own, and each side keeps to the version agreed. A version 1 helper hangs up on any other hello,
/// so a host that hears version 1 back connects again saying 1.
/// </remarks>
public static class HelperPipe
{
    /// <summary>The newest version this build speaks. 2 added <see cref="HelperBringToConsole"/>; 3 added relative/cursor-less mouse actions; 4 added <see cref="HelperTouch"/>.</summary>
    public const uint Version = 4;

    /// <summary>The oldest version this build still speaks (Host 1.8's helper).</summary>
    public const uint MinVersion = 1;

    /// <summary>The first version whose helper takes <see cref="HelperBringToConsole"/>.</summary>
    public const uint ConsoleReturnVersion = 2;

    /// <summary>The first version whose helper takes <see cref="InputActionType.MouseMoveRelative"/> and <see cref="InputActionType.MouseButtonHere"/>.</summary>
    public const uint RelativeInputVersion = 3;

    /// <summary>The first version whose helper takes <see cref="HelperTouch"/>.</summary>
    public const uint TouchVersion = 4;

    /// <summary>
    /// Downgrades <see cref="InputActionType.MouseMoveRelative"/> and <see cref="InputActionType.MouseButtonHere"/>
    /// to absolute <c>MouseMove</c>/<c>MouseButton</c> actions for a v1/v2 helper using <paramref name="cursorPos"/>.
    /// Returns null when the batch contains v3-only actions and <paramref name="cursorPos"/> is unavailable
    /// (for example on the secure desktop, so the older helper pipe is never broken by unknown action types).
    /// </summary>
    public static InputAction[]? PrepareInputForVersion(ReadOnlySpan<InputAction> actions, uint agreedVersion, (int X, int Y)? cursorPos)
    {
        if (agreedVersion >= RelativeInputVersion) return actions.ToArray();
        var needsDowngrade = false;
        for (var i = 0; i < actions.Length; i++)
        {
            if (actions[i].Type is InputActionType.MouseMoveRelative or InputActionType.MouseButtonHere)
            {
                needsDowngrade = true;
                break;
            }
        }
        if (!needsDowngrade) return actions.ToArray();
        if (cursorPos is not { } pos) return null;
        var (cx, cy) = pos;
        var converted = new InputAction[actions.Length];
        for (var i = 0; i < actions.Length; i++)
        {
            var action = actions[i];
            switch (action.Type)
            {
                case InputActionType.MouseMoveRelative:
                    cx += action.X;
                    cy += action.Y;
                    converted[i] = InputAction.MoveTo(cx, cy);
                    break;
                case InputActionType.MouseButtonHere:
                    converted[i] = InputAction.MouseButtonAt(action.Button, action.IsDown, cx, cy);
                    break;
                default:
                    if (action.HasCoordinates) (cx, cy) = (action.X, action.Y);
                    converted[i] = action;
                    break;
            }
        }
        return converted;
    }

    /// <summary>The version a helper speaks with a host that said <paramref name="hostVersion"/>.</summary>
    public static uint Agreed(uint hostVersion) => Math.Min(hostVersion, Version);

    /// <summary>The pipe for a Windows session (one helper per signed-in console session).</summary>
    public static string PipeName(uint sessionId) => $"CasementHostDesktop-{sessionId}";

    /// <summary>The largest payload either side accepts (a strip of a frame is cut to fit).</summary>
    public const int MaxPayload = 16 * 1024 * 1024;

    /// <summary>The pixel bytes one <see cref="HelperFrameStrip"/> carries at most.</summary>
    public const int MaxStripBytes = 8 * 1024 * 1024;
}

/// <summary>Message kinds on the helper pipe.</summary>
public enum HelperMessageKind : byte
{
    Hello = 1,
    StartCapture = 2,
    StopCapture = 3,
    Input = 4,
    BringToConsole = 5,
    Touch = 6,
    Welcome = 101,
    Desktop = 102,
    Frame = 103,
    CaptureStopped = 104,
}

/// <summary>Which desktop has the keyboard and mouse.</summary>
public enum HelperDesktopKind : byte
{
    /// <summary>The user's own desktop ("Default").</summary>
    Default = 0,
    /// <summary>The secure desktop ("Winlogon"): the lock screen, an administrator prompt, Ctrl+Alt+Del.</summary>
    Secure = 1,
    /// <summary>Another desktop (the screen saver's) or one that couldn't be read.</summary>
    Other = 2,
}

/// <summary>A message on the helper pipe.</summary>
public abstract record HelperMessage
{
    public abstract HelperMessageKind Kind { get; }
}

/// <summary>Host → helper, first: its protocol version and a nonce for the helper to sign.</summary>
public sealed record HelperHello(uint Version, byte[] Nonce) : HelperMessage
{
    public override HelperMessageKind Kind => HelperMessageKind.Hello;
}

/// <summary>Helper → host, in answer: its version, its build, and its signature over <see cref="HelperProof.Transcript"/>.</summary>
public sealed record HelperWelcome(uint Version, string Build, byte[] Signature) : HelperMessage
{
    public override HelperMessageKind Kind => HelperMessageKind.Welcome;
}

/// <summary>Host → helper: capture the monitor with this GDI name (<c>\\.\DISPLAY1</c>), at most this often.</summary>
public sealed record HelperStartCapture(string MonitorDevice, uint MaxFps) : HelperMessage
{
    public override HelperMessageKind Kind => HelperMessageKind.StartCapture;
}

/// <summary>Host → helper: stop capturing.</summary>
public sealed record HelperStopCapture : HelperMessage
{
    public override HelperMessageKind Kind => HelperMessageKind.StopCapture;
}

/// <summary>Host → helper: inject these on the input desktop, as one batch.</summary>
public sealed record HelperInput(InputAction[] Actions) : HelperMessage
{
    public override HelperMessageKind Kind => HelperMessageKind.Input;
}

/// <summary>
/// Host → helper (version 2): this session is parked and a device wants its screen; put it back on
/// the PC's screen, locked. Ignored when the session isn't parked or someone else is at the PC.
/// </summary>
public sealed record HelperBringToConsole : HelperMessage
{
    public override HelperMessageKind Kind => HelperMessageKind.BringToConsole;
}

/// <summary>Host → helper (version 4): every finger, in virtual-desktop pixels; none cancels the ones still down.</summary>
public sealed record HelperTouch(TouchPoint[] Contacts) : HelperMessage
{
    public override HelperMessageKind Kind => HelperMessageKind.Touch;
}

/// <summary>Helper → host: the input desktop now.</summary>
public sealed record HelperDesktop(HelperDesktopKind Desktop) : HelperMessage
{
    public override HelperMessageKind Kind => HelperMessageKind.Desktop;
}

/// <summary>Helper → host: a frame, as the areas that changed (the whole screen first).</summary>
/// <param name="Width">The monitor's width in pixels.</param>
/// <param name="Height">Its height.</param>
/// <param name="TimestampNanos">When it was captured, on the shared QPC clock (<c>HostClock</c>).</param>
/// <param name="Strips">The changed areas' pixels (BGRA, rows packed).</param>
/// <param name="IsLastPart">
/// A frame too big for one message comes in several (<see cref="HelperFrames.Split"/>); only the
/// last completes it, so the receiver shows it then and never half a frame.
/// </param>
public sealed record HelperFrame(int Width, int Height, ulong TimestampNanos, HelperFrameStrip[] Strips, bool IsLastPart = true) : HelperMessage
{
    public override HelperMessageKind Kind => HelperMessageKind.Frame;
}

/// <summary>One changed rectangle's BGRA pixels, <c>Width × 4</c> bytes a row.</summary>
public sealed record HelperFrameStrip(int X, int Y, int Width, int Height, byte[] Pixels);

/// <summary>Helper → host: capture ended by itself (the reason is logged).</summary>
public sealed record HelperCaptureStopped(string Reason) : HelperMessage
{
    public override HelperMessageKind Kind => HelperMessageKind.CaptureStopped;
}

/// <summary>The helper proving it's the one Casement Host Service installed.</summary>
public static class HelperProof
{
    private static readonly byte[] s_domain = "casement-desktop-helper-v1"u8.ToArray();

    /// <summary>What the helper signs: a fixed label, the session id and the host's nonce.</summary>
    public static byte[] Transcript(uint sessionId, ReadOnlySpan<byte> nonce)
    {
        var transcript = new byte[s_domain.Length + 4 + nonce.Length];
        s_domain.CopyTo(transcript, 0);
        BinaryPrimitives.WriteUInt32LittleEndian(transcript.AsSpan(s_domain.Length), sessionId);
        nonce.CopyTo(transcript.AsSpan(s_domain.Length + 4));
        return transcript;
    }
}

/// <summary>Reads and writes helper messages on a stream (one reader, writes serialised by the caller or <see cref="HelperChannel"/>).</summary>
public static class HelperCodec
{
    private const int InputSize = 20;

    /// <summary>The frame for <paramref name="message"/>: length, kind, payload.</summary>
    public static byte[] Encode(HelperMessage message)
    {
        if (message is HelperFrame frame) return EncodeFrame(frame);

        using var payload = new MemoryStream();
        using (var writer = new BinaryWriter(payload, Encoding.UTF8, leaveOpen: true))
        {
            switch (message)
            {
                case HelperHello hello:
                    writer.Write(hello.Version);
                    WriteBytes(writer, hello.Nonce);
                    break;
                case HelperWelcome welcome:
                    writer.Write(welcome.Version);
                    WriteString(writer, welcome.Build);
                    WriteBytes(writer, welcome.Signature);
                    break;
                case HelperStartCapture start:
                    WriteString(writer, start.MonitorDevice);
                    writer.Write(start.MaxFps);
                    break;
                case HelperStopCapture:
                case HelperBringToConsole:
                    break;
                case HelperInput input:
                    writer.Write((ushort)input.Actions.Length);
                    foreach (var action in input.Actions) WriteAction(writer, action);
                    break;
                case HelperTouch touch:
                    if (touch.Contacts.Length > TouchEvent.MaxContacts) throw new ArgumentException("Too many fingers.", nameof(message));
                    writer.Write((byte)touch.Contacts.Length);
                    foreach (var contact in touch.Contacts)
                    {
                        writer.Write(contact.Id);
                        writer.Write((byte)contact.Phase);
                        writer.Write(contact.X);
                        writer.Write(contact.Y);
                    }
                    break;
                case HelperDesktop desktop:
                    writer.Write((byte)desktop.Desktop);
                    break;
                case HelperCaptureStopped stopped:
                    WriteString(writer, stopped.Reason);
                    break;
                default:
                    throw new ArgumentException($"Unknown helper message {message.GetType().Name}.", nameof(message));
            }
        }
        if (payload.Length > HelperPipe.MaxPayload) throw new ArgumentException("Helper message too large.", nameof(message));
        var frameBytes = new byte[5 + payload.Length];
        BinaryPrimitives.WriteUInt32LittleEndian(frameBytes, (uint)payload.Length);
        frameBytes[4] = (byte)message.Kind;
        payload.GetBuffer().AsSpan(0, (int)payload.Length).CopyTo(frameBytes.AsSpan(5));
        return frameBytes;
    }

    private const int FrameHeaderBytes = 19; // Width(4) + Height(4) + Timestamp(8) + IsLastPart(1) + Count(2)
    private const int StripHeaderBytes = 16; // X(4) + Y(4) + Width(4) + Height(4)

    internal readonly record struct StripSlice(int X, int Y, int Width, int Height, byte[] Source, int Offset, int Length);

    private static byte[] EncodeFrame(HelperFrame frame)
    {
        var payloadLength = MeasureFramePayload(frame.Strips);
        var frameBytes = new byte[5 + payloadLength];
        WriteFramePayload(frameBytes, frame.Width, frame.Height, frame.TimestampNanos, frame.IsLastPart, frame.Strips, payloadLength);
        return frameBytes;
    }

    internal static int MeasureFramePayload(IReadOnlyList<HelperFrameStrip> strips)
    {
        long payloadLength = FrameHeaderBytes;
        for (var i = 0; i < strips.Count; i++)
        {
            var strip = strips[i];
            if (strip.Pixels.Length != (long)strip.Width * strip.Height * 4)
                throw new ArgumentException("A strip's pixels must be width × height × 4 bytes.", nameof(strips));
            payloadLength += StripHeaderBytes + strip.Pixels.Length;
            if (payloadLength > HelperPipe.MaxPayload) throw new ArgumentException("Helper message too large.", nameof(strips));
        }
        return (int)payloadLength;
    }

    internal static int MeasureFramePayload(IReadOnlyList<StripSlice> strips)
    {
        long payloadLength = FrameHeaderBytes;
        for (var i = 0; i < strips.Count; i++)
        {
            var strip = strips[i];
            if (strip.Length != (long)strip.Width * strip.Height * 4)
                throw new ArgumentException("A strip's pixels must be width × height × 4 bytes.", nameof(strips));
            payloadLength += StripHeaderBytes + strip.Length;
            if (payloadLength > HelperPipe.MaxPayload) throw new ArgumentException("Helper message too large.", nameof(strips));
        }
        return (int)payloadLength;
    }

    internal static void WriteFramePayload(Span<byte> destination, int width, int height, ulong timestampNanos, bool isLastPart,
                                           IReadOnlyList<HelperFrameStrip> strips, int payloadLength)
    {
        var pos = WriteFrameEnvelope(destination, width, height, timestampNanos, isLastPart, strips.Count, payloadLength);
        for (var i = 0; i < strips.Count; i++)
        {
            var strip = strips[i];
            BinaryPrimitives.WriteInt32LittleEndian(destination[pos..], strip.X);
            BinaryPrimitives.WriteInt32LittleEndian(destination[(pos + 4)..], strip.Y);
            BinaryPrimitives.WriteInt32LittleEndian(destination[(pos + 8)..], strip.Width);
            BinaryPrimitives.WriteInt32LittleEndian(destination[(pos + 12)..], strip.Height);
            pos += StripHeaderBytes;
            strip.Pixels.CopyTo(destination[pos..]);
            pos += strip.Pixels.Length;
        }
    }

    internal static void WriteFramePayload(Span<byte> destination, int width, int height, ulong timestampNanos, bool isLastPart,
                                           IReadOnlyList<StripSlice> strips, int payloadLength)
    {
        var pos = WriteFrameEnvelope(destination, width, height, timestampNanos, isLastPart, strips.Count, payloadLength);
        for (var i = 0; i < strips.Count; i++)
        {
            var strip = strips[i];
            BinaryPrimitives.WriteInt32LittleEndian(destination[pos..], strip.X);
            BinaryPrimitives.WriteInt32LittleEndian(destination[(pos + 4)..], strip.Y);
            BinaryPrimitives.WriteInt32LittleEndian(destination[(pos + 8)..], strip.Width);
            BinaryPrimitives.WriteInt32LittleEndian(destination[(pos + 12)..], strip.Height);
            pos += StripHeaderBytes;
            strip.Source.AsSpan(strip.Offset, strip.Length).CopyTo(destination[pos..]);
            pos += strip.Length;
        }
    }

    private static int WriteFrameEnvelope(Span<byte> destination, int width, int height, ulong timestampNanos, bool isLastPart,
                                          int stripCount, int payloadLength)
    {
        BinaryPrimitives.WriteUInt32LittleEndian(destination, (uint)payloadLength);
        destination[4] = (byte)HelperMessageKind.Frame;
        BinaryPrimitives.WriteInt32LittleEndian(destination[5..], width);
        BinaryPrimitives.WriteInt32LittleEndian(destination[9..], height);
        BinaryPrimitives.WriteUInt64LittleEndian(destination[13..], timestampNanos);
        destination[21] = isLastPart ? (byte)1 : (byte)0;
        BinaryPrimitives.WriteUInt16LittleEndian(destination[22..], (ushort)stripCount);
        return 5 + FrameHeaderBytes;
    }

    /// <summary>The next message, or null at the end of the stream. Throws <see cref="InvalidDataException"/> on garbage.</summary>
    public static async Task<HelperMessage?> ReadAsync(Stream stream, CancellationToken cancellationToken)
    {
        var header = ArrayPool<byte>.Shared.Rent(5);
        uint length;
        HelperMessageKind kind;
        try
        {
            if (!await ReadExactlyOrEndAsync(stream, header.AsMemory(0, 5), cancellationToken).ConfigureAwait(false)) return null;
            length = BinaryPrimitives.ReadUInt32LittleEndian(header);
            kind = (HelperMessageKind)header[4];
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(header);
        }
        if (length > HelperPipe.MaxPayload) throw new InvalidDataException($"Helper message of {length} bytes is too large.");
        if (length == 0) return Decode(kind, []);
        var payload = ArrayPool<byte>.Shared.Rent((int)length);
        try
        {
            if (!await ReadExactlyOrEndAsync(stream, payload.AsMemory(0, (int)length), cancellationToken).ConfigureAwait(false))
                throw new InvalidDataException("The helper pipe ended inside a message.");
            return DecodeBuffer(kind, payload, (int)length);
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(payload, clearArray: true);
        }
    }

    /// <summary>A message from its kind and payload.</summary>
    public static HelperMessage Decode(HelperMessageKind kind, byte[] payload) => DecodeBuffer(kind, payload, payload.Length);

    private static HelperMessage DecodeBuffer(HelperMessageKind kind, byte[] payload, int length)
    {
        try
        {
            using var reader = new BinaryReader(new MemoryStream(payload, 0, length, writable: false), Encoding.UTF8);
            HelperMessage message = kind switch
            {
                HelperMessageKind.Hello => new HelperHello(reader.ReadUInt32(), ReadBytes(reader)),
                HelperMessageKind.Welcome => new HelperWelcome(reader.ReadUInt32(), ReadString(reader), ReadBytes(reader)),
                HelperMessageKind.StartCapture => new HelperStartCapture(ReadString(reader), reader.ReadUInt32()),
                HelperMessageKind.StopCapture => new HelperStopCapture(),
                HelperMessageKind.Input => ReadInput(reader),
                HelperMessageKind.BringToConsole => new HelperBringToConsole(),
                HelperMessageKind.Touch => ReadTouch(reader),
                HelperMessageKind.Desktop => new HelperDesktop((HelperDesktopKind)reader.ReadByte()),
                HelperMessageKind.Frame => ReadFrame(reader),
                HelperMessageKind.CaptureStopped => new HelperCaptureStopped(ReadString(reader)),
                _ => throw new InvalidDataException($"Unknown helper message kind {(byte)kind}."),
            };
            if (reader.BaseStream.Position != length) throw new InvalidDataException($"Extra bytes after helper message {kind}.");
            return message;
        }
        catch (EndOfStreamException ex)
        {
            throw new InvalidDataException($"Helper message {kind} is cut short.", ex);
        }
    }

    private static HelperInput ReadInput(BinaryReader reader)
    {
        var count = reader.ReadUInt16();
        if (count * InputSize != reader.BaseStream.Length - reader.BaseStream.Position)
            throw new InvalidDataException("Helper input has the wrong length.");
        var actions = new InputAction[count];
        for (var i = 0; i < count; i++) actions[i] = ReadAction(reader);
        return new HelperInput(actions);
    }

    private static HelperTouch ReadTouch(BinaryReader reader)
    {
        var count = reader.ReadByte();
        if (count > TouchEvent.MaxContacts) throw new InvalidDataException("Too many fingers in a helper message.");
        var contacts = new TouchPoint[count];
        for (var i = 0; i < count; i++)
        {
            var id = reader.ReadByte();
            var phase = (TouchPhase)reader.ReadByte();
            if (phase > TouchPhase.Cancel) throw new InvalidDataException("Unknown touch phase in a helper message.");
            contacts[i] = new TouchPoint(id, phase, reader.ReadInt32(), reader.ReadInt32());
        }
        return new HelperTouch(contacts);
    }

    private static HelperFrame ReadFrame(BinaryReader reader)
    {
        var width = reader.ReadInt32();
        var height = reader.ReadInt32();
        var timestamp = reader.ReadUInt64();
        var isLastPart = reader.ReadBoolean();
        var count = reader.ReadUInt16();
        if (width <= 0 || height <= 0) throw new InvalidDataException("Helper frame has no size.");
        var strips = new HelperFrameStrip[count];
        for (var i = 0; i < count; i++)
        {
            var x = reader.ReadInt32();
            var y = reader.ReadInt32();
            var w = reader.ReadInt32();
            var h = reader.ReadInt32();
            if (x < 0 || y < 0 || w <= 0 || h <= 0 || x + (long)w > width || y + (long)h > height)
                throw new InvalidDataException("Helper frame strip lies outside the frame.");
            var bytes = (long)w * h * 4;
            if (bytes > reader.BaseStream.Length - reader.BaseStream.Position) throw new InvalidDataException("Helper frame strip is cut short.");
            strips[i] = new HelperFrameStrip(x, y, w, h, reader.ReadBytes((int)bytes));
        }
        return new HelperFrame(width, height, timestamp, strips, isLastPart);
    }

    private static void WriteAction(BinaryWriter writer, in InputAction action)
    {
        writer.Write((byte)action.Type);
        writer.Write((byte)action.Button);
        writer.Write((byte)((action.IsDown ? 1 : 0) | (action.IsExtended ? 2 : 0)));
        writer.Write((byte)0);
        writer.Write(action.X);
        writer.Write(action.Y);
        writer.Write(action.WheelDelta);
        writer.Write(action.ScanCode);
        writer.Write((ushort)action.Unicode);
    }

    private static InputAction ReadAction(BinaryReader reader)
    {
        var type = (InputActionType)reader.ReadByte();
        var button = (MouseButton)reader.ReadByte();
        var flags = reader.ReadByte();
        reader.ReadByte();
        if (type > InputActionType.MouseButtonHere || button > MouseButton.Forward) throw new InvalidDataException("Unknown input in a helper message.");
        return new InputAction
        {
            Type = type,
            Button = button,
            IsDown = (flags & 1) != 0,
            IsExtended = (flags & 2) != 0,
            X = reader.ReadInt32(),
            Y = reader.ReadInt32(),
            WheelDelta = reader.ReadInt32(),
            ScanCode = reader.ReadUInt16(),
            Unicode = (char)reader.ReadUInt16(),
        };
    }

    private static void WriteString(BinaryWriter writer, string value)
    {
        var bytes = Encoding.UTF8.GetBytes(value);
        if (bytes.Length > ushort.MaxValue) throw new ArgumentException("String too long for the helper pipe.");
        writer.Write((ushort)bytes.Length);
        writer.Write(bytes);
    }

    private static string ReadString(BinaryReader reader) => Encoding.UTF8.GetString(reader.ReadBytes(reader.ReadUInt16()));

    private static void WriteBytes(BinaryWriter writer, byte[] value)
    {
        if (value.Length > ushort.MaxValue) throw new ArgumentException("Too many bytes for the helper pipe.");
        writer.Write((ushort)value.Length);
        writer.Write(value);
    }

    private static byte[] ReadBytes(BinaryReader reader)
    {
        var length = reader.ReadUInt16();
        var bytes = reader.ReadBytes(length);
        if (bytes.Length != length) throw new EndOfStreamException();
        return bytes;
    }

    private static async Task<bool> ReadExactlyOrEndAsync(Stream stream, Memory<byte> buffer, CancellationToken cancellationToken)
    {
        var read = 0;
        while (read < buffer.Length)
        {
            var n = await stream.ReadAsync(buffer[read..], cancellationToken).ConfigureAwait(false);
            if (n == 0)
            {
                if (read == 0) return false;
                throw new InvalidDataException("The helper pipe ended inside a message.");
            }
            read += n;
        }
        return true;
    }
}

/// <summary>A helper pipe with serialised writes (any thread may send).</summary>
public sealed class HelperChannel(Stream stream) : IDisposable
{
    private readonly SemaphoreSlim _writeLock = new(1, 1);

    /// <summary>The next message, or null when the other side closed the pipe.</summary>
    public Task<HelperMessage?> ReadAsync(CancellationToken cancellationToken) => HelperCodec.ReadAsync(stream, cancellationToken);

    /// <summary>Sends a message; throws <see cref="IOException"/> once the pipe is gone.</summary>
    public async Task SendAsync(HelperMessage message, CancellationToken cancellationToken = default)
    {
        if (message is HelperFrame frame)
        {
            var payloadLength = HelperCodec.MeasureFramePayload(frame.Strips);
            var total = 5 + payloadLength;
            var rented = ArrayPool<byte>.Shared.Rent(total);
            try
            {
                HelperCodec.WriteFramePayload(rented, frame.Width, frame.Height, frame.TimestampNanos, frame.IsLastPart, frame.Strips, payloadLength);
                await WriteFramedAsync(rented.AsMemory(0, total), cancellationToken).ConfigureAwait(false);
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(rented, clearArray: true);
            }
            return;
        }

        var bytes = HelperCodec.Encode(message);
        await WriteFramedAsync(bytes, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>Sends a frame cut into strips of at most <see cref="HelperPipe.MaxStripBytes"/> each, one message per strip group.</summary>
    public async Task SendFrameAsync(HelperFrame frame, CancellationToken cancellationToken = default)
    {
        await SendFrameAsync(frame, HelperPipe.MaxStripBytes, cancellationToken).ConfigureAwait(false);
    }

    internal async Task SendFrameAsync(HelperFrame frame, int maxStripBytes, CancellationToken cancellationToken = default)
    {
        var batch = new List<HelperCodec.StripSlice>();
        var batchBytes = 0;
        foreach (var strip in frame.Strips)
        {
            if (strip.Width <= 0 || strip.Height <= 0)
                throw new ArgumentException("A strip must have positive dimensions.", nameof(frame));
            var rowBytes = strip.Width * 4;
            if (strip.Pixels.Length != (long)rowBytes * strip.Height)
                throw new ArgumentException("A strip's pixels must be width × height × 4 bytes.", nameof(frame));
            var rowsPerBand = Math.Max(1, maxStripBytes / rowBytes);
            for (var row = 0; row < strip.Height; row += rowsPerBand)
            {
                var rows = Math.Min(rowsPerBand, strip.Height - row);
                var length = rows * rowBytes;
                if (batch.Count > 0 && batchBytes + length > maxStripBytes)
                {
                    await SendFramePartAsync(frame, batch, isLastPart: false, cancellationToken).ConfigureAwait(false);
                    batch.Clear();
                    batchBytes = 0;
                }
                batch.Add(new HelperCodec.StripSlice(strip.X, strip.Y + row, strip.Width, rows, strip.Pixels, row * rowBytes, length));
                batchBytes += length;
            }
        }
        await SendFramePartAsync(frame, batch, isLastPart: true, cancellationToken).ConfigureAwait(false);
    }

    private async Task SendFramePartAsync(HelperFrame frame, List<HelperCodec.StripSlice> batch, bool isLastPart, CancellationToken cancellationToken)
    {
        var payloadLength = HelperCodec.MeasureFramePayload(batch);
        var total = 5 + payloadLength;
        var rented = ArrayPool<byte>.Shared.Rent(total);
        try
        {
            HelperCodec.WriteFramePayload(rented, frame.Width, frame.Height, frame.TimestampNanos, isLastPart, batch, payloadLength);
            await WriteFramedAsync(rented.AsMemory(0, total), cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(rented, clearArray: true);
        }
    }

    private async Task WriteFramedAsync(ReadOnlyMemory<byte> bytes, CancellationToken cancellationToken)
    {
        await _writeLock.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            await stream.WriteAsync(bytes, cancellationToken).ConfigureAwait(false);
            await stream.FlushAsync(cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            _writeLock.Release();
        }
    }

    public void Dispose()
    {
        stream.Dispose();
        _writeLock.Dispose();
    }
}

/// <summary>Cutting frames to fit the pipe.</summary>
public static class HelperFrames
{
    /// <summary>
    /// <paramref name="frame"/> as messages whose strips add up to at most <paramref name="maxBytes"/>
    /// each, big strips cut into bands of rows. Every message carries the frame's size and time,
    /// and only the last is <see cref="HelperFrame.IsLastPart"/>; the receiver paints them in order.
    /// Pure.
    /// </summary>
    public static IEnumerable<HelperFrame> Split(HelperFrame frame, int maxBytes)
    {
        var batch = new List<HelperFrameStrip>();
        var batchBytes = 0;
        foreach (var strip in frame.Strips)
        {
            var rowBytes = strip.Width * 4;
            var rowsPerBand = Math.Max(1, maxBytes / rowBytes);
            for (var row = 0; row < strip.Height; row += rowsPerBand)
            {
                var rows = Math.Min(rowsPerBand, strip.Height - row);
                var band = rows == strip.Height
                    ? strip
                    : new HelperFrameStrip(strip.X, strip.Y + row, strip.Width, rows, strip.Pixels.AsSpan(row * rowBytes, rows * rowBytes).ToArray());
                var bytes = band.Pixels.Length;
                if (batch.Count > 0 && batchBytes + bytes > maxBytes)
                {
                    yield return frame with { Strips = [.. batch], IsLastPart = false };
                    batch.Clear();
                    batchBytes = 0;
                }
                batch.Add(band);
                batchBytes += bytes;
            }
        }
        yield return frame with { Strips = [.. batch], IsLastPart = true };
    }
}
