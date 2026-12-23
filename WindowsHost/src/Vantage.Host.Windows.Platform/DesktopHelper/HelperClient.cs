using System.IO.Pipes;
using System.Security.Cryptography;
using System.Threading.Channels;
using Microsoft.Extensions.Logging;
using Vantage.Protocol.Auth;
using Vantage.Protocol.DesktopHelper;
using Vantage.Protocol.Host;
using Vantage.Protocol.Input;
using Windows.Win32;

namespace Vantage.Host.Windows.DesktopHelper;

/// <summary>
/// The host's link to the SYSTEM desktop helper (<see cref="SecureDesktopHelper"/>), when Casement
/// Host Service is installed. It connects to this session's pipe, checks the helper's signature
/// against the public key in Program Files (so a program that took the pipe's name first gets
/// nothing, not even the keys typed at the lock screen), follows which desktop has the input, and
/// relays input and the secure desktop's frames. It tries again every few seconds while it isn't
/// connected; everything works as before without it.
/// </summary>
public sealed class HelperClient : IDisposable
{
    private static readonly TimeSpan s_retry = TimeSpan.FromSeconds(3);

    private readonly ILogger _log;
    private readonly IEd25519 _ed25519;
    private readonly CancellationTokenSource _stop = new();
    private readonly Lock _lock = new();
    private readonly RepeatSuppressor _touchSendSuppressor = new();
    private Channel<HelperMessage>? _outgoing;
    private HelperDesktopKind _desktop = HelperDesktopKind.Default;
    private bool _connected;
    private uint _version;
    /// <summary>What to say hello with: the newest version, or the helper's own once it has answered with an older one.</summary>
    private uint _helloVersion = HelperPipe.Version;
    private bool _retryNow;
    private Action<HelperFrame>? _onFrame;
    private Action<string>? _onCaptureStopped;
    private bool _loggedWaiting;

    /// <param name="logging">Loggers (category <c>Vantage.Helper</c>).</param>
    /// <param name="ed25519">Checks the helper's signature.</param>
    public HelperClient(ILoggerFactory logging, IEd25519 ed25519)
    {
        _log = logging.CreateLogger("Vantage.Helper");
        _ed25519 = ed25519;
        _ = Task.Run(() => RunAsync(_stop.Token));
    }

    /// <summary>Raised (any thread) when the helper connects or goes, or the input desktop changes.</summary>
    public event Action? Changed;

    /// <summary>A verified helper is connected.</summary>
    public bool IsConnected
    {
        get { lock (_lock) return _connected; }
    }

    /// <summary>The helper is connected and the secure desktop (lock screen, administrator prompt, Ctrl+Alt+Del) has the input.</summary>
    public bool IsSecureDesktopUp => InputDesktop != HelperDesktopKind.Default;

    // A change from one non-default desktop to another also invalidates duplication.
    internal HelperDesktopKind InputDesktop
    {
        get { lock (_lock) return _connected ? _desktop : HelperDesktopKind.Default; }
    }

    /// <summary>
    /// Asks the helper to put this session, parked by Remote Desktop, back on the PC's screen,
    /// locked (<see cref="SessionPlacements.BringToConsole"/>). False when no helper is connected or
    /// the installed one is too old to know how (Host 1.8 to 1.11's).
    /// </summary>
    public bool BringToConsole()
    {
        Channel<HelperMessage>? outgoing;
        lock (_lock) outgoing = _connected && _version >= HelperPipe.ConsoleReturnVersion ? _outgoing : null;
        return outgoing is not null && outgoing.Writer.TryWrite(new HelperBringToConsole());
    }

    /// <summary>Has the helper inject <paramref name="actions"/> (queued in order; dropped if it isn't connected).</summary>
    public bool SendInput(ReadOnlySpan<InputAction> actions)
    {
        Channel<HelperMessage>? outgoing;
        uint version;
        lock (_lock)
        {
            outgoing = _connected ? _outgoing : null;
            version = _version;
        }
        if (outgoing is null) return false;
        (int X, int Y)? cursorPos = null;
        if (version < HelperPipe.RelativeInputVersion && PInvoke.GetCursorPos(out var pt))
            cursorPos = (pt.X, pt.Y);
        var prepared = HelperPipe.PrepareInputForVersion(actions, version, cursorPos);
        return prepared is not null && outgoing.Writer.TryWrite(new HelperInput(prepared));
    }

    /// <summary>The connected helper can inject fingers (an older one, not updated since Host 1.24, can't).</summary>
    public bool TakesTouch
    {
        get { lock (_lock) return _connected && _version >= HelperPipe.TouchVersion; }
    }

