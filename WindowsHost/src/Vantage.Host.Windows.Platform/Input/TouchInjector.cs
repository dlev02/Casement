using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging;
using Vantage.Protocol.Host;
using Vantage.Protocol.Input;
using Vantage.Protocol.Messages;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.UI.Input.Pointer;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Vantage.Host.Windows.Input;

/// <summary>
/// Injects multi-touch fingers as real Windows touch input (<c>PT_TOUCH</c>) using
/// <c>CreateSyntheticPointerDevice</c> / <c>InjectSyntheticPointerInput</c> (Windows 10 1809+).
/// Real touch input gives native Windows touch scrolling, inertia, pinch-to-zoom, touch selection
/// handles, press-and-hold right-click, and automatic mouse cursor suppression (<c>CURSOR_SUPPRESSED</c>).
/// </summary>
/// <remarks>
/// Windows cancels an injected touch it stops hearing about, and a device sends nothing while a
/// finger rests, so the fingers that are down are injected again every <see cref="RefreshInterval"/>:
/// without that a press and hold never becomes the context menu.
/// </remarks>
public sealed class WindowsTouchInjector : ITouchInjector
{
    private const uint MaxContacts = TouchEvent.MaxContacts;
    private const uint TouchMaskContactArea = 0x0000_0001;
    private const uint TouchMaskPressure = 0x0000_0004;
    private const uint DefaultPressure = 512;
    private const int ContactHalfSizePixels = 2;
    private const int ErrorNotReady = 21;

    /// <summary>How often resting fingers are injected again.</summary>
    internal static readonly TimeSpan RefreshInterval = TimeSpan.FromMilliseconds(50);

    private readonly ILogger _log;
    private readonly Lock _lock = new();
    private readonly Dictionary<byte, (int X, int Y)> _active = [];
    private HSYNTHETICPOINTERDEVICE _device;
    private readonly Timer? _refresh;
    private readonly RepeatSuppressor _injectErrorSuppressor = new();
    private readonly RepeatSuppressor _refreshErrorSuppressor = new();
    private bool _disposed;

    /// <summary>Creates a synthetic Windows touch device (up to 10 simultaneous fingers).</summary>
    /// <param name="logger">Input logs.</param>
    /// <param name="refreshesItself">
    /// False for the desktop helper, which must inject from the thread that follows the input
    /// desktop and so calls <see cref="Refresh"/> there.
    /// </param>
    public WindowsTouchInjector(ILogger logger, bool refreshesItself = true)
    {
        _log = logger;
        if (refreshesItself) _refresh = new Timer(_ => Refresh());
        _device = PInvoke.CreateSyntheticPointerDevice(
            POINTER_INPUT_TYPE.PT_TOUCH,
            MaxContacts,
            POINTER_FEEDBACK_MODE.POINTER_FEEDBACK_DEFAULT);
        var refreshPolicy = refreshesItself ? "selfTimer" : "helperThread";
        if (_device.IsNull)
        {
            _log.LogWarning("CreateSyntheticPointerDevice(PT_TOUCH) failed (error {Error}); native Windows touch disabled (refresh={Policy}, intervalMs={Interval})",
                            Marshal.GetLastPInvokeError(), refreshPolicy, (int)RefreshInterval.TotalMilliseconds);
        }
        else
        {
            _log.LogInformation("synthetic Windows touch device ready (up to {Max} contacts, refresh={Policy}, intervalMs={Interval})",
                                MaxContacts, refreshPolicy, (int)RefreshInterval.TotalMilliseconds);
        }
    }

    /// <inheritdoc />
    public bool IsAvailable
    {
        get
        {
            lock (_lock) return !_disposed && !_device.IsNull;
        }
    }

    /// <inheritdoc />
    public bool SendTouch(ReadOnlySpan<TouchPoint> contacts)
    {
        lock (_lock)
        {
            if (_disposed || _device.IsNull) return false;
            Span<TouchPoint> plan = stackalloc TouchPoint[(int)MaxContacts];
            var count = Plan(_active, contacts, plan, out var split);
            if (SendLocked(plan[..count]) && split)
            {
                // The first report freed slots for new fingers. Don't repeat its lifts.
                count = Plan(_active, contacts, plan, out _);
                SendLocked(plan[..count]);
            }
            var isDown = _active.Count != 0;
            _refresh?.Change(isDown ? RefreshInterval : Timeout.InfiniteTimeSpan, RefreshInterval);
            return isDown;
        }
    }

