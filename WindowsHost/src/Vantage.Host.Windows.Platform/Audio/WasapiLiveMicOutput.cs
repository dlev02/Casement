using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Microsoft.Extensions.Logging;
using Vantage.Protocol.Host;
using Vantage.Protocol.Messages;

namespace Vantage.Host.Windows.Audio;

/// <summary>An active WASAPI render endpoint that Live Mic can write into.</summary>
/// <param name="Id">The <c>IMMDevice::GetId</c> string saved in <c>HostSettings.LiveMicDeviceId</c>.</param>
/// <param name="Name">The endpoint's friendly name.</param>
/// <param name="LooksVirtual">True when the name matches a common virtual audio cable driver.</param>
public sealed record AudioRenderEndpoint(string Id, string Name, bool LooksVirtual);

/// <summary>
/// Single-writer WASAPI render output driving a user-chosen virtual audio cable at 48 kHz Float32
/// (mirroring Mac <c>VirtualMicOutput</c>). Incoming 48 kHz or 16 kHz mono PCM16LE packets are
/// converted to 48 kHz Float32 (3× linear interpolation across packet boundaries for 16 kHz) and
/// pushed into a pre-allocated lock-free SPSC ring buffer. The real-time MTA render thread performs
/// zero allocations, zero locks, and zero logging, and writes silence immediately on underrun,
/// stale packets (&gt; 500 ms), stop, lock, disconnect, or settings change.
/// </summary>
[SupportedOSPlatform("windows10.0.19041.0")]
public sealed class WasapiLiveMicOutput : ILiveMicOutput, IDisposable
{
    public const int OutputSampleRate = 48_000;
    private const int RingCapacity = 24_000; // 500 ms at 48 kHz
    private const int MaxBufferedFrames = 7_680; // 160 ms jitter cushion
    private const long StaleTimeoutTicks = 500; // 500 ms checked via Stopwatch frequency
    private const long BufferDuration100ns = 200_000; // 20 ms
    private const string MissingCableMessage = "Choose a virtual audio cable in Casement Host Settings on this PC.";
    private const string BusyMessage = "Another device is using Live Mic right now.";
    private const string UnavailableMessage = "The selected virtual audio cable isn't available on this PC.";

    private static readonly string[] s_virtualKeywords =
    [
        "vb-audio",
        "vb-cable",
        "cable input",
        "voicemeeter",
        "virtual audio",
        "steam streaming microphone",
        "steelseries sonar",
        "elgato virtual audio",
        "virtual cable",
        "obs virtual",
    ];

    private readonly Func<string?> _getDeviceId;
    private readonly ILogger _log;
    private readonly Lock _lock = new();
    private readonly Dictionary<Guid, Action<LiveMicStatus>> _subscribers = [];
    private readonly float[] _scratch = new float[12_288];
    private Lease? _lease;
    private RenderSession? _render;
    private float _prevSample16k;
    private bool _hasPrevSample16k;
    private bool _disposed;

    /// <summary>Creates the output backed by <paramref name="getDeviceId"/> (<c>HostSettings.LiveMicDeviceId</c>).</summary>
    public WasapiLiveMicOutput(Func<string?> getDeviceId, ILoggerFactory logging)
    {
        _getDeviceId = getDeviceId;
        _log = logging.CreateLogger("Vantage.Audio");
    }

    /// <summary>Lists active WASAPI render endpoints, with virtual audio cables sorted first.</summary>
    public static IReadOnlyList<AudioRenderEndpoint> ListRenderEndpoints()
    {
        try
        {
            return Mta.Run(EnumerateRenderEndpoints);
        }
        catch (Exception ex) when (ex is COMException or DllNotFoundException or EntryPointNotFoundException)
        {
            return [];
        }
    }

    /// <summary>True when an endpoint name looks like a virtual audio cable.</summary>
    public static bool LooksLikeVirtualCable(string name)
    {
        foreach (var keyword in s_virtualKeywords)
        {
            if (name.Contains(keyword, StringComparison.OrdinalIgnoreCase)) return true;
        }
        return false;
    }

