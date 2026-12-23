using Vantage.Protocol.Messages;
using Vantage.Protocol.Wire;

namespace Vantage.Protocol.Host;

/// <summary>Makes an encoder for one capture stream (Windows: the Media Foundation HEVC or H.264 MFT on the capture's GPU).</summary>
public interface IVideoEncoderFactory
{
    /// <summary>
    /// Codecs this host can encode, best first, as the Mac lists them: <c>[Hevc, H264]</c> when the
    /// PC has a hardware HEVC encoder, else <c>[H264]</c>. It is what <c>HostCapabilities.codecs</c>
    /// advertises, and the session streams the client's <c>preferredCodec</c> only when it is here
    /// (<see cref="HostSessionCore.ChooseCodec"/>).
    /// </summary>
    IReadOnlyList<VideoCodec> SupportedCodecs { get; }

    /// <summary>
    /// Creates (but doesn't start) an encoder for frames from <paramref name="source"/>. Called at
    /// every capture (re)start; the previous encoder is disposed first. Throw
    /// <see cref="CaptureUnavailableException"/> if no encoder can be made right now (for HEVC the
    /// session then tries H.264).
    /// </summary>
    /// <param name="source">The capture whose frames will be encoded (share its GPU device).</param>
    /// <param name="settings">Initial settings. The output must be exactly <see cref="VideoEncoderSettings.Width"/> × <see cref="VideoEncoderSettings.Height"/>.</param>
    IVideoEncoder Create(ICaptureStream source, VideoEncoderSettings settings);
}

/// <summary>Initial encoder settings.</summary>
/// <param name="Codec">One of <see cref="IVideoEncoderFactory.SupportedCodecs"/>; the output must be this codec.</param>
/// <param name="Width">
/// Encoded width: even, and within the client's <c>maxDecodeWidth</c> × <c>maxDecodeHeight</c>
/// (the core computes it with <see cref="VideoGeometry.EncodedSize"/>; a larger capture is
/// downscaled by the encoder's colour converter).
/// </param>
/// <param name="Height">Encoded height (even).</param>
/// <param name="Fps">Expected frame rate.</param>
/// <param name="BitrateKbps">Target bitrate (CBR or low-delay VBR), changed live with <see cref="IVideoEncoder.SetBitrate"/>.</param>
/// <param name="MaxQP">Quantiser ceiling from the adaptive controller (32 text, 44 motion); may be ignored.</param>
/// <param name="Tentative">
/// Made while the display is still changing mode, and made again if that gets in the way: fail
/// rather than fall back, and don't hold a failure against the hardware.
/// </param>
public sealed record VideoEncoderSettings(VideoCodec Codec, int Width, int Height, int Fps, int BitrateKbps, int MaxQP, bool Tentative = false);

/// <summary>
/// A hardware or software H.264 or HEVC encoder (spec §7.3): progressive 4:2:0 8-bit, H.264 High
/// (or Main) or HEVC Main profile, no B-frames or reordering, low-latency rate control, no periodic IDRs, VUI BT.709
/// primaries / sRGB (or BT.709) transfer / BT.709 matrix / video range.
/// </summary>
/// <remarks>
/// Every <see cref="EncodeAsync"/> the encoder accepts should end in one call to the sink,
/// <see cref="IEncodedFrameSink.OnFrame"/> or <see cref="IEncodedFrameSink.OnFrameSkipped"/>, naming
/// the encode it answers by the <c>encodeId</c> it was given. The session's video pipeline keeps one
/// frame in flight and sends the next on that call, but doesn't depend on it: an encode with no
/// word back within a second is given up on and a keyframe forced, so a lost callback costs a
/// frame, never the picture. The id is what makes that safe: an answer that comes after its encode
/// was given up on is dropped, and never counts against the encode that replaced it.
/// </remarks>
public interface IVideoEncoder : IAsyncDisposable
{
    /// <summary>Maximum encodes this encoder allows in flight concurrently (2 for hardware async encoders, 1 otherwise).</summary>
    int MaxInFlight => 1;

    /// <summary>
    /// Whether the encoder can accept an input frame right now without blocking (e.g. an async MFT
    /// has an unconsumed <c>METransformNeedInput</c> permit). When <c>false</c>, the pipeline parks
    /// the latest frame and waits for <see cref="InputReady"/> instead of blocking the session queue.
    /// </summary>
    bool CanAcceptInput => true;

    /// <summary>Raised (from any thread) when an encoder whose <see cref="CanAcceptInput"/> was <c>false</c> is ready for input again.</summary>
    event Action? InputReady
    {
        add { }
        remove { }
    }

    /// <summary>Starts the encoder. Output and errors go to <paramref name="sink"/>, from any thread, one call at a time.</summary>
    void Start(IEncodedFrameSink sink);

    /// <summary>
    /// Queues one frame. The encoder must be done reading <paramref name="frame"/> (converted or
    /// copied into its own surface) when the returned task completes; the core may dispose the
    /// frame after that or keep it to re-encode later.
    /// </summary>
    /// <param name="frame">A frame from the capture stream this encoder was created for.</param>
    /// <param name="forceKeyframe">The output must be an IDR carrying its parameter sets (SPS and PPS; HEVC also VPS) (stream start, <c>requestKeyframe</c>, after dropped frames).</param>
    /// <param name="encodeId">The caller's number for this encode; the sink call that answers it carries the same number.</param>
    /// <param name="cancellationToken">Cancels waiting for the encoder to take the frame.</param>
    ValueTask EncodeAsync(ICapturedFrame frame, bool forceKeyframe, long encodeId, CancellationToken cancellationToken);

