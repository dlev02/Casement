using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Vantage.Protocol.Messages;
using Vantage.Protocol.Wire;

namespace Vantage.Protocol.Tests;

/// <summary>
/// Wire vectors shared with the Swift side (<c>Packages/VantageCore/Tests/VantageCoreTests/WireGoldenVectorTests.swift</c>,
/// which defines the same messages under the same names). Each side writes its frames to
/// <c>tests/golden/&lt;side&gt;/&lt;name&gt;.frame</c> when <c>VANTAGE_WRITE_GOLDEN=1</c>, and always decodes
/// the other side's: JSON must match key for key and value for value, binary byte for byte.
/// </summary>
public class GoldenVectorTests
{
    private static readonly Guid Id = Guid.Parse("E621E1F8-C36C-495A-93FC-0C247A3E6E5F");
    private static readonly byte[] Key32 = [.. Enumerable.Range(1, 32).Select(i => (byte)i)];
    private static readonly byte[] Signature64 = [.. Enumerable.Range(0, 64).Select(i => (byte)(255 - i))];
    private static readonly byte[] Token = [.. Enumerable.Range(0, 32).Select(i => (byte)(i * 7))];
    private static readonly DisplayInfo Display = new()
    {
        Id = 1, Name = "DELL U2723QE", PixelWidth = 3840, PixelHeight = 2160, PointWidth = 2560, PointHeight = 1440, Scale = 1.5,
        OriginX = -3840, OriginY = 0, IsMain = true, IsBuiltIn = false, IsVirtual = false, RefreshRate = 59.94,
    };