    /// <summary>Has the helper inject these fingers (none: cancel the ones still down); false if it can't.</summary>
    public bool SendTouch(ReadOnlySpan<TouchPoint> contacts)
    {
        Channel<HelperMessage>? outgoing;
        string? failureReason = null;
        lock (_lock)
        {
            if (!_connected)
            {
                outgoing = null;
                failureReason = "disconnected";
            }
            else if (_version < HelperPipe.TouchVersion)
            {
                outgoing = null;
                failureReason = "incompatibleVersion";
            }
            else
            {
                outgoing = _outgoing;
                if (outgoing is null) failureReason = "disconnected";
            }
        }
        if (outgoing is null)
        {
            LogTouchSendFailure(failureReason!);
            return false;
        }
        if (!outgoing.Writer.TryWrite(new HelperTouch(contacts.ToArray())))
        {
            LogTouchSendFailure("enqueueRejected");
            return false;
        }
        lock (_lock)
        {
            if (_touchSendSuppressor.TryRecover(out var previous, out var suppressed))
                _log.LogInformation("helper SendTouch recovered (was {Reason}, suppressed {Count})", previous, suppressed);
        }
        return true;
    }

    private void LogTouchSendFailure(string reason)
    {
        bool logNow;
        int suppressed;
        lock (_lock)
            logNow = _touchSendSuppressor.ShouldLog(reason, Environment.TickCount64, out suppressed);
        if (!logNow) return;
        if (suppressed > 0)
            _log.LogWarning("helper SendTouch rejected ({Reason}, suppressed {Count})", reason, suppressed);
        else
            _log.LogWarning("helper SendTouch rejected ({Reason})", reason);
    }

    /// <summary>
    /// Asks the helper to capture <paramref name="monitorDevice"/>; frames (and a stop it reports)
    /// arrive on the pipe's thread, one at a time. Dispose the result to stop. One capture at a
    /// time: a new one replaces the last.
    /// </summary>
    public IDisposable StartCapture(string monitorDevice, int maxFps, Action<HelperFrame> onFrame, Action<string> onStopped)
    {
        bool sent;
        lock (_lock)
        {
            _onFrame = onFrame;
            _onCaptureStopped = onStopped;
            sent = _connected && _outgoing?.Writer.TryWrite(new HelperStartCapture(monitorDevice, (uint)Math.Clamp(maxFps, 1, 60))) == true;
        }
        if (!sent) onStopped("the desktop helper could not start capture");
        return new CaptureLease(this, onFrame);
    }

    private void StopCapture(Action<HelperFrame> owner)
    {
        lock (_lock)
        {
            if (_onFrame != owner) return;
            _onFrame = null;
            _onCaptureStopped = null;
            // Order lease changes with their commands. A delayed stop cannot
            // overtake the next lease and stop its new capture.
            if (_outgoing is { } outgoing && !outgoing.Writer.TryWrite(new HelperStopCapture()))
                outgoing.Writer.TryComplete();
        }
    }

    private async Task RunAsync(CancellationToken stop)
    {
        while (!stop.IsCancellationRequested)
        {
            if (HelperInstall.IsInstalled && HelperInstall.ReadPublicKey() is { } publicKey)
            {
                try
                {
                    await ConnectAndServeAsync(publicKey, stop).ConfigureAwait(false);
                }
                catch (Exception ex) when (ex is IOException or InvalidDataException or TimeoutException or UnauthorizedAccessException
                                               or OperationCanceledException or ChannelClosedException)
                {
                    if (!stop.IsCancellationRequested && !_loggedWaiting) _log.LogInformation("desktop helper not reachable: {Message}", ex.Message);
                    _loggedWaiting = true;
                }
                finally
                {
                    SetDisconnected();
                }
            }
            if (_retryNow)
            {
                _retryNow = false;
                continue;
            }
            // Ask for the newest version again on any later reconnect (e.g. after the service is
            // turned off and on to update it) so a downgraded version doesn't stick for the host's lifetime.
            _helloVersion = HelperPipe.Version;
            try { await Task.Delay(s_retry, stop).ConfigureAwait(false); }
            catch (OperationCanceledException) { return; }
        }
    }

