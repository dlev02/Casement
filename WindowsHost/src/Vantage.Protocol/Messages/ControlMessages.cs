using System.Text.Json.Serialization;

namespace Vantage.Protocol.Messages;

// JSON control messages (kinds < 100), mirroring Messages/ControlMessages.swift field for field.
//
// Rules the Swift decoder enforces (spec §5): every key below is exactly the Swift property name;
// a non-optional field must be present and non-null (`required` here, and the serializer respects
// nullable annotations); optional fields are nullable and omitted when null; byte[] is standard
// base64 with padding; enums are their raw strings except KeyModifiers (a number).

/// <summary>A decoded protocol message. <see cref="Kind"/> is the frame kind it travels as.</summary>
public interface IMessage
{
    MessageKind Kind { get; }
}

[JsonConverter(typeof(StrictStringEnumConverter<VideoCodec>))]
public enum VideoCodec
{
    [JsonStringEnumMemberName("h264")] H264,
    [JsonStringEnumMemberName("hevc")] Hevc,
}

[JsonConverter(typeof(StrictStringEnumConverter<QualityPreset>))]
public enum QualityPreset
{
    [JsonStringEnumMemberName("auto")] Auto,
    [JsonStringEnumMemberName("text")] Text,
    [JsonStringEnumMemberName("motion")] Motion,
    [JsonStringEnumMemberName("maximum")] Maximum,
}

[JsonConverter(typeof(StrictStringEnumConverter<AuthStatus>))]
public enum AuthStatus
{
    [JsonStringEnumMemberName("ok")] Ok,
    [JsonStringEnumMemberName("pairingRequired")] PairingRequired,
    [JsonStringEnumMemberName("badPairingCode")] BadPairingCode,
    [JsonStringEnumMemberName("badSignature")] BadSignature,
    [JsonStringEnumMemberName("denied")] Denied,
    [JsonStringEnumMemberName("versionMismatch")] VersionMismatch,
}

[JsonConverter(typeof(StrictStringEnumConverter<HostInputPath>))]
public enum HostInputPath
{
    [JsonStringEnumMemberName("native")] Native,
    [JsonStringEnumMemberName("screenSharingBridge")] ScreenSharingBridge,
}

[JsonConverter(typeof(StrictStringEnumConverter<HostCommand>))]
public enum HostCommand
{
    [JsonStringEnumMemberName("lockScreen")] LockScreen,
    [JsonStringEnumMemberName("sleepDisplay")] SleepDisplay,
    [JsonStringEnumMemberName("wakeDisplay")] WakeDisplay,
    [JsonStringEnumMemberName("releaseAllInput")] ReleaseAllInput,
    [JsonStringEnumMemberName("refreshDisplays")] RefreshDisplays,
    [JsonStringEnumMemberName("restoreDisplays")] RestoreDisplays,
    /// <summary>Starts Siri on a Mac; only sent to a host whose capabilities say <c>siri</c>, which this host never does.</summary>
    [JsonStringEnumMemberName("openSiri")] OpenSiri,
    /// <summary>Opens the Mac's search launcher (Spotlight or Raycast); only sent to a host whose capabilities say <c>search</c>, which this host never does.</summary>
    [JsonStringEnumMemberName("openSearch")] OpenSearch,
}

/// <summary>Modifier bits (an OptionSet in Swift), sent as a plain JSON number and as a u32 in binary.</summary>
[Flags]
[JsonConverter(typeof(KeyModifiersJsonConverter))]
public enum KeyModifiers : uint
{
    None = 0,
    CapsLock = 1 << 0,
    Shift = 1 << 1,
    Control = 1 << 2,
    /// <summary>⌥ Option; Alt on Windows.</summary>
    Option = 1 << 3,
    /// <summary>⌘ Command; the Windows key on Windows (the host maps it literally).</summary>
    Command = 1 << 4,
    /// <summary>Fn; no Windows equivalent (dropped).</summary>
    Function = 1 << 5,
}