    /// <inheritdoc />
    public LiveMicStatus Status(Guid holder)
    {
        Lease? active;
        lock (_lock) active = _lease;
        if (active is { } current)
        {
            return current.Holder == holder
                ? new LiveMicStatus { State = LiveMicState.Active, StreamId = current.StreamId }
                : new LiveMicStatus { State = LiveMicState.Busy, Message = BusyMessage };
        }
        return IdleStatus(_getDeviceId());
    }

    /// <inheritdoc />
    public LiveMicStatus Start(Guid streamId, Guid holder)
    {
        var deviceId = _getDeviceId();
        if (string.IsNullOrWhiteSpace(deviceId))
            return new LiveMicStatus { State = LiveMicState.DriverMissing, Message = MissingCableMessage };

        RenderSession? oldRender = null;
        lock (_lock)
        {
            if (_disposed)
                return new LiveMicStatus { State = LiveMicState.Unavailable, Message = UnavailableMessage };
            if (_lease is { } existing)
            {
                if (existing.Holder != holder)
                    return new LiveMicStatus { State = LiveMicState.Busy, Message = BusyMessage };
                if (existing.StreamId == streamId && _render is not null)
                    return new LiveMicStatus { State = LiveMicState.Active, StreamId = streamId };
                oldRender = DetachRenderLocked();
            }
        }
        // Stop the old render thread before resetting or reusing the SPSC ring buffer.
        oldRender?.Dispose();

        RenderSession? newRender;
        List<Action<LiveMicStatus>> notifyBusy = [];
        lock (_lock)
        {
            if (_disposed)
                return new LiveMicStatus { State = LiveMicState.Unavailable, Message = UnavailableMessage };
            if (_lease is { } raced)
            {
                return raced.Holder != holder
                    ? new LiveMicStatus { State = LiveMicState.Busy, Message = BusyMessage }
                    : new LiveMicStatus { State = LiveMicState.Active, StreamId = raced.StreamId };
            }
            _prevSample16k = 0;
            _hasPrevSample16k = false;
            var ring = new LiveMicRingBuffer(RingCapacity, MaxBufferedFrames, StaleTimeoutTicks);
            ring.SetActive(true);
            newRender = new RenderSession(this, deviceId, streamId, ring, _log);
            _lease = new Lease(holder, streamId, deviceId);
            _render = newRender;
        }

        // Wait outside _lock so teardown or failure notifications never deadlock.
        var failure = newRender.WaitStarted(TimeSpan.FromSeconds(3));
        if (failure is not null)
        {
            lock (_lock)
            {
                if (ReferenceEquals(_render, newRender))
                {
                    newRender.Ring.SetActive(false);
                    _render = null;
                    _lease = null;
                }
            }
            newRender.Dispose();
            return new LiveMicStatus { State = LiveMicState.Unavailable, StreamId = streamId, Message = failure };
        }

        var currentDeviceId = _getDeviceId();
        var abortedDuringStart = false;
        lock (_lock)
        {
            var stillValid = !_disposed
                && ReferenceEquals(_render, newRender)
                && _lease is { } active
                && active.Holder == holder
                && string.Equals(currentDeviceId, deviceId, StringComparison.OrdinalIgnoreCase);
            if (!stillValid)
            {
                if (ReferenceEquals(_render, newRender))
                {
                    newRender.Ring.SetActive(false);
                    _render = null;
                    _lease = null;
                }
                abortedDuringStart = true;
            }
            else
            {
                foreach (var (id, callback) in _subscribers)
                {
                    if (id != holder) notifyBusy.Add(callback);
                }
            }
        }
        if (abortedDuringStart)
        {
            newRender.Dispose();
            var fallback = IdleStatus(_getDeviceId());
            return new LiveMicStatus { State = fallback.State, StreamId = streamId, Message = fallback.Message };
        }
        var busy = new LiveMicStatus { State = LiveMicState.Busy, Message = BusyMessage };
        foreach (var callback in notifyBusy) callback(busy);
        _log.LogInformation("live mic started (stream {StreamId})", streamId);
        return new LiveMicStatus { State = LiveMicState.Active, StreamId = streamId };
    }

