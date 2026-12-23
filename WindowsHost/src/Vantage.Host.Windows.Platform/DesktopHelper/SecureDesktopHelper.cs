using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using Microsoft.Extensions.Logging;
using Vantage.Host.Windows.Input;
using Vantage.Host.Windows.Interop;
using Vantage.Protocol.Auth;
using Vantage.Protocol.DesktopHelper;
using Vantage.Protocol.Host;
using Vantage.Protocol.Input;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.System.StationsAndDesktops;
using Windows.Win32.UI.HiDpi;

namespace Vantage.Host.Windows.DesktopHelper;

/// <summary>
/// The desktop helper: Casement Host Service starts it as SYSTEM in the signed-in console session,
/// or in a parked session Casement Host is running in (<see cref="SessionPlacements.SessionToServe"/>).
/// It serves one pipe (<see cref="HelperPipe.PipeName"/>) that only that session's user (and SYSTEM)
/// may open, proves itself with the key the install made, reports the input desktop, injects the
/// host's input on whichever desktop has it (so it reaches the lock screen, administrator prompts
/// and administrator apps), captures the secure desktop when asked, and puts a parked session
/// back on the PC's screen, locked, when the host asks (<see cref="SessionPlacements.BringToConsole"/>).
/// </summary>
public sealed class SecureDesktopHelper
{
    private static readonly TimeSpan s_desktopPoll = TimeSpan.FromMilliseconds(200);

    private readonly ILogger _log;
    private readonly uint _session;
    private readonly byte[] _seed;
    private readonly SecurityIdentifier _user;
    private readonly IEd25519 _ed25519 = new NSecEd25519();
    private readonly BlockingCollection<(HelperMessage Message, long TouchGeneration)> _input = new(boundedCapacity: 256);
    private readonly Lock _lock = new();
    private HelperDesktopKind _desktop = HelperDesktopKind.Other;
    private Action<HelperDesktopKind>? _desktopChanged;
    private CaptureLoop? _capture;
    private int _returning;
    private long _touchGeneration;
    private readonly RepeatSuppressor _inputOverflowSuppressor = new();
    private readonly RepeatSuppressor _touchOverflowSuppressor = new();
    private string? _lastReturnRefusal;

    private SecureDesktopHelper(ILogger log, uint session, byte[] seed, SecurityIdentifier user)
    {
        _log = log;
        _session = session;
        _seed = seed;
        _user = user;
    }

    /// <summary>Runs until <paramref name="cancellationToken"/> fires; exits with an error code when it can't start.</summary>
    public static async Task<int> RunAsync(ILogger log, CancellationToken cancellationToken)
    {
        PInvoke.SetProcessDpiAwarenessContext(new DPI_AWARENESS_CONTEXT(-4)); // per-monitor v2: physical pixels, as the host
        if (!PInvoke.ProcessIdToSessionId(PInvoke.GetCurrentProcessId(), out var session) || session == 0)
        {
            log.LogError("the desktop helper must run in a user's session");
            return 2;
        }
        if (SessionUser(session) is not { } user)
        {
            log.LogError("nobody is signed in to session {Session}", session);
            return 3;
        }
        byte[] seed;
        try
        {
            seed = HelperInstall.ReadPrivateKey();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            log.LogError("the helper's key can't be read: {Message}", ex.Message);
            return 4;
        }

        var helper = new SecureDesktopHelper(log, session, seed, user);
        log.LogInformation("desktop helper for session {Session} ({User})", session, user.Value);
        var input = new Thread(helper.InputThread) { IsBackground = true, Name = "Helper input" };
        input.Start();
        var watcher = new Thread(() => helper.WatchDesktop(cancellationToken)) { IsBackground = true, Name = "Helper desktop" };
        watcher.Start();
        try
        {
            await helper.ServeAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
        }
        helper._input.CompleteAdding();
        return 0;
    }

    /// <summary>The user signed in to <paramref name="session"/>, or null (needs SYSTEM).</summary>
    public static unsafe SecurityIdentifier? SessionUser(uint session)
    {
        HANDLE token = default;
        if (!PInvoke.WTSQueryUserToken(session, ref token)) return null;
        try
        {
            using var identity = new WindowsIdentity((nint)token.Value);
            return identity.User;
        }
        finally
        {
            PInvoke.CloseHandle(token);
        }
    }

