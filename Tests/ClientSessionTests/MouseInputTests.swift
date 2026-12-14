import CoreGraphics
import Foundation
import Testing
import VantageCore
@testable import VantageClientLogic

/// A mouse read through GameController (the picture on another display, or Trackpad & Keyboard)
/// and Scrolling Speed. Neither can be felt in the simulator, so the arithmetic is checked here.
@MainActor
@Suite struct MouseInputTests {
    private final class Sent {
        var messages: [Message] = []
        var pointers: [PointerEvent] { messages.compactMap { if case .pointerEvent(let e) = $0 { e } else { nil } } }
        var stylus: [StylusEvent] { messages.compactMap { if case .stylusEvent(let e) = $0 { e } else { nil } } }
        var scrolls: [ScrollEvent] { messages.compactMap { if case .scrollEvent(let e) = $0 { e } else { nil } } }
        var keys: [KeyEvent] { messages.compactMap { if case .keyEvent(let e) = $0 { e } else { nil } } }
    }

    private func controller(relativeOnly: Bool) -> (InputController, Sent) {
        let input = InputController()
        let sent = Sent()
        input.send = { sent.messages.append($0) }
        input.relativeOnly = relativeOnly
        input.trackpadSensitivity = 1
        input.displayPointSize = CGSize(width: 1000, height: 800)
        return (input, sent)
    }

    /// GameController counts up as positive; the wire counts down.
    @Test func gameControllerYIsTurnedToTheScreens() {
        #expect(InputController.screenDelta(gameControllerX: 3, y: 2) == CGSize(width: 3, height: -2))
    }

    /// Without a picture the host moves its own pointer by the accelerated delta: slow moves at
    /// the sensitivity, a fast one up to four times it.
    @Test func withoutAPictureMovesGoOutAsDeltas() throws {
        let (input, sent) = controller(relativeOnly: true)
        input.mouseMoved(by: CGSize(width: 1, height: 0))
        input.mouseMoved(by: CGSize(width: 0, height: -40))
        let slow = try #require(sent.pointers.first), fast = try #require(sent.pointers.last)
        #expect(slow.action == .moveBy && slow.x == 1 && slow.y == 0)
        #expect(fast.action == .moveBy && fast.y == -160)
    }

    /// With a picture this device keeps the pointer and sends where it is, held to the display.
    @Test func withAPictureThePointerIsTrackedAndHeldToTheDisplay() throws {
        let (input, sent) = controller(relativeOnly: false)
        let start = input.cursorPoint
        input.mouseMoved(by: CGSize(width: 1, height: 0))
        let first = try #require(sent.pointers.last)
        #expect(first.action == .move && Double(first.x) == start.x + 1 && Double(first.y) == start.y)
        input.mouseMoved(by: CGSize(width: 5000, height: -5000))
        let edge = try #require(sent.pointers.last)
        #expect(edge.x == 999 && edge.y == 0)
        input.mouseButton(.left, isDown: true)
        input.mouseButton(.left, isDown: false)
        #expect(sent.pointers.suffix(2).map(\.action) == [.down, .up])
        #expect(sent.pointers.suffix(2).allSatisfy { $0.x == 999 && $0.y == 0 })
    }

    /// A middle button Settings gave a shortcut taps the shortcut once and sends no click.
    @Test func remappedButtonsSendTheirShortcut() {
        let (input, sent) = controller(relativeOnly: true)
        input.mouseButtonActions = [.middle: .missionControl]
        input.mouseButton(.middle, isDown: true)
        input.mouseButton(.middle, isDown: false)
        #expect(sent.pointers.isEmpty)
        #expect(sent.keys.map(\.isDown) == [true, false])
        input.mouseButton(.right, isDown: true)
        #expect(sent.pointers.last?.button == .right)
    }

    /// Wheel notches are lines, turned around when Natural Scrolling is off.
    @Test func wheelNotchesAreLines() throws {
        let (input, sent) = controller(relativeOnly: true)
        input.naturalScroll = false
        input.mouseScrolled(by: CGSize(width: 0, height: 1))
        let line = try #require(sent.scrolls.last)
        #expect(!line.isContinuous && line.deltaY == -1)
    }

