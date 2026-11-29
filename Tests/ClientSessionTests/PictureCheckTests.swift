import CoreVideo
import Testing
@testable import VantageClientLogic

/// A decoder that lost its reference picture reports nothing, so this check is the only thing
/// that asks for the keyframe that repairs the picture; and it must leave a screen that really is
/// grey alone after one.
struct PictureCheckTests {
    /// A 4:2:0 picture with `blankRows` of its 64 rows in the decoder's blank grey and the rest white.
    private func picture(blankRows: Int) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
        let buffer = try #require(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let luma = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt8.self)
        let chroma = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)).assumingMemoryBound(to: UInt8.self)
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for row in 0..<64 {
            for column in 0..<64 { luma[row * lumaStride + column] = row < blankRows ? 128 : 235 }
        }
        for row in 0..<32 {
            for column in 0..<64 { chroma[row * chromaStride + column] = 128 }
        }
        return buffer
    }

    @Test func aPictureWithNoReferenceAsksUntilAKeyframeComesAndARealGreyScreenOnlyOnce() throws {
        #expect(PictureCheck.blankShare(of: try picture(blankRows: 64)) == 1)
        #expect(PictureCheck.blankShare(of: try picture(blankRows: 0)) == 0)
        let half = try #require(PictureCheck.blankShare(of: try picture(blankRows: 32)))
        #expect(abs(half - 0.5) < 0.05)

        var check = PictureCheck()
        var asked: [Bool] = []
        asked.append(check.shouldAskForKeyframe(blankShare: 0.02)) // an ordinary screen
        asked.append(check.shouldAskForKeyframe(blankShare: 0.95))
        asked.append(check.shouldAskForKeyframe(blankShare: 0.95)) // no keyframe yet: asked again
        check.keyframeArrived()
        asked.append(check.shouldAskForKeyframe(blankShare: 0.95)) // still grey after a whole picture: it's the screen
        asked.append(check.shouldAskForKeyframe(blankShare: 0.95))
        asked.append(check.shouldAskForKeyframe(blankShare: 0.0)) // the picture moved on
        asked.append(check.shouldAskForKeyframe(blankShare: 0.6)) // and lost its reference again
        #expect(asked == [false, true, true, false, false, false, true])
    }
}
