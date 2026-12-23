using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging;
using Vantage.Host.Windows.DesktopHelper;
using Vantage.Protocol.DesktopHelper;
using Vantage.Protocol.Host;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.System.Power;
using Windows.Win32.System.RemoteDesktop;
using Windows.Win32.System.StationsAndDesktops;
using Windows.Win32.UI.WindowsAndMessaging;
using static Vantage.Host.Windows.Interop.Win32Constants;

namespace Vantage.Host.Windows.Desktop;

/// <summary>
/// <see cref="IHostStatusSource"/> for Windows (spec §8): session lock from
/// <c>WTSRegisterSessionNotification</c> (initial state from <c>WTSQuerySessionInformation(WTSSessionInfoEx)</c>),
/// desktop and foreground window restrictions polled while watched, and display power from <c>RegisterPowerSettingNotification(GUID_CONSOLE_DISPLAY_STATE)</c>.
/// The same poll sees a session Remote Desktop has parked (<see cref="SessionPlacement.Parked"/>):
/// while a device is watching it asks the helper to bring the session back to the PC's screen,
/// locked, and until it's back the lock is reported as one a device can't reach.
/// </summary>
public sealed class SessionStatusMonitor : IHostStatusSource, IDisposable
{
    /// <summary>Banner text while locked.</summary>
    public const string LockedMessage = "The PC is locked";

    /// <summary>Banner text while the secure desktop is up.</summary>
    public const string SecureDesktopMessage = "Finish the Windows security prompt at the PC.";
    private const string HiddenWindowMessage = "Windows is hiding this window. Press Esc to cancel or finish at the PC.";

    private readonly MessageWindow _window;
    private readonly ILogger _log;
    private readonly Lock _lock = new();
    private readonly List<Action> _watchers = [];
    private readonly IDisposable _hook;
    private HPOWERNOTIFY _powerNotification;
    private Timer? _poll;
    private int _polling;
    private bool _locked;
    private bool _secureDesktop;
    private bool _hiddenWindow;
    private int _desktopRevision;
    private HelperDesktopKind _helperDesktop = HelperDesktopKind.Default;
    private bool _displayOff;
    private string? _blockedAdminApp;
    private bool _parked;
    /// <summary>When the helper was last asked to bring the session back (<c>Environment.TickCount64</c>), if ever.</summary>
    private long? _askedForReturnAt;
    private readonly HelperClient? _helper;

    /// <summary>How often the helper is asked again while the session stays parked (it may be refusing: someone else is at the PC).</summary>
    private static readonly TimeSpan s_returnRetry = TimeSpan.FromSeconds(15);

    /// <summary>A return this soon after asking is the helper's doing, so the lock is checked.</summary>
    private static readonly TimeSpan s_returnWindow = TimeSpan.FromSeconds(10);

    /// <param name="window">The host's message window (receives the notifications).</param>
    /// <param name="logging">Loggers (category <c>Vantage.Status</c>).</param>
    /// <param name="helper">
    /// The SYSTEM desktop helper, when Casement Host Service is installed: while it's connected the
    /// secure desktop and the lock screen don't block input (<c>controlsSecureDesktop</c>).
    /// </param>
    public SessionStatusMonitor(MessageWindow window, ILoggerFactory logging, HelperClient? helper = null)
    {
        _window = window;
        _helper = helper;
        _log = logging.CreateLogger("Vantage.Status");
        _locked = QueryLocked();
        _parked = IsParked();
        _hook = window.AddHook(OnMessage);
        if (helper is not null)
        {
            helper.Changed += HelperChanged;
            HelperChanged();
        }
        window.Invoke(Register);
    }

    /// <inheritdoc />
    public HostConditions Current
    {
        get
        {
            bool poll;
            lock (_lock) poll = _watchers.Count == 0;
            if (poll)
            {
                UpdateSecureDesktop(notify: false);
                UpdatePlacement(watched: false);
            }
            lock (_lock) return Conditions();
        }
    }

    /// <inheritdoc />
    public IDisposable Watch(Action onChanged)
    {
        lock (_lock)
        {
            _watchers.Add(onChanged);
            _poll ??= new Timer(_ =>
            {
                if (Interlocked.Exchange(ref _polling, 1) != 0) return;
                try
                {
                    UpdateSecureDesktop(notify: true);
                    UpdatePlacement(watched: true);
                }
                finally { Volatile.Write(ref _polling, 0); }
            }, null, TimeSpan.Zero, TimeSpan.FromMilliseconds(500));
        }
        return new Unwatch(this, onChanged);
    }

