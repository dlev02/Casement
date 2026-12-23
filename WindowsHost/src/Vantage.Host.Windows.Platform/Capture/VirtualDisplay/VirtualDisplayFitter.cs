using System.Collections.Concurrent;
using Microsoft.Extensions.Logging;
using Vantage.Protocol.Host;
using Vantage.Protocol.Messages;

namespace Vantage.Host.Windows.Capture.VirtualDisplay;

/// <summary>
/// <see cref="IDisplayFitter"/> that gives a device a display of its own exact pixels, as Remote
/// Desktop does, when an indirect display driver is installed (Display page, Install Virtual
/// Display); otherwise, or when the driver fails, the monitor's own modes through
/// the mode fitter (<see cref="DisplayFitter"/>). The Mac host's virtual display, ported:
/// <list type="bullet">
/// <item>A fit adds a monitor shaped by <see cref="VirtualDisplayPlan"/>, waits for Windows to turn
/// it on, sets its mode and scale and makes it the main display, so the taskbar and new windows
/// land on it and <c>DisplayChoice</c> streams it. Physical monitors stay on unless the owner opted into virtual-only mode.</item>
/// <item>The same shape again is <see cref="DisplayFitResult.Unchanged"/>; another shape (a
/// rotation) adds the new monitor and makes it main before removing the old one.</item>
/// <item>One device holds it at a time; another is <see cref="DisplayFitResult.Busy"/> and streams
/// the main display, which is the first device's.</item>
/// <item>Virtual-only sessions replay the original layout before removing the monitor.</item>
/// <item>While a monitor is up the driver's watchdog is pinged every second; if Casement Host
/// stops pinging, the shared watchdog normally removes it after its timeout (3 s).</item>
/// </list>
/// </summary>
public sealed class VirtualDisplayFitter : IDisplayFitter, IDisposable
{
    /// <summary>How long Windows gets to turn a new monitor on.</summary>
    public static readonly TimeSpan AppearLimit = TimeSpan.FromSeconds(5);

    /// <summary>How often the driver's watchdog hears from this host.</summary>
    public static readonly TimeSpan PingInterval = TimeSpan.FromSeconds(1);

    private readonly IDisplayFitter _modes;
    private readonly Func<bool> _enabled;
    private readonly Func<IVirtualDisplayDriver?> _open;
    private readonly IVirtualDisplayTopology _topology;
    private readonly TimeProvider _time;
    private readonly ILogger _log;
    private readonly Func<long?>? _preferredRenderAdapter;
    private readonly Lock _lock = new();
    private IVirtualDisplayDriver? _driver;
    private bool _driverChecked;
    private Hold? _hold;
    private ITimer? _pinger;
    private readonly Func<bool>? _exclusive;
    private IDisplayLayout? _layout;
    private ITimer? _restoreRetry;
    private int _restoreAttempts;
    internal VirtualDisplayWindowMover? WindowMover { get; init; }

    internal void OnForeground(nint window)
    {
        if (!_lock.TryEnter()) return; // the next desktop poll will try again
        try
        {
            if (WindowMover is not { } mover || _hold is not { } hold) return;
            if (mover.NeedsTarget) mover.MoveTo(_topology.FindSource(hold.Target));
            else mover.Foreground(window);
        }
        finally { _lock.Exit(); }
    }

    private sealed record Hold(Guid Owner, VirtualDisplaySpec Spec, VirtualDisplayTarget Target);

    /// <param name="modes">The monitor-mode fitter, for when there's no driver.</param>
    /// <param name="enabled">The "Let devices fit this PC's display" setting, read at each request.</param>
    /// <param name="open">Opens the installed driver (<see cref="VirtualDisplayDriver.Open"/>); null when there is none.</param>
    /// <param name="topology">Windows' display configuration.</param>
    /// <param name="time">The clock for waits and the watchdog.</param>
    /// <param name="logging">Loggers (category <c>Vantage.Display</c>).</param>
    /// <param name="preferredRenderAdapter">Optional provider of the preferred hardware-encoding GPU LUID for <see cref="IVirtualDisplayDriver.SetRenderAdapter"/>.</param>
    /// <param name="exclusive">Whether to turn off the other monitors for a new virtual display session.</param>
    public VirtualDisplayFitter(IDisplayFitter modes, Func<bool> enabled, Func<IVirtualDisplayDriver?> open, IVirtualDisplayTopology topology,
                                TimeProvider time, ILoggerFactory logging, Func<long?>? preferredRenderAdapter = null, Func<bool>? exclusive = null)
    {
        _modes = modes;
        _enabled = enabled;
        _open = open;
        _topology = topology;
        _time = time;
        _log = logging.CreateLogger("Vantage.Display");
        _preferredRenderAdapter = preferredRenderAdapter;
        _exclusive = exclusive;
    }

    /// <summary>The monitors this host has added, by target (for <see cref="DisplayEnumerator"/>, which names them).</summary>
    public static IReadOnlyCollection<VirtualDisplayTarget> ActiveTargets => s_active.Keys.ToArray();

