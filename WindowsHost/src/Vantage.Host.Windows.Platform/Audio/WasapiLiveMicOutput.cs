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
    private const long StaleTimeoutMs = 500; // 500 ms checked via Stopwatch frequency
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
    private readonly float[] _scratch = new float[LiveMicAudio.MaxPcmBytes / 2 * 3];
    private CancellationTokenSource? _monitor;
    private LiveMicStatus? _monitoredStatus;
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
            return Mta.Run(() => EnumerateEndpoints(Wasapi.eRender));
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
        lock (_lock)
        {
            if (_lease is { } current)
                return LeasedStatus(current, holder, _monitoredStatus?.HostListening);
            if (_monitoredStatus is { } status) return status;
        }
        return IdleStatus(_getDeviceId());
    }

    private static LiveMicStatus LeasedStatus(Lease lease, Guid holder, bool? listening) =>
        lease.Holder == holder
            ? new LiveMicStatus { State = LiveMicState.Active, StreamId = lease.StreamId, HostListening = listening }
            : new LiveMicStatus { State = LiveMicState.Busy, Message = BusyMessage, HostListening = listening };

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
            var ring = new LiveMicRingBuffer(RingCapacity, MaxBufferedFrames, StaleTimeoutMs);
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
            _log.LogWarning("live mic open failed: {Error}", failure);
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
            var ring = _render.Ring;
            ring.Push(_scratch.AsSpan(0, count), Stopwatch.GetTimestamp());
            if (ring.Packets == 1)
                _log.LogInformation("live mic first packet: {Rate} Hz, {Frames} output frames, peak {Peak:F3}",
                                    audio.SampleRate, count, ring.Peak);
        }
    }

    /// <inheritdoc />
    public void Stop(Guid? streamId, Guid holder)
    {
        RenderSession? detached = null;
        List<(Guid Id, Action<LiveMicStatus> Callback)> notify = [];
        lock (_lock)
        {
            if (_lease is not { } active || active.Holder != holder) return;
            if (streamId is { } expected && active.StreamId != expected) return;
            detached = DetachRenderLocked();
            foreach (var (id, callback) in _subscribers)
            {
                if (id != holder) notify.Add((id, callback));
            }
        }
        detached?.Dispose();
        foreach (var (id, callback) in notify) callback(Status(id));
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
        lock (_lock)
        {
            if (_disposed) return;
            _subscribers[holder] = onChange;
            if (_subscribers.Count != 1) return;
        }
        RestartMonitor();
    }

    /// <inheritdoc />
    public void Unsubscribe(Guid holder)
    {
        lock (_lock)
        {
            _subscribers.Remove(holder);
            if (_subscribers.Count == 0) StopMonitorLocked();
        }
    }

    private void StopMonitorLocked()
    {
        _monitor?.Cancel();
        _monitor?.Dispose();
        _monitor = null;
        _monitoredStatus = null;
    }

    private void RestartMonitor()
    {
        CancellationToken token;
        string? deviceId;
        lock (_lock)
        {
            StopMonitorLocked();
            deviceId = _getDeviceId();
            if (_disposed || _subscribers.Count == 0 || string.IsNullOrWhiteSpace(deviceId)) return;
            _monitor = new CancellationTokenSource();
            token = _monitor.Token;
        }

        // Include an already-open microphone in the first status. No COM calls under the audio lock.
        var monitor = new LiveMicMonitor(deviceId);
        Mta.Run(monitor.Sample);
        lock (_lock)
        {
            if (token.IsCancellationRequested) return;
            _monitoredStatus = Snapshot(monitor);
        }
        _ = Task.Run(async () =>
        {
            try
            {
                while (true)
                {
                    await Task.Delay(monitor.IntervalMs, token).ConfigureAwait(false);
                    using var com = Mta.Enter();
                    if (!monitor.Sample()) continue;
                    lock (_lock)
                    {
                        if (token.IsCancellationRequested) return;
                        var wasListening = _monitoredStatus?.HostListening == true;
                        var idle = Snapshot(monitor);
                        _monitoredStatus = idle;
                        BroadcastLocked(wasListening && idle.HostListening is null ? idle with { HostListening = false } : idle);
                    }
                }
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        });
    }

    private static LiveMicStatus Snapshot(LiveMicMonitor monitor) =>
        monitor.Available
            ? new LiveMicStatus { State = LiveMicState.Ready, HostListening = monitor.Listening }
            : new LiveMicStatus { State = LiveMicState.Unavailable, Message = UnavailableMessage };

    // Subscribers only enqueue on their session queues. Serialize changes with lease transitions.
    private void BroadcastLocked(LiveMicStatus idle)
    {
        foreach (var (id, callback) in _subscribers)
            callback(_lease is { } active ? LeasedStatus(active, id, idle.HostListening) : idle);
    }

    /// <summary>Stop sending to a replaced cable, then discover the new pair for connected clients.</summary>
    public void NotifyConfigurationChanged()
    {
        var currentDeviceId = _getDeviceId();
        RenderSession? detached = null;
        lock (_lock)
        {
            if (_lease is { } active && !string.Equals(active.DeviceId, currentDeviceId, StringComparison.OrdinalIgnoreCase))
                detached = DetachRenderLocked();
            if (_monitoredStatus is { HostListening: true } old) BroadcastLocked(old with { HostListening = false });
            StopMonitorLocked();
        }
        detached?.Dispose();
        RestartMonitor();
        lock (_lock) BroadcastLocked(_monitoredStatus ?? new LiveMicStatus { State = LiveMicState.DriverMissing, Message = MissingCableMessage });
    }

    /// <inheritdoc />
    public void Dispose()
    {
        RenderSession? detached;
        lock (_lock)
        {
            _disposed = true;
            detached = DetachRenderLocked();
            StopMonitorLocked();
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
            streamId = session.StreamId;
            DetachRenderLocked();
            notify = [.. _subscribers.Values];
        }
        session.Dispose();
        _log.LogWarning("live mic stream {StreamId} lost its audio device: {Reason}", streamId, reason);
        var status = new LiveMicStatus { State = LiveMicState.Unavailable, StreamId = streamId, Message = UnavailableMessage };
        foreach (var callback in notify) callback(status);
        // Publish a refreshed streamless status too if the endpoint comes right back so the UI isn't stuck disabled.
        lock (_lock)
        {
            if (_lease is null && _monitoredStatus is { State: LiveMicState.Ready } refreshed)
                BroadcastLocked(refreshed);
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

    internal static List<AudioRenderEndpoint> EnumerateEndpoints(int flow)
    {
        var enumerator = Wasapi.CreateEnumerator();
        nint collection = 0;
        var endpoints = new List<AudioRenderEndpoint>();
        try
        {
            if (Wasapi.EnumAudioEndpoints(enumerator, flow, Wasapi.DEVICE_STATE_ACTIVE, out collection) < 0 || collection == 0)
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
            _log.LogInformation("live mic stopped: {Packets} packets, {Written} frames written, {Dropped} dropped, peak {Peak:F3}, {Callbacks} renders, {Underruns} underruns",
                                Ring.Packets, Ring.Written, Ring.Dropped, Ring.Peak, Ring.Callbacks, Ring.Underruns);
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
                    Ring.Render(new Span<float>((void*)data, (int)available * channels), channels, Stopwatch.GetTimestamp());
                    Wasapi.Check(Wasapi.RenderReleaseBuffer(render, available, 0), "IAudioRenderClient::ReleaseBuffer");
                }
            }
            catch (Exception error)
            {
                if (!_started.TrySetResult(UnavailableMessage) && !_stopping)
                    _ = Task.Run(() => _owner.OnRenderFailed(this, error.Message));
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
    internal sealed class LiveMicRingBuffer
    {
        private readonly float[] _storage;
        private readonly int _capacity;
        private readonly int _maxBufferedFrames;
        private readonly long _staleTimeoutTimestamp;
        private long _readIndex;
        private long _writeIndex;
        private int _active;
        private long _lastWriteTimestamp;
        private long _discarded;
        private long _rejected;

        public long Packets { get; private set; }
        public long Written { get; private set; }
        public long Dropped => _rejected + _discarded;
        public float Peak { get; private set; }
        public long Callbacks { get; private set; }
        public long Underruns { get; private set; }

        public LiveMicRingBuffer(int capacity, int maxBufferedFrames, long staleTimeoutMs)
        {
            _storage = new float[capacity];
            _capacity = capacity;
            _maxBufferedFrames = Math.Min(maxBufferedFrames, capacity - 1);
            _staleTimeoutTimestamp = Stopwatch.Frequency * staleTimeoutMs / 1000;
        }

        public void SetActive(bool active) => Volatile.Write(ref _active, active ? 1 : 0);

        public void Push(ReadOnlySpan<float> samples, long now)
        {
            if (samples.IsEmpty) return;
            var r = Interlocked.Read(ref _readIndex);
            var w = _writeIndex;
            var available = Math.Max(0L, w - r);
            var free = (int)Math.Max(0L, (_capacity - 1) - available);
            var count = Math.Min(samples.Length, free);
            Packets++;
            Written += count;
            _rejected += samples.Length - count;
            if (count == 0) return;
            for (var i = 0; i < count; i++)
            {
                Peak = Math.Max(Peak, Math.Abs(samples[i]));
                _storage[(int)((w + i) % _capacity)] = samples[i];
            }
            // Publish the timestamp before the samples. A rejected packet never refreshes old audio.
            Volatile.Write(ref _lastWriteTimestamp, now);
            Volatile.Write(ref _writeIndex, w + count);
        }

        public void Render(Span<float> outSpan, int channels, long now)
        {
            Callbacks++;
            var frames = outSpan.Length / channels;
            var r = _readIndex;
            var w = Volatile.Read(ref _writeIndex);
            var available = w - r;
            if (Volatile.Read(ref _active) == 0 || now - Volatile.Read(ref _lastWriteTimestamp) > _staleTimeoutTimestamp)
            {
                // Only the consumer advances the read head. Free even a completely full stalled ring.
                _discarded += available;
                Volatile.Write(ref _readIndex, w);
                outSpan.Clear();
                return;
            }
            if (available > _maxBufferedFrames)
            {
                _discarded += available - _maxBufferedFrames;
                r = w - _maxBufferedFrames;
                available = _maxBufferedFrames;
            }
            if (available < frames) Underruns++;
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
