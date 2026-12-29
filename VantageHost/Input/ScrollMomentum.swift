import Foundation
import VantageCore

/// The glide after a flick, for clients that end a scroll with the finger's velocity instead of a
/// momentum stream of their own (the iPad sends `ended` + momentum `began` + velocity in one
/// event; `UIPanGestureRecognizer` has no deceleration).
///
/// A Mac trackpad follows `ended` with momentum events: phase 0 and momentum began (1), continue
/// (2)…, end (3), with decaying deltas (docs/research/input.md A.4). Posting momentum `began` and
/// never `end`, as the host used to, left apps mid-momentum, and Safari (which doesn't invent its
/// own) stopped dead. This decays the velocity like `UIScrollView`'s normal deceleration (0.998
/// per millisecond), at least 60 steps a second, in whole pixels with the fraction carried, and ends
/// with a zero-delta `end` once the speed drops under `stopSpeed` or after `maximumDuration`.
/// At a higher rate it goes the same path in the same time, in smaller steps.
///
/// Deltas and velocity are in the client's units and sign; the injector applies the host's sign.
nonisolated struct ScrollMomentum: Sendable {
    struct Frame: Equatable, Sendable {
        var deltaX: Double
        var deltaY: Double
        var phase: MomentumPhase
    }

    /// The time between frames at 60 a second, the slowest rate. The path at every rate comes from it.
    static let longestInterval: Double = 1.0 / 60
    /// Velocity kept per millisecond (`UIScrollView.DecelerationRate.normal`).
    static let decelerationPerMillisecond: Double = 0.998
    /// Slower flicks just stop, like a trackpad let go without a flick.
    static let minimumSpeed: Double = 60
    /// Points per second under which the glide ends.
    static let stopSpeed: Double = 10
    static let maximumDuration: Double = 3

    /// Seconds between calls to `next`.
    let frameInterval: Double
    /// Velocity kept from one frame to the next.
    private let decay: Double
    /// How long a frame moves at its velocity: 1/60 s at 60 a second, and at a higher rate the share
    /// of it that makes shorter frames add up to the same distance.
    private let travelTime: Double
    private var velocity: (x: Double, y: Double)
    private var remainder = (x: 0.0, y: 0.0)
    private var elapsed = 0.0
    /// Time without a pixel of movement; each pixel makes up for 1/60 s.
    private var still = 0.0
    private var started = false
    private(set) var isFinished = false

    /// Nil when the flick is too slow to glide. A `frameRate` below 60 glides at 60.
    init?(velocityX: Double, velocityY: Double, frameRate: Double) {
        guard (velocityX * velocityX + velocityY * velocityY).squareRoot() >= Self.minimumSpeed else { return nil }
        velocity = (velocityX, velocityY)
        frameInterval = 1 / max(60, frameRate)
        decay = pow(Self.decelerationPerMillisecond, frameInterval * 1000)
        travelTime = Self.longestInterval * ((1 - decay) / (1 - pow(Self.decelerationPerMillisecond, Self.longestInterval * 1000)))
    }

    /// The next frame to post: `began` first, then `changed` (never with nothing in it), then one
    /// `ended`. Nil when there is nothing to post this time: the glide `isFinished`, or it moved less
    /// than a pixel. It waits at most 1/60 s for that pixel, then skips ahead to it.
    mutating func next() -> Frame? {
        guard !isFinished else { return nil }
        still += frameInterval
        while true {
            let speed = (velocity.x * velocity.x + velocity.y * velocity.y).squareRoot()
            if started && (speed < Self.stopSpeed || elapsed >= Self.maximumDuration) {
                return finish()
            }
            elapsed += frameInterval
            let dx = take(velocity.x * travelTime, into: &remainder.x)
            let dy = take(velocity.y * travelTime, into: &remainder.y)
            velocity = (velocity.x * decay, velocity.y * decay)
            if dx == 0 && dy == 0 {
                if still < Self.longestInterval { return nil }
                if started { continue }
            }
            let phase: MomentumPhase = started ? .changed : .began
            started = true
            still = max(0, still - Self.longestInterval)
            return Frame(deltaX: dx, deltaY: dy, phase: phase)
        }
    }

    /// Stops the glide early (the next scroll, a click): the `ended` frame if one is still owed.
    mutating func cancel() -> Frame? {
        guard started, !isFinished else {
            isFinished = true
            return nil
        }
        return finish()
    }

    private mutating func finish() -> Frame {
        isFinished = true
        return Frame(deltaX: 0, deltaY: 0, phase: .ended)
    }

    /// Adds `delta` to `remainder` and takes out the whole pixels.
    private func take(_ delta: Double, into remainder: inout Double) -> Double {
        remainder += delta
        let whole = remainder.rounded(.towardZero)
        remainder -= whole
        return whole
    }
}
