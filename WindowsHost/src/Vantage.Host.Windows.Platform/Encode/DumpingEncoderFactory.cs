using Microsoft.Extensions.Logging;
using Vantage.Protocol.Host;
using Vantage.Protocol.Messages;

namespace Vantage.Host.Windows.Encode;

/// <summary>
/// <c>--dump-h264 PATH</c>: wraps an encoder factory and appends every encoded access unit, as
/// Annex-B, to one file (H.264 or HEVC, whichever the session streams; the name predates HEVC), so the raw stream can be copied to the Mac and checked with
/// <c>ffprobe -show_frames</c> / <c>ffplay</c> / a VideoToolbox decode. Each capture restart appends
/// (the stream restarts with an IDR carrying its parameter sets, so the file stays decodable; a
/// restart that changes codec makes a file no single decoder reads, so force one with <c>--codec</c>).
/// </summary>
public sealed class DumpingEncoderFactory(IVideoEncoderFactory inner, string path, ILogger log) : IVideoEncoderFactory
{
    private readonly Lock _fileLock = new();

    /// <inheritdoc />
    public IReadOnlyList<VideoCodec> SupportedCodecs => inner.SupportedCodecs;

    /// <inheritdoc />
    public IVideoEncoder Create(ICaptureStream source, VideoEncoderSettings settings)
    {
        log.LogInformation("dumping the {Codec} stream to {Path}", MfVideoEncoder.CodecName(settings.Codec), path);
        return new DumpingEncoder(inner.Create(source, settings), this);
    }

    private void Append(EncodedFrame frame)
    {
        var bytes = frame.Format == NalFormat.AnnexB
            ? frame.Data.ToArray()
            : NalUnits.AvccToAnnexB(frame.Data.Span, frame.IsKeyframe ? frame.ParameterSets : null);
        lock (_fileLock)
        {
            using var file = new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.Read);
            file.Write(bytes);
        }
    }

    private sealed class DumpingEncoder(IVideoEncoder inner, DumpingEncoderFactory owner) : IVideoEncoder, IEncodedFrameSink
    {
        private IEncodedFrameSink? _sink;

        public int MaxInFlight => inner.MaxInFlight;

        public bool CanAcceptInput => inner.CanAcceptInput;

        public event Action? InputReady
        {
            add => inner.InputReady += value;
            remove => inner.InputReady -= value;
        }

        public void Start(IEncodedFrameSink sink)
        {
            _sink = sink;
            inner.Start(this);
        }

        public ValueTask EncodeAsync(ICapturedFrame frame, bool forceKeyframe, long encodeId, CancellationToken cancellationToken) =>
            inner.EncodeAsync(frame, forceKeyframe, encodeId, cancellationToken);

        public void SetBitrate(int kbps) => inner.SetBitrate(kbps);

        public void SetFrameRate(int fps) => inner.SetFrameRate(fps);

        public void SetMaxQP(int maxQP) => inner.SetMaxQP(maxQP);

        public ValueTask DisposeAsync() => inner.DisposeAsync();

        public void OnFrame(long encodeId, EncodedFrame frame)
        {
            try { owner.Append(frame); }
            catch (IOException) { }
            _sink?.OnFrame(encodeId, frame);
        }

        public void OnFrameSkipped(long encodeId) => _sink?.OnFrameSkipped(encodeId);

        public void OnError(Exception error) => _sink?.OnError(error);
    }
}