    /// <inheritdoc />
    public void Dispose()
    {
        lock (_lock)
        {
            _poll?.Dispose();
            _poll = null;
        }
        try
        {
            _window.Invoke(() =>
            {
                PInvoke.WTSUnRegisterSessionNotification(_window.Hwnd);
                if (!_powerNotification.IsNull) PInvoke.UnregisterPowerSettingNotification(_powerNotification);
            });
        }
        catch (InvalidOperationException)
        {
        }
        _hook.Dispose();
        if (_helper is not null) _helper.Changed -= HelperChanged;
    }

    /// <summary>
    /// The administrator app the latest press was dropped by, or null (from
    /// <c>SendInputInjector.BlockedAppChanged</c>); reported while the session is unlocked.
    /// </summary>
    public void SetBlockedAdminApp(string? name)
    {
        Action[] watchers;
        lock (_lock)
        {
            if (_blockedAdminApp == name) return;
            _blockedAdminApp = name;
            watchers = [.. _watchers];
        }
        _log.LogInformation("{What}", name is null ? "input reaches the front window again" : $"input blocked by {name} (administrator)");
        foreach (var watcher in watchers) watcher();
    }

    private HostConditions Conditions()
    {
        // A parked session has a helper too (to bring it back), but no screen for it to show yet.
        var helper = _helper?.IsConnected == true && !_parked;
        // A protected window on the ordinary desktop can be omitted from WGC. The
        // service does not make such a window shareable. Never send its title.
        var blocked = !_locked && (_hiddenWindow || (_secureDesktop && !helper));
        var message = _locked ? LockedMessage : _hiddenWindow ? HiddenWindowMessage : blocked ? SecureDesktopMessage : null;
        return new HostConditions(_locked, blocked, _displayOff, message, _locked || blocked ? null : _blockedAdminApp, helper,
                                  _desktopRevision, CanSendEscape: blocked && _hiddenWindow && !_parked && !_displayOff);
    }

    private void HelperChanged()
    {
        var current = _helper?.InputDesktop ?? HelperDesktopKind.Default;
        lock (_lock)
        {
            if (_helperDesktop != current) _desktopRevision++;
            _helperDesktop = current;
        }
        NotifyWatchers();
    }

    private void NotifyWatchers()
    {
        Action[] watchers;
        lock (_lock) watchers = [.. _watchers];
        foreach (var watcher in watchers) watcher();
    }

    private unsafe void Register()
    {
        if (!PInvoke.WTSRegisterSessionNotification(_window.Hwnd, NOTIFY_FOR_THIS_SESSION))
            _log.LogWarning("WTSRegisterSessionNotification failed ({Error})", Marshal.GetLastPInvokeError());
        var guid = PInvoke.GUID_CONSOLE_DISPLAY_STATE;
        _powerNotification = PInvoke.RegisterPowerSettingNotification((HANDLE)(nint)_window.Handle, &guid,
                                                                      REGISTER_NOTIFICATION_FLAGS.DEVICE_NOTIFY_WINDOW_HANDLE);
        if (_powerNotification.IsNull)
            _log.LogWarning("RegisterPowerSettingNotification failed ({Error})", Marshal.GetLastPInvokeError());
    }

    private unsafe bool OnMessage(uint message, nuint wParam, nint lParam, out nint result)
    {
        result = 0;
        if (message == WM_WTSSESSION_CHANGE)
        {
            if (wParam == WTS_SESSION_LOCK) Set(ref _locked, true, "locked");
            else if (wParam == WTS_SESSION_UNLOCK) Set(ref _locked, false, "unlocked");
            else if (wParam is WTS_CONSOLE_CONNECT or WTS_REMOTE_CONNECT)
            {
                // On return from Remote Desktop even an unchanged display id can refer
                // to a different capture surface. Do not infer a successful unlock.
                lock (_lock) _desktopRevision++;
                NotifyWatchers();
            }
            return false;
        }
        if (message == WM_POWERBROADCAST && wParam == PBT_POWERSETTINGCHANGE && lParam != 0)
        {
            var setting = (POWERBROADCAST_SETTING*)lParam;
            if (setting->PowerSetting == PInvoke.GUID_CONSOLE_DISPLAY_STATE && setting->DataLength >= 4)
            {
                var state = *(uint*)&setting->Data; // 0 off, 1 on, 2 dimmed
                Set(ref _displayOff, state == 0, state == 0 ? "display off" : "display on");
            }
            result = 1;
            return true;
        }
        return false;
    }

    private void Set(ref bool field, bool value, string what)
    {
        Action[] watchers;
        lock (_lock)
        {
            if (field == value) return;
            field = value;
            watchers = [.. _watchers];
        }
        _log.LogInformation("{What}", what);
        foreach (var watcher in watchers) watcher();
    }

    internal Action<nint>? ForegroundObserved { get; set; }

