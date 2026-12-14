using System.Net;
using System.Net.Sockets;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Time.Testing;
using Vantage.Protocol.Adaptive;
using Vantage.Protocol.Audio;
using Vantage.Protocol.Host;
using Vantage.Protocol.Input;
using Vantage.Protocol.Messages;
using Vantage.Protocol.Transport;
using Vantage.Protocol.Video;
using Vantage.Protocol.Wire;
using Vantage.SyntheticHost;

namespace Vantage.Protocol.Tests;

public class OptimizationTests
{
    private static readonly byte[] s_sps = [0x67, 0x64, 0x00, 0x28];
    private static readonly byte[] s_pps = [0x68, 0xEE, 0x3C];
    private static readonly byte[] s_aud = [0x09, 0xF0];
    private static readonly byte[] s_sei = [0x06, 0x05, 0x01, 0xAA];
    private static readonly byte[] s_idr = [0x65, 0x88, 0x84, 0x00, 0x21];
    private static readonly byte[] s_slice = [0x41, 0x9A, 0x02, 0x77];

    [Fact]
    public void SimdPooledAnnexBWireFrameMatchesStandardEncodeByteForByte()
    {
        // Mix 3-byte and 4-byte start codes, trailing zeros, AUD, SEI, SPS, PPS, and IDR.
        byte[] annexB =
        [
            0, 0, 1, .. s_aud, 0,
            0, 0, 0, 1, .. s_sps,
            0, 0, 1, .. s_pps, 0, 0,
            0, 0, 0, 1, .. s_sei,
            0, 0, 1, .. s_idr,
        ];

        using var pooled = AnnexB.ToPooledAvcc(annexB, VideoCodec.H264, prefixOffset: VideoFrame.WireHeaderLength);
        Assert.True(pooled.IsKeyframe);
        Assert.Equal(s_sps, pooled.Sps);
        Assert.Equal(s_pps, pooled.Pps);

        var frame = new VideoFrame
        {
            Sequence = 42,
            CaptureNanos = 123_456_789,
            IsKeyframe = pooled.IsKeyframe,
            Width = 3840,
            Height = 2160,
            Data = pooled.Avcc,
        };
        frame.WriteWireHeaders(pooled.Buffer.Span);

        var expected = MessageCodec.EncodeFrame(frame);
        Assert.Equal(expected, pooled.Buffer.Span.ToArray());

        var header = Frame.ReadHeader(pooled.Buffer.Span);
        Assert.Equal(MessageKind.VideoFrame, header.Kind);
        Assert.True(header.IsKnownKind);
        var decoded = Assert.IsType<VideoFrame>(MessageCodec.Decode(header.Kind, pooled.Buffer.Memory[Frame.HeaderLength..]));
        Assert.Equal(42UL, decoded.Sequence);
        Assert.True(decoded.IsKeyframe);
        Assert.Equal([0, 0, 0, (byte)s_idr.Length, .. s_idr], decoded.Data.ToArray());

        // Double-dispose is safe.
        pooled.Dispose();
        pooled.Dispose();
    }

    [Fact]
    public void SimdPooledAnnexBGrowsBufferWhenManyThreeByteStartCodesExpandLength()
    {
        // 400 tiny 1-byte P-slices with 3-byte start codes expand from 4 bytes each to 5 bytes each (+400 > +64 initial headroom).
        var raw = new List<byte>(1600);
        for (var i = 0; i < 400; i++) raw.AddRange([0, 0, 1, 0x41]);
        using var pooled = AnnexB.ToPooledAvcc(raw.ToArray(), VideoCodec.H264, prefixOffset: VideoFrame.WireHeaderLength);
        Assert.False(pooled.IsKeyframe);
        Assert.Equal(400 * 5, pooled.AvccLength);
        var units = AnnexB.SplitAvcc(pooled.Avcc);
        Assert.Equal(400, units.Count);
        Assert.All(units, u => Assert.Equal(new byte[] { 0x41 }, u.ToArray()));
    }

    [Fact]
    public void EncodeFramePooledMatchesEncodeFrameAcrossBinaryJsonAndEmptyMessages()
    {
        IMessage[] messages =
        [
            RequestKeyframe.Instance,
            new PointerEvent { Action = PointerAction.Move, Button = PointerButton.Left, X = 123.5f, Y = 456.25f, Modifiers = KeyModifiers.Shift },
            new AudioPacket { Sequence = 9, CaptureNanos = 999, FrameCount = 480, Data = new byte[] { 1, 2, 3, 4 } },
            new VideoConfig { Codec = VideoCodec.Hevc, Width = 3840, Height = 2160, ParameterSets = [s_sps, s_pps], NalLengthSize = 4, Fps = 120 },
            new Ping { SentAtNanos = 9_007_199_254_740_993 },
        ];
        foreach (var message in messages)
        {
            using var pooled = MessageCodec.EncodeFramePooled(message);
            Assert.Equal(MessageCodec.EncodeFrame(message), pooled.Span.ToArray());
        }
    }

