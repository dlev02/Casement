using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging;
using SharpGen.Runtime;
using Vantage.Host.Windows.Capture;
using Vantage.Host.Windows.Gpu;
using Vantage.Host.Windows.Interop;
using Vantage.Protocol.Host;
using Vantage.Protocol.Messages;
using Vantage.Protocol.Video;
using Vortice.Direct3D11;
using Vortice.DXGI;
using Vortice.MediaFoundation;
using static Vantage.Host.Windows.Encode.MediaFoundationRuntime;

namespace Vantage.Host.Windows.Encode;

/// <summary>
/// H.264 or HEVC through a Media Foundation encoder MFT (spec §7.3; plan §1 "Encode"):
/// <list type="bullet">
/// <item>Hardware: the vendor's MFT on the capture GPU (found with <c>MFTEnum2</c> by adapter LUID),
/// async (<c>MF_TRANSFORM_ASYNC_UNLOCK</c>, <c>METransformNeedInput</c>/<c>HaveOutput</c> on an event
/// thread), fed NV12 D3D11 textures through an <c>IMFDXGIDeviceManager</c>.</item>
/// <item>Software: Microsoft's H.264 MFT, synchronous, fed NV12 read back to system memory. Windows
/// ships no software HEVC encoder, so HEVC uses one only if something installed registers it.</item>
/// </list>
/// Both codecs get the same settings through <c>ICodecAPI</c>: low-latency mode, no B-frames, CBR (or
/// low-delay VBR), an effectively infinite GOP with <c>AVEncVideoForceKeyFrame</c> on request, a
/// two-frame VBV, and BT.709 / sRGB / BT.709 / video-range colour tags; H.264 in High profile with
/// CABAC, HEVC in Main (8-bit 4:2:0), which carries the same picture in about a third fewer bits at
/// 4K, as the Mac host's HEVC does. Output is Annex-B.
/// </summary>
/// <remarks>
/// Every accepted <see cref="EncodeAsync"/> ends in one sink call carrying its encode id. Outputs are
/// matched to inputs by sample time; an input the MFT never answers within <see cref="StallLimit"/>
/// is reported skipped and the next frame is forced to be an IDR (a lost P-frame would smear the
/// client's picture).
/// </remarks>
internal sealed class MfVideoEncoder : IVideoEncoder
{
    private static readonly TimeSpan StallLimit = TimeSpan.FromSeconds(1);
    private static readonly TimeSpan NeedInputTimeout = TimeSpan.FromSeconds(2);

    /// <summary>
    /// A reference the encoder keeps this long after a texture's frame came out is one it never gives
    /// back (a driver's own cache), not a read still going on.
    /// </summary>
    private static readonly TimeSpan HeldTextureLimit = TimeSpan.FromMilliseconds(250);

    /// <summary>How often a frame waiting for a texture looks again: nothing says when a driver lets go.</summary>
    private static readonly TimeSpan FreeTexturePoll = TimeSpan.FromMilliseconds(4);

    private readonly GpuDevice _gpu;
    private readonly Nv12Converter _converter;
    private readonly IMFTransform _transform;
    private readonly CodecApi? _codecApi;
    private readonly IMFDXGIDeviceManager? _deviceManager;
    private readonly IMFMediaEventGenerator? _events;
    private readonly bool _isAsync;
    private readonly bool _isHardware;
    private readonly ILogger _log;
    private readonly EncoderTuning _tuning;
    private readonly string _name;
    private readonly VideoCodec _codec;
    private readonly Lock _lock = new();
    private readonly Lock _stateLock = new();
    private readonly ManualResetEventSlim _idle = new(true);
    private int _inFlightCalls;
    private readonly Queue<Pending> _pending = new();
    private readonly SemaphoreSlim _needInput = new(0);
    private readonly CancellationTokenSource _disposeCts = new();
    private readonly Timer _stallTimer;
    private readonly Timer _freeTextureTimer;
    private readonly Dictionary<nint, GpuSample> _gpuSamples = []; // by texture; under _lock
    private readonly Func<ID3D11Texture2D, bool> _isInUse;
    private readonly int _width;
    private readonly int _height;
    private Thread? _eventThread;
    private BlockingWorker? _worker;
    private IEncodedFrameSink? _sink;
    private ID3D11Texture2D? _staging;
    private IMFSample? _syncOutputSample;
    private IMFMediaBuffer? _syncOutputBuffer;
    private IReadOnlyList<byte[]>? _sequenceHeaderSets;
    private bool _outputProvidesSamples;
    private int _outputBufferSize;
    private int _fps;
    private int _kbps;
    private ulong _baseNanos;
    private long _lastSampleTime = -1;
    private bool _forceNextKeyframe;
    private volatile bool _disposed;
    private long _framesOut;
    private bool _warnedAboutTimes;
    private bool _warnedAboutHeldTextures; // under _lock

    private sealed class Pending(ID3D11Texture2D texture, long sampleTime, ulong captureNanos, long queuedAt, long encodeId)
    {
        public ID3D11Texture2D Texture { get; } = texture;
        public long SampleTime { get; } = sampleTime;
        public ulong CaptureNanos { get; } = captureNanos;
        public long QueuedAt { get; } = queuedAt;
        public long EncodeId { get; } = encodeId;
        public bool Abandoned { get; set; }
    }

    /// <summary>
    /// The sample that hands a texture to the encoder, with the references each part had before the
    /// encoder saw it: more of any of them means the encoder still holds the texture.
    /// </summary>
    private sealed class GpuSample(IMFSample sample, IMFMediaBuffer buffer, ID3D11Texture2D texture) : IDisposable
    {
        private readonly int _sampleReferences = References(sample.NativePointer);
        private readonly int _bufferReferences = References(buffer.NativePointer);
        private readonly int _textureReferences = References(texture.NativePointer);

        public IMFSample Sample => sample;

        /// <summary>When the encoder was first seen holding this after its frame came out.</summary>
        public long? HeldSince { get; set; }

