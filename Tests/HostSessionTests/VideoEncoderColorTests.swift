import CoreMedia
import CoreVideo
import Foundation
import Testing
import VantageCore
import VideoToolbox
@testable import VantageHostSession

/// Colours through the real encoder: a picture tagged the way ScreenCaptureKit tags it, encoded,
/// then decoded from the parameter sets alone, as the client does.
struct VideoEncoderColorTests {
    struct Patch: CustomStringConvertible {
        let name: String, rgb: [Double]
        var description: String { name }
        /// BT.709 video-range Y'CbCr of the sRGB code values.
        var ycbcr: [Int] {
            let (r, g, b) = (rgb[0] / 255, rgb[1] / 255, rgb[2] / 255)
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            return [16 + 219 * y, 128 + 224 * (b - y) / 1.8556, 128 + 224 * (r - y) / 1.5748].map { Int($0.rounded()) }
        }
    }

    static let patches: [Patch] = [0, 16, 32, 64, 96, 128, 160, 192, 224, 255].map { Patch(name: "grey\($0)", rgb: [$0, $0, $0]) } + [
        Patch(name: "red", rgb: [255, 0, 0]), Patch(name: "green", rgb: [0, 255, 0]), Patch(name: "blue", rgb: [0, 0, 255]),
        Patch(name: "skin light", rgb: [255, 224, 189]), Patch(name: "skin mid", rgb: [198, 134, 66]), Patch(name: "skin dark", rgb: [141, 85, 36]),
    ]
    static let cell = 64, height = 256
    static var width: Int { cell * patches.count }

    @Test(.timeLimit(.minutes(1)), arguments: [VideoCodec.hevc, .h264])
    func patchesDecodeToTheColoursCaptured(codec: VideoCodec) async throws {
        let encoder = VideoEncoder(configuration: .init(codec: codec, width: Self.width, height: Self.height, fps: 60, bitrateKbps: 20_000, maxQP: nil))
        let (outcomes, answers) = AsyncStream<VideoEncoder.Outcome>.makeStream()
        try await encoder.start { answers.yield($0) }
        defer { encoder.stop() }
        encoder.encode(Self.captured(), ptsNanos: 1, forceKeyframe: true, encodeID: 1)
        var iterator = outcomes.makeAsyncIterator()
        guard case .encoded(let output, _) = try #require(await iterator.next()) else { Issue.record("no frame"); return }
        let picture = try Self.decode(output.frame.data, config: try #require(output.config))

        let transfer = CVBufferCopyAttachment(picture, kCVImageBufferTransferFunctionKey, nil) as? String
        #expect(transfer == kCVImageBufferTransferFunction_sRGB as String)
        for (index, patch) in Self.patches.enumerated() {
            let got = Self.sample(picture, patch: index)
            #expect(zip(got, patch.ycbcr).allSatisfy { abs($0 - $1) <= 2 }, "\(patch): captured \(patch.ycbcr), decoded \(got)")
        }
    }

    /// ScreenCaptureKit's '420v' with `colorSpaceName` sRGB: sRGB values, a BT.709 transfer tag and
    /// an sRGB color space (read off a real capture on macOS 27).
    private static func captured() -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        let pixels = made!
        CVPixelBufferLockBaseAddress(pixels, [])
        for plane in 0...1 {
            let base = CVPixelBufferGetBaseAddressOfPlane(pixels, plane)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, plane)
            for y in 0..<(height >> plane) {
                for x in 0..<width {
                    let colour = patches[x / cell].ycbcr
                    base[y * stride + x] = UInt8(plane == 0 ? colour[0] : colour[1 + x % 2])
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        for (key, value) in [(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2 as CFTypeRef),
                             (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
                             (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
                             (kCVImageBufferCGColorSpaceKey, CGColorSpace(name: CGColorSpace.sRGB)!)] {
            CVBufferSetAttachment(pixels, key, value, .shouldPropagate)
        }
        return pixels
    }

    private static func sample(_ picture: CVPixelBuffer, patch: Int) -> [Int] {
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        func at(_ plane: Int, _ offset: Int) -> Int {
            let base = CVPixelBufferGetBaseAddressOfPlane(picture, plane)!.assumingMemoryBound(to: UInt8.self)
            let row = (height / 2) >> plane
            return Int(base[row * CVPixelBufferGetBytesPerRowOfPlane(picture, plane) + patch * cell + cell / 2 + offset])
        }
        return [at(0, 0), at(1, 0), at(1, 1)]
    }

    private static func decode(_ data: Data, config: VideoConfig) throws -> CVPixelBuffer {
        let sets = config.parameterSets.map { [UInt8]($0) }
        let pointers = sets.map { set in
            let copy = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            copy.initialize(from: set, count: set.count)
            return UnsafePointer(copy)
        }
        defer { pointers.forEach { $0.deallocate() } }
        var format: CMFormatDescription?
        if config.codec == .hevc {
            CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                                                                parameterSetSizes: sets.map(\.count), nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
        } else {
            CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                                                                parameterSetSizes: sets.map(\.count), nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil, customBlockSource: nil,
                                           offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        let bytes = try #require(block)
        data.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bytes, offsetIntoDestination: 0, dataLength: data.count) }
        var size = data.count
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: bytes, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
                                  sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        var made: VTDecompressionSession?
        VTDecompressionSessionCreate(allocator: nil, formatDescription: try #require(format), decoderSpecification: nil,
                                     imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] as CFDictionary,
                                     outputCallback: nil, decompressionSessionOut: &made)
        let decoder = try #require(made)
        defer { VTDecompressionSessionInvalidate(decoder) }
        // Decoded on this thread: no asynchronous flag.
        nonisolated(unsafe) var picture: CVPixelBuffer?
        VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: try #require(sample), flags: [], infoFlagsOut: nil) { _, _, image, _, _ in picture = image }
        return try #require(picture)
    }
}
