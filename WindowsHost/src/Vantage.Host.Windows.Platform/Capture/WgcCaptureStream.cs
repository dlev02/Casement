using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging;
using Vantage.Host.Windows.Gpu;
using Vantage.Host.Windows.Interop;
using Vantage.Protocol.Host;
using Vantage.Protocol.Messages;
using WinRT;
using Direct3D11CaptureFrame = global::Windows.Graphics.Capture.Direct3D11CaptureFrame;
using Direct3D11CaptureFramePool = global::Windows.Graphics.Capture.Direct3D11CaptureFramePool;
using DirectXPixelFormat = global::Windows.Graphics.DirectX.DirectXPixelFormat;
using GraphicsCaptureDirtyRegionMode = global::Windows.Graphics.Capture.GraphicsCaptureDirtyRegionMode;
using GraphicsCaptureItem = global::Windows.Graphics.Capture.GraphicsCaptureItem;
using GraphicsCaptureSession = global::Windows.Graphics.Capture.GraphicsCaptureSession;
using SizeInt32 = global::Windows.Graphics.SizeInt32;

namespace Vantage.Host.Windows.Capture;

/// <summary>
/// One Windows.Graphics.Capture session on one monitor (spec §7.2; plan §1 "Capture"): a
/// free-threaded frame pool of 3 buffers on the monitor's GPU, cursor in the frames (unless the client draws it), no yellow
/// border when borderless access was granted, <c>MinUpdateInterval</c> (24H2+) plus a throttle
/// (the newest frame that came too early follows when its turn comes, so the last change of a burst
/// is never lost),
/// and <c>DirtyRegionMode.ReportOnly</c> (24H2+) for the dirty ratio; where Windows has no dirty
/// regions (or with <c>--dirty-regions compare</c>) a <see cref="FrameComparer"/> estimates it on
/// the GPU. Each frame is copied into a
/// pooled texture so WGC's buffer is returned at once. The item closing (display unplugged or
/// asleep, exclusive fullscreen, mode change), a size change or a lost device end the stream
/// through <c>onStopped</c>; the core restarts capture.
/// </summary>
internal sealed class WgcCaptureStream : IGpuCaptureStream
{
    private const int PoolBuffers = 3;
    private static readonly long s_throttleSlackTicks = TimeSpan.FromMilliseconds(2).Ticks;

    /// <summary>How long after its turn a held frame still waits for a newer one, so in steady motion the timer never wins.</summary>
    private static readonly long s_heldGraceTicks = TimeSpan.FromMilliseconds(8).Ticks;

    private readonly Lock _gate = new();
    private readonly ILogger _log;
    private readonly Action<ICapturedFrame> _onFrame;
    private readonly Action<string> _onStopped;
    private readonly GraphicsCaptureItem _item;
    private readonly Direct3D11CaptureFramePool _pool;
    private readonly GraphicsCaptureSession _session;
    private readonly TexturePool _textures;
    private readonly SizeInt32 _size;
    private bool _includesCursor;
    private readonly bool _hasMinUpdateInterval;
    private readonly FrameComparer? _comparer;
    private readonly List<PixelRect> _dirtyScratch = new(16);
    private long _minIntervalTicks;
    private long _lastDeliveredTicks = long.MinValue;
    private Direct3D11CaptureFrame? _held; // came before the interval was up; one of the pool's buffers
    private long _heldSince; // Stopwatch's clock
    private TimeSpan _heldWait; // from _heldSince to when _held goes
    private readonly Timer _heldTimer;
    private bool _nativeDirtyValid = true; // _dirtyScratch covers everything since the last delivered frame
    private bool _stopped;
    private bool _disposed;
    private int _framesSinceLog;