// MARK: - Geometry

public sealed record Viewport
{
    [JsonPropertyName("widthPoints")] public required double WidthPoints { get; init; }
    [JsonPropertyName("heightPoints")] public required double HeightPoints { get; init; }
    [JsonPropertyName("scale")] public required double Scale { get; init; }
}

public sealed record DisplayInfo
{
    /// <summary>On Windows, the n in <c>\\.\DISPLAYn</c>.</summary>
    [JsonPropertyName("id")] public required uint Id { get; init; }
    [JsonPropertyName("name")] public required string Name { get; init; }
    [JsonPropertyName("pixelWidth")] public required int PixelWidth { get; init; }
    [JsonPropertyName("pixelHeight")] public required int PixelHeight { get; init; }
    /// <summary><c>round(pixelWidth / scale)</c>; pointer events arrive in this space.</summary>
    [JsonPropertyName("pointWidth")] public required int PointWidth { get; init; }
    [JsonPropertyName("pointHeight")] public required int PointHeight { get; init; }
    /// <summary>On Windows, effective DPI / 96.</summary>
    [JsonPropertyName("scale")] public required double Scale { get; init; }
    /// <summary>Top-left of the monitor in virtual-desktop pixels on Windows.</summary>
    [JsonPropertyName("originX")] public required double OriginX { get; init; }
    [JsonPropertyName("originY")] public required double OriginY { get; init; }
    [JsonPropertyName("isMain")] public required bool IsMain { get; init; }
    [JsonPropertyName("isBuiltIn")] public required bool IsBuiltIn { get; init; }
    [JsonPropertyName("isVirtual")] public required bool IsVirtual { get; init; }
    [JsonPropertyName("refreshRate")] public required double RefreshRate { get; init; }
}

// MARK: - Handshake

public sealed record ClientFeatures
{
    [JsonPropertyName("windowSharing")] public bool? WindowSharing { get; init; }
    [JsonPropertyName("dictation")] public bool? Dictation { get; init; }
    [JsonPropertyName("macAudio")] public bool? MacAudio { get; init; }
    [JsonPropertyName("fileTransfer")] public bool? FileTransfer { get; init; }
    [JsonPropertyName("filesOnly")] public bool? FilesOnly { get; init; }
    /// <summary>The client draws the pointer itself from <c>cursorShape</c>/<c>cursorPosition</c>.</summary>
    [JsonPropertyName("localCursor")] public bool? LocalCursor { get; init; }
    /// <summary>The client understands <c>curtainStatus</c>, so it hears of a curtain already up.</summary>
    [JsonPropertyName("curtain")] public bool? Curtain { get; init; }
    /// <summary>
    /// An input-only session: the device is the computer's trackpad and keyboard, no picture. Signed
    /// as a screen session. This host doesn't offer <see cref="HostCapabilities.InputOnlySessions"/>,
    /// so the client hangs up.
    /// </summary>
    [JsonPropertyName("inputOnly")] public bool? InputOnly { get; init; }
    /// <summary>The client understands <see cref="AgentState"/>. This host never sends it.</summary>
    [JsonPropertyName("agents")] public bool? Agents { get; init; }
    /// <summary>The client shows <see cref="StillFrame"/> over the video. This host never sends it.</summary>
    [JsonPropertyName("stillFrame")] public bool? StillFrame { get; init; }
    /// <summary>The client understands <see cref="LiveMicStatus"/> and streams live mic audio to the host.</summary>
    [JsonPropertyName("liveMic")] public bool? LiveMic { get; init; }
}