    private async Task ServeAsync(CancellationToken cancellationToken)
    {
        var name = HelperPipe.PipeName(_session);
        while (!cancellationToken.IsCancellationRequested)
        {
            NamedPipeServerStream server;
            try
            {
                server = NamedPipeServerStreamAcl.Create(name, PipeDirection.InOut, 1, PipeTransmissionMode.Byte,
                                                         PipeOptions.Asynchronous | PipeOptions.FirstPipeInstance, 1 << 20, 1 << 20, PipeAcl());
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                // Someone else holds the name (the host won't trust them: they can't sign). Wait for it to go.
                _log.LogWarning("the pipe {Name} is taken: {Message}", name, ex.Message);
                await Task.Delay(TimeSpan.FromSeconds(2), cancellationToken).ConfigureAwait(false);
                continue;
            }

            using (server)
            {
                await server.WaitForConnectionAsync(cancellationToken).ConfigureAwait(false);
                if (!PInvoke.GetNamedPipeClientSessionId(server.SafePipeHandle, out var clientSession)
                    || clientSession != _session)
                {
                    _log.LogWarning("refused a client from session {Session}", clientSession);
                    continue;
                }
                var program = ClientProgram(server);
                if (program is null || !HostPrograms.Contains(program))
                {
                    // Not a boundary (anything running as the user can start the host), but nothing else has a reason to talk here.
                    _log.LogWarning("refused {Program}: only Casement Host may use the helper", program ?? "an unknown program");
                    continue;
                }
                try
                {
                    await ServeClientAsync(server, cancellationToken).ConfigureAwait(false);
                }
                catch (Exception ex) when (ex is IOException or InvalidDataException or ObjectDisposedException)
                {
                    _log.LogInformation("host connection ended: {Message}", ex.Message);
                }
                finally
                {
                    lock (_lock)
                    {
                        _desktopChanged = null;
                        _capture?.Stop();
                        _capture = null;
                    }
                    // Invalidate both active and already-queued touches: nobody is left to lift them.
                    Interlocked.Increment(ref _touchGeneration);
                }
            }
        }
    }

    /// <summary>The programs that are Casement Host (the app and the console host).</summary>
    private static readonly HashSet<string> HostPrograms = new(StringComparer.OrdinalIgnoreCase) { "VantageHost.exe", "VantageHostCli.exe" };

