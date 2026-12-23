using Microsoft.Extensions.Logging;
using Vantage.Protocol.Adaptive;
using Vantage.Protocol.Messages;
using Vantage.Protocol.Transport;
using Vantage.Protocol.Video;
using Vantage.Protocol.Wire;

namespace Vantage.Protocol.Host;

/// <summary>
/// Captured frame → <c>videoConfig</c>/<c>videoFrame</c> on the wire, for one capture of one screen
/// session: idle suppression, adaptive frame rate and max QP, latest frame wins with up to two encodes in
/// flight, no new encode while the lane is backed up (the newest frame waits, as a P-frame), a
/// keyframe when one is due (stream start, <c>requestKeyframe</c>, a dropped frame, bad output),
/// Annex-B → AVCC/HVCC with the parameter sets pulled out, <c>videoConfig</c> before an IDR whose sets changed, waiting for an IDR before any frame,
/// P-frames dropped under backpressure, and the idle sharpening pass: once the picture has held
/// still for <see cref="IdleSharpenDelay"/>, the last frame is encoded once more under the preset's
/// <see cref="AdaptiveController.IdleMaxQP"/>, so text left soft by motion's ceiling sharpens when
/// the screen stops (the Mac's <c>VideoPacer</c> does the same).
/// </summary>
/// <remarks>
/// Everything runs on the session's <see cref="SerialQueue"/>; encoder callbacks only post onto it.
/// The encoder's contract is that every accepted encode ends in one sink call, but the pipeline
/// doesn't depend on it: an encode with no word back within <see cref="EncodeStallLimit"/> is given
/// up on and a keyframe forced, so a lost callback can never leave the picture frozen with one
/// frame "in flight" for good (which happened on the Mac). Every encode gets a number, and the sink
/// call that answers it carries that number back, so an answer from an encode already given up on
/// is recognised and dropped: it never clears the encode that replaced it, its stall timer or its
/// keyframe, and a lost answer never shifts the accounting of the answers after it. A stall timeout
/// acts only when it was armed for the encode still in flight and that encode's deadline has passed;
/// one that was already queued when the encode finished does nothing.
/// </remarks>
internal sealed class VideoPipeline : IAsyncDisposable
{
    /// <summary>An encode with no sink call within this long is treated as lost.</summary>
    public static readonly TimeSpan EncodeStallLimit = TimeSpan.FromSeconds(1);

    /// <summary>How long the picture must stay still before its one sharpening re-encode.</summary>
    public static readonly TimeSpan IdleSharpenDelay = TimeSpan.FromMilliseconds(300);

    private readonly IVideoEncoder _encoder;
    private readonly ICaptureStream _capture;
    private readonly int _targetFps;
    private readonly int _maxInFlight;
    private readonly AdaptiveController _adaptive;
    private readonly IVideoLane _lane;
    private readonly SerialQueue _queue;
    private readonly TimeProvider _time;
    private readonly Func<Exception, Task> _onEncoderFailed;
    private readonly ILogger _log;
    private readonly ITimer _stall;
    private readonly ITimer _sharpen;
    private readonly List<InFlightEncode> _inFlight = new(2);
    private ICapturedFrame? _latest;
    private bool _latestObserved;
    private bool _replacedUnobserved;
    private bool _pendingEncode;
    private long _lastEncodeId;
    private bool _stallArmed;
    private DateTimeOffset? _readinessDeadline;
    private bool _sharpenArmed;
    private bool _sharpenPending;
    private DateTimeOffset _sharpenDueAt;
    private bool _sharpenDue; // the idle timer fired while an encode was in flight: sharpen once idle
    private bool _needsKeyframe = true;
    private bool _dropUntilKeyframe = true;
    private bool _backlogNoted; // this backlog has cost its bitrate cut; LaneDrainedAsync ends it
    private bool _configSent;
    private byte[][]? _lastParameterSets;
    private ulong _sequence;
    private ulong _framesSent;
    private ulong _idleSkipped;
    private int _stalls;
    private int _failuresInARow; // encodes in a row that came to nothing: given up on, or EncodeAsync threw
    private bool _failed; // FailureLimit reached: nothing more is encoded, and the session replaces the encoder
    private EncodingMode _loggedMode = EncodingMode.Motion;
    private int _currentFps;
    private int _currentMaxQP; // what the encoder was last told
    private bool _disposed;