public sealed record Hello : IMessage
{
    MessageKind IMessage.Kind => MessageKind.Hello;
    [JsonPropertyName("protocolVersion")] public required ushort ProtocolVersion { get; init; }
    [JsonPropertyName("clientName")] public required string ClientName { get; init; }
    [JsonPropertyName("deviceModel")] public required string DeviceModel { get; init; }
    [JsonPropertyName("appVersion")] public required string AppVersion { get; init; }
    /// <summary>Raw 32-byte Ed25519 public key.</summary>
    [JsonPropertyName("clientPublicKey")] public required byte[] ClientPublicKey { get; init; }
    [JsonPropertyName("supportedCodecs")] public required IReadOnlyList<VideoCodec> SupportedCodecs { get; init; }
    [JsonPropertyName("maxDecodeWidth")] public required int MaxDecodeWidth { get; init; }
    [JsonPropertyName("maxDecodeHeight")] public required int MaxDecodeHeight { get; init; }
    [JsonPropertyName("viewport")] public Viewport? Viewport { get; init; }
    [JsonPropertyName("isReadinessProbe")] public bool? IsReadinessProbe { get; init; }
    [JsonPropertyName("features")] public ClientFeatures? Features { get; init; }
    /// <summary>
    /// 32 random bytes the host signs back in <see cref="Challenge.HostSignature"/>, also bound
    /// into the client's signature (<c>AuthTranscript.ClientBytes</c>). Absent from clients that
    /// predate host authentication, which sign the older transcript.
    /// </summary>
    [JsonPropertyName("clientNonce")] public byte[]? ClientNonce { get; init; }
    /// <summary>
    /// The client's X25519 share for an encrypted connection outside Tailscale (the Mac host's
    /// local-network mode). This host takes tailnet peers only and never answers it.
    /// </summary>
    [JsonPropertyName("clientKeyShare")] public byte[]? ClientKeyShare { get; init; }
    /// <summary>
    /// The id of the pairing link the device scanned or pasted (8 bytes, the Mac host's pairing
    /// QR code). This host shows no link and ignores it, so the device falls back to the code.
    /// </summary>
    [JsonPropertyName("pairingLink")] public byte[]? PairingLink { get; init; }
}

public sealed record Challenge : IMessage
{
    [JsonPropertyName("windowSharing")] public bool? WindowSharing { get; init; }
    MessageKind IMessage.Kind => MessageKind.Challenge;
    [JsonPropertyName("hostName")] public required string HostName { get; init; }
    [JsonPropertyName("hostVersion")] public required string HostVersion { get; init; }
    [JsonPropertyName("hostPublicKey")] public required byte[] HostPublicKey { get; init; }
    /// <summary>32 random bytes from a CSPRNG.</summary>
    [JsonPropertyName("nonce")] public required byte[] Nonce { get; init; }
    [JsonPropertyName("isPaired")] public required bool IsPaired { get; init; }
    /// <summary>Tailnet login of the peer; omitted for probes and files-only sessions.</summary>
    [JsonPropertyName("peerTailnetName")] public string? PeerTailnetName { get; init; }
    /// <summary><see cref="HostPlatforms"/> value; older clients ignore it.</summary>
    [JsonPropertyName("hostPlatform")] public string? HostPlatform { get; init; }
    /// <summary>
    /// Ed25519 signature by <see cref="HostPublicKey"/> over <c>AuthTranscript.HostBytes</c>, which
    /// includes the client's <see cref="Hello.ClientNonce"/>: the host's proof that it holds the
    /// key it names. Sent whenever the hello carried a nonce; the client refuses a host without it.
    /// </summary>
    [JsonPropertyName("hostSignature")] public byte[]? HostSignature { get; init; }
    /// <summary>
    /// The host's X25519 share answering <see cref="Hello.ClientKeyShare"/>; then the signature
    /// covers both shares and every later frame is a sealed record. Never sent by this host.
    /// </summary>
    [JsonPropertyName("hostKeyShare")] public byte[]? HostKeyShare { get; init; }
}

