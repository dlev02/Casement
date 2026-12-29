import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation

/// One captured frame handed to the encoder.
nonisolated struct CapturedFrame: @unchecked Sendable {
    var pixelBuffer: CVPixelBuffer
    var displayNanos: UInt64
    /// Fraction of the frame area that changed since the previous frame (0...1).
    var dirtyRatio: Double
}

/// How soon after a frame ScreenCaptureKit may hand over the next.
nonisolated enum CaptureRate {
    /// Nine tenths of a frame at `fps`. ScreenCaptureKit leaves out a refresh that comes sooner than
    /// this, and refreshes are never quite even: asked to wait a whole frame, it left out one in ten.
    /// Allow jitter only for whole refresh multiples, including nominal 59.94 Hz. Otherwise
    /// the slack can admit an extra refresh (e.g. 96 fps on a stream that asked for 90).
    /// Window capture has no fixed display. Keep its original interval too.
    static func minimumInterval(fps: Int, displayRefresh: Double?) -> CMTime {
        guard let refresh = displayRefresh, refresh > 0,
              refresh.rounded().truncatingRemainder(dividingBy: Double(fps)) == 0,
              refresh.rounded() <= 8 * Double(fps) else {
            return CMTime(value: 1, timescale: CMTimeScale(fps))
        }
        return CMTime(value: 9, timescale: CMTimeScale(fps * 10))
    }
}

/// A source of display frames for the encoder. Implemented by ScreenCaptureKit capture (normal
/// operation) and a synthetic test pattern (headless end-to-end testing without
/// screen-recording permission).
nonisolated protocol FrameSource: AnyObject, Sendable {
    var pixelWidth: Int { get }
    var pixelHeight: Int { get }

    func start(onFrame: @escaping @Sendable (CapturedFrame) -> Void, onStop: @escaping @Sendable ((any Error)?) -> Void) async throws
    func updateFPS(_ fps: Int)
    /// Draw the pointer into the frames or leave it out, without restarting. Called before
    /// `start` too, so the first frame already follows it.
    func updateShowsCursor(_ showsCursor: Bool)
    /// The windows to leave out of the picture changed (the curtain came or went).
    func refreshFilter() async
    /// The screen as the stream shows it (same windows left out, same pointer), in full RGB,
    /// without touching the running stream; nil when there is nothing to take it from.
    func captureStillImage() async -> CGImage?
    func stop() async
}

nonisolated extension FrameSource {
    /// A synthetic pattern has no pointer to show.
    func updateShowsCursor(_ showsCursor: Bool) {}
    /// A source with no still of its own: the session sends none.
    func captureStillImage() async -> CGImage? { nil }
}

enum CaptureError: Error {
    /// Nothing to capture: the display is gone, or asleep (ScreenCaptureKit then lists none).
    case displayNotFound
    /// The stream reported itself stopped before `start` returned.
    case stoppedWhileStarting
}