        public bool IsHeld => References(sample.NativePointer) > _sampleReferences || References(buffer.NativePointer) > _bufferReferences
                              || References(texture.NativePointer) > _textureReferences;

        public void Dispose()
        {
            sample.Dispose();
            buffer.Dispose();
        }

        private static int References(nint pointer)
        {
            Marshal.AddRef(pointer);
            return Marshal.Release(pointer);
        }
    }

    private MfVideoEncoder(GpuDevice gpu, Nv12Converter converter, IMFTransform transform, IMFDXGIDeviceManager? deviceManager,
                           bool isHardware, string name, VideoEncoderSettings settings, EncoderTuning tuning, ILogger log)
    {
        _gpu = gpu;
        _converter = converter;
        _transform = transform;
        _deviceManager = deviceManager;
        _isHardware = isHardware;
        _name = name;
        _codec = settings.Codec;
        _log = log;
        _tuning = tuning;
        _width = settings.Width;
        _height = settings.Height;
        _fps = Math.Clamp(settings.Fps, 1, 240);
        _kbps = settings.BitrateKbps;
        _isInUse = IsInUse;
        _codecApi = CodecApi.From(transform.NativePointer);
        try
        {
            using var attributes = TransformAttributes(transform); // E_NOTIMPL on some software MFTs
            _isAsync = attributes is not null && attributes.GetUInt32(TransformAttributeKeys.TransformAsync, out var isAsync).Success && isAsync != 0;
            if (_isAsync)
            {
                attributes!.Set(TransformAttributeKeys.TransformAsyncUnlock, 1u).CheckError();
                _events = transform.QueryInterface<IMFMediaEventGenerator>();
            }
            attributes?.Set(MF_LOW_LATENCY, 1u);

            if (deviceManager is not null)
                transform.ProcessMessage(TMessageType.MessageSetD3DManager, (nuint)deviceManager.NativePointer);

            ApplyStaticSettings(settings);
            SetMediaTypes(settings);
            ApplyBitrate(_kbps);
            if (settings.MaxQP > 0) SetMaxQP(settings.MaxQP);

            var info = transform.GetOutputStreamInfo(0);
            _outputProvidesSamples = (info.Flags & 0x100) != 0 || (info.Flags & 0x200) != 0; // PROVIDES / CAN_PROVIDE
            _outputBufferSize = Math.Max(info.Size, _width * _height * 3 / 2);
        }
        catch
        {
            _events?.Dispose();
            _codecApi?.Dispose();
            throw;
        }
        _stallTimer = new Timer(_ => CheckForStall(), null, Timeout.Infinite, Timeout.Infinite);
        _freeTextureTimer = new Timer(_ => InputReady?.Invoke(), null, Timeout.Infinite, Timeout.Infinite);
        _log.LogInformation("encoder: {Name} ({Codec}, {Kind}, {Mode}) {Width}×{Height} @ {Fps} fps, {Kbps} kbps, {Rate}",
                            name, CodecName(_codec), isHardware ? "hardware" : "software", _isAsync ? "async" : "sync", _width, _height, _fps, _kbps,
                            tuning.RateControl);
    }

    /// <summary>The encoder's friendly name (for logs and the UI).</summary>
    public string Name => _name;

    /// <summary>The codec this encoder produces.</summary>
    public VideoCodec Codec => _codec;

    /// <summary>Whether this is a hardware (GPU) MFT.</summary>
    public bool IsHardware => _isHardware;

    /// <inheritdoc />
    public int MaxInFlight => _isHardware && _isAsync ? 2 : 1;

    /// <inheritdoc />
    /// <remarks>
    /// Also false while the encoder still uses every NV12 texture, so the newest frame waits in the
    /// pipeline instead of overwriting one; <see cref="InputReady"/> then comes from a timer. An encoder
    /// that never frees one runs into the pipeline's limit for input and is replaced.
    /// </remarks>
    public bool CanAcceptInput
    {
        get
        {
            if (_disposed || (_isAsync && _needInput.CurrentCount == 0)) return false;
            if (HasFreeTexture()) return true;
            _freeTextureTimer.Change(FreeTexturePoll, Timeout.InfiniteTimeSpan);
            return false;
        }
    }

    /// <inheritdoc />
    public event Action? InputReady;

    /// <summary>"H.264" or "HEVC", for messages.</summary>
    public static string CodecName(VideoCodec codec) => codec == VideoCodec.Hevc ? "HEVC" : "H.264";

    /// <summary>Media Foundation's output subtype for <paramref name="codec"/>.</summary>
    private static Guid Subtype(VideoCodec codec) => codec == VideoCodec.Hevc ? MFVideoFormat_HEVC : VideoFormatGuids.H264;

    /// <summary>Makes the hardware MFT for the settings' codec on <paramref name="source"/>'s adapter.</summary>
    public static MfVideoEncoder CreateHardware(IGpuCaptureStream source, VideoEncoderSettings settings, EncoderTuning tuning, ILogger log)
    {
        EnsureStarted();
        var gpu = source.Gpu.AddReference();
        List<IMFActivate> activates;
        try
        {
            activates = Enumerate(TransformCategoryGuids.VideoEncoder, MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER,
                                  new RegisterTypeInfo { GuidMajorType = MediaTypeGuids.Video, GuidSubtype = VideoFormatGuids.NV12 },
                                  new RegisterTypeInfo { GuidMajorType = MediaTypeGuids.Video, GuidSubtype = Subtype(settings.Codec) },
                                  gpu.AdapterLuid);
        }
        catch
        {
            gpu.Dispose();
            throw;
        }
        Exception? lastError = null;
        try
        {
            if (activates.Count == 0) throw new NotSupportedException($"{gpu.AdapterName} has no hardware {CodecName(settings.Codec)} encoder MFT.");
            foreach (var activate in activates)
            {
                var name = FriendlyName(activate, $"hardware {CodecName(settings.Codec)} encoder");
                IMFTransform? transform = null;
                IMFDXGIDeviceManager? manager = null;
                Nv12Converter? converter = null;
                try
                {
                    transform = activate.ActivateObject<IMFTransform>();
                    manager = MediaFactory.MFCreateDXGIDeviceManager();
                    manager.ResetDevice(gpu.Device).CheckError();
                    converter = new Nv12Converter(gpu, source.FrameWidth, source.FrameHeight, settings.Width, settings.Height, log);
                    return new MfVideoEncoder(gpu, converter, transform, manager, isHardware: true, name, settings, tuning, log);
                }
                catch (Exception ex)
                {
                    lastError = ex;
                    log.LogWarning("hardware encoder {Name} refused the setup: {Message}", name, ex.Message);
                    converter?.Dispose();
                    manager?.Dispose();
                    if (transform is not null) { activate.ShutdownObject(); transform.Dispose(); }
                }
            }
            throw new NotSupportedException($"no hardware {CodecName(settings.Codec)} encoder on {gpu.AdapterName} accepted the settings", lastError);
        }
        catch
        {
            gpu.Dispose();
            throw;
        }
        finally
        {
            foreach (var activate in activates) activate.Dispose();
        }
    }