public sealed record Authenticate : IMessage
{
    MessageKind IMessage.Kind => MessageKind.Authenticate;
    /// <summary>
    /// 64-byte Ed25519 signature over the 144-byte client transcript (<c>AuthTranscript.ClientBytes</c>),
    /// or the older 111-byte one from a client whose hello had no <c>clientNonce</c>.
    /// </summary>
    [JsonPropertyName("signature")] public required byte[] Signature { get; init; }
    [JsonPropertyName("pairingCode")] public string? PairingCode { get; init; }
    /// <summary>
    /// The device's proof that it saw the pairing link named in its hello (<see cref="Auth.PairingLinkProof"/>,
    /// 32 bytes). This host shows no link and ignores it.
    /// </summary>
    [JsonPropertyName("pairingProof")] public byte[]? PairingProof { get; init; }
    /// <summary>
    /// The stream a paired device wants for its screen session, a round trip before it could send
    /// <c>selectDisplay</c>. Taking it is said with <see cref="AuthResult.DisplaySelected"/>.
    /// </summary>
    [JsonPropertyName("selectDisplay"), JsonConverter(typeof(OptionalSelectDisplayJsonConverter))] public SelectDisplay? SelectDisplay { get; init; }
}

public sealed record HostCapabilities
{
    [JsonPropertyName("windowSharing")] public bool? WindowSharing { get; init; }
    [JsonPropertyName("codecs")] public required IReadOnlyList<VideoCodec> Codecs { get; init; }
    [JsonPropertyName("canManageVirtualDisplay")] public required bool CanManageVirtualDisplay { get; init; }
    [JsonPropertyName("clipboard")] public required bool Clipboard { get; init; }
    [JsonPropertyName("maxFPS")] public required int MaxFPS { get; init; }
    [JsonPropertyName("dictationEngines")] public IReadOnlyList<string>? DictationEngines { get; init; }
    [JsonPropertyName("audio")] public bool? Audio { get; init; }
    [JsonPropertyName("fileTransfer")] public bool? FileTransfer { get; init; }
    [JsonPropertyName("filesOnlySessions")] public bool? FilesOnlySessions { get; init; }
    /// <summary><see cref="HostPlatforms"/> value; nil means macOS to the client.</summary>
    [JsonPropertyName("platform")] public string? Platform { get; init; }
    /// <summary>
    /// For a client with <c>features.localCursor</c>: the video leaves the pointer out and the host
    /// sends <c>cursorShape</c> and <c>cursorPosition</c> instead.
    /// </summary>
    [JsonPropertyName("cursorShapes")] public bool? CursorShapes { get; init; }
    /// <summary>The host can black out its own screen (<c>curtainRequest</c>).</summary>
    [JsonPropertyName("curtain")] public bool? Curtain { get; init; }
    /// <summary>
    /// The computer's own Natural Scrolling setting, which a device copies into that computer's
    /// toggle. Only Macs send it; this host leaves it out.
    /// </summary>
    [JsonPropertyName("naturalScroll")] public bool? NaturalScroll { get; init; }
    /// <summary>
    /// Whether input reaches apps that run as administrator (Task Manager, installers): false on a
    /// PC whose host isn't elevated, where Windows drops it. Null from Macs and older hosts.
    /// </summary>
    [JsonPropertyName("canControlAdminApps")] public bool? CanControlAdminApps { get; init; }
    /// <summary>Input-only sessions and <see cref="PointerAction.MoveBy"/> (the Mac host only).</summary>
    [JsonPropertyName("inputOnlySessions")] public bool? InputOnlySessions { get; init; }
    /// <summary>The host takes <see cref="StylusEvent"/> (the Mac host only).</summary>
    [JsonPropertyName("stylus")] public bool? Stylus { get; init; }
    /// <summary>The host takes <see cref="StreamPause"/> (the Mac host only; never set here yet).</summary>
    [JsonPropertyName("streamPause")] public bool? StreamPause { get; init; }
    /// <summary>The Apps rail (<see cref="AppCommand"/>; the Mac host only).</summary>
    [JsonPropertyName("apps")] public bool? Apps { get; init; }
    /// <summary>Fill Windows (<see cref="WindowOptions"/>; the Mac host only).</summary>
    [JsonPropertyName("windowFill")] public bool? WindowFill { get; init; }
    /// <summary><see cref="TextFocus"/> reports (the Mac host only).</summary>
    [JsonPropertyName("textFocus")] public bool? TextFocus { get; init; }
    /// <summary>Starts Siri (<see cref="HostCommand.OpenSiri"/>; the Mac host only).</summary>
    [JsonPropertyName("siri")] public bool? Siri { get; init; }
    /// <summary>Opens the Mac's search launcher (<see cref="HostCommand.OpenSearch"/>; the Mac host only).</summary>
    [JsonPropertyName("search")] public bool? Search { get; init; }
    /// <summary>Agents on the computer (<see cref="AgentControl"/>, <see cref="AgentState"/>; the Mac host only).</summary>
    [JsonPropertyName("agents")] public bool? Agents { get; init; }
    /// <summary>
    /// Leaves the pointer out of the picture on request (<see cref="WindowOptions.ShowsCursor"/>; the Mac
    /// host only, where the pointer is drawn into the video).
    /// </summary>
    [JsonPropertyName("cursorVisibility")] public bool? CursorVisibility { get; init; }
    /// <summary>Sends a full-RGB <see cref="StillFrame"/> of a still screen (the Mac host only).</summary>
    [JsonPropertyName("stillFrame")] public bool? StillFrame { get; init; }
    /// <summary>The host takes <see cref="TouchEvent"/> for native touch injection.</summary>
    [JsonPropertyName("touch")] public bool? Touch { get; init; }
    /// <summary>The host accepts optional trailing sample timing bytes on <see cref="TouchEvent"/>.</summary>
    [JsonPropertyName("touchTimestamps")] public bool? TouchTimestamps { get; init; }
    /// <summary>The host reports visible window traffic-light rects and performs verified AXPress (the Mac host only; never set here).</summary>
    [JsonPropertyName("windowButtons")] public bool? WindowButtons { get; init; }
    [JsonPropertyName("promptFocus")] public bool? PromptFocus { get; init; }
    [JsonPropertyName("appMode")] public bool? AppMode { get; init; }
    /// <summary>The host accepts live microphone passthrough.</summary>
    [JsonPropertyName("liveMic")] public bool? LiveMic { get; init; }
}

