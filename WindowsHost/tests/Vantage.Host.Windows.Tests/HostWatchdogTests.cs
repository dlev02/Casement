using Vantage.Host.Windows.Startup;

namespace Vantage.Host.Windows.Tests;

public sealed class HostWatchdogTests
{
    [Fact]
    public void BackoffGrowsAndCapsAfterFiveCrashesInFiveMinutes()
    {
        var now = new DateTimeOffset(2026, 12, 7, 12, 0, 0, TimeSpan.Zero);
        Assert.Equal(TimeSpan.FromSeconds(2), HostWatchdog.NextRestartDelay([], now));
        Assert.Equal(TimeSpan.FromSeconds(5), HostWatchdog.NextRestartDelay([now.AddSeconds(-30)], now));
        Assert.Equal(TimeSpan.FromSeconds(10), HostWatchdog.NextRestartDelay([now.AddMinutes(-2), now.AddSeconds(-30)], now));
        Assert.Equal(TimeSpan.FromSeconds(30), HostWatchdog.NextRestartDelay(
            [now.AddMinutes(-4), now.AddMinutes(-3), now.AddMinutes(-2), now.AddMinutes(-1)], now));

        var saturated = Enumerable.Range(1, HostWatchdog.MaxRestartsInWindow)
            .Select(i => now.AddSeconds(-i * 20))
            .ToList();
        Assert.Null(HostWatchdog.NextRestartDelay(saturated, now));
    }

    [Fact]
    public void OldRestartsOutsideTheWindowDoNotBlockRecovery()
    {
        var now = new DateTimeOffset(2026, 12, 7, 12, 0, 0, TimeSpan.Zero);
        var stale = Enumerable.Range(1, 10)
            .Select(i => now - HostWatchdog.CrashWindow - TimeSpan.FromSeconds(i))
            .ToList();
        Assert.Equal(TimeSpan.FromSeconds(2), HostWatchdog.NextRestartDelay(stale, now));
    }
}
