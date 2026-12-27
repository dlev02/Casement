using Microsoft.Extensions.Logging;
using Vantage.Protocol.Messages;

namespace Vantage.Protocol.Host;

internal sealed record DisplayChoiceTiming
{
    public static readonly DisplayChoiceTiming Default = new();

    public TimeSpan ModeSettleLimit { get; init; } = DisplayChoice.ModeSettleLimit;
    public TimeSpan ModePollInterval { get; init; } = TimeSpan.FromMilliseconds(100);
    public TimeSpan LayoutSettle { get; init; } = DisplayChoice.LayoutSettle;
    public TimeSpan RedrawDone { get; init; } = DisplayChoice.RedrawDone;
    public TimeSpan CaptureCatchUp { get; init; } = DisplayChoice.CaptureCatchUp;
}

/// <summary>
/// Which display a screen session streams, and what it changed to get there that must be put back:
/// the Windows stand-in for the Mac's virtual display. Given the device's <c>selectDisplay</c> it
/// fits the main display's mode to the viewport through <see cref="IDisplayFitter"/> (when asked
/// with <c>useVirtualDisplay</c> and the host allows it), waits for the new mode to show, and
/// picks the display; it restores the mode on <c>restoreDisplays</c>, on a later <c>selectDisplay</c>
/// that doesn't fit, and when the session ends (after <see cref="DisplayHolds.ReconnectGrace"/> when
/// the device left without a goodbye, so its reconnect finds the mode still fitted). Holds belong to
/// the device (<paramref name="device"/>, its key's fingerprint) through <see cref="DisplayHolds"/>.
/// A refused mode, or a display another device holds, streams what's there.
/// </summary>
/// <remarks>
/// Capture must be stopped around <see cref="ChooseAsync"/> and <see cref="RestoreNow"/>: a running
/// capture stops itself on the size change, and its late stop could land on the capture that
/// replaces it. Refits come from the <c>selectDisplay</c> Casement resends when its viewport changes;
/// <c>viewportChanged</c> only forces a keyframe, as on the Mac.
/// </remarks>
internal sealed class DisplayChoice(Guid owner, Func<string> device, DisplayHolds? fitter, IScreenSource screen, TimeProvider time, ILogger log,
                                    DisplayChoiceTiming? timing = null)
{
    private readonly DisplayChoiceTiming _timing = timing ?? DisplayChoiceTiming.Default;
    /// <summary>How long to wait for the monitor to report a changed mode's size before describing the old one.</summary>
    public static readonly TimeSpan ModeSettleLimit = TimeSpan.FromSeconds(1);

    /// <summary>
    /// After a changed mode or scale shows, how long windows and the taskbar get to lay themselves out
    /// again (a scale change sends every window <c>WM_DPICHANGED</c>) before the display is described
    /// and streamed, so the device never sees the desktop rearrange itself.
    /// </summary>
    public static readonly TimeSpan LayoutSettle = TimeSpan.FromMilliseconds(1200);

    /// <summary>
    /// When a picture captured since the change is safe to show. The taskbar was measured finishing
    /// 1.24–1.33 s after it: a capture started after <see cref="LayoutSettle"/> is ready later than
    /// that by itself, one already running has to be held until then.
    /// </summary>
    public static readonly TimeSpan RedrawDone = TimeSpan.FromMilliseconds(1400);

    /// <summary>Right after a mode change, a capture sized for the old mode is started again for up to this long.</summary>
    public static readonly TimeSpan CaptureCatchUp = TimeSpan.FromSeconds(2);

    // The device asked for the display fitted to its screen (fitViewport + useVirtualDisplay) and
    // hasn't sent restoreDisplays since: capture (re)starts fit the mode.
    private bool _fitting;
    private long? _settlingSince; // a changed mode showed at this timestamp; SettleAsync ends it
    private DateTimeOffset? _modeChangedAt; // the next capture start checks it got the new mode's size

    /// <summary>Whether the device currently wants the display fitted to its screen.</summary>
    public bool IsFitting => _fitting;

    /// <summary>Whether a changed mode is still being laid out: <see cref="SettleAsync"/> says what to stream.</summary>
    public bool IsSettling => _settlingSince is not null;

    /// <summary>The desktop has had <see cref="LayoutSettle"/>, so <see cref="SettleAsync"/> wouldn't wait.</summary>
    public bool HasSettled => _settlingSince is not { } since || time.GetElapsedTime(since) >= _timing.LayoutSettle;

    /// <summary>The device sent this <c>selectDisplay</c>: remember whether it wants the display fitted.</summary>
    public void Wanted(SelectDisplay select) =>
        _fitting = select is { Selection: DisplaySelection.FitViewport, UseVirtualDisplay: true } && fitter is { IsEnabled: true };

    /// <summary>
    /// With capture stopped: lists the displays, fits or restores the main display's mode as wanted,
    /// and returns the display to stream (<c>display(id)</c>: that one; <c>fitViewport</c>: the main
    /// one, else the first). Throws <see cref="CaptureUnavailableException"/> when there is none.
    /// After a changed mode this is only a first look, to set the stream up on while the desktop
    /// redraws (<see cref="IsSettling"/>), and null when the display doesn't show yet.
    /// </summary>
    public async Task<DisplayInfo?> ChooseAsync(SelectDisplay select, IReadOnlyList<DisplayInfo>? initial = null)
    {
        _settlingSince = null;
        var displays = initial is { Count: > 0 } && (select.Selection is not DisplaySelection.Display specific ||
                                                     initial.Any(d => d.Id == specific.Id))
            ? initial : await screen.GetDisplaysAsync(CancellationToken.None).ConfigureAwait(false);
        displays = await FitAsync(select, displays).ConfigureAwait(false);
        var chosen = Pick(select, displays);
        return chosen is null && !IsSettling ? throw Missing(select) : chosen;
    }

    /// <summary>
    /// After <see cref="ChooseAsync"/> left <see cref="IsSettling"/>: waits out what is left of
    /// <see cref="LayoutSettle"/> and returns the display as it is by then (a scale applied after the
    /// mode can show only now). Throws as <see cref="ChooseAsync"/> does.
    /// </summary>
    public async Task<DisplayInfo> SettleAsync(SelectDisplay select)
    {
        await WaitUntilAsync(_timing.LayoutSettle).ConfigureAwait(false);
        return Pick(select, await screen.GetDisplaysAsync(CancellationToken.None).ConfigureAwait(false)) ?? throw Missing(select);
    }

    /// <summary>After <see cref="SettleAsync"/>: waits until a capture running since before then shows a finished desktop.</summary>
    public Task WaitForRedrawAsync() => WaitUntilAsync(_timing.RedrawDone);

    private async Task WaitUntilAsync(TimeSpan afterChange)
    {
        if (_settlingSince is not { } since) return;
        var remaining = afterChange - time.GetElapsedTime(since);
        if (remaining > TimeSpan.Zero) await Task.Delay(remaining, time, CancellationToken.None).ConfigureAwait(false);
    }

    // Resolve the held virtual target even if Windows changes primary during layout settle.
    private DisplayInfo? Pick(SelectDisplay select, IReadOnlyList<DisplayInfo> displays)
    {
        if (_fitting && select.Selection is DisplaySelection.FitViewport && fitter?.VirtualSource(owner, Device) is { } source)
            return displays.FirstOrDefault(d => d.Id == source && d.IsVirtual);
        return select.Selection is DisplaySelection.Display byId
            ? displays.FirstOrDefault(d => d.Id == byId.Id)
            : displays.FirstOrDefault(d => d.IsMain) ?? displays.FirstOrDefault();
    }

    private CaptureUnavailableException Missing(SelectDisplay select)
    {
        if (_fitting && select.Selection is DisplaySelection.FitViewport && fitter?.VirtualSource(owner, Device) is { } source)
            return new($"virtual display {source} isn't listed yet");
        return new(select.Selection is DisplaySelection.Display byId ? $"display {byId.Id} isn't connected" : "no displays to capture");
    }

    /// <summary>
    /// Just after a mode change, Windows.Graphics.Capture can still size a new capture for the old
    /// mode, which then stops at its first frame: true while the session should start it again
    /// (sizes differ and the change is under <see cref="CaptureCatchUp"/> old).
    /// </summary>
    public bool CaptureSizedForOldMode(int frameWidth, int frameHeight, DisplayInfo chosen)
    {
        if (_modeChangedAt is not { } changedAt) return false;
        if ((frameWidth == chosen.PixelWidth && frameHeight == chosen.PixelHeight) || time.GetUtcNow() - changedAt >= _timing.CaptureCatchUp)
        {
            _modeChangedAt = null;
            return false;
        }
        log.LogInformation("capture still sized {Width}x{Height} for the old mode; starting it again", frameWidth, frameHeight);
        return true;
    }

    /// <summary><c>restoreDisplays</c>: the device no longer wants the display fitted. True when it was, so the stream must restart on the restored mode.</summary>
    public bool StopFitting()
    {
        var wasFitting = _fitting;
        _fitting = false;
        return wasFitting && fitter is not null;
    }

    /// <summary>Puts back a mode this session changed, now (capture stopped first when a stream is up).</summary>
    public void RestoreNow()
    {
        if (fitter?.Restore(owner, Device) != true) return;
        log.LogInformation("display mode restored");
        _modeChangedAt = time.GetUtcNow();
    }

    /// <summary>
    /// The session is over: whatever it changed goes back, at once after a goodbye
    /// (<paramref name="saidGoodbye"/>), else after <see cref="DisplayHolds.ReconnectGrace"/> unless the
    /// device fits it again first. A failure is logged, never thrown.
    /// </summary>
    public void RestoreAtEnd(bool saidGoodbye)
    {
        try
        {
            if (fitter is null) return;
            if (!saidGoodbye) fitter.Release(owner, Device);
            else if (fitter.Restore(owner, Device)) log.LogInformation("display mode restored at session end");
        }
        catch (Exception error)
        {
            log.LogError("restoring the display mode failed: {Error}", error.Message);
        }
    }

    /// <summary>
    /// Fits the main display's mode to the viewport while the device wants a fitted display, or puts
    /// back a mode this session changed once it doesn't. Returns the displays as they are afterwards.
    /// </summary>
    private async Task<IReadOnlyList<DisplayInfo>> FitAsync(SelectDisplay select, IReadOnlyList<DisplayInfo> displays)
    {
        if (fitter is null) return displays;
        var main = displays.FirstOrDefault(d => d.IsMain) ?? displays.FirstOrDefault();
        bool changed;
        try
        {
            if (_fitting && select.Selection is DisplaySelection.FitViewport fit && main is not null)
            {
                var result = fitter.Fit(owner, Device, main, fit.Viewport);
                if (result is DisplayFitResult.Busy) log.LogInformation("another device has display {Id} fitted to its screen; streaming it as it is", main.Id);
                changed = result is DisplayFitResult.Changed;
            }
            else
            {
                // A display chosen by id while fitting, or fitting over: only the latter puts the mode back.
                changed = !_fitting && fitter.Restore(owner, Device);
            }
        }
        catch (Exception error)
        {
            log.LogError("fitting the display mode failed: {Error}", error.Message);
            return displays;
        }
        if (!changed) return displays;
        _modeChangedAt = time.GetUtcNow();

        // The monitor's rect follows the mode at once, but give it a moment (≤ 1 s) to report the
        // new size; the desktop then redraws at it, which SettleAsync waits for.
        // A virtual display made main instead leaves the old main as it was: that shows at once.
        var started = time.GetTimestamp();
        while (true)
        {
            var now = await screen.GetDisplaysAsync(CancellationToken.None).ConfigureAwait(false);
            var newMain = now.FirstOrDefault(d => d.IsMain);
            var after = main is null ? null : newMain is not null && newMain.Id != main.Id ? newMain : now.FirstOrDefault(d => d.Id == main.Id);
            if (main is null || after is null || after.Id != main.Id || after.PixelWidth != main.PixelWidth || after.PixelHeight != main.PixelHeight
                || after.Scale != main.Scale
                || time.GetElapsedTime(started) >= _timing.ModeSettleLimit)
            {
                if (after is not null)
                    log.LogInformation("display {Id} now {Width}x{Height} at {Scale}x ({PointWidth}x{PointHeight} points); the desktop gets {Ms} ms to redraw",
                                       after.Id, after.PixelWidth, after.PixelHeight, after.Scale, after.PointWidth, after.PointHeight, (int)_timing.LayoutSettle.TotalMilliseconds);
                _settlingSince = time.GetTimestamp();
                return now;
            }
            await Task.Delay(_timing.ModePollInterval, time, CancellationToken.None).ConfigureAwait(false);
        }
    }

    /// <summary>The device's key fingerprint, or this session's own id before it is known.</summary>
    private string Device => device() is { Length: > 0 } key ? key : owner.ToString();
}