public sealed record HostReadiness
{
    [JsonPropertyName("screenRecordingGranted")] public required bool ScreenRecordingGranted { get; init; }
    [JsonPropertyName("accessibilityGranted")] public required bool AccessibilityGranted { get; init; }
}

public sealed record AuthResult : IMessage
{
    MessageKind IMessage.Kind => MessageKind.AuthResult;
    [JsonPropertyName("status")] public required AuthStatus Status { get; init; }
    [JsonPropertyName("message")] public string? Message { get; init; }
    /// <summary>32 bytes for <c>attachMedia</c>; only to a client that said <c>fileTransfer</c>.</summary>
    [JsonPropertyName("sessionToken")] public byte[]? SessionToken { get; init; }
    [JsonPropertyName("displays")] public IReadOnlyList<DisplayInfo>? Displays { get; init; }
    [JsonPropertyName("capabilities")] public HostCapabilities? Capabilities { get; init; }
    [JsonPropertyName("readiness")] public HostReadiness? Readiness { get; init; }
    /// <summary>What the computer is ("MacBook Pro (14-inch, Nov 2023)"), with <c>ok</c> only. The PC sends none for now.</summary>
    [JsonPropertyName("hostModel")] public string? HostModel { get; init; }
    /// <summary>The host took <see cref="Authenticate.SelectDisplay"/>, so the device doesn't send it again.</summary>
    [JsonPropertyName("displaySelected")] public bool? DisplaySelected { get; init; }
}