    /// <summary>
    /// Makes a software MFT: Microsoft's H.264 encoder, or for HEVC the first software HEVC encoder
    /// registered on the PC (none on a stock Windows; then this throws <see cref="NotSupportedException"/>).
    /// </summary>
    public static MfVideoEncoder CreateSoftware(IGpuCaptureStream source, VideoEncoderSettings settings, EncoderTuning tuning, ILogger log)
    {
        EnsureStarted();
        var gpu = source.Gpu.AddReference();
        Nv12Converter? converter = null;
        IMFTransform? transform = null;
        try
        {
            converter = new Nv12Converter(gpu, source.FrameWidth, source.FrameHeight, settings.Width, settings.Height, log);
            string name;
            if (settings.Codec == VideoCodec.Hevc)
            {
                (transform, name) = ActivateSoftwareHevcEncoder();
            }
            else
            {
                transform = CreateSoftwareH264Encoder();
                name = "Microsoft H.264 Encoder MFT";
            }
            return new MfVideoEncoder(gpu, converter, transform, deviceManager: null, isHardware: false, name, settings, tuning, log);
        }
        catch
        {
            converter?.Dispose();
            transform?.Dispose();
            gpu.Dispose();
            throw;
        }
    }

    /// <summary>Whether this PC has a hardware MFT for <paramref name="codec"/> on any adapter (what the factory advertises).</summary>
    public static bool HasHardwareEncoder(VideoCodec codec) => CountEncoders(codec, MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER) > 0;

    /// <summary>Whether <paramref name="adapterLuid"/> exposes a hardware MFT for <paramref name="codec"/>.</summary>
    public static bool HasHardwareEncoderOnAdapter(VideoCodec codec, long adapterLuid)
    {
        EnsureStarted();
        var activates = Enumerate(TransformCategoryGuids.VideoEncoder, MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER,
                                  new RegisterTypeInfo { GuidMajorType = MediaTypeGuids.Video, GuidSubtype = VideoFormatGuids.NV12 },
                                  new RegisterTypeInfo { GuidMajorType = MediaTypeGuids.Video, GuidSubtype = Subtype(codec) },
                                  adapterLuid);
        foreach (var activate in activates) activate.Dispose();
        return activates.Count > 0;
    }

    /// <summary>Whether a software MFT for <paramref name="codec"/> is registered (H.264: always, Microsoft's).</summary>
    public static bool HasSoftwareEncoder(VideoCodec codec) =>
        codec != VideoCodec.Hevc || CountEncoders(codec, SoftwareFlags) > 0;

    private const uint SoftwareFlags = MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_ASYNCMFT | MFT_ENUM_FLAG_SORTANDFILTER;

    private static int CountEncoders(VideoCodec codec, uint flags)
    {
        EnsureStarted();
        var activates = EnumerateEncoders(codec, flags);
        foreach (var activate in activates) activate.Dispose();
        return activates.Count;
    }

    private static List<IMFActivate> EnumerateEncoders(VideoCodec codec, uint flags) =>
        Enumerate(TransformCategoryGuids.VideoEncoder, flags,
                  new RegisterTypeInfo { GuidMajorType = MediaTypeGuids.Video, GuidSubtype = VideoFormatGuids.NV12 },
                  new RegisterTypeInfo { GuidMajorType = MediaTypeGuids.Video, GuidSubtype = Subtype(codec) },
                  adapterLuid: null);

    private static (IMFTransform Transform, string Name) ActivateSoftwareHevcEncoder()
    {
        var activates = EnumerateEncoders(VideoCodec.Hevc, SoftwareFlags);
        try
        {
            if (activates.Count == 0) throw new NotSupportedException("this PC has no software HEVC encoder");
            return (activates[0].ActivateObject<IMFTransform>(), FriendlyName(activates[0], "software HEVC encoder"));
        }
        finally
        {
            foreach (var activate in activates) activate.Dispose();
        }
    }

    public void Start(IEncodedFrameSink sink)
    {
        _sink = sink;
        _transform.ProcessMessage(TMessageType.MessageNotifyBeginStreaming, 0);
        _transform.ProcessMessage(TMessageType.MessageNotifyStartOfStream, 0);
        if (_isAsync)
        {
            _eventThread = new Thread(EventLoop) { IsBackground = true, Name = "Vantage encoder events", Priority = ThreadPriority.AboveNormal };
            _eventThread.Start();
        }
        else
        {
            _worker = new BlockingWorker("Vantage software encoder");
        }
        _stallTimer.Change(TimeSpan.FromMilliseconds(250), TimeSpan.FromMilliseconds(250));
    }

    private bool TryEnterApi()
    {
        lock (_stateLock)
        {
            if (_disposed) return false;
            if (++_inFlightCalls == 1) _idle.Reset();
            return true;
        }
    }

    private void ExitApi()
    {
        lock (_stateLock)
        {
            if (--_inFlightCalls == 0) _idle.Set();
        }
    }