    private readonly record struct InFlightEncode(long Id, DateTimeOffset Deadline, bool Forced);

    /// <param name="encoder">Made for <paramref name="capture"/> and not yet started; the pipeline starts and disposes it.</param>
    /// <param name="capture">The capture the frames come from (its frame rate follows the adaptive controller).</param>
    /// <param name="codec">What <paramref name="encoder"/> produces.</param>
    /// <param name="targetFps">The device's <c>targetFPS</c>: the adaptive rate never exceeds it.</param>
    /// <param name="adaptive">The controller made for this stream, already at its starting bitrate.</param>
    /// <param name="lane">Where frames go.</param>
    /// <param name="queue">The session's queue; every method here runs on it.</param>
    /// <param name="time">Clock for the stall limit.</param>
    /// <param name="firstSequence">The next <c>videoFrame.sequence</c>; numbering continues across captures.</param>
    /// <param name="onEncoderFailed">Called on the queue when the encoder reports an error (the session restarts capture).</param>
    /// <param name="log">The session's logger.</param>
    public VideoPipeline(IVideoEncoder encoder, ICaptureStream capture, VideoCodec codec, int targetFps, AdaptiveController adaptive, IVideoLane lane,
                         SerialQueue queue, TimeProvider time, ulong firstSequence, Func<Exception, Task> onEncoderFailed, ILogger log)
    {
        _encoder = encoder;
        _capture = capture;
        Codec = codec;
        _targetFps = targetFps;
        _maxInFlight = Math.Max(1, encoder.MaxInFlight);
        _adaptive = adaptive;
        _lane = lane;
        _queue = queue;
        _time = time;
        _sequence = firstSequence;
        _onEncoderFailed = onEncoderFailed;
        _log = log;
        _currentFps = targetFps;
        _currentMaxQP = adaptive.MaxQP;
        _startBitrate = adaptive.BitrateKbps;
        _stall = time.CreateTimer(_ => _queue.Post(StallAsync), null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
        _sharpen = time.CreateTimer(_ => _queue.Post(SharpenAsync), null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
        _encoder.InputReady += OnEncoderInputReady;
    }

    private bool CanStartEncode => _inFlight.Count < _maxInFlight && _encoder.CanAcceptInput;

    private bool WantsEncodeNow => _pendingEncode || (_needsKeyframe && _latest is not null);

    private void ArmReadinessWatchdogIfNeeded()
    {
        if (_disposed || _failed || _inFlight.Count > 0 || _encoder.CanAcceptInput || _lane.IsVideoBacklogged || !WantsEncodeNow)
            return;
        _readinessDeadline ??= _time.GetUtcNow() + EncodeStallLimit;
        EnsureStallTimerArmed();
    }

    private void RequireKeyframe()
    {
        _needsKeyframe = true;
        _dropUntilKeyframe = true;
    }

    /// <summary>The codec on the wire.</summary>
    public VideoCodec Codec { get; }

    /// <summary>The adaptive controller's current target.</summary>
    public int BitrateKbps => _adaptive.BitrateKbps;

    /// <summary>The link's round trip without queueing, NaN until the device has reported one.</summary>
    public double BaselineRttMillis => _adaptive.BaselineRttMillis;

    /// <summary>
    /// Called on the queue with a <see cref="StreamStats"/> whenever the bitrate moves (frames lost,
    /// the lane backed up, a quality change moved its floor), measured against the stream's starting
    /// bitrate, so the device can say when the picture is held back for the connection. Devices
    /// before this ignore the kind, which they have always decoded.
    /// </summary>
    public Action<StreamStats>? BitrateChanged { get; set; }

    /// <summary>
    /// Encodes in a row that came to nothing (given up on after <see cref="EncodeStallLimit"/>, or
    /// <c>EncodeAsync</c> threw) before the encoder counts as broken: nothing more is encoded and the
    /// session hears it as an encoder failure (issue #48: each was retried at once as a keyframe, for good).
    /// </summary>
    public const int FailureLimit = 4;

    /// <summary>The first frame this pipeline's encoder produced went out (the supervisor's <c>EncoderWorked</c>).</summary>
    public Action? FirstFrameSent { get; set; }

    private int? _startBitrate;

    private void SetBitrate(int kbps)
    {
        _encoder.SetBitrate(kbps);
        BitrateChanged?.Invoke(new StreamStats
        {
            CaptureFPS = _currentFps, EncodeMillis = 0, BitrateKbps = kbps, TargetBitrateKbps = _startBitrate ?? kbps,
            FramesSent = _framesSent, FramesSkipped = 0,
        });
    }

    /// <summary>The <c>videoFrame.sequence</c> the next frame gets; the next pipeline starts here.</summary>
    public ulong NextSequence => _sequence;

    /// <summary>Starts the encoder; its output comes back through this pipeline.</summary>
    public void Start() => _encoder.Start(new Sink(this));

    /// <summary>A frame from the capture (ownership passes here). Checks capacity before evaluating DirtyRatio, then encodes or keeps it as the latest.</summary>
    public async Task IngestAsync(ICapturedFrame frame)
    {
        if (_disposed || _failed)
        {
            frame.Dispose();
            return;
        }
        var previous = _latest;
        if (previous is not null && !_latestObserved) _replacedUnobserved = true;
        _latest = frame;
        _latestObserved = false;
        previous?.Dispose();

        // Check pipeline, encoder input readiness, and connection capacity before spending GPU/CPU work computing DirtyRatio.
        if (!CanStartEncode)
        {
            _pendingEncode = true;
            ArmReadinessWatchdogIfNeeded();
            return;
        }
        if (_lane.TryMarkBacklogged())
        {
            NoteBacklog();
            _pendingEncode = true; // LaneDrainedAsync brings it back
            return;
        }
        await EncodeLatestAsync().ConfigureAwait(false);
    }

    /// <summary>
    /// The link is behind: one bitrate cut per backlog. Nothing encoded is lost by waiting, so no
    /// keyframe is due; a keyframe here would only add to what the link is already behind on.
    /// </summary>
    private void NoteBacklog()
    {
        if (_backlogNoted) return;
        _backlogNoted = true;
        if (_adaptive.NoteBacklog() is { } bitrate) SetBitrate(bitrate);
    }

    /// <summary>The client (or the session) needs an IDR. A static screen sends no new frames, so the last one is re-encoded now.</summary>
    public async Task RequestKeyframeAsync()
    {
        RequireKeyframe();
        if (CanStartEncode) await EncodeLatestAsync().ConfigureAwait(false);
        else if (_latest is not null)
        {
            _pendingEncode = true;
            ArmReadinessWatchdogIfNeeded();
        }
    }

    /// <summary>The video lane emptied after a backlog: what waited can go now.</summary>
    public async Task LaneDrainedAsync()
    {
        _backlogNoted = false;
        if (WantsEncodeNow && CanStartEncode) await EncodeLatestAsync().ConfigureAwait(false);
        else ArmReadinessWatchdogIfNeeded();
    }

    private void OnEncoderInputReady() => _queue.Post(InputReadyAsync);

    private async Task InputReadyAsync()
    {
        if (_disposed || _failed) return;
        if (_encoder.CanAcceptInput) _readinessDeadline = null;
        if (WantsEncodeNow && CanStartEncode)
            await EncodeLatestAsync().ConfigureAwait(false);
        else if (_sharpenDue && _inFlight.Count == 0 && _encoder.CanAcceptInput)
            await EncodeLatestAsync(sharpening: true).ConfigureAwait(false);
        else
            ArmReadinessWatchdogIfNeeded();
    }

    /// <summary>Input arrived (any thread): the adaptive controller holds motion rate for a moment.</summary>
    public void NoteInput() => _adaptive.NoteInput();

    /// <summary>The device picked another quality preset: rates and ceilings follow from the next frame, a raised floor at once.</summary>
    public void SetQuality(QualityPreset preset)
    {
        if (_adaptive.SetPreset(preset) is { } bitrate) SetBitrate(bitrate);
        var fps = Math.Min(_adaptive.Fps, _targetFps);
        if (fps != _currentFps)
        {
            _currentFps = fps;
            _capture.SetFrameRate(fps);
            _encoder.SetFrameRate(fps);
        }
        if (_adaptive.IdleMaxQP is null)
        {
            _sharpenDue = false;
            ArmSharpen(false);
        }
    }

    /// <summary>The client's <c>qualityFeedback</c>: a bitrate change goes to the encoder at once.</summary>
    public void ApplyFeedback(QualityFeedback feedback)
    {
        if (_adaptive.Apply(feedback) is { } bitrate) SetBitrate(bitrate);
    }

    /// <summary>Stops: no more output is taken, the latest frame and the encoder are released.</summary>
    public async ValueTask DisposeAsync()
    {
        if (_disposed) return;
        _disposed = true;
        _readinessDeadline = null;
        _encoder.InputReady -= OnEncoderInputReady;
        _stall.Dispose();
        _sharpen.Dispose();
        _latest?.Dispose();
        _latest = null;
        try
        {
            await _encoder.DisposeAsync().ConfigureAwait(false);
        }
        catch (Exception error)
        {
            _log.LogError("stopping {Type} failed: {Error}", _encoder.GetType().Name, error.Message);
        }
    }

    /// <summary>
    /// Encodes the newest frame (forcing an IDR when one is due), unless the video lane is backed up:
    /// then it waits for the lane to drain. <paramref name="sharpening"/>: the idle pass, under the
    /// preset's idle ceiling; every other encode puts the mode's ceiling back first and arms the idle timer again.
    /// </summary>
    private async Task EncodeLatestAsync(bool sharpening = false)
    {
        if (_disposed || _failed || _latest is not { } frame) return;
        if (sharpening && _inFlight.Count > 0) return;
        if (!CanStartEncode)
        {
            if (sharpening) _sharpenDue = true;
            else
            {
                _pendingEncode = true;
                ArmReadinessWatchdogIfNeeded();
            }
            return;
        }
        _readinessDeadline = null;
        if (_lane.TryMarkBacklogged())
        {
            if (!sharpening) NoteBacklog();
            _pendingEncode = true; // LaneDrainedAsync brings it back
            return;
        }

        if (!_latestObserved)
        {
            _latestObserved = true;
            var dirtyRatio = frame.DirtyRatio;
            var fps = Math.Min(_adaptive.Observe(dirtyRatio), _targetFps);
            if (_adaptive.Mode != _loggedMode)
            {
                _loggedMode = _adaptive.Mode;
                _log.LogInformation("video mode {Mode} (max QP {QP}); {Skipped} unchanged frames skipped so far",
                                    _loggedMode == EncodingMode.Text ? "text" : "motion", _adaptive.MaxQP, _idleSkipped);
            }
            if (fps != _currentFps)
            {
                _currentFps = fps;
                _capture.SetFrameRate(fps);
                _encoder.SetFrameRate(fps);
            }
            // Idle suppression: skip a static frame, unless a keyframe is due or this frame replaced
            // an earlier parked frame whose changes were never observed or encoded.
            if (!sharpening && !_replacedUnobserved && dirtyRatio <= HostSessionCore.IdleDirtyRatio && !_needsKeyframe && _framesSent > 0)
            {
                _idleSkipped++;
                _pendingEncode = false;
                return;
            }
        }

        _pendingEncode = false;
        _replacedUnobserved = false;
        var force = _needsKeyframe;
        _needsKeyframe = false;
        var idleQP = _adaptive.IdleMaxQP;
        // A keyframe still owed goes out under the mode's ceiling (an IDR at the idle one would be
        // huge) and arms the pass again.
        sharpening &= idleQP is not null && !force;
        var maxQP = sharpening ? idleQP!.Value : _adaptive.MaxQP;
        if (maxQP != _currentMaxQP)
        {
            _currentMaxQP = maxQP;
            _encoder.SetMaxQP(maxQP);
        }
        _sharpenDue = false;
        if (!sharpening) ArmSharpen(idleQP is not null);
        var encodeId = ++_lastEncodeId;
        var deadline = _time.GetUtcNow() + EncodeStallLimit;
        _inFlight.Add(new InFlightEncode(encodeId, deadline, force));
        EnsureStallTimerArmed();
        try
        {
            await _encoder.EncodeAsync(frame, force, encodeId, CancellationToken.None).ConfigureAwait(false);
        }
        catch (Exception error)
        {
            RemoveInFlight(encodeId, out _);
            if (force) RequireKeyframe();
            _log.LogError("encode failed: {Error}", error.Message);
            NoteFailure("encode failed: " + error.Message);
        }
    }

    private void EnsureStallTimerArmed()
    {
        if (_stallArmed) return;
        var nextDeadline = _inFlight.Count > 0 ? _inFlight[0].Deadline : _readinessDeadline;
        if (nextDeadline is null) return;
        var delay = nextDeadline.Value - _time.GetUtcNow();
        if (delay < TimeSpan.Zero) delay = TimeSpan.Zero;
        _stallArmed = true;
        _stall.Change(delay, Timeout.InfiniteTimeSpan);
    }

    private bool RemoveInFlight(long encodeId, out InFlightEncode removed)
    {
        for (var i = 0; i < _inFlight.Count; i++)
        {
            if (_inFlight[i].Id == encodeId)
            {
                removed = _inFlight[i];
                _inFlight.RemoveAt(i);
                return true;
            }
        }
        removed = default;
        return false;
    }

    /// <summary>
    /// Replace a silent encoder on the first startup timeout, otherwise after
    /// <see cref="FailureLimit"/> consecutive failures. The session disposes it on the queue.
    /// </summary>
    private bool NoteFailure(string reason, bool timedOut = false)
    {
        _failuresInARow++;
        if (_failuresInARow < FailureLimit && !(timedOut && _framesSent == 0)) return false;
        if (_failed) return true;
        _failed = true;
        var message = _framesSent == 0 ? $"encoder startup failed: {reason}" : $"{_failuresInARow} encodes in a row failed, the last: {reason}";
        _log.LogError("giving up on the encoder: {Reason}", message);
        _queue.Post(async () =>
        {
            if (_disposed) return;
            await _onEncoderFailed(new EncoderFailedException(message)).ConfigureAwait(false);
        });
        return true;
    }

    /// <summary>Updates the still-picture deadline without per-frame timer churn.</summary>
    private void ArmSharpen(bool arm)
    {
        if (!arm)
        {
            _sharpenPending = false;
            _sharpenDue = false;
            return;
        }
        _sharpenPending = true;
        _sharpenDueAt = _time.GetUtcNow() + IdleSharpenDelay;
        if (!_sharpenArmed)
        {
            _sharpenArmed = true;
            _sharpen.Change(IdleSharpenDelay, Timeout.InfiniteTimeSpan);
        }
    }

    /// <summary>
    /// The idle sharpen timer fired. If the screen has stayed still past <see cref="IdleSharpenDelay"/>
    /// since the last non-sharpening encode, runs one sharpening re-encode; otherwise re-arms for the
    /// remaining wait without per-frame timer resets.
    /// </summary>
    private async Task SharpenAsync()
    {
        _sharpenArmed = false;
        if (_disposed || !_sharpenPending || _adaptive.IdleMaxQP is null || _latest is null || _pendingEncode)
        {
            _sharpenPending = false;
            return;
        }
        var remaining = _sharpenDueAt - _time.GetUtcNow();
        if (remaining > TimeSpan.Zero)
        {
            _sharpenArmed = true;
            _sharpen.Change(remaining, Timeout.InfiniteTimeSpan);
            return;
        }
        _sharpenPending = false;
        if (_inFlight.Count > 0 || !_encoder.CanAcceptInput)
        {
            _sharpenDue = true;
            return;
        }
        await EncodeLatestAsync(sharpening: true).ConfigureAwait(false);
    }

    /// <summary>The encoder answered encode <paramref name="encodeId"/>; only encodes still in flight are accepted.</summary>
    private async Task EmitAsync(long encodeId, EncodedFrame? output)
    {
        if (_disposed || _failed)
        {
            output?.Dispose();
            return;
        }
        if (!RemoveInFlight(encodeId, out var finished))
        {
            // An encode given up on (or one whose EncodeAsync threw) answered after all: the picture has
            // moved on to a keyframe, so this frame is dropped and the current encode's state left alone.
            output?.Dispose();
            _log.LogInformation("encode {Id} answered after it was given up on; {What} dropped", encodeId, output is null ? "the skip" : "its frame");
            return;
        }
        if (output is not null)
        {
            var sentKeyframe = Send(output);
            if (finished.Forced && !sentKeyframe) RequireKeyframe();
        }
        else if (finished.Forced)
        {
            RequireKeyframe(); // the IDR it was asked for never came: the next encode is one
        }
        // Media Foundation can answer a timed-out input with a skip. A run of skips
        // or unusable keyframes before the first picture must not keep startup alive forever.
        if (_framesSent > 0) _failuresInARow = 0;
        else if (NoteFailure("no decodable first picture", finished.Deadline <= _time.GetUtcNow())) return;
        if (WantsEncodeNow && CanStartEncode)
            await EncodeLatestAsync().ConfigureAwait(false);
        else if (_sharpenDue && _inFlight.Count == 0 && _encoder.CanAcceptInput)
            await EncodeLatestAsync(sharpening: true).ConfigureAwait(false);
        else
            ArmReadinessWatchdogIfNeeded();
    }

    /// <summary>
    /// The stall timer fired. Checks the oldest in-flight encode (or a parked frame waiting on
    /// <see cref="IVideoEncoder.CanAcceptInput"/> with nothing in flight) against its deadline; if
    /// expired, abandons/counts the stall, forces a keyframe, and re-arms until <see cref="FailureLimit"/>.
    /// </summary>
    private async Task StallAsync()
    {
        _stallArmed = false;
        if (_disposed || _failed) return;
        var now = _time.GetUtcNow();
        if (_inFlight.Count == 0)
        {
            if (_readinessDeadline is not { } readyDeadline) return;
            if (_encoder.CanAcceptInput || _lane.IsVideoBacklogged || !WantsEncodeNow)
            {
                _readinessDeadline = null;
                if (CanStartEncode && WantsEncodeNow) await EncodeLatestAsync().ConfigureAwait(false);
                return;
            }
            var waitRemaining = readyDeadline - now;
            if (waitRemaining > TimeSpan.Zero)
            {
                _stallArmed = true;
                _stall.Change(waitRemaining, Timeout.InfiniteTimeSpan);
                return;
            }
            _readinessDeadline = null;
            _stalls++;
            _log.LogWarning("encoder did not request input within {Ms} ms ({Count} stalls so far); forcing a keyframe",
                            (int)EncodeStallLimit.TotalMilliseconds, _stalls);
            RequireKeyframe();
            if (NoteFailure($"encoder did not request input in {(int)EncodeStallLimit.TotalMilliseconds} ms", timedOut: true)) return;
            ArmReadinessWatchdogIfNeeded();
            return;
        }
        var oldest = _inFlight[0];
        var remaining = oldest.Deadline - now;
        if (remaining > TimeSpan.Zero)
        {
            _stallArmed = true;
            _stall.Change(remaining, Timeout.InfiniteTimeSpan);
            return;
        }
        _inFlight.RemoveAt(0);
        _stalls++;
        _log.LogWarning("encode {Id} returned nothing for {Ms} ms ({Count} stalls so far); giving up on it and forcing a keyframe",
                        oldest.Id, (int)EncodeStallLimit.TotalMilliseconds, _stalls);
        RequireKeyframe();
        if (_inFlight.Count > 0) EnsureStallTimerArmed();
        if (NoteFailure($"no answer from the encoder in {(int)EncodeStallLimit.TotalMilliseconds} ms", timedOut: true)) return;
        await EncodeLatestAsync().ConfigureAwait(false);
        if (_inFlight.Count == 0) ArmReadinessWatchdogIfNeeded();
    }

    private bool Send(EncodedFrame output)
    {
        // Fast path: encoder already converted Annex-B → AVCC in a single pass into a pooled wire buffer.
        if (output.Format == NalFormat.Avcc && output.WireBuffer is { } preFramed)
        {
            if (output.Data.Length == 0)
            {
                preFramed.Dispose();
                return false;
            }
            if ((_needsKeyframe || _dropUntilKeyframe) && !output.IsKeyframe)
            {
                preFramed.Dispose();
                return false;
            }
            if (output.IsKeyframe && WireParameterSets(null, null, null, output.ParameterSets) is { } preSets
                && (!_configSent || _lastParameterSets is null || !SameSets(preSets, _lastParameterSets)))
            {
                _lane.PostVideo(new VideoConfig
                {
                    Codec = Codec,
                    Width = output.Width,
                    Height = output.Height,
                    ParameterSets = preSets,
                    NalLengthSize = 4,
                    Fps = _currentFps,
                }, droppable: false);
                _lastParameterSets = preSets;
                _configSent = true;
            }
            if (!_configSent)
            {
                RequireKeyframe();
                preFramed.Dispose();
                return false;
            }
            var preFrame = new VideoFrame
            {
                Sequence = _sequence++,
                CaptureNanos = output.CaptureNanos,
                IsKeyframe = output.IsKeyframe,
                Width = (uint)output.Width,
                Height = (uint)output.Height,
                Data = output.Data,
            };
            if (_lane.PostVideoFrame(preFrame, preFramed, droppable: !output.IsKeyframe))
            {
                if (_framesSent == 0) FirstFrameSent?.Invoke();
                _framesSent++;
                if (output.IsKeyframe) _dropUntilKeyframe = false;
                return output.IsKeyframe;
            }
            RequireKeyframe();
            NoteBacklog();
            return false;
        }

        // Standard path: Annex-B (single-pass SIMD into pooled wire buffer) or unpooled AVCC.
        PooledBuffer? pooledWire = null;
        ReadOnlyMemory<byte> avcc;
        bool isKeyframe;
        byte[]? vps = null, sps = null, pps = null;
        try
        {
            if (output.Format == NalFormat.AnnexB)
            {
                var pooledAu = AnnexB.ToPooledAvcc(output.Data.Span, Codec, prefixOffset: VideoFrame.WireHeaderLength);
                pooledWire = pooledAu.Buffer;
                avcc = pooledAu.Avcc;
                isKeyframe = pooledAu.IsKeyframe;
                vps = pooledAu.Vps;
                sps = pooledAu.Sps;
                pps = pooledAu.Pps;
            }
            else
            {
                var unit = AnnexB.FromUnits(AnnexB.SplitAvcc(output.Data), Codec);
                avcc = unit.Avcc;
                isKeyframe = unit.IsKeyframe;
                vps = unit.Vps;
                sps = unit.Sps;
                pps = unit.Pps;
            }
        }
        catch (FormatException error)
        {
            pooledWire?.Dispose();
            output.Dispose();
            _log.LogError("encoder output didn't parse: {Error}", error.Message);
            RequireKeyframe();
            return false;
        }
        output.Dispose();

        if (avcc.Length == 0)
        {
            pooledWire?.Dispose();
            return false;
        }
        if ((_needsKeyframe || _dropUntilKeyframe) && !isKeyframe)
        {
            pooledWire?.Dispose();
            return false;
        }
        if (isKeyframe && WireParameterSets(vps, sps, pps, output.ParameterSets) is { } sets
            && (!_configSent || _lastParameterSets is null || !SameSets(sets, _lastParameterSets)))
        {
            _lane.PostVideo(new VideoConfig
            {
                Codec = Codec,
                Width = output.Width,
                Height = output.Height,
                ParameterSets = sets,
                NalLengthSize = 4,
                Fps = _currentFps,
            }, droppable: false);
            _lastParameterSets = sets;
            _configSent = true;
        }
        if (!_configSent)
        {
            // The client can't decode anything before a videoConfig: wait for an IDR.
            RequireKeyframe();
            pooledWire?.Dispose();
            return false;
        }
        var frame = new VideoFrame
        {
            Sequence = _sequence++,
            CaptureNanos = output.CaptureNanos,
            IsKeyframe = isKeyframe,
            Width = (uint)output.Width,
            Height = (uint)output.Height,
            Data = avcc,
        };
        if (_lane.PostVideoFrame(frame, pooledWire, droppable: !isKeyframe))
        {
            if (_framesSent == 0) FirstFrameSent?.Invoke();
            _framesSent++;
            if (isKeyframe) _dropUntilKeyframe = false;
            return isKeyframe;
        }
        // The link is behind: this P-frame is gone, so the picture needs an IDR once it catches up.
        RequireKeyframe();
        NoteBacklog();
        return false;
    }

    /// <summary>
    /// The keyframe's parameter sets in wire order for the codec (H.264 <c>[SPS, PPS]</c>, HEVC
    /// <c>[VPS, SPS, PPS]</c>), each from the AU or else from what the encoder handed over beside
    /// it; null while any is missing.
    /// </summary>
    private byte[][]? WireParameterSets(byte[]? unitVps, byte[]? unitSps, byte[]? unitPps, IReadOnlyList<byte[]>? side)
    {
        byte[]? Side(int type) => side?.FirstOrDefault(p => NalType.Of(p, Codec) == type);
        if (Codec == VideoCodec.Hevc)
        {
            var vps = unitVps ?? Side(HevcNalType.Vps);
            var hevcSps = unitSps ?? Side(HevcNalType.Sps);
            var hevcPps = unitPps ?? Side(HevcNalType.Pps);
            return vps is not null && hevcSps is not null && hevcPps is not null ? [vps, hevcSps, hevcPps] : null;
        }
        var sps = unitSps ?? Side(NalType.Sps);
        var pps = unitPps ?? Side(NalType.Pps);
        return sps is not null && pps is not null ? [sps, pps] : null;
    }

    private static bool SameSets(byte[][] a, byte[][] b) =>
        a.Length == b.Length && a.Zip(b).All(pair => pair.First.AsSpan().SequenceEqual(pair.Second));

    /// <summary>Forwards encoder output onto the session queue; a replaced pipeline's late output is ignored there.</summary>
    private sealed class Sink(VideoPipeline pipeline) : IEncodedFrameSink
    {
        public void OnFrame(long encodeId, EncodedFrame frame)
        {
            if (!pipeline._queue.Post(() => pipeline.EmitAsync(encodeId, frame))) frame.Dispose();
        }

        public void OnFrameSkipped(long encodeId) => pipeline._queue.Post(() => pipeline.EmitAsync(encodeId, null));

        public void OnError(Exception error) => pipeline._queue.Post(async () =>
        {
            if (pipeline._disposed) return;
            pipeline._log.LogError("encoder failed: {Error}", error.Message);
            await pipeline._onEncoderFailed(error).ConfigureAwait(false);
        });
    }
}