public sealed record AttachMedia : IMessage
{
    MessageKind IMessage.Kind => MessageKind.AttachMedia;
    [JsonPropertyName("sessionToken")] public required byte[] SessionToken { get; init; }
}

// MARK: - Session control

/// <summary>
/// Swift's <c>enum DisplaySelection { case display(UInt32); case fitViewport(Viewport) }</c> with
/// synthesized Codable: <c>{"display":{"_0":3}}</c> or <c>{"fitViewport":{"_0":{…}}}</c>.
/// </summary>
[JsonConverter(typeof(DisplaySelectionJsonConverter))]
public abstract record DisplaySelection
{
    private protected DisplaySelection() { }

    /// <summary>Stream this existing display.</summary>
    public sealed record Display(uint Id) : DisplaySelection;

    /// <summary>
    /// Fit the viewport. Windows streams the primary display; with <see cref="SelectDisplay.UseVirtualDisplay"/>
    /// it first switches that display to the mode closest to the viewport (<see cref="Host.IDisplayFitter"/>).
    /// </summary>
    public sealed record FitViewport(Viewport Viewport) : DisplaySelection;
}

public sealed record SelectDisplay : IMessage
{
    MessageKind IMessage.Kind => MessageKind.SelectDisplay;
    [JsonPropertyName("selection")] public required DisplaySelection Selection { get; init; }
    [JsonPropertyName("targetFPS")] public required int TargetFPS { get; init; }
    [JsonPropertyName("quality")] public required QualityPreset Quality { get; init; }
    [JsonPropertyName("preferredCodec")] public VideoCodec? PreferredCodec { get; init; }
    [JsonPropertyName("useVirtualDisplay")] public bool? UseVirtualDisplay { get; init; }
}

public sealed record DisplayList : IMessage
{
    MessageKind IMessage.Kind => MessageKind.DisplayList;
    [JsonPropertyName("displays")] public required IReadOnlyList<DisplayInfo> Displays { get; init; }
}

public sealed record StreamConfig : IMessage
{
    [JsonPropertyName("windowControl")] public bool? WindowControl { get; init; }
    [JsonPropertyName("windowResize")] public bool? WindowResize { get; init; }
    MessageKind IMessage.Kind => MessageKind.StreamConfig;
    [JsonPropertyName("display")] public required DisplayInfo Display { get; init; }
    [JsonPropertyName("codec")] public required VideoCodec Codec { get; init; }
    [JsonPropertyName("fps")] public required int Fps { get; init; }
    [JsonPropertyName("bitrateKbps")] public required int BitrateKbps { get; init; }
}

public sealed record ViewportChanged : IMessage
{
    MessageKind IMessage.Kind => MessageKind.ViewportChanged;
    [JsonPropertyName("viewport")] public required Viewport Viewport { get; init; }
}

public sealed record QualityFeedback : IMessage
{
    MessageKind IMessage.Kind => MessageKind.QualityFeedback;
    [JsonPropertyName("rttMillis")] public required double RttMillis { get; init; }
    [JsonPropertyName("decodeMillis")] public required double DecodeMillis { get; init; }
    [JsonPropertyName("framesReceived")] public required ulong FramesReceived { get; init; }
    [JsonPropertyName("framesDropped")] public required ulong FramesDropped { get; init; }
    [JsonPropertyName("queueDepth")] public required int QueueDepth { get; init; }
    [JsonPropertyName("bytesReceived")] public required ulong BytesReceived { get; init; }
    [JsonPropertyName("windowSeconds")] public required double WindowSeconds { get; init; }
}

/// <summary>Kind 21. Its payload is empty and never parsed.</summary>
public sealed record RequestKeyframe : IMessage
{
    public static readonly RequestKeyframe Instance = new();
    MessageKind IMessage.Kind => MessageKind.RequestKeyframe;
}

