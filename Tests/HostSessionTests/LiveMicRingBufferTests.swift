import Testing
@testable import VantageHostSession

@Suite struct LiveMicRingBufferTests {
    /// Core Audio stops pulling until the ring is full and its samples are stale. Every push is then
    /// dropped, so only the consumer can make room; it must, or Live Mic stays silent until restarted.
    @Test func aStallThatFillsTheRingRecoversWithoutARestart() {
        let ring = LiveMicRingBuffer(capacity: 101, maxBufferedFrames: 50, staleTimeoutNanos: 500)
        ring.setActive(true)
        var output = [Float](repeating: -1, count: 10)
        ring.push([Float](repeating: 0.25, count: 100), now: 1_000)
        ring.push([Float](repeating: 0.25, count: 10), now: 1_400)
        #expect(ring.snapshotStats().droppedFrames == 10)

        // The first pull after the stall is silence, never the old audio.
        ring.render(into: &output, frames: 10, channels: 1, now: 2_000)
        #expect(output == [Float](repeating: 0, count: 10))

        // The next packet fits and plays, with nothing stale ahead of it.
        ring.push([Float](repeating: 0.5, count: 10), now: 2_010)
        ring.render(into: &output, frames: 10, channels: 1, now: 2_020)
        #expect(output == [Float](repeating: 0.5, count: 10))
        #expect(ring.snapshotStats().droppedFrames == 10)
    }
}
