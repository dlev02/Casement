import CoreImage
import CryptoKit
import Foundation
import ImageIO

/// Retain only the latest frame while a browser is decoding. A slow reader can never
/// grow a queue of pixel buffers or force the encoder to work on frames it can't see.
actor GuestPicture {
    private let source: any FrameSource
    private let encode = GuestJPEG()
    private let deliver: @Sendable (Data?) async -> Void
    private var latest: CapturedFrame?
    private var lastDisplayTime: UInt64?
    private var lastPicture: SHA256.Digest?
    private var waiting = false
    private var ended = false
    private var job: Task<Void, Never>?

    init(source: any FrameSource, deliver: @escaping @Sendable (Data?) async -> Void) {
        self.source = source
        self.deliver = deliver
    }

    func start() async throws {
        guard !ended else { return }
        source.updateShowsCursor(false)
        try await source.start { [weak self] frame in
            Task { await self?.offer(frame) }
        } onStop: { [weak self] _ in
            Task { await self?.fail() }
        }
        if ended { await source.stop() }
    }

    private func offer(_ frame: CapturedFrame) {
        guard !ended, frame.displayNanos >= lastDisplayTime ?? 0 else { return }
        lastDisplayTime = frame.displayNanos
        latest = frame
        schedule()
    }

    func acknowledged() {
        waiting = false
        schedule()
    }

    private func schedule() {
        guard !ended, !waiting, let frame = latest else { return }
        waiting = true
        latest = nil
        job = Task {
            let data = await encode.compress(frame)
            guard !Task.isCancelled, !ended else { return }
            // Some apps draw repeatedly without changing any visible pixels. Keep
            // the viewer's acknowledged frame and send only the next change. Each
            // new viewer or capture gets a fresh GuestPicture and a full first frame.
            if let data {
                let digest = SHA256.hash(data: data)
                if digest == lastPicture {
                    waiting = false
                    schedule()
                    return
                }
                lastPicture = digest
            }
            await deliver(data)
        }
    }

    private func fail() async {
        if !ended { await deliver(nil) }
    }

    func stop() async {
        guard !ended else { return }
        ended = true
        latest = nil
        job?.cancel()
        job = nil
        await source.stop()
    }
}

/// A self-contained JPEG also lets Safari render a still window without video autoplay,
/// hardware codec negotiation or an audio track. Large, busy windows get a smaller frame
/// before the two MiB transport limit, including the id and authentication tag.
private actor GuestJPEG {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    func compress(_ frame: CapturedFrame) -> Data? {
        autoreleasepool {
            let source = CIImage(cvPixelBuffer: frame.pixelBuffer)
            let longSide = max(source.extent.width, source.extent.height)
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            for (limit, compression) in [(2048.0, 0.83), (1440.0, 0.72), (960.0, 0.64)] {
                let scale = min(1, limit / longSide)
                let scaled = source.transformed(by: .init(scaleX: scale, y: scale))
                let rect = CGRect(x: 0, y: 0, width: floor(scaled.extent.width), height: floor(scaled.extent.height))
                if let data = context.jpegRepresentation(of: scaled.cropped(to: rect), colorSpace: sRGB,
                                                         options: [quality: compression]), data.count < 1_100_000 {
                    return data
                }
            }
            return nil
        }
    }
}
