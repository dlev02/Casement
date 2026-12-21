import CoreGraphics
import Foundation
import Testing
@testable import VantageClientLogic

@Suite struct TwoFingerTapArbiterTests {
    private final class Touch {}

    @Test func cleanTwoFingerTapEmitsRightClickAtMidpoint() {
        var arbiter = TwoFingerTapArbiter()
        let t1 = Touch(), t2 = Touch()
        let k1 = ObjectIdentifier(t1), k2 = ObjectIdentifier(t2)
        let start = ContinuousClock.now

        guard case .buffered = arbiter.update(began: [.init(key: k1, point: CGPoint(x: 100, y: 200), atSystemEdge: false)], now: start) else {
            Issue.record("expected first finger to buffer")
            return
        }
        guard case .buffered = arbiter.update(began: [.init(key: k2, point: CGPoint(x: 160, y: 240), atSystemEdge: false)],
                                              now: start + .milliseconds(40)) else {
            Issue.record("expected second finger to buffer")
            return
        }
        guard case .buffered = arbiter.update(ended: [(k1, CGPoint(x: 104, y: 202))], now: start + .milliseconds(120)) else {
            Issue.record("expected to wait for second finger lift")
            return
        }
        guard case .rightClick(let midpoint) = arbiter.update(ended: [(k2, CGPoint(x: 158, y: 238))], now: start + .milliseconds(150)) else {
            Issue.record("expected right-click on clean two-finger tap")
            return
        }
        #expect(midpoint == CGPoint(x: 130, y: 220))
        #expect(!arbiter.isBuffering)
    }

    @Test func movementPastSlopReplaysInOriginalOrderEvenIfFingerReturns() {
        var arbiter = TwoFingerTapArbiter()
        let t1 = Touch(), t2 = Touch()
        let k1 = ObjectIdentifier(t1), k2 = ObjectIdentifier(t2)
        let start = ContinuousClock.now

        _ = arbiter.update(began: [.init(key: k1, point: CGPoint(x: 100, y: 100), atSystemEdge: false)], now: start)
        _ = arbiter.update(began: [.init(key: k2, point: CGPoint(x: 150, y: 100), atSystemEdge: false)], now: start + .milliseconds(20))

        // Exceeds 8 pt excursion even though it would later return to start.
        guard case .replay(let steps) = arbiter.update(moved: [(k1, CGPoint(x: 110, y: 100))], sampleTimeMicros: 50_000, now: start + .milliseconds(50)) else {
            Issue.record("expected movement beyond slop to replay buffered contacts")
            return
        }
        #expect(steps.count == 3)
        #expect(steps[0].began.map(\.key) == [k1])
        #expect(steps[1].began.map(\.key) == [k2])
        #expect(steps[2].moved.map(\.key) == [k1])
        #expect(steps[2].sampleTimeMicros == 50_000)
        #expect(!arbiter.isBuffering)
    }

    @Test func tightenedSecondFingerWindowReplaysAfter65Ms() {
        var arbiter = TwoFingerTapArbiter()
        let t1 = Touch()
        let k1 = ObjectIdentifier(t1)
        let start = ContinuousClock.now

        guard case .buffered(let flushAfter) = arbiter.update(
            began: [.init(key: k1, point: CGPoint(x: 100, y: 100), atSystemEdge: false)],
            sampleTimeMicros: 1_000_000,
            now: start
        ) else {
            Issue.record("expected first finger to buffer")
            return
        }
        #expect(flushAfter == .milliseconds(65))
        guard case .buffered = arbiter.flushIfExpired(now: start + .milliseconds(60)) else {
            Issue.record("expected still buffered before 65 ms")
            return
        }
        guard case .replay(let steps) = arbiter.flushIfExpired(now: start + .milliseconds(65)) else {
            Issue.record("expected replay at 65 ms")
            return
        }
        #expect(steps.count == 1)
        #expect(steps[0].sampleTimeMicros == 1_000_000)
    }