    private static string? ClientProgram(NamedPipeServerStream server)
    {
        if (!PInvoke.GetNamedPipeClientProcessId(server.SafePipeHandle, out var pid)) return null;
        try
        {
            using var process = System.Diagnostics.Process.GetProcessById((int)pid);
            return Path.GetFileName(process.MainModule?.FileName);
        }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or System.ComponentModel.Win32Exception)
        {
            return null;
        }
    }

    private PipeSecurity PipeAcl()
    {
        var security = new PipeSecurity();
        security.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null), PipeAccessRights.FullControl,
                                                  AccessControlType.Allow));
        // Read and write only: not CreateNewInstance, so the user can't add a rogue instance of the name.
        security.AddAccessRule(new PipeAccessRule(_user, PipeAccessRights.ReadWrite, AccessControlType.Allow));
        return security;
    }

    private async Task ServeClientAsync(NamedPipeServerStream server, CancellationToken cancellationToken)
    {
        var channel = new HelperChannel(server);
        if (await channel.ReadAsync(cancellationToken).ConfigureAwait(false) is not HelperHello hello)
            throw new InvalidDataException("the host didn't say hello");
        var signature = _ed25519.Sign(_seed, HelperProof.Transcript(_session, hello.Nonce));
        var version = HelperPipe.Agreed(hello.Version);
        await channel.SendAsync(new HelperWelcome(version, BuildName(), signature), cancellationToken).ConfigureAwait(false);
        if (version < HelperPipe.MinVersion)
        {
            _log.LogWarning("the host speaks version {Theirs}, this helper {Oldest} to {Ours}", hello.Version, HelperPipe.MinVersion, HelperPipe.Version);
            return;
        }
        _log.LogInformation("host connected (version {Version})", version);

        // Desktop changes go out in order on one writer, behind any frame being sent.
        // Each full 4K frame costs 32 MiB. Apply backpressure to the producer while
        // leaving little stale work ahead of a desktop switch. Deltas cannot be dropped.
        var outgoing = new BlockingCollection<HelperMessage>(boundedCapacity: 3);
        using var connection = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        var connected = connection.Token;
        var writer = Task.Run(async () =>
        {
            try
            {
                foreach (var message in outgoing.GetConsumingEnumerable(connected))
                {
                    if (message is HelperFrame frame) await channel.SendFrameAsync(frame, connected).ConfigureAwait(false);
                    else await channel.SendAsync(message, connected).ConfigureAwait(false);
                }
            }
            finally
            {
                // A failed writer must also interrupt the read of the next request.
                connection.Cancel();
            }
        }, connected);

        void DesktopChanged(HelperDesktopKind desktop)
        {
            try
            {
                // A lost change would strand the host on the previous desktop. If the
                // pipe has stalled, reconnect and send the current state in the handshake.
                if (!outgoing.TryAdd(new HelperDesktop(desktop), 500, connected)) connection.Cancel();
            }
            catch (Exception error) when (error is OperationCanceledException or InvalidOperationException) { }
        }

        lock (_lock)
        {
            _desktopChanged = DesktopChanged;
            outgoing.Add(new HelperDesktop(_desktop), cancellationToken);
        }

        try
        {
            while (await channel.ReadAsync(connected).ConfigureAwait(false) is { } message)
            {
                switch (message)
                {
                    case HelperInput input:
                        if (!_input.TryAdd((input, 0)))
                        {
                            if (_inputOverflowSuppressor.ShouldLog("inputQueueFull", Environment.TickCount64, out var suppressed))
                            {
                                if (suppressed > 0)
                                    _log.LogWarning("input queue overflow; dropped {Count} events (suppressed {Suppressed})", input.Actions.Length, suppressed);
                                else
                                    _log.LogWarning("input queue overflow; dropped {Count} events", input.Actions.Length);
                            }
                        }
                        else if (_inputOverflowSuppressor.TryRecover(out _, out var recovered))
                        {
                            _log.LogInformation("input queue overflow recovered (suppressed {Count})", recovered);
                        }
                        break;
                    case HelperTouch touch:
                        // A lost lift would leave the finger down for good, so a full queue cancels active and queued touches.
                        var touchGeneration = Volatile.Read(ref _touchGeneration);
                        if (!_input.TryAdd((touch, touchGeneration)))
                        {
                            Interlocked.Increment(ref _touchGeneration);
                            if (_touchOverflowSuppressor.ShouldLog("touchQueueFull", Environment.TickCount64, out var suppressed))
                            {
                                if (suppressed > 0)
                                    _log.LogWarning("touch queue overflow; cancelling active touches (suppressed {Count})", suppressed);
                                else
                                    _log.LogWarning("touch queue overflow; cancelling active touches");
                            }
                        }
                        else if (_touchOverflowSuppressor.TryRecover(out _, out var recovered))
                        {
                            _log.LogInformation("touch queue overflow recovered (suppressed {Count})", recovered);
                        }
                        break;
                    case HelperStartCapture start:
                        lock (_lock)
                        {
                            _capture?.Stop();
                            _capture = new CaptureLoop(start.MonitorDevice, start.MaxFps, outgoing, _log);
                        }
                        break;
                    case HelperStopCapture:
                        lock (_lock)
                        {
                            _capture?.Stop();
                            _capture = null;
                        }
                        break;
                    case HelperBringToConsole:
                        BringToConsole();
                        break;
                    default:
                        throw new InvalidDataException($"unexpected {message.Kind} from the host");
                }
            }
        }
        catch (OperationCanceledException) when (connected.IsCancellationRequested && !cancellationToken.IsCancellationRequested)
        {
            _log.LogInformation("reconnecting the desktop helper after a stalled or closed pipe");
        }
        finally
        {
            connection.Cancel();
            outgoing.CompleteAdding();
            try { await writer.ConfigureAwait(false); }
            catch (Exception ex) when (ex is IOException or OperationCanceledException or ObjectDisposedException) { }
        }
    }

    /// <summary>Off the pipe's thread (the reconnect waits for Windows), one at a time; a refusal is logged once per reason.</summary>
    private void BringToConsole()
    {
        if (Interlocked.Exchange(ref _returning, 1) != 0) return;
        _ = Task.Run(() =>
        {
            try
            {
                var refusal = SessionPlacements.BringToConsole(_session, _log);
                if (refusal is null) _log.LogInformation("session {Session} is back on the PC's screen, locked", _session);
                else if (refusal != _lastReturnRefusal) _log.LogInformation("left session {Session} where it is: {Reason}", _session, refusal);
                _lastReturnRefusal = refusal;
            }
            finally
            {
                Interlocked.Exchange(ref _returning, 0);
            }
        });
    }

    private static string BuildName() =>
        typeof(SecureDesktopHelper).Assembly.GetName().Version?.ToString(3) ?? "?";

    private void WatchDesktop(CancellationToken cancellationToken)
    {
        while (!cancellationToken.IsCancellationRequested)
        {
            var now = InputDesktop.Kind();
            Action<HelperDesktopKind>? notify = null;
            lock (_lock)
            {
                if (now != _desktop)
                {
                    _desktop = now;
                    notify = _desktopChanged;
                    _log.LogInformation("input desktop: {Desktop}", now);
                }
            }
            notify?.Invoke(now);
            if (cancellationToken.WaitHandle.WaitOne(s_desktopPoll)) break;
        }
    }

    private void InputThread()
    {
        using var desktop = new InputDesktop();
        WindowsTouchInjector? touch = null;
        var fingersDown = false;
        var lastTouch = 0L;
        var seenTouchGeneration = 0L;
        while (!_input.IsCompleted)
        {
            // Fingers that rest are injected again from here: only this thread follows the input desktop.
            var hasItem = _input.TryTake(out var item, fingersDown ? WindowsTouchInjector.RefreshInterval : TimeSpan.FromMilliseconds(500));
            var message = hasItem ? item.Message : null;
            if (message is not null || fingersDown)
            {
                var was = desktop.Name;
                desktop.Follow();
                if (desktop.Name != was)
                {
                    // Fingers belong to the desktop they landed on, and so does the touch device.
                    touch?.Dispose();
                    touch = null;
                    fingersDown = false;
                }
            }
            var currentTouchGeneration = Volatile.Read(ref _touchGeneration);
            if (currentTouchGeneration != seenTouchGeneration)
            {
                seenTouchGeneration = currentTouchGeneration;
                if (fingersDown) _log.LogInformation("helper cancelling active touches");
                touch?.CancelAll();
                fingersDown = false;
            }
            switch (message)
            {
                case HelperInput { Actions: var batch }:
                    var sent = InputBatch.Send(batch);
                    if (sent != batch.Length)
                        _log.LogWarning("SendInput delivered {Sent} of {Count} events on {Desktop} (error {Error})",
                                        sent, batch.Length, desktop.Name, Marshal.GetLastPInvokeError());
                    break;
                case HelperTouch { Contacts: var contacts }:
                    if (item.TouchGeneration != Volatile.Read(ref _touchGeneration)) break;
                    touch ??= new WindowsTouchInjector(_log, refreshesItself: false);
                    fingersDown = touch.SendTouch(contacts);
                    lastTouch = Environment.TickCount64;
                    break;
            }
            if (fingersDown && Environment.TickCount64 - lastTouch >= (long)WindowsTouchInjector.RefreshInterval.TotalMilliseconds)
            {
                touch!.Refresh();
                lastTouch = Environment.TickCount64;
            }
        }
        touch?.Dispose();
    }

    /// <summary>One capture of one monitor on its own thread, following the input desktop.</summary>
    private sealed class CaptureLoop
    {
        private readonly CancellationTokenSource _stop = new();

        public CaptureLoop(string monitorDevice, uint maxFps, BlockingCollection<HelperMessage> outgoing, ILogger log)
        {
            var interval = TimeSpan.FromSeconds(1.0 / Math.Clamp(maxFps, 1u, 60u));
            var thread = new Thread(() => Run(monitorDevice, interval, outgoing, log, _stop.Token)) { IsBackground = true, Name = "Helper capture" };
            thread.Start();
        }

        public void Stop() => _stop.Cancel();

        private static void Run(string monitorDevice, TimeSpan interval, BlockingCollection<HelperMessage> outgoing, ILogger log, CancellationToken stop)
        {
            using var desktop = new InputDesktop();
            using var timer = new HighResTimer();
            DesktopDuplicator? duplicator = null;
            long? failingSince = null;
            long last = 0;
            try
            {
                while (!stop.IsCancellationRequested)
                {
                    try
                    {
                        if (duplicator is null)
                        {
                            desktop.Follow();
                            duplicator = DesktopDuplicator.Open(monitorDevice, log);
                            log.LogInformation("capturing {Monitor} on {Desktop} at {Width}×{Height}", monitorDevice, desktop.Name, duplicator.Width, duplicator.Height);
                        }
                        if (last != 0)
                        {
                            var wait = interval - Stopwatch.GetElapsedTime(last);
                            if (wait > TimeSpan.Zero && !timer.Wait(wait, stop.WaitHandle)) break;
                        }
                        if (duplicator.Next(100) is { } frame)
                        {
                            // Reopening DXGI can succeed while every first read still fails.
                            failingSince = null;
                            last = Stopwatch.GetTimestamp();
                            if (!stop.IsCancellationRequested) outgoing.Add(frame, stop);
                        }
                        else if (failingSince is { } lost && Stopwatch.GetElapsedTime(lost) > TimeSpan.FromSeconds(5))
                        {
                            outgoing.Add(new HelperCaptureStopped("desktop duplication sent no frame after reopening"), stop);
                            return;
                        }
                    }
                    catch (Exception ex) when (ex is DuplicationLostException or SharpGen.Runtime.SharpGenException ||
                                               ex is InvalidOperationException && !stop.IsCancellationRequested && !outgoing.IsAddingCompleted)
                    {
                        duplicator?.Dispose();
                        duplicator = null;
                        failingSince ??= Stopwatch.GetTimestamp();
                        log.LogDebug("duplication: {Message}", ex.Message);
                        if (Stopwatch.GetElapsedTime(failingSince.Value) > TimeSpan.FromSeconds(5))
                        {
                            outgoing.Add(new HelperCaptureStopped(ex.Message), stop);
                            return;
                        }
                        if (stop.WaitHandle.WaitOne(100)) break;
                    }
                }
            }
            catch (Exception ex) when (ex is OperationCanceledException or InvalidOperationException)
            {
                // Stopped, or the host went away while a frame was queued.
            }
            finally
            {
                duplicator?.Dispose();
            }
        }
    }
}

