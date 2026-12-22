using System.Diagnostics;
using Vantage.Host.Windows.Audio;

namespace Vantage.Host.Windows.Tests;

public class LiveMicTests
{
    [Fact]
    public void OnlyAnUnambiguousCableReportsCaptureAndBriefReopensStayLive()
    {
        const string render = "CABLE Input (VB-Audio Virtual Cable)";
        const string capture = "CABLE Output (VB-Audio Virtual Cable)";
        Assert.Equal("mic", LiveMicMonitor.Pair(render, [("speakers", render), ("mic", capture)]));
        Assert.Null(LiveMicMonitor.Pair(render, [("speakers", render)]));
        Assert.Null(LiveMicMonitor.Pair(render, [("a", capture), ("b", capture)]));
        Assert.Null(LiveMicMonitor.Pair("Speakers (USB)", [("a", "Microphone (USB)")]));
        Assert.Equal("steam", LiveMicMonitor.Pair("Speakers (Steam Streaming Microphone)",
                                                  [("steam", "Microphone (Steam Streaming Microphone)")]));

        var monitor = new LiveMicMonitor("render");
        Assert.Null(monitor.Listening);
        Assert.True(monitor.Observe(true, 0));
        Assert.False(monitor.Observe(true, 10));
        Assert.False(monitor.Observe(false, 20));
        Assert.False(monitor.Observe(true, 400));
        Assert.False(monitor.Observe(false, 500));
        Assert.False(monitor.Observe(false, 999));
        Assert.True(monitor.Listening);
        Assert.True(monitor.Observe(false, 1000));
        Assert.False(monitor.Listening);
        Assert.False(monitor.Observe(false, 1500));
        Assert.True(monitor.Observe(true, 1600));
        Assert.True(monitor.Observe(null, 1700));
        Assert.Null(monitor.Listening);
    }

    [Fact]
    public void AFullStalledRingDropsStaleAudioThenAcceptsFreshPackets()
    {
        var ring = new WasapiLiveMicOutput.LiveMicRingBuffer(5, 4, 500);
        ring.SetActive(true);
        ring.Push([1, 1, 1, 1], 1);
        ring.Push([1], Stopwatch.Frequency);
        float[] output = [1, 1, 1, 1];
        ring.Render(output, 2, Stopwatch.Frequency);
        Assert.Equal([0f, 0f, 0f, 0f], output);
        ring.Push([-.5f], Stopwatch.Frequency + 1);
        ring.Render(output, 2, Stopwatch.Frequency + 2);
        Assert.Equal([-.5f, -.5f, 0f, 0f], output);
        Assert.Equal(5, ring.Dropped);
        Assert.Equal(5, ring.Written);
        Assert.Equal(1, ring.Underruns);
    }
}
