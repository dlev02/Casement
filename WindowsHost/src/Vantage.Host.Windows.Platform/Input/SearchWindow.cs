using System.Diagnostics;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Vantage.Host.Windows.Input;

/// <summary>
/// Whether Windows Search is in front. Win S opens it but doesn't close it again (checked on
/// build 26300, 2026-11-30), so the translator sends Escape for Win S while it's up.
/// </summary>
public static class SearchWindow
{
    /// <summary>The foreground window belongs to SearchHost.exe, the process behind Search.</summary>
    public static unsafe bool IsInFront()
    {
        var window = PInvoke.GetForegroundWindow();
        if (window.IsNull) return false;
        var root = PInvoke.GetAncestor(window, GET_ANCESTOR_FLAGS.GA_ROOT);
        if (root.IsNull) root = window;
        uint pid = 0;
        PInvoke.GetWindowThreadProcessId(root, &pid);
        if (pid == 0) return false;
        try
        {
            using var process = Process.GetProcessById((int)pid);
            return string.Equals(process.ProcessName, "SearchHost", StringComparison.OrdinalIgnoreCase);
        }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException)
        {
            return false;
        }
    }
}
