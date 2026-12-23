using Microsoft.Extensions.Logging;
using Vortice.Direct3D11;
using Vortice.DXGI;
using Vortice;

namespace Vantage.Host.Windows.Gpu;

/// <summary>
/// BGRA → NV12 on the GPU with <c>ID3D11VideoProcessor</c>: sRGB full-range RGB in
/// (<c>RGB_FULL_G22_NONE_P709</c>), BT.709 video-range 4:2:0 out (<c>YCBCR_STUDIO_G22_LEFT_P709</c>),
/// scaling to the encoded size when the desktop is larger than the client can decode (spec §7.3).
/// Output goes to a few NV12 textures the encoder reads from: <see cref="InitialOutputs"/>, and more,
/// up to <see cref="MaxOutputs"/>, only for an encoder that still has all of them in use. A texture in
/// use is never written: with none free the frame waits (<see cref="EnsureFreeOutput"/>).
/// </summary>
internal sealed class Nv12Converter : IDisposable
{
    private const int MaxCachedInputViews = 8;

    /// <summary>Enough for two frames in the encoder, the one going in and one it is slow to let go of (12 MB each at 4K).</summary>
    private const int InitialOutputs = 4;

    /// <summary>Beyond this a frame waits until the encoder lets go of one.</summary>
    private const int MaxOutputs = 6;

    private readonly GpuDevice _gpu;
    private readonly ID3D11VideoProcessorEnumerator? _enumerator;
    private readonly ID3D11VideoProcessor? _processor;
    private readonly ILogger _log;
    private readonly List<Output> _outputs = new(MaxOutputs); // least recently used first
    private readonly Dictionary<nint, ID3D11VideoProcessorInputView> _inputViews = [];
    private int _outputLimit = MaxOutputs; // what the pool has when the GPU had no memory for more
    private bool _disposed;

    private sealed record Output(ID3D11Texture2D Texture, ID3D11VideoProcessorOutputView View);

    public Nv12Converter(GpuDevice gpu, int inputWidth, int inputHeight, int outputWidth, int outputHeight, ILogger log)
    {
        _gpu = gpu.AddReference();
        OutputWidth = outputWidth;
        OutputHeight = outputHeight;
        _log = log;

        try
        {
            var content = new VideoProcessorContentDescription
            {
                InputFrameFormat = VideoFrameFormat.Progressive,
                InputFrameRate = new Rational(60, 1),
                InputWidth = (uint)inputWidth,
                InputHeight = (uint)inputHeight,
                OutputFrameRate = new Rational(60, 1),
                OutputWidth = (uint)outputWidth,
                OutputHeight = (uint)outputHeight,
                Usage = VideoUsage.OptimalSpeed,
            };
            _enumerator = _gpu.VideoDevice.CreateVideoProcessorEnumerator(content);
            if ((_enumerator.CheckVideoProcessorFormat(Format.B8G8R8A8_UNorm) & VideoProcessorFormatSupport.Input) == 0)
                throw new NotSupportedException("The GPU's video processor can't read BGRA.");
            if ((_enumerator.CheckVideoProcessorFormat(Format.NV12) & VideoProcessorFormatSupport.Output) == 0)
                throw new NotSupportedException("The GPU's video processor can't write NV12.");
            _processor = _gpu.VideoDevice.CreateVideoProcessor(_enumerator, 0);

            using (_gpu.LockContext())
            {
                var context = _gpu.VideoContext;
                using (var context1 = context.QueryInterfaceOrNull<ID3D11VideoContext1>())
                {
                    if (context1 is not null)
                    {
                        context1.VideoProcessorSetStreamColorSpace1(_processor, 0, ColorSpaceType.RgbFullG22NoneP709);
                        context1.VideoProcessorSetOutputColorSpace1(_processor, ColorSpaceType.YcbcrStudioG22LeftP709);
                    }
                    else
                    {
                        // D3D11_VIDEO_PROCESSOR_COLOR_SPACE bitfields: RGB_Range 0 = full; YCbCr_Matrix 1 = BT.709;
                        // Nominal_Range 1 = 16–235.
                        context.VideoProcessorSetStreamColorSpace(_processor, 0, new VideoProcessorColorSpace { RGB_Range = 0, YCbCr_Matrix = 1, Nominal_Range = 2 });
                        context.VideoProcessorSetOutputColorSpace(_processor, new VideoProcessorColorSpace { RGB_Range = 1, YCbCr_Matrix = 1, Nominal_Range = 1 });
                        log.LogDebug("ID3D11VideoContext1 unavailable; using legacy video processor colour spaces");
                    }
                }
                context.VideoProcessorSetStreamFrameFormat(_processor, 0, VideoFrameFormat.Progressive);
                context.VideoProcessorSetStreamAutoProcessingMode(_processor, 0, false);
                context.VideoProcessorSetStreamSourceRect(_processor, 0, true, new RawRect(0, 0, inputWidth, inputHeight));
                context.VideoProcessorSetStreamDestRect(_processor, 0, true, new RawRect(0, 0, outputWidth, outputHeight));
                context.VideoProcessorSetOutputTargetRect(_processor, true, new RawRect(0, 0, outputWidth, outputHeight));
            }

            while (_outputs.Count < InitialOutputs) _outputs.Add(NewOutput());
            if (inputWidth != outputWidth || inputHeight != outputHeight)
                log.LogInformation("scaling {InW}×{InH} to {OutW}×{OutH} for the client's decoder", inputWidth, inputHeight, outputWidth, outputHeight);
        }
        catch
        {
            Dispose();
            throw;
        }
    }

