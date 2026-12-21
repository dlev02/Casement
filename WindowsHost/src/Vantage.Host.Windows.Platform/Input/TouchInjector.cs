using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging;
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
public sealed class WindowsTouchInjector : ITouchInjector
{
    private const uint MaxContacts = TouchEvent.MaxContacts;
    private const uint TouchMaskContactArea = 0x0000_0001;
    private const uint TouchMaskPressure = 0x0000_0004;
    private const uint DefaultPressure = 512;
    private const int ContactHalfSizePixels = 2;

    private readonly ILogger _log;
    private readonly Lock _lock = new();
    private readonly Dictionary<byte, (int X, int Y)> _active = [];
    private HSYNTHETICPOINTERDEVICE _device;
    private bool _disposed;
    private long _lastErrorLog;

    /// <summary>Creates a synthetic Windows touch device (up to 10 simultaneous fingers).</summary>
    public WindowsTouchInjector(ILogger logger)
    {
        _log = logger;
        _device = PInvoke.CreateSyntheticPointerDevice(
            POINTER_INPUT_TYPE.PT_TOUCH,
            MaxContacts,
            POINTER_FEEDBACK_MODE.POINTER_FEEDBACK_DEFAULT);
        if (_device.IsNull)
        {
            _log.LogWarning("CreateSyntheticPointerDevice(PT_TOUCH) failed (error {Error}); native Windows touch disabled",
                            Marshal.GetLastPInvokeError());
        }
        else
        {
            _log.LogInformation("synthetic Windows touch device ready (up to {Max} contacts)", MaxContacts);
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
    public void SendTouch(ReadOnlySpan<TouchPoint> contacts)
    {
        if (contacts.IsEmpty) return;
        lock (_lock)
        {
            if (_disposed || _device.IsNull) return;
            Span<POINTER_TYPE_INFO> frame = stackalloc POINTER_TYPE_INFO[Math.Min(contacts.Length, (int)MaxContacts)];
            Span<(byte Id, int X, int Y, bool Active)> changes = stackalloc (byte, int, int, bool)[frame.Length];
            var originX = PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_XVIRTUALSCREEN);
            var originY = PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_YVIRTUALSCREEN);
            var count = 0;
            var changeCount = 0;
            var allFreshDown = true;

            for (var i = 0; i < frame.Length; i++)
            {
                var c = contacts[i];
                var wasActive = _active.ContainsKey(c.Id);
                POINTER_FLAGS flags;
                uint pressure;

                switch (c.Phase)
                {
                    case TouchPhase.Down:
                        flags = wasActive
                            ? POINTER_FLAGS.POINTER_FLAG_UPDATE | POINTER_FLAGS.POINTER_FLAG_INRANGE | POINTER_FLAGS.POINTER_FLAG_INCONTACT
                            : POINTER_FLAGS.POINTER_FLAG_DOWN | POINTER_FLAGS.POINTER_FLAG_INRANGE | POINTER_FLAGS.POINTER_FLAG_INCONTACT;
                        if (wasActive) allFreshDown = false;
                        pressure = DefaultPressure;
                        changes[changeCount++] = (c.Id, c.X, c.Y, true);
                        break;
                    case TouchPhase.Move:
                        if (!wasActive)
                        {
                            flags = POINTER_FLAGS.POINTER_FLAG_DOWN | POINTER_FLAGS.POINTER_FLAG_INRANGE | POINTER_FLAGS.POINTER_FLAG_INCONTACT;
                        }
                        else
                        {
                            flags = POINTER_FLAGS.POINTER_FLAG_UPDATE | POINTER_FLAGS.POINTER_FLAG_INRANGE | POINTER_FLAGS.POINTER_FLAG_INCONTACT;
                            allFreshDown = false;
                        }
                        pressure = DefaultPressure;
                        changes[changeCount++] = (c.Id, c.X, c.Y, true);
                        break;
                    case TouchPhase.Up:
                        if (!wasActive) continue;
                        allFreshDown = false;
                        flags = POINTER_FLAGS.POINTER_FLAG_UP;
                        pressure = 0;
                        changes[changeCount++] = (c.Id, c.X, c.Y, false);
                        break;
                    case TouchPhase.Cancel:
                        if (!wasActive) continue;
                        allFreshDown = false;
                        flags = POINTER_FLAGS.POINTER_FLAG_UP | POINTER_FLAGS.POINTER_FLAG_CANCELED;
                        pressure = 0;
                        changes[changeCount++] = (c.Id, c.X, c.Y, false);
                        break;
                    default:
                        continue;
                }

                frame[count++] = MakeTouchInfo(c.Id, c.X - originX, c.Y - originY, flags, pressure);
            }

            if (count == 0) return;
            var ok = InjectLocked(frame[..count]);
            if (!ok)
            {
                // Retry once on transient failure; if still rejected, reset the synthetic device so
                // stale pointer IDs never poison subsequent gestures.
                ok = InjectLocked(frame[..count]);
                if (!ok)
                {
                    ResetDeviceLocked();
                    if (allFreshDown && !_device.IsNull) ok = InjectLocked(frame[..count]);
                }
            }
            if (!ok) return;
            for (var i = 0; i < changeCount; i++)
            {
                var ch = changes[i];
                if (ch.Active) _active[ch.Id] = (ch.X, ch.Y);
                else _active.Remove(ch.Id);
            }
        }
    }

