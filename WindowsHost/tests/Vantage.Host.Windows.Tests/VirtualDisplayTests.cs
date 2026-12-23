using System.Drawing;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Time.Testing;
using Vantage.Host.Windows.Capture.VirtualDisplay;
using Vantage.Protocol.Host;
using Vantage.Protocol.Messages;

namespace Vantage.Host.Windows.Tests;

public class VirtualDisplayTests
{
    private static Viewport View(double width, double height, double scale) => new() { WidthPoints = width, HeightPoints = height, Scale = scale };

    [Theory]
    // 11" iPad Pro landscape: its own pixels, edge to edge, at 2x as Remote Desktop gives it.
    [InlineData(1210, 834, 2, 2420, 1668, 200)]
    // 13" iPad Pro landscape.
    [InlineData(1376, 1032, 2, 2752, 2064, 200)]
    // iPad portrait: a portrait display, no bars either.
    [InlineData(834, 1210, 2, 1668, 2420, 200)]
    // iPhone portrait: 3x would leave 402 points across; 150% is the most that keeps 720.
    [InlineData(402, 874, 3, 1206, 2622, 150)]
    // A Mac window bigger than 5120 px across: shrunk together, and the scale keeps its room.
    [InlineData(3008, 1692, 2, 5120, 2880, 175)]
    // A small window at 1x: grown to 720 across the short side.
    [InlineData(640, 360, 1, 1280, 720, 100)]
    // Odd pixels round to even.
    [InlineData(1210.5, 834.5, 1, 1210, 834, 100)]
    public void TakesTheViewportsOwnPixels(double width, double height, double scale, int wantWidth, int wantHeight, int wantPercent)
    {
        var spec = VirtualDisplayPlan.For(View(width, height, scale))!.Value;
        Assert.Equal((wantWidth, wantHeight, wantPercent), (spec.Width, spec.Height, spec.ScalePercent));
        Assert.Equal(120, spec.RefreshRate);
        Assert.Equal(VirtualDisplayPlan.MonitorIdFor(spec.Width, spec.Height, 120), spec.MonitorId);
    }

    [Fact]
    public void TheSameShapeIsTheSameMonitor()
    {
        Assert.Equal(VirtualDisplayPlan.MonitorIdFor(2420, 1668, 120), VirtualDisplayPlan.MonitorIdFor(2420, 1668, 120));
        Assert.NotEqual(VirtualDisplayPlan.MonitorIdFor(2420, 1668, 120), VirtualDisplayPlan.MonitorIdFor(1668, 2420, 120));
        Assert.Equal(60, VirtualDisplayPlan.For(View(1210, 834, 2), refreshRate: 60)!.Value.RefreshRate);
        Assert.Null(VirtualDisplayPlan.For(View(0, 834, 2)));
        Assert.Null(VirtualDisplayPlan.For(View(double.NaN, 834, 2)));
    }

    [Fact]
    public void ControlCallsMatchTheDriversHeader()
    {
        // CTL_CODE(FILE_DEVICE_UNKNOWN, fn, METHOD_BUFFERED, FILE_ANY_ACCESS) from sudovda-ioctl.h.
        Assert.Equal(0x222000u, VirtualDisplayProtocol.Add);
        Assert.Equal(0x222004u, VirtualDisplayProtocol.Remove);
        Assert.Equal(0x222008u, VirtualDisplayProtocol.SetRenderAdapter);
        Assert.Equal(0x22200Cu, VirtualDisplayProtocol.GetWatchdog);
        Assert.Equal(0x222220u, VirtualDisplayProtocol.Ping);
        Assert.Equal(0x2223FCu, VirtualDisplayProtocol.GetProtocolVersion);

        Assert.Equal(new byte[] { 0x01, 0x00, 0x00, 0x80, 0x02, 0x00, 0x00, 0x00 },
                     VirtualDisplayProtocol.EncodeRenderAdapter(0x0000_0002_8000_0001));

        var id = new Guid("01020304-0506-0708-090a-0b0c0d0e0f10");
        var bytes = VirtualDisplayProtocol.EncodeAdd(new VirtualDisplaySpec(2420, 1668, 120, 200, id), "Casement", "2420x1668");
        Assert.Equal(56, bytes.Length);
        Assert.Equal(new byte[] { 0x74, 0x09, 0, 0, 0x84, 0x06, 0, 0, 120, 0, 0, 0 }, bytes[..12]);
        // GUID as Windows lays it out: Data1-3 little-endian, then Data4.
        Assert.Equal(new byte[] { 4, 3, 2, 1, 6, 5, 8, 7, 9, 10, 11, 12, 13, 14, 15, 16 }, bytes[12..28]);
        Assert.Equal("Casement\0\0\0\0\0\0"u8.ToArray(), bytes[28..42]);
        Assert.Equal("2420x1668\0\0\0\0\0"u8.ToArray(), bytes[42..56]);
        // A name longer than the field keeps its terminating NUL.
        Assert.Equal(0, VirtualDisplayProtocol.EncodeAdd(new VirtualDisplaySpec(2, 2, 60, 100, id), "ABCDEFGHIJKLMNOP", "x")[41]);

        Assert.Equal(new VirtualDisplayTarget(0x0000_0002_8000_0001, 0x1104),
                     VirtualDisplayProtocol.DecodeAddOut([0x01, 0, 0, 0x80, 0x02, 0, 0, 0, 0x04, 0x11, 0, 0]));
        Assert.Null(VirtualDisplayProtocol.DecodeAddOut(new byte[11]));
        Assert.True(VirtualDisplayProtocol.Speaks(VirtualDisplayProtocol.DecodeVersion([0, 2, 1, 1])!.Value));
        Assert.False(VirtualDisplayProtocol.Speaks(VirtualDisplayProtocol.DecodeVersion([0, 1, 9, 0])!.Value));
    }