    private static readonly ConcurrentDictionary<VirtualDisplayTarget, byte> s_active = new();

    /// <summary>Whether <paramref name="target"/> is a monitor this host added.</summary>
    public static bool IsOurs(VirtualDisplayTarget target) => s_active.ContainsKey(target);

    /// <summary>The installed driver's name, or null when devices get the monitor's own modes.</summary>
    public string? DriverName
    {
        get
        {
            lock (_lock) return Driver()?.Name;
        }
    }

    /// <summary>Forgets the driver so the next fit looks again (after installing or removing it).</summary>
    public void Rescan()
    {
        lock (_lock)
        {
            if (_hold is not null) return; // a display is up on the one open now
            _driver?.Dispose();
            _driver = null;
            _driverChecked = false;
        }
    }

    /// <inheritdoc />
    public bool IsEnabled => _enabled();

    public uint? VirtualSource(Guid owner)
    {
        lock (_lock)
        {
            if (_hold is not { } hold || hold.Owner != owner) return null;
            if (_topology.FindSource(hold.Target) is { } source && DisplayMath.DisplayNumber(source) is { } id) return id;
            throw new CaptureUnavailableException("the fitted virtual display is no longer active");
        }
    }

    /// <inheritdoc />
    public DisplayFitResult Fit(Guid owner, DisplayInfo display, Viewport viewport)
    {
        lock (_lock)
        {
            // The desktop may already be unlocked even though the next retry hasn't fired.
            if (_restoreRetry is not null && !RetryRestore(_layout)) return DisplayFitResult.Failed;
            if (!IsEnabled) return DisplayFitResult.Unchanged;
            if (_hold is { } other && other.Owner != owner) return DisplayFitResult.Busy;
            if (Driver() is not { } driver || VirtualDisplayPlan.For(viewport) is not { } spec) return _modes.Fit(owner, display, viewport);
            if (_hold is { } same && same.Spec.MonitorId == spec.MonitorId)
            {
                // RDP can displace or remove a virtual main display without changing
                // the device's requested shape. A scale change also keeps the same id.
                if (_topology.FindSource(same.Target) is { } source)
                {
                    if (same.Spec == spec && display.IsMain && display.PixelWidth == spec.Width && display.PixelHeight == spec.Height
                        && string.Equals(source, $@"\\.\DISPLAY{display.Id}", StringComparison.OrdinalIgnoreCase))
                        return DisplayFitResult.Unchanged;
                    if (!_topology.Show(source, same.Target, spec, _layout)) return DisplayFitResult.Failed;
                    WindowMover?.MoveTo(_topology.FindSource(same.Target));
                    _hold = same with { Spec = spec };
                    return DisplayFitResult.Changed;
                }
                _log.LogInformation("the virtual display for {Spec} is no longer active; replacing it", spec);
                // Never snapshot a partially restored desktop as the replacement's baseline.
                if (!ReleaseLocked(same, replacing: true)) return DisplayFitResult.Failed;
            }

            // Snapshot before Add changes the topology. Keep the original across rotations.
            var layout = _layout;
            if (_hold is null && _exclusive?.Invoke() == true)
            {
                _modes.Restore(owner);
                layout = _topology.Snapshot();
                if (layout is null) _log.LogWarning("no monitor layout to restore; leaving PC monitors on");
            }
            // Even a validated exclusive switch can fail. Capture before Add in either mode.
            if (_hold is null) WindowMover?.Begin();
            if (Show(driver, spec, layout) is not { } target)
            {
                if (_hold is not null) return DisplayFitResult.Unchanged; // the display it has stays
                WindowMover?.Restore();
                _log.LogWarning("no virtual display for {Spec}; fitting the monitor's own modes instead", spec);
                return _modes.Fit(owner, display, viewport);
            }
            // A device that was on the monitor's modes (no driver then) gets them back now.
            _modes.Restore(owner);
            _layout = layout;
            if (_hold is { } previous && previous.Spec.MonitorId != spec.MonitorId) RemoveLocked(driver, previous);
            _hold = new Hold(owner, spec, target);
            // Removing the old target invalidates monitor handles. Refit on the final desktop.
            WindowMover?.MoveTo(_topology.FindSource(target));
            return DisplayFitResult.Changed;
        }
    }

    /// <inheritdoc />
    public bool Restore(Guid owner)
    {
        var restored = _modes.Restore(owner);
        lock (_lock)
        {
            if (_hold is not { } hold || hold.Owner != owner) return restored;
            ReleaseLocked(hold);
            return true;
        }
    }

    /// <inheritdoc />
    public void RestoreAll()
    {
        _modes.RestoreAll();
        lock (_lock)
        {
            if (_hold is { } hold) ReleaseLocked(hold);
        }
    }

    /// <summary>Removes the monitor and closes the driver; its watchdog would remove the monitor anyway.</summary>
    public void Dispose()
    {
        RestoreAll();
        lock (_lock)
        {
            _restoreRetry?.Dispose();
            _restoreRetry = null;
            _layout = null;
            _pinger?.Dispose();
            _pinger = null;
            _driver?.Dispose();
            _driver = null;
        }
    }