    private void UpdateSecureDesktop(bool notify)
    {
        var secure = IsInputDesktopSecure();
        var foreground = PInvoke.GetForegroundWindow();
        var hidden = !secure && !foreground.IsNull && PInvoke.GetWindowDisplayAffinity(foreground, out var affinity) && affinity != 0;
        if (notify && !secure && !hidden && !foreground.IsNull) ForegroundObserved?.Invoke((nint)foreground);
        lock (_lock)
        {
            if (_secureDesktop == secure && _hiddenWindow == hidden) return;
            _secureDesktop = secure;
            _hiddenWindow = hidden;
        }
        if (!notify) return;
        _log.LogInformation("desktop: {State}", secure ? "secure" : hidden ? "protected window" : "normal");
        NotifyWatchers();
    }

    private static bool IsParked() =>
        SessionPlacements.Current is { } session && SessionPlacements.Of(session) == SessionPlacement.Parked;

    /// <summary>
    /// Follows whether Remote Desktop has parked this session. While a device watches a parked
    /// session, the helper is asked to bring it back (again every <see cref="s_returnRetry"/>: it
    /// refuses while someone else is at the PC). When it lands right after asking, the lock is
    /// read again and set if Windows handed the session back open: the device must still give the
    /// PIN or password, whatever the helper's own lock call did.
    /// </summary>
    private void UpdatePlacement(bool watched)
    {
        var parked = IsParked();
        bool was;
        lock (_lock) was = _parked;
        if (parked)
        {
            if (!was) Set(ref _parked, true, "session parked: Remote Desktop left it off the PC's screen");
            var now = Environment.TickCount64;
            var due = _askedForReturnAt is not { } asked || now - asked >= (long)s_returnRetry.TotalMilliseconds;
            if (watched && due && _helper is { } helper && helper.BringToConsole())
            {
                _askedForReturnAt = now;
                _log.LogInformation("a device is connected: asking the helper to bring the session back to the PC's screen");
            }
            return;
        }
        if (!was) return;
        // Only a return this host asked for: someone signing in at the PC is left signed in.
        var askedJustNow = _askedForReturnAt is { } at && Environment.TickCount64 - at <= (long)s_returnWindow.TotalMilliseconds;
        if (askedJustNow && !QueryLocked())
        {
            _log.LogWarning("the session came back unlocked; locking it");
            if (!PInvoke.LockWorkStation()) _log.LogWarning("LockWorkStation failed ({Error})", Marshal.GetLastPInvokeError());
        }
        Set(ref _locked, QueryLocked(), "lock read again after the return");
        Set(ref _parked, false, "session back on the PC's screen");
    }

    /// <summary>True when the input desktop can't be opened or isn't "Default" (UAC, Ctrl+Alt+Del, lock screen).</summary>
    private static unsafe bool IsInputDesktopSecure()
    {
        var desktop = PInvoke.OpenInputDesktop(0, false, DESKTOP_ACCESS_FLAGS.DESKTOP_READOBJECTS);
        if (desktop.IsNull) return true;
        try
        {
            Span<char> name = stackalloc char[64];
            uint needed = 0;
            fixed (char* buffer = name)
            {
                if (!PInvoke.GetUserObjectInformation((HANDLE)desktop.Value, USER_OBJECT_INFORMATION_INDEX.UOI_NAME, buffer,
                                                      (uint)(name.Length * sizeof(char)), &needed))
                    return false;
            }
            var end = name.IndexOf('\0');
            var text = (end >= 0 ? name[..end] : name).ToString();
            return !string.Equals(text, "Default", StringComparison.OrdinalIgnoreCase);
        }
        finally
        {
            PInvoke.CloseDesktop(desktop);
        }
    }

    private unsafe bool QueryLocked()
    {
        if (!PInvoke.ProcessIdToSessionId(PInvoke.GetCurrentProcessId(), out var sessionId)) return false;
        PWSTR buffer;
        uint bytes;
        if (!PInvoke.WTSQuerySessionInformation(HANDLE.Null, sessionId, WTS_INFO_CLASS.WTSSessionInfoEx, &buffer, &bytes)) return false;
        try
        {
            if (bytes < sizeof(WTSINFOEXW)) return false;
            var info = (WTSINFOEXW*)buffer.Value;
            if (info->Level != 1) return false;
            return info->Data.WTSInfoExLevel1.SessionFlags == WTS_SESSIONSTATE_LOCK;
        }
        catch (Exception ex)
        {
            _log.LogDebug("WTSSessionInfoEx: {Message}", ex.Message);
            return false;
        }
        finally
        {
            PInvoke.WTSFreeMemory(buffer.Value);
        }
    }

    private void StopWatching(Action watcher)
    {
        lock (_lock)
        {
            if (!_watchers.Remove(watcher) || _watchers.Count > 0) return;
            _poll?.Dispose();
            _poll = null;
        }
    }

    private sealed class Unwatch(SessionStatusMonitor owner, Action watcher) : IDisposable
    {
        private int _done;

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _done, 1) == 0) owner.StopWatching(watcher);
        }
    }
}
