using System.Text;
using Vantage.Protocol.Wire;

namespace Vantage.Protocol.Messages;

/// <summary>What <see cref="ClipboardFit.FittingTheWire"/> left out (Swift's <c>ClipboardPayload.Trimmed</c>; same values).</summary>
[Flags]
public enum ClipboardTrimmed
{
    None = 0,
    Image = 1,
    RichText = 2,
    Text = 4,
}

/// <summary>
/// The clipboard size rule both hosts and the client follow (<c>Messages/ClipboardFit.swift</c>).
/// A frame over <see cref="Frame.MaxPayloadLength"/> is refused by the receiver, which closes the
/// connection, and the host sends its clipboard again as the next session starts, so one oversized
/// copy used to drop every reconnect too. Pure; unit-tested.
/// </summary>
public static class ClipboardFit
{
    /// <summary>The largest clipboard message either side sends (64 KiB under the frame limit).</summary>
    public const int MaxEncodedBytes = (int)Frame.MaxPayloadLength - 64 * 1024;

    /// <summary>
    /// This payload made to fit one frame: the image goes first (base64 makes it a third bigger),
    /// then the rich text, and text only when nothing else is left (so nothing is sent).
    /// </summary>
    public static (ClipboardPayload Payload, ClipboardTrimmed Trimmed) FittingTheWire(this ClipboardPayload payload, int limit = MaxEncodedBytes)
    {
        var trimmed = ClipboardTrimmed.None;
        if (!Fits(payload, limit) && payload.ImagePNG is not null) { payload = payload with { ImagePNG = null }; trimmed |= ClipboardTrimmed.Image; }
        if (!Fits(payload, limit) && payload.Rtf is not null) { payload = payload with { Rtf = null }; trimmed |= ClipboardTrimmed.RichText; }
        if (!Fits(payload, limit) && payload.Text is not null) { payload = payload with { Text = null }; trimmed |= ClipboardTrimmed.Text; }
        return (payload, trimmed);
    }

    /// <summary>The kinds it carries and their sizes, for logs (never the content).</summary>
    public static string Summary(this ClipboardPayload payload)
    {
        var parts = new List<string>(3);
        if (payload.Text is { } text) parts.Add($"text {Encoding.UTF8.GetByteCount(text)} B");
        if (payload.Rtf is { } rtf) parts.Add($"rich text {rtf.Length} B");
        if (payload.ImagePNG is { } png) parts.Add($"image {png.Length} B");
        return parts.Count == 0 ? "empty" : string.Join(", ", parts);
    }

    private static bool Fits(ClipboardPayload payload, int limit)
    {
        // The same worst-case bound as the Swift rule, so no encoding pass is needed below it: base64
        // counts twice (Swift's JSONEncoder writes "/" as "\/"; this side's encoder doesn't, but the
        // rule is shared), and text six times (a control character escapes to "\u0001").
        var estimate = 2 * (Base64Length(payload.ImagePNG) + Base64Length(payload.Rtf)) + 64
                     + 6 * (payload.Text is { } text ? (long)Encoding.UTF8.GetByteCount(text) : 0);
        if (estimate < limit) return true;
        return MessageCodec.EncodePayload(payload).Length <= limit;
    }

    private static long Base64Length(byte[]? data) => data is null ? 0 : (data.Length + 2L) / 3 * 4;
}