    /// <inheritdoc />
    public void CancelAll()
    {
        lock (_lock)
        {
            if (_disposed || _device.IsNull || _active.Count == 0) return;
            var originX = PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_XVIRTUALSCREEN);
            var originY = PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_YVIRTUALSCREEN);
            Span<POINTER_TYPE_INFO> frame = stackalloc POINTER_TYPE_INFO[Math.Min(_active.Count, (int)MaxContacts)];
            var count = 0;
            foreach (var (id, pos) in _active)
            {
                if (count >= frame.Length) break;
                frame[count++] = MakeTouchInfo(id, pos.X - originX, pos.Y - originY, POINTER_FLAGS.POINTER_FLAG_UP | POINTER_FLAGS.POINTER_FLAG_CANCELED, 0);
            }
            if (count > 0 && !InjectLocked(frame[..count])) ResetDeviceLocked();
            _active.Clear();
        }
    }

    /// <inheritdoc />
    public void Dispose()
    {
        lock (_lock)
        {
            if (_disposed) return;
            if (!_device.IsNull)
            {
                if (_active.Count > 0)
                {
                    var originX = PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_XVIRTUALSCREEN);
                    var originY = PInvoke.GetSystemMetrics(SYSTEM_METRICS_INDEX.SM_YVIRTUALSCREEN);
                    Span<POINTER_TYPE_INFO> frame = stackalloc POINTER_TYPE_INFO[Math.Min(_active.Count, (int)MaxContacts)];
                    var count = 0;
                    foreach (var (id, pos) in _active)
                    {
                        if (count >= frame.Length) break;
                        frame[count++] = MakeTouchInfo(id, pos.X - originX, pos.Y - originY, POINTER_FLAGS.POINTER_FLAG_UP | POINTER_FLAGS.POINTER_FLAG_CANCELED, 0);
                    }
                    _active.Clear();
                    if (count > 0) InjectLocked(frame[..count]);
                }
                PInvoke.DestroySyntheticPointerDevice(_device);
                _device = default;
            }
            _disposed = true;
        }
    }

    private void ResetDeviceLocked()
    {
        _active.Clear();
        if (!_device.IsNull)
        {
            PInvoke.DestroySyntheticPointerDevice(_device);
            _device = default;
        }
        if (_disposed) return;
        _device = PInvoke.CreateSyntheticPointerDevice(
            POINTER_INPUT_TYPE.PT_TOUCH,
            MaxContacts,
            POINTER_FEEDBACK_MODE.POINTER_FEEDBACK_DEFAULT);
    }

    private unsafe bool InjectLocked(ReadOnlySpan<POINTER_TYPE_INFO> frame)
    {
        fixed (POINTER_TYPE_INFO* ptr = frame)
        {
            if (PInvoke.InjectSyntheticPointerInput(_device, ptr, (uint)frame.Length))
                return true;
            var now = Environment.TickCount64;
            if (now - _lastErrorLog > 1000)
            {
                _lastErrorLog = now;
                _log.LogWarning("InjectSyntheticPointerInput failed (error {Error}) for {Count} contact(s)",
                                Marshal.GetLastPInvokeError(), frame.Length);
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
