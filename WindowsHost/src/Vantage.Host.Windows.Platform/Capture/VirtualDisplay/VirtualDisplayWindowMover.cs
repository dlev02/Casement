using System.Drawing;
using System.Runtime.InteropServices;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Graphics.Dwm;
using Windows.Win32.Graphics.Gdi;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Vantage.Host.Windows.Capture.VirtualDisplay;

/// <summary>One extended session, serialized by the fitter. Keep the physical placements across rotations.</summary>
internal sealed unsafe class VirtualDisplayWindowMover
{
    private sealed record Saved(uint Process, uint Thread, string Monitor, Point Origin, double Scale, WINDOWPLACEMENT Placement);

    private readonly Dictionary<HWND, Saved> _original = [];
    private readonly HashSet<HWND> _moved = [];
    private IReadOnlyList<MonitorEntry> _monitors = [];
    private MonitorEntry? _target;
    private HWND _foreground;
    private bool _active;
    private long? _restoredAt;
    internal bool NeedsTarget { get; private set; }

    // Record workspace coordinates before Add can move the primary origin or the taskbar.
    public void Begin()
    {
        if (_active) return; // replacing a displaced virtual monitor
        _active = true;
        _monitors = DisplayEnumerator.Enumerate();
        // A new owner can arrive while asynchronous placements are still queued.
        var recent = _restoredAt is { } at && Environment.TickCount64 - at < 1000;
        _restoredAt = null;
        if (!recent) _original.Clear();
        foreach (var window in Windows())
        {
            if (Read(window) is not { } saved) continue;
            if (_original.TryGetValue(window, out var prior) && prior.Process == saved.Process && prior.Thread == saved.Thread) continue;
            _original[window] = saved;
        }
    }

    public void MoveTo(string? source)
    {
        if (!_active) return;
        NeedsTarget = true;
        var monitors = DisplayEnumerator.Enumerate();
        if (monitors.FirstOrDefault(m => m.Info.IsVirtual && m.GdiName == source) is not { } target) return;
        NeedsTarget = false;
        _foreground = default;
        if (monitors.Count == 1)
        {
            // Windows owns migration in exclusive mode. Keep only placements we already changed.
            _target = null;
            if (_moved.Count == 0) _original.Clear();
            return;
        }
        _monitors = monitors;
        _target = target;
        var foreground = PInvoke.GetForegroundWindow();
        var maximizedOther = false;
        // Owners precede their dialogs in reverse Z order.
        foreach (var window in Windows().AsEnumerable().Reverse())
            if (Move(window, out var maximized) && maximized && window != foreground) maximizedOther = true;
        PreserveForeground(foreground, maximizedOther);
    }

    // Reuse the desktop status poll. Never chase a window the user deliberately moved back.
    public void Foreground(nint handle)
    {
        if (_target is null || _foreground == (HWND)handle) return;
        _foreground = default;
        var window = (HWND)handle;
        if (PInvoke.IsIconic(window) || _moved.Contains(window)) return;
        var monitor = PInvoke.MonitorFromWindow(window, MONITOR_FROM_FLAGS.MONITOR_DEFAULTTONULL);
        if ((nint)monitor == _target.Monitor) return;
        // A transient lookup failure must not disable foreground handling for the session.
        var monitors = DisplayEnumerator.Enumerate();
        if (monitors.FirstOrDefault(m => m.Info.IsVirtual && m.GdiName == _target.GdiName) is not { } target) return;
        _monitors = monitors;
        _target = target;
        if (Move(window, out _)) _foreground = window;
    }

    private bool Move(HWND window, out bool maximized)
    {
        maximized = false;
        if (_target is not { } target || Read(window) is not { } current) return false;
        var owner = PInvoke.GetWindow(window, GET_WINDOW_CMD.GW_OWNER);
        if (!owner.IsNull && PInvoke.IsWindowVisible(owner) && !_moved.Contains(owner) &&
            (nint)PInvoke.MonitorFromWindow(owner, MONITOR_FROM_FLAGS.MONITOR_DEFAULTTONULL) != target.Monitor) return false;
        // Windows can already have moved a tracked window during rotation. Fit it
        // to the new shape without replacing the original physical placement.
        if (current.Monitor == target.GdiName && !_moved.Contains(window)) return true;
        if (!_original.TryGetValue(window, out var saved) || saved.Process != current.Process || saved.Thread != current.Thread)
        {
            saved = current;
            if (_monitors.Any(m => !m.Info.IsVirtual && m.GdiName == current.Monitor)) _original[window] = saved;
        }
        var info = new MONITORINFO { cbSize = (uint)sizeof(MONITORINFO) };
        if (!PInvoke.GetMonitorInfo((HMONITOR)target.Monitor, ref info)) return false;
        var placement = current.Placement;
        // Non-tool WINDOWPLACEMENT coordinates already exclude top/left app bars.
        var work = new Rectangle(info.rcMonitor.left, info.rcMonitor.top, info.rcWork.Width, info.rcWork.Height);
        if (work.Width <= 0 || work.Height <= 0) return false;
        placement.rcNormalPosition = Fit(saved.Placement.rcNormalPosition, saved.Origin, work, target.Info.Scale / saved.Scale);
        placement.ptMaxPosition = new Point(-1, -1);
        maximized = placement.showCmd == SHOW_WINDOW_CMD.SW_SHOWMAXIMIZED;
        // A refusal from an eligible elevated window should not trigger another move every poll.
        if (Place(window, placement) && _original.ContainsKey(window)) _moved.Add(window);
        return true;
    }