/// <summary>Kind 22: sent whenever the stream's bitrate moves; <c>targetBitrateKbps</c> is what the stream started at.</summary>
public sealed record StreamStats : IMessage
{
    MessageKind IMessage.Kind => MessageKind.StreamStats;
    [JsonPropertyName("captureFPS")] public required double CaptureFPS { get; init; }
    [JsonPropertyName("encodeMillis")] public required double EncodeMillis { get; init; }
    [JsonPropertyName("bitrateKbps")] public required int BitrateKbps { get; init; }
    [JsonPropertyName("targetBitrateKbps")] public required int TargetBitrateKbps { get; init; }
    [JsonPropertyName("framesSent")] public required ulong FramesSent { get; init; }
    [JsonPropertyName("framesSkipped")] public required ulong FramesSkipped { get; init; }
}

/// <summary>Clipboard contents (kind 30, both ways). Never send one with all three fields null.</summary>
public sealed record ClipboardPayload : IMessage
{
    MessageKind IMessage.Kind => MessageKind.Clipboard;
    /// <summary>Plain text with LF line endings.</summary>
    [JsonPropertyName("text")] public string? Text { get; init; }
    /// <summary>PNG bytes (≤ 24 MiB).</summary>
    [JsonPropertyName("imagePNG")] public byte[]? ImagePNG { get; init; }
    /// <summary>RTF bytes alongside <see cref="Text"/>.</summary>
    [JsonPropertyName("rtf")] public byte[]? Rtf { get; init; }

    [JsonIgnore] public bool IsEmpty => Text is null && ImagePNG is null && Rtf is null;
}

public sealed record HostStatus : IMessage
{
    MessageKind IMessage.Kind => MessageKind.HostStatus;
    [JsonPropertyName("isScreenLocked")] public required bool IsScreenLocked { get; init; }
    /// <summary>On Windows: the secure desktop (UAC, Ctrl+Alt+Del) is up while the session isn't locked.</summary>
    [JsonPropertyName("isSecureInputActive")] public required bool IsSecureInputActive { get; init; }
    [JsonPropertyName("inputPath")] public required HostInputPath InputPath { get; init; }
    [JsonPropertyName("message")] public string? Message { get; init; }
    [JsonPropertyName("isDisplayAsleep")] public bool? IsDisplayAsleep { get; init; }
    [JsonPropertyName("isScreenUnavailable")] public bool? IsScreenUnavailable { get; init; }
    [JsonPropertyName("isWindowPaused")] public bool? IsWindowPaused { get; init; }
    /// <summary>
    /// The app that the device's last click or key press went to runs as administrator and Windows
    /// dropped the input (its window title, "Task Manager"); null once a press reaches an ordinary
    /// window, and from hosts that can control such apps.
    /// </summary>
    [JsonPropertyName("blockedAdminApp")] public string? BlockedAdminApp { get; init; }
    /// <summary>
    /// The PC's Casement Host Service shows and controls Windows' secure desktop (the lock screen,
    /// administrator prompts, Ctrl+Alt+Del), so a locked PC can be unlocked from the device and
    /// <c>isSecureInputActive</c> stays false. Null from Macs, older hosts and PCs without it.
    /// </summary>
    [JsonPropertyName("controlsSecureDesktop")] public bool? ControlsSecureDesktop { get; init; }
    /// <summary>Offer Escape for a capture-excluded window on the ordinary desktop.</summary>
    [JsonPropertyName("canSendEscape")] public bool? CanSendEscape { get; init; }
    /// <summary>
    /// Sent once by a Mac host just before it closes every connection: "quitting" (the Mac stays
    /// logged in), "restarting", "loggingOut" or "shuttingDown". The Windows host doesn't send it
    /// yet; the device treats nothing said like a crash.
    /// </summary>
    [JsonPropertyName("goingAway")] public string? GoingAway { get; init; }
}

public sealed record HostCommandMessage : IMessage
{
    MessageKind IMessage.Kind => MessageKind.HostCommand;
    [JsonPropertyName("command")] public required HostCommand Command { get; init; }
}

