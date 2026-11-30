import CoreVideo
import Foundation

/// Notices a picture drawn by a decoder that has lost its reference picture without saying so.
///
/// A decoder with nothing to refer to paints mid-grey and draws only the changes over it, and
/// reports no failure, so nothing asks the host for the keyframe that would repair it: the stream
/// has no periodic keyframes. It was seen once (a first session in the simulator, 2026-11-29, cause
/// not found), and the picture stayed grey until the session was closed. `VideoStreamController`
/// looks at the picture on screen every couple of seconds while frames arrive and asks this
/// whether to request a keyframe.
///
/// A screen that really is grey gets one keyframe and is then left alone: once a whole picture
/// has come and the grey is still there, nothing more is asked until the picture has changed.
nonisolated struct PictureCheck {
    /// This much of the picture being the decoder's blank grey means it has no reference. The
    /// grey is one exact value (below), so a real screen almost never holds any of it.
    static let blankShare = 0.25

    /// A keyframe was asked for and the picture hasn't looked right since.
    private var asked = false
    /// A keyframe has come since it was asked for.
    private var answered = false

    /// A keyframe went to the decoder.
    mutating func keyframeArrived() {
        if asked { answered = true }
    }

    /// The share of the picture on screen that is blank grey. True when a keyframe should be
    /// asked for now: again at every look until one comes (a request can cross a stream change),
    /// then never for the same grey.
    mutating func shouldAskForKeyframe(blankShare: Double) -> Bool {
        guard blankShare >= Self.blankShare else {
            asked = false
            answered = false
            return false
        }
        if asked, answered { return false }
        asked = true
        return true
    }

    /// The share of a grid of points across `pixelBuffer` that hold the value a decoder paints
    /// where it has no reference: luma and both chroma at half scale (128 of 255). Nil for a
    /// pixel format this doesn't read (the decoders here hand back 8-bit 4:2:0 or BGRA).
    static func blankShare(of pixelBuffer: CVPixelBuffer) -> Double? {
        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)
        guard width >= 2, height >= 2 else { return nil }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let columns = min(32, width / 2), rows = min(32, height / 2)
        func isHalf(_ value: UInt8) -> Bool { value >= 127 && value <= 129 }
        var blank = 0

        switch CVPixelBufferGetPixelFormatType(pixelBuffer) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard CVPixelBufferGetPlaneCount(pixelBuffer) == 2,
                  let luma = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?.assumingMemoryBound(to: UInt8.self),
                  let chroma = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            for row in 0..<rows {
                let y = (row * 2 + 1) * height / (rows * 2)
                for column in 0..<columns {
                    let x = (column * 2 + 1) * width / (columns * 2)
                    let pair = chroma + (y / 2) * chromaStride + (x / 2) * 2
                    if isHalf(luma[y * lumaStride + x]), isHalf(pair[0]), isHalf(pair[1]) { blank += 1 }
                }
            }
        case kCVPixelFormatType_32BGRA:
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            // Half-scale luma with no colour comes out between 128 and 131 in each channel,
            // by the range the stream was tagged with.
            func isGrey(_ value: UInt8) -> Bool { value >= 126 && value <= 132 }
            for row in 0..<rows {
                let y = (row * 2 + 1) * height / (rows * 2)
                for column in 0..<columns {
                    let pixel = base + y * stride + ((column * 2 + 1) * width / (columns * 2)) * 4
                    if isGrey(pixel[0]), pixel[0] == pixel[1], pixel[1] == pixel[2] { blank += 1 }
                }
            }
        default:
            return nil
        }
        return Double(blank) / Double(rows * columns)
    }
}
