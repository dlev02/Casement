import CoreGraphics
import Foundation
import Testing
@testable import VantageClientLogic

@Suite struct DictationPressTrackerTests {
    @Test func swipeTracesEmitNoEventsAndNeverInterruptLiveMic() {
        let start = ContinuousClock.now

        // Trace 1: [0.0, 13.0] lift 20.0
        var t1 = DictationPressTracker()
        var events1: [DictationPress] = []
        events1 += t1.changed(location: CGPoint(x: 0, y: 0), translation: .zero, at: start, tapAllowed: true)
        events1 += t1.changed(location: CGPoint(x: 13, y: 0), translation: CGSize(width: 13, height: 0), at: start + .milliseconds(40), tapAllowed: true)
        events1 += t1.ended(location: CGPoint(x: 20, y: 0), translation: CGSize(width: 20, height: 0), at: start + .milliseconds(80), tapAllowed: true)
        #expect(events1.isEmpty)

        // Trace 2: [0.0, 12.0] lift 20.0
        var t2 = DictationPressTracker()
        var events2: [DictationPress] = []
        events2 += t2.changed(location: CGPoint(x: 0, y: 0), translation: .zero, at: start, tapAllowed: true)
        events2 += t2.changed(location: CGPoint(x: 12, y: 0), translation: CGSize(width: 12, height: 0), at: start + .milliseconds(40), tapAllowed: true)
        events2 += t2.ended(location: CGPoint(x: 20, y: 0), translation: CGSize(width: 20, height: 0), at: start + .milliseconds(80), tapAllowed: true)
        #expect(events2.isEmpty)

        // Trace 3: [16.0] lift 20.0 (first callback already past cancel distance)
        var t3 = DictationPressTracker()
        var events3: [DictationPress] = []
        events3 += t3.changed(location: CGPoint(x: 116, y: 100), translation: CGSize(width: 16, height: 0), at: start, tapAllowed: true)
        events3 += t3.ended(location: CGPoint(x: 120, y: 100), translation: CGSize(width: 20, height: 0), at: start + .milliseconds(50), tapAllowed: true)
        #expect(events3.isEmpty)
    }

    @Test func cleanTapTogglesAndHoldEmitsBeganThenEndedHeld() {
        let start = ContinuousClock.now

        var tap = DictationPressTracker()
        var tapEvents: [DictationPress] = []
        tapEvents += tap.changed(location: CGPoint(x: 100, y: 100), translation: .zero, at: start, tapAllowed: true)
        tapEvents += tap.ended(location: CGPoint(x: 103, y: 102), translation: CGSize(width: 3, height: 2), at: start + .milliseconds(90), tapAllowed: true)
        #expect(tapEvents == [.toggle])

        var hold = DictationPressTracker()
        var holdEvents: [DictationPress] = []
        holdEvents += hold.changed(location: CGPoint(x: 100, y: 100), translation: .zero, at: start, tapAllowed: true)
        #expect(holdEvents.isEmpty)
        holdEvents += hold.holdTimerFired(at: start + .milliseconds(300), tapAllowed: true)
        #expect(holdEvents == [.began])
        holdEvents += hold.ended(location: CGPoint(x: 101, y: 100), translation: CGSize(width: 1, height: 0), at: start + .milliseconds(750), tapAllowed: true)
        #expect(holdEvents == [.began, .ended(held: true)])
    }

    @Test func stripDragAndInterruptionBehaveCleanly() {
        let start = ContinuousClock.now

        var dragged = DictationPressTracker()
        var dragEvents: [DictationPress] = []
        dragEvents += dragged.changed(location: CGPoint(x: 50, y: 50), translation: .zero, at: start, tapAllowed: false)
        dragEvents += dragged.holdTimerFired(at: start + .milliseconds(350), tapAllowed: false)
        dragEvents += dragged.ended(location: CGPoint(x: 50, y: 50), translation: .zero, at: start + .milliseconds(400), tapAllowed: false)
        #expect(dragEvents.isEmpty)

        var preHoldInterrupt = DictationPressTracker()
        _ = preHoldInterrupt.changed(location: CGPoint(x: 50, y: 50), translation: .zero, at: start, tapAllowed: true)
        #expect(preHoldInterrupt.interrupted().isEmpty)

        var activeHoldInterrupt = DictationPressTracker()
        _ = activeHoldInterrupt.changed(location: CGPoint(x: 50, y: 50), translation: .zero, at: start, tapAllowed: true)
        #expect(activeHoldInterrupt.holdTimerFired(at: start + .milliseconds(300), tapAllowed: true) == [.began])
        #expect(activeHoldInterrupt.interrupted() == [.cancelled])
    }
}