    public async ValueTask EncodeAsync(ICapturedFrame frame, bool forceKeyframe, long encodeId, CancellationToken cancellationToken)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (_sink is null) throw new InvalidOperationException("Start the encoder first.");
        if (frame is not CapturedTexture captured) throw new ArgumentException("Not a frame from this host's capture.", nameof(frame));
        if (!HasFreeTexture()) throw new InvalidOperationException($"{_name} is still using every NV12 texture.");

        if (_isAsync && !_needInput.Wait(0))
        {
            using var waitCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken, _disposeCts.Token);
            waitCts.CancelAfter(NeedInputTimeout);
            try
            {
                await _needInput.WaitAsync(waitCts.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (_disposed || _disposeCts.IsCancellationRequested)
            {
                throw new ObjectDisposedException(nameof(MfVideoEncoder));
            }
            catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
            {
                throw new TimeoutException($"{_name} did not request input within {NeedInputTimeout.TotalSeconds:0.#} s.");
            }
        }
        if (!TryEnterApi()) throw new ObjectDisposedException(nameof(MfVideoEncoder));
        var exitApiInFinally = true;
        try
        {
            long sampleTime;
            bool keyframe;
            lock (_lock)
            {
                if (_lastSampleTime < 0) _baseNanos = captured.TimestampNanos;
                sampleTime = (long)((captured.TimestampNanos - Math.Min(_baseNanos, captured.TimestampNanos)) / 100);
                if (sampleTime <= _lastSampleTime) sampleTime = _lastSampleTime + 1; // re-encoding the same frame as an IDR
                _lastSampleTime = sampleTime;
                keyframe = forceKeyframe || _forceNextKeyframe;
                _forceNextKeyframe = false;
            }

            var nv12 = _converter.Convert(captured.Texture, _isInUse);
            var sampleDuration = TimeSpan.TicksPerSecond / _fps;

            if (_isAsync)
            {
                lock (_lock) _pending.Enqueue(new Pending(nv12, sampleTime, captured.TimestampNanos, Environment.TickCount64, encodeId));
                if (_isHardware)
                {
                    var sample = GetOrCreateGpuSample(nv12);
                    sample.SampleTime = sampleTime;
                    sample.SampleDuration = sampleDuration;
                    if (keyframe) ForceKeyframe();
                    var hr = ProcessInput(sample);
                    if (hr < 0) FailInput(hr, encodeId);
                }
                else
                {
                    using var sample = SystemMemorySample(nv12);
                    sample.SampleTime = sampleTime;
                    sample.SampleDuration = sampleDuration;
                    if (keyframe) ForceKeyframe();
                    var hr = ProcessInput(sample);
                    if (hr < 0) FailInput(hr, encodeId);
                }
            }
            else
            {
                // Offload blocking staging readback + software MFT encode onto BlockingWorker so
                // the session queue never blocks on GPU-to-CPU Map() or CPU encoding. Transfer
                // the active API count into the worker so DisposeAsync waits for it to finish.
                lock (_lock) _pending.Enqueue(new Pending(nv12, sampleTime, captured.TimestampNanos, Environment.TickCount64, encodeId));
                if (_worker!.TryPost(() =>
                {
                    IMFSample? sample = null;
                    try
                    {
                        if (_disposed) return;
                        sample = _isHardware ? GetOrCreateGpuSample(nv12) : SystemMemorySample(nv12);
                        sample.SampleTime = sampleTime;
                        sample.SampleDuration = sampleDuration;
                        if (keyframe) ForceKeyframe();
                        var hr = ProcessInput(sample);
                        if (hr < 0) FailInput(hr, encodeId);
                        else DrainSync();
                    }
                    catch (Exception ex)
                    {
                        ReportError(ex);
                    }
                    finally
                    {
                        if (!_isHardware) sample?.Dispose();
                        ExitApi();
                    }
                }))
                {
                    exitApiInFinally = false;
                }
                else
                {
                    lock (_lock)
                    {
                        foreach (var pending in _pending)
                        {
                            if (pending.EncodeId == encodeId) pending.Abandoned = true;
                        }
                        _forceNextKeyframe = true;
                    }
                }
            }
        }
        finally
        {
            if (exitApiInFinally) ExitApi();
        }
    }

    public void SetBitrate(int kbps)
    {
        if (kbps == _kbps || !TryEnterApi()) return;
        try
        {
            _kbps = kbps;
            ApplyBitrate(kbps);
        }
        finally
        {
            ExitApi();
        }
    }

    public void SetFrameRate(int fps)
    {
        if (!TryEnterApi()) return;
        try
        {
            _fps = Math.Clamp(fps, 1, 240);
            ApplyBitrate(_kbps); // the VBV size is in frames
        }
        finally
        {
            ExitApi();
        }
    }

    public void SetMaxQP(int maxQP)
    {
        if (_codecApi is null || !TryEnterApi()) return;
        try
        {
            if (!_codecApi.IsSupported(CodecApiKeys.AVEncVideoMaxQP)) return;
            var hr = _codecApi.SetValue(CodecApiKeys.AVEncVideoMaxQP, CodecVariant.FromUInt32((uint)Math.Clamp(maxQP, 1, 51)));
            if (hr < 0) _log.LogDebug("AVEncVideoMaxQP {QP} refused (0x{Hr:X8})", maxQP, hr);
        }
        finally
        {
            ExitApi();
        }
    }