    private IVirtualDisplayDriver? Driver()
    {
        if (_driverChecked) return _driver;
        _driverChecked = true;
        try
        {
            _driver = _open();
        }
        catch (Exception error)
        {
            _log.LogWarning("the virtual display driver didn't open: {Error}", error.Message);
            _driver = null;
        }
        if (_driver is null)
        {
            _log.LogInformation("no virtual display driver; devices get the monitor's own modes");
        }
        else if (_preferredRenderAdapter?.Invoke() is { } luid)
        {
            if (_driver.SetRenderAdapter(luid))
                _log.LogInformation("virtual display driver {Name} bound to render adapter LUID {Luid:X}", _driver.Name, luid);
            else
                _log.LogDebug("virtual display driver {Name} declined SetRenderAdapter(LUID {Luid:X})", _driver.Name, luid);
        }
        return _driver;
    }

    /// <summary>Adds the monitor, waits for it, and shows it as the main display. Null when any step failed (and the monitor is gone again).</summary>
    private VirtualDisplayTarget? Show(IVirtualDisplayDriver driver, VirtualDisplaySpec spec, IDisplayLayout? layout)
    {
        VirtualDisplayTarget target;
        try
        {
            target = driver.Add(spec);
        }
        catch (Exception error)
        {
            _log.LogError("the virtual display driver refused {Spec}: {Error}", spec, error.Message);
            return null;
        }
        // Add resets the driver's countdown. Appearance alone can take longer than its timeout.
        _pinger ??= _time.CreateTimer(_ => PingDriver(driver), null, PingInterval, PingInterval);
        s_active[target] = 0;
        var started = _time.GetTimestamp();
        string? gdiName;
        while ((gdiName = _topology.FindSource(target)) is null && _time.GetElapsedTime(started) < AppearLimit)
            Thread.Sleep(50);
        if (gdiName is null || !_topology.Show(gdiName, target, spec, layout))
        {
            _log.LogError("the virtual display for {Spec} {Problem}; removing it", spec, gdiName is null ? "never came on" : "couldn't be made the main display");
            driver.Remove(spec.MonitorId);
            s_active.TryRemove(target, out _);
            if (_hold is null)
            {
                _pinger.Dispose();
                _pinger = null;
            }
            return null;
        }
        _log.LogInformation("{Display} is a virtual display at {Spec} for a device's screen, and the main display ({Driver}, {Ms} ms)",
                            gdiName, spec, driver.Name, (int)_time.GetElapsedTime(started).TotalMilliseconds);
        return target;
    }

    private bool ReleaseLocked(Hold hold, bool replacing = false)
    {
        var restored = _layout?.Restore(afterRemoval: false) ?? true;
        if (_driver is { } driver) RemoveLocked(driver, hold);
        if (!restored) restored = RetryRestore(_layout);
        else _layout = null;
        if (!replacing || !restored) WindowMover?.Restore();
        _hold = null;
        _pinger?.Dispose();
        _pinger = null;
        return restored;
    }

    private void RemoveLocked(IVirtualDisplayDriver driver, Hold hold)
    {
        var removed = driver.Remove(hold.Spec.MonitorId);
        s_active.TryRemove(hold.Target, out _);
        _log.LogInformation("virtual display {Spec} {Outcome}", hold.Spec, removed ? "removed" : "was already gone");
    }

    // If the secure desktop denied access, remove the virtual monitor anyway so Windows
    // can wake local displays. Other failures get two more checks for a slow link.
    private bool RetryRestore(IDisplayLayout? pending)
    {
        lock (_lock)
        {
            if (_layout is null || _layout != pending) return false;
            var restored = _layout.Restore(afterRemoval: true);
            if (!restored && (_layout.AccessDenied || ++_restoreAttempts <= 2))
            {
                var delay = _layout.AccessDenied ? TimeSpan.FromSeconds(2) : TimeSpan.FromMilliseconds(300);
                _restoreRetry ??= _time.CreateTimer(_ => RetryRestore(pending), null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
                _restoreRetry.Change(delay, Timeout.InfiniteTimeSpan);
                return false;
            }
            if (!restored) _log.LogWarning("couldn't verify the original monitor layout after removal and retries");
            _restoreAttempts = 0;
            _layout = null;
            _restoreRetry?.Dispose();
            _restoreRetry = null;
            return restored;
        }
    }

    private void PingDriver(IVirtualDisplayDriver driver)
    {
        // Fit holds the state lock throughout mode changes. Only failure handling needs it.
        if (driver.Ping()) return;
        lock (_lock)
        {
            if (_hold is not { } hold || _driver != driver) return;
            // The driver went (removed, restarted): its monitors went with it.
            _log.LogWarning("the virtual display driver stopped answering; its display {Spec} is gone", hold.Spec);
            s_active.TryRemove(hold.Target, out _);
            _hold = null;
            _pinger?.Dispose();
            _pinger = null;
            _driver.Dispose();
            _driver = null;
            _driverChecked = false;
            WindowMover?.Restore();
            RetryRestore(_layout);
        }
    }
}