    [Fact]
    public void AdaptiveLossCooldownStopsRapidConsecutiveCollapses()
    {
        var time = new ManualTime();
        var adaptive = new AdaptiveController(20_000, time);
        QualityFeedback Loss(double rtt = 10) => new()
        {
            RttMillis = rtt, DecodeMillis = 2, FramesReceived = 15, FramesDropped = 1, QueueDepth = 0, BytesReceived = 1, WindowSeconds = 0.25,
        };

        Assert.Equal(14_000, adaptive.Apply(Loss()));
        // Rapid consecutive loss/backlog events within LossCooldown must not stack cuts.
        time.Advance(TimeSpan.FromMilliseconds(200));
        Assert.Null(adaptive.Apply(Loss()));
        Assert.Null(adaptive.NoteBacklog());
        Assert.Equal(14_000, adaptive.BitrateKbps);

        // Once LossCooldown elapses, a new loss cuts again.
        time.Advance(AdaptiveController.LossCooldown);
        Assert.Equal(9_800, adaptive.Apply(Loss()));
    }

    [Fact]
    public void AdaptiveUsesRttForProbingHoldAndBufferbloatCongestion()
    {
        var time = new ManualTime();
        var adaptive = new AdaptiveController(20_000, time);
        QualityFeedback Steady(double rtt) => new()
        {
            RttMillis = rtt, DecodeMillis = 2, FramesReceived = 15, FramesDropped = 0, QueueDepth = 0, BytesReceived = 1, WindowSeconds = 0.25,
        };

        // Establish a 10 ms baseline RTT; steady RTT probes upward normally.
        time.Advance(TimeSpan.FromSeconds(3));
        Assert.Equal(22_000, adaptive.Apply(Steady(10)));

        // Moderate RTT elevation (+25 ms above baseline) pauses upward probing without cutting.
        time.Advance(TimeSpan.FromSeconds(3));
        Assert.Null(adaptive.Apply(Steady(35)));
        Assert.Equal(22_000, adaptive.BitrateKbps);

        // Severe RTT spike (+85 ms queuing delay) triggers a congestion cut.
        time.Advance(TimeSpan.FromSeconds(3));
        Assert.Equal(15_399, adaptive.Apply(Steady(95)));

        // A naturally high but steady 100 ms link (zero queuing delay) is NOT penalized.
        var distant = new AdaptiveController(20_000, time);
        time.Advance(TimeSpan.FromSeconds(3));
        Assert.Equal(22_000, distant.Apply(Steady(100)));
        time.Advance(TimeSpan.FromSeconds(3));
        Assert.Equal(24_200, distant.Apply(Steady(100)));
    }

    [Fact]
    public void AdaptiveDirtyRatioHysteresisAvoidsModeChatter()
    {
        var adaptive = new AdaptiveController(20_000);
        // Prime smoothed dirty ratio in Motion, then ease down into the deadband [0.015, 0.03] -> stays Motion.
        for (var i = 0; i < 60; i++) adaptive.Observe(0.1);
        Assert.Equal(EncodingMode.Motion, adaptive.Mode);
        for (var i = 0; i < 60; i++) adaptive.Observe(0.02);
        Assert.Equal(EncodingMode.Motion, adaptive.Mode);

        // Drop below EnterTextThreshold (0.015) -> switches to Text.
        for (var i = 0; i < 60; i++) adaptive.Observe(0.0);
        Assert.Equal(EncodingMode.Text, adaptive.Mode);

        // Rise into the deadband (0.025) -> stays Text (no chatter).
        for (var i = 0; i < 60; i++) adaptive.Observe(0.025);
        Assert.Equal(EncodingMode.Text, adaptive.Mode);

        // Rise above EnterMotionThreshold (0.03) -> switches back to Motion.
        for (var i = 0; i < 60; i++) adaptive.Observe(0.05);
        Assert.Equal(EncodingMode.Motion, adaptive.Mode);
    }

    [Fact]
    public void PointerMoveCoalescerMergesAbsoluteAndRelativeMovesAndSeparatesDistinctActions()
    {
        var coalescer = new PointerMoveCoalescer();
        Assert.False(coalescer.Enqueue(new PointerEvent { Action = PointerAction.Move, X = 10, Y = 20 }, out var f1));
        Assert.Null(f1);
        Assert.True(coalescer.Enqueue(new PointerEvent { Action = PointerAction.Move, X = 30, Y = 40 }, out var f2));
        Assert.Null(f2);
        Assert.True(coalescer.Enqueue(new PointerEvent { Action = PointerAction.Move, X = 50, Y = 60 }, out var f3));
        Assert.Null(f3);

        // Switching to MoveBy flushes the pending Move and starts a MoveBy accumulator.
        Assert.False(coalescer.Enqueue(new PointerEvent { Action = PointerAction.MoveBy, X = 2.5f, Y = -1.5f }, out var flushedMove));
        Assert.Equal((50f, 60f), (flushedMove!.X, flushedMove.Y));
        Assert.True(coalescer.Enqueue(new PointerEvent { Action = PointerAction.MoveBy, X = 3.5f, Y = 4.0f }, out var f4));
        Assert.Null(f4);

        var taken = coalescer.Take();
        Assert.NotNull(taken);
        Assert.Equal(PointerAction.MoveBy, taken.Action);
        Assert.Equal(6.0f, taken.X);
        Assert.Equal(2.5f, taken.Y);
        Assert.False(coalescer.HasPending);
    }