    /// <inheritdoc />
    public void Write(LiveMicAudio audio, Guid holder)
    {
        if (audio.Pcm16.Length < 2 || (audio.Pcm16.Length & 1) != 0) return;
        if (audio.SampleRate != 48_000 && audio.SampleRate != 16_000) return;
        lock (_lock)
        {
            if (_render is null || _lease is not { } active || active.Holder != holder || active.StreamId != audio.StreamId)
                return;
            var count = ConvertTo48kFloat(audio.Pcm16.Span, audio.SampleRate);
            if (count > 0) _render.Ring.Push(_scratch.AsSpan(0, count));
        }
    }

    /// <inheritdoc />
    public void Stop(Guid? streamId, Guid holder)
    {
        RenderSession? detached = null;
        List<Action<LiveMicStatus>> notify = [];
        lock (_lock)
        {
            if (_lease is not { } active || active.Holder != holder) return;
            if (streamId is { } expected && active.StreamId != expected) return;
            _log.LogInformation("live mic stopped (stream {StreamId})", active.StreamId);
            detached = DetachRenderLocked();
            foreach (var (id, callback) in _subscribers)
            {
                if (id != holder) notify.Add(callback);
            }
        }
        detached?.Dispose();
        if (notify.Count > 0)
        {
            var refreshed = IdleStatus(_getDeviceId());
            foreach (var callback in notify) callback(refreshed);
        }
    }

    /// <inheritdoc />
    public void SessionEnded(Guid holder)
    {
        Unsubscribe(holder);
        Stop(null, holder);
    }

    /// <inheritdoc />
    public void Subscribe(Guid holder, Action<LiveMicStatus> onChange)
    {
        lock (_lock) _subscribers[holder] = onChange;
    }

    /// <inheritdoc />
    public void Unsubscribe(Guid holder)
    {
        lock (_lock) _subscribers.Remove(holder);
    }

    /// <summary>
    /// Tears down an active render stream if <c>LiveMicDeviceId</c> changed and broadcasts the
    /// refreshed <see cref="LiveMicStatus"/> to every subscriber.
    /// </summary>
    public void NotifyConfigurationChanged()
    {
        var currentDeviceId = _getDeviceId();
        RenderSession? detached = null;
        List<(Guid Id, Action<LiveMicStatus> Callback)> subscribers;
        lock (_lock)
        {
            if (_lease is { } active && !string.Equals(active.DeviceId, currentDeviceId, StringComparison.OrdinalIgnoreCase))
            {
                _log.LogInformation("live mic device changed; stopping active stream {StreamId}", active.StreamId);
                detached = DetachRenderLocked();
            }
            subscribers = [.. _subscribers.Select(pair => (pair.Key, pair.Value))];
        }
        detached?.Dispose();
        if (subscribers.Count == 0) return;

        Lease? stillActive;
        lock (_lock) stillActive = _lease;
        var idle = stillActive is null ? IdleStatus(currentDeviceId) : null;
        foreach (var (id, callback) in subscribers)
        {
            var status = stillActive is { } active
                ? active.Holder == id
                    ? new LiveMicStatus { State = LiveMicState.Active, StreamId = active.StreamId }
                    : new LiveMicStatus { State = LiveMicState.Busy, Message = BusyMessage }
                : idle!;
            callback(status);
        }
    }

    /// <inheritdoc />
    public void Dispose()
    {
        RenderSession? detached;
        lock (_lock)
        {
            _disposed = true;
            detached = DetachRenderLocked();
            _subscribers.Clear();
        }
        detached?.Dispose();
    }

    private RenderSession? DetachRenderLocked()
    {
        _prevSample16k = 0;
        _hasPrevSample16k = false;
        var detached = _render;
        detached?.Ring.SetActive(false);
        _render = null;
        _lease = null;
        return detached;
    }

