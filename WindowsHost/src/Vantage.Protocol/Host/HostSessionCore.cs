using System.Net;
using Microsoft.Extensions.Logging;
using Vantage.Protocol.Adaptive;
using Vantage.Protocol.Audio;
using Vantage.Protocol.Auth;
using Vantage.Protocol.Files;
using Vantage.Protocol.Input;
using Vantage.Protocol.Messages;
using Vantage.Protocol.Transport;
using Vantage.Protocol.Video;

namespace Vantage.Protocol.Host;

/// <summary>Where a session is in its life.</summary>
public enum SessionState
{
    /// <summary>Between <c>hello</c> and <c>authResult</c>.</summary>
    Handshaking,
    /// <summary>A screen session (authenticated; streaming once <c>selectDisplay</c> arrives).</summary>
    Streaming,
    /// <summary>An input-only companion session (trackpad, keyboard, clipboard; no video).</summary>
    InputOnly,
    /// <summary>A files-only session: answers pings and holds the file channel's token.</summary>
    FilesOnly,
    /// <summary>Over.</summary>
    Closed,
}

/// <summary>
/// One client connection (Mac <c>HostSession</c>), created by <see cref="HostListener"/> after a
/// <c>hello</c>. It runs the handshake (version check, challenge, signature, pairing, readiness
/// probe, files-only), then either the files-only loop or the screen session: display choice,
/// capture → encode → <c>videoConfig</c>/<c>videoFrame</c> with idle suppression, forced IDRs and
/// P-frame dropping under backpressure, the capture watchdog and <c>HostStatus</c>, input (with the
/// display-sleep rule), clipboard, host commands, adaptive bitrate, the PC's sound for clients that
/// ask (<c>audioRequest</c> → <c>audioConfig</c>/<c>audioPacket</c>), and pings. Teardown revokes its
/// attach token and releases all input; an attached file channel carries on.
/// </summary>
/// <remarks>
/// State changes run one at a time on the session's own queue (like the Mac's actor). Input runs on
/// a queue of its own (<see cref="InputLane"/>) and pings are answered by the receive loop itself, so
/// neither waits for an encoder or a stream being set up. The platform
/// never talks to a session directly; it sees <see cref="SessionSnapshot"/>s through the listener.
/// </remarks>
public sealed class HostSessionCore
{
    /// <summary>
    /// A captured frame whose <see cref="ICapturedFrame.DirtyRatio"/> is at or below this is treated as
    /// unchanged and not encoded (idle suppression), unless a keyframe is pending.
    /// </summary>
    public const double IdleDirtyRatio = 0.0001;

    /// <summary>
    /// How long a key press waits after a typed or pasted <c>textInput</c>, so Chromium and Electron
    /// apps finish committing the text before a trailing Return submits it.
    /// </summary>
    public static readonly TimeSpan TypeTextSettleDelay = TimeSpan.FromMilliseconds(60);
    public static readonly TimeSpan PasteSettleDelay = TimeSpan.FromMilliseconds(150);

    private readonly HostListener _listener;
    private readonly HostEnvironment _env;
    private readonly FramedConnection _connection;
    private readonly ILogger _log;
    private readonly SerialQueue _queue;
    private readonly CancellationTokenSource _ended = new();
    private readonly TaskCompletionSource _over = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private Hello? _hello;
    private volatile bool _connectionLost; // found out while handling a message: handle no more
    private volatile bool _saidGoodbye; // the device's disconnect, or the host ending the session on purpose
    private PeerIdentity? _peer;
    private readonly Lazy<Task> _peerLookup; // whois, once per session, started when first wanted
    private bool _clientTakesFiles;
    private FileTransferEngine? _fileEngine;

    // Streaming state (queue only).
    // The capture lifecycle (what is wanted, restarts, sleep, the watchdog) is the supervisor's; the
    // session runs its steps and owns the capture, encoder and connection they act on.
    private readonly CaptureSupervisor _supervisor;
    private readonly ITimer _ticker;
    private bool _tickerRunning;
    private readonly DisplayChoice _display; // which display to stream, fitted to the device or not, and what to put back
    private SelectDisplay? _askedAtSignIn; // Authenticate.SelectDisplay, until the receive loop starts on it
    private readonly Lock _frameLock = new(); // the frame kept while a stream is set up, from the capture's thread
    private bool _holdsFrames;
    private ICapturedFrame? _heldFrame;
    private int _heldGeneration;
    private int _stoppedGeneration;
    private int _captureGeneration; // frames and stops can both arrive after a replacement starts
    private int _desktopRevision;
    private IReadOnlyList<DisplayInfo>? _initialDisplays;
    private long _listedAt;
    // Remains set through teardown until SessionEnded removes this session from the listener.
    internal bool OwnsScreen { get; private set; }
    private ICaptureStream? _capture;
    private volatile VideoPipeline? _video; // frames from _capture to the wire; made and dropped with it
    private ulong _nextSequence; // videoFrame numbering continues across captures
    private DateTimeOffset? _captureFailsUntil;
    private bool _monitoring;
    private InputLane? _input; // from admission to teardown, for a session that takes input
    private IDisposable? _clipboardWatch;
    /// <summary>The clipboard as the session started has gone to the device (once; capture restarts don't resend it).</summary>
    private bool _sentInitialClipboard;
    private volatile IDisposable? _cursorWatch;
    private bool _showsCursor = true;
    private CursorState? _lastCursorState;
    private IDisposable? _statusWatch;
    private IDisposable? _keepAwake;
    private volatile HostStatus? _lastStatus; // read by the input lane

    // The sound device can take time to open. Serialize its requests independently
    // so video setup and input never sit behind it. Only a request creates a queue.
    private SerialQueue? _audioQueue;
    private bool _clientTakesAudio;
    private IAudioCapture? _audioCapture;
    private AudioStreamEncoder? _audioEncoder;
    private long _audioDropped;

    // Live microphone passthrough (screen sessions only; queue-owned state).
    private bool _clientTakesLiveMic;
    private bool _liveMicSubscribed;
    private Guid? _activeLiveMicStreamId;