    [Fact]
    public async Task FramedConnectionDefaultsToFourVideoFramesAndPreservesKeyframesWhenEvictingStaleDeltas()
    {
        Assert.Equal(4, new FramedConnectionOptions().MaxQueuedVideoFrames);

        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var accept = listener.AcceptSocketAsync();
        var client = await FramedConnection.ConnectAsync("127.0.0.1", ((IPEndPoint)listener.LocalEndpoint).Port);
        // Keep host unstarted while queueing so we deterministically inspect queue policy before socket write.
        var host = new FramedConnection(await accept, new FramedConnectionOptions { MaxQueuedVideoFrames = 4 });
        var config = new VideoConfig { Codec = VideoCodec.H264, Width = 16, Height = 16, ParameterSets = [s_sps, s_pps], NalLengthSize = 4, Fps = 60 };
        VideoFrame P(ulong seq) => new() { Sequence = seq, CaptureNanos = 0, IsKeyframe = false, Width = 16, Height = 16, Data = new byte[] { 1, 2, 3, 4 } };
        VideoFrame K(ulong seq) => new() { Sequence = seq, CaptureNanos = 0, IsKeyframe = true, Width = 16, Height = 16, Data = new byte[] { 5, 6, 7, 8 } };

        Assert.True(host.PostVideo(config, droppable: false));
        Assert.True(host.PostVideo(P(1), droppable: true));
        Assert.True(host.PostVideo(P(2), droppable: true));
        Assert.True(host.PostVideo(P(3), droppable: true));
        // Lane is now at 4 frames: a 5th droppable P-frame is refused.
        Assert.False(host.PostVideo(P(4), droppable: true));
        // A non-droppable keyframe evicts the 3 stale droppable deltas while preserving VideoConfig!
        Assert.True(host.PostVideo(K(10), droppable: false));
        Assert.Equal(2, host.QueuedVideoFrames);

        host.Start();
        Assert.IsType<VideoConfig>(await Loopback.Next<VideoConfig>(client));
        var arrived = await Loopback.Next<VideoFrame>(client);
        Assert.Equal(10UL, arrived.Sequence);
        Assert.True(arrived.IsKeyframe);

        host.Close();
        client.Close();
    }

    [Fact]
    public async Task FramedConnectionCoalescesBurstsAndReadsThrough64KiBBuffer()
    {
        var (a, b) = await Loopback.PairAsync();
        for (var i = 0; i < 60; i++)
            a.Post(new PointerEvent { Action = PointerAction.Move, X = i, Y = i * 2 });
        var bigPayload = new byte[96 * 1024];
        Random.Shared.NextBytes(bigPayload);
        a.Post(new VideoFrame { Sequence = 77, CaptureNanos = 1, IsKeyframe = true, Width = 64, Height = 64, Data = bigPayload });
        a.Post(new Pong { EchoNanos = 999 });

        for (var i = 0; i < 60; i++)
        {
            var move = Assert.IsType<PointerEvent>(await b.ReceiveAsync());
            Assert.Equal(i, move.X);
            Assert.Equal(i * 2, move.Y);
        }
        var big = Assert.IsType<VideoFrame>(await b.ReceiveAsync());
        Assert.Equal(77UL, big.Sequence);
        Assert.Equal(bigPayload, big.Data.ToArray());
        Assert.Equal(999UL, Assert.IsType<Pong>(await b.ReceiveAsync()).EchoNanos);
        a.Close();
        b.Close();
    }

    [Fact]
    public async Task VideoPipelineRunsTwoInFlightForHardwareAndSkipsDirtyRatioWhenBusy()
    {
        var clock = new FakeTimeProvider();
        var queue = new SerialQueue(NullLogger.Instance);
        var encoder = new TwoInFlightEncoder();
        var lane = new SimpleLane();
        var pipeline = new VideoPipeline(encoder, new DummyCapture(), VideoCodec.H264, 120,
                                         new AdaptiveController(20_000, clock, QualityPreset.Motion), lane, queue, clock,
                                         firstSequence: 0, _ => Task.CompletedTask, NullLogger.Instance);
        pipeline.Start();
        try
        {
            var f1 = new CountingFrame(1);
            var f2 = new CountingFrame(2);
            var f3 = new CountingFrame(3);
            var f4 = new CountingFrame(4);

            await queue.RunAsync(() => pipeline.IngestAsync(f1));
            await queue.RunAsync(() => pipeline.IngestAsync(f2));
            // Both f1 and f2 are concurrently in flight (MaxInFlight == 2).
            Assert.Equal(2, encoder.StartedIds.Count);
            Assert.Equal(1, f1.DirtyReads);
            Assert.Equal(1, f2.DirtyReads);

            // f3 and f4 arrive while 2 encodes are in flight: f3 is overwritten by f4 without ever reading DirtyRatio!
            await queue.RunAsync(() => pipeline.IngestAsync(f3));
            await queue.RunAsync(() => pipeline.IngestAsync(f4));
            Assert.Equal(2, encoder.StartedIds.Count);
            Assert.Equal(0, f3.DirtyReads);
            Assert.Equal(0, f4.DirtyReads);

            // Complete f1 -> f4 starts and reads DirtyRatio once.
            encoder.Complete(0);
            for (var i = 0; i < 3; i++) await queue.RunAsync(() => Task.CompletedTask);
            Assert.Equal(3, encoder.StartedIds.Count);
            Assert.Equal(0, f3.DirtyReads);
            Assert.Equal(1, f4.DirtyReads);

            encoder.Complete(1);
            encoder.Complete(2);
            for (var i = 0; i < 3; i++) await queue.RunAsync(() => Task.CompletedTask);
            Assert.Equal(3, lane.VideoFrames);
        }
        finally
        {
            await queue.RunAsync(() => pipeline.DisposeAsync().AsTask());
            queue.Complete();
        }
    }