    private void OnRenderFailed(RenderSession session, string reason)
    {
        List<Action<LiveMicStatus>> notify;
        Guid streamId;
        lock (_lock)
        {
            if (!ReferenceEquals(_render, session)) return;
            session.Ring.SetActive(false);
            _prevSample16k = 0;
            _hasPrevSample16k = false;
            streamId = _lease?.StreamId ?? session.StreamId;
            _render = null;
            _lease = null;
            notify = [.. _subscribers.Values];
        }
        _log.LogWarning("live mic stream {StreamId} lost its audio device: {Reason}", streamId, reason);
        var status = new LiveMicStatus { State = LiveMicState.Unavailable, StreamId = streamId, Message = UnavailableMessage };
        foreach (var callback in notify) callback(status);
        // Publish a refreshed streamless status too if the endpoint comes right back so the UI isn't stuck disabled.
        var refreshed = IdleStatus(_getDeviceId());
        if (refreshed.State == LiveMicState.Ready)
        {
            foreach (var callback in notify) callback(refreshed);
        }
    }

    private int ConvertTo48kFloat(ReadOnlySpan<byte> pcm16, uint sampleRate)
    {
        var samples = pcm16.Length / 2;
        if (sampleRate == 48_000)
        {
            var count = Math.Min(samples, _scratch.Length);
            for (var i = 0; i < count; i++)
            {
                var value = (short)(pcm16[i * 2] | (pcm16[i * 2 + 1] << 8));
                _scratch[i] = Math.Clamp(value / 32768.0f, -1.0f, 1.0f);
            }
            return count;
        }

        // 16 kHz -> 48 kHz (3× linear interpolation across packet boundaries).
        var maxIn = Math.Min(samples, _scratch.Length / 3);
        var prev = _hasPrevSample16k ? _prevSample16k : 0f;
        var outIndex = 0;
        for (var i = 0; i < maxIn; i++)
        {
            var value = (short)(pcm16[i * 2] | (pcm16[i * 2 + 1] << 8));
            var cur = Math.Clamp(value / 32768.0f, -1.0f, 1.0f);
            if (!_hasPrevSample16k && i == 0)
            {
                prev = cur;
                _hasPrevSample16k = true;
            }
            _scratch[outIndex++] = prev + (cur - prev) * (1.0f / 3.0f);
            _scratch[outIndex++] = prev + (cur - prev) * (2.0f / 3.0f);
            _scratch[outIndex++] = cur;
            prev = cur;
        }
        _prevSample16k = prev;
        return outIndex;
    }

    private static LiveMicStatus IdleStatus(string? deviceId)
    {
        if (string.IsNullOrWhiteSpace(deviceId))
            return new LiveMicStatus { State = LiveMicState.DriverMissing, Message = MissingCableMessage };
        return EndpointExists(deviceId)
            ? new LiveMicStatus { State = LiveMicState.Ready }
            : new LiveMicStatus { State = LiveMicState.Unavailable, Message = UnavailableMessage };
    }

    private static bool EndpointExists(string deviceId)
    {
        try
        {
            return Mta.Run(() =>
            {
                var enumerator = Wasapi.CreateEnumerator();
                nint device = 0;
                try
                {
                    return Wasapi.GetDevice(enumerator, deviceId, out device) >= 0 && device != 0;
                }
                finally
                {
                    Wasapi.Release(ref device);
                    Wasapi.Release(ref enumerator);
                }
            });
        }
        catch (Exception ex) when (ex is COMException or DllNotFoundException or EntryPointNotFoundException)
        {
            return false;
        }
    }

