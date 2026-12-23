using Microsoft.Extensions.Logging;
using Vantage.Host.Windows.DesktopHelper;
using Vantage.Host.Windows.Gpu;
using Vantage.Protocol.DesktopHelper;
using Vantage.Protocol.Host;
using Vantage.Protocol.Messages;
using AppCapabilityAccessStatus = global::Windows.Security.Authorization.AppCapabilityAccess.AppCapabilityAccessStatus;
using GraphicsCaptureAccess = global::Windows.Graphics.Capture.GraphicsCaptureAccess;
using GraphicsCaptureAccessKind = global::Windows.Graphics.Capture.GraphicsCaptureAccessKind;
using GraphicsCaptureSession = global::Windows.Graphics.Capture.GraphicsCaptureSession;

namespace Vantage.Host.Windows.Capture;

/// <summary>
/// <see cref="IScreenSource"/> over <see cref="DisplayEnumerator"/> and Windows.Graphics.Capture.
/// Each capture start makes a fresh <see cref="GpuDevice"/> on the monitor's adapter (after a mode
/// change or driver reset the old one may be gone), which the encoder then shares.
/// </summary>
public sealed class WindowsScreenSource : IScreenSource
{
    private readonly ILogger _log;
    private readonly Lazy<Task<bool>> _borderless;
    private readonly DirtyRegionSource _dirtyRegions;
    private readonly HelperClient? _helper;

    /// <param name="logging">Loggers (category <c>Vantage.Capture</c>).</param>
    /// <param name="dirtyRegions">Where dirty ratios come from (<c>--dirty-regions</c>).</param>
    /// <param name="helper">
    /// The SYSTEM desktop helper, when Casement Host Service is installed: while the secure desktop
    /// has the input, capture goes through it, and a switch either way ends the running capture so
    /// the session starts the right one.
    /// </param>
    public WindowsScreenSource(ILoggerFactory logging, DirtyRegionSource dirtyRegions = DirtyRegionSource.Native, HelperClient? helper = null)
    {
        _log = logging.CreateLogger("Vantage.Capture");
        _dirtyRegions = dirtyRegions;
        _helper = helper;
        _borderless = new Lazy<Task<bool>>(RequestBorderlessAccessAsync);
        DirtyRegions = FrameChange.Resolve(dirtyRegions, FrameChange.NativeAvailable);
    }

    /// <summary>
    /// Where the dirty ratio comes from: what was asked for, resolved for this Windows, then what the
    /// last capture actually got (the compare can fall back to none if its shader won't build).
    /// </summary>
    public DirtyRegionSource DirtyRegions { get; private set; }

    /// <inheritdoc />
    public bool IsCaptureSupported
    {
        get
        {
            try { return GraphicsCaptureSession.IsSupported(); }
            catch (Exception ex)
            {
                _log.LogWarning(ex, "GraphicsCaptureSession.IsSupported failed");
                return false;
            }
        }
    }

    /// <inheritdoc />
    public string CaptureUnsupportedMessage => "This PC can't share its screen: Windows screen capture isn't available.";

    /// <inheritdoc />
    public Task<IReadOnlyList<DisplayInfo>> GetDisplaysAsync(CancellationToken cancellationToken)
    {
        try
        {
            IReadOnlyList<DisplayInfo> displays = [.. DisplayEnumerator.Enumerate(_log).Select(e => e.Info)];
            return Task.FromResult(displays);
        }
        catch (Exception ex)
        {
            _log.LogWarning(ex, "listing displays failed");
            return Task.FromResult<IReadOnlyList<DisplayInfo>>([]);
        }
    }

    /// <summary>
    /// Does ahead of time what the first capture would wait for: asks for borderless capture and,
    /// where frames are compared on the GPU, builds that shader. Never throws; what fails here is
    /// handled by the capture that needs it.
    /// </summary>
    public async Task WarmUpAsync()
    {
        await _borderless.Value.ConfigureAwait(false);
        if (DirtyRegions != DirtyRegionSource.Compare) return;
        try { FrameComparer.WarmUp(); }
        catch (Exception ex) { _log.LogDebug("building the frame compare ahead of time failed: {Message}", ex.Message); }
    }

