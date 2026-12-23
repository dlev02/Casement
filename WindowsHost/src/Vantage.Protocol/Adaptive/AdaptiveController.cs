using Vantage.Protocol.Messages;

namespace Vantage.Protocol.Adaptive;

/// <summary>Text (static, crisp) or motion (smooth) encoding.</summary>
public enum EncodingMode
{
    Text,
    Motion,
}

/// <summary>
/// What a <see cref="QualityPreset"/> asks of the stream (the Mac's <c>AdaptiveController.Profile</c>,
/// same numbers): frame rate and quantiser ceiling for text and motion, the ceiling of the one
/// re-encode a still picture gets (null: none), and the bitrate floor.
/// </summary>
public readonly record struct QualityProfile(int TextFps, int MotionFps, int TextMaxQP, int MotionMaxQP, int? IdleMaxQP, int MinBitrateKbps)
{
    /// <summary>Balanced (<c>auto</c>), Fluid (<c>motion</c>), Sharp Text (<c>text</c>), and <c>maximum</c> (not offered in Casement).</summary>
    public static QualityProfile For(QualityPreset preset) => preset switch
    {
        QualityPreset.Motion => new(TextFps: 60, MotionFps: 120, TextMaxQP: 36, MotionMaxQP: 44, IdleMaxQP: null, MinBitrateKbps: 2_000),
        QualityPreset.Text => new(TextFps: 30, MotionFps: 60, TextMaxQP: 24, MotionMaxQP: 36, IdleMaxQP: 14, MinBitrateKbps: 8_000),
        QualityPreset.Maximum => new(TextFps: 30, MotionFps: 60, TextMaxQP: 24, MotionMaxQP: 34, IdleMaxQP: 18, MinBitrateKbps: 10_000),
        _ => new(TextFps: 30, MotionFps: 120, TextMaxQP: 32, MotionMaxQP: 44, IdleMaxQP: 20, MinBitrateKbps: 2_000),
    };
}

/// <summary>
/// AIMD bitrate and text/motion frame rate (Mac <c>AdaptiveController</c>, spec §9.1), shaped by the
/// device's <see cref="QualityPreset"/>. Pure logic; not thread-safe (the session calls it from its
/// own queue).
/// </summary>
public sealed class AdaptiveController
{
    public const int MinBitrateKbps = 2_000;
    public const int MaxBitrateKbps = 60_000;
    public const int TextFps = 30;
    public const int MotionFps = 60;
    /// <summary>No device shows more than this; 240 would only double the cost (Mac <c>AdaptiveController.maxFPS</c>).</summary>
    public const int MaxFps = 120;

    /// <summary>The stream's frame-rate ceiling: what the device asked for, no faster than the display refreshes, never over <see cref="MaxFps"/>.</summary>
    public static int FpsCap(int requested, double displayRefresh)
    {
        var refresh = displayRefresh >= 1 ? (int)Math.Round(displayRefresh) : 60;
        return Math.Max(1, Math.Min(requested, Math.Min(refresh, MaxFps)));
    }

    /// <summary>Minimum spacing between multiplicative bitrate cuts so a burst of loss events never collapses bitrate.</summary>
    public static readonly TimeSpan LossCooldown = TimeSpan.FromSeconds(1);
    /// <summary>Smoothed dirty ratio below which Motion switches down to Text (hysteresis lower bound).</summary>
    public const double EnterTextThreshold = 0.015;
    /// <summary>Smoothed dirty ratio above which Text switches up to Motion (hysteresis upper bound).</summary>
    public const double EnterMotionThreshold = 0.03;
    /// <summary>RTT elevation over baseline (ms) that pauses upward bitrate probing.</summary>
    public const double RttHoldDeltaMs = 20.0;
    /// <summary>RTT elevation over baseline (ms) that signals bufferbloat/congestion when also ≥ 1.8× baseline (or ≥ 80 ms absolute delta).</summary>
    public const double RttCongestionDeltaMs = 50.0;

    private readonly TimeProvider _time;
    private double _smoothedDirty;
    private double _baselineRttMs = double.NaN;
    private DateTimeOffset _lastAdjustment = DateTimeOffset.MinValue;
    private DateTimeOffset _lastLossCut = DateTimeOffset.MinValue;
    private DateTimeOffset _probeHoldUntil = DateTimeOffset.MinValue;
    // Input keeps the frame rate up for a moment: a moving pointer dirties too little of the
    // screen to leave text mode, so it would otherwise update at 30 fps.
    // Written from the input lane, so ticks rather than a DateTimeOffset, which can tear.
    private long _inputHoldUntilTicks;

    /// <param name="startBitrateKbps">Where AIMD starts; raised to the preset's floor.</param>
    /// <param name="time">The session's clock.</param>
    /// <param name="preset">The device's <c>selectDisplay.quality</c>.</param>
    public AdaptiveController(int startBitrateKbps, TimeProvider? time = null, QualityPreset preset = QualityPreset.Auto)
    {
        _time = time ?? TimeProvider.System;
        Preset = preset;
        Profile = QualityProfile.For(preset);
        BitrateKbps = Math.Max(startBitrateKbps, Profile.MinBitrateKbps);
    }