    private static unsafe IReadOnlyList<AudioRenderEndpoint> EnumerateRenderEndpoints()
    {
        var enumerator = Wasapi.CreateEnumerator();
        nint collection = 0;
        var endpoints = new List<AudioRenderEndpoint>();
        try
        {
            if (Wasapi.EnumAudioEndpoints(enumerator, Wasapi.eRender, Wasapi.DEVICE_STATE_ACTIVE, out collection) < 0 || collection == 0)
                return endpoints;
            if (Wasapi.GetDeviceCount(collection, out var count) < 0)
                return endpoints;
            for (uint i = 0; i < count; i++)
            {
                nint device = 0;
                try
                {
                    if (Wasapi.GetDeviceItem(collection, i, out device) < 0 || device == 0) continue;
                    var id = Wasapi.DeviceId(device);
                    if (string.IsNullOrWhiteSpace(id)) continue;
                    var name = Wasapi.FriendlyName(device);
                    if (string.IsNullOrWhiteSpace(name)) name = id;
                    endpoints.Add(new AudioRenderEndpoint(id, name, LooksLikeVirtualCable(name)));
                }
                finally
                {
                    Wasapi.Release(ref device);
                }
            }
        }
        finally
        {
            Wasapi.Release(ref collection);
            Wasapi.Release(ref enumerator);
        }
        endpoints.Sort((a, b) =>
        {
            var virt = b.LooksVirtual.CompareTo(a.LooksVirtual);
            return virt != 0 ? virt : StringComparer.CurrentCultureIgnoreCase.Compare(a.Name, b.Name);
        });
        return endpoints;
    }

    private readonly record struct Lease(Guid Holder, Guid StreamId, string DeviceId);

    /// <summary>One running MTA render thread targeting a single WASAPI render endpoint.</summary>
    private sealed class RenderSession : IDisposable
    {
        private readonly WasapiLiveMicOutput _owner;
        private readonly string _deviceId;
        private readonly ILogger _log;
        private readonly Lock _readyLock = new();
        private readonly AutoResetEvent _ready = new(false);
        private bool _readyDisposed;
        private readonly TaskCompletionSource<string?> _started = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private readonly Thread _thread;
        private volatile bool _stopping;
        private int _disposed;

        public RenderSession(WasapiLiveMicOutput owner, string deviceId, Guid streamId, LiveMicRingBuffer ring, ILogger log)
        {
            _owner = owner;
            _deviceId = deviceId;
            StreamId = streamId;
            Ring = ring;
            _log = log;
            _thread = new Thread(Run) { IsBackground = true, Name = "Vantage live mic output", Priority = ThreadPriority.AboveNormal };
            _thread.SetApartmentState(ApartmentState.MTA);
            _thread.Start();
        }

        public Guid StreamId { get; }
        public LiveMicRingBuffer Ring { get; }

        public string? WaitStarted(TimeSpan timeout) =>
            _started.Task.Wait(timeout) ? _started.Task.Result : "Timed out opening the selected virtual audio cable.";

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
            _stopping = true;
            lock (_readyLock)
            {
                if (!_readyDisposed) _ready.Set();
            }
            _thread.Join(TimeSpan.FromSeconds(2));
        }

