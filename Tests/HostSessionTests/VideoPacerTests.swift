import CoreVideo
import Foundation
import Synchronization
import Testing
import VantageCore
@testable import VantageHostSession

/// The video pacer on a fake encoder: the rules that decide whether the picture keeps moving.
struct VideoPacerTests {
    private let t0 = ContinuousClock.now

    /// Records what it was asked to encode; the test answers for it, by encode number.
    private final class FakeEncoder: VideoEncoding, @unchecked Sendable {
        private let lock = NSLock()
        private var _encodes: [(forceKeyframe: Bool, ptsNanos: UInt64, id: UInt64)] = []
        private var _bitrates: [Int] = []
        private var _frameRates: [Int] = []
        var encodes: [(forceKeyframe: Bool, ptsNanos: UInt64, id: UInt64)] { lock.withLock { _encodes } }
        var bitrates: [Int] { lock.withLock { _bitrates } }
        var frameRates: [Int] { lock.withLock { _frameRates } }
        /// The `index`th encode, or nil when there haven't been that many (for `#require`).
        func encode(at index: Int) -> (forceKeyframe: Bool, ptsNanos: UInt64, id: UInt64)? {
            let encodes = encodes
            return index < encodes.count ? encodes[index] : nil
        }

        func start(onOutcome: @escaping @Sendable (VideoEncoder.Outcome) -> Void) async throws {}
        func stop() {}
        func encode(_ pixelBuffer: CVPixelBuffer, ptsNanos: UInt64, forceKeyframe: Bool, encodeID: UInt64) {
            lock.withLock { _encodes.append((forceKeyframe, ptsNanos, encodeID)) }
        }
        func setBitrate(kbps: Int) { lock.withLock { _bitrates.append(kbps) } }
        func setExpectedFrameRate(_ fps: Int) { lock.withLock { _frameRates.append(fps) } }
        private var _maxQPs: [(qp: Int, beforeEncode: Int)] = []
        /// Each ceiling the pacer set, and how many encodes came before it.
        var maxQPs: [(qp: Int, beforeEncode: Int)] { lock.withLock { _maxQPs } }
        func setMaxQP(_ maxQP: Int) { lock.withLock { _maxQPs.append((maxQP, _encodes.count)) } }
    }

    private final class Wire: Sendable {
        private let messages = Mutex<[Message]>([])
        func append(_ message: Message) { messages.withLock { $0.append(message) } }
        var kinds: [MessageKind] { messages.withLock { $0.map(\.kind) } }
    }