    private static readonly DisplayInfo s_monitor = new()
    {
        Id = 1, Name = "PG32UCDM", PixelWidth = 3840, PixelHeight = 2160, PointWidth = 2560, PointHeight = 1440, Scale = 1.5,
        OriginX = 0, OriginY = 0, IsMain = true, IsBuiltIn = false, IsVirtual = false, RefreshRate = 240,
    };

    [Fact]
    public void AVirtualDisplayIsAddedShownAndRemovedAndTheModesAreLeftAlone()
    {
        var (fitter, driver, topology, modes, time) = Make();
        var device = Guid.NewGuid();
        Assert.Equal(DisplayFitResult.Changed, fitter.Fit(device, s_monitor, View(1210, 834, 2)));
        var active = s_monitor with { Id = 7, PixelWidth = 2420, PixelHeight = 1668, IsVirtual = true };
        Assert.Equal(DisplayFitResult.Unchanged, fitter.Fit(device, active, View(1210, 834, 2)));
        Assert.Equal(["add 2420x1668"], driver.Calls);
        Assert.Equal(["show \\\\.\\DISPLAY7 2420x1668 @ 120 Hz at 200%"], topology.Calls);
        Assert.DoesNotContain(modes.Calls, c => c.StartsWith("fit", StringComparison.Ordinal));
        Assert.True(VirtualDisplayFitter.IsOurs(driver.Targets[0]));

        // The watchdog hears from the host every second while the display is up.
        time.Advance(TimeSpan.FromSeconds(3.5));
        Assert.Equal(3, driver.Pings);

        // Rotation: the new display is made main before the old one goes.
        Assert.Equal(DisplayFitResult.Changed, fitter.Fit(device, s_monitor, View(834, 1210, 2)));
        Assert.Equal(["add 2420x1668", "add 1668x2420", "remove 2420x1668"], driver.Calls);
        Assert.False(VirtualDisplayFitter.IsOurs(driver.Targets[0]));

        // Another device streams what's there.
        Assert.Equal(DisplayFitResult.Busy, fitter.Fit(Guid.NewGuid(), s_monitor, View(1376, 1032, 2)));

        Assert.True(fitter.Restore(device));
        Assert.Equal("remove 1668x2420", driver.Calls[^1]);
        time.Advance(TimeSpan.FromSeconds(5));
        Assert.Equal(3, driver.Pings); // none once it's gone
        Assert.False(fitter.Restore(device));
    }

    [Fact]
    public void WindowPlacementScalesFromNegativeMonitorOriginsAndFitsTheWorkArea()
    {
        var work = new Rectangle(0, 0, 2420, 1572);
        var origin = new Point(-3840, -240);
        Assert.Equal(new Rectangle(200, 100, 1600, 1200),
            VirtualDisplayWindowMover.Fit(new Rectangle(-3690, -165, 1200, 900), origin, work, 2.0 / 1.5));
        Assert.Equal(work, VirtualDisplayWindowMover.Fit(new Rectangle(-3850, -280, 3840, 2160), origin, work, 1));
        Assert.Equal(new Rectangle(1620, 972, 800, 600),
            VirtualDisplayWindowMover.Fit(new Rectangle(-850, 1200, 800, 600), origin, work, 1));
    }

