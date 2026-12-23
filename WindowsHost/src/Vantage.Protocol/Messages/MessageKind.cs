namespace Vantage.Protocol.Messages;

/// <summary>
/// The payload type of a frame (<c>Messages/MessageKind.swift</c>). Values below 100 are JSON
/// control messages; 100 and up are hand-packed little-endian binary.
/// </summary>
/// <remarks>
/// Swift peers close the connection on a kind they don't know, so the host must never send a kind
/// the client didn't opt into (see the "Windows v1" column in the protocol spec, §3).
/// </remarks>
public enum MessageKind : byte
{
    // Handshake and authentication (JSON)
    Hello = 1,
    Challenge = 2,
    Authenticate = 3,
    AuthResult = 4,

    // Session control (JSON)
    DisplayList = 10,
    SelectDisplay = 11,
    StreamConfig = 12,
    ViewportChanged = 13,
    QualityFeedback = 20,
    /// <summary>Empty payload: never JSON-parse it.</summary>
    RequestKeyframe = 21,
    StreamStats = 22,
    Clipboard = 30,
    HostCommand = 40,
    Ping = 50,
    Pong = 51,
    Disconnect = 52,
    ProtocolError = 53,
    AttachMedia = 60,
    TextInput = 61,
    ModifierState = 62,
    /// <summary>Gated on <c>HostCapabilities.audio</c> (advertised when the PC can capture its sound).</summary>
    AudioRequest = 63,
    /// <summary>Gated on <c>HostCapabilities.dictationEngines</c>; never advertised on Windows v1.</summary>
    DictationControl = 64,
    /// <summary>Gated on <c>HostCapabilities.curtain</c>.</summary>
    CurtainRequest = 65,
    /// <summary>Gated on <c>HostCapabilities.streamPause</c>; not advertised on Windows yet.</summary>
    StreamPause = 66,
    /// <summary>Gated on <c>HostCapabilities.apps</c>; never advertised by this host.</summary>
    AppCommand = 67,
    /// <summary>Gated on <c>HostCapabilities.windowFill</c>/<c>textFocus</c>; never advertised by this host.</summary>
    WindowOptions = 68,
    /// <summary>Gated on <c>HostCapabilities.agents</c>; never advertised by this host.</summary>
    AgentControl = 69,
    CursorShape = 70,
    VideoConfig = 71,
    HostStatus = 72,
    AudioConfig = 73,
    DictationResult = 74,
    /// <summary>Only to a client that said <c>features.curtain</c> or asked.</summary>
    CurtainStatus = 75,
    /// <summary>Only to a client that subscribed with <c>appCommand</c> (never from this host).</summary>
    AppList = 76,
    /// <summary>Only for icons a client asked for (never from this host).</summary>
    AppIcon = 77,
    /// <summary>Only to a client that asked in <c>windowOptions</c> (never from this host).</summary>
    TextFocus = 78,
    /// <summary>Only to a client that said <c>features.agents</c> (never from this host).</summary>
    AgentState = 79,

    // File channel only (JSON)
    FileOffer = 80,
    FileAccept = 81,
    FileComplete = 82,
    FileResult = 83,
    FileCancel = 84,

    // Only on Mac window sessions.
    WindowRequest = 85,
    WindowList = 86,
    /// <summary>Only to a client that asked in <c>windowOptions.reportWindowButtons</c> (never from this host).</summary>
    WindowButtons = 87,
    /// <summary>Gated on <c>HostCapabilities.windowButtons</c>; never advertised by this host.</summary>
    WindowButtonAction = 88,
    /// <summary>Gated on <c>HostCapabilities.liveMic</c>; never advertised by this host.</summary>
    LiveMicControl = 89,
    /// <summary>Only to a client that said <c>features.liveMic</c>; never sent by this host.</summary>
    LiveMicStatus = 90,
    PromptFocus = 91,
    AppFocus = 92,

    // Hot path (binary)
    VideoFrame = 100,
    CursorPosition = 101,
    AudioPacket = 102,
    /// <summary>A file chunk from the host (file channel only).</summary>
    FileChunkToClient = 103,
    /// <summary>A full-RGB still of a still screen; only for clients that said <c>stillFrame</c>. This host never sends it.</summary>
    StillFrame = 104,
    PointerEvent = 120,
    ScrollEvent = 121,
    KeyEvent = 122,
    MicAudio = 123,
    /// <summary>A file chunk from the client (file channel only).</summary>
    FileChunkToHost = 124,
    /// <summary>Apple Pencil samples; only sent to hosts that offer <c>stylus</c>.</summary>
    StylusEvent = 125,
    /// <summary>Fingers as real touches; only sent to hosts that offer <c>touch</c>.</summary>
    TouchEvent = 126,
    /// <summary>Live microphone PCM16LE mono audio; only sent to desktop hosts that offer <c>liveMic</c>.</summary>
    LiveMicAudio = 127,
}

public static class MessageKindExtensions
{
    /// <summary>Kinds from 100 up carry packed binary; the rest carry JSON.</summary>
    public static bool IsBinary(this MessageKind kind) => (byte)kind >= 100;

    /// <summary>The five JSON file kinds and the two chunk kinds: the only ones a file channel carries.</summary>
    public static bool IsFileChannelKind(this MessageKind kind) =>
        kind is >= MessageKind.FileOffer and <= MessageKind.FileCancel
            or MessageKind.FileChunkToClient or MessageKind.FileChunkToHost;
}