    public async ValueTask DisposeAsync()
    {
        lock (_stateLock)
        {
            if (_disposed) return;
            _disposed = true;
        }
        await _stallTimer.DisposeAsync().ConfigureAwait(false);
        await _freeTextureTimer.DisposeAsync().ConfigureAwait(false);
        _disposeCts.Cancel();
        _needInput.Release(64); // wake any EncodeAsync still waiting; it exits before entering the API gate
        var drained = await Task.Run(() => _idle.Wait(TimeSpan.FromSeconds(5))).ConfigureAwait(false);
        if (!drained)
        {
            _log.LogWarning("encoder {Name} still had an encode call in flight after 5 s; skipping native release to avoid use-after-free", _name);
            return;
        }
        if (_worker is { } worker)
        {
            var workerStopped = await Task.Run(() => worker.TryStop(TimeSpan.FromSeconds(5))).ConfigureAwait(false);
            if (!workerStopped)
            {
                _log.LogWarning("encoder {Name} software worker didn't stop within 5 s; skipping native release to avoid use-after-free", _name);
                return;
            }
        }
        try { _transform.ProcessMessage(TMessageType.MessageCommandFlush, 0); } catch (SharpGenException) { }
        var eventThreadStopped = true;
        if (_isAsync)
        {
            Shutdown(_transform.NativePointer);
            if (_eventThread is { } thread)
            {
                eventThreadStopped = await Task.Run(() => thread.Join(TimeSpan.FromSeconds(5))).ConfigureAwait(false);
            }
            if (!eventThreadStopped)
            {
                _log.LogWarning("encoder {Name} event thread didn't stop within 5 s; skipping native release to avoid use-after-free", _name);
                return;
            }
            _events?.Dispose();
        }
        _codecApi?.Dispose();
        _transform.Dispose();
        foreach (var cached in _gpuSamples.Values) cached.Dispose();
        _gpuSamples.Clear();
        _syncOutputSample?.Dispose();
        _syncOutputBuffer?.Dispose();
        _deviceManager?.Dispose();
        _staging?.Dispose();
        _converter.Dispose();
        _gpu.Dispose();
        _idle.Dispose();
        _disposeCts.Dispose();
        _log.LogDebug("encoder {Name} stopped after {Frames} frames", _name, Interlocked.Read(ref _framesOut));
    }

    // ---- setup ----

    private void ApplyStaticSettings(VideoEncoderSettings settings)
    {
        if (_codecApi is null)
        {
            _log.LogWarning("{Name} has no ICodecAPI; low-latency settings can't be applied", _name);
            return;
        }
        Set(CodecApiKeys.AVLowLatencyMode, CodecVariant.FromBool(true));
        if (_codecApi.IsSupported(CodecApiKeys.AVEncCommonQualityVsSpeed))
            Set(CodecApiKeys.AVEncCommonQualityVsSpeed, CodecVariant.FromUInt32(CodecApiKeys.QualityVsSpeedFastest), quiet: true);
        Set(CodecApiKeys.AVEncMPVDefaultBPictureCount, CodecVariant.FromUInt32(0));
        Set(CodecApiKeys.AVEncCommonRateControlMode, CodecVariant.FromUInt32(
            _tuning.RateControl == RateControl.LowDelayVbr ? CodecApiKeys.RateControlLowDelayVbr : CodecApiKeys.RateControlCbr));
        if (!Set(CodecApiKeys.AVEncMPVGOPSize, CodecVariant.FromUInt32(EncoderTuning.GopSize)))
            Set(CodecApiKeys.AVEncMPVGOPSize, CodecVariant.FromUInt32(ushort.MaxValue));
        Set(CodecApiKeys.AVEncMPVProfile, CodecVariant.FromUInt32(Profile));
        if (_codec == VideoCodec.H264) Set(CodecApiKeys.AVEncH264CABACEnable, CodecVariant.FromBool(true), quiet: true); // HEVC is always CABAC
        _ = settings;
    }

    /// <summary>H.264 High, or HEVC Main (8-bit 4:2:0: what NV12 input makes and what every client decodes in hardware).</summary>
    private uint Profile => _codec == VideoCodec.Hevc ? CodecApiKeys.ProfileHevcMain : CodecApiKeys.ProfileHigh;

    private void ApplyBitrate(int kbps)
    {
        if (_codecApi is null) return;
        var bps = (uint)Math.Clamp(kbps, 100, 1_000_000) * 1000u;
        Set(CodecApiKeys.AVEncCommonMeanBitRate, CodecVariant.FromUInt32(bps));
        Set(CodecApiKeys.AVEncCommonBufferSize, CodecVariant.FromUInt32(EncoderTuning.BufferBits(kbps, _fps, _tuning.BufferFrames)), quiet: true);
        if (_tuning.RateControl == RateControl.LowDelayVbr)
            Set(CodecApiKeys.AVEncCommonMaxBitRate, CodecVariant.FromUInt32(bps + bps / 2), quiet: true);
    }

    private bool Set(Guid key, CodecVariant value, bool quiet = false)
    {
        var hr = _codecApi!.SetValue(key, value);
        if (hr < 0 && !quiet) _log.LogDebug("{Name}: ICodecAPI {Key} = {Value} refused (0x{Hr:X8})", _name, key, value, hr);
        return hr >= 0;
    }

    private void SetMediaTypes(VideoEncoderSettings settings)
    {
        using (var output = MediaFactory.MFCreateMediaType())
        {
            output.Set(MediaTypeAttributeKeys.MajorType, MediaTypeGuids.Video);
            output.Set(MediaTypeAttributeKeys.Subtype, Subtype(_codec));
            output.Set(MediaTypeAttributeKeys.AvgBitrate, (uint)settings.BitrateKbps * 1000u);
            MediaFactory.MFSetAttributeSize(output, MediaTypeAttributeKeys.FrameSize, (uint)_width, (uint)_height);
            MediaFactory.MFSetAttributeRatio(output, MediaTypeAttributeKeys.FrameRate, (uint)_fps, 1);
            MediaFactory.MFSetAttributeRatio(output, MediaTypeAttributeKeys.PixelAspectRatio, 1, 1);
            output.Set(MediaTypeAttributeKeys.InterlaceMode, (uint)VideoInterlaceMode.Progressive);
            output.Set(MediaTypeAttributeKeys.Mpeg2Profile, Profile);
            output.Set(MediaTypeAttributeKeys.MaxKeyframeSpacing, EncoderTuning.GopSize);
            SetColour(output);
            _transform.SetOutputType(0, output, 0);
        }

        using (var input = MediaFactory.MFCreateMediaType())
        {
            input.Set(MediaTypeAttributeKeys.MajorType, MediaTypeGuids.Video);
            input.Set(MediaTypeAttributeKeys.Subtype, VideoFormatGuids.NV12);
            MediaFactory.MFSetAttributeSize(input, MediaTypeAttributeKeys.FrameSize, (uint)_width, (uint)_height);
            MediaFactory.MFSetAttributeRatio(input, MediaTypeAttributeKeys.FrameRate, (uint)_fps, 1);
            MediaFactory.MFSetAttributeRatio(input, MediaTypeAttributeKeys.PixelAspectRatio, 1, 1);
            input.Set(MediaTypeAttributeKeys.InterlaceMode, (uint)VideoInterlaceMode.Progressive);
            if (!_isHardware) input.Set(MediaTypeAttributeKeys.DefaultStride, (uint)_width);
            SetColour(input);
            _transform.SetInputType(0, input, 0);
        }
        CaptureSequenceHeader();
    }