    private WgcCaptureStream(MonitorEntry monitor, GpuDevice gpu, GraphicsCaptureItem item, int fps, bool includesCursor, bool borderless,
                             DirtyRegionSource dirtyRegions, Action<ICapturedFrame> onFrame, Action<string> onStopped, ILogger log)
    {
        Gpu = gpu;
        Display = monitor.Info;
        _item = item;
        _log = log;
        _onFrame = onFrame;
        _onStopped = onStopped;
        _size = item.Size;
        _includesCursor = includesCursor;
        FrameWidth = _size.Width;
        FrameHeight = _size.Height;
        _textures = new TexturePool(gpu, _size.Width, _size.Height);
        _minIntervalTicks = IntervalTicks(fps);
        _heldTimer = new Timer(_ => OnHeldFrameDue(), null, Timeout.Infinite, Timeout.Infinite);

        _pool = Direct3D11CaptureFramePool.CreateFreeThreaded(gpu.WinRtDevice, DirectXPixelFormat.B8G8R8A8UIntNormalized, PoolBuffers, _size);
        _session = _pool.CreateCaptureSession(item);
        _session.IsCursorCaptureEnabled = includesCursor;
        if (borderless && OperatingSystem.IsWindowsVersionAtLeast(10, 0, 20348))
        {
            try { _session.IsBorderRequired = false; }
            catch (Exception ex) { log.LogDebug("IsBorderRequired = false refused: {Message}", ex.Message); }
        }
        DirtyRegions = FrameChange.Resolve(dirtyRegions, FrameChange.NativeAvailable);
        if (DirtyRegions == DirtyRegionSource.Native && OperatingSystem.IsWindowsVersionAtLeast(10, 0, 26100))
        {
            try { _session.DirtyRegionMode = GraphicsCaptureDirtyRegionMode.ReportOnly; }
            catch (Exception ex)
            {
                log.LogDebug("DirtyRegionMode unavailable: {Message}", ex.Message);
                DirtyRegions = DirtyRegionSource.Compare;
            }
        }
        if (DirtyRegions == DirtyRegionSource.Compare)
        {
            try { _comparer = new FrameComparer(gpu, _size.Width, _size.Height, monitor.Info.Name, log); }
            catch (Exception ex)
            {
                // Without it every frame counts as changed, as before: never worse than no estimate.
                log.LogWarning("the frame compare couldn't start, so every frame counts as changed: {Message}", ex.Message);
                DirtyRegions = DirtyRegionSource.None;
            }
        }
        if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 26100))
        {
            try
            {
                _session.MinUpdateInterval = TimeSpan.FromTicks(_minIntervalTicks);
                _hasMinUpdateInterval = true;
            }
            catch (Exception ex) { log.LogDebug("MinUpdateInterval unavailable: {Message}", ex.Message); }
        }

        _item.Closed += OnItemClosed;
        _pool.FrameArrived += OnFrameArrived;
    }

    public GpuDevice Gpu { get; }

    public DisplayInfo Display { get; }

    public int FrameWidth { get; }

    public int FrameHeight { get; }

    /// <summary>Where this capture's dirty ratio comes from, after any fallback.</summary>
    public DirtyRegionSource DirtyRegions { get; }

    /// <summary>Creates the item for <paramref name="monitor"/> and starts capturing.</summary>
    public static WgcCaptureStream Start(MonitorEntry monitor, GpuDevice gpu, int fps, bool includesCursor, bool borderless,
                                         DirtyRegionSource dirtyRegions, Action<ICapturedFrame> onFrame, Action<string> onStopped, ILogger log)
    {
        var item = CreateItemForMonitor(monitor.Monitor);
        var stream = new WgcCaptureStream(monitor, gpu, item, fps, includesCursor, borderless, dirtyRegions, onFrame, onStopped, log);
        stream._session.StartCapture();
        log.LogInformation("capturing {Name} ({Gdi}) at {Width}×{Height} on {Adapter}; dirty regions {Dirty}, min interval {Min}",
                           monitor.Info.Name, monitor.GdiName, stream.FrameWidth, stream.FrameHeight, gpu.AdapterName,
                           FrameChange.Name(stream.DirtyRegions), stream._hasMinUpdateInterval);
        return stream;
    }

    public void SetFrameRate(int fps)
    {
        var ticks = IntervalTicks(fps);
        Interlocked.Exchange(ref _minIntervalTicks, ticks);
        if (!_hasMinUpdateInterval || !OperatingSystem.IsWindowsVersionAtLeast(10, 0, 26100)) return;
        lock (_gate)
        {
            if (_stopped || _disposed) return;
            try { _session.MinUpdateInterval = TimeSpan.FromTicks(ticks); }
            catch (Exception ex) { _log.LogDebug("MinUpdateInterval change failed: {Message}", ex.Message); }
        }
    }

    public void SetCursorVisible(bool visible)
    {
        lock (_gate)
        {
            if (_stopped || _disposed || _includesCursor == visible) return;
            _includesCursor = visible;
            try { _session.IsCursorCaptureEnabled = visible; }
            catch (Exception ex) { _log.LogDebug("IsCursorCaptureEnabled change failed: {Message}", ex.Message); }
        }
    }

    /// <summary>Ends the stream (the core restarts capture): the secure desktop took the input.</summary>
    public void Stop(string reason)
    {
        lock (_gate) StopLocked(reason);
    }

    public ValueTask DisposeAsync()
    {
        lock (_gate)
        {
            if (_disposed) return ValueTask.CompletedTask;
            _disposed = true;
            _stopped = true;
            DropHeldLocked();
        }
        Teardown();
        return ValueTask.CompletedTask;
    }

    private static GraphicsCaptureItem CreateItemForMonitor(nint monitor)
    {
        using var factory = ActivationFactory.Get("Windows.Graphics.Capture.GraphicsCaptureItem");
        var iid = ComCalls.IID_IGraphicsCaptureItemInterop;
        ComCalls.Check(Marshal.QueryInterface(factory.ThisPtr, in iid, out var interop), "QueryInterface(IGraphicsCaptureItemInterop)");
        try
        {
            var hr = ComCalls.CreateForMonitor(interop, monitor, ComCalls.IID_IGraphicsCaptureItem, out var itemPointer);
            if (hr < 0 || itemPointer == 0)
                throw new CaptureUnavailableException($"The display can't be captured right now (CreateForMonitor 0x{hr:X8}).");
            try
            {
                return GraphicsCaptureItem.FromAbi(itemPointer);
            }
            finally
            {
                Marshal.Release(itemPointer);
            }
        }
        finally
        {
            Marshal.Release(interop);
        }
    }

    private static long IntervalTicks(int fps) => TimeSpan.TicksPerSecond / Math.Clamp(fps, 1, 240);

    private void OnFrameArrived(Direct3D11CaptureFramePool sender, object args)
    {
        lock (_gate)
        {
            if (_stopped) return;
            Direct3D11CaptureFrame? frame = null;
            try
            {
                // Drain the frame pool to the latest frame so capture never falls behind on stale queued frames.
                while (sender.TryGetNextFrame() is { } newer)
                {
                    frame?.Dispose();
                    frame = newer;
                    CollectNativeDirty(frame);
                }
                if (frame is null) return;

                var contentSize = frame.ContentSize;
                if (contentSize.Width != _size.Width || contentSize.Height != _size.Height)
                {
                    StopLocked($"the display changed size from {_size.Width}×{_size.Height} to {contentSize.Width}×{contentSize.Height}");
                    return;
                }

                DropHeldLocked(); // this one is newer
                var time = frame.SystemRelativeTime.Ticks; // QPC-based, the same clock as HostClock
                var interval = Interlocked.Read(ref _minIntervalTicks);
                if (_lastDeliveredTicks != long.MinValue && time - _lastDeliveredTicks < interval - s_throttleSlackTicks)
                {
                    _held = frame;
                    frame = null;
                    _heldSince = Stopwatch.GetTimestamp();
                    _heldWait = TimeSpan.FromTicks(Math.Max(0, _lastDeliveredTicks + interval + s_heldGraceTicks - time));
                    _heldTimer.Change(_heldWait, Timeout.InfiniteTimeSpan);
                    return;
                }
                DeliverLocked(frame, time);
            }
            catch (Exception ex)
            {
                FrameFailedLocked(ex);
            }
            finally
            {
                frame?.Dispose();
            }
        }
    }

    /// <summary>Nothing newer came since the held frame, so it's the last of a burst: it goes now.</summary>
    private void OnHeldFrameDue()
    {
        lock (_gate)
        {
            if (_stopped || _held is not { } frame) return;
            var remaining = _heldWait - Stopwatch.GetElapsedTime(_heldSince);
            if (remaining > TimeSpan.Zero)
            {
                // This callback was for an earlier held frame, already queued when that one was
                // replaced. Rounded up: the timer drops fractions of a millisecond.
                _heldTimer.Change((long)Math.Ceiling(remaining.TotalMilliseconds), Timeout.Infinite);
                return;
            }
            _held = null;
            try
            {
                // Counted from when its turn came, so the frames after it keep the same pace.
                DeliverLocked(frame, _lastDeliveredTicks + Interlocked.Read(ref _minIntervalTicks));
            }
            catch (Exception ex)
            {
                FrameFailedLocked(ex);
            }
            finally
            {
                frame.Dispose();
            }
        }
    }

    private void DropHeldLocked()
    {
        if (_held is not { } frame) return;
        _held = null;
        try { frame.Dispose(); }
        catch (Exception ex) { _log.LogDebug("returning a held frame: {Message}", ex.Message); }
    }

    /// <summary>Adds the frame's dirty rectangles to those of the frames skipped since the last delivered one.</summary>
    private void CollectNativeDirty(Direct3D11CaptureFrame frame)
    {
        if (!_nativeDirtyValid || DirtyRegions != DirtyRegionSource.Native || !OperatingSystem.IsWindowsVersionAtLeast(10, 0, 26100)) return;
        if (frame.DirtyRegionMode != GraphicsCaptureDirtyRegionMode.ReportOnly)
        {
            _nativeDirtyValid = false;
            return;
        }
        var regions = frame.DirtyRegions;
        for (var i = 0; i < regions.Count; i++)
        {
            var r = regions[i];
            _dirtyScratch.Add(new PixelRect(r.X, r.Y, r.Width, r.Height));
        }
    }

    /// <param name="frame">The frame to copy and hand on; the caller disposes it.</param>
    /// <param name="pacedAt">What the next frame's interval counts from.</param>
    private void DeliverLocked(Direct3D11CaptureFrame frame, long pacedAt)
    {
        var dirty = _nativeDirtyValid && DirtyRegions == DirtyRegionSource.Native
            ? DirtyRegionMath.Ratio(_dirtyScratch, _size.Width, _size.Height, _includesCursor)
            : 1.0;

        var target = _textures.Rent();
        FrameEstimate? estimate;
        try
        {
            using var source = GpuDevice.TextureFromSurface(frame.Surface);
            using (Gpu.LockContext()) Gpu.Context.CopyResource(target, source);
            // Own slot read non-blockingly when the core asks (with delayed fallback for adaptation).
            estimate = _comparer?.Compare(target);
        }
        catch
        {
            _textures.Return(target);
            throw;
        }
        _lastDeliveredTicks = pacedAt;
        _dirtyScratch.Clear();
        _nativeDirtyValid = true;
        var captured = new CapturedTexture(Gpu, target, _textures, (ulong)frame.SystemRelativeTime.Ticks * 100, dirty, estimate);
        if (++_framesSinceLog == 1) _log.LogDebug("first frame from {Name}", Display.Name);
        _onFrame(captured);
    }

    private void FrameFailedLocked(Exception ex)
    {
        _dirtyScratch.Clear();
        _nativeDirtyValid = false; // what the lost frame changed isn't known: the next one counts as all changed
        if (Gpu.IsLost) StopLocked($"the GPU device was lost ({Gpu.Device.DeviceRemovedReason})");
        else _log.LogWarning(ex, "dropping a captured frame");
    }

    private void OnItemClosed(GraphicsCaptureItem sender, object args)
    {
        lock (_gate) StopLocked("the capture item closed (display removed, asleep, or changed mode)");
    }

    private void StopLocked(string reason)
    {
        if (_stopped) return;
        _stopped = true;
        DropHeldLocked();
        _log.LogInformation("capture of {Name} stopped: {Reason}", Display.Name, reason);
        // Callbacks and teardown off the WGC thread: disposing the pool from its own event deadlocks.
        ThreadPool.QueueUserWorkItem(_ =>
        {
            bool notify;
            lock (_gate) notify = !_disposed;
            if (notify) _onStopped(reason);
        });
    }

    private void Teardown()
    {
        // Unsubscribe and dispose WGC objects outside _gate so a callback waiting on _gate cannot
        // deadlock; then re-acquire _gate before freeing GPU resources so any callback already
        // inside _gate has exited first.
        try
        {
            _pool.FrameArrived -= OnFrameArrived;
            _item.Closed -= OnItemClosed;
            _session.Dispose();
            _pool.Dispose();
        }
        catch (Exception ex)
        {
            _log.LogDebug("capture teardown: {Message}", ex.Message);
        }
        _heldTimer.Dispose();
        lock (_gate)
        {
            _comparer?.Dispose();
            _textures.Dispose();
        }
        Gpu.Dispose();
    }
}
