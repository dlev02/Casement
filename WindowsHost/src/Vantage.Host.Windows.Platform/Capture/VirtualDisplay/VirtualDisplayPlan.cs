using System.Security.Cryptography;
using System.Text;
using Vantage.Protocol.Messages;

namespace Vantage.Host.Windows.Capture.VirtualDisplay;

/// <summary>
/// What to ask the virtual display driver for: the device's own pixels, a refresh rate, the
/// Windows scale that gives the desktop about the device's own room, and a monitor id that is the
/// same every time the same shape is asked for (so Windows keeps one set of settings per shape
/// rather than a new monitor per connection).
/// </summary>
/// <param name="Width">Pixels across (even).</param>
/// <param name="Height">Pixels down (even).</param>
/// <param name="RefreshRate">Hz.</param>
/// <param name="ScalePercent">One of <see cref="DisplayScales.Steps"/>.</param>
/// <param name="MonitorId">The driver's monitor GUID (and, through it, the monitor's EDID serial).</param>
public readonly record struct VirtualDisplaySpec(int Width, int Height, int RefreshRate, int ScalePercent, Guid MonitorId)
{
    /// <inheritdoc />
    public override string ToString() => $"{Width}x{Height} @ {RefreshRate} Hz at {ScalePercent}%";
}

/// <summary>
/// The pure rule for a virtual display's shape (tested in <c>VirtualDisplayTests</c>). Unlike a
/// monitor's mode list, a virtual display can be any size, so it takes the viewport exactly: the
/// picture fills the device edge to edge, as Remote Desktop's own session does.
/// <list type="bullet">
/// <item>Pixels are the viewport's points × the device's scale, each side rounded to an even
/// number (H.264 and HEVC 4:2:0 want even sizes); an 11" iPad Pro's 1210 × 834 at 2× is 2420 × 1668.</item>
/// <item>The long side is held to <see cref="MaximumLongSide"/> (the Mac host's 5120 px), shrinking
/// both sides together, and the short side never goes under <see cref="MinimumShortSide"/>.</item>
/// <item>The scale comes from <see cref="DisplayScales.Choose"/>, so the desktop has about the
/// device's own points without dropping under Windows' 1024 × 720 points.</item>
/// <item>120 Hz unless the device asks for less, so a ProMotion device keeps its 120 fps stream.</item>
/// </list>
/// </summary>
public static class VirtualDisplayPlan
{
    /// <summary>The largest side ever asked for, in pixels (the Mac host's limit at 2×).</summary>
    public const int MaximumLongSide = 5120;

    /// <summary>The smallest side ever asked for, in pixels: below it Windows' own UI stops fitting at 100%.</summary>
    public const int MinimumShortSide = 720;

    /// <summary>The refresh rate when the device doesn't say: the stream's own ceiling.</summary>
    public const int DefaultRefreshRate = 120;

    /// <summary>The name the driver gives the monitor (EDID, 13 characters at most).</summary>
    public const string MonitorName = "Casement";

    /// <summary>What Casement Host calls it in Settings and in what it tells devices.</summary>
    public const string DisplayName = "Casement Virtual";

    /// <summary>The shape for <paramref name="viewport"/>, or null for a viewport that makes no sense.</summary>
    /// <param name="viewport">The device's viewport in points and its pixels per point.</param>
    /// <param name="refreshRate">The device's frame rate, when it said; 0 for <see cref="DefaultRefreshRate"/>.</param>
    public static VirtualDisplaySpec? For(Viewport viewport, int refreshRate = 0)
    {
        if (!(viewport.WidthPoints > 0) || !(viewport.HeightPoints > 0)) return null;
        var density = viewport.Scale > 0 ? viewport.Scale : 1;
        var width = viewport.WidthPoints * density;
        var height = viewport.HeightPoints * density;

        var shrink = Math.Min(1, MaximumLongSide / Math.Max(width, height));
        width *= shrink;
        height *= shrink;
        var grow = Math.Max(1, MinimumShortSide / Math.Min(width, height));
        width *= grow;
        height *= grow;

        var pixelWidth = Even(width);
        var pixelHeight = Even(height);
        // Against the device's own points, so a shrunk display gets a smaller scale and keeps the room.
        var percent = DisplayScales.Choose(pixelWidth, pixelHeight, viewport.WidthPoints, viewport.HeightPoints);
        var hz = refreshRate is > 0 and <= 60 ? 60 : DefaultRefreshRate;
        return new VirtualDisplaySpec(pixelWidth, pixelHeight, hz, percent, MonitorIdFor(pixelWidth, pixelHeight, hz));
    }

    /// <summary>The same GUID for the same shape and rate, on every PC and every run.</summary>
    public static Guid MonitorIdFor(int width, int height, int refreshRate)
    {
        var hash = SHA256.HashData(Encoding.ASCII.GetBytes(FormattableString.Invariant($"casement-virtual-display {width}x{height}@{refreshRate}")));
        var bytes = hash.AsSpan(0, 16).ToArray();
        bytes[7] = (byte)((bytes[7] & 0x0F) | 0x50); // version 5 (name-based)
        bytes[8] = (byte)((bytes[8] & 0x3F) | 0x80); // RFC 4122 variant
        return new Guid(bytes);
    }

    /// <summary>The EDID serial the driver is given (13 characters at most): the shape.</summary>
    public static string SerialFor(VirtualDisplaySpec spec) =>
        FormattableString.Invariant($"{spec.Width}x{spec.Height}") is { Length: <= 13 } serial ? serial : "Casement";

    private static int Even(double value) => Math.Max(2, (int)Math.Round(value / 2, MidpointRounding.AwayFromZero) * 2);
}