    private async Task ConnectAndServeAsync(byte[] publicKey, CancellationToken stop)
    {
        if (!PInvoke.ProcessIdToSessionId(PInvoke.GetCurrentProcessId(), out var session)) return;
        using var pipe = new NamedPipeClientStream(".", HelperPipe.PipeName(session), PipeDirection.InOut, PipeOptions.Asynchronous);
        await pipe.ConnectAsync(1000, stop).ConfigureAwait(false);
        using var channel = new HelperChannel(pipe);

        var nonce = RandomNumberGenerator.GetBytes(32);
        await channel.SendAsync(new HelperHello(_helloVersion, nonce), stop).ConfigureAwait(false);
        uint version;
        using (var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop))
        {
            timeout.CancelAfter(TimeSpan.FromSeconds(5));
            if (await channel.ReadAsync(timeout.Token).ConfigureAwait(false) is not HelperWelcome welcome)
                throw new InvalidDataException("the helper didn't answer hello");
            if (!_ed25519.Verify(publicKey, HelperProof.Transcript(session, nonce), welcome.Signature))
            {
                _log.LogWarning("something without the helper's key answered on its pipe; not using it");
                throw new InvalidDataException("the helper's signature didn't check out");
            }
            if (welcome.Version < HelperPipe.MinVersion || welcome.Version > _helloVersion)
            {
                _log.LogWarning("the desktop helper ({Build}) speaks version {Theirs}, this host {Oldest} to {Ours}: turn Control administrator prompts and apps off and on to update it",
                                welcome.Build, welcome.Version, HelperPipe.MinVersion, HelperPipe.Version);
                await Task.Delay(Timeout.InfiniteTimeSpan, stop).ConfigureAwait(false);
                return;
            }
            if (welcome.Version < _helloVersion)
            {
                // Older helpers (version 1) hang up on a newer hello, and negotiating down keeps
                // our agreed version exact on the next connection attempt.
                _log.LogInformation("the desktop helper ({Build}) is an older one (version {Theirs}): turn Control administrator prompts and apps off and on to update it",
                                    welcome.Build, welcome.Version);
                _helloVersion = welcome.Version;
                _retryNow = true;
                return;
            }
            version = welcome.Version;
            _log.LogInformation("desktop helper {Build} connected (version {Version})", welcome.Build, version);
        }
        _loggedWaiting = false;

        // TryWrite must report a full channel for capture control messages.
        var outgoing = Channel.CreateBounded<HelperMessage>(new BoundedChannelOptions(512) { SingleReader = true });
        using var connection = CancellationTokenSource.CreateLinkedTokenSource(stop);
        var connected = connection.Token;
        lock (_lock)
        {
            _outgoing = outgoing;
            _version = version;
        }
        var writer = Task.Run(async () =>
        {
            try
            {
                await foreach (var message in outgoing.Reader.ReadAllAsync(connected).ConfigureAwait(false))
                    await channel.SendAsync(message, connected).ConfigureAwait(false);
            }
            finally { connection.Cancel(); }
        }, stop);

        try
        {
            while (await channel.ReadAsync(connected).ConfigureAwait(false) is { } message)
            {
                switch (message)
                {
                    case HelperDesktop desktop:
                        bool changed;
                        lock (_lock)
                        {
                            changed = !_connected || _desktop != desktop.Desktop;
                            _connected = true;
                            _desktop = desktop.Desktop;
                        }
                        if (changed)
                        {
                            _log.LogInformation("input desktop: {Desktop}", desktop.Desktop);
                            Changed?.Invoke();
                        }
                        break;
                    case HelperFrame frame:
                        Action<HelperFrame>? onFrame;
                        lock (_lock) onFrame = _onFrame;
                        onFrame?.Invoke(frame);
                        break;
                    case HelperCaptureStopped stopped:
                        Action<string>? onStopped;
                        lock (_lock) onStopped = _onCaptureStopped;
                        onStopped?.Invoke(stopped.Reason);
                        break;
                    default:
                        throw new InvalidDataException($"unexpected {message.Kind} from the helper");
                }
            }
        }
        finally
        {
            connection.Cancel();
            outgoing.Writer.TryComplete();
            try { await writer.ConfigureAwait(false); }
            catch (Exception ex) when (ex is IOException or OperationCanceledException or ObjectDisposedException) { }
        }
    }

    private void SetDisconnected()
    {
        bool was;
        Action<string>? onStopped;
        lock (_lock)
        {
            was = _connected;
            _connected = false;
            _outgoing = null;
            _desktop = HelperDesktopKind.Default;
            onStopped = _onCaptureStopped;
        }
        if (!was) return;
        _log.LogInformation("desktop helper disconnected");
        onStopped?.Invoke("the desktop helper went away");
        Changed?.Invoke();
    }

    public void Dispose()
    {
        _stop.Cancel();
        _stop.Dispose();
    }

    private sealed class CaptureLease(HelperClient owner, Action<HelperFrame> onFrame) : IDisposable
    {
        private int _done;

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _done, 1) == 0) owner.StopCapture(onFrame);
        }
    }
}
