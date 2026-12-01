using Vantage.Host.Windows.Capture;

namespace Vantage.Host.Windows.Tests;

public class DisplayModesTests
{
    /// <summary>A 4K monitor's modes at 60 Hz (no 3440×1440: that's an ultrawide's).</summary>
    private static readonly DisplayMode[] s_fourK =
    [
        new(3840, 2160, 60), new(2560, 1600, 60), new(2560, 1440, 60), new(1920, 1200, 60), new(1920, 1080, 60),
        new(1680, 1050, 60), new(1600, 900, 60), new(1280, 1024, 60), new(1280, 800, 60), new(1280, 720, 60), new(1024, 768, 60),
    ];

    private static readonly DisplayMode s_native = new(3840, 2160, 60);

    [Theory]
    // 13" iPad Pro landscape: 4:3 wants 2752×2064, and this list has no 4:3 with room, so 2560×1600 (16:10).
    [InlineData(1376, 1032, 2, 2560, 1600)]
    // 11" iPad Pro landscape (1.45): the same.
    [InlineData(1210, 834, 2, 2560, 1600)]
    // iPad portrait: no landscape mode covers more of it than 16:9 does by enough to be worth it.
    [InlineData(1032, 1376, 2, 3840, 2160)]
    // iPhone 16 Pro landscape (2.17): every candidate is 16:9 or squarer, so the current mode stays.
    [InlineData(874, 402, 3, 3840, 2160)]
    // iPhone portrait: nothing gains 5%.
    [InlineData(402, 874, 3, 3840, 2160)]
    // Vision Pro's default 16:9 window: already the monitor's shape.
    [InlineData(1280, 720, 2, 3840, 2160)]
    // A 4:3 Vision Pro window: 1280×1024 is nearest in shape (the scale then gives it the room).
    [InlineData(1024, 768, 2, 1280, 1024)]
    // A 16:10 Mac window, 1440×900 points at 2x: exactly 2560×1600's shape.
    [InlineData(1440, 900, 2, 2560, 1600)]
    // A 16:9 Mac window within 1% of the monitor: no switch.
    [InlineData(1920, 1081, 2, 3840, 2160)]
    // A small 4:3 window at 1x: never below 1280×720, so 1024×768 is out; 1280×1024 is the nearest shape.
    [InlineData(800, 600, 1, 1280, 1024)]
    public void ChoosesTheModeThatFitsTheViewport(double width, double height, double deviceScale, int wantWidth, int wantHeight)
    {
        var chosen = DisplayModes.Choose(s_fourK, s_native, width, height, deviceScale);
        Assert.Equal((wantWidth, wantHeight), (chosen.Width, chosen.Height));
    }

    [Theory]
    // A 4:3 mode on a 13" iPad: the desktop comes out the iPad's own 1376×1032 points, near enough.
    [InlineData(2048, 1536, 1376, 1032, 150)]
    // 16:10 on an 11" iPad: 2x, as Remote Desktop gives it.
    [InlineData(2560, 1600, 1210, 834, 200)]
    // 4K on a phone: as large as still leaves a usable desktop (720 points down), not the 500% its size asks for.
    [InlineData(3840, 2160, 874, 402, 300)]
    // A window bigger than the mode: never below 100%.
    [InlineData(1920, 1080, 2560, 1440, 100)]
    public void ChoosesTheScaleThatGivesTheDeviceItsOwnRoom(int modeWidth, int modeHeight, double width, double height, int want)
    {
        Assert.Equal(want, DisplayScales.Choose(modeWidth, modeHeight, width, height));
    }

