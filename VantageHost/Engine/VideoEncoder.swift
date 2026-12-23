import CoreMedia
import Foundation
import Synchronization
import VantageCore
import VideoToolbox
import os

/// Hardware H.264/HEVC encoder tuned for low-latency screen streaming.
///
/// Feeds `CVPixelBuffer`s from ScreenCaptureKit straight into a `VTCompressionSession` configured
/// in real time with no frame reordering, and event-driven keyframes. Emits AVCC/HVCC
/// length-prefixed access units plus the parameter sets needed to build a client format description.
nonisolated final class VideoEncoder: @unchecked Sendable {
    struct Output: Sendable {
        var frame: VideoFrame
        /// On every keyframe: what a decoder needs to start from it. Whoever sends the frames
        /// (`VideoPacer`) sends it only when it differs from what the device already has, so an
        /// encode that was written off can't take the only copy with it.
        var config: VideoConfig?
    }

    /// What became of one frame handed to `encode`: an encoded frame, or nothing. Every frame
    /// gets exactly one of these, so whoever counts encodes in flight never waits on a frame
    /// VideoToolbox dropped. It names the encode it answers, so an answer that comes after the
    /// encode was written off is told apart from the one in flight.
    enum Outcome: Sendable {
        case encoded(Output, encodeID: UInt64)
        /// Rate control left the frame out (no error, no data, `frameDropped`), as it does after
        /// a large frame and under a tight QP ceiling. The encoder goes on from the last frame it
        /// did encode, which the device has, so the picture needs no keyframe.
        case skipped(encodeID: UInt64)
        /// Anything else that produced nothing: the device's picture may now differ from the
        /// encoder's, so the next frame should be a keyframe.
        case dropped(String, encodeID: UInt64)

        var encodeID: UInt64 {
            switch self {
            case .encoded(_, let encodeID), .skipped(let encodeID), .dropped(_, let encodeID): encodeID
            }
        }
    }

    struct Configuration {
        var codec: VideoCodec
        var width: Int
        var height: Int
        var fps: Int
        var bitrateKbps: Int
        var maxQP: Int?
        /// False lets the encoder finish each frame as fast as it can (`encodesAtFullSpeed`).
        var isRealTime = true

        /// In real-time mode Apple silicon's HEVC encoder fell short of 120 fps on a large screen
        /// (91 at 2752 × 2064 on an M3 Ultra). Only for a whole screen the device asked for above
        /// 60 fps, Sharp Text included though it sends at most 60: the rest keep real-time mode.
        static func encodesAtFullSpeed(codec: VideoCodec, fpsCap: Int, isWindow: Bool) -> Bool {
            #if arch(arm64)
            return codec == .hevc && fpsCap > 60 && !isWindow
            #else
            return false
            #endif
        }
    }

    private let log = Log(.encoder)
    /// Where every VideoToolbox call for this session runs: one thread of its own with a large
    /// stack, so creating, encoding with and tearing down a session never runs on the session
    /// actor's cooperative thread or a dispatch worker (512 KB each). Issue #48: Casement Host
    /// 1.16 overflowed a thread's stack inside VideoToolbox on an M1 MacBook Air (Low Power Mode,
    /// external display), when the session was created on the actor's thread (`queue.sync`) and
    /// encoded on dispatch workers.
    private let thread = EncoderThread(name: "vantage.encoder")
    private var session: VTCompressionSession?
    private var config: Configuration
    private var sequence: UInt64 = 0
    /// Keep the closure inside a concrete value. Passing a bare optional closure through
    /// Mutex.withLock's inout parameter accumulated reabstraction thunks on every read,
    /// eventually overflowing VideoToolbox's own callback stack.
    private struct Receiver: Sendable {
        let report: @Sendable (Outcome) -> Void
    }
    private let receiver = Mutex<Receiver?>(nil)
    /// How long the session may take to go before a line in the log says it was left behind.
    static let stopLimit: TimeInterval = 5
    #if !arch(arm64)
    /// Tracks whether `SuggestedLookAheadFrameCount = 0` passes `VTCompressionSessionPrepareToEncodeFrames`
    /// alongside `DataRateLimits` on Intel Macs (Apple Silicon rejects it at prepare time with
    /// `kVTSessionMalfunctionErr = -17691`, so arm64 skips it outright).
    private static let lookAheadZeroSupported = Mutex<Bool?>(nil)
    #endif

    init(configuration: Configuration) {
        self.config = configuration
    }

    var currentCodec: VideoCodec { config.codec }

    /// Creates the session on the encoder's thread; the caller waits without holding its own
    /// thread. Throws when VideoToolbox refuses the session or the encoder was stopped first.
    func start(onOutcome: @escaping @Sendable (Outcome) -> Void) async throws {
        receiver.withLock { $0 = Receiver(report: onOutcome) }
        try await withCheckedThrowingContinuation { (started: CheckedContinuation<Void, any Error>) in
            // A wedged VideoToolbox service can block even session creation. A late
            // return releases the encoder through deinit and must never resume us twice.
            let pending = Mutex<CheckedContinuation<Void, any Error>?>(started)
            let take: @Sendable () -> CheckedContinuation<Void, any Error>? = {
                pending.withLock { value in
                    defer { value = nil }
                    return value
                }
            }
            let timer = Task.detached { [log] in
                try await Task.sleep(for: .seconds(2))
                guard let waiting = take() else { return }
                log.error("encoder startup timed out after 2 s")
                waiting.resume(throwing: EncoderError.startTimedOut)
            }
            let accepted = thread.async { [self] in
                defer { timer.cancel() }
                let result = Result { try createSession() }
                take()?.resume(with: result)
            }
            if !accepted {
                timer.cancel()
                take()?.resume(throwing: EncoderError.stopped)
            }
        }
    }

    deinit {
        // Never stopped (a start that threw, or an owner that let go): the session and the thread
        // still go. Nothing else holds the encoder now, so reading `session` here is safe.
        let session = session
        thread.finish {
            if let session { VTCompressionSessionInvalidate(session) }
        }
    }

    /// Stops answering now and lets the session go behind the caller's back. Never waits:
    /// invalidating waits for the frames VideoToolbox still owes, and an encoder that lost one
    /// never returns from it. Waited for on the session's actor, that froze the whole session
    /// (no teardown, no Disconnect, the virtual display kept) until Casement Host was quit.
    func stop() {
        receiver.withLock { $0 = nil }
        let gone = OSAllocatedUnfairLock(initialState: false)
        // The last job on the encoder's thread, after the encodes queued before it; the thread
        // ends once it returns.
        thread.finish { [self] in
            if let session {
                self.session = nil
                VTCompressionSessionInvalidate(session)
            }
            gone.withLock { $0 = true }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.stopLimit) { [log] in
            if !gone.withLock({ $0 }) { log.error("the encoder hasn't stopped after \(Int(Self.stopLimit)) s; leaving it behind") }
        }
    }

    /// Encodes one frame. `forceKeyframe` requests an IDR (session start, loss, format change).
    /// The outcome handler hears back once for every call, encoded or dropped, carrying
    /// `encodeID`, unless the encoder was stopped first.
    func encode(_ pixelBuffer: CVPixelBuffer, ptsNanos: UInt64, forceKeyframe: Bool, encodeID: UInt64) {
        thread.async { [weak self] in
            guard let self, let session = self.session else { return }
            // ScreenCaptureKit hands over sRGB values under a BT.709 transfer tag. Left alone,
            // VideoToolbox converts them to the session's sRGB and lifts every mid-tone
            // (grey 128 came out as 140), so say what they are.
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
            let pts = CMTime(value: CMTimeValue(ptsNanos), timescale: 1_000_000_000)
            var properties: [CFString: Any]?
            if forceKeyframe {
                properties = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!]
            }
            let status = VTCompressionSessionEncodeFrame(
                session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                duration: .invalid, frameProperties: properties as CFDictionary?,
                infoFlagsOut: nil
            ) { [weak self, config = self.config] status, flags, sampleBuffer in
                guard let self else { return }
                guard status == noErr else { return self.report(.dropped("encoder error \(status)", encodeID: encodeID)) }
                guard let sampleBuffer, CMSampleBufferGetDataBuffer(sampleBuffer) != nil else {
                    return self.report(flags.contains(.frameDropped) ? .skipped(encodeID: encodeID) : .dropped("encoder returned no data", encodeID: encodeID))
                }
                self.handleEncoded(sampleBuffer, keyframe: Self.isKeyframe(sampleBuffer), encodeID: encodeID, config: config)
            }
            if status != noErr {
                self.log.error("encode frame failed: \(status)")
                // The output handler isn't called for a frame EncodeFrame refused. (If it was, the
                // second answer finds nothing in flight under its id and is ignored.) Answers always
                // reach the session through a task of their own, never back into `encode`.
                self.report(.dropped("encode call failed \(status)", encodeID: encodeID))
            }
        }
    }

    private func report(_ outcome: Outcome) {
        guard let current = receiver.withLock({ $0 }) else { return }
        if case .dropped(let reason, _) = outcome { log.error("frame dropped: \(reason, privacy: .public)") }
        current.report(outcome)
    }

    /// Applies a new average bitrate mid-session (adaptive control loop).
    func setBitrate(kbps: Int) {
        thread.async { [weak self] in
            guard let self else { return }
            self.config.bitrateKbps = kbps // also what a session still being made starts at
            guard let session = self.session else { return }
            let bps = kbps * 1000
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bps))
            let limit: [Any] = [NSNumber(value: Self.burstBytesPerSecond(bitsPerSecond: bps)), NSNumber(value: 1)]
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limit as CFArray)
        }
    }

    /// The hard ceiling `DataRateLimits` puts on any one second: three times the average. At twice
    /// it, rate control often left out the sharper re-encode of a still screen (a detailed frame
    /// right after scrolling), so text stayed at the motion ceiling.
    static func burstBytesPerSecond(bitsPerSecond: Int) -> Int { bitsPerSecond / 8 * 3 }

    /// A new QP ceiling, from the next frame on (text or motion mode, or the one sharper
    /// re-encode of a still screen). VideoToolbox takes it mid-session.
    func setMaxQP(_ maxQP: Int) {
        thread.async { [weak self] in
            guard let self, self.config.maxQP != maxQP else { return }
            self.config.maxQP = maxQP
            guard let session = self.session else { return }
            let status = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: NSNumber(value: maxQP))
            if status != noErr { self.log.error("max QP \(maxQP) refused: \(status)") }
        }
    }

    func setExpectedFrameRate(_ fps: Int) {
        thread.async { [weak self] in
            guard let self else { return }
            self.config.fps = fps
            guard let session = self.session else { return }
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        }
    }

    private func createSession() throws {
        #if arch(arm64)
        let session = try makeConfiguredSession(includeZeroLookAhead: false)
        let prepareStatus = VTCompressionSessionPrepareToEncodeFrames(session)
        guard prepareStatus == noErr else {
            log.error("encoder prepare failed: \(prepareStatus)")
            VTCompressionSessionInvalidate(session)
            throw EncoderError.sessionCreateFailed(prepareStatus)
        }
        self.session = session
        #else
        let tryZeroLookAhead = Self.lookAheadZeroSupported.withLock { $0 != false }
        let session = try makeConfiguredSession(includeZeroLookAhead: tryZeroLookAhead)
        let prepareStatus = VTCompressionSessionPrepareToEncodeFrames(session)
        if prepareStatus != noErr, tryZeroLookAhead {
            log.info("encoder prepare failed (\(prepareStatus)) with SuggestedLookAheadFrameCount=0; retrying without it")
            Self.lookAheadZeroSupported.withLock { $0 = false }
            VTCompressionSessionInvalidate(session)
            let fallback = try makeConfiguredSession(includeZeroLookAhead: false)
            let fallbackPrepare = VTCompressionSessionPrepareToEncodeFrames(fallback)
            guard fallbackPrepare == noErr else {
                log.error("encoder prepare failed after fallback: \(fallbackPrepare)")
                VTCompressionSessionInvalidate(fallback)
                throw EncoderError.sessionCreateFailed(fallbackPrepare)
            }
            self.session = fallback
            return
        }
        guard prepareStatus == noErr else {
            log.error("encoder prepare failed: \(prepareStatus)")
            VTCompressionSessionInvalidate(session)
            throw EncoderError.sessionCreateFailed(prepareStatus)
        }
        if tryZeroLookAhead {
            Self.lookAheadZeroSupported.withLock { if $0 == nil { $0 = true } }
        }
        self.session = session
        #endif
    }

    private func makeConfiguredSession(includeZeroLookAhead: Bool) throws -> VTCompressionSession {
        let codecType: CMVideoCodecType = config.codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        // No `EnableLowLatencyRateControl`: on an M3 Max (macOS 27) it made each frame take 14 ms
        // at 2420 × 1668 and 21 ms at 4K against 11 and 9 ms without it, capping a stream at 45 fps
        // at 4K; no reordering and `DataRateLimits` keep frames small and prompt.
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanTrue!,
        ]
        var session: VTCompressionSession?
        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(config.width), height: Int32(config.height),
            codecType: codecType,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil,
            compressionSessionOut: &session
        )
        if status != noErr || session == nil {
            log.info("hardware-accelerated encoder spec failed (\(status)); retrying with default encoder specification")
            session = nil
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(config.width), height: Int32(config.height),
                codecType: codecType,
                encoderSpecification: nil,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil,
                compressionSessionOut: &session
            )
        }
        guard status == noErr, let session else {
            throw EncoderError.sessionCreateFailed(status)
        }

        func set(_ key: CFString, _ value: Any) {
            VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
        }
        set(kVTCompressionPropertyKey_RealTime, config.isRealTime ? kCFBooleanTrue! : kCFBooleanFalse!)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)
        set(kVTCompressionPropertyKey_MaximizePowerEfficiency, kCFBooleanFalse!)
        set(kVTCompressionPropertyKey_MaxFrameDelayCount, NSNumber(value: 1))
        if includeZeroLookAhead {
            // Soft-set lookahead to 0; some hardware encoders or OS versions reject it at set or prepare time.
            _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_SuggestedLookAheadFrameCount, value: NSNumber(value: 0))
        }
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue!)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: config.fps))
        // Rely on event-driven IDRs, never periodic ones (avoids the 2.4K keyframe spike). The
        // encoder refuses `Int.max` and falls back to a keyframe a second (1.3 MB each at
        // 2420 × 1668); `Int32.max` holds.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: Int32.max))
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: config.bitrateKbps * 1000))
        set(kVTCompressionPropertyKey_DataRateLimits, [NSNumber(value: Self.burstBytesPerSecond(bitsPerSecond: config.bitrateKbps * 1000)), NSNumber(value: 1)] as CFArray)
        if let maxQP = config.maxQP {
            set(kVTCompressionPropertyKey_MaxAllowedFrameQP, NSNumber(value: maxQP))
        }
        // Colour: pin BT.709 primaries/matrix + sRGB transfer so the client never guesses.
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        if config.codec == .h264 {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
            set(kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC)
        } else {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel)
        }
        return session
    }

    static func isKeyframe(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else { return true }
        // Absence of "NotSync" means this is a sync (key) sample.
        if let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool { return !notSync }
        return true
    }

    // Use the configuration captured at submission. Adaptive updates run on a different thread.
    private func handleEncoded(_ sampleBuffer: CMSampleBuffer, keyframe: Bool, encodeID: UInt64, config: Configuration) {
        guard receiver.withLock({ $0 != nil }) else { return }
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return report(.dropped("encoder returned no data", encodeID: encodeID)) }
        // A block buffer may have multiple segments. Copying its full length from
        // the first segment's pointer could read past that segment.
        let length = CMBlockBufferGetDataLength(dataBuffer)
        guard length > 0 else { return report(.dropped("empty encoded data", encodeID: encodeID)) }
        guard let rawBuffer = malloc(length) else {
            return report(.dropped("out of memory", encodeID: encodeID))
        }
        let status = CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: rawBuffer)
        guard status == noErr else {
            free(rawBuffer)
            return report(.dropped("encoded data unreadable", encodeID: encodeID))
        }
        let payload = Data(bytesNoCopy: rawBuffer, count: length, deallocator: .free)

        var videoConfig: VideoConfig?
        if keyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            let sets = Self.parameterSets(from: formatDesc, codec: config.codec)
            if !sets.isEmpty {
                videoConfig = VideoConfig(codec: config.codec, width: config.width, height: config.height, parameterSets: sets, nalLengthSize: 4, fps: config.fps)
            }
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let captureNanos: UInt64
        if pts.isValid, pts.isNumeric, pts.value >= 0 {
            let scaled = pts.timescale == 1_000_000_000
                ? pts.value
                : CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .default).value
            captureNanos = scaled >= 0 ? UInt64(scaled) : MonotonicClock.nanos()
        } else {
            captureNanos = MonotonicClock.nanos()
        }
        let frame = VideoFrame(sequence: sequence, captureNanos: captureNanos, isKeyframe: keyframe, width: UInt32(config.width), height: UInt32(config.height), data: payload)
        sequence &+= 1
        report(.encoded(Output(frame: frame, config: videoConfig), encodeID: encodeID))
    }

    static func parameterSets(from formatDesc: CMFormatDescription, codec: VideoCodec) -> [Data] {
        var count = 0
        let firstStatus: OSStatus
        if codec == .hevc {
            firstStatus = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(formatDesc, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        } else {
            firstStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formatDesc, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        }
        guard firstStatus == noErr else { return [] }
        var sets: [Data] = []
        for index in 0 ..< count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status: OSStatus
            if codec == .hevc {
                status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(formatDesc, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            } else {
                status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formatDesc, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            }
            if status == noErr, let pointer {
                sets.append(Data(bytes: pointer, count: size))
            }
        }
        return sets
    }
}