    public int OutputWidth { get; }

    public int OutputHeight { get; }

    /// <summary>
    /// Whether <see cref="Convert"/> has a texture the encoder is done with, adding one if the pool may
    /// still grow. Called from one thread at a time with <see cref="Convert"/>.
    /// </summary>
    public bool EnsureFreeOutput(Func<ID3D11Texture2D, bool> isInUse)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        foreach (var output in _outputs)
        {
            if (!isInUse(output.Texture)) return true;
        }
        if (_outputs.Count >= _outputLimit) return false;
        try
        {
            _outputs.Add(NewOutput());
        }
        catch (Exception ex) when (!_gpu.IsLost)
        {
            _outputLimit = _outputs.Count;
            _log.LogWarning("no memory for another NV12 texture; staying at {Count}: {Message}", _outputs.Count, ex.Message);
            return false;
        }
        _log.LogInformation("the encoder holds on to its input; now {Count} NV12 textures", _outputs.Count);
        return true;
    }

    /// <summary>
    /// Queues the conversion of <paramref name="source"/> (BGRA, the capture size) into the next NV12
    /// texture <paramref name="isInUse"/> says the encoder is done with and returns it. Throws when there
    /// is none (<see cref="EnsureFreeOutput"/> says so first). The GPU copy is ordered before any later write to the
    /// source on the same device, so the caller may release the source afterwards.
    /// </summary>
    public ID3D11Texture2D Convert(ID3D11Texture2D source, Func<ID3D11Texture2D, bool> isInUse)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        var output = NextOutput(isInUse);

        using (_gpu.LockContext())
        {
            var stream = new VideoProcessorStream
            {
                Enable = true,
                OutputIndex = 0,
                InputFrameOrField = 0,
                InputSurface = InputViewFor(source),
            };
            _gpu.VideoContext.VideoProcessorBlt(_processor!, output.View, 0, 1, [stream]).CheckError();
        }
        return output.Texture;
    }

    private Output NextOutput(Func<ID3D11Texture2D, bool> isInUse)
    {
        var index = 0;
        while (index < _outputs.Count && isInUse(_outputs[index].Texture)) index++;
        if (index == _outputs.Count) throw new InvalidOperationException("The encoder is still using every NV12 texture.");
        var output = _outputs[index];
        _outputs.RemoveAt(index);
        _outputs.Add(output);
        return output;
    }

    private Output NewOutput()
    {
        var texture = _gpu.Device.CreateTexture2D(new Texture2DDescription(Format.NV12, (uint)OutputWidth, (uint)OutputHeight, 1, 1,
                                                                           BindFlags.RenderTarget, ResourceUsage.Default, CpuAccessFlags.None,
                                                                           1, 0, ResourceOptionFlags.None));
        try
        {
            return new Output(texture, _gpu.VideoDevice.CreateVideoProcessorOutputView(
                texture, _enumerator!, new VideoProcessorOutputViewDescription { ViewDimension = VideoProcessorOutputViewDimension.Texture2D }));
        }
        catch
        {
            texture.Dispose();
            throw;
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        foreach (var view in _inputViews.Values) view.Dispose();
        _inputViews.Clear();
        foreach (var output in _outputs)
        {
            output.View.Dispose();
            output.Texture.Dispose();
        }
        _processor?.Dispose();
        _enumerator?.Dispose();
        _gpu.Dispose();
    }

    private ID3D11VideoProcessorInputView InputViewFor(ID3D11Texture2D source)
    {
        // Views keep their texture alive, so a cached pointer can't be reused by a new texture.
        if (_inputViews.TryGetValue(source.NativePointer, out var view)) return view;
        if (_inputViews.Count >= MaxCachedInputViews)
        {
            foreach (var old in _inputViews.Values) old.Dispose();
            _inputViews.Clear();
        }
        view = _gpu.VideoDevice.CreateVideoProcessorInputView(source, _enumerator!, new VideoProcessorInputViewDescription
        {
            FourCC = 0,
            ViewDimension = VideoProcessorInputViewDimension.Texture2D,
        });
        _inputViews[source.NativePointer] = view;
        return view;
    }
}