    /// <summary>New target bitrate in kbps (2 000…60 000), applied without a keyframe.</summary>
    void SetBitrate(int kbps);

    /// <summary>New expected frame rate (rate control only).</summary>
    void SetFrameRate(int fps);

    /// <summary>New quantiser ceiling; may be ignored.</summary>
    void SetMaxQP(int maxQP);
}

/// <summary>Where an encoder delivers its output.</summary>
public interface IEncodedFrameSink
{
    /// <summary>
    /// One access unit for one input frame, in decode order. Returns at once: the core only queues
    /// the frame for its session queue, so it's safe to call from the encoder's own event thread
    /// (the core never waits on anything inside these callbacks).
    /// </summary>
    /// <param name="encodeId">The <c>encodeId</c> of the <see cref="IVideoEncoder.EncodeAsync"/> this answers.</param>
    /// <param name="frame">The output.</param>
    void OnFrame(long encodeId, EncodedFrame frame);

    /// <summary>The encoder took a frame and produced nothing for it (rate control dropped it, or it never came out).</summary>
    /// <param name="encodeId">The <c>encodeId</c> of the <see cref="IVideoEncoder.EncodeAsync"/> this answers.</param>
    void OnFrameSkipped(long encodeId);

    /// <summary>The encoder failed; the core replaces it with a growing wait, and ends the session after <see cref="CaptureSupervisor.EncoderFailureLimit"/> in a row.</summary>
    void OnError(Exception error);
}

/// <summary>How NAL units are delimited in <see cref="EncodedFrame.Data"/>.</summary>
public enum NalFormat
{
    /// <summary>Start codes (00 00 01 / 00 00 00 01), as Media Foundation emits. The core converts.</summary>
    AnnexB,

    /// <summary>4-byte big-endian length prefixes, as on the wire.</summary>
    Avcc,
}

/// <summary>One encoded access unit.</summary>
public sealed class EncodedFrame : IDisposable
{
    /// <summary>
    /// The access unit. For <see cref="NalFormat.AnnexB"/> it may include (VPS/)SPS/PPS/AUD/SEI: the
    /// core pulls the parameter sets out for <c>videoConfig</c>, drops AUD and SEI, and sends the
    /// slices as AVCC (HEVC's HVCC framing is the same 4-byte lengths).
    /// </summary>
    public required ReadOnlyMemory<byte> Data { get; init; }

    /// <summary>How <see cref="Data"/> is delimited.</summary>
    public required NalFormat Format { get; init; }

    /// <summary>
    /// Optional pooled wire buffer owning <see cref="Data"/> at offset <see cref="VideoFrame.WireHeaderLength"/>
    /// (33 bytes reserved at the front for frame + <c>videoFrame</c> headers). Owned by the pipeline
    /// once delivered to <see cref="IEncodedFrameSink.OnFrame"/> and returned to <c>ArrayPool</c> on send or drop.
    /// </summary>
    public PooledBuffer? WireBuffer { get; init; }

    /// <summary>
    /// SPS and PPS (HEVC: VPS, SPS and PPS) as raw NAL units (no start code or length) when they aren't inside
    /// <see cref="Data"/>; needed on every IDR when <see cref="Format"/> is <see cref="NalFormat.Avcc"/>.
    /// </summary>
    public IReadOnlyList<byte[]>? ParameterSets { get; init; }

    /// <summary>A hint; the core decides from the NAL types (H.264: an IDR slice, type 5; HEVC: an IRAP slice, 16–21).</summary>
    public bool IsKeyframe { get; init; }

    /// <summary>The source frame's <see cref="ICapturedFrame.TimestampNanos"/>.</summary>
    public ulong CaptureNanos { get; init; }

    /// <summary>Encoded width.</summary>
    public required int Width { get; init; }

    /// <summary>Encoded height.</summary>
    public required int Height { get; init; }

    /// <summary>Returns <see cref="WireBuffer"/> to its pool, if present.</summary>
    public void Dispose() => WireBuffer?.Dispose();
}

/// <summary>Pure sizing rules for the encoded picture.</summary>
public static class VideoGeometry
{
    /// <summary>
    /// The largest even size with the capture's aspect ratio that fits in the client's decode
    /// limits (4096 × 2304 today); the capture size itself (rounded down to even) when it fits.
    /// A limit of 0 or less means no limit.
    /// </summary>
    public static (int Width, int Height) EncodedSize(int pixelWidth, int pixelHeight, int maxWidth, int maxHeight)
    {
        if (pixelWidth <= 0 || pixelHeight <= 0) throw new ArgumentOutOfRangeException(nameof(pixelWidth), "Capture size must be positive.");
        double scale = 1;
        if (maxWidth > 0 && pixelWidth > maxWidth) scale = Math.Min(scale, (double)maxWidth / pixelWidth);
        if (maxHeight > 0 && pixelHeight > maxHeight) scale = Math.Min(scale, (double)maxHeight / pixelHeight);
        var width = (int)Math.Floor(pixelWidth * scale) & ~1;
        var height = (int)Math.Floor(pixelHeight * scale) & ~1;
        return (Math.Max(2, width), Math.Max(2, height));
    }
}