    internal static Rectangle Fit(Rectangle rect, Point origin, Rectangle work, double scale)
    {
        int Pixels(double value) => (int)Math.Round(value * scale);
        var width = Math.Clamp(Pixels(rect.Width), 1, work.Width);
        var height = Math.Clamp(Pixels(rect.Height), 1, work.Height);
        return new Rectangle(work.X + Math.Clamp(Pixels(rect.X - origin.X), 0, work.Width - width),
                             work.Y + Math.Clamp(Pixels(rect.Y - origin.Y), 0, work.Height - height), width, height);
    }

    public void Restore()
    {
        if (!_active) return;
        if (_moved.Count > 0)
        {
            var foreground = PInvoke.GetForegroundWindow();
            var maximizedOther = false;
            var monitors = DisplayEnumerator.Enumerate();
            for (var i = 0; i < 6 && monitors.Any(m => m.GdiName == _target?.GdiName); i++)
            {
                Thread.Sleep(50);
                monitors = DisplayEnumerator.Enumerate();
            }
            foreach (var window in _moved)
            {
                var saved = _original[window];
                if (!PInvoke.IsWindow(window) || !PInvoke.IsWindowVisible(window) || Cloaked(window)) continue;
                uint pid;
                if (PInvoke.GetWindowThreadProcessId(window, &pid) != saved.Thread || pid != saved.Process) continue;
                var monitor = monitors.FirstOrDefault(m => m.GdiName == saved.Monitor);
                if (monitor is null) continue;
                var placement = saved.Placement;
                Rectangle rect = placement.rcNormalPosition;
                rect.Offset((int)monitor.Info.OriginX - saved.Origin.X, (int)monitor.Info.OriginY - saved.Origin.Y);
                placement.rcNormalPosition = rect;
                if (Place(window, placement) && !PInvoke.IsIconic(window) &&
                    placement.showCmd == SHOW_WINDOW_CMD.SW_SHOWMAXIMIZED && window != foreground)
                    maximizedOther = true;
            }
            PreserveForeground(foreground, maximizedOther);
        }
        foreach (var window in _original.Keys.Where(w => !_moved.Contains(w)).ToArray()) _original.Remove(window);
        _restoredAt = Environment.TickCount64;
        _moved.Clear();
        NeedsTarget = false;
        _monitors = [];
        _target = null;
        _active = false;
    }

    private static void PreserveForeground(HWND foreground, bool maximizedOther)
    {
        // Re-maximizing a background window with SW_SHOWMAXIMIZED steals activation; put focus back.
        if (!maximizedOther || foreground.IsNull) return;
        if (PInvoke.IsWindow(foreground) && PInvoke.IsWindowVisible(foreground) && !PInvoke.IsIconic(foreground))
            PInvoke.SetForegroundWindow(foreground);
    }

    private static bool Place(HWND window, WINDOWPLACEMENT placement)
    {
        // Post across input queues, including to unresponsive apps. UIPI can refuse either operation.
        placement.flags |= WINDOWPLACEMENT_FLAGS.WPF_ASYNCWINDOWPLACEMENT;
        var maximize = placement.showCmd == SHOW_WINDOW_CMD.SW_SHOWMAXIMIZED;
        if (PInvoke.IsIconic(window))
        {
            // Update the restore rectangle without opening an app minimized during the session.
            var minimized = new WINDOWPLACEMENT { length = (uint)sizeof(WINDOWPLACEMENT) };
            if (!PInvoke.GetWindowPlacement(window, ref minimized)) return false;
            minimized.showCmd = SHOW_WINDOW_CMD.SW_SHOWMINIMIZED;
            minimized.rcNormalPosition = placement.rcNormalPosition;
            minimized.flags = WINDOWPLACEMENT_FLAGS.WPF_ASYNCWINDOWPLACEMENT;
            if (maximize) minimized.flags |= WINDOWPLACEMENT_FLAGS.WPF_RESTORETOMAXIMIZED;
            return PInvoke.SetWindowPlacement(window, in minimized);
        }
        // The first request crosses monitors and can trigger WM_DPICHANGED. Reapply
        // the exact rectangle on the destination queue after the app has rescaled.
        placement.showCmd = SHOW_WINDOW_CMD.SW_SHOWNOACTIVATE;
        if (!PInvoke.SetWindowPlacement(window, in placement)) return false;
        if (maximize) placement.showCmd = SHOW_WINDOW_CMD.SW_SHOWMAXIMIZED;
        PInvoke.SetWindowPlacement(window, in placement);
        return true;
    }