    [Fact]
    public async Task PasteSettleDelayDoesNotFreezeSessionQueueForPointerInput()
    {
        await using var host = new TestHost(pasteRestoreDelay: TimeSpan.FromMilliseconds(300));
        var (connection, _, _) = await new TestClient().ConnectAsync(host.Port, "246810");
        await connection.SendAsync(new SelectDisplay
        {
            Selection = new DisplaySelection.Display(FakeDisplay.Info.Id),
            TargetFPS = 60,
            Quality = QualityPreset.Auto,
        });
        await Loopback.Next<VideoFrame>(connection);

        // Trigger 150 ms PasteSettleDelay (>16 UTF-16 units), immediately send Return down+up, then a pointer move.
        await connection.SendAsync(new TextInput { Text = "this text triggers clipboard paste!" });
        await connection.SendAsync(new KeyEvent { KeyCode = 0x24, IsDown = true });
        await connection.SendAsync(new KeyEvent { KeyCode = 0x24, IsDown = false });
        await connection.SendAsync(new PointerEvent { Action = PointerAction.Move, X = 123, Y = 456 });

        // Wait until the deferred Return release lands after PasteSettleDelay.
        var deadline = DateTime.UtcNow.AddSeconds(5);
        while (DateTime.UtcNow < deadline)
        {
            lock (host.Input.Events)
            {
                if (host.Input.Events.OfType<KeyEvent>().Any(k => k.KeyCode == 0x24 && !k.IsDown)) break;
            }
            await Task.Delay(10);
        }

        List<IMessage> events;
        lock (host.Input.Events) events = [.. host.Input.Events];
        var moveIndex = events.FindIndex(e => e is PointerEvent { Action: PointerAction.Move, X: 123, Y: 456 });
        var returnDownIndex = events.FindIndex(e => e is KeyEvent { KeyCode: 0x24, IsDown: true });
        var returnUpIndex = events.FindIndex(e => e is KeyEvent { KeyCode: 0x24, IsDown: false });
        Assert.True(moveIndex >= 0, "pointer move should be delivered");
        Assert.True(returnDownIndex > moveIndex, "pointer move must not be blocked behind PasteSettleDelay");
        Assert.True(returnUpIndex > returnDownIndex, "Return up must follow Return down in order");
        connection.Close();
    }

    [Fact]
    public void OpusBlockEncoderDefaultsToComplexityFiveAndClampsNonFiniteSamples()
    {
        var encoder = new OpusBlockEncoder();
        Assert.Equal(5, encoder.Complexity);
        var samples = new float[AudioFormat.SamplesPerBlock];
        samples[0] = float.NaN;
        samples[1] = float.PositiveInfinity;
        samples[2] = float.NegativeInfinity;
        samples[3] = 2.0f;
        samples[4] = -2.0f;
        var packet = encoder.Encode(samples);
        Assert.InRange(packet.Length, 1, OpusBlockEncoder.MaxPacketBytes);
    }

