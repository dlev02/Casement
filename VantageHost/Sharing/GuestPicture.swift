import CoreImage
import Foundation
import ImageIO
import VantageCore
import os

nonisolated enum GuestVideoMode: Sendable, Equatable {
    case jpeg
    case h264
}

nonisolated enum GuestMedia: Sendable {
    case jpeg(Data)
    case h264(config: Data?, keyframe: Bool, timestampUs: UInt64, payload: Data)
    case failed
}

/// Builds the browser-guest H.264 AVCC configuration message (type 5) from VideoToolbox parameter sets.
nonisolated enum GuestAVCC {
    static func avccRecord(from parameterSets: [Data]) -> Data? {
        var spsList: [Data] = []
        var ppsList: [Data] = []
        for nal in parameterSets where !nal.isEmpty {
            let nalType = nal[nal.startIndex] & 0x1F
            if nalType == 7 { spsList.append(nal) }
            else if nalType == 8 { ppsList.append(nal) }
        }
        guard let firstSPS = spsList.first, firstSPS.count >= 4, !ppsList.isEmpty,
              spsList.count <= 31, ppsList.count <= 255 else { return nil }
        var out = Data()
        out.reserveCapacity(11 + parameterSets.reduce(0) { $0 + 2 + $1.count })
        out.append(1) // configurationVersion
        out.append(firstSPS[firstSPS.startIndex + 1]) // AVCProfileIndication
        out.append(firstSPS[firstSPS.startIndex + 2]) // profile_compatibility
        out.append(firstSPS[firstSPS.startIndex + 3]) // AVCLevelIndication
        out.append(0xFF) // lengthSizeMinusOne = 3 (4-byte NAL length prefixes)
        out.append(0xE0 | UInt8(spsList.count))
        for sps in spsList {
            guard sps.count <= Int(UInt16.max) else { return nil }
            out.append(UInt8(sps.count >> 8))
            out.append(UInt8(sps.count & 0xFF))
            out.append(sps)
        }
        out.append(UInt8(ppsList.count))
        for pps in ppsList {
            guard pps.count <= Int(UInt16.max) else { return nil }
            out.append(UInt8(pps.count >> 8))
            out.append(UInt8(pps.count & 0xFF))
            out.append(pps)
        }
        return out
    }

    static func configMessage(width: Int, height: Int, avcc: Data) -> Data? {
        guard (2...2048).contains(width), (2...2048).contains(height),
              avcc.count >= 11, avcc.count <= Int(UInt16.max) else { return nil }
        var out = Data(capacity: 8 + avcc.count)
        out.append(5)
        out.append(UInt8(width >> 8))
        out.append(UInt8(width & 0xFF))
        out.append(UInt8(height >> 8))
        out.append(UInt8(height & 0xFF))
        out.append(1) // H.264 AVCC
        out.append(UInt8(avcc.count >> 8))
        out.append(UInt8(avcc.count & 0xFF))
        out.append(avcc)
        return out
    }
}