    [Fact]
    public void SlowSetupAndRotationKeepTheDriverAlive()
    {
        var (fitter, driver, topology, _, time) = Make();
        var owner = Guid.NewGuid();
        topology.OnShow = () => time.Advance(TimeSpan.FromSeconds(4));
        fitter.Fit(owner, s_monitor, View(1210, 834, 2));
        Assert.Equal(4, driver.Pings);
        Assert.Equal(7u, fitter.VirtualSource(owner));
        Assert.Null(fitter.VirtualSource(Guid.NewGuid()));
        fitter.Fit(owner, s_monitor, View(834, 1210, 2));
        Assert.Equal(8, driver.Pings);
        fitter.Dispose();
    }

    [Fact]
    public void ExclusiveRotationKeepsOneSnapshotAndRetriesAfterUnlock()
    {
        var (fitter, driver, topology, _, time) = Make(exclusive: true);
        var owner = Guid.NewGuid();
        topology.LayoutEvents = driver.Calls;
        fitter.Fit(owner, s_monitor, View(1210, 834, 2));
        fitter.Fit(owner, s_monitor, View(834, 1210, 2));
        topology.AccessDenied = true;
        fitter.Restore(owner);
        Assert.Equal(["snapshot", "add 2420x1668", "only", "add 1668x2420", "only", "remove 2420x1668",
                      "restore", "remove 1668x2420", "restore"], driver.Calls);
        topology.AccessDenied = false;
        time.Advance(TimeSpan.FromSeconds(6));
        Assert.Equal(3, driver.Calls.Count(c => c == "restore"));

        // A reconnect immediately after unlocking beats the scheduled retry.
        fitter.Fit(owner, s_monitor, View(1210, 834, 2));
        topology.AccessDenied = true;
        fitter.Restore(owner);
        topology.AccessDenied = false;
        driver.Calls.Clear();
        Assert.Equal(DisplayFitResult.Changed, fitter.Fit(owner, s_monitor, View(1210, 834, 2)));
        Assert.Equal(["restore", "snapshot", "add 2420x1668", "only"], driver.Calls);

        // A displaced monitor and an unverified restore must not seed a replacement layout.
        topology.NeverAppears = true;
        topology.RefuseRestore = true;
        var before = driver.Calls.Count;
        Assert.Equal(DisplayFitResult.Failed, fitter.Fit(owner, s_monitor, View(1210, 834, 2)));
        Assert.Equal(["restore", "remove 2420x1668", "restore"], driver.Calls.Skip(before));
        time.Advance(TimeSpan.FromMilliseconds(300));
        Assert.Equal(["restore"], driver.Calls.Skip(before + 3));
        time.Advance(TimeSpan.FromMilliseconds(300));
        time.Advance(TimeSpan.FromSeconds(5));
        Assert.Equal(["restore", "restore"], driver.Calls.Skip(before + 3));
        fitter.Dispose();
    }

    [Fact]
    public void WithoutADriverOrWhenItFailsTheMonitorsModesFit()
    {
        var device = Guid.NewGuid();
        var (none, _, _, noneModes, _) = Make(installed: false);
        Assert.Equal(DisplayFitResult.Changed, none.Fit(device, s_monitor, View(1210, 834, 2)));
        Assert.Equal(["fit 1210x834"], noneModes.Calls);

        var (refused, driver, _, refusedModes, _) = Make();
        driver.Refuse = true;
        Assert.Equal(DisplayFitResult.Changed, refused.Fit(device, s_monitor, View(1210, 834, 2)));
        Assert.Equal(["fit 1210x834"], refusedModes.Calls);

        // A display Windows never turns on is removed again, and the modes fit.
        var (dark, darkDriver, darkTopology, darkModes, _) = Make();
        darkTopology.NeverAppears = true;
        Assert.Equal(DisplayFitResult.Changed, dark.Fit(device, s_monitor, View(1210, 834, 2)));
        Assert.Equal(["add 2420x1668", "remove 2420x1668"], darkDriver.Calls);
        Assert.Equal(["fit 1210x834"], darkModes.Calls);

        // Switched off in Settings: nothing at all.
        var (off, offDriver, _, offModes, _) = Make(enabled: false);
        Assert.Equal(DisplayFitResult.Unchanged, off.Fit(device, s_monitor, View(1210, 834, 2)));
        Assert.Empty(offDriver.Calls);
        Assert.Empty(offModes.Calls);
    }

    [Fact]
    public void ADriverThatStopsAnsweringLetsTheDisplayGo()
    {
        var (fitter, driver, _, _, time) = Make();
        var device = Guid.NewGuid();
        fitter.Fit(device, s_monitor, View(1210, 834, 2));
        driver.Gone = true;
        time.Advance(TimeSpan.FromSeconds(1));
        Assert.False(VirtualDisplayFitter.IsOurs(driver.Targets[0]));
        // The next device isn't told it's busy, and the driver is looked for again.
        driver.Gone = false;
        Assert.Equal(DisplayFitResult.Changed, fitter.Fit(Guid.NewGuid(), s_monitor, View(1210, 834, 2)));
    }

