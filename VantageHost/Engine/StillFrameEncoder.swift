import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VantageCore

/// Compresses a full-RGB still of the screen for `StillFrame`, or declines when it would be too
/// big to send without holding up the video behind it on the one TCP stream.
///
/// PNG first: lossless, and screens of text and interface compress well. A PNG over `pngTarget`
/// (a photo-heavy page) is tried as a JPEG too, and the smaller one that fits goes. The JPEG is
/// quality 1.0 because ImageIO keeps full chroma (4:4:4, sampling factors 1×1) only there:
/// measured on macOS 27.2, every quality up to 0.994 writes 4:2:0, the very blur the still is
/// meant to remove. Nothing over `maxBytes` (and never over `hardCap`) is returned.
nonisolated enum StillFrameEncoder {
    struct Encoded: Sendable, Equatable {
        var format: StillFrameFormat
        var data: Data
    }

    /// A PNG this small goes out as it is, without trying a JPEG.
    static let pngTarget = 650_000
    /// The most a still may ever take on the wire.
    static let hardCap = 1_200_000
    /// The only quality at which ImageIO's JPEG keeps 4:4:4 chroma.
    static let jpegQuality = 1.0

    /// Whether the screen last looked like a photo, whose PNG (a third of a second at 5K) is only
    /// made to be thrown away: while it does, stills go straight to JPEG. Forgotten when most of
    /// the screen changes, and tried again every `probeEvery` stills, so a screen of text gets its
    /// lossless picture back.
    struct PhotoMemory: Sendable {
        /// A frame that changed at least this much of the screen may show something else entirely.
        static let changedRatio = 0.5
        static let probeEvery = 8

        private var pngBytes = 0
        private var skipped = 0
        private var screen: UInt64 = 0

        mutating func screenChanged() {
            pngBytes = 0
            skipped = 0
            screen &+= 1
        }

        func isSameScreen(as other: PhotoMemory) -> Bool { screen == other.screen }

        /// Twice over, not just over: a PNG near the limit may fit after a small change. That is
        /// also past anything `encode` would have sent, so skipping it never changes the answer.
        fileprivate mutating func skipsPNG(within target: Int) -> Bool {
            guard pngBytes > target * 2, skipped < Self.probeEvery else {
                skipped = 0
                return false
            }
            skipped += 1
            return true
        }

        fileprivate mutating func made(pngBytes: Int) { self.pngBytes = pngBytes }
    }

    /// Maximum still-frame wire budget at the current stream bitrate: ~1/6 s of bandwidth, capped
    /// at `hardCap`, so a large still image cannot stall subsequent video frames on the TCP stream.
    static func byteBudget(forBitrateKbps bitrateKbps: Int) -> Int {
        guard bitrateKbps > 0 else { return 0 }
        return min(hardCap, bitrateKbps * 1000 / 48)
    }

    /// The image as PNG or 4:4:4 JPEG, whichever is smaller (PNG when it's under `pngTarget`
    /// or they tie), or nil when neither fits in `maxBytes`. `photo` carries what the last still
    /// of this screen showed.
    static func encode(_ image: CGImage, maxBytes: Int = hardCap, photo: inout PhotoMemory) -> Encoded? {
        let limit = min(maxBytes, hardCap)
        guard limit > 0 else { return nil }
        let target = min(pngTarget, limit)
        let png = photo.skipsPNG(within: target) ? nil : compressed(image, as: .png)
        if let png {
            photo.made(pngBytes: png.count)
            if png.count <= target { return Encoded(format: .png, data: png) }
        }
        let jpeg = compressed(image, as: .jpeg, quality: jpegQuality)
        let fitting = [png.map { Encoded(format: .png, data: $0) }, jpeg.map { Encoded(format: .jpeg, data: $0) }]
            .compactMap { $0 }
            .filter { $0.data.count <= limit }
        return fitting.min { $0.data.count < $1.data.count }
    }

    private static func compressed(_ image: CGImage, as type: UTType, quality: Double? = nil) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        var properties: [CFString: Any] = [:]
        if let quality { properties[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
