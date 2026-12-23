import CoreGraphics
import Foundation
import ImageIO
import Testing
import VantageCore
@testable import VantageHostSession

/// The full-RGB still's compression: lossless PNG for a screen of text and interface, a JPEG that
/// keeps full chroma (4:4:4) for a photo, and nothing at all over the size limit.
struct StillFrameEncoderTests {
    private static func image(width: Int, height: Int, draw: (CGContext, UnsafeMutablePointer<UInt32>) -> Void) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        draw(context, context.data!.assumingMemoryBound(to: UInt32.self))
        return context.makeImage()!
    }

    /// A window of coloured icons and lines of "text" on white.
    private static let interface = image(width: 1600, height: 1000) { context, _ in
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1600, height: 1000))
        for row in stride(from: 40, to: 960, by: 22) {
            context.setFillColor(CGColor(red: 0.9, green: 0.2, blue: 0.3, alpha: 1))
            context.fill(CGRect(x: 40, y: row, width: 14, height: 14))
            context.setFillColor(CGColor(gray: 0.15, alpha: 1))
            context.fill(CGRect(x: 70, y: row + 4, width: 300 + (row * 37) % 900, height: 6))
        }
    }

    /// Smooth colour with fine grain, as a photo is: PNG can't keep it small, JPEG can.
    private static let photo = image(width: 1200, height: 800) { _, pixels in
        var seed: UInt32 = 0x9E37_79B9
        for y in 0..<800 {
            for x in 0..<1200 {
                seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
                let grain = Int(seed % 9) - 4
                let r = 128 + Int(100 * sin(Double(x) / 90)) + grain
                let g = 128 + Int(100 * cos(Double(y) / 70)) + grain
                let b = 128 + Int(80 * sin(Double(x + y) / 130)) + grain
                pixels[y * 1200 + x] = 0xFF00_0000 | UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
            }
        }
    }

    private static func encode(_ image: CGImage, maxBytes: Int = StillFrameEncoder.hardCap) -> StillFrameEncoder.Encoded? {
        var photo = StillFrameEncoder.PhotoMemory()
        return StillFrameEncoder.encode(image, maxBytes: maxBytes, photo: &photo)
    }

    /// The component sampling factors in a JPEG's frame header: `0x11` each is 4:4:4.
    private static func samplingFactors(ofJPEG data: Data) -> [UInt8] {
        let bytes = [UInt8](data)
        var index = 2
        while index + 9 < bytes.count, bytes[index] == 0xFF {
            let marker = bytes[index + 1]
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            if (0xC0...0xC2).contains(marker) {
                return (0..<Int(bytes[index + 9])).map { bytes[index + 11 + $0 * 3] }
            }
            index += 2 + length
        }
        return []
    }

    @Test func aScreenOfInterfaceGoesAsLosslessPNG() throws {
        let encoded = try #require(Self.encode(Self.interface))
        #expect(encoded.format == .png && encoded.data.count <= StillFrameEncoder.pngTarget)
        let source = try #require(CGImageSourceCreateWithData(encoded.data as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width == 1600 && decoded.height == 1000)
    }

    @Test func aPhotoGoesAsAFullChromaJPEG() throws {
        let encoded = try #require(Self.encode(Self.photo))
        #expect(encoded.format == .jpeg)
        #expect(encoded.data.count <= StillFrameEncoder.hardCap)
        #expect(Self.samplingFactors(ofJPEG: encoded.data) == [0x11, 0x11, 0x11], "4:4:4, not 4:2:0")
    }

    /// A photo skips its PNG only while it's still the photo: text must never stay a JPEG for long.
    @Test func textGetsItsPNGBackAfterAPhoto() {
        var photo = StillFrameEncoder.PhotoMemory()
        #expect(StillFrameEncoder.encode(Self.photo, photo: &photo)?.format == .jpeg)
        #expect(StillFrameEncoder.encode(Self.interface, photo: &photo)?.format == .jpeg) // straight to JPEG
        var changed = photo
        changed.screenChanged()
        #expect(!changed.isSameScreen(as: photo))
        #expect(StillFrameEncoder.encode(Self.interface, photo: &changed)?.format == .png)
        let formats = (0 ..< StillFrameEncoder.PhotoMemory.probeEvery).map { _ in StillFrameEncoder.encode(Self.interface, photo: &photo)?.format }
        #expect(formats.last == .png) // tried again even though nothing said the screen changed
    }

    @Test func nothingIsSentOverTheLimit() {
        #expect(Self.encode(Self.interface, maxBytes: 1_000) == nil)
        #expect(Self.encode(Self.photo, maxBytes: 50_000) == nil)
        #expect(Self.encode(Self.interface, maxBytes: 0) == nil)
    }

    @Test func byteBudgetIsOneSixthSecondOfBitrateCappedAtHardCap() {
        #expect(StillFrameEncoder.byteBudget(forBitrateKbps: 0) == 0)
        #expect(StillFrameEncoder.byteBudget(forBitrateKbps: 12_000) == 250_000)
        #expect(StillFrameEncoder.byteBudget(forBitrateKbps: 24_000) == 500_000)
        #expect(StillFrameEncoder.byteBudget(forBitrateKbps: 60_000) == StillFrameEncoder.hardCap)
    }
}