    public int BitrateKbps { get; private set; }
    public EncodingMode Mode { get; private set; } = EncodingMode.Motion;

    /// <summary>The device's quality preset.</summary>
    public QualityPreset Preset { get; private set; }

    /// <summary>What <see cref="Preset"/> asks of the stream.</summary>
    public QualityProfile Profile { get; private set; }

    /// <summary>Quantiser ceiling for the mode (Balanced: 32 keeps text crisp, 44 lets motion through).</summary>
    public int MaxQP => Mode == EncodingMode.Text ? Profile.TextMaxQP : Profile.MotionMaxQP;

    /// <summary>The ceiling for the one re-encode a still picture gets; null when the preset has none (Fluid).</summary>
    public int? IdleMaxQP => Profile.IdleMaxQP;

    /// <summary>Frame rate for the current mode, or the motion rate within a second of input.</summary>
    public int Fps => Mode == EncodingMode.Motion || _time.GetUtcNow().UtcTicks < Volatile.Read(ref _inputHoldUntilTicks) ? Profile.MotionFps : Profile.TextFps;

    /// <summary>The device picked another preset mid-stream: the ceilings, rates and floor follow (a bitrate under the new floor is raised; returns it then).</summary>
    public int? SetPreset(QualityPreset preset)
    {
        Preset = preset;
        Profile = QualityProfile.For(preset);
        if (BitrateKbps >= Profile.MinBitrateKbps) return null;
        BitrateKbps = Profile.MinBitrateKbps;
        return BitrateKbps;
    }

    /// <summary>Pointer, scroll, or key input: hold the motion frame rate for the next second. The mode (and so the QP ceiling) still follows the screen. Any thread.</summary>
    public void NoteInput() => Volatile.Write(ref _inputHoldUntilTicks, _time.GetUtcNow().AddSeconds(1).UtcTicks);

    /// <summary>The Mac's starting bitrate: <c>clamp(pixels × fps × 0.08 / 1000, 4 000, 60 000)</c> kbps.</summary>
    public static int StartBitrate(int pixels, int fps) =>
        (int)Math.Min(MaxBitrateKbps, Math.Max(4_000, pixels * (double)fps * 0.08 / 1000));

    /// <summary>Smooths the capture's dirty ratio (0.9/0.1) and picks the mode with hysteresis; returns the mode's frame rate.</summary>
    public int Observe(double dirtyRatio)
    {
        _smoothedDirty = _smoothedDirty * 0.9 + dirtyRatio * 0.1;
        if (Mode == EncodingMode.Motion && _smoothedDirty < EnterTextThreshold) Mode = EncodingMode.Text;
        else if (Mode == EncodingMode.Text && _smoothedDirty > EnterMotionThreshold) Mode = EncodingMode.Motion;
        return Fps;
    }

    /// <summary>
    /// Client feedback: loss (dropped frames, queue depth over 1, or severe RTT queue buildup) cuts
    /// 30 % (subject to <see cref="LossCooldown"/>, never under the preset's floor) and holds
    /// probing for 2 s; moderate RTT elevation pauses upward probing; otherwise +10 % every 2 s.
    /// Returns the new bitrate if it changed.
    /// </summary>
    public int? Apply(QualityFeedback feedback)
    {
        var rttCongestion = false;
        var rttHoldProbe = false;
        var rtt = feedback.RttMillis;
        if (rtt > 0 && double.IsFinite(rtt))
        {
            if (double.IsNaN(_baselineRttMs) || rtt < _baselineRttMs)
                _baselineRttMs = rtt;
            else
                _baselineRttMs = _baselineRttMs * 0.995 + rtt * 0.005;

            var queuingDelay = rtt - _baselineRttMs;
            rttCongestion = queuingDelay >= 80.0 || (queuingDelay >= RttCongestionDeltaMs && rtt >= _baselineRttMs * 1.8);
            rttHoldProbe = queuingDelay >= RttHoldDeltaMs;
        }
        return Adjust(loss: feedback.FramesDropped > 0 || feedback.QueueDepth > 1 || rttCongestion, holdProbe: rttHoldProbe);
    }

    /// <summary>The lowest round trip lately, so without what's queued on the way; NaN until one is reported.</summary>
    public double BaselineRttMillis => _baselineRttMs;

    /// <summary>The host's own send backlog held frames back or dropped one: treated as loss (spec §9.1).</summary>
    public int? NoteBacklog() => Adjust(loss: true);

    private int? Adjust(bool loss, bool holdProbe = false)
    {
        var now = _time.GetUtcNow();
        var previous = BitrateKbps;
        if (loss)
        {
            _probeHoldUntil = now.AddSeconds(2);
            if (_lastLossCut != DateTimeOffset.MinValue && now - _lastLossCut < LossCooldown) return null;
            BitrateKbps = Math.Max(Profile.MinBitrateKbps, (int)(BitrateKbps * 0.7));
            _lastLossCut = now;
        }
        else if (!holdProbe && now > _probeHoldUntil && now - _lastAdjustment > TimeSpan.FromSeconds(2))
        {
            BitrateKbps = Math.Min(MaxBitrateKbps, (int)(BitrateKbps * 1.1));
        }
        if (BitrateKbps == previous) return null;
        _lastAdjustment = now;
        return BitrateKbps;
    }
}