    /// <summary>Injects the fingers that are down again, where they are. Nothing to do when none is.</summary>
    internal void Refresh()
    {
        lock (_lock)
        {
            if (_disposed || _device.IsNull || _active.Count == 0) return;
            Span<TouchPoint> plan = stackalloc TouchPoint[(int)MaxContacts];
            if (SendLocked(plan[..Resting(_active, plan)], isRefresh: true))
            {
                if (_refreshErrorSuppressor.TryRecover(out var prev, out var suppressed))
                    _log.LogInformation("touch refresh recovered (was {Reason}, suppressed {Count})", prev, suppressed);
            }
            else if (_refreshErrorSuppressor.ShouldLog("refreshFailed", Environment.TickCount64, out var suppressed))
            {
                if (suppressed > 0)
                    _log.LogWarning("touch refresh failed (suppressed {Count})", suppressed);
                else
                    _log.LogWarning("touch refresh failed");
            }
            if (_active.Count == 0) _refresh?.Change(Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
        }
    }

    internal static int Resting(Dictionary<byte, (int X, int Y)> active, Span<TouchPoint> plan)
    {
        var count = 0;
        foreach (var (id, last) in active) plan[count++] = new TouchPoint(id, TouchPhase.Move, last.X, last.Y);
        return count;
    }

    // Every wire event is a snapshot. Account for every prior ID first, including omitted
    // contacts (cancel) and duplicate IDs (a lift wins). Windows requires UP at the last
    // injected position. An orphan move after a display change or reset isn't a new tap.
    internal static int Plan(Dictionary<byte, (int X, int Y)> active, ReadOnlySpan<TouchPoint> contacts,
                             Span<TouchPoint> plan, out bool split)
    {
        var count = 0;
        foreach (var (id, last) in active)
        {
            var next = new TouchPoint(id, TouchPhase.Cancel, last.X, last.Y);
            foreach (var c in contacts)
            {
                if (c.Id != id) continue;
                if (c.Phase is TouchPhase.Up or TouchPhase.Cancel)
                {
                    next = new TouchPoint(id, c.Phase, last.X, last.Y);
                    break;
                }
                next = c with { Phase = TouchPhase.Move };
            }
            plan[count++] = next;
        }
        split = false;
        foreach (var c in contacts)
        {
            if (c.Phase != TouchPhase.Down || active.ContainsKey(c.Id)) continue;
            var duplicate = false;
            foreach (var other in contacts)
                if (other.Id == c.Id && other.Phase is TouchPhase.Up or TouchPhase.Cancel) duplicate = true;
            foreach (var other in plan[..count])
                if (other.Id == c.Id) duplicate = true;
            if (duplicate) continue;
            if (count == plan.Length)
            {
                split = true;
                return active.Count;
            }
            plan[count++] = c;
        }
        return count;
    }

    private bool SendLocked(ReadOnlySpan<TouchPoint> plan, bool isRefresh = false)
    {
        if (plan.IsEmpty) return true;
        var originX = PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_XVIRTUALSCREEN);
        var originY = PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_YVIRTUALSCREEN);
        Span<POINTER_TYPE_INFO> frame = stackalloc POINTER_TYPE_INFO[plan.Length];
        for (var i = 0; i < plan.Length; i++)
        {
            var c = plan[i];
            const POINTER_FLAGS held = POINTER_FLAGS.POINTER_FLAG_INRANGE | POINTER_FLAGS.POINTER_FLAG_INCONTACT;
            var flags = c.Phase switch
            {
                TouchPhase.Down => POINTER_FLAGS.POINTER_FLAG_DOWN | held,
                TouchPhase.Move => POINTER_FLAGS.POINTER_FLAG_UPDATE | held,
                TouchPhase.Up => POINTER_FLAGS.POINTER_FLAG_UP,
                _ => POINTER_FLAGS.POINTER_FLAG_UP | POINTER_FLAGS.POINTER_FLAG_CANCELED,
            };
            var pressure = c.Phase is TouchPhase.Down or TouchPhase.Move ? DefaultPressure : 0;
            frame[i] = MakeTouchInfo(c.Id, c.X - originX, c.Y - originY, flags, pressure);
        }
        if (!InjectLocked(frame) && !InjectLocked(frame))
        {
            var fresh = _active.Count == 0;
            ResetDeviceLocked(isRefresh ? "refreshFailed" : "injectFailed");
            if (!fresh || _device.IsNull || !InjectLocked(frame)) return false;
        }
        foreach (var c in plan)
        {
            if (c.Phase is TouchPhase.Up or TouchPhase.Cancel) _active.Remove(c.Id);
            else _active[c.Id] = (c.X, c.Y);
        }
        return true;
    }

    /// <inheritdoc />
    public void CancelAll() => SendTouch([]);

    /// <inheritdoc />
    public void Dispose()
    {
        lock (_lock)
        {
            if (_disposed) return;
            CancelAll();
            if (!_device.IsNull) PInvoke.DestroySyntheticPointerDevice(_device);
            _device = default;
            _disposed = true;
            _refresh?.Dispose();
        }
    }

    private void ResetDeviceLocked(string reason)
    {
        var activeCount = _active.Count;
        _active.Clear();
        if (!_device.IsNull)
        {
            PInvoke.DestroySyntheticPointerDevice(_device);
            _device = default;
        }
        if (_disposed)
        {
            _log.LogInformation("touch device reset skipped while disposed (reason={Reason}, activeContacts={Active})", reason, activeCount);
            return;
        }
        _device = PInvoke.CreateSyntheticPointerDevice(
            POINTER_INPUT_TYPE.PT_TOUCH,
            MaxContacts,
            POINTER_FEEDBACK_MODE.POINTER_FEEDBACK_DEFAULT);
        if (_device.IsNull)
        {
            _log.LogWarning("touch device reset failed (reason={Reason}, activeContacts={Active}, error={Error})",
                            reason, activeCount, Marshal.GetLastPInvokeError());
        }
        else
        {
            _log.LogInformation("touch device recreated (reason={Reason}, activeContacts={Active})", reason, activeCount);
        }
    }

    private unsafe bool InjectLocked(ReadOnlySpan<POINTER_TYPE_INFO> frame)
    {
        fixed (POINTER_TYPE_INFO* ptr = frame)
        {
            if (PInvoke.InjectSyntheticPointerInput(_device, ptr, (uint)frame.Length))
            {
                if (_injectErrorSuppressor.TryRecover(out var prev, out var suppressed))
                    _log.LogInformation("InjectSyntheticPointerInput recovered (was {Reason}, suppressed {Count})", prev, suppressed);
                return true;
            }
            var error = Marshal.GetLastPInvokeError();
            if (error == ErrorNotReady)
            {
                // Two reports within 0.1 ms (a move just after a refresh): the same one again is taken.
                var since = Stopwatch.GetTimestamp();
                while (Stopwatch.GetElapsedTime(since) < TimeSpan.FromMilliseconds(0.2)) Thread.SpinWait(20);
                if (PInvoke.InjectSyntheticPointerInput(_device, ptr, (uint)frame.Length))
                {
                    if (_injectErrorSuppressor.TryRecover(out var prev, out var suppressed))
                        _log.LogInformation("InjectSyntheticPointerInput recovered (was {Reason}, suppressed {Count})", prev, suppressed);
                    return true;
                }
                error = Marshal.GetLastPInvokeError();
            }
            if (_injectErrorSuppressor.ShouldLog(error.ToString(), Environment.TickCount64, out var suppressedCount))
            {
                if (suppressedCount > 0)
                    _log.LogWarning("InjectSyntheticPointerInput failed (error {Error}, contacts {Count}, suppressed {Suppressed})",
                                    error, frame.Length, suppressedCount);
                else
                    _log.LogWarning("InjectSyntheticPointerInput failed (error {Error}, contacts {Count})",
                                    error, frame.Length);
            }
            return false;
        }
    }

    private static POINTER_TYPE_INFO MakeTouchInfo(byte id, int x, int y, POINTER_FLAGS flags, uint pressure)
    {
        var info = new POINTER_TYPE_INFO
        {
            type = POINTER_INPUT_TYPE.PT_TOUCH,
        };
        info.Anonymous.touchInfo = new POINTER_TOUCH_INFO
        {
            pointerInfo = new POINTER_INFO
            {
                pointerType = POINTER_INPUT_TYPE.PT_TOUCH,
                pointerId = id,
                pointerFlags = flags,
                ptPixelLocation = new System.Drawing.Point(x, y),
            },
            touchFlags = 0,
            touchMask = TouchMaskContactArea | TouchMaskPressure,
            rcContact = new RECT
            {
                left = x - ContactHalfSizePixels,
                top = y - ContactHalfSizePixels,
                right = x + ContactHalfSizePixels,
                bottom = y + ContactHalfSizePixels,
            },
            pressure = pressure,
        };
        return info;
    }
}
