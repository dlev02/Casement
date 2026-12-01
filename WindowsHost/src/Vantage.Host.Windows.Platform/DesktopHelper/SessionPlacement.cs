using System.Diagnostics;
using Microsoft.Extensions.Logging;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.System.RemoteDesktop;

namespace Vantage.Host.Windows.DesktopHelper;

/// <summary>Where a signed-in Windows session is shown.</summary>
public enum SessionPlacement
{
    /// <summary>On the PC's own screen (the console).</summary>
    OnConsole,
    /// <summary>
    /// Nowhere: a Remote Desktop connection took it off the console and then went away, so the PC's
    /// screen shows the sign-in screen and this session has no display to capture.
    /// </summary>
    Parked,
    /// <summary>In use over Remote Desktop, or otherwise off the console and not parked.</summary>
    Remote,
}

/// <summary>
/// Finding a parked session and bringing it back to the PC's screen, locked. Remote Desktop leaves
/// the signed-in session disconnected when it goes; Casement Host, inside that session, then has no
/// screen to show until someone signs in at the PC. Casement Host Service's helper can put the
/// session back on the console (what <c>tscon &lt;id&gt; /dest:console</c> does as SYSTEM), and
/// locks it as it lands, so the PC's screen and the device both get the lock screen and Windows
/// still asks for the PIN or password.
/// </summary>
public static class SessionPlacements
{
    private const uint NoSession = 0xFFFFFFFF;

    /// <summary>The names Casement Host runs under (the app and the console host), without ".exe".</summary>
    private static readonly string[] s_hostProcesses = ["VantageHost", "VantageHostCli"];

    /// <summary>This process's session.</summary>
    public static uint? Current =>
        PInvoke.ProcessIdToSessionId(PInvoke.GetCurrentProcessId(), out var session) ? session : null;

    /// <summary>Where <paramref name="session"/> is shown. Needs no rights for the caller's own session.</summary>
    public static unsafe SessionPlacement Of(uint session)
    {
        if (PInvoke.WTSGetActiveConsoleSessionId() == session) return SessionPlacement.OnConsole;
        PWSTR buffer;
        uint bytes;
        if (!PInvoke.WTSQuerySessionInformation(HANDLE.Null, session, WTS_INFO_CLASS.WTSConnectState, &buffer, &bytes))
            return SessionPlacement.Remote;
        try
        {
            if (bytes < sizeof(int)) return SessionPlacement.Remote;
            var state = (WTS_CONNECTSTATE_CLASS)(*(int*)buffer.Value);
            return state == WTS_CONNECTSTATE_CLASS.WTSDisconnected ? SessionPlacement.Parked : SessionPlacement.Remote;
        }
        finally
        {
            PInvoke.WTSFreeMemory(buffer.Value);
        }
    }

    /// <summary>
    /// The session Casement Host Service keeps a helper in (needs SYSTEM): the console session when
    /// someone is signed in to it, as before; otherwise a parked session that Casement Host is
    /// running in, so the host can ask for it back. Null when there is neither, as at the sign-in
    /// screen after a restart.
    /// </summary>
    public static uint? SessionToServe()
    {
        var console = PInvoke.WTSGetActiveConsoleSessionId();
        if (console is not (0 or NoSession) && SecureDesktopHelper.SessionUser(console) is not null) return console;
        foreach (var session in HostSessions())
        {
            if (session != 0 && Of(session) == SessionPlacement.Parked && SecureDesktopHelper.SessionUser(session) is not null)
                return session;
        }
        return null;
    }

    /// <summary>
    /// Puts a parked <paramref name="session"/> back on the console and locks it (needs SYSTEM, and
    /// runs in that session). Returns null when it's back, or why it was left alone: it isn't
    /// parked (someone is using it over Remote Desktop), or somebody else is at the PC's screen.
    /// </summary>
    public static unsafe string? BringToConsole(uint session, ILogger log)
    {
        var console = PInvoke.WTSGetActiveConsoleSessionId();
        if (console == session) return null;
        if (console == NoSession) return "the PC has no console session right now";
        if (Of(session) != SessionPlacement.Parked) return "the session is in use over Remote Desktop";
        // Taking the console from someone signed in there would switch them out, as Switch User does.
        if (SecureDesktopHelper.SessionUser(console) is not null) return "someone else is signed in at the PC";

        var noPassword = stackalloc char[1];
        noPassword[0] = '\0';
        if (!PInvoke.WTSConnectSession(session, console, new PWSTR(noPassword), true))
            return $"WTSConnectSession failed (error {System.Runtime.InteropServices.Marshal.GetLastPInvokeError()})";
        // Windows may hand the session back unlocked (it does for tscon). The lock screen is the
        // point: the PC's own screen must not show an open desktop, and the device still has to
        // give the PIN or password.
        if (!PInvoke.LockWorkStation())
            log.LogWarning("LockWorkStation after the return failed (error {Error}); Casement Host locks it too",
                           System.Runtime.InteropServices.Marshal.GetLastPInvokeError());
        return null;
    }

    /// <summary>The sessions Casement Host is running in.</summary>
    private static IEnumerable<uint> HostSessions()
    {
        var sessions = new SortedSet<uint>();
        foreach (var name in s_hostProcesses)
        {
            foreach (var process in Process.GetProcessesByName(name))
            {
                using (process)
                {
                    try { sessions.Add((uint)process.SessionId); }
                    catch (InvalidOperationException) { } // it exited
                }
            }
        }
        return sessions;
    }
}