    [Fact]
    public void PreferredRenderAdapterIsSentWhenOpeningTheDriver()
    {
        const long luid = 0x0000_0001_0001_4321;
        var (fitter, driver, _, _, _) = Make(preferredAdapterLuid: luid);
        Assert.Equal(DisplayFitResult.Changed, fitter.Fit(Guid.NewGuid(), s_monitor, View(1210, 834, 2)));
        Assert.Equal(luid, driver.RenderAdapterLuid);
    }

    private static (VirtualDisplayFitter Fitter, FakeDriver Driver, FakeTopology Topology, RecordingModes Modes, FakeTimeProvider Time) Make(
        bool installed = true, bool enabled = true, long? preferredAdapterLuid = null, bool exclusive = false)
    {
        var time = new FakeTimeProvider();
        var driver = new FakeDriver();
        var topology = new FakeTopology(time);
        var modes = new RecordingModes();
        var fitter = new VirtualDisplayFitter(modes, () => enabled, () => installed ? driver : null, topology, time, NullLoggerFactory.Instance,
                                              preferredAdapterLuid is { } luid ? () => luid : null, () => exclusive);
        return (fitter, driver, topology, modes, time);
    }

    private sealed class FakeDriver : IVirtualDisplayDriver
    {
        private static uint s_nextTarget = 0x1100;
        public readonly List<string> Calls = [];
        public readonly List<VirtualDisplayTarget> Targets = [];
        public bool Refuse, Gone;
        public int Pings;
        public long? RenderAdapterLuid;

        public string Name => "fake";

        public bool SetRenderAdapter(long adapterLuid)
        {
            RenderAdapterLuid = adapterLuid;
            return true;
        }

        public VirtualDisplayTarget Add(VirtualDisplaySpec spec)
        {
            if (Refuse) throw new InvalidOperationException("refused");
            Calls.Add($"add {spec.Width}x{spec.Height}");
            var target = new VirtualDisplayTarget(42, Interlocked.Increment(ref s_nextTarget));
            Targets.Add(target);
            return target;
        }

        public bool Remove(Guid monitorId)
        {
            var shape = Calls.Where(c => c.StartsWith("add ", StringComparison.Ordinal)).Select(c => c[4..])
                             .First(s => VirtualDisplayPlan.MonitorIdFor(int.Parse(s.Split('x')[0]), int.Parse(s.Split('x')[1]), 120) == monitorId);
            Calls.Add($"remove {shape}");
            return true;
        }

        public bool Ping()
        {
            if (Gone) return false;
            Pings++;
            return true;
        }

        public void Dispose() { }
    }

    private sealed class FakeTopology(FakeTimeProvider time) : IVirtualDisplayTopology, IDisplayLayout
    {
        public readonly List<string> Calls = [];
        public bool NeverAppears, RefuseRestore;
        public Action? OnShow;
        public List<string>? LayoutEvents;
        public bool AccessDenied { get; set; }

        public IDisplayLayout Snapshot()
        {
            LayoutEvents?.Add("snapshot");
            return this;
        }

        public bool ShowOnly(VirtualDisplayTarget target)
        {
            LayoutEvents?.Add("only");
            return true;
        }

        public bool Restore(bool afterRemoval)
        {
            LayoutEvents?.Add("restore");
            return !AccessDenied && !RefuseRestore;
        }

        public string? FindSource(VirtualDisplayTarget target)
        {
            if (!NeverAppears) return @"\\.\DISPLAY7";
            time.Advance(TimeSpan.FromSeconds(1));
            return null;
        }

        public bool Show(string gdiName, VirtualDisplayTarget target, VirtualDisplaySpec spec, IDisplayLayout? layout)
        {
            layout?.ShowOnly(target);
            OnShow?.Invoke();
            Calls.Add($"show {gdiName} {spec}");
            return true;
        }
    }

    private sealed class RecordingModes : IDisplayFitter
    {
        public readonly List<string> Calls = [];
        public bool IsEnabled => true;

        public DisplayFitResult Fit(Guid owner, DisplayInfo display, Viewport viewport)
        {
            Calls.Add($"fit {viewport.WidthPoints}x{viewport.HeightPoints}");
            return DisplayFitResult.Changed;
        }

        public bool Restore(Guid owner) => false;

        public void RestoreAll() { }
    }
}
