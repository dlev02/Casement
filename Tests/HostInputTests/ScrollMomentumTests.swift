import CoreGraphics
import Testing
import VantageCore
@testable import VantageHostInput

/// The glide the host posts after an iPad flick.
@Suite struct ScrollMomentumTests {
    private func glide(_ vx: Double, _ vy: Double) -> [ScrollMomentum.Frame] {
        steps(vx, vy, frameRate: 60).compactMap(\.self)
    }

    /// What the host's timer gets, tick by tick; nil where it posts nothing.
    private func steps(_ vx: Double, _ vy: Double, frameRate: Int) -> [ScrollMomentum.Frame?] {
        guard var momentum = ScrollMomentum(velocityX: vx, velocityY: vy, frameRate: Double(frameRate)) else { return [] }
        var steps: [ScrollMomentum.Frame?] = []
        while !momentum.isFinished { steps.append(momentum.next()) }
        return steps
    }

    /// Began, then changes, then one end with nothing in it, like a trackpad's momentum.
    @Test func flickGlidesThenEnds() throws {
        let frames = glide(0, 1000)
        #expect(frames.first?.phase == .began)
        #expect(frames.last == ScrollMomentum.Frame(deltaX: 0, deltaY: 0, phase: .ended))
        #expect(frames.dropFirst().dropLast().allSatisfy { $0.phase == .changed && $0.deltaY != 0 })
        #expect(frames.allSatisfy { $0.deltaX == 0 && $0.deltaY >= 0 && $0.deltaY == $0.deltaY.rounded() })
        // UIScrollView's normal deceleration carries 1000 pt/s about 500 pt.
        let distance = frames.reduce(0) { $0 + $1.deltaY }
        #expect(distance > 450 && distance < 510, "glided \(distance)")
        #expect(Double(frames.count) * ScrollMomentum.longestInterval <= ScrollMomentum.maximumDuration + 0.05)
        // It slows down.
        let first = try #require(frames.first?.deltaY), middle = frames[frames.count / 2].deltaY
        #expect(first > middle)
    }

    /// A faster display gets more steps of the same glide: whenever both rates have a frame at the
    /// same moment, the page is in the same place give or take the pixel being rounded, to the end.
    @Test(arguments: [75, 100, 120, 144, 240], [70.0, 634, 1500, 20_000])
    func aFasterDisplayGetsMoreStepsOfTheSameGlide(frameRate: Int, velocity: Double) {
        func places(frameRate: Int) -> [Double] {
            steps(0, velocity, frameRate: frameRate).reduce(into: [0]) { $0.append($0[$0.count - 1] + ($1?.deltaY ?? 0)) }
        }
        let slow = places(frameRate: 60), fast = places(frameRate: frameRate)
        for (frame, place) in fast.enumerated() where frame * 60 % frameRate == 0 {
            #expect(abs(place - slow[min(frame * 60 / frameRate, slow.count - 1)]) <= 1, "frame \(frame)")
        }
        #expect(abs(Double(fast.count) / Double(frameRate) - Double(slow.count) / 60) < 0.05)
    }

    @Test func everyRefreshGetsAStepWhileThePageIsFast() {
        #expect(ScrollMomentum(velocityX: 0, velocityY: 1500, frameRate: 120)?.frameInterval == 1.0 / 120)
        let steps = steps(0, 1500, frameRate: 120)
        #expect(steps.prefix(120).allSatisfy { ($0?.deltaY ?? 0) > 0 }) // the first second
        #expect(steps.compactMap(\.self).dropLast().allSatisfy { $0.deltaY > 0 }) // and never an empty one
        // A slower display keeps the glide it had.
        #expect(self.steps(0, 1500, frameRate: 30) == self.steps(0, 1500, frameRate: 60))
    }

    @Test func glideKeepsTheFlicksDirection() {
        let frames = glide(-600, 300)
        #expect(frames.allSatisfy { $0.deltaX <= 0 && $0.deltaY >= 0 })
        let dx = frames.reduce(0) { $0 + $1.deltaX }, dy = frames.reduce(0) { $0 + $1.deltaY }
        #expect(abs(dx / dy + 2) < 0.1)
    }

    @Test func slowLiftDoesNotGlide() {
        #expect(ScrollMomentum(velocityX: 20, velocityY: 30, frameRate: 120) == nil)
        #expect(ScrollMomentum(velocityX: 0, velocityY: 0, frameRate: 120) == nil)
    }

    /// The next scroll or a click stops the glide with its end; cancelling twice sends nothing more.
    @Test func cancelEndsTheGlideOnce() throws {
        var momentum = try #require(ScrollMomentum(velocityX: 0, velocityY: 2000, frameRate: 120))
        #expect(momentum.next()?.phase == .began)
        #expect(momentum.cancel() == ScrollMomentum.Frame(deltaX: 0, deltaY: 0, phase: .ended))
        #expect(momentum.cancel() == nil)
        #expect(momentum.next() == nil)
    }
}