    [Fact]
    public async Task VideoPipelineDoesNotSkipStaticFrameThatReplacedAnUnobservedParkedFrame()
    {
        var clock = new FakeTimeProvider();
        var queue = new SerialQueue(NullLogger.Instance);
        var encoder = new TwoInFlightEncoder();
        var lane = new SimpleLane();
        var pipeline = new VideoPipeline(encoder, new DummyCapture(), VideoCodec.H264, 120,
                                         new AdaptiveController(20_000, clock, QualityPreset.Motion), lane, queue, clock,
                                         firstSequence: 0, _ => Task.CompletedTask, NullLogger.Instance);
        pipeline.Start();
        try
        {
            // Complete first IDR so _framesSent > 0 (idle suppression active).
            await queue.RunAsync(() => pipeline.IngestAsync(new CountingFrame(1, 1.0)));
            encoder.Complete(0);
            for (var i = 0; i < 3; i++) await queue.RunAsync(() => Task.CompletedTask);
            Assert.Equal(1, lane.VideoFrames);

            // Fill both in-flight slots.
            await queue.RunAsync(() => pipeline.IngestAsync(new CountingFrame(2, 0.5)));
            await queue.RunAsync(() => pipeline.IngestAsync(new CountingFrame(3, 0.5)));
            Assert.Equal(3, encoder.StartedIds.Count);

            // A changed frame is parked unobserved, then replaced by a static frame (DirtyRatio = 0).
            var changed = new CountingFrame(4, 0.8);
            var staticReplacement = new CountingFrame(5, 0.0);
            await queue.RunAsync(() => pipeline.IngestAsync(changed));
            await queue.RunAsync(() => pipeline.IngestAsync(staticReplacement));
            Assert.Equal(0, changed.DirtyReads);
            Assert.Equal(0, staticReplacement.DirtyReads);

            // Free a slot: staticReplacement MUST be encoded because it replaced an unobserved parked frame.
            encoder.Complete(1);
            for (var i = 0; i < 3; i++) await queue.RunAsync(() => Task.CompletedTask);
            Assert.Equal(4, encoder.StartedIds.Count);
            Assert.Equal(1, staticReplacement.DirtyReads);

            encoder.Complete(2);
            encoder.Complete(3);
            for (var i = 0; i < 3; i++) await queue.RunAsync(() => Task.CompletedTask);
            Assert.Equal(4, lane.VideoFrames);

            // Once that encode proceeded, a subsequent normal static frame IS skipped by idle suppression.
            await queue.RunAsync(() => pipeline.IngestAsync(new CountingFrame(6, 0.0)));
            for (var i = 0; i < 3; i++) await queue.RunAsync(() => Task.CompletedTask);
            Assert.Equal(4, encoder.StartedIds.Count);
        }
        finally
        {
            await queue.RunAsync(() => pipeline.DisposeAsync().AsTask());
            queue.Complete();
        }
    }

    [Fact]
    public async Task VideoPipelineDropsDependentPFramesWhileKeyframeIsDueAndSchedulesReplacementIdr()
    {
        var clock = new FakeTimeProvider();
        var queue = new SerialQueue(NullLogger.Instance);
        var encoder = new TwoInFlightEncoder();
        var lane = new SimpleLane();
        var pipeline = new VideoPipeline(encoder, new DummyCapture(), VideoCodec.H264, 120,
                                         new AdaptiveController(20_000, clock, QualityPreset.Motion), lane, queue, clock,
                                         firstSequence: 0, _ => Task.CompletedTask, NullLogger.Instance);
        pipeline.Start();
        try
        {
            // Initial IDR establishes VideoConfig.
            await queue.RunAsync(() => pipeline.IngestAsync(new CountingFrame(1)));
            encoder.Complete(0);
            for (var i = 0; i < 3; i++) await queue.RunAsync(() => Task.CompletedTask);
            Assert.Single(lane.SentFrames);
            Assert.True(lane.SentFrames[0].IsKeyframe);

            // Put two P-frames in flight concurrently, then request a keyframe while both slots are full.
            await queue.RunAsync(() => pipeline.IngestAsync(new CountingFrame(2)));
            await queue.RunAsync(() => pipeline.IngestAsync(new CountingFrame(3)));
            Assert.Equal(3, encoder.StartedIds.Count);
            await queue.RunAsync(() => pipeline.RequestKeyframeAsync());

            // First P-frame finishes on the fast pooled path while _needsKeyframe is true: dropped & IDR scheduled.
            encoder.CompletePreFramed(1);
            for (var i = 0; i < 3; i++) await queue.RunAsync(() => Task.CompletedTask);
            Assert.Single(lane.SentFrames);
            Assert.Equal(4, encoder.StartedIds.Count);
            Assert.True(encoder.StartedIds[3].Forced);

            // Second P-frame finishes on the standard Annex-B path before the IDR completes: also dropped.
            encoder.Complete(2);
            for (var i = 0; i < 3; i++) await queue.RunAsync(() => Task.CompletedTask);
            Assert.Single(lane.SentFrames);

            // Replacement IDR completes and is delivered cleanly.
            encoder.Complete(3);
            for (var i = 0; i < 3; i++) await queue.RunAsync(() => Task.CompletedTask);
            Assert.Equal(2, lane.SentFrames.Count);
            Assert.True(lane.SentFrames[1].IsKeyframe);
        }
        finally
        {
            await queue.RunAsync(() => pipeline.DisposeAsync().AsTask());
            queue.Complete();
        }
    }