    @Test func thirdFingerAndTimeoutReplayBufferedSequence() {
        var arbiter = TwoFingerTapArbiter()
        let t1 = Touch(), t2 = Touch(), t3 = Touch()
        let k1 = ObjectIdentifier(t1), k2 = ObjectIdentifier(t2), k3 = ObjectIdentifier(t3)
        let start = ContinuousClock.now

        _ = arbiter.update(began: [.init(key: k1, point: CGPoint(x: 100, y: 100), atSystemEdge: false)], now: start)
        _ = arbiter.update(began: [.init(key: k2, point: CGPoint(x: 140, y: 100), atSystemEdge: false)], now: start + .milliseconds(20))
        guard case .replay(let thirdSteps) = arbiter.update(began: [.init(key: k3, point: CGPoint(x: 180, y: 100), atSystemEdge: false)],
                                                            now: start + .milliseconds(40)) else {
            Issue.record("expected third finger to disqualify and replay")
            return
        }
        #expect(thirdSteps.count == 3)

        // Hold past maxTapDuration without lifting.
        _ = arbiter.update(began: [.init(key: k1, point: CGPoint(x: 100, y: 100), atSystemEdge: false),
                                   .init(key: k2, point: CGPoint(x: 140, y: 100), atSystemEdge: false)], now: start)
        guard case .replay(let timeoutSteps) = arbiter.flushIfExpired(now: start + .milliseconds(310)) else {
            Issue.record("expected timeout to replay buffered contacts")
            return
        }
        #expect(timeoutSteps.count == 1)
        #expect(timeoutSteps[0].began.count == 2)
    }

    @Test func cancellationDropsBufferedTouchesWithoutRightClick() {
        var arbiter = TwoFingerTapArbiter()
        let t1 = Touch(), t2 = Touch()
        let k1 = ObjectIdentifier(t1), k2 = ObjectIdentifier(t2)
        let start = ContinuousClock.now

        _ = arbiter.update(began: [.init(key: k1, point: CGPoint(x: 100, y: 100), atSystemEdge: false)], now: start)
        _ = arbiter.update(began: [.init(key: k2, point: CGPoint(x: 150, y: 100), atSystemEdge: false)], now: start + .milliseconds(20))
        guard case .drop = arbiter.update(cancelled: [k1], now: start + .milliseconds(50)) else {
            Issue.record("expected OS cancellation to drop unemitted contacts")
            return
        }
        #expect(!arbiter.isBuffering)
    }

    @Test func systemEdgeAndActiveRawTouchesBypassArbitration() {
        var arbiter = TwoFingerTapArbiter()
        let t1 = Touch()
        let k1 = ObjectIdentifier(t1)
        let start = ContinuousClock.now

        guard case .passThrough = arbiter.update(began: [.init(key: k1, point: CGPoint(x: 100, y: 5), atSystemEdge: true)], now: start) else {
            Issue.record("expected system-edge touch to pass through")
            return
        }
        guard case .passThrough = arbiter.update(began: [.init(key: k1, point: CGPoint(x: 100, y: 100), atSystemEdge: false)],
                                                 hasActiveRawTouches: true, now: start) else {
            Issue.record("expected active raw touches to bypass arbitration")
            return
        }
    }

    @Test func singleFingerTapReplaysImmediatelyOnLift() {
        var arbiter = TwoFingerTapArbiter()
        let t1 = Touch()
        let k1 = ObjectIdentifier(t1)
        let start = ContinuousClock.now

        _ = arbiter.update(began: [.init(key: k1, point: CGPoint(x: 100, y: 100), atSystemEdge: false)], now: start)
        guard case .replay(let steps) = arbiter.update(ended: [(k1, CGPoint(x: 101, y: 100))], now: start + .milliseconds(45)) else {
            Issue.record("expected single-finger tap to replay on lift")
            return
        }
        #expect(steps.count == 2)
        #expect(steps[0].began.count == 1)
        #expect(steps[1].ended.count == 1)
    }
}