/// Retain only the latest frame while a browser is decoding. A slow reader can never
/// grow a queue of pixel buffers or force the encoder to work on frames it can't see.
/// Supports WebCodecs H.264 AVCC (up to 60 fps) via VideoEncoder and pipelined JPEG fallback (up to 30 fps).
actor GuestPicture {
    static let jpegFPS = 30
    static let h264FPS = 60
    private static let maxJPEGInFlight = 2
    private static let maxH264InFlight = 8
    private static let maxH264EncodesInFlight = 2
    private static let maxH264FrameBytes = 1_900_000

    private let log = Log(.encoder)
    private let source: any FrameSource
    private let encodeJPEG = GuestJPEG()
    private let isBackpressured: @Sendable () -> Bool
    private let deliver: @Sendable (GuestMedia) async -> Void
    private var mode: GuestVideoMode
    private var encoder: VideoEncoder?
    private var encoderEpoch: UInt64 = 0
    private var encodeSequence: UInt64 = 0
    private var encodesInFlight = 0
    private var needsKeyframe = true
    private var sendConfigNext = true
    private var lastSentAVCC: Data?
    private var firstDisplayNanos: UInt64?
    private var lastTimestampUs: UInt64?
    private var latest: CapturedFrame?
    private var lastFrame: CapturedFrame?
    private var lastDisplayTime: UInt64?
    private var sentFirstJPEG = false
    private var lastJPEGData: Data?
    private var jpegEncoding = false
    private var viewerInFlight = 0
    private var ended = false
    private var jpegJob: Task<Void, Never>?

    init(source: any FrameSource,
         initialMode: GuestVideoMode = .jpeg,
         isBackpressured: @escaping @Sendable () -> Bool = { false },
         deliver: @escaping @Sendable (GuestMedia) async -> Void) {
        self.source = source
        self.mode = initialMode
        self.isBackpressured = isBackpressured
        self.deliver = deliver
    }

    func start() async throws {
        guard !ended else { return }
        source.updateShowsCursor(false)
        if mode == .h264 {
            let started = await startH264Encoder()
            if !started {
                log.error("guest H.264 encoder unavailable; falling back to JPEG")
                mode = .jpeg
            }
        }
        source.updateFPS(mode == .h264 ? Self.h264FPS : Self.jpegFPS)
        try await source.start { [weak self] frame in
            Task { await self?.offer(frame) }
        } onStop: { [weak self] _ in
            Task { await self?.fail() }
        }
        if ended {
            stopEncoder()
            await source.stop()
        }
    }

    func setMode(_ next: GuestVideoMode) async {
        guard !ended, next != mode else { return }
        if next == .h264 {
            jpegJob?.cancel()
            jpegJob = nil
            jpegEncoding = false
            lastJPEGData = nil
            guard await startH264Encoder(), !ended else {
                log.error("guest H.264 switch failed; keeping JPEG")
                return
            }
            mode = .h264
            source.updateFPS(Self.h264FPS)
            if latest == nil { latest = lastFrame }
            schedule()
        } else {
            stopEncoder()
            mode = .jpeg
            sentFirstJPEG = false
            lastJPEGData = nil
            source.updateFPS(Self.jpegFPS)
            if latest == nil { latest = lastFrame }
            schedule()
        }
    }

    func requestKeyframe() {
        guard !ended, mode == .h264 else { return }
        needsKeyframe = true
        sendConfigNext = true
        if latest == nil { latest = lastFrame }
        schedule()
    }

    func acknowledged(inFlight: Int) {
        guard !ended else { return }
        viewerInFlight = max(0, inFlight)
        schedule()
    }

    func networkDrained() {
        guard !ended else { return }
        schedule()
    }

    private func offer(_ frame: CapturedFrame) {
        guard !ended, frame.displayNanos >= lastDisplayTime ?? 0 else { return }
        lastDisplayTime = frame.displayNanos
        lastFrame = frame
        // Gate unchanged frames BEFORE compression or encoding.
        switch mode {
        case .jpeg:
            if sentFirstJPEG && frame.dirtyRatio == 0 { return }
        case .h264:
            if !needsKeyframe && lastTimestampUs != nil && frame.dirtyRatio == 0 { return }
        }
        latest = frame
        schedule()
    }

    private func schedule() {
        guard !ended, !isBackpressured(), let frame = latest else { return }
        switch mode {
        case .h264:
            guard let encoder, encodesInFlight < Self.maxH264EncodesInFlight,
                  viewerInFlight < Self.maxH264InFlight else { return }
            latest = nil
            let forceKey = needsKeyframe
            needsKeyframe = false
            encodesInFlight += 1
            encodeSequence &+= 1
            encoder.encode(frame.pixelBuffer, ptsNanos: frame.displayNanos, forceKeyframe: forceKey, encodeID: encodeSequence)

        case .jpeg:
            guard !jpegEncoding, viewerInFlight < Self.maxJPEGInFlight else { return }
            latest = nil
            jpegEncoding = true
            let isFirst = !sentFirstJPEG
            jpegJob = Task { [weak self] in
                guard let self else { return }
                let data = await self.encodeJPEG.compress(frame)
                guard !Task.isCancelled else { return }
                await self.finishJPEG(data, isFirst: isFirst)
            }
        }
    }

    private func finishJPEG(_ data: Data?, isFirst: Bool) async {
        jpegEncoding = false
        guard !ended, mode == .jpeg else { return }
        if let data {
            // Some apps draw repeatedly with a non-zero dirty rect without changing pixels.
            // Data equality checks length in O(1) first, avoiding per-frame cryptographic hashing.
            if !isFirst, data == lastJPEGData {
                schedule()
                return
            }
            sentFirstJPEG = true
            lastJPEGData = data
            viewerInFlight += 1
            await deliver(.jpeg(data))
        }
        schedule()
    }

    private func startH264Encoder() async -> Bool {
        stopEncoder()
        let rawW = max(2, source.pixelWidth)
        let rawH = max(2, source.pixelHeight)
        let scale = min(1.0, 2048.0 / Double(max(rawW, rawH)))
        let width = min(2048, max(2, Int((Double(rawW) * scale / 2.0).rounded()) * 2))
        let height = min(2048, max(2, Int((Double(rawH) * scale / 2.0).rounded()) * 2))
        let bitrateKbps = min(8_000, max(1_500, Int(Double(width * height) / 350.0)))
        let epoch = encoderEpoch
        let next = VideoEncoder(configuration: .init(codec: .h264, width: width, height: height,
                                                     fps: Self.h264FPS, bitrateKbps: bitrateKbps, maxQP: 30))
        do {
            try await next.start { [weak self] outcome in
                Task { await self?.handleEncoded(outcome, epoch: epoch) }
            }
        } catch {
            next.stop()
            log.error("guest H.264 encoder start failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        guard !ended, epoch == encoderEpoch else {
            next.stop()
            return false
        }
        encoder = next
        needsKeyframe = true
        sendConfigNext = true
        lastSentAVCC = nil
        firstDisplayNanos = nil
        lastTimestampUs = nil
        encodesInFlight = 0
        return true
    }

    private func stopEncoder() {
        encoderEpoch &+= 1
        encoder?.stop()
        encoder = nil
        encodesInFlight = 0
        lastSentAVCC = nil
        firstDisplayNanos = nil
        lastTimestampUs = nil
    }

    private func handleEncoded(_ outcome: VideoEncoder.Outcome, epoch: UInt64) async {
        guard !ended, epoch == encoderEpoch, mode == .h264 else { return }
        encodesInFlight = max(0, encodesInFlight - 1)
        switch outcome {
        case .skipped:
            schedule()
        case .dropped:
            needsKeyframe = true
            schedule()
        case .encoded(let output, _):
            guard output.frame.data.count <= Self.maxH264FrameBytes else {
                needsKeyframe = true
                schedule()
                return
            }
            var configMessage: Data?
            if output.frame.isKeyframe, let vc = output.config,
               let avcc = GuestAVCC.avccRecord(from: vc.parameterSets) {
                if sendConfigNext || avcc != lastSentAVCC {
                    configMessage = GuestAVCC.configMessage(width: vc.width, height: vc.height, avcc: avcc)
                    lastSentAVCC = avcc
                    sendConfigNext = false
                }
            }
            let base = firstDisplayNanos ?? output.frame.captureNanos
            firstDisplayNanos = base
            let rawUs = output.frame.captureNanos >= base ? (output.frame.captureNanos - base) / 1_000 : 0
            let tsUs = lastTimestampUs.map { max($0 + 1, rawUs) } ?? rawUs
            lastTimestampUs = tsUs
            viewerInFlight += 1
            await deliver(.h264(config: configMessage, keyframe: output.frame.isKeyframe,
                                timestampUs: tsUs, payload: output.frame.data))
            schedule()
        }
    }

    private func fail() async {
        if !ended { await deliver(.failed) }
    }

    func stop() async {
        guard !ended else { return }
        ended = true
        latest = nil
        lastFrame = nil
        lastJPEGData = nil
        jpegJob?.cancel()
        jpegJob = nil
        stopEncoder()
        await source.stop()
    }
}

/// Self-contained JPEG fallback for browsers without WebCodecs. Remembers the last working
/// quality tier so busy windows do not repeatedly re-encode from top quality on every frame.
private actor GuestJPEG {
    private static let tiers: [(limit: Double, compression: Double)] = [
        (2048.0, 0.83),
        (1440.0, 0.72),
        (960.0, 0.64),
    ]
    private static let maxBytes = 1_100_000
    private static let promoteThresholdBytes = 550_000
    private static let promoteAfterFrames = 15

    private let context = CIContext(options: [.cacheIntermediates: false])
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private var tierIndex = 0
    private var consecutiveSmall = 0

    func compress(_ frame: CapturedFrame) -> Data? {
        autoreleasepool {
            let source = CIImage(cvPixelBuffer: frame.pixelBuffer)
            let longSide = max(source.extent.width, source.extent.height)
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            for index in tierIndex ..< Self.tiers.count {
                let (limit, compression) = Self.tiers[index]
                let image: CIImage
                if longSide > limit {
                    let scale = limit / longSide
                    let scaled = source.transformed(by: .init(scaleX: scale, y: scale))
                    let rect = CGRect(x: 0, y: 0, width: floor(scaled.extent.width), height: floor(scaled.extent.height))
                    image = scaled.cropped(to: rect)
                } else {
                    image = source
                }
                if let data = context.jpegRepresentation(of: image, colorSpace: sRGB,
                                                         options: [quality: compression]),
                   data.count < Self.maxBytes {
                    if index > tierIndex {
                        tierIndex = index
                        consecutiveSmall = 0
                    } else if tierIndex > 0 {
                        if data.count < Self.promoteThresholdBytes {
                            consecutiveSmall += 1
                            if consecutiveSmall >= Self.promoteAfterFrames {
                                tierIndex -= 1
                                consecutiveSmall = 0
                            }
                        } else {
                            consecutiveSmall = 0
                        }
                    }
                    return data
                }
            }
            return nil
        }
    }
}
