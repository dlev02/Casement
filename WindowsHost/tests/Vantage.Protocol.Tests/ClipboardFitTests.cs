using Vantage.Protocol.Messages;
using Vantage.Protocol.Wire;

namespace Vantage.Protocol.Tests;

/// <summary>
/// A clipboard message over the frame limit closes the connection on the receiving side, and the
/// host resends its clipboard when a session starts, so an oversized copy must never be sent
/// (<c>ClipboardFitTests.swift</c>).
/// </summary>
public class ClipboardFitTests
{
    [Fact]
    public void AnImageTooBigForOneFrameIsLeftOutAndTheTextStillGoes()
    {
        // 24 MiB of PNG (the image cap) is 32 MiB of base64: over the 32 MiB frame limit.
        var payload = new ClipboardPayload { Text = "caption", ImagePNG = new byte[24 * 1024 * 1024], Rtf = "{\\rtf1 x}"u8.ToArray() };
        Assert.True(MessageCodec.EncodePayload(payload).Length > Frame.MaxPayloadLength);
        var (fitted, trimmed) = payload.FittingTheWire();
        Assert.Equal(ClipboardTrimmed.Image, trimmed);
        Assert.Equal("caption", fitted.Text);
        Assert.NotNull(fitted.Rtf);
        Assert.Null(fitted.ImagePNG);
        Assert.True(MessageCodec.EncodePayload(fitted).Length <= ClipboardFit.MaxEncodedBytes);
        Assert.Equal("text 7 B, rich text 9 B", fitted.Summary());
    }

    [Fact]
    public void APayloadThatFitsIsSentAsItIs()
    {
        var payload = new ClipboardPayload { Text = "hello\n\"quoted\"", ImagePNG = new byte[4 * 1024 * 1024] };
        var (fitted, trimmed) = payload.FittingTheWire();
        Assert.Equal(ClipboardTrimmed.None, trimmed);
        Assert.Same(payload, fitted);
    }

    [Fact]
    public void TextAndRichTextTooBigGoTooAndNothingIsLeft()
    {
        var payload = new ClipboardPayload { Text = new string('a', 33 * 1024 * 1024), Rtf = new byte[30 * 1024 * 1024] };
        var (fitted, trimmed) = payload.FittingTheWire();
        Assert.Equal(ClipboardTrimmed.RichText | ClipboardTrimmed.Text, trimmed);
        Assert.True(fitted.IsEmpty);
    }

    [Fact]
    public void RightAtTheLimitTheEncodedSizeDecides()
    {
        // Escapes make JSON text bigger than its UTF-8; the estimate alone mustn't let it through.
        var payload = new ClipboardPayload { Text = new string('\u0001', 2000) };
        var encoded = MessageCodec.EncodePayload(payload).Length;
        Assert.Equal(ClipboardTrimmed.None, payload.FittingTheWire(limit: encoded).Trimmed);
        Assert.Equal(ClipboardTrimmed.Text, payload.FittingTheWire(limit: encoded - 1).Trimmed);
    }
}