    internal HostSessionCore(HostListener listener, FramedConnection connection)
    {
        _listener = listener;
        _env = listener.Environment;
        _connection = connection;
        Peer = connection.PeerAddress;
        _log = _env.Logging.CreateLogger("Vantage.Session");
        _queue = new SerialQueue(_log);
        _supervisor = new CaptureSupervisor(_env.Time, _log, listener.Options.CaptureTiming);
        _display = new DisplayChoice(Id, () => Fingerprint, listener.DisplayHolds, _env.Screen, _env.Time, _log, listener.Options.DisplayTiming);
        _ticker = _env.Time.CreateTimer(_ => _queue.Post(TickSupervisorAsync), null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
        _peerLookup = new Lazy<Task>(() => Task.Run(LookUpPeerAsync));
        _connection.VideoDrained += () => _queue.Post(OnVideoDrained);
    }

    /// <summary>Stable id for this connection.</summary>
    public Guid Id { get; } = Guid.NewGuid();

    /// <summary>The peer's address (IPv4-mapped addresses mapped to IPv4).</summary>
    public IPAddress Peer { get; }

    /// <summary>Where the session is.</summary>
    public SessionState State { get; private set; } = SessionState.Handshaking;

    /// <summary>The tailnet's name for the device (whois) when known, else <c>Hello.clientName</c>.</summary>
    public string ClientName { get; private set; } = "iPad";

    /// <summary>The client key's fingerprint once known.</summary>
    public string Fingerprint { get; private set; } = "";

    /// <summary>The display being streamed, if any.</summary>
    public DisplayInfo? Display { get; private set; }

    /// <summary>When the session authenticated.</summary>
    public DateTimeOffset ConnectedAt { get; private set; }

    /// <summary>Completes once the session has torn down (capture stopped, display put back, input released).</summary>
    internal Task Over => _over.Task;

    /// <summary>A readiness probe (never listed).</summary>
    public bool IsProbe => _hello?.IsReadinessProbe == true;

    internal SessionSnapshot Snapshot() =>
        new(Id, ClientName, Fingerprint, Peer, State == SessionState.FilesOnly, ConnectedAt, Display, State == SessionState.InputOnly);

    private string HostNoun => _env.Platform == HostPlatforms.Windows ? "PC" : "Mac";

    // MARK: Run

    /// <summary>
    /// Runs the session on a connection whose first message (<paramref name="hello"/>) the listener
    /// already read. <paramref name="handshakeDeadline"/> fires when the 15 s handshake limit is up.
    /// Completes when the session is over.
    /// </summary>
    internal async Task RunAsync(Hello hello, CancellationToken handshakeDeadline)
    {
        _hello = hello;
        try
        {
            if (await HandshakeAsync(hello, handshakeDeadline).ConfigureAwait(false))
            {
                _listener.SessionChanged();
                if (State == SessionState.FilesOnly) await FilesOnlyLoopAsync().ConfigureAwait(false);
                else await ReceiveLoopAsync().ConfigureAwait(false);
            }
        }
        catch (OperationCanceledException)
        {
            _log.LogInformation("handshake timed out");
        }
        catch (Exception error)
        {
            _log.LogError("session error: {Error}", DiagnosticLog.SafeError(error));
        }
        await TeardownAsync().ConfigureAwait(false);
    }

    /// <summary>
    /// Ends the session deliberately: <c>disconnect{reason}</c>, then close. <paramref name="movedToName"/>
    /// and <paramref name="movedToModel"/> name the device the screen went to, when another one took it over.
    /// </summary>
    internal async Task DisconnectAsync(string reason, string? movedToName = null, string? movedToModel = null)
    {
        _saidGoodbye = true; // ended on purpose: nothing will reconnect
        try
        {
            var goodbye = new DisconnectMessage { Reason = reason, MovedToName = movedToName, MovedToModel = movedToModel };
            await _connection.SendAsync(goodbye).WaitAsync(TimeSpan.FromSeconds(2)).ConfigureAwait(false);
        }
        catch (Exception error) when (error is IOException or TimeoutException)
        {
            // Closing anyway.
        }
        _connection.Close();
    }

    /// <summary>Closes the connection without a <c>disconnect</c> (the host is quitting; clients reconnect).</summary>
    internal void Abort() => _connection.Close();

    // MARK: Handshake

    /// <summary>
    /// <see cref="SessionAdmission"/> decides; this exchanges its messages and sets the session up
    /// as whatever it was admitted as. True when a session (files-only or screen) runs on.
    /// </summary>
    private async Task<bool> HandshakeAsync(Hello hello, CancellationToken deadline)
    {
        var admission = new SessionAdmission(_env, _listener.Pairing, hello);
        if (admission.VersionRefusal is { } tooOld)
        {
            await _connection.SendAsync(tooOld).ConfigureAwait(false);
            return false;
        }
        Fingerprint = admission.Fingerprint;
        ClientName = hello.ClientName;
        // Whois costs a subprocess. A device already paired doesn't wait for it: its key says who it
        // is, and the name follows when it is known. One about to pair is trusted under that name.
        var knowsDevice = admission.IsLightweight || _env.Trust.IsTrusted(Fingerprint);
        if (!admission.IsLightweight) _ = _peerLookup.Value;
        if (!knowsDevice) await _peerLookup.Value.WaitAsync(deadline).ConfigureAwait(false);
        var challenge = admission.Challenge(knowsDevice ? null : _peer?.TailnetName);
        await _connection.SendAsync(challenge).ConfigureAwait(false);

        if (await _connection.ReceiveAsync(deadline).ConfigureAwait(false) is not Authenticate auth)
        {
            _log.LogInformation("handshake ended before authenticate");
            return false;
        }
        if (!admission.IsLightweight && !challenge.IsPaired) await _peerLookup.Value.WaitAsync(deadline).ConfigureAwait(false);
        var verdict = admission.Judge(auth, _peer?.DeviceName);
        if (verdict.PairedNow) _listener.RaisePaired(Fingerprint, ClientName);
        if (verdict.Delay) await Task.Delay(TimeSpan.FromSeconds(1), _env.Time, CancellationToken.None).ConfigureAwait(false);
        if (verdict.Refusal is { } refusal)
        {
            await _connection.SendAsync(refusal).ConfigureAwait(false);
            return false;
        }

        switch (verdict.Kind)
        {
            case SessionKind.AvailabilityCheck:
                // Never enumerate displays, start capture, or touch the clipboard for a probe.
                await _connection.SendAsync(admission.Accept(SessionKind.AvailabilityCheck, null, null)).ConfigureAwait(false);
                return false;
            case SessionKind.FilesOnly:
                _clientTakesFiles = true;
                var token = _listener.AttachTokens.Issue(this, Peer);
                State = SessionState.FilesOnly;
                ConnectedAt = _env.Time.GetUtcNow();
                var filesCaps = admission.Accept(SessionKind.FilesOnly, token, null);
                await _connection.SendAsync(filesCaps).ConfigureAwait(false);
                _log.LogInformation("files-only session authenticated ({Capabilities})", DiagnosticLog.CapabilitiesSummary(filesCaps.Capabilities, "filesOnly"));
                return true;
            case SessionKind.InputOnly:
                State = SessionState.InputOnly;
                ConnectedAt = _env.Time.GetUtcNow();
                _input = NewInputLane();
                _input.Open();
                var inputCaps = admission.Accept(SessionKind.InputOnly, null, null);
                await _connection.SendAsync(inputCaps).ConfigureAwait(false);
                StartMonitoring();
                StartClipboardWatch();
                _ = _supervisor.StatusChanged(_env.Status.Current.IsDisplayAsleep);
                SendStatus(force: true);
                _log.LogInformation("input-only session authenticated ({Capabilities})", DiagnosticLog.CapabilitiesSummary(inputCaps.Capabilities, "inputOnly"));
                return true;
            default:
                await _listener.ScreenAdmission.WaitAsync(deadline).ConfigureAwait(false);
                try
                {
                    if (_connection.IsClosed) return false;
                    _askedAtSignIn = auth.SelectDisplay;
                    await AdmitScreenAsync(hello, admission).ConfigureAwait(false);
                    return true;
                }
                finally { _listener.ScreenAdmission.Release(); }
        }
    }

    private async Task AdmitScreenAsync(Hello hello, SessionAdmission admission)
    {
        // One screen at a time: another device's screen session hands over to this one and
        // finishes tearing down first, so a display it fitted is back before this one looks.
        await _listener.TakeOverScreenAsync(this, hello.ClientName, hello.DeviceModel).ConfigureAwait(false);
        // A sleeping display may list nothing, so wake it before looking.
        if (_env.Status.Current.IsDisplayAsleep) await WakeDisplayForStreamingAsync().ConfigureAwait(false);
        _desktopRevision = _env.Status.Current.DesktopRevision;
        var displays = await _env.Screen.GetDisplaysAsync(CancellationToken.None).ConfigureAwait(false);
        _initialDisplays = displays;
        _listedAt = _env.Time.GetTimestamp();
        OwnsScreen = true;
        _input = NewInputLane();
        _clientTakesFiles = admission.ClientTakesFiles;
        _clientTakesAudio = admission.ClientTakesAudio;
        _clientTakesLiveMic = admission.ClientTakesLiveMic && _env.LiveMic is not null;
        var sessionToken = _clientTakesFiles ? _listener.AttachTokens.Issue(this, Peer) : null;
        State = SessionState.Streaming;
        ConnectedAt = _env.Time.GetUtcNow();
        var screenResult = admission.Accept(SessionKind.Screen, sessionToken, displays, displaySelected: _askedAtSignIn is not null);
        await _connection.SendAsync(screenResult).ConfigureAwait(false);
        _log.LogInformation("client authenticated ({Capabilities})", DiagnosticLog.CapabilitiesSummary(screenResult.Capabilities, "screen"));
        // A curtain left up by a session that ended: this one takes it on and can lower it.
        if (admission.ClientKnowsCurtain && _env.Curtain?.Adopt(Id, _connection.Post) == true)
            _connection.Post(new CurtainStatus { IsUp = true });
        if (_clientTakesLiveMic && _env.LiveMic is { } liveMic)
        {
            liveMic.Subscribe(Id, status => _queue.Post(() =>
            {
                if (State != SessionState.Streaming) return;
                // A monitor sample can wait behind a Start or Stop on this queue.
                if (status.State == LiveMicState.Active && status.StreamId != _activeLiveMicStreamId) return;
                if (status.State != LiveMicState.Active && _activeLiveMicStreamId is not null)
                {
                    var current = liveMic.Status(Id);
                    if (current.State == LiveMicState.Active) status = current;
                    else _activeLiveMicStreamId = null;
                }
                PostLiveMicStatus(status);
            }));
            _liveMicSubscribed = true;
            PostLiveMicStatus(liveMic.Status(Id));
        }
    }

    private InputLane NewInputLane() => new(_env, _listener.Paster, _supervisor, () => _lastStatus, NoteInput, _log);

    /// <summary>On the input lane, for every pointer, touch, scroll and key.</summary>
    private void NoteInput()
    {
        _video?.NoteInput();
        if (_cursorWatch is not null) _env.Cursor?.NoteInput();
    }

    /// <summary>Whois for the peer, within 2 s; the device name becomes <see cref="ClientName"/>, wherever it shows by then. Never throws.</summary>
    private async Task LookUpPeerAsync()
    {
        if (_env.Peers is not { } peers) return;
        try
        {
            using var limit = CancellationTokenSource.CreateLinkedTokenSource(_ended.Token);
            limit.CancelAfter(TimeSpan.FromSeconds(2));
            _peer = await peers.WhoisAsync(Peer, limit.Token).ConfigureAwait(false);
            if (string.IsNullOrEmpty(_peer?.DeviceName) || _peer.DeviceName == ClientName) return;
            ClientName = _peer.DeviceName;
            if (State is SessionState.Streaming or SessionState.InputOnly) _listener.SessionChanged();
        }
        catch (Exception error)
        {
            _log.LogDebug("whois failed: {Error}", DiagnosticLog.SafeError(error));
        }
    }

    // MARK: Loops

    /// <summary>Messages read from the device and not yet dealt with; past this the loop stops reading, as TCP would have it.</summary>
    private const int MaxMessagesInHand = 256;

    private async Task ReceiveLoopAsync()
    {
        var input = _input!;
        var undecodable = 0;
        var inHand = new SemaphoreSlim(MaxMessagesInHand);
        var clipboardInHand = new SemaphoreSlim(1); // tens of MB each
        void Done() => inHand.Release();
        void TakeHoldingInput(IMessage message)
        {
            // These change what input lands on, or whether it may: input sent before goes in
            // first, and input sent after waits until they are done.
            var (reached, release) = input.Hold();
            _queue.Post(async () =>
            {
                await reached.ConfigureAwait(false);
                await HandleOrLogAsync(message).ConfigureAwait(false);
                release();
                Done();
            });
        }
        if (_askedAtSignIn is { } asked)
        {
            // As if the selectDisplay had been the first message.
            _askedAtSignIn = null;
            await inHand.WaitAsync().ConfigureAwait(false);
            TakeHoldingInput(asked);
        }
        while (await _connection.ReceiveAsync().ConfigureAwait(false) is { } message)
        {
            switch (message)
            {
                case Ping ping:
                    _connection.Post(new Pong { EchoNanos = ping.SentAtNanos });
                    continue;
                case DisconnectMessage:
                    _saidGoodbye = true;
                    return;
                case UnknownMessage unknown:
                    _log.LogInformation("skipping unknown kind {Kind} ({Length} bytes)", unknown.RawKind, unknown.Length);
                    continue;
                case UndecodableMessage bad:
                    if (bad.MessageKind == MessageKind.TouchEvent && State == SessionState.Streaming)
                        input.Take(new TouchEvent { Contacts = [] });
                    if (undecodable++ < 5) _log.LogError("dropping a {Kind} that didn't decode: {Error}", bad.MessageKind, DiagnosticLog.SafeError(bad.Error));
                    continue;
                case PointerEvent move when PointerMoveCoalescer.IsCoalescable(move.Action):
                    input.Move(move);
                    continue;
                case TouchEvent when State != SessionState.Streaming:
                    continue; // an input-only session has no picture to touch
                case AudioRequest audio:
                    HandleAudio(audio.Enabled); // on its own queue, so sound opens while a display is being fitted
                    continue;
                case ClipboardPayload:
                    await clipboardInHand.WaitAsync().ConfigureAwait(false);
                    input.Take(message, () => clipboardInHand.Release());
                    continue;
            }
            await inHand.WaitAsync().ConfigureAwait(false);
            if (InputLane.Takes(message)) input.Take(message, Done);
            else if (message is SelectDisplay or HostCommandMessage) TakeHoldingInput(message);
            else
            {
                _queue.Post(async () =>
                {
                    await HandleOrLogAsync(message).ConfigureAwait(false);
                    Done();
                });
            }
        }
    }

    /// <summary>From the receive loop: the device wants the PC's sound, or no longer does.</summary>
    private void HandleAudio(bool enabled)
    {
        // Never send audio kinds to a client that didn't ask for them.
        if (State != SessionState.Streaming || !_clientTakesAudio) return;
        if (enabled)
        {
            var audio = _audioQueue ??= new SerialQueue(_log);
            audio.Post(() => StartAudioAsync(audio));
        }
        else _audioQueue?.Post(StopAudioAsync);
    }

    /// <summary>On the queue: one message. Never throws.</summary>
    private async Task HandleOrLogAsync(IMessage message)
    {
        if (_connectionLost) return;
        try
        {
            await HandleAsync(message).ConfigureAwait(false);
        }
        catch (Exception error)
        {
            if (_connection.IsClosed)
            {
                // Sending a response failed after FIN. The receive loop still reads to the end, for a
                // goodbye queued behind this message, but nothing more is handled.
                _connectionLost = true;
                _input?.Abandon();
                return;
            }
            _log.LogError("handling {Kind} failed: {Error}", message.Kind, DiagnosticLog.SafeError(error));
        }
    }

    /// <summary>A files-only session's primary connection only keeps the session (and its token) alive.</summary>
    private async Task FilesOnlyLoopAsync()
    {
        var ignored = 0;
        while (await _connection.ReceiveAsync().ConfigureAwait(false) is { } message)
        {
            switch (message)
            {
                case Ping ping:
                    _connection.Post(new Pong { EchoNanos = ping.SentAtNanos });
                    break;
                case DisconnectMessage:
                    return;
                default:
                    if (ignored++ == 0) _log.LogInformation("files-only session ignoring {Kind}", message.Kind);
                    break;
            }
        }
    }

    private async Task HandleAsync(IMessage message)
    {
        if (State == SessionState.InputOnly && message is SelectDisplay or CurtainRequest
            or LiveMicControl or LiveMicAudio or QualityFeedback or RequestKeyframe or ViewportChanged or WindowOptions)
        {
            return;
        }
        switch (message)
        {
            case SelectDisplay select:
                await SelectDisplayAsync(select).ConfigureAwait(false);
                break;
            case WindowOptions options:
                HandleWindowOptions(options);
                break;
            case QualityFeedback feedback:
                _video?.ApplyFeedback(feedback);
                SizeSendBuffer(); // the round trip, or what TCP needs queued, may have moved
                break;
            case RequestKeyframe:
                await RequestKeyframeAsync().ConfigureAwait(false);
                break;
            case ViewportChanged:
                // As on the Mac: geometry is fixed for a capture, so this only forces a keyframe.
                // Casement never sends it; a viewport change arrives as a new selectDisplay.
                await RequestKeyframeAsync().ConfigureAwait(false);
                break;
            case HostCommandMessage command:
                await HandleCommandAsync(command.Command).ConfigureAwait(false);
                break;
            case CurtainRequest request:
                HandleCurtain(request.Enabled);
                break;
            case LiveMicControl control:
                HandleLiveMicControl(control);
                break;
            case LiveMicAudio micAudio:
                HandleLiveMicAudio(micAudio);
                break;
            default:
                break; // dictation, modifierState, …: never advertised, ignored
        }
    }

    private void HandleWindowOptions(WindowOptions options)
    {
        if (options.ShowsCursor is not { } shows || shows == _showsCursor) return;
        _showsCursor = shows;
        // When the client doesn't draw the cursor locally, toggle WGC cursor capture directly;
        // when it does, mirror visibility through CursorPosition as well as the client's local gate.
        if (_cursorWatch is null)
        {
            _capture?.SetCursorVisible(shows);
        }
        else if (!shows)
        {
            var last = _lastCursorState;
            _connection.Post(new CursorPosition { X = last?.X ?? 0, Y = last?.Y ?? 0, IsVisible = false });
        }
        else if (_lastCursorState is { } restored)
        {
            _connection.Post(new CursorPosition { X = restored.X, Y = restored.Y, IsVisible = restored.IsVisible });
        }
    }

    private void HandleCurtain(bool enabled)
    {
        if (_env.Curtain is not { } curtain) return;
        string? problem;
        try
        {
            problem = curtain.Set(enabled, Id, _connection.Post);
        }
        catch (Exception error) when (error is InvalidOperationException or System.ComponentModel.Win32Exception)
        {
            _log.LogError("the curtain failed: {Error}", DiagnosticLog.SafeError(error));
            problem = $"Casement Host couldn't black out this {HostNoun}'s screen.";
        }
        _log.LogInformation("curtain request {Enabled}: {Result}", enabled, problem ?? "done");
        _connection.Post(new CurtainStatus { IsUp = enabled && problem is null, Unavailable = problem });
    }

    // MARK: Streaming

    private async Task SelectDisplayAsync(SelectDisplay select)
    {
        // Only the quality preset changed (the session menu's Quality): the stream keeps going.
        if (_video is { } running && _supervisor.QualityChanged(select))
        {
            running.SetQuality(select.Quality);
            _log.LogInformation("quality preset now {Quality}", select.Quality);
            return;
        }
        _display.Wanted(select);
        if (_captureFailsUntil is null && _listener.Options.CaptureFailsFor is { } fails)
        {
            _captureFailsUntil = _env.Time.GetUtcNow() + fails;
            _log.LogInformation("--capture-fails-for: capture fails for {Seconds} s", fails.TotalSeconds);
        }
        StartMonitoring();
        await ApplyAsync(_supervisor.DeviceAsked(select, _env.Status.Current.IsDisplayAsleep)).ConfigureAwait(false);
    }

    /// <summary>Runs the supervisor's steps in order, feeding each start's and stop's outcome back to it.</summary>
    private async Task ApplyAsync(IReadOnlyList<CaptureStep> steps)
    {
        foreach (var step in steps)
        {
            switch (step)
            {
                case CaptureStep.WakeDisplayAndWait:
                    await WakeDisplayForStreamingAsync().ConfigureAwait(false);
                    break;
                case CaptureStep.Start start:
                    await ApplyAsync(await StartAsync(start.Target).ConfigureAwait(false)).ConfigureAwait(false);
                    break;
                case CaptureStep.Stop stop:
                    if (_capture is { } capture) await CaptureStoppedAsync(capture, stop.Reason).ConfigureAwait(false);
                    break;
                case CaptureStep.SendStatus status:
                    SendStatus(status.Force);
                    break;
                case CaptureStep.WakeDisplay:
                    _env.Power.WakeDisplay();
                    break;
                case CaptureStep.ForceKeyframe:
                    await RequestKeyframeAsync().ConfigureAwait(false);
                    break;
                case CaptureStep.EndSession end:
                    StopTicker();
                    _log.LogError("ending the session: {Reason}", end.Reason);
                    await DisconnectAsync(end.Reason).ConfigureAwait(false);
                    return;
            }
        }
        if (_supervisor.WantsTicks) StartTicker();
        else StopTicker();
    }

    /// <summary>One start, reported to the supervisor. An <see cref="IOException"/> (the connection) still ends the session.</summary>
    private async Task<IReadOnlyList<CaptureStep>> StartAsync(SelectDisplay target)
    {
        try
        {
            var (display, codec) = await StartStreamingAsync(target).ConfigureAwait(false);
            return _supervisor.Started(display, codec);
        }
        catch (Exception error) when (error is not IOException)
        {
            return _supervisor.StartFailed(error.Message, encoder: error is EncoderFailedException);
        }
    }

    /// <summary>Sets up capture and encoding. Throws when there's nothing to capture; callers keep the session.</summary>
    private async Task<(DisplayInfo Display, VideoCodec Codec)> StartStreamingAsync(SelectDisplay select)
    {
        var began = _env.Time.GetTimestamp();
        await StopCaptureAsync().ConfigureAwait(false);
        if (_captureFailsUntil is { } until && _env.Time.GetUtcNow() < until) throw new CaptureUnavailableException("capture fails on purpose (--capture-fails-for)");
        var revision = _env.Status.Current.DesktopRevision;
        var initial = _initialDisplays;
        _initialDisplays = null; // retries, mode changes and later selections always enumerate again
        if (revision != _desktopRevision || _env.Time.GetElapsedTime(_listedAt) > TimeSpan.FromSeconds(1))
            initial = null;
        _desktopRevision = revision;
        var first = await _display.ChooseAsync(select, initial).ConfigureAwait(false);
        StreamSetup? setup = null;
        DisplayInfo chosen;
        HoldFrames();
        try
        {
            if (_display.IsSettling)
            {
                // The desktop is redrawing at a new mode, which takes longer than opening the capture
                // and the encoder: do both now, and show nothing until it has finished.
                if (first is not null) setup = await TryOpenEarlyAsync(select, first).ConfigureAwait(false);
                chosen = await _display.SettleAsync(select).ConfigureAwait(false);
                if (setup is not null && !StillFits(setup, first!, chosen))
                {
                    _log.LogInformation("the display went on changing after the stream was set up; setting it up again");
                    await CloseAsync(setup).ConfigureAwait(false);
                    setup = null;
                }
                if (setup is not null) await _display.WaitForRedrawAsync().ConfigureAwait(false);
            }
            else
            {
                chosen = first!;
            }
            setup ??= await OpenAsync(select, chosen, tentative: false).ConfigureAwait(false);
        }
        catch
        {
            if (setup is not null) await CloseAsync(setup).ConfigureAwait(false);
            DropHeldFrame();
            throw;
        }
        var (_, video, _, codec, fps, width, height, localCursor) = setup;
        _capture = setup.Capture;
        _video = video;
        SizeSendBuffer();
        Display = chosen;
        _input?.SetDisplay(chosen);

        StartClipboardWatch();

        _cursorWatch?.Dispose();
        _cursorWatch = localCursor ? _env.Cursor!.Watch(chosen, state => _queue.Post(() => SendCursor(state))) : null;

        ReleaseFrames(); // onto the queue, so behind streamConfig
        await _connection.SendAsync(new StreamConfig { Display = chosen, Codec = codec, Fps = fps, BitrateKbps = video.BitrateKbps }).ConfigureAwait(false);
        _listener.SessionChanged();
        _log.LogInformation("streaming display {Id} at {Width}x{Height} (encoded {EncodedWidth}x{EncodedHeight}, {Codec}), up to {Fps} fps (asked {Asked}, display {Refresh:0} Hz); stream setup took {Ms} ms",
                            chosen.Id, chosen.PixelWidth, chosen.PixelHeight, width, height, codec, fps, select.TargetFPS, chosen.RefreshRate, (int)_env.Time.GetElapsedTime(began).TotalMilliseconds);
        return (chosen, codec);
    }

    /// <summary>A capture with its encoder, running but not the session's yet.</summary>
    private sealed record StreamSetup(ICaptureStream Capture, VideoPipeline Video, int Generation, VideoCodec Codec, int Fps, int Width, int Height, bool LocalCursor);

    /// <summary>Opens the stream while the display is still settling; null (and why, in the log) when that has to wait until it has.</summary>
    private async Task<StreamSetup?> TryOpenEarlyAsync(SelectDisplay select, DisplayInfo chosen)
    {
        try
        {
            return await OpenAsync(select, chosen, tentative: true).ConfigureAwait(false);
        }
        catch (Exception error)
        {
            _log.LogInformation("the stream couldn't be set up while the display changed ({Error}); trying again once it has", error.Message);
            return null;
        }
    }

    /// <summary>
    /// Whether a stream opened on <paramref name="before"/> can carry on with the display as it settled:
    /// the same pixels, and a capture that is still running and has shown some.
    /// </summary>
    private bool StillFits(StreamSetup setup, DisplayInfo before, DisplayInfo now)
    {
        if (now.Id != before.Id || now.PixelWidth != before.PixelWidth || now.PixelHeight != before.PixelHeight || now.RefreshRate != before.RefreshRate) return false;
        lock (_frameLock) return _heldFrame is not null && _heldGeneration == setup.Generation && _stoppedGeneration != setup.Generation;
    }

    private async Task CloseAsync(StreamSetup setup)
    {
        await SafeDisposeAsync(setup.Video).ConfigureAwait(false); // the encoder, before the capture it reads from
        await SafeDisposeAsync(setup.Capture).ConfigureAwait(false);
    }

    /// <summary>Starts a capture of <paramref name="chosen"/> and an encoder for it. Throws when either can't be had.</summary>
    private async Task<StreamSetup> OpenAsync(SelectDisplay select, DisplayInfo chosen, bool tentative)
    {
        // The display's own refresh rate (after any fitting) bounds it: a 60 Hz mode can't give 120 different frames.
        var fps = AdaptiveController.FpsCap(select.TargetFPS, chosen.RefreshRate);
        var hello = _hello!;
        // A client that draws the pointer itself gets it at its own frame rate, the way Remote
        // Desktop does; leaving it out of the video also stops a moving pointer from costing frames.
        var localCursor = hello.Features?.LocalCursor == true && _env.Cursor is not null;
        var request = new CaptureRequest(chosen, fps, IncludesCursor: !localCursor && _showsCursor);
        var capture = await StartCaptureAsync(request).ConfigureAwait(false);
        while (_display.CaptureSizedForOldMode(capture.FrameWidth, capture.FrameHeight, chosen))
        {
            await SafeDisposeAsync(capture).ConfigureAwait(false);
            if (tentative && _display.HasSettled) throw new CaptureUnavailableException("capture is still sized for the old mode");
            await Task.Delay(TimeSpan.FromMilliseconds(100), _env.Time, CancellationToken.None).ConfigureAwait(false);
            capture = await StartCaptureAsync(request).ConfigureAwait(false);
        }
        var generation = _captureGeneration;
        var (width, height) = VideoGeometry.EncodedSize(capture.FrameWidth, capture.FrameHeight, hello.MaxDecodeWidth, hello.MaxDecodeHeight);
        // Frames at 120 differ less than at 60, so the start bitrate is the 60 fps one; AIMD climbs from there.
        var adaptive = new AdaptiveController(AdaptiveController.StartBitrate(width * height, Math.Min(fps, 60)), _env.Time, select.Quality);
        var codec = ChooseCodec(select.PreferredCodec, _env.Encoders.SupportedCodecs, hello.SupportedCodecs);
        try
        {
            VideoEncoderSettings Settings() => new(codec, width, height, fps, adaptive.BitrateKbps, adaptive.MaxQP, tentative);
            IVideoEncoder encoder;
            try
            {
                try
                {
                    encoder = _env.Encoders.Create(capture, Settings());
                }
                catch (CaptureUnavailableException error) when (!tentative && codec != VideoCodec.H264 && _env.Encoders.SupportedCodecs.Contains(VideoCodec.H264))
                {
                    // Advertised but refused on this capture's GPU (another adapter has the HEVC
                    // encoder, or the driver turned the settings down): H.264 still gets a picture.
                    _log.LogWarning("{Codec} encoder unavailable ({Error}); streaming H.264", codec, DiagnosticLog.SafeError(error));
                    codec = VideoCodec.H264;
                    encoder = _env.Encoders.Create(capture, Settings());
                }
            }
            catch (Exception error) when (error is not IOException and not EncoderFailedException)
            {
                // Counted toward the supervisor's EncoderFailureLimit, unlike a missing display.
                throw new EncoderFailedException("the video encoder couldn't be made: " + error.Message, error);
            }
            var video = new VideoPipeline(encoder, capture, codec, fps, adaptive, _connection, _queue, _env.Time, _nextSequence,
                                          error => EncoderFailedAsync(capture, "encoder failed: " + error.Message), _log);
            video.BitrateChanged = stats =>
            {
                _connection.Post(stats);
                SizeSendBuffer();
            };
            video.FirstFrameSent = _supervisor.EncoderWorked;
            video.Start();
            return new StreamSetup(capture, video, generation, codec, fps, width, height, localCursor);
        }
        catch
        {
            await capture.DisposeAsync().ConfigureAwait(false);
            throw;
        }
    }

    /// <summary><c>restoreDisplays</c>: put the mode back now and stream the display as it is.</summary>
    private async Task RestoreDisplaysAsync()
    {
        if (!_display.StopFitting() || _supervisor.Wanted is null)
        {
            _display.RestoreNow();
            return;
        }
        // Stop first: a running capture would stop itself on the size change, and its late stop
        // could land on the capture that replaces it.
        await StopCaptureAsync().ConfigureAwait(false);
        _display.RestoreNow();
        await ApplyAsync(_supervisor.RestartAsked("display mode restored")).ConfigureAwait(false);
    }

    /// <summary>
    /// The codec to stream: the client's <c>preferredCodec</c> when this host can encode it, else the
    /// host's best (the first of <paramref name="hostCodecs"/>, HEVC when there is an HEVC encoder),
    /// as the Mac does with <c>preferredCodec ?? .hevc</c>. A codec the client's <c>hello</c> left
    /// out of a non-empty <c>supportedCodecs</c> is never chosen; H.264 is the last resort.
    /// </summary>
    public static VideoCodec ChooseCodec(VideoCodec? preferred, IReadOnlyList<VideoCodec> hostCodecs, IReadOnlyList<VideoCodec>? clientCodecs)
    {
        bool Usable(VideoCodec codec) => hostCodecs.Contains(codec) && (clientCodecs is not { Count: > 0 } || clientCodecs.Contains(codec));
        if (preferred is { } wanted && Usable(wanted)) return wanted;
        foreach (var codec in hostCodecs)
            if (Usable(codec)) return codec;
        return VideoCodec.H264;
    }

    /// <summary>The pointer's look first, then where it is and whether it shows, on the control lane.</summary>
    /// <summary>Made to fit one frame first: an oversized one would close the connection at the device.</summary>
    private void SendClipboard(ClipboardPayload payload)
    {
        var (fitted, trimmed) = payload.FittingTheWire();
        if (trimmed != ClipboardTrimmed.None)
            _log.LogInformation("clipboard too large for one message; left out {Trimmed} (1 image, 2 rich text, 4 text)", (int)trimmed);
        if (fitted.IsEmpty) return;
        _connection.PostBulk(fitted);
    }

    private void StartClipboardWatch()
    {
        if (_clipboardWatch is null)
        {
            _clipboardWatch = _env.Clipboard.Watch(payload => _queue.Post(() =>
            {
                if (State is SessionState.Streaming or SessionState.InputOnly && !payload.IsEmpty) SendClipboard(payload);
            }));
        }
        // Once per session, not per capture restart: every resend overwrote what the person had
        // copied on the device since.
        if (!_sentInitialClipboard)
        {
            _sentInitialClipboard = true;
            if (_env.Clipboard.Read() is { IsEmpty: false } initial) SendClipboard(initial);
        }
    }

    private void SendCursor(CursorState state)
    {
        if (State != SessionState.Streaming || _cursorWatch is null) return;
        _lastCursorState = state;
        if (state.Shape is { } shape) _connection.Post(shape);
        _connection.Post(new CursorPosition { X = state.X, Y = state.Y, IsVisible = state.IsVisible && _showsCursor });
    }

    private void OnCapturedFrame(int generation, ICapturedFrame frame)
    {
        ICapturedFrame? replaced;
        lock (_frameLock)
        {
            if (!_holdsFrames)
            {
                Deliver(generation, frame);
                return;
            }
            replaced = _heldFrame;
            _heldFrame = frame;
            _heldGeneration = generation;
        }
        replaced?.Dispose();
    }

    private void Deliver(int generation, ICapturedFrame frame)
    {
        if (!_queue.Post(() => Ingest(generation, frame))) frame.Dispose();
    }

    /// <summary>
    /// From here until <see cref="ReleaseFrames"/> only the newest captured frame is kept: the stream is
    /// being set up, and until it is there is nothing to show frames on, or nothing finished to show.
    /// </summary>
    private void HoldFrames()
    {
        DropHeldFrame();
        lock (_frameLock) _holdsFrames = true;
    }

    /// <summary>The stream is up: the kept frame goes first, then every one as it comes.</summary>
    private void ReleaseFrames()
    {
        lock (_frameLock)
        {
            _holdsFrames = false;
            if (_heldFrame is { } frame) Deliver(_heldGeneration, frame);
            _heldFrame = null;
        }
    }

    private void DropHeldFrame()
    {
        ICapturedFrame? held;
        lock (_frameLock)
        {
            _holdsFrames = false;
            held = _heldFrame;
            _heldFrame = null;
        }
        held?.Dispose();
    }

    /// <summary>Starts a capture whose stop callback is ignored once a newer start has replaced it.</summary>
    private Task<ICaptureStream> StartCaptureAsync(CaptureRequest request)
    {
        var generation = ++_captureGeneration;
        return _env.Screen.StartAsync(request, frame => OnCapturedFrame(generation, frame),
                                      reason => OnCaptureStopped(generation, reason), CancellationToken.None);
    }

    private void OnCaptureStopped(int generation, string reason)
    {
        lock (_frameLock) _stoppedGeneration = generation;
        _queue.Post(async () =>
        {
            // Only the capture that is current: a stop from a replaced one (posted before it was
            // disposed, say a capture that came up sized for the old display mode) is old news.
            if (generation == _captureGeneration && _capture is not null) await CaptureStoppedAsync(_capture, reason).ConfigureAwait(false);
        });
    }

    /// <summary>A captured frame: the supervisor hears the picture is back, the pipeline takes the frame.</summary>
    private async Task Ingest(int generation, ICapturedFrame frame)
    {
        // An old texture may be from another GPU. It must neither reach this encoder
        // nor satisfy the first-frame watchdog for the replacement.
        if (generation != _captureGeneration || _capture is null || _video is not { } video || State != SessionState.Streaming)
        {
            frame.Dispose();
            return;
        }
        await ApplyAsync(_supervisor.FrameArrived()).ConfigureAwait(false);
        await video.IngestAsync(frame).ConfigureAwait(false);
    }

    /// <summary>Keeps no more picture in the send buffer than the link needs, so a slow moment doesn't play out as old frames.</summary>
    private void SizeSendBuffer()
    {
        if (_video is { } video) _connection.SizeSendBuffer(video.BitrateKbps, video.BaselineRttMillis);
    }

    private Task RequestKeyframeAsync() => _video?.RequestKeyframeAsync() ?? Task.CompletedTask;

    private Task OnVideoDrained() => _video?.LaneDrainedAsync() ?? Task.CompletedTask;

    // MARK: Commands, status, display sleep

    private async Task HandleCommandAsync(HostCommand command)
    {
        switch (command)
        {
            case HostCommand.SleepDisplay:
                _supervisor.SleepAsked();
                _env.Power.SleepDisplay();
                break;
            case HostCommand.WakeDisplay:
                await ApplyAsync(_supervisor.WakeAsked()).ConfigureAwait(false); // Wake doubles as Retry
                break;
            case HostCommand.LockScreen:
                _env.Power.LockScreen();
                break;
            case HostCommand.RefreshDisplays:
                _initialDisplays = null;
                var displays = await _env.Screen.GetDisplaysAsync(CancellationToken.None).ConfigureAwait(false);
                _connection.Post(new DisplayList { Displays = displays });
                break;
            case HostCommand.RestoreDisplays:
                await RestoreDisplaysAsync().ConfigureAwait(false);
                break;
            case HostCommand.ReleaseAllInput:
                break; // the input lane's
            case HostCommand.OpenSiri:
                break; // a Mac's; this host never advertises it
        }
    }

    private HostStatus CurrentStatus()
    {
        var conditions = _env.Status.Current;
        return new HostStatus
        {
            IsScreenLocked = conditions.IsScreenLocked,
            IsSecureInputActive = conditions.IsSecureDesktop,
            InputPath = HostInputPath.Native,
            Message = conditions.Message,
            IsDisplayAsleep = conditions.IsDisplayAsleep,
            IsScreenUnavailable = _supervisor.ScreenUnavailable && !conditions.IsDisplayAsleep,
            BlockedAdminApp = conditions.BlockedAdminApp,
            ControlsSecureDesktop = conditions.ControlsSecureDesktop ? true : null,
            CanSendEscape = conditions.IsSecureDesktop && conditions.CanSendEscape ? true : null,
        };
    }

    private void SendStatus(bool force = false)
    {
        var status = CurrentStatus();
        _input?.NoteSecureDesktop(status.IsSecureInputActive);
        if (!force && status == _lastStatus) return;
        _lastStatus = status;
        _connection.Post(status);
    }

    /// <summary>Session-long pieces, set up with the first stream and kept through capture restarts.</summary>
    private void StartMonitoring()
    {
        if (_monitoring) return;
        _monitoring = true;
        _keepAwake = _env.Power.KeepAwake();
        _statusWatch = _env.Status.Watch(() =>
        {
            // Input stops at once; the rest waits its turn, which an encoder can be holding up.
            _input?.NoteSecureDesktop(_env.Status.Current.IsSecureDesktop);
            _queue.Post(HostStatusChangedAsync);
        });
    }

    private async Task HostStatusChangedAsync()
    {
        if (State == SessionState.InputOnly)
        {
            await ApplyAsync(_supervisor.StatusChanged(_env.Status.Current.IsDisplayAsleep)).ConfigureAwait(false);
            return;
        }
        if (State != SessionState.Streaming) return;
        var now = _env.Status.Current;
        var wasLocked = _lastStatus?.IsScreenLocked == true;
        if (now.IsScreenLocked && _activeLiveMicStreamId is not null)
            StopLiveMic(notify: true, LiveMicState.Unavailable, "The PC locked, so Live Mic stopped.");
        else if (wasLocked && !now.IsScreenLocked && _clientTakesLiveMic && _env.LiveMic is { } liveMic && _activeLiveMicStreamId is null)
            PostLiveMicStatus(liveMic.Status(Id));
        var desktopChanged = now.DesktopRevision != _desktopRevision ||
            (_lastStatus is { IsSecureInputActive: true } && !now.IsSecureDesktop && !now.IsScreenLocked) ||
            (wasLocked && !now.IsScreenLocked);
        await ApplyAsync(_supervisor.StatusChanged(now.IsDisplayAsleep, desktopChanged)).ConfigureAwait(false);
    }

    /// <summary>Wakes the display and waits (up to ~3 s) for it to be awake with displays listed.</summary>
    private async Task WakeDisplayForStreamingAsync()
    {
        _env.Power.WakeDisplay();
        var started = _env.Time.GetTimestamp();
        while (_env.Time.GetElapsedTime(started) < TimeSpan.FromSeconds(3))
        {
            if (!_env.Status.Current.IsDisplayAsleep && (await _env.Screen.GetDisplaysAsync(CancellationToken.None).ConfigureAwait(false)).Count > 0) break;
            await Task.Delay(TimeSpan.FromMilliseconds(150), _env.Time, CancellationToken.None).ConfigureAwait(false);
        }
    }

    // MARK: Capture watchdog

    /// <summary>Ticks the supervisor every <see cref="CaptureSupervisor.TickInterval"/> while it wants the clock (capture lost, or up without a frame yet).</summary>
    private void StartTicker()
    {
        if (_tickerRunning) return;
        _tickerRunning = true;
        var tick = _supervisor.Timing.TickInterval;
        _ticker.Change(tick, tick);
    }

    private void StopTicker()
    {
        if (!_tickerRunning) return;
        _tickerRunning = false;
        _ticker.Change(Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
    }

    private async Task TickSupervisorAsync()
    {
        if (!_tickerRunning || State != SessionState.Streaming) return;
        await ApplyAsync(_supervisor.Tick()).ConfigureAwait(false);
    }

    /// <summary>Capture stopped by itself (or its encoder failed, or it never framed): the session, input, and power carry on; only capture waits.</summary>
    private async Task CaptureStoppedAsync(ICaptureStream capture, string reason)
    {
        if (!ReferenceEquals(capture, _capture)) return;
        await StopCaptureAsync().ConfigureAwait(false);
        await ApplyAsync(_supervisor.CaptureStopped(reason)).ConfigureAwait(false);
    }

    /// <summary>
    /// The capture's encoder failed (an error from it, or <see cref="VideoPipeline.FailureLimit"/>
    /// encodes in a row came to nothing): it goes with its capture, and the supervisor makes a new one
    /// after its encoder backoff, or ends the session after <see cref="CaptureSupervisor.EncoderFailureLimit"/>.
    /// </summary>
    private async Task EncoderFailedAsync(ICaptureStream capture, string reason)
    {
        if (!ReferenceEquals(capture, _capture)) return;
        await StopCaptureAsync().ConfigureAwait(false);
        await ApplyAsync(_supervisor.EncoderFailed(reason)).ConfigureAwait(false);
    }

    /// <summary>Stops capture and encoding only; input, power, and status stay.</summary>
    private async Task StopCaptureAsync()
    {
        var capture = _capture;
        var video = _video;
        _cursorWatch?.Dispose();
        _cursorWatch = null;
        _capture = null;
        _video = null;
        if (video is not null)
        {
            _nextSequence = video.NextSequence;
            await video.DisposeAsync().ConfigureAwait(false); // the kept frame and the encoder, before the capture they came from
        }
        if (capture is not null) await SafeDisposeAsync(capture).ConfigureAwait(false);
    }

    private async Task SafeDisposeAsync(IAsyncDisposable disposable)
    {
        try
        {
            await disposable.DisposeAsync().ConfigureAwait(false);
        }
        catch (Exception error)
        {
            _log.LogError("stopping {Type} failed: {Error}", disposable.GetType().Name, DiagnosticLog.SafeError(error));
        }
    }

    // MARK: Files

    /// <summary>
    /// A second connection presented this session's token: run file transfers on it, if the
    /// session is live, the client said it takes files, and no channel is attached yet.
    /// </summary>
    internal async Task<FileTransferEngine?> AttachFileChannelAsync(FramedConnection channel)
    {
        // Files-only sessions skip whois at the handshake; the device's name is worth it here.
        await _peerLookup.Value.ConfigureAwait(false);
        FileTransferEngine? engine = null;
        await _queue.RunAsync(() =>
        {
            if (State is not (SessionState.Streaming or SessionState.FilesOnly) || !_clientTakesFiles || _fileEngine is not null) return Task.CompletedTask;
            engine = new FileTransferEngine(channel, FileTransferRole.Host, new FileTransferConfiguration
            {
                ReceiveDirectory = _env.Files.ReceiveDirectory,
                Store = _env.Files,
                PartialDirectory = _listener.ResumeFolderFor,
                Sender = new FileSender(ClientName, Fingerprint),
            }, _env.Logging.CreateLogger("Vantage.Files"));
            _fileEngine = engine;
            return Task.CompletedTask;
        }).ConfigureAwait(false);
        if (engine is null)
        {
            _log.LogError("refusing a file channel (session {State}, files {Files})", State, _clientTakesFiles);
            channel.Close();
        }
        return engine;
    }

    // MARK: Live microphone passthrough

    private void PostLiveMicStatus(LiveMicStatus status)
    {
        if (status.HostListening == true && _env.Status.Current.IsScreenLocked)
            status = status with { HostListening = false };
        _connection.Post(status);
    }

    private void HandleLiveMicControl(LiveMicControl control)
    {
        if (State != SessionState.Streaming || !_clientTakesLiveMic || _env.LiveMic is not { } liveMic) return;
        switch (control.Action)
        {
            case LiveMicAction.Start:
                if (_env.Status.Current.IsScreenLocked)
                {
                    _connection.Post(new LiveMicStatus
                    {
                        State = LiveMicState.Unavailable,
                        StreamId = control.StreamId,
                        Message = "Unlock the PC to use Live Mic.",
                    });
                    return;
                }
                var started = liveMic.Start(control.StreamId, Id);
                _activeLiveMicStreamId = started.State == LiveMicState.Active ? started.StreamId : null;
                _connection.Post(started);
                break;
            case LiveMicAction.Stop:
                liveMic.Stop(control.StreamId, Id);
                if (_activeLiveMicStreamId == control.StreamId) _activeLiveMicStreamId = null;
                PostLiveMicStatus(liveMic.Status(Id));
                break;
        }
    }

    private void HandleLiveMicAudio(LiveMicAudio audio)
    {
        if (State != SessionState.Streaming || !_clientTakesLiveMic || _activeLiveMicStreamId is null || _env.LiveMic is not { } liveMic) return;
        if (_env.Status.Current.IsScreenLocked)
        {
            StopLiveMic(notify: true, LiveMicState.Unavailable, "Unlock the PC to use Live Mic.");
            return;
        }
        liveMic.Write(audio, Id);
    }

    private void StopLiveMic(bool notify, LiveMicState state = LiveMicState.Ready, string? message = null)
    {
        var previousId = _activeLiveMicStreamId;
        _activeLiveMicStreamId = null;
        _env.LiveMic?.Stop(null, Id);
        if (notify && previousId is not null && _clientTakesLiveMic)
        {
            _connection.Post(new LiveMicStatus
            {
                State = state,
                StreamId = previousId,
                Message = message,
            });
        }
    }

    // MARK: Audio

    /// <summary>
    /// Starts the PC's sound (Mac <c>HostSession.startAudio</c>): <c>audioConfig</c> first, then
    /// capture feeding the encoder, whose packets go straight onto the control lane from its own
    /// loop (never through this queue, so input and video never wait on sound, nor sound on them).
    /// Any failure answers <c>audioConfig.unavailable</c> instead.
    /// </summary>
    private async Task StartAudioAsync(SerialQueue audio)
    {
        if (_audioCapture is not null || _ended.IsCancellationRequested || State != SessionState.Streaming) return;
        if (_env.Audio is not { } source)
        {
            _connection.Post(AudioConfig.UnavailableBecause($"This {HostNoun} can't capture its sound."));
            return;
        }
        var began = _env.Time.GetTimestamp();
        var connection = _connection;
        var encoder = new AudioStreamEncoder(packet =>
        {
            if (!connection.PostAudio(packet)) Interlocked.Increment(ref _audioDropped);
        }, _env.Logging.CreateLogger("Vantage.Audio"));
        IAudioCapture capture;
        try
        {
            // Queued before capture starts: the control lane is in order, so it precedes every packet.
            _connection.Post(encoder.Config);
            capture = await source.StartAsync(block => encoder.Enqueue(block),
                                              reason => audio.Post(() => AudioStoppedAsync(encoder, reason)),
                                              _ended.Token).ConfigureAwait(false);
        }
        catch (Exception error)
        {
            await encoder.DisposeAsync().ConfigureAwait(false);
            if (error is OperationCanceledException) return; // the session ended meanwhile
            if (error is not AudioUnavailableException) throw;
            _log.LogError("audio didn't start: {Error}", DiagnosticLog.SafeError(error));
            _connection.Post(AudioConfig.UnavailableBecause(error.Message));
            return;
        }
        _audioCapture = capture;
        _audioEncoder = encoder;
        _audioDropped = 0;
        _log.LogInformation("audio started ({Source}) in {Ms:0} ms", capture.Description, _env.Time.GetElapsedTime(began).TotalMilliseconds);
    }

    private async Task StopAudioAsync()
    {
        if (_audioCapture is not { } capture || _audioEncoder is not { } encoder) return;
        _audioCapture = null;
        _audioEncoder = null;
        await SafeDisposeAsync(capture).ConfigureAwait(false);
        await SafeDisposeAsync(encoder).ConfigureAwait(false);
        var dropped = Interlocked.Read(ref _audioDropped);
        _log.LogInformation("audio stopped after {Packets} packets{Dropped}", encoder.PacketsSent,
                            dropped > 0 ? $" ({dropped} dropped behind a stalled connection)" : "");
    }

    /// <summary>Capture stopped on its own and couldn't restart: tell the client why.</summary>
    private async Task AudioStoppedAsync(AudioStreamEncoder encoder, string reason)
    {
        if (!ReferenceEquals(encoder, _audioEncoder)) return;
        _log.LogError("audio stopped: {Reason}", reason);
        await StopAudioAsync().ConfigureAwait(false);
        if (State == SessionState.Streaming) _connection.Post(AudioConfig.UnavailableBecause(reason));
    }

    // MARK: Teardown

    private async Task TeardownAsync()
    {
        await _ended.CancelAsync().ConfigureAwait(false);
        if (_input is { } input)
        {
            // What was sent before the end still goes in. Only input waiting for a stream being set
            // up waits for the queue; otherwise held keys and buttons are up at once.
            if (input.IsHeld) await _queue.RunAsync(() => Task.CompletedTask).ConfigureAwait(false);
            await input.EndAsync().ConfigureAwait(false);
        }
        await _queue.RunAsync(async () =>
        {
            if (State == SessionState.Closed) return;
            var wasStreaming = State == SessionState.Streaming;
            var wasInputOnly = State == SessionState.InputOnly;
            State = SessionState.Closed;
            _listener.AttachTokens.Revoke(this);
            StopTicker();
            _ticker.Dispose();
            if (wasStreaming)
            {
                if (_liveMicSubscribed)
                {
                    _liveMicSubscribed = false;
                    _activeLiveMicStreamId = null;
                    _env.LiveMic?.SessionEnded(Id);
                }
                _env.Curtain?.SessionEnded(Id);
                if (_audioQueue is { } audio)
                {
                    audio.Post(StopAudioAsync);
                    audio.Complete();
                }
                await StopCaptureAsync().ConfigureAwait(false);
                _display.RestoreAtEnd(_saidGoodbye);
            }
            if (wasStreaming || wasInputOnly)
            {
                _clipboardWatch?.Dispose();
                _cursorWatch?.Dispose();
                _statusWatch?.Dispose();
                _keepAwake?.Dispose();
            }
        }).ConfigureAwait(false);
        if (_audioQueue is { } audioQueue) await audioQueue.Completion.ConfigureAwait(false);
        State = SessionState.Closed;
        _connection.Close();
        _queue.Complete();
        _listener.SessionEnded(this);
        _over.TrySetResult();
    }
}