    /// Scrolling Speed multiplies distance and the flick's speed; whole lines and pixels carry
    /// their fraction to the next event, so half speed scrolls every other notch instead of none.
    @Test func scrollingSpeedScalesAndCarries() {
        let (input, sent) = controller(relativeOnly: false)
        input.preferences.scrollSpeed = 0.5
        for _ in 0..<4 { input.scroll(deltaX: 0, deltaY: 1, phase: .none, continuous: false) }
        #expect(sent.scrolls.map(\.deltaY) == [1, 1])
        sent.messages.removeAll()
        input.preferences.scrollSpeed = 2
        input.scroll(deltaX: 0, deltaY: 0, phase: .began, continuous: true)
        input.scroll(deltaX: 3, deltaY: -5, phase: .changed, continuous: true)
        input.scroll(deltaX: 0, deltaY: 0, phase: .ended, momentum: .began, continuous: true, velocity: CGSize(width: 10, height: 20))
        #expect(sent.scrolls.map(\.deltaX) == [0, 6, 0])
        #expect(sent.scrolls.map(\.deltaY) == [0, -10, 0])
        #expect(sent.scrolls.last?.velocityY == 40)
        // The standard speed passes fractions through untouched, as before the setting.
        sent.messages.removeAll()
        input.preferences.scrollSpeed = 1
        input.scroll(deltaX: 0, deltaY: 0.3, phase: .none, continuous: false)
        #expect(sent.scrolls.map(\.deltaY) == [0.3])
    }

    @Test func scrollingSpeedSliderCentresOnTheStandardSpeed() {
        #expect(ScrollSpeed.sliderValue(for: 1) == 0)
        #expect(ScrollSpeed.speed(forSliderValue: 0.03) == 1)
        #expect(ScrollSpeed.speed(forSliderValue: 1) == 2)
        #expect(ScrollSpeed.speed(forSliderValue: -5) == 0.5)
    }

    /// One-Finger Scroll in Direct Touch defaults on and reads live from UserDefaults.
    @Test func directTouchOneFingerScrollDefaultsOn() throws {
        #expect(PointerPreferences().directTouchOneFingerScroll)
        let suite = "vantage.tests.pointer.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(PointerPreferences.read(from: defaults).directTouchOneFingerScroll)
        defaults.set(false, forKey: PointerPreferences.directTouchOneFingerScrollKey)
        #expect(!PointerPreferences.read(from: defaults).directTouchOneFingerScroll)
    }

    /// Continuous touch scrolls (one-finger Direct Touch and two-finger scroll) turn UIKit's
    /// +y-down translation into the wire sign both hosts expect: both hosts negate continuous
    /// deltas, so swiping a finger up (`height < 0`) with Natural Scrolling on sends positive
    /// `deltaY` (which posts negative wheel pixels, moving content up to reveal items below).
    @Test func continuousTouchScrollDirectionMatchesBothHosts() throws {
        let (input, sent) = controller(relativeOnly: false)
        input.viewSize = CGSize(width: 1000, height: 800)
        input.naturalScroll = true
        input.moveAbsolute(viewPoint: CGPoint(x: 300, y: 400), action: .move)
        input.touchScroll(translation: CGSize(width: -12, height: -24), phase: .began)
        input.touchScroll(translation: CGSize(width: 0, height: -18), phase: .changed)
        input.touchScroll(translation: .zero, velocity: CGSize(width: -100, height: -600), phase: .ended, momentum: .began)
        #expect(sent.pointers.map(\.action) == [.move])
        #expect(sent.scrolls.map(\.phase) == [.began, .changed, .ended])
        #expect(sent.scrolls.allSatisfy { $0.isContinuous && $0.x == 300 && $0.y == 400 })
        #expect(sent.scrolls[0].deltaX == 12 && sent.scrolls[0].deltaY == 24)
        #expect(sent.scrolls[1].deltaX == 0 && sent.scrolls[1].deltaY == 18)
        #expect(sent.scrolls[2].momentum == .began && sent.scrolls[2].velocityX == 100 && sent.scrolls[2].velocityY == 600)

        sent.messages.removeAll()
        input.naturalScroll = false
        input.touchScroll(translation: CGSize(width: -12, height: -24), phase: .began)
        input.touchScroll(translation: .zero, velocity: CGSize(width: -100, height: -600), phase: .ended, momentum: .began)
        let began = try #require(sent.scrolls.first), ended = try #require(sent.scrolls.last)
        #expect(began.deltaX == -12 && began.deltaY == -24)
        #expect(ended.velocityX == -100 && ended.velocityY == -600)
    }