    [Fact]
    public void NeverLargerThanTheNativeModeAndKeepsTheCurrentOneWhenNothingFits()
    {
        // A 1080p monitor and a 13" iPad: 1680×1050 is the closest shape with the iPad's room.
        DisplayMode[] fullHd = [new(1920, 1080, 60), new(1680, 1050, 60), new(1280, 1024, 60), new(1280, 720, 60)];
        Assert.Equal(fullHd[1], DisplayModes.Choose(fullHd, fullHd[0], 1376, 1032, 2));
        // A window wider than any mode has: nothing has room, so the mode stays.
        Assert.Equal(fullHd[0], DisplayModes.Choose(fullHd, fullHd[0], 2000, 1500, 2));
        // A user running below native: still bounded by the panel's largest mode, never above it.
        var chosen = DisplayModes.Choose(s_fourK, new DisplayMode(1920, 1080, 60), 1376, 1032, 2);
        Assert.Equal((2560, 1600), (chosen.Width, chosen.Height));
        // Nonsense in, current mode out.
        Assert.Equal(s_native, DisplayModes.Choose(s_fourK, s_native, 0, 1032, 2));
        Assert.Equal(s_native, DisplayModes.Choose([], s_native, 1376, 1032, 2));
    }

    [Fact]
    public void AModeOfTheViewportsExactShapeWinsAtItsOwnRefreshRate()
    {
        // A 4K 240 Hz monitor with custom resolutions of the 11" iPad's shape (1.451), offered at 60 Hz only.
        RawDisplayMode[] raw =
        [
            new(3840, 2160, 32, 240), new(3840, 2160, 32, 60), new(2560, 1600, 32, 240), new(2048, 1536, 32, 240),
            new(2420, 1668, 32, 60), new(2320, 1600, 32, 60),
        ];
        var native = new DisplayMode(3840, 2160, 240);
        var modes = DisplayModes.Distinct(raw, native);
        var chosen = DisplayModes.Choose(modes, native, 1210, 834, 2);
        Assert.Equal(new DisplayMode(2420, 1668, 60), chosen);
        Assert.Equal(200, DisplayScales.Choose(chosen.Width, chosen.Height, 1210, 834));
        // Without the exact one, the near one (0.06% off) beats 4:3.
        Assert.Equal(new DisplayMode(2320, 1600, 60), DisplayModes.Choose([.. modes.Where(m => m.Width != 2420)], native, 1210, 834, 2));
        // A virtual display listing its own size first, with larger scaled copies: its own mode stays.
        DisplayMode[] virtualModes = [new(3630, 2502, 120), new(3025, 2085, 120), new(2420, 1668, 120), new(1920, 1080, 120)];
        Assert.Equal(virtualModes[2], DisplayModes.Choose(virtualModes, virtualModes[2], 1210, 834, 2));
    }

    [Fact]
    public void APortraitDisplayKeepsAUsableDesktopTurnedRound()
    {
        // iPad portrait, its own pixels: 2x leaves 834 × 1210 points.
        Assert.Equal(200, DisplayScales.Choose(1668, 2420, 834, 1210));
        // iPhone portrait: 175% would leave 689 points across, so 150%.
        Assert.Equal(150, DisplayScales.Choose(1206, 2622, 402, 874));
    }

    [Fact]
    public void ModesAreThirtyTwoBitProgressiveOnePerSizeAtTheCurrentRefreshRate()
    {
        var current = new DisplayMode(3840, 2160, 60);
        RawDisplayMode[] raw =
        [
            new(3840, 2160, 32, 60), new(3840, 2160, 32, 144), new(3840, 2160, 32, 30),
            new(2560, 1600, 32, 120), new(2560, 1600, 32, 144), // no 60 Hz: the highest
            new(1920, 1080, 16, 60), new(1920, 1080, 32, 60, Interlaced: true), new(1920, 1080, 32, 59),
            new(1280, 720, 8, 60),
        ];
        var modes = DisplayModes.Distinct(raw, current);
        Assert.Equal(new DisplayMode[] { new(3840, 2160, 60), new(2560, 1600, 144), new(1920, 1080, 59) }, modes);
    }

    [Fact]
    public void CoverageIsTheFractionOfTheViewportFilled()
    {
        Assert.Equal(1, DisplayModes.Coverage(16 / 9.0, 16 / 9.0), 6);
        Assert.Equal(0.75, DisplayModes.Coverage(16 / 9.0, 4 / 3.0), 6);
        Assert.Equal(0.75, DisplayModes.Coverage(4 / 3.0, 16 / 9.0), 6);
        Assert.Equal(0, DisplayModes.Coverage(0, 1));
    }
}