public sealed record Ping : IMessage
{
    MessageKind IMessage.Kind => MessageKind.Ping;
    /// <summary>Client uptime in ns; exceeds 2^53, so it is parsed as ulong, never through double.</summary>
    [JsonPropertyName("sentAtNanos")] public required ulong SentAtNanos { get; init; }
}

public sealed record Pong : IMessage
{
    MessageKind IMessage.Kind => MessageKind.Pong;
    /// <summary>Exactly the ping's <c>sentAtNanos</c>.</summary>
    [JsonPropertyName("echoNanos")] public required ulong EchoNanos { get; init; }
}

/// <summary>
/// The session ends on purpose. When another device takes the screen over, <see cref="MovedToName"/>
/// and <see cref="MovedToModel"/> name it (its <c>Hello.clientName</c> and <c>Hello.deviceModel</c>),
/// so the device that was showing it says where the screen went and doesn't reconnect by itself.
/// Both are omitted otherwise.
/// </summary>
public sealed record DisconnectMessage : IMessage
{
    MessageKind IMessage.Kind => MessageKind.Disconnect;
    [JsonPropertyName("reason")] public required string Reason { get; init; }
    /// <summary>The device now showing the screen, when another device took it over.</summary>
    [JsonPropertyName("movedToName")] public string? MovedToName { get; init; }
    /// <summary>That device's hardware model ("iPad16,6", "Mac16,1").</summary>
    [JsonPropertyName("movedToModel")] public string? MovedToModel { get; init; }
}

/// <summary>Never sent by the host; decodable for completeness.</summary>
public sealed record ProtocolErrorMessage : IMessage
{
    MessageKind IMessage.Kind => MessageKind.ProtocolError;
    [JsonPropertyName("code")] public required string Code { get; init; }
    [JsonPropertyName("message")] public required string Message { get; init; }
}

public sealed record TextInput : IMessage
{
    MessageKind IMessage.Kind => MessageKind.TextInput;
    [JsonPropertyName("text")] public required string Text { get; init; }
}

/// <summary>Never sent by current clients; ignored.</summary>
public sealed record ModifierState : IMessage
{
    MessageKind IMessage.Kind => MessageKind.ModifierState;
    [JsonPropertyName("modifiers")] public required KeyModifiers Modifiers { get; init; }
}

public sealed record VideoConfig : IMessage
{
    MessageKind IMessage.Kind => MessageKind.VideoConfig;
    [JsonPropertyName("codec")] public required VideoCodec Codec { get; init; }
    [JsonPropertyName("width")] public required int Width { get; init; }
    [JsonPropertyName("height")] public required int Height { get; init; }
    /// <summary>H.264: [SPS, PPS]; raw NAL units with their 1-byte header, no start code or length.</summary>
    [JsonPropertyName("parameterSets")] public required IReadOnlyList<byte[]> ParameterSets { get; init; }
    /// <summary>Always 4 (and always present: Swift requires the key).</summary>
    [JsonPropertyName("nalLengthSize")] public required int NalLengthSize { get; init; }
    [JsonPropertyName("fps")] public required int Fps { get; init; }
}

/// <summary>The pointer's look, for a client that draws it (<c>features.localCursor</c>). PNG pixels; sizes and hotspot in points.</summary>
public sealed record CursorShape : IMessage
{
    MessageKind IMessage.Kind => MessageKind.CursorShape;
    [JsonPropertyName("pngData")] public required byte[] PngData { get; init; }
    [JsonPropertyName("widthPoints")] public required double WidthPoints { get; init; }
    [JsonPropertyName("heightPoints")] public required double HeightPoints { get; init; }
    [JsonPropertyName("hotspotX")] public required double HotspotX { get; init; }
    [JsonPropertyName("hotspotY")] public required double HotspotY { get; init; }
    [JsonPropertyName("scale")] public required double Scale { get; init; }
}
