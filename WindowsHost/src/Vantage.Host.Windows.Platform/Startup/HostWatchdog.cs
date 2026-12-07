using System.Diagnostics;
using System.Globalization;
using System.Runtime.Versioning;
using Microsoft.Win32.SafeHandles;
using Vantage.Host.Windows.Updates;

namespace Vantage.Host.Windows.Startup;

/// <summary>
/// A tiny sibling copy of Casement Host (<c>--watchdog</c>) that restarts the host in the
/// background if it crashes unexpectedly (for example a native access violation), so an unattended
/// PC doesn't stay offline until someone sits down at it.
/// </summary>
/// <remarks>
/// Clean exits (Quit in the tray, Windows sign-out, or an update swap) signal a per-instance named
/// event and wait for the watchdog to exit immediately, so it never restarts a deliberate exit and
/// never holds a file handle in the install folder while <see cref="UpdateInstaller"/> swaps it.
/// Repeated crashes back off and stop after <see cref="MaxRestartsInWindow"/> within
/// <see cref="CrashWindow"/> so a broken build can never spin in a restart loop.
/// </remarks>
[SupportedOSPlatform("windows")]
public static class HostWatchdog
{
    /// <summary>Command-line flag that runs this copy as the crash watchdog.</summary>
    public const string Flag = "--watchdog";

    /// <summary>Disables crash supervision (useful for scripted test runs).</summary>
    public const string DisableFlag = "--no-watchdog";

    /// <summary>Rolling window over which crash restarts are counted.</summary>
    public static readonly TimeSpan CrashWindow = TimeSpan.FromMinutes(5);

    /// <summary>Maximum automatic restarts allowed within <see cref="CrashWindow"/>.</summary>
    public const int MaxRestartsInWindow = 5;

    private static readonly TimeSpan[] s_backoffs =
    [
        TimeSpan.FromSeconds(2),
        TimeSpan.FromSeconds(5),
        TimeSpan.FromSeconds(10),
        TimeSpan.FromSeconds(20),
        TimeSpan.FromSeconds(30),
    ];

    /// <summary>
    /// Decides how long to wait before restarting after an unexpected exit, given the UTC timestamps
    /// of earlier restarts. Returns <c>null</c> once <see cref="MaxRestartsInWindow"/> restarts have
    /// already occurred within <see cref="CrashWindow"/>. Pure.
    /// </summary>
    public static TimeSpan? NextRestartDelay(IReadOnlyList<DateTimeOffset> previousRestartsUtc, DateTimeOffset nowUtc)
    {
        var cutoff = nowUtc - CrashWindow;
        var recent = 0;
        foreach (var stamp in previousRestartsUtc)
        {
            if (stamp >= cutoff && stamp <= nowUtc + TimeSpan.FromMinutes(1)) recent++;
        }
        if (recent >= MaxRestartsInWindow) return null;
        return s_backoffs[Math.Min(recent, s_backoffs.Length - 1)];
    }

