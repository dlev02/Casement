import AVFoundation
import CoreMedia
import Synchronization
import VantageCore
import os

/// Renders the remote video stream with `AVSampleBufferDisplayLayer` using latest-frame-wins
/// (`DisplayImmediately`). Rebuilds the format description whenever parameter sets change and
/// recovers from decode failures by flushing and requesting a keyframe from the host. A decoder
/// that loses its reference picture without reporting a failure is caught by looking at the
/// picture on screen (`PictureCheck`).
nonisolated final class VideoStreamController: @unchecked Sendable {
    let displayLayer = AVSampleBufferDisplayLayer()
    /// The layer's renderer, looked up once on the main actor. The renderer itself is built for
    /// feeding from a background queue; the layer (main-actor isolated on visionOS) is not.
    private let renderer: AVSampleBufferVideoRenderer
    private let log = Log(.video)
    private var formatDescription: CMFormatDescription?
    private var currentConfig: VideoConfig?
    private let queue = DispatchQueue(label: "vantage.decode", qos: .userInteractive)

    // Stats for the feedback channel.
    private var framesReceived: UInt64 = 0
    private var framesDropped: UInt64 = 0
    private var bytesReceived: UInt64 = 0
    private var lastDecodeMillis: Double = 0
    private let lastFrameNanos = Atomic<UInt64>(0)

    /// When a frame last reached the renderer (`DispatchTime` uptime), for `StreamRefreshHint`.
    var lastFrameUptimeNanos: UInt64 { lastFrameNanos.load(ordering: .relaxed) }

    var onNeedsKeyframe: (() -> Void)?
    /// Fires once per stream when the first frame has been handed to the renderer, with the
    /// number `resetFirstFrame` was last given, so a late call from before a reset is told apart.
    var onFirstFrame: (@Sendable (UInt64) -> Void)?
    private var deliveredFirstFrame = false
    private var firstFrameEpoch: UInt64 = 0
    /// Only a frame of a stream configured after the reset counts (a new stream always starts
    /// with a `videoConfig`; frames still coming from the one it replaces don't).
    private var awaitingConfig = false

    /// Whether the picture on screen looks like a decoder working without its reference.
    private var pictureCheck = PictureCheck()
    private var lastLookNanos: UInt64 = 0
    private var lookPending = false
    /// How often the picture on screen is looked at while frames arrive.
    private static let lookEveryNanos: UInt64 = 2_000_000_000
    /// How long after a frame the look comes, so it sees that frame decoded and not the one before.
    private static let lookDelay: DispatchTimeInterval = .milliseconds(250)
    #if DEBUG
    /// `-VantageDropFirstKeyframe 1`: the first keyframe never reaches the decoder.
    private var dropsNextKeyframe = false
    #endif

    @MainActor init() {
        renderer = displayLayer.sampleBufferRenderer
        #if DEBUG
        dropsNextKeyframe = ClientOptions.dropsFirstKeyframe
        #endif
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = CGColor(gray: 0, alpha: 1)
        observeFailures()
    }

    func consume(_ message: Message) {
        switch message {
        case .videoConfig(let config):
            queue.async { self.applyConfig(config) }
        case .videoFrame(let frame):
            queue.async { self.enqueue(frame) }
        default:
            break
        }
    }

    func snapshotStats(windowSeconds: Double, rttMillis: Double) -> QualityFeedback {
        queue.sync {
            let feedback = QualityFeedback(
                rttMillis: rttMillis,
                decodeMillis: lastDecodeMillis,
                framesReceived: framesReceived,
                framesDropped: framesDropped,
                queueDepth: 0,
                bytesReceived: bytesReceived,
                windowSeconds: windowSeconds
            )
            framesReceived = 0
            framesDropped = 0
            bytesReceived = 0
            return feedback
        }
    }

    /// The size of the frames being decoded, in pixels (the stream's own size, which the host
    /// may have scaled from its display's); nil before the first stream.
    func pictureSize() -> CGSize? {
        queue.sync {
            formatDescription.map { description in
                let dimensions = CMVideoFormatDescriptionGetDimensions(description)
                return CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
            }
        }
    }

    /// The picture on screen right now, encoded small for the computer list
    /// (`LastScreenEncoder`), or nil when nothing is showing. The renderer hands back the pixel
    /// buffer it's displaying (`displayedPixelBuffer`), so nothing is decoded twice; the
    /// encoding runs off the decode queue.
    func captureDisplayedPicture(_ completion: @escaping @Sendable (Data?) -> Void) {
        queue.async {
            guard let pixelBuffer = self.renderer.displayedPixelBuffer() else {
                completion(nil)
                return
            }
            nonisolated(unsafe) let buffer = pixelBuffer
            DispatchQueue.global(qos: .utility).async {
                completion(LastScreenEncoder.encode(buffer))
            }
        }
    }

    /// The picture on screen right now, scaled to at most `longSide` pixels, for the viewport
    /// minimap (`ViewportMinimap`), or nil when nothing is showing. Like `captureDisplayedPicture`
    /// it reads the buffer the renderer is displaying, and scales it off the decode queue.
    func captureDisplayedThumbnail(longSide: CGFloat, _ completion: @escaping @Sendable (CGImage?) -> Void) {
        queue.async {
            guard let pixelBuffer = self.renderer.displayedPixelBuffer() else {
                completion(nil)
                return
            }
            nonisolated(unsafe) let buffer = pixelBuffer
            DispatchQueue.global(qos: .utility).async {
                completion(LastScreenEncoder.scaledImage(buffer, longSide: longSide))
            }
        }
    }

    private func applyConfig(_ config: VideoConfig) {
        let changed = currentConfig.map { ($0.codec, $0.width, $0.height) != (config.codec, config.width, config.height) } ?? true
        currentConfig = config
        awaitingConfig = false
        formatDescription = Self.makeFormatDescription(config)
        if formatDescription == nil {
            log.error("couldn't build a format description for the \(config.codec.rawValue, privacy: .public) stream (\(config.width)x\(config.height))")
        } else if changed {
            log.info("video: \(config.codec.rawValue, privacy: .public) \(config.width)x\(config.height)")
        }
    }

    private func enqueue(_ frame: VideoFrame) {
        bytesReceived &+= UInt64(frame.data.count)
        guard let formatDescription else {
            // Can't decode without parameter sets; ask the host for a keyframe.
            onNeedsKeyframe?()
            return
        }
        guard let sampleBuffer = Self.makeSampleBuffer(data: frame.data, formatDescription: formatDescription) else {
            framesDropped &+= 1
            return
        }
        #if DEBUG
        if dropsNextKeyframe, frame.isKeyframe {
            dropsNextKeyframe = false
            log.info("-VantageDropFirstKeyframe: the decoder starts without its first keyframe")
            return
        }
        #endif
        // Latest-frame-wins.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        let start = DispatchTime.now().uptimeNanoseconds
        if renderer.status == .failed {
            log.error("decoder failed: \(self.renderer.error.map { "\($0)" } ?? "no error given", privacy: .public); flushing and asking for a keyframe")
            renderer.flush()
            onNeedsKeyframe?()
        }
        renderer.enqueue(sampleBuffer)
        lastFrameNanos.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
        lastDecodeMillis = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
        framesReceived &+= 1
        if !deliveredFirstFrame, !awaitingConfig {
            deliveredFirstFrame = true
            onFirstFrame?(firstFrameEpoch)
        }
        if frame.isKeyframe { pictureCheck.keyframeArrived() }
        lookAtPictureIfDue(now: start)
    }

    /// Every couple of seconds while frames arrive, checks that the picture on screen isn't the
    /// blank grey of a decoder with no reference picture, and asks for a keyframe when it is.
    private func lookAtPictureIfDue(now: UInt64) {
        guard !lookPending, now &- lastLookNanos >= Self.lookEveryNanos else { return }
        lookPending = true
        queue.asyncAfter(deadline: .now() + Self.lookDelay) {
            self.lookPending = false
            self.lastLookNanos = DispatchTime.now().uptimeNanoseconds
            guard let pixelBuffer = self.renderer.displayedPixelBuffer(),
                  let share = PictureCheck.blankShare(of: pixelBuffer),
                  self.pictureCheck.shouldAskForKeyframe(blankShare: share) else { return }
            self.log.error("the picture is \(Int(share * 100))% blank grey, as a decoder with no reference picture draws it; asking for a keyframe")
            self.onNeedsKeyframe?()
        }
    }

    /// Call when a new connection starts, or a new stream is asked for before the first picture,
    /// so the next frame (of a newly configured stream, when `requiringNewConfig`) counts as the
    /// first again; `onFirstFrame` then reports `epoch`.
    func resetFirstFrame(epoch: UInt64, requiringNewConfig: Bool = false) {
        queue.async {
            self.deliveredFirstFrame = false
            self.firstFrameEpoch = epoch
            self.awaitingConfig = requiringNewConfig
        }
    }

    private func observeFailures() {
        NotificationCenter.default.addObserver(forName: Notification.Name("AVSampleBufferVideoRendererDidFailToDecodeNotification"), object: renderer, queue: nil) { [weak self] _ in
            self?.queue.async {
                self?.log.error("the decoder couldn't decode a frame; flushing and asking for a keyframe")
                self?.renderer.flush()
                self?.onNeedsKeyframe?()
            }
        }
        NotificationCenter.default.addObserver(forName: Notification.Name("AVSampleBufferVideoRendererRequiresFlushToResumeDecodingDidChangeNotification"), object: renderer, queue: nil) { [weak self] _ in
            self?.queue.async {
                self?.log.info("the decoder needs a flush to carry on; flushing and asking for a keyframe")
                self?.renderer.flush()
                self?.onNeedsKeyframe?()
            }
        }
    }

    /// More parameter sets than any H.264 or HEVC stream needs; a host sending more is refused
    /// rather than walked (`withContiguousParameterSets` nests one closure per set).
    static let maxParameterSets = 16

    static func makeFormatDescription(_ config: VideoConfig) -> CMFormatDescription? {
        guard !config.parameterSets.isEmpty, config.parameterSets.count <= maxParameterSets,
              config.parameterSets.allSatisfy({ !$0.isEmpty }) else { return nil }
        var format: CMFormatDescription?
        return config.parameterSets.withContiguousParameterSets { ptrs, szs in
            let status: OSStatus
            if config.codec == .hevc {
                status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: ptrs.count, parameterSetPointers: ptrs, parameterSetSizes: szs, nalUnitHeaderLength: Int32(config.nalLengthSize), extensions: nil, formatDescriptionOut: &format)
            } else {
                status = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: ptrs.count, parameterSetPointers: ptrs, parameterSetSizes: szs, nalUnitHeaderLength: Int32(config.nalLengthSize), formatDescriptionOut: &format)
            }
            return status == noErr ? format : nil
        }
    }

    static func makeSampleBuffer(data: Data, formatDescription: CMFormatDescription) -> CMSampleBuffer? {
        let length = data.count
        // Allocate a block buffer that owns its memory, then copy the access unit into it. This
        // avoids any lifetime coupling to the source `Data`.
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: length, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: length,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &blockBuffer)
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        status = data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: length)
        }
        guard status == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = length
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: formatDescription,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer)
        guard status == noErr else { return nil }
        return sampleBuffer
    }
}

nonisolated private extension Array where Element == Data {
    /// Runs `body` with parallel arrays of base pointers and sizes valid for its duration.
    func withContiguousParameterSets<R>(_ body: ([UnsafePointer<UInt8>], [Int]) -> R) -> R {
        func recurse(_ index: Int, _ ptrs: [UnsafePointer<UInt8>], _ szs: [Int]) -> R {
            if index == count { return body(ptrs, szs) }
            return self[index].withUnsafeBytes { raw in
                // An empty Data has no base address; the caller filters those out.
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return body(ptrs, szs) }
                return recurse(index + 1, ptrs + [base], szs + [self[index].count])
            }
        }
        return recurse(0, [], [])
    }
}