    [Fact]
    public async Task VideoPipelineParksFramesUntilEncoderInputReadyWithoutBlockingQueue()
    {
        var clock = new FakeTimeProvider();
        var queue = new SerialQueue(NullLogger.Instance);
        var encoder = new TwoInFlightEncoder { Ready = false };
        var lane = new SimpleLane();
        var pipeline = new VideoPipeline(encoder, new DummyCapture(), VideoCodec.H264, 120,
                                         new AdaptiveController(20_000, clock, QualityPreset.Motion), lane, queue, clock,
                                         firstSequence: 0, _ => Task.CompletedTask, NullLogger.Instance);
        pipeline.Start();
        try
        {
            var f1 = new CountingFrame(1);
            await queue.RunAsync(() => pipeline.IngestAsync(f1));
            Assert.Empty(encoder.StartedIds);
            Assert.Equal(0, f1.DirtyReads);

            // Signalling InputReady encodes the parked frame.
            encoder.SignalReady();
            for (var i = 0; i < 3; i++) await queue.RunAsync(() => Task.CompletedTask);
            Assert.Single(encoder.StartedIds);
            Assert.Equal(1, f1.DirtyReads);

            // Second frame arrives while CanAcceptInput is false again: parked without blocking _queue.
            encoder.Ready = false;
            var f2 = new CountingFrame(2);
            await queue.RunAsync(() => pipeline.IngestAsync(f2));
            Assert.Single(encoder.StartedIds);
            Assert.Equal(0, f2.DirtyReads);

            encoder.SignalReady();
            for (var i = 0; i < 3; i++) await queue.RunAsync(() => Task.CompletedTask);
            Assert.Equal(2, encoder.StartedIds.Count);
            Assert.Equal(1, f2.DirtyReads);
        }
        finally
        {
            await queue.RunAsync(() => pipeline.DisposeAsync().AsTask());
            queue.Complete();
        }
    }

    [Fact]
    public async Task VideoPipelineFailsOverWhenEncoderNeverRequestsInput()
    {
        var clock = new FakeTimeProvider();
        var queue = new SerialQueue(NullLogger.Instance);
        var encoder = new TwoInFlightEncoder { Ready = false };
        var failed = new TaskCompletionSource<Exception>(TaskCreationOptions.RunContinuationsAsynchronously);
        var pipeline = new VideoPipeline(encoder, new DummyCapture(), VideoCodec.H264, 120,
                                         new AdaptiveController(20_000, clock, QualityPreset.Motion), new SimpleLane(), queue, clock,
                                         firstSequence: 0, error => { failed.TrySetResult(error); return Task.CompletedTask; }, NullLogger.Instance);
        pipeline.Start();
        try
        {
            await queue.RunAsync(() => pipeline.IngestAsync(new CountingFrame(1)));
            Assert.Empty(encoder.StartedIds);

            for (var i = 0; i < VideoPipeline.FailureLimit; i++)
            {
                clock.Advance(VideoPipeline.EncodeStallLimit);
                await queue.RunAsync(() => Task.CompletedTask);
            }

            var error = await failed.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Assert.IsType<EncoderFailedException>(error);
        }
        finally
        {
            await queue.RunAsync(() => pipeline.DisposeAsync().AsTask());
            queue.Complete();
        }
    }

    [Fact]
    public async Task FramedConnectionWriterWakeNeverOverflowsSemaphore()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var accept = listener.AcceptSocketAsync();
        var client = await FramedConnection.ConnectAsync("127.0.0.1", ((IPEndPoint)listener.LocalEndpoint).Port);
        // Enqueue before Start() so _wake has an unconsumed permit when WriteLoopAsync first dequeues.
        var host = new FramedConnection(await accept);
        host.Post(new Pong { EchoNanos = 0 });
        host.Start();