/// <summary>
/// Keeps the calling thread on whichever desktop has the input (<c>SetThreadDesktop</c>), as SYSTEM
/// may on the secure desktop. The thread must own no windows or hooks.
/// </summary>
internal sealed class InputDesktop : IDisposable
{
    private const uint GenericAll = 0x10000000;
    private HDESK _attached;

    /// <summary>The desktop this thread is on ("Default", "Winlogon").</summary>
    public string Name { get; private set; } = "";

    /// <summary>Which kind of desktop has the input right now.</summary>
    public static HelperDesktopKind Kind()
    {
        var desktop = PInvoke.OpenInputDesktop(0, false, (DESKTOP_ACCESS_FLAGS)GenericAll);
        if (desktop.IsNull) return HelperDesktopKind.Other;
        try
        {
            return KindOf(NameOf(desktop));
        }
        finally
        {
            PInvoke.CloseDesktop(desktop);
        }
    }

    /// <summary>Which kind a desktop name is.</summary>
    public static HelperDesktopKind KindOf(string name) => name.ToLowerInvariant() switch
    {
        "default" => HelperDesktopKind.Default,
        "winlogon" => HelperDesktopKind.Secure,
        _ => HelperDesktopKind.Other,
    };

    /// <summary>Moves this thread to the input desktop if it changed.</summary>
    public void Follow()
    {
        var desktop = PInvoke.OpenInputDesktop(0, false, (DESKTOP_ACCESS_FLAGS)GenericAll);
        if (desktop.IsNull) return;
        var name = NameOf(desktop);
        if ((name == Name && !_attached.IsNull) || !PInvoke.SetThreadDesktop(desktop))
        {
            PInvoke.CloseDesktop(desktop);
            return;
        }
        if (!_attached.IsNull) PInvoke.CloseDesktop(_attached);
        _attached = desktop;
        Name = name;
    }

    private static unsafe string NameOf(HDESK desktop)
    {
        Span<char> name = stackalloc char[64];
        uint needed = 0;
        fixed (char* buffer = name)
        {
            if (!PInvoke.GetUserObjectInformation((HANDLE)desktop.Value, USER_OBJECT_INFORMATION_INDEX.UOI_NAME, buffer,
                                                  (uint)(name.Length * sizeof(char)), &needed))
                return "";
        }
        var end = name.IndexOf('\0');
        return (end >= 0 ? name[..end] : name).ToString();
    }

    public void Dispose()
    {
        // A thread's own desktop can't be closed while it's on it; the thread ends with the handle.
    }
}