    private static func pixelBuffer(width: Int = 16, height: Int = 16) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        return buffer!
    }

    private func frame(dirty: Double = 0.2, at nanos: UInt64 = 1, width: Int = 16, height: Int = 16) -> CapturedFrame {
        CapturedFrame(pixelBuffer: Self.pixelBuffer(width: width, height: height), displayNanos: nanos, dirtyRatio: dirty)
    }

    /// The encoder's answer to its `index`th encode (ids start at 1, in order).
    private func encoded(sequence: UInt64, keyframe: Bool, config: Bool = false, index: Int? = nil) -> VideoEncoder.Outcome {
        let frame = VideoFrame(sequence: sequence, captureNanos: 1, isKeyframe: keyframe, width: 16, height: 16, data: Data([0]))
        let config = config ? VideoConfig(codec: .h264, width: 16, height: 16, parameterSets: [Data([1])], nalLengthSize: 4, fps: 60) : nil
        return .encoded(VideoEncoder.Output(frame: frame, config: config), encodeID: UInt64((index ?? Int(sequence)) + 1))
    }

    private func pacer(_ encoder: any VideoEncoding, _ wire: Wire, fps: Int = 60) -> VideoPacer {
        VideoPacer(encoder: encoder, adaptive: AdaptiveController(startBitrateKbps: 20_000), fps: fps) { wire.append($0) }
    }

    @Test func oneEncodeInFlightTheLatestFrameWinsAndConfigGoesOutBeforeTheIDR() {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire)
        _ = pacer.ingest(frame(at: 1), now: t0)
        #expect(encoder.encodes.map(\.forceKeyframe) == [true]) // the stream opens with an IDR
        // Two more frames while the first is in flight: only the newest waits.
        _ = pacer.ingest(frame(at: 2), now: t0)
        _ = pacer.ingest(frame(at: 3), now: t0)
        #expect(encoder.encodes.count == 1)
        pacer.encoderReported(encoded(sequence: 0, keyframe: true, config: true), now: t0)
        #expect(wire.kinds == [.videoConfig, .videoFrame])
        #expect(encoder.encodes.count == 2)
        #expect(encoder.encodes[1].forceKeyframe == false && encoder.encodes[1].ptsNanos == 3)
        #expect(pacer.framesSent == 1)
    }

    /// A real host overlaps two encodes to reach 120 fps. A dropped encode takes the one behind it
    /// with it: that picture may refer to the lost frame, so it never reaches the device, and the
    /// IDR that repairs the stream waits until nothing else is in flight.
    @Test func twoEncodesOverlapAndADropDiscardsThePictureBehindIt() {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = VideoPacer(encoder: encoder, adaptive: AdaptiveController(startBitrateKbps: 20_000), fps: 120, maxInFlight: 2) { wire.append($0) }
        _ = pacer.ingest(frame(at: 1), now: t0)
        _ = pacer.ingest(frame(at: 2), now: t0)
        _ = pacer.ingest(frame(at: 3), now: t0)
        #expect(encoder.encodes.map(\.ptsNanos) == [1, 2], "two in flight, the newest waits")
        pacer.encoderReported(encoded(sequence: 0, keyframe: true), now: t0)
        #expect(encoder.encodes.map(\.ptsNanos) == [1, 2, 3])
        pacer.encoderReported(.dropped("frame dropped by the encoder", encodeID: 2), now: t0)
        _ = pacer.ingest(frame(at: 4), now: t0)
        #expect(encoder.encodes.count == 3, "no keyframe beside an encode still in flight")
        pacer.encoderReported(encoded(sequence: 1, keyframe: false, index: 2), now: t0)
        #expect(wire.kinds == [.videoFrame], "the picture behind the dropped one is discarded")
        #expect(encoder.encodes.count == 4 && encoder.encodes[3].forceKeyframe && encoder.encodes[3].ptsNanos == 4)
    }

    @Test func aDroppedFrameNeverFreezesThePictureAndForcesTheNextKeyframe() {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire)
        _ = pacer.ingest(frame(at: 1), now: t0)
        pacer.encoderReported(encoded(sequence: 0, keyframe: true), now: t0)
        _ = pacer.ingest(frame(at: 2), now: t0)
        // VideoToolbox dropped it: nothing went out, but the count came back down, the next frame
        // encodes at once rather than waiting as "pending" for ever, and it is an IDR.
        pacer.encoderReported(.dropped("frame dropped by the encoder", encodeID: 2), now: t0)
        #expect(wire.kinds == [.videoFrame])
        _ = pacer.ingest(frame(at: 3), now: t0)
        #expect(encoder.encodes.count == 3)
        #expect(encoder.encodes[2].forceKeyframe == true)
    }

    /// Issue #48: each drop is retried at once as a keyframe, so an encoder that fails every
    /// frame (a session VideoToolbox invalidated) used to be fed as fast as it could answer, for
    /// good. A few in a row and the pacer gives up on it; a frame in between starts the count over.
    @Test func anEncoderThatFailsEveryFrameIsGivenUpAfterAFewInARow() {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire)
        _ = pacer.ingest(frame(at: 1), now: t0)
        for id in 1 ..< UInt64(VideoPacer.failureLimit) {
            pacer.encoderReported(.dropped("encoder error -12903", encodeID: id), now: t0)
        }
        #expect(!pacer.hasFailed)
        // A frame that comes out starts the count over.
        let next = UInt64(encoder.encodes.count)
        pacer.encoderReported(encoded(sequence: 0, keyframe: true, index: Int(next) - 1), now: t0)
        _ = pacer.ingest(frame(at: 2), now: t0)
        for _ in 1 ..< VideoPacer.failureLimit {
            pacer.encoderReported(.dropped("encoder error -12903", encodeID: UInt64(encoder.encodes.count)), now: t0)
        }
        #expect(!pacer.hasFailed)
        let before = encoder.encodes.count
        pacer.encoderReported(.dropped("encoder error -12903", encodeID: UInt64(before)), now: t0)
        #expect(pacer.hasFailed)
        #expect(pacer.failureReason.contains("-12903"))
        // Nothing more is asked of it: not the drop's keyframe, a new frame, a keyframe request
        // or the stall watch.
        _ = pacer.ingest(frame(at: 3), now: t0)
        pacer.requestKeyframe(now: t0)
        #expect(pacer.outstanding == nil)
        #expect(encoder.encodes.count == before)
    }

    /// An encoder that stops answering at all (a hung hardware session) is given up on too, after
    /// as many one-second write-offs in a row.
    @Test func anEncoderThatNeverAnswersIsGivenUpAfterAFewWriteOffs() throws {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire)
        _ = pacer.ingest(frame(at: 1), now: t0)
        var now = t0
        for _ in 0 ..< VideoPacer.failureLimit {
            let watch = try #require(pacer.outstanding)
            now = watch.deadline
            pacer.encodeTimedOut(watch.encodeID, now: now)
        }
        #expect(pacer.hasFailed)
        #expect(encoder.encodes.count == VideoPacer.failureLimit)
        #expect(pacer.outstanding == nil)
    }

    @Test func anEncoderSilentForOverASecondIsWrittenOff() {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire)
        _ = pacer.ingest(frame(at: 1), now: t0)
        pacer.encoderReported(encoded(sequence: 0, keyframe: true), now: t0)
        _ = pacer.ingest(frame(at: 2), now: t0 + .milliseconds(100)) // in flight, and the encoder says nothing
        _ = pacer.ingest(frame(at: 3), now: t0 + .milliseconds(900))
        #expect(encoder.encodes.count == 2) // still waiting, within the limit
        _ = pacer.ingest(frame(at: 4), now: t0 + .milliseconds(1200))
        #expect(encoder.encodes.count == 3) // written off: this one goes straight in, as an IDR
        #expect(encoder.encodes[2].forceKeyframe == true)
    }

    @Test func aStillScreenIsNotEncodedButAKeyframeRequestReencodesItAtOnce() {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire)
        _ = pacer.ingest(frame(dirty: 0.3, at: 1), now: t0)
        pacer.encoderReported(encoded(sequence: 0, keyframe: true), now: t0)
        _ = pacer.ingest(frame(dirty: 0, at: 2), now: t0)
        _ = pacer.ingest(frame(dirty: 0, at: 3), now: t0)
        #expect(encoder.encodes.count == 1) // nothing changed, nothing sent
        pacer.requestKeyframe(now: t0 + .seconds(1))
        #expect(encoder.encodes.count == 2) // the last frame, now, as an IDR, not at the next change
        #expect(encoder.encodes[1].forceKeyframe == true && encoder.encodes[1].ptsNanos != 3)
        // Asked for while an encode is in flight, it goes out as soon as the encoder answers.
        pacer.requestKeyframe(now: t0 + .seconds(1))
        #expect(encoder.encodes.count == 2)
        pacer.encoderReported(encoded(sequence: 1, keyframe: true), now: t0 + .seconds(1))
        #expect(encoder.encodes.count == 3 && encoder.encodes[2].forceKeyframe == true)
    }

    @Test func aStillScreenGetsOneSharperReencodeOnceMotionStops() throws {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire)
        // Scrolling: a changed frame every 16 ms keeps moving the deadline, so nothing extra is encoded.
        for index in 0..<20 {
            let at = t0 + .milliseconds(16 * index)
            pacer.sharpenIfDue(now: at)
            _ = pacer.ingest(frame(at: UInt64(index + 1)), now: at)
            pacer.encoderReported(encoded(sequence: UInt64(index), keyframe: index == 0), now: at)
        }
        let last = t0 + .milliseconds(16 * 19)
        #expect(encoder.encodes.count == 20 && encoder.maxQPs.isEmpty)
        #expect(pacer.sharpenDeadline == last + VideoPacer.sharpenDelay)
        // Still since: just before the deadline nothing; at it, the last frame once more under the
        // idle ceiling, as a P-frame.
        pacer.sharpenIfDue(now: last + .milliseconds(299))
        #expect(encoder.encodes.count == 20)
        pacer.sharpenIfDue(now: last + VideoPacer.sharpenDelay)
        let sharp = try #require(encoder.encode(at: 20))
        #expect(!sharp.forceKeyframe && encoder.maxQPs.map(\.qp) == [20] && encoder.maxQPs[0].beforeEncode == 20)
        pacer.encoderReported(encoded(sequence: 20, keyframe: false), now: last + .milliseconds(320))
        #expect(pacer.sharpenDeadline == nil) // once per still picture
        // The next change goes out under the mode's ceiling again.
        _ = pacer.ingest(frame(at: 100), now: last + .seconds(2))
        #expect(encoder.encodes.count == 22 && encoder.maxQPs.map(\.qp) == [20, 44] && encoder.maxQPs[1].beforeEncode == 21)
        // Fluid never spends a burst on a still screen.
        _ = pacer.setQuality(.motion, now: last + .seconds(2))
        pacer.encoderReported(encoded(sequence: 21, keyframe: false), now: last + .seconds(2))
        #expect(pacer.sharpenDeadline == nil)
    }

    /// Rate control often leaves out the sharper pass right after scrolling (a detailed frame under
    /// a tight ceiling). It is tried again a few times, not given up on, or the text stays soft.
    @Test func aSkippedSharperReencodeIsTriedAgainAFewTimes() throws {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire)
        _ = pacer.ingest(frame(at: 1), now: t0)
        pacer.encoderReported(encoded(sequence: 0, keyframe: true), now: t0)
        var now = t0 + VideoPacer.sharpenDelay
        pacer.sharpenIfDue(now: now)
        var sharp = try #require(encoder.encode(at: 1))
        #expect(!pacer.isSettled)
        // Skipped up to the limit: each time the pass is due again after the retry delay.
        for retry in 1...VideoPacer.sharpenRetryLimit {
            pacer.encoderReported(.skipped(encodeID: sharp.id), now: now)
            #expect(pacer.sharpenDeadline == now + VideoPacer.sharpenRetryDelay)
            now = now + VideoPacer.sharpenRetryDelay
            pacer.sharpenIfDue(now: now)
            sharp = try #require(encoder.encode(at: 1 + retry))
            #expect(!sharp.forceKeyframe)
        }
        #expect(encoder.maxQPs.map(\.qp) == [20]) // every try under the idle ceiling
        // Past the limit it stops: the screen keeps the picture it has.
        pacer.encoderReported(.skipped(encodeID: sharp.id), now: now)
        #expect(pacer.sharpenDeadline == nil && pacer.isSettled)
        #expect(encoder.encodes.count == 2 + VideoPacer.sharpenRetryLimit)

        // A change starts the count over; a retry that gets through settles the picture.
        _ = pacer.ingest(frame(at: 50), now: now + .seconds(1))
        let change = try #require(encoder.encode(at: encoder.encodes.count - 1))
        pacer.encoderReported(encoded(sequence: 1, keyframe: false, index: Int(change.id) - 1), now: now + .seconds(1))
        now = now + .seconds(1) + VideoPacer.sharpenDelay
        pacer.sharpenIfDue(now: now)
        let first = try #require(encoder.encode(at: encoder.encodes.count - 1))
        pacer.encoderReported(.skipped(encodeID: first.id), now: now)
        now = now + VideoPacer.sharpenRetryDelay
        pacer.sharpenIfDue(now: now)
        let retried = try #require(encoder.encode(at: encoder.encodes.count - 1))
        #expect(retried.id == first.id + 1)
        pacer.encoderReported(encoded(sequence: 2, keyframe: false, index: Int(retried.id) - 1), now: now)
        #expect(pacer.sharpenDeadline == nil && pacer.isSettled && pacer.lastSentVideoSequence == 2)
    }

    @Test func aRateControlSkipResendsTheChangeWithoutAKeyframe() throws {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire)
        _ = pacer.ingest(frame(at: 1), now: t0)
        pacer.encoderReported(encoded(sequence: 0, keyframe: true), now: t0)
        _ = pacer.ingest(frame(at: 2), now: t0)
        // VideoToolbox's rate control left it out: the change goes again at once, as a P-frame
        // (the device has every frame the encoder refers to), even if the screen now stays still.
        pacer.encoderReported(.skipped(encodeID: 2), now: t0)
        let resent = try #require(encoder.encode(at: 2))
        #expect(!resent.forceKeyframe && resent.ptsNanos != 2)
        // A keyframe that was skipped is still owed.
        pacer.requestKeyframe(now: t0)
        pacer.encoderReported(encoded(sequence: 1, keyframe: false, index: 2), now: t0)
        let keyframe = try #require(encoder.encode(at: 3))
        #expect(keyframe.forceKeyframe)
        pacer.encoderReported(.skipped(encodeID: keyframe.id), now: t0)
        #expect(encoder.encode(at: 4)?.forceKeyframe == true)
    }

    @Test func frameRateAndBitrateReachTheEncoderOnlyWhenTheyChange() {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire, fps: 60)
        // Static-ish frames settle the controller into text mode (30 fps) once; the capture hears it once.
        var changes: [Int] = []
        for index in 0..<40 {
            if let fps = pacer.ingest(frame(dirty: 0.001, at: UInt64(index + 1)), now: t0 + .seconds(5)) { changes.append(fps) }
            pacer.encoderReported(encoded(sequence: UInt64(index), keyframe: index == 0), now: t0 + .seconds(5))
        }
        #expect(changes == [30])
        #expect(encoder.frameRates == [30])
        // Loss feedback lowers the bitrate once per report; a clean one soon after changes nothing.
        pacer.apply(feedback: QualityFeedback(rttMillis: 20, decodeMillis: 2, framesReceived: 100, framesDropped: 5, queueDepth: 0, bytesReceived: 1, windowSeconds: 1))
        #expect(encoder.bitrates == [14_000])
        pacer.apply(feedback: QualityFeedback(rttMillis: 20, decodeMillis: 2, framesReceived: 100, framesDropped: 0, queueDepth: 0, bytesReceived: 1, windowSeconds: 1))
        #expect(encoder.bitrates == [14_000])
        #expect(pacer.bitrateKbps == 14_000)
    }

    @Test func theStartingBitrateFollowsThePixelsAndTheRate() {
        #expect(VideoPacer.startingBitrateKbps(pixels: 2420 * 1668, fps: 60) == 19_375)
        #expect(VideoPacer.startingBitrateKbps(pixels: 640 * 480, fps: 30) == 4_000) // the floor
        #expect(VideoPacer.startingBitrateKbps(pixels: 5120 * 2880, fps: 60) == 60_000) // the ceiling
    }

    @Test func aStalledEncodeIsWrittenOffEvenWhenOnlyStillFramesFollow() throws {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire)
        _ = pacer.ingest(frame(at: 1), now: t0)
        pacer.encoderReported(encoded(sequence: 0, keyframe: true), now: t0)
        _ = pacer.ingest(frame(at: 2), now: t0 + .milliseconds(100)) // in flight; the encoder never answers
        #expect(encoder.encodes.count == 2)
        // The screen goes still: unchanged frames must not hide the stall from the safety net.
        _ = pacer.ingest(frame(dirty: 0, at: 3), now: t0 + .milliseconds(600))
        _ = pacer.ingest(frame(dirty: 0, at: 4), now: t0 + .milliseconds(900))
        #expect(encoder.encodes.count == 2)
        // A keyframe request after the limit is answered now, as an IDR, not never.
        pacer.requestKeyframe(now: t0 + .seconds(2))
        let third = try #require(encoder.encode(at: 2))
        #expect(encoder.encodes.count == 3 && third.forceKeyframe)
        // The deadline is also kept without any request or frame: the owner's timer, bound to
        // the encode and its deadline. One that fires early waits; one for an encode already
        // answered does nothing.
        let stalled = try #require(pacer.outstanding)
        #expect(stalled.encodeID == third.id && stalled.deadline == t0 + .seconds(3))
        pacer.encodeTimedOut(third.id, now: t0 + .milliseconds(2500))
        #expect(encoder.encodes.count == 3)
        pacer.encodeTimedOut(third.id, now: t0 + .seconds(3))
        let fourth = try #require(encoder.encode(at: 3))
        #expect(encoder.encodes.count == 4 && fourth.forceKeyframe)
        pacer.encoderReported(encoded(sequence: 1, keyframe: true, index: 3), now: t0 + .milliseconds(3100))
        #expect(pacer.outstanding == nil)
        pacer.encodeTimedOut(fourth.id, now: t0 + .seconds(5))
        #expect(encoder.encodes.count == 4) // a timeout queued behind the answer changes nothing
        // An unchanged frame that arrives past the deadline is the net too: it goes out as an IDR.
        _ = pacer.ingest(frame(at: 5), now: t0 + .seconds(6))
        _ = pacer.ingest(frame(dirty: 0, at: 6), now: t0 + .milliseconds(7500))
        #expect(encoder.encodes.count == 6 && encoder.encode(at: 5)?.forceKeyframe == true)
    }

    /// VideoToolbox delivers on its own small stack. A callback wrapped anew on every
    /// frame used several thousand stack frames in a sustained session, then crashed.
    @Test(.timeLimit(.minutes(1))) func encoderCallbackDepthStaysBounded() async throws {
        let encoder = VideoEncoder(configuration: .init(codec: .h264, width: 320, height: 240, fps: 30, bitrateKbps: 2_000, maxQP: nil))
        let (depths, callback) = AsyncStream<Int>.makeStream()
        try await encoder.start { _ in callback.yield(Thread.callStackReturnAddresses.count) }
        defer { encoder.stop() }
        let pixels = Self.pixelBuffer(width: 320, height: 240)
        var iterator = depths.makeAsyncIterator()
        var samples: [Int] = []
        for index: UInt64 in 1...64 {
            encoder.encode(pixels, ptsNanos: index * 33_333_333, forceKeyframe: true, encodeID: index)
            samples.append(try #require(await iterator.next()))
        }
        // Allow normal variation between callback queues, but no accumulating wrappers.
        let first = try #require(samples.prefix(8).max())
        let last = try #require(samples.suffix(8).min())
        #expect(last <= first + 32)
    }

    @Test(.timeLimit(.minutes(1))) func theDecoderConfigurationReachesTheWireEvenWhenTheFirstEncodeWasWrittenOff() async throws {
        // The real VideoToolbox encoder: its first IDR carries the parameter sets. The pacer
        // writes that encode off before the answer arrives (the answer is late) and re-encodes as
        // an IDR; the device never saw the first answer, so the replacement must still bring the
        // configuration, or the device can't decode anything. Unchanged sets are then not sent again.
        let encoder = VideoEncoder(configuration: .init(codec: .h264, width: 320, height: 240, fps: 30, bitrateKbps: 2_000, maxQP: nil))
        let (outcomes, answers) = AsyncStream<VideoEncoder.Outcome>.makeStream()
        try await encoder.start { answers.yield($0) }
        defer { encoder.stop() }
        var iterator = outcomes.makeAsyncIterator()
        let wire = Wire()
        var pacer = pacer(encoder, wire, fps: 30)

        _ = pacer.ingest(frame(at: 1, width: 320, height: 240), now: t0)
        let first = try #require(await iterator.next())
        #expect(first.encodeID == 1)
        // Before that answer is handed over, the limit passes and the next frame goes in as an IDR.
        _ = pacer.ingest(frame(at: 2, width: 320, height: 240), now: t0 + .milliseconds(1200))
        pacer.encoderReported(first, now: t0 + .milliseconds(1250))
        #expect(wire.kinds.isEmpty) // the written-off encode's answer stays off the wire
        let second = try #require(await iterator.next())
        #expect(second.encodeID == 2)
        pacer.encoderReported(second, now: t0 + .milliseconds(1300))
        #expect(wire.kinds == [.videoConfig, .videoFrame])
        // A keyframe asked for later: the same sets, so only the frame goes out.
        pacer.requestKeyframe(now: t0 + .seconds(2))
        let third = try #require(await iterator.next())
        pacer.encoderReported(third, now: t0 + .milliseconds(2100))
        #expect(wire.kinds == [.videoConfig, .videoFrame, .videoFrame])
    }

    @Test func aStillFrameDoesNotCancelTheChangedFrameWaitingBehindAnEncode() {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire)
        _ = pacer.ingest(frame(at: 1), now: t0)
        pacer.encoderReported(encoded(sequence: 0, keyframe: true), now: t0)
        _ = pacer.ingest(frame(at: 2), now: t0) // A, in flight
        _ = pacer.ingest(frame(at: 3), now: t0) // B, changed: waits for A
        _ = pacer.ingest(frame(dirty: 0, at: 4), now: t0) // unchanged since B, but B's change is still unsent
        #expect(encoder.encodes.count == 2)
        pacer.encoderReported(encoded(sequence: 1, keyframe: false), now: t0)
        // B's change goes out, from the newest picture of the screen.
        #expect(encoder.encodes.count == 3)
        #expect(encoder.encodes.last?.ptsNanos == 4 && encoder.encodes.last?.forceKeyframe == false)
    }

    @Test func aLateAnswerFromAWrittenOffEncodeIsIgnored() {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire)
        _ = pacer.ingest(frame(at: 1), now: t0) // A, never answered in time
        _ = pacer.ingest(frame(at: 2), now: t0 + .milliseconds(1200)) // A written off; B goes in as an IDR
        #expect(encoder.encodes.count == 2 && encoder.encodes[1].forceKeyframe == true)
        // A answers after all: its stale picture stays off the wire, and B's slot stays taken.
        pacer.encoderReported(encoded(sequence: 0, keyframe: true, config: true, index: 0), now: t0 + .milliseconds(1300))
        #expect(wire.kinds.isEmpty)
        #expect(pacer.outstanding?.encodeID == encoder.encodes[1].id)
        _ = pacer.ingest(frame(at: 3), now: t0 + .milliseconds(1400)) // C waits for B
        #expect(encoder.encodes.count == 2)
        pacer.encoderReported(encoded(sequence: 1, keyframe: true, config: true, index: 1), now: t0 + .milliseconds(1500))
        #expect(wire.kinds == [.videoConfig, .videoFrame])
        #expect(encoder.encodes.count == 3 && encoder.encodes[2].ptsNanos == 3)
    }

    @Test func fullSendQueueHoldsAndCoalescesFramesUntilTheLinkDrains() {
        let encoder = FakeEncoder(), wire = Wire()
        let full = Mutex(false)
        var pacer = VideoPacer(encoder: encoder, adaptive: AdaptiveController(startBitrateKbps: 20_000), fps: 60,
                               isLinkFull: { full.withLock { $0 } }) { wire.append($0) }
        _ = pacer.ingest(frame(at: 1), now: t0)
        pacer.encoderReported(encoded(sequence: 0, keyframe: true), now: t0)
        #expect(encoder.encodes.count == 1)

        // Link hits its cap: new frames coalesce to the latest without starting encodes, and the
        // sharpen timer stays off while capped so the watch never spins.
        full.withLock { $0 = true }
        #expect(pacer.sharpenDeadline == nil)
        _ = pacer.ingest(frame(at: 2), now: t0 + .milliseconds(16))
        _ = pacer.ingest(frame(at: 3), now: t0 + .milliseconds(32))
        #expect(encoder.encodes.count == 1)
        #expect(!pacer.isSettled)

        // Link drains: the newest coalesced frame encodes immediately.
        full.withLock { $0 = false }
        pacer.linkDrained(now: t0 + .milliseconds(40))
        #expect(encoder.encodes.count == 2)
        #expect(encoder.encodes[1].ptsNanos == 3 && !encoder.encodes[1].forceKeyframe)
        pacer.encoderReported(encoded(sequence: 1, keyframe: false), now: t0 + .milliseconds(45))

        // If the link stays capped past the sharpen deadline, draining runs the sharpen pass.
        full.withLock { $0 = true }
        let afterSharpen = t0 + .milliseconds(45) + VideoPacer.sharpenDelay
        #expect(pacer.sharpenIfDue(now: afterSharpen) == nil)
        #expect(encoder.encodes.count == 2)
        full.withLock { $0 = false }
        pacer.linkDrained(now: afterSharpen)
        #expect(encoder.encodes.count == 3 && encoder.maxQPs.map(\.qp) == [20])
    }

    @Test func sendBacklogSignalsOnlyWhenCrossingBelowMaxWaiting() {
        let backlog = SendBacklog()
        for _ in 0..<SendBacklog.maxWaiting { backlog.sent() }
        #expect(backlog.isCapped)
        backlog.sent() // maxWaiting + 1 (e.g. an overlapping in-flight encode)
        #expect(!backlog.taken()) // still at maxWaiting
        #expect(backlog.isCapped)
        #expect(backlog.taken()) // crossed from maxWaiting down to maxWaiting - 1
        #expect(!backlog.isCapped)
        #expect(!backlog.taken()) // already below maxWaiting
        #expect(backlog.takePeak() == SendBacklog.maxWaiting + 1)
    }

    @Test func machTickConversionMatchesMonotonicNanosecondsWithoutOverflow() {
        // Apple Silicon 24 MHz timebase (125 / 3 ns per tick): 24_000_000 ticks = 1 second.
        #expect(MonotonicClock.nanos(fromMachTicks: 24_000_000, numer: 125, denom: 3) == 1_000_000_000)
        // Intel 1 GHz timebase (1 / 1).
        #expect(MonotonicClock.nanos(fromMachTicks: 123_456_789, numer: 1, denom: 1) == 123_456_789)
        // High tick count where naive `ticks * 125` would overflow UInt64.
        let largeTicks: UInt64 = 150_000_000_000_000_000 // > UInt64.max / 125
        #expect(MonotonicClock.nanos(fromMachTicks: largeTicks, numer: 125, denom: 3) == 6_250_000_000_000_000_000)
        // Live mach_absolute_time() converted through MonotonicClock matches MonotonicClock.nanos().
        let before = MonotonicClock.nanos()
        let converted = MonotonicClock.nanos(fromMachTicks: mach_absolute_time())
        let after = MonotonicClock.nanos()
        #expect(converted + 5_000_000 >= before && converted <= after + 5_000_000)
    }

    @Test func pacerTimestampsStayStrictlyMonotonicAcrossReencodesAndLaggingFrames() throws {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire)
        let base = MonotonicClock.nanos()
        _ = pacer.ingest(frame(at: base), now: t0)
        pacer.encoderReported(encoded(sequence: 0, keyframe: true), now: t0)
        // Keyframe request re-encodes using MonotonicClock.nanos(); timestamp must advance.
        pacer.requestKeyframe(now: t0 + .milliseconds(10))
        let reencoded = try #require(encoder.encode(at: 1))
        #expect(reencoded.ptsNanos > base)
        pacer.encoderReported(encoded(sequence: 1, keyframe: true), now: t0 + .milliseconds(15))
        // A frame whose capture displayTime lags the re-encode timestamp must never move PTS backwards.
        _ = pacer.ingest(frame(at: base + 1_000), now: t0 + .milliseconds(20))
        let next = try #require(encoder.encode(at: 2))
        #expect(next.ptsNanos > reencoded.ptsNanos)
    }

    @Test func noteInputWakesThrottledFrameRateImmediately() {
        let encoder = FakeEncoder(), wire = Wire()
        var pacer = pacer(encoder, wire, fps: 120)
        let now = Date()
        for index in 0..<25 {
            _ = pacer.ingest(frame(dirty: 0.001, at: UInt64(index + 1)), now: t0)
            pacer.encoderReported(encoded(sequence: UInt64(index), keyframe: index == 0), now: t0)
        }
        #expect(pacer.frameRate == 30)
        let wokeFPS = pacer.noteInput(now: now)
        #expect(wokeFPS == 120)
        #expect(pacer.frameRate == 120)
        #expect(encoder.frameRates.last == 120)
        // Calling again while already at motion FPS is a no-op.
        #expect(pacer.noteInput(now: now.addingTimeInterval(0.05)) == nil)
    }
}