        Assert.Equal(0UL, Assert.IsType<Pong>(await client.ReceiveAsync()).EchoNanos);
        // Repeatedly let WriteLoopAsync drain to idle and re-signal to ensure _wake never throws SemaphoreFullException.
        for (ulong i = 1; i <= 50; i++)
        {
            host.Post(new Pong { EchoNanos = i });
            var pong = Assert.IsType<Pong>(await client.ReceiveAsync());
            Assert.Equal(i, pong.EchoNanos);
        }
        Assert.False(host.IsClosed);
        Assert.Null(host.CloseError);
        host.Close();
        client.Close();
    }

    [Fact]
    public async Task PointerMoveAndMoveByKeepOrderAcrossCoalescingFlushes()
    {
        // Unit check: an earlier queued flush generation cannot consume a newer MoveBy batch.
        var coalescer = new PointerMoveCoalescer();
        Assert.False(coalescer.Enqueue(new PointerEvent { Action = PointerAction.Move, X = 10, Y = 20 }, out var f0, out var gen1));
        Assert.Null(f0);
        Assert.False(coalescer.Enqueue(new PointerEvent { Action = PointerAction.MoveBy, X = 5, Y = -3 }, out var flushedMove, out var gen2));
        Assert.Equal(PointerAction.Move, flushedMove!.Action);
        Assert.Null(coalescer.TakeIfGeneration(gen1));
        var taken = coalescer.TakeIfGeneration(gen2);
        Assert.NotNull(taken);
        Assert.Equal((PointerAction.MoveBy, 5f, -3f), (taken.Action, taken.X, taken.Y));

        // End-to-end session check: alternating Move and MoveBy followed by click preserve exact order.
        await using var host = new TestHost();
        var (connection, _, _) = await new TestClient().ConnectAsync(host.Port, "246810");
        await connection.SendAsync(new SelectDisplay
        {
            Selection = new DisplaySelection.Display(FakeDisplay.Info.Id),
            TargetFPS = 60,
            Quality = QualityPreset.Auto,
        });
        await Loopback.Next<VideoFrame>(connection);

        await connection.SendAsync(new PointerEvent { Action = PointerAction.Move, X = 10, Y = 20 });
        await connection.SendAsync(new PointerEvent { Action = PointerAction.MoveBy, X = 5, Y = -3 });
        await connection.SendAsync(new PointerEvent { Action = PointerAction.Move, X = 30, Y = 40 });
        await connection.SendAsync(new PointerEvent { Action = PointerAction.MoveBy, X = 1, Y = 2 });
        await connection.SendAsync(new PointerEvent { Action = PointerAction.Down, Button = PointerButton.Left, X = 30, Y = 40 });

        var deadline = DateTime.UtcNow.AddSeconds(5);
        while (DateTime.UtcNow < deadline)
        {
            lock (host.Input.Events)
            {
                if (host.Input.Events.OfType<PointerEvent>().Any(p => p.Action == PointerAction.Down)) break;
            }
            await Task.Delay(10);
        }

        List<PointerEvent> pointers;
        lock (host.Input.Events) pointers = host.Input.Events.OfType<PointerEvent>().ToList();
        var iMove1 = pointers.FindIndex(p => p is { Action: PointerAction.Move, X: 10, Y: 20 });
        var iMoveBy1 = pointers.FindIndex(p => p is { Action: PointerAction.MoveBy, X: 5, Y: -3 });
        var iMove2 = pointers.FindIndex(p => p is { Action: PointerAction.Move, X: 30, Y: 40 });
        var iMoveBy2 = pointers.FindIndex(p => p is { Action: PointerAction.MoveBy, X: 1, Y: 2 });
        var iDown = pointers.FindIndex(p => p is { Action: PointerAction.Down, X: 30, Y: 40 });
        Assert.True(iMove1 >= 0 && iMoveBy1 > iMove1 && iMove2 > iMoveBy1 && iMoveBy2 > iMove2 && iDown > iMoveBy2,
                    $"Expected Move(10,20) -> MoveBy(5,-3) -> Move(30,40) -> MoveBy(1,2) -> Down; got [{string.Join(", ", pointers.Select(p => $"{p.Action}({p.X},{p.Y})"))}]");
        connection.Close();
    }

    [Fact]
    public async Task ClickScrollAndClipboardWaitBehindDeferredPasteReturnKey()
    {
        var clipboard = new TimelineClipboard();
        await using var host = new TestHost(pasteRestoreDelay: TimeSpan.FromMilliseconds(300), clipboard: clipboard);
        clipboard.IsReturnDelivered = () =>
        {
            lock (host.Input.Events)
                return host.Input.Events.OfType<KeyEvent>().Any(k => k.KeyCode == 0x24 && !k.IsDown);
        };
        var (connection, _, _) = await new TestClient().ConnectAsync(host.Port, "246810");
        await connection.SendAsync(new SelectDisplay
        {
            Selection = new DisplaySelection.Display(FakeDisplay.Info.Id),
            TargetFPS = 60,
            Quality = QualityPreset.Auto,
        });
        await Loopback.Next<VideoFrame>(connection);

        // Trigger PasteSettleDelay, queue Return down+up, then send passive move, click, scroll, and clipboard.
        await connection.SendAsync(new TextInput { Text = "this text triggers clipboard paste!" });
        await connection.SendAsync(new KeyEvent { KeyCode = 0x24, IsDown = true });
        await connection.SendAsync(new KeyEvent { KeyCode = 0x24, IsDown = false });
        await connection.SendAsync(new PointerEvent { Action = PointerAction.Move, X = 11, Y = 22 });
        await connection.SendAsync(new PointerEvent { Action = PointerAction.Down, Button = PointerButton.Left, X = 50, Y = 60 });
        await connection.SendAsync(new PointerEvent { Action = PointerAction.Up, Button = PointerButton.Left, X = 50, Y = 60 });
        await connection.SendAsync(new ScrollEvent { Phase = ScrollPhase.None, IsContinuous = false, DeltaX = 0, DeltaY = 3, X = 50, Y = 60 });
        await connection.SendAsync(new ClipboardPayload { Text = "after-paste" });

        var deadline = DateTime.UtcNow.AddSeconds(5);
        while (DateTime.UtcNow < deadline)
        {
            if (clipboard.Read()?.Text == "after-paste") break;
            await Task.Delay(10);
        }

        List<IMessage> events;
        lock (host.Input.Events) events = [.. host.Input.Events];
        var moveIndex = events.FindIndex(e => e is PointerEvent { Action: PointerAction.Move, X: 11, Y: 22 });
        var returnDownIndex = events.FindIndex(e => e is KeyEvent { KeyCode: 0x24, IsDown: true });
        var returnUpIndex = events.FindIndex(e => e is KeyEvent { KeyCode: 0x24, IsDown: false });
        var clickDownIndex = events.FindIndex(e => e is PointerEvent { Action: PointerAction.Down, X: 50, Y: 60 });
        var clickUpIndex = events.FindIndex(e => e is PointerEvent { Action: PointerAction.Up, X: 50, Y: 60 });
        var scrollIndex = events.FindIndex(e => e is ScrollEvent { DeltaY: 3 });

        Assert.True(moveIndex >= 0, "passive move should stay live");
        Assert.True(returnDownIndex > moveIndex, "passive move should not wait behind paste settle");
        Assert.True(returnUpIndex > returnDownIndex, "Return up must follow Return down");
        Assert.True(clickDownIndex > returnUpIndex, "click down must wait behind deferred Return");
        Assert.True(clickUpIndex > clickDownIndex, "click up must follow click down");
        Assert.True(scrollIndex > clickUpIndex, "scroll must wait behind deferred click");
        Assert.Equal("after-paste", clipboard.Read()?.Text);
        Assert.True(clipboard.SawReturnBeforeApply, "clipboard update must apply only after deferred Return has landed");
        connection.Close();
    }

    private sealed class TimelineClipboard : IClipboard
    {
        private readonly MemoryClipboard _inner = new(null, new EventLog(null, false, NullLogger.Instance));
        public Func<bool>? IsReturnDelivered { get; set; }
        public bool SawReturnBeforeApply { get; private set; }
        public ClipboardPayload? Read() => _inner.Read();

        public void Apply(ClipboardPayload payload)
        {
            SawReturnBeforeApply = IsReturnDelivered?.Invoke() == true;
            _inner.Apply(payload);
        }

        public IDisposable Watch(Action<ClipboardPayload> onChanged) => _inner.Watch(onChanged);

        public PasteWrite? WriteForPaste(string text, PasteWrite? earlier) => _inner.WriteForPaste(text, earlier);

        public bool RestoreAfterPaste(PasteWrite write) => _inner.RestoreAfterPaste(write);
    }

    private sealed class TwoInFlightEncoder : IVideoEncoder
    {
        private IEncodedFrameSink? _sink;
        public readonly List<(long Id, bool Forced)> StartedIds = [];
        public bool Ready = true;
        public int MaxInFlight => 2;
        public bool CanAcceptInput => Ready;
        public event Action? InputReady;
        public void Start(IEncodedFrameSink sink) => _sink = sink;

        public void SignalReady()
        {
            Ready = true;
            InputReady?.Invoke();
        }

        public ValueTask EncodeAsync(ICapturedFrame frame, bool forceKeyframe, long encodeId, CancellationToken cancellationToken)
        {
            StartedIds.Add((encodeId, forceKeyframe));
            return ValueTask.CompletedTask;
        }

        public void Complete(int index)
        {
            var (id, forced) = StartedIds[index];
            byte[] data = forced ? [0, 0, 0, 1, .. s_sps, 0, 0, 0, 1, .. s_pps, 0, 0, 0, 1, .. s_idr] : [0, 0, 0, 1, .. s_slice];
            _sink!.OnFrame(id, new EncodedFrame { Data = data, Format = NalFormat.AnnexB, IsKeyframe = forced, Width = 64, Height = 64 });
        }

        public void CompletePreFramed(int index)
        {
            var (id, forced) = StartedIds[index];
            byte[] annexB = forced ? [0, 0, 0, 1, .. s_sps, 0, 0, 0, 1, .. s_pps, 0, 0, 0, 1, .. s_idr] : [0, 0, 0, 1, .. s_slice];
            var pooled = AnnexB.ToPooledAvcc(annexB, VideoCodec.H264, prefixOffset: VideoFrame.WireHeaderLength);
            _sink!.OnFrame(id, new EncodedFrame
            {
                Data = pooled.Avcc,
                Format = NalFormat.Avcc,
                WireBuffer = pooled.Buffer,
                ParameterSets = forced ? pooled.ParameterSets(VideoCodec.H264) : null,
                IsKeyframe = forced,
                Width = 64,
                Height = 64,
            });
        }

        public void SetBitrate(int kbps) { }
        public void SetFrameRate(int fps) { }
        public void SetMaxQP(int maxQP) { }
        public ValueTask DisposeAsync() => ValueTask.CompletedTask;
    }

    private sealed class SimpleLane : IVideoLane
    {
        public int VideoFrames;
        public readonly List<VideoFrame> SentFrames = [];
        public bool IsVideoBacklogged => false;
        public bool PostVideo(IMessage message, bool droppable)
        {
            if (message is VideoFrame frame)
            {
                VideoFrames++;
                SentFrames.Add(frame);
            }
            return true;
        }
    }

    private sealed class DummyCapture : ICaptureStream
    {
        public DisplayInfo Display => FakeDisplay.Info;
        public int FrameWidth => 64;
        public int FrameHeight => 64;
        public void SetFrameRate(int fps) { }
        public ValueTask DisposeAsync() => ValueTask.CompletedTask;
    }

    private sealed class CountingFrame(ulong nanos, double dirtyRatio = 0.5) : ICapturedFrame
    {
        public int DirtyReads;
        public ulong TimestampNanos => nanos;
        public double DirtyRatio
        {
            get
            {
                DirtyReads++;
                return dirtyRatio;
            }
        }
        public int Width => 64;
        public int Height => 64;
        public void Dispose() { }
    }
}