    private Saved? Read(HWND window)
    {
        if (!PInvoke.IsWindowVisible(window) || PInvoke.IsIconic(window)) return null;
        uint pid;
        var thread = PInvoke.GetWindowThreadProcessId(window, &pid);
        if (thread == 0 || pid == Environment.ProcessId ||
            (PInvoke.GetWindowDisplayAffinity(window, out var affinity) && affinity != 0)) return null;
        // Exclude unframed popups (tooltips, menus, transparent overlays and shell surfaces).
        const int caption = 0x00C00000, thickFrame = 0x00040000;
        var style = PInvoke.GetWindowLong(window, WINDOW_LONG_PTR_INDEX.GWL_STYLE);
        if ((style & caption) != caption && (style & thickFrame) == 0) return null;
        const int toolWindow = 0x80, noActivate = 0x08000000;
        if ((PInvoke.GetWindowLong(window, WINDOW_LONG_PTR_INDEX.GWL_EXSTYLE) & (toolWindow | noActivate)) != 0 || Cloaked(window)) return null;
        Span<char> name = stackalloc char[256];
        var length = PInvoke.GetClassName(window, name);
        if (name[..length] is "" or "Progman" or "WorkerW" or "Shell_TrayWnd" or "Shell_SecondaryTrayWnd" or "#32768") return null;
        var handle = PInvoke.MonitorFromWindow(window, MONITOR_FROM_FLAGS.MONITOR_DEFAULTTONULL);
        var monitor = _monitors.FirstOrDefault(m => m.Monitor == (nint)handle.Value);
        var placement = new WINDOWPLACEMENT { length = (uint)sizeof(WINDOWPLACEMENT) };
        if (monitor is null || !PInvoke.GetWindowPlacement(window, ref placement) ||
            placement.showCmd is not (SHOW_WINDOW_CMD.SW_SHOWNORMAL or SHOW_WINDOW_CMD.SW_SHOWMAXIMIZED)) return null;
        // Snapped windows report their pre-snap normal rect. Preserve the visible tile,
        // converting screen pixels to the workspace coordinates used by WINDOWPLACEMENT.
        if (placement.showCmd == SHOW_WINDOW_CMD.SW_SHOWNORMAL && Arranged.Check != null &&
            Arranged.Check(window) && PInvoke.GetWindowRect(window, out var rect))
        {
            var info = new MONITORINFO { cbSize = (uint)sizeof(MONITORINFO) };
            if (PInvoke.GetMonitorInfo(handle, ref info))
            {
                Rectangle tile = rect;
                tile.Offset(info.rcMonitor.left - info.rcWork.left, info.rcMonitor.top - info.rcWork.top);
                placement.rcNormalPosition = tile;
            }
        }
        return new Saved(pid, thread, monitor.GdiName, new Point((int)monitor.Info.OriginX, (int)monitor.Info.OriginY), monitor.Info.Scale, placement);
    }

    private static class Arranged
    {
        // Optional user32 export. NativeLibrary.TryGetExport uses GetProcAddress on Windows.
        internal static readonly delegate* unmanaged[Stdcall]<HWND, BOOL> Check;

        static Arranged()
        {
            fixed (char* name = "user32.dll")
            {
                var module = PInvoke.GetModuleHandle(name);
                if (!module.IsNull && NativeLibrary.TryGetExport((nint)module, "IsWindowArranged", out var proc))
                    Check = (delegate* unmanaged[Stdcall]<HWND, BOOL>)proc;
            }
        }
    }

    private static bool Cloaked(HWND window)
    {
        uint cloaked = 0;
        return PInvoke.DwmGetWindowAttribute(window, DWMWINDOWATTRIBUTE.DWMWA_CLOAKED, &cloaked, sizeof(uint)).Failed || cloaked != 0;
    }

    private static List<HWND> Windows()
    {
        var windows = new List<HWND>();
        var handle = GCHandle.Alloc(windows);
        try { PInvoke.EnumWindows(&Collect, (LPARAM)GCHandle.ToIntPtr(handle)); }
        finally { handle.Free(); }
        return windows;
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(System.Runtime.CompilerServices.CallConvStdcall)])]
    private static BOOL Collect(HWND window, LPARAM data)
    {
        ((List<HWND>)GCHandle.FromIntPtr(data.Value).Target!).Add(window);
        return true;
    }
}
