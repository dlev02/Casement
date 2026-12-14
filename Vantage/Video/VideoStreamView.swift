import AVFoundation
import CoreMedia
import ImageIO
import Synchronization
import VantageCore
import os

/// Renders the remote video stream with `AVSampleBufferDisplayLayer` using latest-frame-wins
/// (`DisplayImmediately`). Rebuilds the format description whenever parameter sets change and
/// recovers from decode failures by flushing and requesting a keyframe from the host. A decoder
/// that loses its reference picture without reporting a failure is caught by looking at the
/// picture on screen (`PictureCheck`).
///
/// A host that sends `stillFrame` refines a screen that has gone still with a full-RGB picture of
/// it: the video's 4:2:0 chroma blurs small coloured detail. It is drawn in `stillLayer`, inside
/// the display layer and above its video, so it goes wherever the picture goes (the session, an
/// external display, the Mac window). It shows only while the frame it was taken over is still
/// the newest one here, and the next video frame, configuration or stream reset hides it.
nonisolated final class VideoStreamController: @unchecked Sendable {
    let displayLayer = AVSampleBufferDisplayLayer()
    /// The full-RGB still, over the video; hidden whenever the video is newer. Main thread only.
    private let stillLayer = CALayer()
    /// Keeps `stillLayer` the size of the display layer.
    private let stillFitter: StillLayerFitter
    /// The layer's renderer, looked up once on the main actor. The renderer itself is built for
    /// feeding from a background queue; the layer (main-actor isolated on visionOS) is not.
    private let renderer: AVSampleBufferVideoRenderer
    private let log = Log(.video)
    private var formatDescription: CMFormatDescription?
    private var currentConfig: VideoConfig?
    private let queue = DispatchQueue(label: "vantage.decode", qos: .userInteractive)

    // Stats for the feedback channel and Connection card, read without blocking on the decode queue.
    private struct StatsState: Sendable {
        var framesReceived: UInt64 = 0
        var framesDropped: UInt64 = 0
        var bytesReceived: UInt64 = 0
        var lastDecodeMillis: Double = 0
        var pictureSize: CGSize?
    }
    private let stats = Mutex(StatsState())
    private let lastFrameNanos = Atomic<UInt64>(0)
    /// The newest video frame's sequence (decode queue), what a still must have been taken over.
    private var latestVideoSequence: UInt64?
    /// A still is showing, or on its way to the main thread to show (decode queue).
    private var showsStill = false
    /// Bounds still-frame image decoding to one active decode at a time (latest-wins).
    private let stillDecodeQueue = DispatchQueue(label: "vantage.still.decode", qos: .userInitiated)
    private var stillDecodeInFlight = false
    private var pendingStill: StillFrame?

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
    /// Pixel readback runs on `pictureCheckQueue` (off `vantage.decode`) every 2 s until the
    /// picture checks out healthy, then drops to a 15 s steady-state cadence, resetting to 2 s
    /// on the next `videoConfig`, stream reset, or decoder flush.
    private let pictureCheckQueue = DispatchQueue(label: "vantage.picturecheck", qos: .utility)
    private var pictureCheck = PictureCheck()
    private var pictureHealthy = false
    private var pictureCheckGeneration: UInt64 = 0
    private var lastLookNanos: UInt64 = 0
    private var lookPending = false
    /// How often the picture on screen is looked at while frames arrive before it's confirmed healthy.
    private static let lookEveryNanos: UInt64 = 2_000_000_000
    /// Steady-state cadence once the picture is confirmed healthy, so a mid-session silent
    /// reference loss is still caught without frequent pixel readbacks.
    private static let steadyLookEveryNanos: UInt64 = 15_000_000_000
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
        // Fitted as the video is, above the layer's own video sublayer, with no fade in or out.
        stillLayer.contentsGravity = .resizeAspect
        stillLayer.isHidden = true
        stillLayer.zPosition = 1_000
        stillLayer.actions = ["contents": NSNull(), "hidden": NSNull()]
        displayLayer.addSublayer(stillLayer)
        stillFitter = StillLayerFitter(still: stillLayer)
        displayLayer.delegate = stillFitter
        observeFailures()
    }

    func consume(_ message: Message) {
        switch message {
        case .videoConfig(let config):
            queue.async { self.applyConfig(config) }
        case .videoFrame(let frame):
            queue.async { self.enqueue(frame) }
        case .stillFrame(let still):
            queue.async { self.receive(still) }
        default:
            break
        }
    }

    func snapshotStats(windowSeconds: Double, rttMillis: Double) -> QualityFeedback {
        stats.withLock { state in
            let feedback = QualityFeedback(
                rttMillis: rttMillis,
                decodeMillis: state.lastDecodeMillis,
                framesReceived: state.framesReceived,
                framesDropped: state.framesDropped,
                queueDepth: 0,
                bytesReceived: state.bytesReceived,
                windowSeconds: windowSeconds
            )
            state.framesReceived = 0
            state.framesDropped = 0
            state.bytesReceived = 0
            return feedback
        }
    }

    /// The size of the frames being decoded, in pixels (the stream's own size, which the host
    /// may have scaled from its display's); nil before the first stream.
    func pictureSize() -> CGSize? {
        stats.withLock { $0.pictureSize }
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

    /// The picture on screen right now, as large as it is up to `longSide` pixels on its longer
    /// side, for Select Text; nil when nothing is showing. A full-RGB still over the video is the
    /// sharper of the two (the video's chroma blurs small coloured text), so it's taken when it's
    /// up; otherwise the buffer the renderer is displaying. Converted off the main thread and the
    /// decode queue.
    @MainActor func captureDisplayedImage(longSide: CGFloat, _ completion: @escaping @Sendable (CGImage?) -> Void) {
        if !stillLayer.isHidden, let contents = stillLayer.contents,
           CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
            let still = contents as! CGImage
            DispatchQueue.global(qos: .userInitiated).async {
                completion(LastScreenEncoder.scaledImage(still, longSide: longSide))
            }
            return
        }
        queue.async {
            guard let pixelBuffer = self.renderer.displayedPixelBuffer() else {
                completion(nil)
                return
            }
            nonisolated(unsafe) let buffer = pixelBuffer
            DispatchQueue.global(qos: .userInitiated).async {
                completion(LastScreenEncoder.scaledImage(buffer, longSide: longSide))
            }
        }
    }

    private func applyConfig(_ config: VideoConfig) {
        hideStill()
        pendingStill = nil
        latestVideoSequence = nil
        rearmPictureCheck()
        let changed = currentConfig.map { ($0.codec, $0.width, $0.height) != (config.codec, config.width, config.height) } ?? true
        currentConfig = config
        awaitingConfig = false
        let description = Self.makeFormatDescription(config)
        formatDescription = description
        let decodedSize = description.map { desc -> CGSize in
            let dimensions = CMVideoFormatDescriptionGetDimensions(desc)
            return CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
        }
        stats.withLock { $0.pictureSize = decodedSize }
        if description == nil {
            log.error("couldn't build a format description for the \(config.codec.rawValue, privacy: .public) stream (\(config.width)x\(config.height))")
        } else if changed {
            log.info("video: \(config.codec.rawValue, privacy: .public) \(config.width)x\(config.height)")
        }
    }

    private func enqueue(_ frame: VideoFrame) {
        let byteCount = UInt64(frame.data.count)
        stats.withLock { $0.bytesReceived &+= byteCount }
        // Motion wins at once: the still goes as this frame comes.
        latestVideoSequence = frame.sequence
        pendingStill = nil
        hideStill()
        guard let formatDescription else {
            // Can't decode without parameter sets; ask the host for a keyframe.
            stats.withLock { $0.framesDropped &+= 1 }
            onNeedsKeyframe?()
            return
        }
        guard let sampleBuffer = Self.makeSampleBuffer(data: frame.data, formatDescription: formatDescription) else {
            stats.withLock { $0.framesDropped &+= 1 }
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
            rearmPictureCheck()
            renderer.flush()
            onNeedsKeyframe?()
        }
        renderer.enqueue(sampleBuffer)
        let done = DispatchTime.now().uptimeNanoseconds
        lastFrameNanos.store(done, ordering: .relaxed)
        let decodeMillis = Double(done &- start) / 1_000_000
        stats.withLock {
            $0.lastDecodeMillis = decodeMillis
            $0.framesReceived &+= 1
        }
        if !deliveredFirstFrame, !awaitingConfig {
            deliveredFirstFrame = true
            onFirstFrame?(firstFrameEpoch)
        }
        if frame.isKeyframe { pictureCheck.keyframeArrived() }
        lookAtPictureIfDue(now: start)
    }

    // MARK: Full-RGB still

    /// A still from the host: decoded off the decode queue (at most one active decode at a time,
    /// latest-wins), shown only if no newer frame came meanwhile and it has the picture's shape.
    private func receive(_ still: StillFrame) {
        stats.withLock { $0.bytesReceived &+= UInt64(still.data.count) }
        guard still.sequence == latestVideoSequence, let config = currentConfig, config.width > 0, config.height > 0,
              still.width > 0, still.height > 0,
              abs(Double(still.width) / Double(still.height) - Double(config.width) / Double(config.height)) < 0.01 else { return }
        pendingStill = still
        startNextStillDecode()
    }

    private func startNextStillDecode() {
        guard !stillDecodeInFlight, let still = pendingStill else { return }
        pendingStill = nil
        guard still.sequence == latestVideoSequence else { return }
        stillDecodeInFlight = true
        stillDecodeQueue.async { [weak self] in
            let image = Self.decodeStill(still)
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.stillDecodeInFlight = false
                if let pending = self.pendingStill {
                    if pending.sequence == self.latestVideoSequence {
                        self.startNextStillDecode()
                        return
                    }
                    self.pendingStill = nil
                }
                guard let image, still.sequence == self.latestVideoSequence else { return }
                self.showsStill = true
                self.log.debug("full-RGB still \(still.width)x\(still.height) shown over frame \(still.sequence)")
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.stillLayer.contents = image
                        self.stillLayer.isHidden = false
                    }
                }
            }
        }
    }

    /// Decoded now, here, so the main thread only hands the bitmap over.
    private static func decodeStill(_ still: StillFrame) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(still.data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == Int(still.width), image.height == Int(still.height) else { return nil }
        return image
    }

    /// Takes the still down (on the decode queue; the main thread follows in order).
    private func hideStill() {
        guard showsStill else { return }
        showsStill = false
        log.debug("full-RGB still hidden")
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.stillLayer.isHidden = true
                self.stillLayer.contents = nil
            }
        }
    }

    /// Re-arms the blank-grey decoder check at the fast 2 s cadence (after a new `videoConfig`,
    /// stream reset, or flush).
    private func rearmPictureCheck() {
        pictureCheck = PictureCheck()
        pictureHealthy = false
        pictureCheckGeneration &+= 1
        lastLookNanos = 0
        lookPending = false
    }

    /// Checks that the picture on screen isn't the blank grey of a decoder with no reference
    /// picture, running pixel readback off `vantage.decode` every 2 s until healthy and every
    /// 15 s in steady state.
    private func lookAtPictureIfDue(now: UInt64) {
        let interval = pictureHealthy ? Self.steadyLookEveryNanos : Self.lookEveryNanos
        guard !lookPending, lastLookNanos == 0 || now &- lastLookNanos >= interval else { return }
        lookPending = true
        let generation = pictureCheckGeneration
        queue.asyncAfter(deadline: .now() + Self.lookDelay) { [weak self] in
            guard let self, self.pictureCheckGeneration == generation else { return }
            guard let pixelBuffer = self.renderer.displayedPixelBuffer() else {
                self.lookPending = false
                self.lastLookNanos = DispatchTime.now().uptimeNanoseconds
                return
            }
            nonisolated(unsafe) let buffer = pixelBuffer
            self.pictureCheckQueue.async { [weak self] in
                let share = PictureCheck.blankShare(of: buffer)
                self?.queue.async { [weak self] in
                    guard let self, self.pictureCheckGeneration == generation else { return }
                    self.lookPending = false
                    self.lastLookNanos = DispatchTime.now().uptimeNanoseconds
                    guard let share else { return }
                    if self.pictureCheck.shouldAskForKeyframe(blankShare: share) {
                        self.pictureHealthy = false
                        self.log.error("the picture is \(Int(share * 100))% blank grey, as a decoder with no reference picture draws it; asking for a keyframe")
                        self.onNeedsKeyframe?()
                    } else {
                        self.pictureHealthy = true
                    }
                }
            }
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
            self.latestVideoSequence = nil
            self.pendingStill = nil
            self.rearmPictureCheck()
            self.hideStill()
        }
    }

    private func observeFailures() {
        NotificationCenter.default.addObserver(forName: Notification.Name("AVSampleBufferVideoRendererDidFailToDecodeNotification"), object: renderer, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.log.error("the decoder couldn't decode a frame; flushing and asking for a keyframe")
                self.rearmPictureCheck()
                self.renderer.flush()
                self.onNeedsKeyframe?()
            }
        }
        NotificationCenter.default.addObserver(forName: Notification.Name("AVSampleBufferVideoRendererRequiresFlushToResumeDecodingDidChangeNotification"), object: renderer, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.log.info("the decoder needs a flush to carry on; flushing and asking for a keyframe")
                self.rearmPictureCheck()
                self.renderer.flush()
                self.onNeedsKeyframe?()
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
        guard length > 0 else { return nil }
        // Wrap the encoded access unit zero-copy: bridging `Data` (including slices with a
        // non-zero `startIndex`) to `NSData` retains the backing storage without copying heap
        // buffers, exposes a stable pointer starting at `data.startIndex`, and safely boxes small
        // inline `Data` values. `FreeBlock` releases it once CoreMedia finishes with the buffer.
        let nsData = data as NSData
        let refCon = Unmanaged.passRetained(nsData).toOpaque()
        var blockSource = CMBlockBufferCustomBlockSource(
            version: UInt32(kCMBlockBufferCustomBlockSourceVersion),
            AllocateBlock: nil,
            FreeBlock: { refCon, _, _ in
                guard let refCon else { return }
                Unmanaged<NSData>.fromOpaque(refCon).release()
            },
            refCon: refCon
        )
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: UnsafeMutableRawPointer(mutating: nsData.bytes),
            blockLength: length,
            blockAllocator: nil,
            customBlockSource: &blockSource,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else {
            Unmanaged<NSData>.fromOpaque(refCon).release()
            return nil
        }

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

/// Keeps the still the size of the display layer it sits in. A move carries it along; only a
/// change of size reaches here (checked: an `AVSampleBufferDisplayLayer` has no delegate of its own).
@MainActor private final class StillLayerFitter: NSObject, CALayerDelegate {
    private weak var still: CALayer?

    init(still: CALayer) {
        self.still = still
    }

    func layoutSublayers(of layer: CALayer) {
        guard let still, still.frame != layer.bounds else { return }
        still.frame = layer.bounds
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