    private static void SetColour(IMFMediaType type)
    {
        type.Set(MediaTypeAttributeKeys.VideoPrimaries, (uint)VideoPrimaries.Bt709);
        type.Set(MediaTypeAttributeKeys.TransferFunction, (uint)VideoTransferFunction.FuncSRGB);
        type.Set(MediaTypeAttributeKeys.YuvMatrix, (uint)VideoTransferMatrix.Bt709);
        type.Set(MediaTypeAttributeKeys.VideoNominalRange, 2u); // MFNominalRange_16_235
    }

    /// <summary>Keeps <c>MF_MT_MPEG_SEQUENCE_HEADER</c> parsed into parameter sets for keyframes that arrive without them.</summary>
    private void CaptureSequenceHeader()
    {
        try
        {
            using var current = _transform.GetOutputCurrentType(0);
            if (current.GetBlobSize(MediaTypeAttributeKeys.MpegSequenceHeader, out var size).Success && size > 0)
            {
                var blob = current.GetBlob(MediaTypeAttributeKeys.MpegSequenceHeader);
                var parsed = AnnexB.ExtractParameterSets(blob, _codec);
                _sequenceHeaderSets = parsed.Count > 0 ? parsed : null;
            }
        }
        catch (SharpGenException)
        {
        }
    }

    private static IMFAttributes? TransformAttributes(IMFTransform transform)
    {
        try { return transform.Attributes; }
        catch (SharpGenException) { return null; }
    }

    private static string FriendlyName(IMFActivate activate, string fallback)
    {
        try { return activate.GetString(TransformAttributeKeys.MftFriendlyNameAttribute); }
        catch (SharpGenException) { return fallback; }
    }

    // ---- input ----

    /// <summary>A lost GPU counts as free: the encode then fails with the reason, and the session starts over.</summary>
    private bool HasFreeTexture()
    {
        try
        {
            return _converter.EnsureFreeOutput(_isInUse);
        }
        catch (Exception) when (_gpu.IsLost)
        {
            return true;
        }
    }

    /// <summary>
    /// Whether the encoder may still read <paramref name="nv12"/>: its frame hasn't come out yet
    /// (including one given up on), or the encoder kept a reference past that, as some drivers do. One
    /// kept for <see cref="HeldTextureLimit"/> no longer counts: the encoder keeps that sample, and the
    /// texture gets a new one, counted from the references it has now.
    /// </summary>
    private bool IsInUse(ID3D11Texture2D nv12)
    {
        lock (_lock)
        {
            foreach (var pending in _pending)
            {
                if (ReferenceEquals(pending.Texture, nv12)) return true;
            }
            if (!_gpuSamples.TryGetValue(nv12.NativePointer, out var sample)) return false;
            if (!sample.IsHeld)
            {
                sample.HeldSince = null;
                return false;
            }
            var now = Environment.TickCount64;
            sample.HeldSince ??= now;
            if (now - sample.HeldSince < HeldTextureLimit.TotalMilliseconds) return true;
            _gpuSamples.Remove(nv12.NativePointer);
            sample.Dispose();
            if (!_warnedAboutHeldTextures)
            {
                _warnedAboutHeldTextures = true;
                _log.LogInformation("{Name} keeps references to its input for good; no longer waiting for them", _name);
            }
            return false;
        }
    }

    private IMFSample GetOrCreateGpuSample(ID3D11Texture2D nv12)
    {
        lock (_lock)
        {
            if (_gpuSamples.TryGetValue(nv12.NativePointer, out var cached)) return cached.Sample;
        }
        var buffer = MediaFactory.MFCreateDXGISurfaceBuffer(typeof(ID3D11Texture2D).GUID, nv12, 0, false);
        try
        {
            using (var dxgi = buffer.QueryInterfaceOrNull<IMF2DBuffer>())
            {
                if (dxgi is not null) buffer.CurrentLength = dxgi.ContiguousLength;
            }
            var sample = MediaFactory.MFCreateSample();
            sample.AddBuffer(buffer);
            lock (_lock) _gpuSamples[nv12.NativePointer] = new GpuSample(sample, buffer, nv12);
            return sample;
        }
        catch
        {
            buffer.Dispose();
            throw;
        }
    }

    private unsafe IMFSample SystemMemorySample(ID3D11Texture2D nv12)
    {
        _staging ??= _gpu.Device.CreateTexture2D(new Texture2DDescription(Format.NV12, (uint)_width, (uint)_height, 1, 1, BindFlags.None,
                                                                            ResourceUsage.Staging, CpuAccessFlags.Read, 1, 0, ResourceOptionFlags.None));
        var length = _width * _height * 3 / 2;
        var buffer = MediaFactory.MFCreateMemoryBuffer(length);
        try
        {
            using (_gpu.LockContext())
            {
                _gpu.Context.CopyResource(_staging, nv12);
                var mapped = _gpu.Context.Map(_staging, 0, MapMode.Read, Vortice.Direct3D11.MapFlags.None);
                try
                {
                    buffer.Lock(out var destination, out _, out _);
                    try
                    {
                        var source = (byte*)mapped.DataPointer;
                        var target = (byte*)destination;
                        var pitch = (int)mapped.RowPitch;
                        if (pitch == _width)
                        {
                            Buffer.MemoryCopy(source, target, length, length);
                        }
                        else
                        {
                            for (var row = 0; row < _height; row++)
                                Buffer.MemoryCopy(source + (long)row * pitch, target + (long)row * _width, _width, _width);
                            var chroma = source + (long)pitch * _height;
                            var chromaTarget = target + (long)_width * _height;
                            for (var row = 0; row < _height / 2; row++)
                                Buffer.MemoryCopy(chroma + (long)row * pitch, chromaTarget + (long)row * _width, _width, _width);
                        }
                    }
                    finally
                    {
                        buffer.Unlock();
                    }
                }
                finally
                {
                    _gpu.Context.Unmap(_staging, 0);
                }
            }
            buffer.CurrentLength = length;
            var sample = MediaFactory.MFCreateSample();
            sample.AddBuffer(buffer);
            return sample;
        }
        finally
        {
            buffer.Dispose();
        }
    }