        private unsafe void Run()
        {
            using var com = Mta.Enter();
            nint enumerator = 0, device = 0, client = 0, render = 0;
            try
            {
                enumerator = Wasapi.CreateEnumerator();
                if (Wasapi.GetDevice(enumerator, _deviceId, out device) < 0 || device == 0)
                {
                    _started.TrySetResult(UnavailableMessage);
                    return;
                }
                Wasapi.Check(Wasapi.ActivateAudioClient(device, out client), "IMMDevice::Activate(IAudioClient)");

                var channels = 2;
                uint channelMask = 0x3;
                if (Wasapi.GetMixFormat(client, out var mix) >= 0 && mix != null)
                {
                    try
                    {
                        channels = Math.Clamp((int)mix->Channels, 1, 8);
                        channelMask = mix->FormatTag == Wasapi.WAVE_FORMAT_EXTENSIBLE && mix->ExtraSize >= 22
                            ? mix->ChannelMask
                            : DefaultChannelMask(channels);
                    }
                    finally
                    {
                        Wasapi.CoTaskMemFree((nint)mix);
                    }
                }

                const uint flags = Wasapi.AUDCLNT_STREAMFLAGS_EVENTCALLBACK
                                 | Wasapi.AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
                                 | Wasapi.AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
                var format = Float48Format((ushort)channels, channelMask);
                var initHr = Wasapi.Initialize(client, flags, BufferDuration100ns, &format);
                if (initHr < 0 && channels != 2)
                {
                    channels = 2;
                    channelMask = 0x3;
                    Wasapi.Release(ref client);
                    Wasapi.Check(Wasapi.ActivateAudioClient(device, out client), "IMMDevice::Activate(IAudioClient)");
                    format = Float48Format(2, 0x3);
                    initHr = Wasapi.Initialize(client, flags, BufferDuration100ns, &format);
                }
                if (initHr < 0 && channels != 1)
                {
                    channels = 1;
                    channelMask = 0x4;
                    Wasapi.Release(ref client);
                    Wasapi.Check(Wasapi.ActivateAudioClient(device, out client), "IMMDevice::Activate(IAudioClient)");
                    format = Float48Format(1, 0x4);
                    initHr = Wasapi.Initialize(client, flags, BufferDuration100ns, &format);
                }
                Wasapi.Check(initHr, "IAudioClient::Initialize(live mic)");
                Wasapi.Check(Wasapi.GetBufferSize(client, out var bufferFrames), "IAudioClient::GetBufferSize");
                Wasapi.Check(Wasapi.SetEventHandle(client, _ready.SafeWaitHandle.DangerousGetHandle()), "IAudioClient::SetEventHandle");
                Wasapi.Check(Wasapi.GetRenderClient(client, out render), "IAudioClient::GetService(IAudioRenderClient)");

                // Prime with silence before starting so the cable never plays uninitialized memory.
                if (Wasapi.RenderGetBuffer(render, bufferFrames, out var initial) >= 0)
                    Wasapi.RenderReleaseBuffer(render, bufferFrames, Wasapi.AUDCLNT_BUFFERFLAGS_SILENT);

                Wasapi.Check(Wasapi.Start(client), "IAudioClient::Start");
                _started.TrySetResult(null);

                while (!_stopping)
                {
                    _ready.WaitOne(20);
                    if (_stopping) break;
                    Wasapi.Check(Wasapi.GetCurrentPadding(client, out var padding), "IAudioClient::GetCurrentPadding");
                    var available = bufferFrames > padding ? bufferFrames - padding : 0;
                    if (available == 0) continue;
                    Wasapi.Check(Wasapi.RenderGetBuffer(render, available, out var data), "IAudioRenderClient::GetBuffer");
                    Ring.Render((float*)data, (int)available, channels);
                    Wasapi.Check(Wasapi.RenderReleaseBuffer(render, available, 0), "IAudioRenderClient::ReleaseBuffer");
                }
            }
            catch (Exception error)
            {
                if (!_started.TrySetResult(UnavailableMessage))
                {
                    if (!_stopping)
                    {
                        var reason = error.Message;
                        _ = Task.Run(() => _owner.OnRenderFailed(this, reason));
                    }
                }
                else
                {
                    _log.LogWarning("live mic open failed: {Error}", error.Message);
                }
            }
            finally
            {
                if (client != 0) Wasapi.Stop(client);
                Wasapi.Release(ref render);
                Wasapi.Release(ref client);
                Wasapi.Release(ref device);
                Wasapi.Release(ref enumerator);
                lock (_readyLock)
                {
                    _readyDisposed = true;
                    _ready.Dispose();
                }
            }
        }

        private static uint DefaultChannelMask(int channels) => channels switch
        {
            1 => 0x4, // SPEAKER_FRONT_CENTER
            2 => 0x3, // FL | FR
            _ => (uint)((1 << channels) - 1),
        };

