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

    // Record workspace coordinates before Add can move the primary origin or the taskbar.
    public void Begin()
    {
        _active = true;
        _monitors = DisplayEnumerator.Enumerate();
        foreach (var window in Windows())
            if (Read(window) is { } saved) _original[window] = saved;
    }

    public void MoveTo(string? source)
    {
        if (!_active) return;
        _monitors = DisplayEnumerator.Enumerate();
        _target = _monitors.FirstOrDefault(m => m.Info.IsVirtual && m.GdiName == source);
        _foreground = default;
        if (_target is null) return;
        // Bottom to top so the foreground maximized window is placed last.
        foreach (var window in Windows().AsEnumerable().Reverse()) Move(window);
    }

    // Reuse the desktop status poll. Never chase a window the user deliberately moved back.
    public void Foreground(nint handle)
    {
        if (_target is null || _foreground == (HWND)handle) return;
        var window = (HWND)handle;
        if (PInvoke.IsIconic(window)) return;
        _foreground = window;
        if (_moved.Contains(window)) return;
        // A display change can invalidate every HMONITOR. Refresh only for a new
        // foreground window outside the streamed monitor, never on every poll.
        var monitor = PInvoke.MonitorFromWindow(window, MONITOR_FROM_FLAGS.MONITOR_DEFAULTTONULL);
        if ((nint)monitor == _target.Monitor) return;
        var source = _target.GdiName;
        _monitors = DisplayEnumerator.Enumerate();
        _target = _monitors.FirstOrDefault(m => m.Info.IsVirtual && m.GdiName == source);
        Move(window);
    }

    private void Move(HWND window)
    {
        if (_target is not { } target || Read(window) is not { } current) return;
        // Windows can already have moved a tracked window during rotation. Fit it
        // to the new shape without replacing the original physical placement.
        if (current.Monitor == target.GdiName && !_moved.Contains(window)) return;
        if (!_original.TryGetValue(window, out var saved) || saved.Process != current.Process || saved.Thread != current.Thread)
        {
            // A new window on the outgoing virtual monitor has no physical placement to restore.
            saved = current;
            if (_monitors.Any(m => !m.Info.IsVirtual && m.GdiName == current.Monitor)) _original[window] = saved;
        }
        var info = new MONITORINFO { cbSize = (uint)sizeof(MONITORINFO) };
        if (!PInvoke.GetMonitorInfo((HMONITOR)target.Monitor, ref info)) return;
        var placement = current.Placement;
        // Non-tool WINDOWPLACEMENT coordinates already exclude top/left app bars.
        var work = new Rectangle(info.rcMonitor.left, info.rcMonitor.top, info.rcWork.Width, info.rcWork.Height);
        if (work.Width <= 0 || work.Height <= 0) return;
        placement.rcNormalPosition = Fit(saved.Placement.rcNormalPosition, saved.Origin, work, target.Info.Scale / saved.Scale);
        placement.ptMaxPosition = new Point(-1, -1);
        if (Place(window, placement) && _original.ContainsKey(window)) _moved.Add(window);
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
                Place(window, placement);
            }
        }
        _original.Clear();
        _moved.Clear();
        _monitors = [];
        _target = null;
        _active = false;
    }

    private static bool Place(HWND window, WINDOWPLACEMENT placement)
    {
        // Post across input queues, including to unresponsive apps. UIPI can refuse either operation.
        placement.flags |= WINDOWPLACEMENT_FLAGS.WPF_ASYNCWINDOWPLACEMENT;
        var maximize = placement.showCmd == SHOW_WINDOW_CMD.SW_SHOWMAXIMIZED;
        placement.showCmd = SHOW_WINDOW_CMD.SW_SHOWNOACTIVATE;
        if (!PInvoke.SetWindowPlacement(window, in placement)) return false;
        if (maximize)
        {
            // A still-maximized window can keep its old monitor when only its restore rect changes.
            placement.showCmd = SHOW_WINDOW_CMD.SW_SHOWMAXIMIZED;
            PInvoke.SetWindowPlacement(window, in placement);
        }
        return true;
    }

    private Saved? Read(HWND window)
    {
        if (!PInvoke.IsWindowVisible(window) || PInvoke.IsIconic(window) ||
            !PInvoke.GetWindow(window, GET_WINDOW_CMD.GW_OWNER).IsNull) return null;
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
        return new Saved(pid, thread, monitor.GdiName, new Point((int)monitor.Info.OriginX, (int)monitor.Info.OriginY), monitor.Info.Scale, placement);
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