    private void ForceKeyframe()
    {
        if (_codecApi is null) return;
        var hr = _codecApi.SetValue(CodecApiKeys.AVEncVideoForceKeyFrame, CodecVariant.FromUInt32(1));
        if (hr < 0) _log.LogWarning("{Name}: AVEncVideoForceKeyFrame refused (0x{Hr:X8})", _name, hr);
    }

    private unsafe int ProcessInput(IMFSample sample)
    {
        var fn = (delegate* unmanaged[Stdcall]<nint, uint, nint, uint, int>)(*(void***)_transform.NativePointer)[24];
        return fn(_transform.NativePointer, 0, sample.NativePointer, 0);
    }

    private void FailInput(int hr, long encodeId)
    {
        // The frame never went in: answer it now so the core's one-in-flight accounting holds.
        lock (_lock)
        {
            foreach (var pending in _pending)
            {
                if (pending.EncodeId == encodeId) pending.Abandoned = true; // this input, not the newest
            }
            _forceNextKeyframe = true;
        }
        _log.LogWarning("{Name}: ProcessInput failed (0x{Hr:X8}); frame skipped", _name, hr);
        if (hr == MF_E_NOTACCEPTING && _isAsync) _needInput.Release(); // it will ask again
        _sink?.OnFrameSkipped(encodeId);
    }

    // ---- output ----

    [StructLayout(LayoutKind.Sequential)]
    private struct OutputDataBuffer
    {
        public uint StreamId;
        public nint Sample;
        public uint Status;
        public nint Events;
    }

    private unsafe int ProcessOutput(ref OutputDataBuffer buffer)
    {
        var fn = (delegate* unmanaged[Stdcall]<nint, uint, uint, OutputDataBuffer*, uint*, int>)(*(void***)_transform.NativePointer)[25];
        uint status = 0;
        fixed (OutputDataBuffer* pointer = &buffer) return fn(_transform.NativePointer, 0, 1, pointer, &status);
    }

    private void EventLoop()
    {
        while (!_disposed)
        {
            IMFMediaEvent mediaEvent;
            try
            {
                mediaEvent = _events!.GetEvent(0);
            }
            catch (SharpGenException ex)
            {
                if (!_disposed && ex.ResultCode.Code != MF_E_SHUTDOWN) ReportError(ex);
                return;
            }
            using (mediaEvent)
            {
                try
                {
                    switch (mediaEvent.EventType)
                    {
                        case MediaEventTypes.TransformNeedInput:
                            _needInput.Release();
                            InputReady?.Invoke();
                            break;
                        case MediaEventTypes.TransformHaveOutput:
                            DrainOne();
                            break;
                        case MediaEventTypes.Error:
                            ReportError(new COMException($"{_name} reported an error", mediaEvent.Status.Code));
                            break;
                    }
                }
                catch (Exception ex)
                {
                    if (!_disposed) ReportError(ex);
                }
            }
        }
    }