    /// <summary>Starts the watchdog sibling for the current host process.</summary>
    public static HostWatchdogHandle? Start(string executablePath, string stateRoot)
    {
        var eventName = $"Local\\VantageHost.CleanExit.{Environment.ProcessId}.{Guid.NewGuid():N}";
        EventWaitHandle? cleanExit = null;
        Process? process = null;
        try
        {
            cleanExit = new EventWaitHandle(initialState: false, EventResetMode.ManualReset, eventName);
            var start = new ProcessStartInfo(executablePath)
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                WorkingDirectory = Path.GetDirectoryName(executablePath) ?? AppContext.BaseDirectory,
            };
            start.ArgumentList.Add(Flag);
            start.ArgumentList.Add(Environment.ProcessId.ToString(CultureInfo.InvariantCulture));
            start.ArgumentList.Add(eventName);
            start.ArgumentList.Add(stateRoot);
            process = Process.Start(start);
            if (process is null)
            {
                cleanExit.Dispose();
                return null;
            }
            return new HostWatchdogHandle(process, cleanExit);
        }
        catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or IOException or InvalidOperationException or UnauthorizedAccessException)
        {
            process?.Dispose();
            cleanExit?.Dispose();
            return null;
        }
    }

    /// <summary>Runs inside the <c>--watchdog</c> sibling process; returns its exit code.</summary>
    public static int Run(string hostPidText, string cleanExitEventName, string stateRoot)
    {
        if (!int.TryParse(hostPidText, NumberStyles.Integer, CultureInfo.InvariantCulture, out var hostPid)) return 1;
        EventWaitHandle? cleanExit = null;
        try
        {
            cleanExit = EventWaitHandle.OpenExisting(cleanExitEventName);
        }
        catch (Exception ex) when (ex is WaitHandleCannotBeOpenedException or UnauthorizedAccessException or IOException)
        {
            return 0; // Host already exited cleanly and closed the event.
        }

        using (cleanExit)
        {
            int exitCode;
            try
            {
                using var host = Process.GetProcessById(hostPid);
                using var hostEnded = new ProcessWaitHandle(host.SafeHandle);
                var signaled = WaitHandle.WaitAny([cleanExit, hostEnded]);
                if (signaled == 0) return 0; // Deliberate quit / update swap / shutdown.
                // Ensure ExitCode is readable even if the handle signaled a beat early.
                if (!host.WaitForExit(TimeSpan.FromSeconds(5))) return 0;
                if (cleanExit.WaitOne(0)) return 0;
                exitCode = host.ExitCode;
            }
            catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or System.ComponentModel.Win32Exception)
            {
                return 0; // Already exited before we opened it, or inaccessible.
            }

            if (exitCode == 0) return 0;

            var updatesDir = Path.Combine(stateRoot, "updates");
            if (File.Exists(UpdateInstaller.PendingFile(updatesDir)))
            {
                Log(stateRoot, $"host exited (0x{exitCode:X8}) while an update swap is pending; leaving recovery to the updater");
                return 0;
            }

            var now = DateTimeOffset.UtcNow;
            var historyFile = Path.Combine(stateRoot, "crash-restarts");
            var history = ReadHistory(historyFile, now);
            var delay = NextRestartDelay(history, now);
            if (delay is null)
            {
                Log(stateRoot, $"host exited unexpectedly (0x{exitCode:X8}), already restarted {MaxRestartsInWindow} times in the last {CrashWindow.TotalMinutes:0} minutes; staying stopped");
                return 0;
            }

            Log(stateRoot, $"host exited unexpectedly (0x{exitCode:X8}); restarting in {delay.Value.TotalSeconds:0} s");
            if (cleanExit.WaitOne(delay.Value)) return 0;
            if (File.Exists(UpdateInstaller.PendingFile(updatesDir))) return 0;

            history.Add(DateTimeOffset.UtcNow);
            WriteHistory(historyFile, history);

            var exe = Environment.ProcessPath;
            if (string.IsNullOrEmpty(exe) || !File.Exists(exe)) return 1;
            try
            {
                var start = new ProcessStartInfo(exe)
                {
                    UseShellExecute = false,
                    WorkingDirectory = Path.GetDirectoryName(exe) ?? AppContext.BaseDirectory,
                };
                start.ArgumentList.Add(StartAtLogin.BackgroundFlag);
                Process.Start(start)?.Dispose();
                Log(stateRoot, "restarted Casement Host in the background");
            }
            catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or IOException)
            {
                Log(stateRoot, $"couldn't restart Casement Host: {ex.Message}");
                return 1;
            }
            return 0;
        }
    }

    private static List<DateTimeOffset> ReadHistory(string path, DateTimeOffset nowUtc)
    {
        var result = new List<DateTimeOffset>();
        try
        {
            if (!File.Exists(path)) return result;
            var cutoff = nowUtc - CrashWindow;
            foreach (var line in File.ReadLines(path))
            {
                if (DateTimeOffset.TryParse(line.Trim(), CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var stamp)
                    && stamp >= cutoff && stamp <= nowUtc + TimeSpan.FromMinutes(1))
                {
                    result.Add(stamp);
                }
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
        }
        return result;
    }

    private static void WriteHistory(string path, List<DateTimeOffset> history)
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            File.WriteAllLines(path, history.Select(t => t.ToString("O", CultureInfo.InvariantCulture)));
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
        }
    }

    private static void Log(string stateRoot, string line)
    {
        try
        {
            var logs = Path.Combine(stateRoot, "logs");
            Directory.CreateDirectory(logs);
            File.AppendAllText(Path.Combine(logs, "watchdog.log"),
                               $"{DateTimeOffset.Now:yyyy-MM-dd HH:mm:ss} {line}{Environment.NewLine}");
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
        }
    }

    private sealed class ProcessWaitHandle : WaitHandle
    {
        public ProcessWaitHandle(SafeProcessHandle handle) =>
            SafeWaitHandle = new SafeWaitHandle(handle.DangerousGetHandle(), ownsHandle: false);
    }
}

/// <summary>The running host's handle to its <see cref="HostWatchdog"/> sibling.</summary>
[SupportedOSPlatform("windows")]
public sealed class HostWatchdogHandle : IDisposable
{
    private readonly Process _process;
    private readonly EventWaitHandle _cleanExit;
    private int _stopped;

    internal HostWatchdogHandle(Process process, EventWaitHandle cleanExit)
    {
        _process = process;
        _cleanExit = cleanExit;
    }

    /// <summary>
    /// Tells the watchdog this exit is intentional and waits briefly for it to quit so no file in
    /// the install folder stays open during an update swap.
    /// </summary>
    public void StopForCleanExit()
    {
        if (Interlocked.Exchange(ref _stopped, 1) != 0) return;
        try { _cleanExit.Set(); }
        catch (ObjectDisposedException) { }
        try
        {
            if (!_process.WaitForExit(TimeSpan.FromSeconds(2))) _process.Kill();
        }
        catch (Exception ex) when (ex is InvalidOperationException or System.ComponentModel.Win32Exception)
        {
        }
        _process.Dispose();
        _cleanExit.Dispose();
    }

    /// <inheritdoc />
    public void Dispose() => StopForCleanExit();
}
