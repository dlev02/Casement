import CoreMedia
import Testing
@testable import VantageHostSession

/// ScreenCaptureKit leaves out a refresh that comes sooner after the last frame than the interval it
/// was given, and a display's refreshes are never quite even. This plays the two against each other.
struct CaptureRateTests {
    /// Frames a second captured from a display that changes at every refresh, each one up to 4 % of a
    /// refresh early or late.
    private func captured(fps: Int, refresh: Double) -> Double {
        let interval = CMTimeGetSeconds(CaptureRate.minimumInterval(fps: fps, displayRefresh: refresh)), refreshes = 1_200
        var last = -Double.infinity, count = 0
        for tick in 0 ..< refreshes {
            let uneven = (Double(tick) * 0.618).truncatingRemainder(dividingBy: 1) * 2 - 1 // the same every run
            let time = (Double(tick) + uneven * 0.04) / refresh
            if time - last >= interval { last = time; count += 1 }
        }
        return Double(count) / Double(refreshes) * refresh
    }

    /// A stream as fast as its display, a slower one, and a display that isn't a whole number.
    @Test(arguments: [(120, 120.0, 120.0), (100, 100, 100), (60, 60, 60), (60, 59.94, 59.94), (60, 120, 60), (30, 120, 30), (30, 60, 30)])
    func unevenRefreshesStillGiveTheStreamsRate(_ fps: Int, _ refresh: Double, _ expected: Double) {
        #expect(abs(captured(fps: fps, refresh: refresh) - expected) < 0.2)
    }

    /// The slack is small enough that common faster displays don't take a stream over its rate.
    @Test(arguments: [(120, 144.0), (120, 165), (120, 240), (90, 96), (90, 100), (30, 165), (30, 240)])
    func aFasterDisplayStaysWithinTheStreamsRate(_ fps: Int, _ refresh: Double) {
        #expect(captured(fps: fps, refresh: refresh) <= Double(fps))
    }
}