    /// <summary>The shared vectors. Keep in step with the Swift list.</summary>
    public static readonly IReadOnlyList<(string Name, IMessage Message)> Vectors =
    [
        ("hello", new Hello
        {
            ProtocolVersion = 2, ClientName = "iPad", DeviceModel = "iPad16,6", AppVersion = "1.0", ClientPublicKey = Key32,
            SupportedCodecs = [VideoCodec.Hevc, VideoCodec.H264], MaxDecodeWidth = 4096, MaxDecodeHeight = 2304,
            Viewport = new Viewport { WidthPoints = 1210, HeightPoints = 834, Scale = 2 },
            Features = new ClientFeatures { Dictation = true, MacAudio = true, FileTransfer = true },
        }),
        ("helloFilesOnly", new Hello
        {
            ProtocolVersion = 2, ClientName = "iPad", DeviceModel = "iPad16,6", AppVersion = "1.0", ClientPublicKey = Key32,
            SupportedCodecs = [], MaxDecodeWidth = 0, MaxDecodeHeight = 0, IsReadinessProbe = false,
            Features = new ClientFeatures { FileTransfer = true, FilesOnly = true },
        }),
        ("helloProbe", new Hello
        {
            ProtocolVersion = 2, ClientName = "Casement availability", DeviceModel = "client", AppVersion = "1.0", ClientPublicKey = Key32,
            SupportedCodecs = [VideoCodec.Hevc, VideoCodec.H264], MaxDecodeWidth = 0, MaxDecodeHeight = 0, IsReadinessProbe = true,
            ClientNonce = Token,
        }),
        ("challenge", new Challenge
        {
            HostName = "DESK-PC", HostVersion = "1.0", HostPublicKey = Key32, Nonce = Token, IsPaired = false,
            PeerTailnetName = "you@example.com", HostPlatform = "windows",
        }),
        ("challengeSigned", new Challenge
        {
            HostName = "DESK-PC", HostVersion = "1.0", HostPublicKey = Key32, Nonce = Token, IsPaired = true,
            HostPlatform = "windows", HostSignature = Signature64,
        }),
        ("helloKeyShare", new Hello
        {
            ProtocolVersion = 2, ClientName = "iPad", DeviceModel = "iPad16,6", AppVersion = "1.0", ClientPublicKey = Key32,
            SupportedCodecs = [], MaxDecodeWidth = 0, MaxDecodeHeight = 0,
            Features = new ClientFeatures { Dictation = true, InputOnly = true }, ClientNonce = Token, ClientKeyShare = Key32,
        }),
        ("challengeKeyShare", new Challenge
        {
            HostName = "Studio", HostVersion = "1.0", HostPublicKey = Key32, Nonce = Token, IsPaired = true,
            HostPlatform = "macos", HostSignature = Signature64, HostKeyShare = Token,
        }),
        ("authenticate", new Authenticate { Signature = Signature64, PairingCode = "024680" }),
        ("helloPairingLink", new Hello
        {
            ProtocolVersion = 2, ClientName = "iPhone", DeviceModel = "iPhone18,1", AppVersion = "1.0", ClientPublicKey = Key32,
            SupportedCodecs = [VideoCodec.Hevc, VideoCodec.H264], MaxDecodeWidth = 4096, MaxDecodeHeight = 2304,
            ClientNonce = Token, ClientKeyShare = Key32, PairingLink = [.. Token.Take(8)],
        }),
        ("authenticatePairingProof", new Authenticate { Signature = Signature64, PairingProof = Token }),
        ("authenticateSelectDisplay", new Authenticate
        {
            Signature = Signature64,
            SelectDisplay = new SelectDisplay
            {
                Selection = new DisplaySelection.FitViewport(new Viewport { WidthPoints = 1210, HeightPoints = 834, Scale = 2 }),
                TargetFPS = 60, Quality = QualityPreset.Auto, PreferredCodec = VideoCodec.Hevc, UseVirtualDisplay = true,
            },
        }),
        ("authResultDisplaySelected", new AuthResult { Status = AuthStatus.Ok, DisplaySelected = true }),
        ("authResultInputOnly", new AuthResult
        {
            Status = AuthStatus.Ok,
            Capabilities = new HostCapabilities
            {
                Codecs = [], CanManageVirtualDisplay = false, Clipboard = true, MaxFPS = 0, Platform = "macos",
                InputOnlySessions = true, Stylus = true,
            },
        }),
        ("authResultStreamPause", new AuthResult
        {
            Status = AuthStatus.Ok,
            Capabilities = new HostCapabilities
            {
                Codecs = [VideoCodec.Hevc], CanManageVirtualDisplay = false, Clipboard = true, MaxFPS = 120, Platform = "macos",
                StreamPause = true,
            },
        }),
        ("authResultTouch", new AuthResult
        {
            Status = AuthStatus.Ok,
            Capabilities = new HostCapabilities
            {
                Codecs = [VideoCodec.Hevc], CanManageVirtualDisplay = false, Clipboard = true, MaxFPS = 120, Platform = "macos",
                Stylus = true, Touch = true,
            },
        }),
        ("authResultSiri", new AuthResult
        {
            Status = AuthStatus.Ok,
            Capabilities = new HostCapabilities
            {
                Codecs = [VideoCodec.Hevc], CanManageVirtualDisplay = false, Clipboard = true, MaxFPS = 120, Platform = "macos",
                Siri = true,
            },
        }),
        ("authResultSearch", new AuthResult
        {
            Status = AuthStatus.Ok,
            Capabilities = new HostCapabilities
            {
                Codecs = [VideoCodec.Hevc], CanManageVirtualDisplay = false, Clipboard = true, MaxFPS = 120, Platform = "macos",
                Search = true,
            },
        }),
        ("authResultOk", new AuthResult
        {
            Status = AuthStatus.Ok, SessionToken = Token, Displays = [Display],
            Capabilities = new HostCapabilities
            {
                Codecs = [VideoCodec.H264], CanManageVirtualDisplay = false, Clipboard = true, MaxFPS = 60,
                FileTransfer = true, FilesOnlySessions = true, Platform = "windows", NaturalScroll = false, CanControlAdminApps = false,
            },
        }),
        ("authResultPairing", new AuthResult { Status = AuthStatus.PairingRequired, Message = "Enter the pairing code shown on the PC" }),
        ("authResultProbe", new AuthResult { Status = AuthStatus.Ok, Readiness = new HostReadiness { ScreenRecordingGranted = true, AccessibilityGranted = true } }),
        ("authResultProbeModel", new AuthResult
        {
            Status = AuthStatus.Ok, Readiness = new HostReadiness { ScreenRecordingGranted = true, AccessibilityGranted = false },
            HostModel = "MacBook Pro (14-inch, Nov 2023)",
        }),
        ("displayList", new DisplayList { Displays = [Display] }),
        ("selectDisplayFit", new SelectDisplay
        {
            Selection = new DisplaySelection.FitViewport(new Viewport { WidthPoints = 1210, HeightPoints = 834, Scale = 2 }),
            TargetFPS = 60, Quality = QualityPreset.Auto, PreferredCodec = VideoCodec.Hevc, UseVirtualDisplay = false,
        }),
        ("selectDisplayId", new SelectDisplay { Selection = new DisplaySelection.Display(3), TargetFPS = 30, Quality = QualityPreset.Text }),
        ("streamConfig", new StreamConfig { Display = Display, Codec = VideoCodec.H264, Fps = 60, BitrateKbps = 39_813 }),
        ("streamWindow", new StreamConfig { Display = Display, Codec = VideoCodec.Hevc, Fps = 60, BitrateKbps = 12_000,
            WindowControl = true, WindowResize = false }),
        ("viewportChanged", new ViewportChanged { Viewport = new Viewport { WidthPoints = 1366, HeightPoints = 1024, Scale = 2 } }),
        ("qualityFeedback", new QualityFeedback
        {
            RttMillis = 12.5, DecodeMillis = 3.25, FramesReceived = 15, FramesDropped = 1, QueueDepth = 0,
            BytesReceived = 9_007_199_254_740_993, WindowSeconds = 0.25,
        }),
        ("requestKeyframe", RequestKeyframe.Instance),
        ("curtainRequest", new CurtainRequest { Enabled = true }),
        ("curtainStatus", new CurtainStatus { IsUp = false, Unavailable = "Casement Host can't do this." }),
        ("streamPause", new StreamPause { Paused = true }),
        ("appCommandActivate", new AppCommand { Action = AppActions.Activate, Pid = 4242, BundleID = "com.apple.Safari" }),
        ("appCommandIcons", new AppCommand { Action = AppActions.Icons, IconIDs = ["3f2a9c01b7e4d5a6", "0011223344556677"] }),
        ("windowOptions", new WindowOptions { FillWindows = true, ReportTextFocus = false }),
        ("windowOptionsHideCursor", new WindowOptions { ShowsCursor = false }),
        ("windowOptionsReportButtons", new WindowOptions { ReportWindowButtons = true }),
        ("authResultWindowButtons", new AuthResult
        {
            Status = AuthStatus.Ok,
            Capabilities = new HostCapabilities
            {
                Codecs = [VideoCodec.Hevc], CanManageVirtualDisplay = false, Clipboard = true, MaxFPS = 120,
                Platform = "macos", WindowButtons = true,
            },
        }),
        ("authResultFocus", new AuthResult
        {
            Status = AuthStatus.Ok,
            Capabilities = new HostCapabilities
            {
                Codecs = [VideoCodec.Hevc], CanManageVirtualDisplay = false, Clipboard = true, MaxFPS = 120,
                Platform = "macos", PromptFocus = true, AppMode = true,
            },
        }),
        ("appCommandOpen", new AppCommand { Action = AppActions.Open, BundleID = "com.apple.Safari" }),
        ("appCommandIconSize", new AppCommand { Action = AppActions.Icons, BundleID = "com.apple.Safari", Pixels = 512 }),
        ("windowOptionsFocus", new WindowOptions { IgnoreStageManager = true, FocusedAppBundleID = "com.apple.Safari", ReportPromptFocus = true }),
        ("promptFocus", new PromptFocusSnapshot
        {
            DisplayID = 1, Revision = 4,
            Prompts = [new PromptTarget { Id = "opaque", X = 0.25, Y = 0.125, Width = 0.5, Height = 0.25, AcceptsPassword = true }],
        }),
        ("promptFocusClear", new PromptFocusSnapshot { DisplayID = 1, Revision = 5, Prompts = [] }),
        ("appFocus", new AppFocusSnapshot
        {
            DisplayID = 1, BundleID = "com.apple.Safari", State = AppFocusStates.Ready,
            X = 0, Y = 0.025, Width = 1, Height = 0.975, MenuBarHeight = 25,
        }),
        ("appFocusLaunching", new AppFocusSnapshot { DisplayID = 1, BundleID = "com.apple.Safari", State = AppFocusStates.Launching }),
        ("windowButtons", new WindowButtonsSnapshot
        {
            DisplayID = 1,
            Revision = 7,
            Windows =
            [
                new WindowButtonCluster
                {
                    Token = "a1b2c3d4e5f60708",
                    Buttons =
                    [
                        new WindowButton { Kind = WindowButtonKind.Close, X = 0.01, Y = 0.02, Width = 0.01, Height = 0.015, Enabled = true },
                        new WindowButton { Kind = WindowButtonKind.Minimize, X = 0.025, Y = 0.02, Width = 0.01, Height = 0.015, Enabled = false },
                        new WindowButton { Kind = WindowButtonKind.Zoom, X = 0.04, Y = 0.02, Width = 0.01, Height = 0.015, Enabled = true, IsFullScreen = true },
                    ],
                },
            ],
        }),
        ("windowButtonAction", new WindowButtonAction
        {
            Token = "a1b2c3d4e5f60708", Revision = 7, DisplayID = 1, Button = WindowButtonKind.Close,
        }),
        ("helloWindow", new Hello
        {
            ProtocolVersion = 2, ClientName = "iPad", DeviceModel = "iPad16,6", AppVersion = "1.0", ClientPublicKey = Key32,
            SupportedCodecs = [VideoCodec.Hevc], MaxDecodeWidth = 4096, MaxDecodeHeight = 2304,
            Features = new ClientFeatures { WindowSharing = true }, ClientNonce = Token,
        }),
        ("challengeWindow", new Challenge
        {
            HostName = "Studio", HostVersion = "1.0", HostPublicKey = Key32, Nonce = Token, IsPaired = true,
            HostPlatform = "macos", HostSignature = Signature64, WindowSharing = true,
        }),
        ("authResultWindow", new AuthResult
        {
            Status = AuthStatus.Ok,
            Capabilities = new HostCapabilities
            {
                Codecs = [VideoCodec.Hevc], CanManageVirtualDisplay = false, Clipboard = true, MaxFPS = 120,
                Platform = "macos", WindowSharing = true,
            },
        }),
        ("windowList", new WindowList
        {
            Windows = [new SharedWindow { Id = Id, App = "Safari", Title = "Welcome", IconID = "a" }],
            Icons = new Dictionary<string, byte[]> { ["a"] = [1, 2, 3] },
        }),
        ("windowListWithApps", new WindowList
        {
            Windows = [new SharedWindow { Id = Id, App = "Safari", Title = "Welcome", IconID = "a" }],
            Icons = new Dictionary<string, byte[]> { ["a"] = [1, 2, 3] },
            Apps = [new LaunchableApp { Id = Id, Name = "Notes", IconID = "b" }],
        }),
        ("windowRefresh", new WindowRequest { Quality = QualityPreset.Auto, TargetFPS = 60 }),
        ("windowForward", new WindowRequest { Id = Id, Quality = QualityPreset.Auto, TargetFPS = 60, BringForward = true }),
        ("windowLaunch", new WindowRequest { Quality = QualityPreset.Text, TargetFPS = 120, PreferredCodec = VideoCodec.H264, LaunchAppID = Id }),
        ("windowIcons", new WindowRequest { Quality = QualityPreset.Auto, TargetFPS = 60, IconIDs = ["b", "c"] }),
        ("windowPaused", new HostStatus
        {
            IsScreenLocked = false, IsSecureInputActive = false, InputPath = HostInputPath.Native, IsWindowPaused = true,
        }),
        ("windowRequest", new WindowRequest
        {
            Id = Id, Resize = new Viewport { WidthPoints = 820, HeightPoints = 610, Scale = 2 },
            Quality = QualityPreset.Text, TargetFPS = 120, PreferredCodec = VideoCodec.H264,
        }),
        ("appList", new AppList
        {
            Apps =
            [
                new RunningApp { Pid = 4242, BundleID = "com.apple.Safari", Name = "Safari", IsFront = true, IsHidden = false, IconID = "3f2a9c01b7e4d5a6" },
                new RunningApp { Pid = 77, Name = "Ünïcode Tool ✓", IsFront = false, IsHidden = true, IconID = "0011223344556677" },
            ],
        }),
        ("appIcon", new AppIcon { IconID = "3f2a9c01b7e4d5a6", Png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xFF] }),
        ("textFocus", new TextFocus { IsTextField = true }),
        ("authResultAgents", new AuthResult
        {
            Status = AuthStatus.Ok,
            Capabilities = new HostCapabilities
            {
                Codecs = [VideoCodec.Hevc], CanManageVirtualDisplay = false, Clipboard = true, MaxFPS = 120, Platform = "macos", Agents = true,
            },
        }),
        ("authResultCursorVisibility", new AuthResult
        {
            Status = AuthStatus.Ok,
            Capabilities = new HostCapabilities
            {
                Codecs = [VideoCodec.Hevc], CanManageVirtualDisplay = false, Clipboard = true, MaxFPS = 120, Platform = "macos",
                CursorVisibility = true,
            },
        }),
        ("authResultStillFrame", new AuthResult
        {
            Status = AuthStatus.Ok,
            Capabilities = new HostCapabilities
            {
                Codecs = [VideoCodec.Hevc], CanManageVirtualDisplay = false, Clipboard = true, MaxFPS = 120, Platform = "macos",
                StillFrame = true,
            },
        }),
        ("helloStillFrame", new Hello
        {
            ProtocolVersion = 2, ClientName = "iPad", DeviceModel = "iPad16,6", AppVersion = "1.0", ClientPublicKey = Key32,
            SupportedCodecs = [VideoCodec.Hevc, VideoCodec.H264], MaxDecodeWidth = 4096, MaxDecodeHeight = 2304,
            Viewport = new Viewport { WidthPoints = 1210, HeightPoints = 834, Scale = 2 },
            Features = new ClientFeatures { MacAudio = true, StillFrame = true },
        }),
        ("agentControlApprove", new AgentControl
        {
            Action = AgentControlActions.Approve, AgentID = "9C1D2E3F-4A5B-4C6D-8E7F-0A1B2C3D4E5F", ApprovalID = "a12", Remember = true,
        }),
        ("agentControlPauseAll", new AgentControl { Action = AgentControlActions.Pause }),
        ("agentStateWorking", new AgentState
        {
            Agents =
            [
                new AgentSummary
                {
                    Id = "9C1D2E3F-4A5B-4C6D-8E7F-0A1B2C3D4E5F", Name = "Claude Code", Kind = "claudeCode", Color = 3, State = AgentRunStates.Working,
                    Activity = "Pressing “New issue” in Safari", Point = new AgentPoint { DisplayID = 1, X = 1180.5, Y = 240.25 }, UnreadReports = 1,
                },
                new AgentSummary { Id = "0F1E2D3C-4B5A-4968-8776-655443322110", Name = "Codex", Kind = "codex", Color = 5, State = AgentRunStates.PausedForYou },
            ],
            Approvals =
            [
                new AgentApproval
                {
                    Id = "a12", AgentID = "9C1D2E3F-4A5B-4C6D-8E7F-0A1B2C3D4E5F", Title = "Open Terminal?",
                    Detail = "Claude Code wants to open Terminal.", BundleID = "com.apple.Terminal", CanRemember = true, ExpiresIn = 118,
                },
            ],
            IsPaused = false, Revision = 4_294_967_295,
        }),
        ("clipboard", new ClipboardPayload { Text = "Line one\nLíne two ✓", ImagePNG = [0x89, 0x50, 0x4E, 0x47, 0xFF, 0xFE], Rtf = Encoding.UTF8.GetBytes("{\\rtf1 hi}") }),
        ("hostCommand", new HostCommandMessage { Command = HostCommand.SleepDisplay }),
        ("hostCommandOpenSiri", new HostCommandMessage { Command = HostCommand.OpenSiri }),
        ("hostCommandOpenSearch", new HostCommandMessage { Command = HostCommand.OpenSearch }),
        ("streamStats", new StreamStats
        {
            CaptureFPS = 59.5, EncodeMillis = 4.25, BitrateKbps = 8_400, TargetBitrateKbps = 20_000,
            FramesSent = 9_007_199_254_740_993, FramesSkipped = 12,
        }),
        ("ping", new Ping { SentAtNanos = 18_446_744_073_709_551_615 }),
        ("pong", new Pong { EchoNanos = 9_007_199_254_740_993 }),
        ("disconnect", new DisconnectMessage { Reason = "The PC ended the session." }),
        ("disconnectMovedTo", new DisconnectMessage { Reason = "Now on another device.", MovedToName = "Alex’s iPad", MovedToModel = "iPad16,6" }),
        ("attachMedia", new AttachMedia { SessionToken = Token }),
        ("textInput", new TextInput { Text = "héllo\n\t😀" }),
        ("videoConfig", new VideoConfig
        {
            Codec = VideoCodec.H264, Width = 1600, Height = 1000, ParameterSets = [[0x67, 0x64, 0x00, 0x28, 0xAC], [0x68, 0xEE, 0x3C, 0xB0]],
            NalLengthSize = 4, Fps = 60,
        }),
        ("hostStatus", new HostStatus
        {
            IsScreenLocked = true, IsSecureInputActive = false, InputPath = HostInputPath.Native, Message = "The PC is locked",
            IsDisplayAsleep = false, IsScreenUnavailable = false,
        }),
        ("hostStatusAdminApp", new HostStatus
        {
            IsScreenLocked = false, IsSecureInputActive = false, InputPath = HostInputPath.Native, BlockedAdminApp = "Task Manager",
        }),
        ("hostStatusSecureDesktop", new HostStatus
        {
            IsScreenLocked = true, IsSecureInputActive = false, InputPath = HostInputPath.Native, Message = "The PC is locked",
            ControlsSecureDesktop = true,
        }),
        ("hostStatusHiddenWindow", new HostStatus
        {
            IsScreenLocked = false, IsSecureInputActive = true, InputPath = HostInputPath.Native, Message = "Windows is hiding this window.",
            CanSendEscape = true,
        }),
        ("hostStatusGoingAway", new HostStatus
        {
            IsScreenLocked = false, IsSecureInputActive = false, InputPath = HostInputPath.Native, GoingAway = "quitting",
        }),
        ("fileOffer", new FileOffer
        {
            Id = Id, Name = "Quarterly Report.pdf", ByteCount = 70_000_000_000,
            Modified = AppleReferenceDateJsonConverter.FromAppleSeconds(780_000_000.5), Uti = "com.adobe.pdf",
        }),
        ("fileAccept", new FileAccept { Id = Id, ResumeOffset = 1_048_576 }),
        ("fileAcceptRejected", new FileAccept { Id = Id, ResumeOffset = 0, Rejected = "There isn't enough free space for it." }),
        ("fileComplete", new FileComplete { Id = Id, Sha256 = Key32 }),
        ("fileResultOk", new FileResult { Id = Id, Ok = true, SavedName = "Quarterly Report 2.pdf" }),
        ("fileResultError", new FileResult { Id = Id, Ok = false, Error = "The file arrived damaged. Try sending it again." }),
        ("fileCancel", new FileCancel { Id = Id }),
        ("videoFrame", new VideoFrame
        {
            Sequence = 42, CaptureNanos = 123_456_789_012, IsKeyframe = true, Width = 1600, Height = 1000,
            Data = new byte[] { 0, 0, 0, 5, 0x65, 0x88, 0x84, 0x00, 0x21 },
        }),
        ("stillFramePNG", new StillFrame
        {
            Sequence = 42, Width = 1600, Height = 1000, Format = StillFrameFormat.Png,
            Data = new byte[] { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A },
        }),
        ("stillFrameJPEG", new StillFrame
        {
            Sequence = 0x0102_0304_0506_0708, Width = 3024, Height = 1964, Format = StillFrameFormat.Jpeg,
            Data = new byte[] { 0xFF, 0xD8, 0xFF, 0xD9 },
        }),
        ("pointerEvent", new PointerEvent { Action = PointerAction.Down, Button = PointerButton.Right, X = 400.5f, Y = 250.25f, ClickCount = 2, Modifiers = KeyModifiers.Shift | KeyModifiers.Command }),
        ("scrollEvent", new ScrollEvent
        {
            Phase = ScrollPhase.Ended, Momentum = MomentumPhase.None, IsContinuous = true, DeltaX = -1.5f, DeltaY = 12.75f, X = 100, Y = 200,
            VelocityX = -30, VelocityY = 640.5f, Modifiers = KeyModifiers.Control,
        }),
        ("pointerEventMoveBy", new PointerEvent { Action = PointerAction.MoveBy, X = -12.5f, Y = 3.25f }),
        ("stylusEvent", new StylusEvent
        {
            Phase = StylusPhase.Move, X = 812.5f, Y = 433.25f, Pressure = 0.625f, Altitude = 0.75f, Azimuth = -1.5f, ClickCount = 2,
            Modifiers = KeyModifiers.Shift,
        }),
        ("touchEvent", new TouchEvent
        {
            Contacts =
            [
                new TouchContact(0, TouchPhase.Move, 812.5f, 433.25f),
                new TouchContact(1, TouchPhase.Down, -0.5f, 1439.75f),
                new TouchContact(3, TouchPhase.Up, 20, 30),
                new TouchContact(15, TouchPhase.Cancel, 2559, 0),
            ],
            Modifiers = KeyModifiers.Command | KeyModifiers.Option,
        }),
        ("touchEventEmpty", new TouchEvent { Contacts = [] }),
        ("touchEventTimed", new TouchEvent
        {
            Contacts =
            [
                new TouchContact(0, TouchPhase.Down, 100.5f, 200.25f),
                new TouchContact(1, TouchPhase.Move, 300, 400),
            ],
            Modifiers = KeyModifiers.Shift,
            Timing = new TouchTiming(12_345_678_901, 15_000),
        }),
        ("keyEvent", new KeyEvent { KeyCode = 0x7E, IsDown = true, Modifiers = KeyModifiers.Control | KeyModifiers.Function, IsRepeat = true }),
        ("fileChunkToClient", new FileChunk { ToHost = false, Id = Id, Offset = 262_144, Data = new byte[] { 1, 2, 3, 4, 5 } }),
        ("fileChunkToHost", new FileChunk { ToHost = true, Id = Id, Offset = 0x0102_0304_0506_0708, Data = new byte[] { 0xFF } }),
        ("helloLiveMic", new Hello
        {
            ProtocolVersion = 2, ClientName = "iPad", DeviceModel = "iPad16,6", AppVersion = "1.0", ClientPublicKey = Key32,
            SupportedCodecs = [VideoCodec.Hevc, VideoCodec.H264], MaxDecodeWidth = 4096, MaxDecodeHeight = 2304,
            Viewport = new Viewport { WidthPoints = 1210, HeightPoints = 834, Scale = 2 },
            Features = new ClientFeatures { Dictation = true, MacAudio = true, LiveMic = true },
        }),
        ("authResultLiveMic", new AuthResult
        {
            Status = AuthStatus.Ok,
            Capabilities = new HostCapabilities
            {
                Codecs = [VideoCodec.Hevc], CanManageVirtualDisplay = false, Clipboard = true, MaxFPS = 120,
                Platform = "macos", LiveMic = true,
            },
        }),
        ("liveMicControlStart", new LiveMicControl { Action = LiveMicAction.Start, StreamId = Id, SampleRate = 48_000, Channels = 1 }),
        ("liveMicControlStop", new LiveMicControl { Action = LiveMicAction.Stop, StreamId = Id }),
        ("liveMicStatusActive", new LiveMicStatus { State = LiveMicState.Active, StreamId = Id }),
        ("liveMicStatusDriverMissing", new LiveMicStatus { State = LiveMicState.DriverMissing, Message = "Install Casement Microphone in Casement Host Settings." }),
        ("liveMicStatusHostListening", new LiveMicStatus { State = LiveMicState.Ready, HostListening = true }),
        ("liveMicAudio", new LiveMicAudio { StreamId = Id, Sequence = 7, SampleRate = 48_000, Pcm16 = new byte[] { 0x00, 0x01, 0xFE, 0xFF, 0x34, 0x12 } }),
    ];

    public static TheoryData<string> Names => [.. Vectors.Select(v => v.Name)];

    internal static string GoldenDirectory()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        while (directory is not null && !Directory.Exists(Path.Combine(directory.FullName, "tests", "golden")))
            directory = directory.Parent;
        return Path.Combine(directory!.FullName, "tests", "golden");
    }

    [Theory]
    [MemberData(nameof(Names))]
    public void CSharpVectorsAreCommittedAndStable(string name)
    {
        var message = Vectors.Single(v => v.Name == name).Message;
        var frame = MessageCodec.EncodeFrame(message);
        var path = Path.Combine(GoldenDirectory(), "csharp", name + ".frame");
        if (Environment.GetEnvironmentVariable("VANTAGE_WRITE_GOLDEN") == "1")
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            File.WriteAllBytes(path, frame);
        }
        Assert.Equal(frame, File.ReadAllBytes(path));
    }

    [Theory]
    [MemberData(nameof(Names))]
    public void SwiftVectorsDecodeToTheSameMessage(string name)
    {
        var expected = Vectors.Single(v => v.Name == name).Message;
        var swift = File.ReadAllBytes(Path.Combine(GoldenDirectory(), "swift", name + ".frame"));
        var header = Frame.ReadHeader(swift);
        Assert.Equal(expected.Kind, header.Kind);
        Assert.Equal(swift.Length - Frame.HeaderLength, (int)header.Length);
        var payload = swift.AsMemory(Frame.HeaderLength);
        var decoded = MessageCodec.Decode(header.Kind, payload);
        var ours = MessageCodec.EncodePayload(expected);
        if (expected.Kind.IsBinary())
        {
            Assert.Equal(ours, payload.ToArray());
            Assert.Equal(ours, MessageCodec.EncodePayload(decoded));
        }
        else
        {
            // Swift's bytes as sent (escaped slashes, its key order) mean the same JSON as ours…
            Assert.Equal(Canonical(ours), Canonical(payload.ToArray()));
            // …and survive a round trip through the C# types unchanged.
            Assert.Equal(Canonical(ours), Canonical(MessageCodec.EncodePayload(decoded)));
        }
    }

    /// <summary>Sorted keys, numbers by value, strings unescaped: two encodings of the same JSON compare equal.</summary>
    internal static string Canonical(byte[] json)
    {
        if (json.Length == 0) return "";
        var builder = new StringBuilder();
        Write(JsonNode.Parse(json));
        return builder.ToString();

        void Write(JsonNode? node)
        {
            switch (node)
            {
                case null:
                    builder.Append("null");
                    break;
                case JsonObject obj:
                    builder.Append('{');
                    foreach (var (key, value) in obj.OrderBy(p => p.Key, StringComparer.Ordinal))
                    {
                        builder.Append(JsonSerializer.Serialize(key)).Append(':');
                        Write(value);
                        builder.Append(',');
                    }
                    builder.Append('}');
                    break;
                case JsonArray array:
                    builder.Append('[');
                    foreach (var item in array)
                    {
                        Write(item);
                        builder.Append(',');
                    }
                    builder.Append(']');
                    break;
                default:
                    var element = node.GetValue<JsonElement>();
                    builder.Append(element.ValueKind switch
                    {
                        JsonValueKind.Number => decimal.Parse(element.GetRawText(), NumberStyles.Float, CultureInfo.InvariantCulture).ToString("G29", CultureInfo.InvariantCulture),
                        JsonValueKind.String => JsonSerializer.Serialize(element.GetString()),
                        _ => element.GetRawText(),
                    });
                    break;
            }
        }
    }

    /// <summary>The pairing link's proof, as the Swift side computes it (<c>SessionAdmissionTests.thePairingProofMatchesItsVector</c>).</summary>
    [Fact]
    public void PairingProofMatchesSwift()
    {
        byte[] secret = [.. Enumerable.Range(0, 32).Select(i => (byte)i)];
        byte[] id = [.. Enumerable.Range(0, 8).Select(i => (byte)(0xA0 + i))];
        byte[] clientBytes = [.. Encoding.UTF8.GetBytes("vantage-auth-v2"), .. Enumerable.Repeat((byte)1, 129)];
        Assert.Equal("b095c07a0d76c67c9c248a9b26eeec79bfea7bbece2995d458d048f5b7f6c531",
                     Convert.ToHexStringLower(Vantage.Protocol.Auth.PairingLinkProof.Compute(secret, id, clientBytes)));
    }
}