enum EncoderError: Error {
    case sessionCreateFailed(OSStatus)
    case startTimedOut
    /// `stop` came before the session was made.
    case stopped
}

/// A serial queue on one thread with a stack of `stackSize`: VideoToolbox's calls run here, in
/// the order they were queued, and the thread ends after `finish`'s job.
nonisolated final class EncoderThread: @unchecked Sendable {
    /// The main thread's size. Only the pages a call touches are ever committed.
    static let stackSize = 8 << 20

    private let condition = NSCondition()
    private var jobs: [() -> Void] = []
    private var finishing = false

    init(name: String) {
        let thread = Thread { [self] in run() }
        thread.name = name
        thread.stackSize = Self.stackSize
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Queues `job`; false (and `job` is dropped) once `finish` has been called.
    @discardableResult
    func async(_ job: @escaping () -> Void) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !finishing else { return false }
        jobs.append(job)
        condition.signal()
        return true
    }

    /// Queues `last` after everything already queued, takes nothing more, and lets the thread end
    /// once it has run. A second call does nothing.
    func finish(_ last: @escaping () -> Void) {
        condition.lock()
        defer { condition.unlock() }
        guard !finishing else { return }
        jobs.append(last)
        finishing = true
        condition.signal()
    }

    private func run() {
        while true {
            condition.lock()
            while jobs.isEmpty, !finishing { condition.wait() }
            if jobs.isEmpty {
                condition.unlock()
                return
            }
            let job = jobs.removeFirst()
            condition.unlock()
            autoreleasepool { job() }
        }
    }
}