/// AdaptiveController stability: loss cooldown, baseline-relative RTT reaction, dirty-ratio
/// hysteresis, and immediate input frame-rate wakeup.
struct AdaptiveControllerTests {
    private func feedback(rtt: Double = 15, dropped: UInt64 = 0, queueDepth: Int = 0) -> QualityFeedback {
        QualityFeedback(rttMillis: rtt, decodeMillis: 2, framesReceived: 60, framesDropped: dropped,
                        queueDepth: queueDepth, bytesReceived: 100_000, windowSeconds: 1)
    }

    @Test func lossCooldownPreventsBackToBackBitrateCollapse() {
        var controller = AdaptiveController(startBitrateKbps: 20_000)
        let t0 = Date(timeIntervalSince1970: 1_000)
        // First loss cuts 30% (20_000 -> 14_000).
        #expect(controller.apply(feedback: feedback(dropped: 3), now: t0) == 14_000)
        // Clustered losses within lossCooldown do not cut again.
        #expect(controller.apply(feedback: feedback(dropped: 2), now: t0.addingTimeInterval(0.3)) == nil)
        #expect(controller.apply(feedback: feedback(queueDepth: 4), backlogged: true, now: t0.addingTimeInterval(0.9)) == nil)
        #expect(controller.bitrateKbps == 14_000)
        // Once lossCooldown passes, a new loss cuts again (14_000 -> 9_800).
        #expect(controller.apply(feedback: feedback(dropped: 1), now: t0.addingTimeInterval(AdaptiveController.lossCooldown)) == 9_800)
    }