        private static WaveFormatExtensible Float48Format(ushort channels, uint channelMask)
        {
            var blockAlign = (ushort)(channels * sizeof(float));
            return new WaveFormatExtensible
            {
                FormatTag = Wasapi.WAVE_FORMAT_EXTENSIBLE,
                Channels = channels,
                SamplesPerSec = OutputSampleRate,
                AvgBytesPerSec = OutputSampleRate * (uint)blockAlign,
                BlockAlign = blockAlign,
                BitsPerSample = 32,
                ExtraSize = 22,
                ValidBitsPerSample = 32,
                ChannelMask = channelMask,
                SubFormat = Wasapi.KSDATAFORMAT_SUBTYPE_IEEE_FLOAT,
            };
        }
    }

    /// <summary>
    /// Strict SPSC circular buffer for mono Float32 samples between <see cref="Write"/> (sole
    /// producer of <c>_writeIndex</c>) and the WASAPI render thread (sole consumer of
    /// <c>_readIndex</c>). Zero allocations, zero locks, zero logging in <see cref="Render"/>.
    /// </summary>
    private sealed unsafe class LiveMicRingBuffer
    {
        private readonly float[] _storage;
        private readonly int _capacity;
        private readonly int _maxBufferedFrames;
        private readonly long _staleTimeoutTimestamp;
        private long _readIndex;
        private long _writeIndex;
        private int _active;
        private long _lastWriteTimestamp;

        public LiveMicRingBuffer(int capacity, int maxBufferedFrames, long staleTimeoutMs)
        {
            _storage = new float[capacity];
            _capacity = capacity;
            _maxBufferedFrames = Math.Min(maxBufferedFrames, capacity - 1);
            _staleTimeoutTimestamp = Stopwatch.Frequency * staleTimeoutMs / 1000;
        }

        public void SetActive(bool active) => Volatile.Write(ref _active, active ? 1 : 0);

        public void Push(ReadOnlySpan<float> samples)
        {
            if (samples.IsEmpty) return;
            var r = Interlocked.Read(ref _readIndex);
            var w = _writeIndex;
            var available = Math.Max(0L, w - r);
            var free = (int)Math.Max(0L, (_capacity - 1) - available);
            var count = Math.Min(samples.Length, free);
            for (var i = 0; i < count; i++)
                _storage[(int)((w + i) % _capacity)] = samples[i];
            if (count > 0) Interlocked.Exchange(ref _writeIndex, w + count);
            var now = Stopwatch.GetTimestamp();
            Interlocked.Exchange(ref _lastWriteTimestamp, now == 0 ? 1 : now);
        }

        public void Render(float* output, int frames, int channels)
        {
            if (frames <= 0 || channels <= 0) return;
            var total = frames * channels;
            var outSpan = new Span<float>(output, total);
            if (Volatile.Read(ref _active) == 0)
            {
                outSpan.Clear();
                return;
            }
            var lastWrite = Interlocked.Read(ref _lastWriteTimestamp);
            var now = Stopwatch.GetTimestamp();
            if (lastWrite == 0 || unchecked(now - lastWrite) > _staleTimeoutTimestamp)
            {
                outSpan.Clear();
                return;
            }

            var r = _readIndex;
            var w = Interlocked.Read(ref _writeIndex);
            var available = Math.Max(0L, w - r);
            if (available > _maxBufferedFrames)
            {
                r = w - _maxBufferedFrames;
                available = _maxBufferedFrames;
            }
            var toCopy = (int)Math.Min(frames, available);
            if (channels == 1)
            {
                for (var i = 0; i < toCopy; i++)
                    outSpan[i] = _storage[(int)((r + i) % _capacity)];
                if (toCopy < frames) outSpan[toCopy..].Clear();
            }
            else
            {
                for (var i = 0; i < toCopy; i++)
                {
                    var sample = _storage[(int)((r + i) % _capacity)];
                    var baseIndex = i * channels;
                    for (var c = 0; c < channels; c++)
                        outSpan[baseIndex + c] = sample;
                }
                if (toCopy < frames) outSpan[(toCopy * channels)..].Clear();
            }
            if (r + toCopy != _readIndex) Interlocked.Exchange(ref _readIndex, r + toCopy);
        }
    }
}
