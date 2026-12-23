using Vantage.Protocol.Messages;

namespace Vantage.Protocol.Host;

/// <summary>
/// Shared, privacy-safe formatting and repeat-suppression helpers for host diagnostics.
/// Persisted logs carry only error types/HRESULTs, fixed capability enums, and suppressed counts —
/// never raw exception messages, paths, window titles, client names, or coordinates.
/// </summary>
public static class DiagnosticLog
{
    /// <summary>Formats an exception as its type name and hex HRESULT without raw messages or paths.</summary>
    public static string SafeError(Exception error) =>
        $"{error.GetType().Name} (0x{unchecked((uint)error.HResult):X8})";

    /// <summary>
    /// Formats negotiated capabilities identically to Swift's <c>HostCapabilities.diagnosticSummary</c>,
    /// distinguishing omitted (<c>-</c>), explicitly disabled (<c>no</c>), and enabled (<c>yes</c>).
    /// </summary>
    public static string CapabilitiesSummary(HostCapabilities? capabilities, string sessionKind)
    {
        static string Flag(bool? value) => value switch
        {
            true => "yes",
            false => "no",
            null => "-",
        };
        var engines = capabilities?.DictationEngines is { } list
            ? (list.Count == 0 ? "none" : string.Join(",", list))
            : "-";
        return $"sessionKind={sessionKind} touch={Flag(capabilities?.Touch)} touchTimestamps={Flag(capabilities?.TouchTimestamps)} stylus={Flag(capabilities?.Stylus)} windowButtons={Flag(capabilities?.WindowButtons)} dictationEngines={engines} streamPause={Flag(capabilities?.StreamPause)}";
    }
}

/// <summary>
/// Per-subsystem repeat suppressor: emits the first failure immediately, suppresses identical
/// repeats until recovery or reason change, and allows at most one compact reminder per
/// <paramref name="reminderMs"/> (default 60 s) while a failure persists.
/// </summary>
public sealed class RepeatSuppressor(long reminderMs = 60_000)
{
    private string? _activeReason;
    private long _lastLoggedAt;
    private int _suppressedCount;

    public bool HasActiveFailure => _activeReason is not null;

    public bool ShouldLog(string reason, long nowTickMs, out int suppressedCount)
    {
        if (_activeReason != reason)
        {
            suppressedCount = _suppressedCount;
            _activeReason = reason;
            _lastLoggedAt = nowTickMs;
            _suppressedCount = 0;
            return true;
        }
        if (nowTickMs - _lastLoggedAt >= reminderMs)
        {
            suppressedCount = _suppressedCount;
            _lastLoggedAt = nowTickMs;
            _suppressedCount = 0;
            return true;
        }
        suppressedCount = 0;
        _suppressedCount++;
        return false;
    }

    public bool TryRecover(out string? reason, out int suppressedCount)
    {
        if (_activeReason is null)
        {
            reason = null;
            suppressedCount = 0;
            return false;
        }
        reason = _activeReason;
        suppressedCount = _suppressedCount;
        _activeReason = null;
        _lastLoggedAt = 0;
        _suppressedCount = 0;
        return true;
    }
}