    /// <inheritdoc />
    public async Task<ICaptureStream> StartAsync(CaptureRequest request, Action<ICapturedFrame> onFrame, Action<string> onStopped,
                                                 CancellationToken cancellationToken)
    {
        var monitors = DisplayEnumerator.Enumerate(_log);
        Input.InputBatch.InvalidateVirtualScreen();
        var monitor = monitors.FirstOrDefault(m => m.Info.Id == request.Display.Id && (!request.Display.IsVirtual || m.Info.IsVirtual))
            ?? throw new CaptureUnavailableException(monitors.Count == 0
                ? "no displays are active (the monitor may be asleep or switched off)"
                : $"display {request.Display.Id} ({request.Display.Name}) isn't connected");

        var desktop = _helper?.InputDesktop ?? HelperDesktopKind.Default;
        var secure = desktop != HelperDesktopKind.Default;
        var borderless = !secure && await _borderless.Value.ConfigureAwait(false);
        cancellationToken.ThrowIfCancellationRequested();

        GpuDevice gpu;
        try
        {
            gpu = GpuDevice.CreateForMonitor(monitor.Monitor, _log);
        }
        catch (Exception ex) when (ex is not CaptureUnavailableException)
        {
            throw new CaptureUnavailableException($"couldn't open the graphics adapter: {ex.Message}", ex);
        }

        try
        {
            if (secure) return WatchDesktop(HelperCaptureStream.Start(monitor, gpu, _helper!, request.Fps, onFrame, onStopped, _log), desktop, s => s.Stop);
            var stream = WgcCaptureStream.Start(monitor, gpu, request.Fps, request.IncludesCursor, borderless, _dirtyRegions, onFrame, onStopped, _log);
            DirtyRegions = stream.DirtyRegions;
            return WatchDesktop(stream, desktop, s => s.Stop);
        }
        catch (CaptureUnavailableException)
        {
            gpu.Dispose();
            throw;
        }
        catch (Exception ex)
        {
            gpu.Dispose();
            throw new CaptureUnavailableException($"capture couldn't start: {ex.Message}", ex);
        }
    }

    /// <summary>
    /// Ends <paramref name="stream"/> when the input desktop changes, so
    /// the session restarts capture with the source that can see it.
    /// </summary>
    private ICaptureStream WatchDesktop<T>(T stream, HelperDesktopKind desktop, Func<T, Action<string>> stop) where T : IGpuCaptureStream
    {
        if (_helper is not { } helper) return stream;
        var end = stop(stream);
        void Check()
        {
            if (helper.InputDesktop != desktop) end("the input desktop changed");
        }
        helper.Changed += Check;
        Check(); // it may have switched while this one started
        return new DesktopWatchedStream(stream, () => helper.Changed -= Check);
    }

    /// <summary>A capture plus the desktop watch to drop when it's disposed; the encoder sees the capture itself.</summary>
    private sealed class DesktopWatchedStream(IGpuCaptureStream inner, Action unwatch) : IGpuCaptureStream
    {
        public GpuDevice Gpu => inner.Gpu;

        public DisplayInfo Display => inner.Display;

        public int FrameWidth => inner.FrameWidth;

        public int FrameHeight => inner.FrameHeight;

        public void SetFrameRate(int fps) => inner.SetFrameRate(fps);

        public void SetCursorVisible(bool visible) => inner.SetCursorVisible(visible);

        public ValueTask DisposeAsync()
        {
            unwatch();
            return inner.DisposeAsync();
        }
    }

    /// <summary>
    /// Asks once per process for borderless capture (no yellow frame around the screen). Windows
    /// grants it to unpackaged desktop apps without a prompt on 11; anything else keeps the border.
    /// </summary>
    private async Task<bool> RequestBorderlessAccessAsync()
    {
        if (!OperatingSystem.IsWindowsVersionAtLeast(10, 0, 20348)) return false;
        try
        {
            var status = await GraphicsCaptureAccess.RequestAccessAsync(GraphicsCaptureAccessKind.Borderless);
            _log.LogInformation("borderless capture: {Status}", status);
            return status == AppCapabilityAccessStatus.Allowed;
        }
        catch (Exception ex)
        {
            _log.LogInformation("borderless capture not available: {Message}", ex.Message);
            return false;
        }
    }
}