    private void DrainOne()
    {
        for (var attempt = 0; attempt < 3; attempt++)
        {
            var buffer = new OutputDataBuffer();
            var hr = ProcessOutput(ref buffer);
            if (buffer.Events != 0) Marshal.Release(buffer.Events);
            if (hr == MF_E_TRANSFORM_STREAM_CHANGE)
            {
                if (buffer.Sample != 0) Marshal.Release(buffer.Sample);
                Renegotiate();
                continue;
            }
            if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) return;
            if (hr < 0)
            {
                if (buffer.Sample != 0) Marshal.Release(buffer.Sample);
                throw new COMException($"{_name}: ProcessOutput failed", hr);
            }
            if (buffer.Sample == 0) return;
            using var sample = new IMFSample(buffer.Sample);
            Deliver(sample);
            return;
        }
    }

    private void DrainSync()
    {
        while (!_disposed)
        {
            var buffer = new OutputDataBuffer();
            if (!_outputProvidesSamples)
            {
                if (_syncOutputSample is null || _syncOutputBuffer is null)
                {
                    _syncOutputBuffer = MediaFactory.MFCreateMemoryBuffer(_outputBufferSize);
                    _syncOutputSample = MediaFactory.MFCreateSample();
                    _syncOutputSample.AddBuffer(_syncOutputBuffer);
                }
                _syncOutputSample.DeleteAllItems();
                _syncOutputBuffer.CurrentLength = 0;
                buffer.Sample = _syncOutputSample.NativePointer;
            }
            var hr = ProcessOutput(ref buffer);
            if (buffer.Events != 0) Marshal.Release(buffer.Events);
            if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) return;
            if (hr == MF_E_TRANSFORM_STREAM_CHANGE)
            {
                Renegotiate();
                continue;
            }
            if (hr < 0) throw new COMException($"{_name}: ProcessOutput failed", hr);
            if (!_outputProvidesSamples)
            {
                Deliver(_syncOutputSample!);
            }
            else if (buffer.Sample != 0)
            {
                using var provided = new IMFSample(buffer.Sample);
                Deliver(provided);
            }
        }
    }

    private void Renegotiate()
    {
        using var type = _transform.GetOutputAvailableType(0, 0);
        _transform.SetOutputType(0, type, 0);
        var info = _transform.GetOutputStreamInfo(0);
        _outputProvidesSamples = (info.Flags & 0x100) != 0 || (info.Flags & 0x200) != 0;
        var needed = Math.Max(info.Size, _width * _height * 3 / 2);
        if (needed > _outputBufferSize)
        {
            _outputBufferSize = needed;
            _syncOutputSample?.Dispose();
            _syncOutputSample = null;
            _syncOutputBuffer?.Dispose();
            _syncOutputBuffer = null;
        }
        CaptureSequenceHeader();
        _log.LogDebug("{Name}: output type renegotiated", _name);
    }

    private unsafe void Deliver(IMFSample sample)
    {
        var sampleTime = sample.SampleTime;
        var hasCleanPoint = sample.GetUInt32(MFSampleExtension_CleanPoint, out var clean).Success;
        var cleanPoint = hasCleanPoint && clean != 0;

        // Single-pass SIMD Annex-B → pooled AVCC wire buffer directly from the locked MF output
        // buffer (reserving 33 leading bytes for Frame + VideoFrame headers). Eliminates all
        // intermediate LOH bitstream copies and skips redundant P-frame HasKeyframe scans.
        PooledAccessUnit pooled;
        List<int>? firstFrameTypes = null;
        int rawLength;
        using (var contiguous = sample.ConvertToContiguousBuffer())
        {
            contiguous.Lock(out var pointer, out _, out rawLength);
            try
            {
                if (rawLength <= 0) return;
                var rawSpan = new ReadOnlySpan<byte>((void*)pointer, rawLength);
                if (Volatile.Read(ref _framesOut) == 0) firstFrameTypes = NalUnits.Types(rawSpan, _codec);
                pooled = AnnexB.ToPooledAvcc(rawSpan, _codec, prefixOffset: VideoFrame.WireHeaderLength, keyframeHint: cleanPoint);
            }
            finally
            {
                contiguous.Unlock();
            }
        }
        if (pooled.AvccLength == 0)
        {
            pooled.Dispose();
            return;
        }

        List<long>? skipped = null;
        Pending? match = null;
        var rewroteTime = false;
        lock (_lock)
        {
            if (_pending.Any(p => p.SampleTime == sampleTime))
            {
                while (_pending.Peek().SampleTime != sampleTime)
                {
                    var gone = _pending.Dequeue();
                    if (!gone.Abandoned) (skipped ??= []).Add(gone.EncodeId);
                }
                match = _pending.Dequeue();
            }
            else if (_pending.Count > 0)
            {
                // The MFT rewrote the timestamp: with no reordering, outputs come in input order.
                match = _pending.Dequeue();
                rewroteTime = true;
            }
            if (skipped is not null) _forceNextKeyframe = true;
        }
        if (rewroteTime && !_warnedAboutTimes)
        {
            _warnedAboutTimes = true;
            _log.LogInformation("{Name} changes sample times; matching its output to input by order", _name);
        }
        if (skipped is not null)
        {
            foreach (var encodeId in skipped) _sink?.OnFrameSkipped(encodeId);
        }

        if (match is null || match.Abandoned)
        {
            // An answer to a frame already reported skipped, or one we never sent: drop it, and make
            // the next frame an IDR so the client never decodes against a missing reference.
            pooled.Dispose();
            lock (_lock) _forceNextKeyframe = true;
            return;
        }

        var isKeyframe = pooled.IsKeyframe;
        IReadOnlyList<byte[]>? parameterSets = null;
        if (isKeyframe)
        {
            parameterSets = pooled.ParameterSets(_codec);
            if (parameterSets is null && _sequenceHeaderSets is { Count: > 0 } fallback)
            {
                // Merge any inline sets with the sequence-header fallback so all required sets are present.
                var merged = new List<byte[]>(_codec == VideoCodec.Hevc ? 3 : 2);
                if (pooled.Vps is not null) merged.Add(pooled.Vps);
                if (pooled.Sps is not null) merged.Add(pooled.Sps);
                if (pooled.Pps is not null) merged.Add(pooled.Pps);
                foreach (var set in fallback)
                {
                    var type = NalType.Of(set, _codec);
                    if (!merged.Exists(m => NalType.Of(m, _codec) == type)) merged.Add(set);
                }
                parameterSets = merged;
            }
        }

        if (Interlocked.Increment(ref _framesOut) == 1 && firstFrameTypes is not null)
            _log.LogInformation("{Name}: first frame {Bytes} bytes, NAL types [{Types}]", _name, rawLength, string.Join(",", firstFrameTypes));
        var sink = _sink;
        if (sink is null)
        {
            pooled.Dispose();
            return;
        }
        sink.OnFrame(match.EncodeId, new EncodedFrame
        {
            Data = pooled.Avcc,
            Format = NalFormat.Avcc,
            WireBuffer = pooled.Buffer,
            ParameterSets = parameterSets,
            IsKeyframe = isKeyframe,
            CaptureNanos = match.CaptureNanos,
            Width = _width,
            Height = _height,
        });
    }

    private void CheckForStall()
    {
        var now = Environment.TickCount64;
        List<long>? abandoned = null;
        lock (_lock)
        {
            foreach (var pending in _pending)
            {
                if (pending.Abandoned || now - pending.QueuedAt < StallLimit.TotalMilliseconds) continue;
                pending.Abandoned = true;
                (abandoned ??= []).Add(pending.EncodeId);
            }
            if (abandoned is not null) _forceNextKeyframe = true;
        }
        if (abandoned is null) return;
        _log.LogWarning("{Name}: {Count} frame(s) got no output within {Limit} s; reported skipped", _name, abandoned.Count, StallLimit.TotalSeconds);
        foreach (var encodeId in abandoned) _sink?.OnFrameSkipped(encodeId);
    }

    private void ReportError(Exception error)
    {
        if (_disposed) return;
        _log.LogError(error, "{Name} failed", _name);
        _sink?.OnError(error);
    }
}