    /// A one-finger Direct Touch swipe moves the content with the finger even with Natural
    /// Scrolling off (that setting is for trackpads and wheels); a two-finger scroll still follows it.
    @Test func oneFingerDirectTouchScrollFollowsTheFinger() throws {
        let (input, sent) = controller(relativeOnly: false)
        input.naturalScroll = false
        input.touchScroll(translation: CGSize(width: 0, height: -24), phase: .began, directManipulation: true)
        input.touchScroll(translation: .zero, velocity: CGSize(width: 0, height: -600), phase: .ended, momentum: .began, directManipulation: true)
        #expect(sent.scrolls.first?.deltaY == 24 && sent.scrolls.last?.velocityY == 600)

        sent.messages.removeAll()
        input.touchScroll(translation: CGSize(width: 0, height: -24), phase: .began)
        #expect(sent.scrolls.first?.deltaY == -24)
    }

    /// On the on-screen trackpad a slow, careful move goes at exactly the sensitivity and a quick
    /// swipe at up to 2.6 times it.
    @Test func trackpadMovesAccelerateSmoothly() throws {
        let (input, sent) = controller(relativeOnly: false)
        let start = input.cursorPoint
        input.moveRelative(translation: CGSize(width: 2, height: 0))
        let slow = try #require(sent.pointers.last)
        #expect(Double(slow.x) == start.x + 2 && Double(slow.y) == start.y)
        input.moveRelative(translation: CGSize(width: 0, height: 10))
        let medium = try #require(sent.pointers.last)
        #expect(abs(Double(medium.y) - (start.y + 16.4)) < 0.001)
        input.moveRelative(translation: CGSize(width: 0, height: 40))
        let fast = try #require(sent.pointers.last)
        #expect(abs(Double(fast.y) - (start.y + 16.4 + 104)) < 0.001)
        #expect(InputController.trackpadGain(sensitivity: 1.8, step: 1) == 1.8)
    }

    /// Pen-down Apple Pencil motion never coalesces so drawing strokes keep every sample, while
    /// Pencil hover still respects `moveCoalescingInterval`.
    @Test func stylusMoveNeverCoalescesWhileHoverDoes() {
        let (input, sent) = controller(relativeOnly: false)
        input.viewSize = CGSize(width: 1000, height: 800)
        input.moveCoalescingInterval = .milliseconds(50)

        for i in 1...5 {
            input.stylus(viewPoint: CGPoint(x: Double(i * 10), y: 100), phase: .hover, pressure: 0, altitude: 1, azimuth: 0)
        }
        #expect(sent.stylus.count == 1, "hover samples within the coalescing window are coalesced")

        sent.messages.removeAll()
        input.stylus(viewPoint: CGPoint(x: 50, y: 100), phase: .down, pressure: 0.5, altitude: 1, azimuth: 0)
        for i in 1...5 {
            input.stylus(viewPoint: CGPoint(x: Double(50 + i * 2), y: 100), phase: .move, pressure: 0.5, altitude: 1, azimuth: 0)
        }
        input.stylus(viewPoint: CGPoint(x: 60, y: 100), phase: .up, pressure: 0, altitude: 1, azimuth: 0)
        let moves = sent.stylus.filter { $0.phase == .move }
        #expect(moves.count == 5, "pen-down moves are never coalesced")
    }
}