    @Test func rttElevationHoldsProbingAndSevereRttSpikeCutsBitrate() {
        var controller = AdaptiveController(startBitrateKbps: 20_000)
        let t0 = Date(timeIntervalSince1970: 2_000)
        // Seed baseline RTT at 20 ms (also triggers first upward probe since lastAdjustment is distantPast).
        _ = controller.apply(feedback: feedback(rtt: 20), now: t0)
        let afterBaseline = controller.bitrateKbps
        // Moderate RTT elevation (+25 ms above 20 ms baseline): pauses probing without cutting.
        #expect(controller.apply(feedback: feedback(rtt: 45), now: t0.addingTimeInterval(3)) == nil)
        #expect(controller.bitrateKbps == afterBaseline)
        // Severe RTT spike (+60 ms and >= 1.8x baseline): triggers congestion backoff.
        let cut = controller.apply(feedback: feedback(rtt: 80), now: t0.addingTimeInterval(4))
        #expect(cut == Int(Double(afterBaseline) * 0.7))
        // Clean low-RTT feedback after probe hold allows upward probing again.
        let probed = controller.apply(feedback: feedback(rtt: 20), now: t0.addingTimeInterval(7))
        #expect(probed != nil && probed! > controller.limits.minBitrateKbps)
    }

    @Test func dirtyRatioHysteresisPreventsFlappingBetweenTextAndMotion() {
        var controller = AdaptiveController(startBitrateKbps: 20_000, fpsCap: 120)
        let t0 = Date(timeIntervalSince1970: 3_000)
        // Start in .motion; drive smoothed dirty into text mode (< 0.015).
        let (mode1, fps1) = controller.observe(dirtyRatio: 0.0, now: t0)
        #expect(mode1 == .text && fps1 == 30)
        // Feed dirty ratios around 0.025 (inside the 0.015...0.03 hysteresis band): must stay .text.
        for _ in 0..<40 {
            let (mode, _) = controller.observe(dirtyRatio: 0.025, now: t0)
            #expect(mode == .text)
        }
        // Sustained higher motion (> 0.03) transitions cleanly to .motion.
        var enteredMotion = false
        for _ in 0..<20 {
            if controller.observe(dirtyRatio: 0.08, now: t0).mode == .motion { enteredMotion = true; break }
        }
        #expect(enteredMotion)
        // Slightly lower dirty ratio (0.02, inside hysteresis band) stays .motion without flapping.
        for _ in 0..<40 {
            let (mode, _) = controller.observe(dirtyRatio: 0.02, now: t0)
            #expect(mode == .motion)
        }
    }

    @Test func noteInputImmediatelyRaisesTargetFPSAndRespectsCap() {
        var controller = AdaptiveController(startBitrateKbps: 20_000, fpsCap: 60)
        let t0 = Date(timeIntervalSince1970: 4_000)
        _ = controller.observe(dirtyRatio: 0.0, now: t0)
        #expect(controller.mode == .text && controller.fps(now: t0) == 30)
        // Input immediately wakes target FPS to motionFPS clamped by fpsCap (60), keeping text mode.
        #expect(controller.noteInput(now: t0) == 60)
        #expect(controller.mode == .text && controller.fps(now: t0) == 60)
        // After the 1 s input hold expires, FPS settles back to 30.
        #expect(controller.fps(now: t0.addingTimeInterval(1.1)) == 30)
    }
}
