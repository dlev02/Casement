import CoreGraphics
import Foundation
import VantageCore

/// Fingers on the picture as real touches on a Mac (`HostCapabilities.touch`, Mac Touchscreen):
/// which finger has which contact id, which are still held back at the screen's edge, and the
/// touch events each change sends. Every event lists every finger the Mac has, each with its
/// phase; a lifted or cancelled one is listed once more with that phase and then forgotten.
///
/// A finger that lands in the strip at the top or bottom of the screen where iOS's own swipes
/// start (Home, Control Center) is held back `edgeHold`: iOS cancels a swipe it takes, and a
/// finger the Mac had already seen would land there as a tap. A held-back finger that lifts
/// before then is sent down and up at once (a quick tap iOS left alone); one that's cancelled
/// sends nothing.
nonisolated struct FingerTouches {
    typealias Key = ObjectIdentifier
    typealias Contact = (id: UInt8, phase: TouchPhase, point: CGPoint)

    static let edgeHold: Duration = .milliseconds(250)

    private struct Finger {
        var id: UInt8
        var point: CGPoint
        /// When a finger held back at the edge landed; nil once the Mac has it.
        var heldSince: ContinuousClock.Instant?
    }

    private var fingers: [Key: Finger] = [:]

    var isEmpty: Bool { fingers.isEmpty }
    func tracks(_ key: Key) -> Bool { fingers[key] != nil }
    /// Fingers still held back at the edge.
    var hasHeldFingers: Bool { fingers.values.contains { $0.heldSince != nil } }

    /// One UIKit touch callback's worth of changes; returns the events to send, in order (none
    /// when the Mac has nothing new, two when a held-back finger taps).
    mutating func update(began: [(key: Key, point: CGPoint, atSystemEdge: Bool)] = [], moved: [(key: Key, point: CGPoint)] = [],
                         ended: [(key: Key, point: CGPoint)] = [], cancelled: [Key] = [],
                         now: ContinuousClock.Instant = .now) -> [[Contact]] {
        var changed: [UInt8: TouchPhase] = [:]
        var lifting: [Key: TouchPhase] = [:]
        var tapped: [Key] = []
        for finger in began {
            guard fingers.count < TouchEvent.maxContacts, let id = lowestFreeID() else { continue }
            fingers[finger.key] = Finger(id: id, point: finger.point, heldSince: finger.atSystemEdge ? now : nil)
            if !finger.atSystemEdge { changed[id] = .down }
        }
        for finger in moved {
            guard var tracked = fingers[finger.key] else { continue }
            tracked.point = finger.point
            if let since = tracked.heldSince {
                if now - since >= Self.edgeHold {
                    tracked.heldSince = nil
                    changed[tracked.id] = .down
                }
            } else if changed[tracked.id] == nil {
                changed[tracked.id] = .move
            }
            fingers[finger.key] = tracked
        }
        for finger in ended {
            guard var tracked = fingers[finger.key] else { continue }
            tracked.point = finger.point
            if tracked.heldSince != nil {
                tracked.heldSince = nil
                changed[tracked.id] = .down
                tapped.append(finger.key)
            } else {
                lifting[finger.key] = .up
            }
            fingers[finger.key] = tracked
        }
        for key in cancelled {
            guard let tracked = fingers[key] else { continue }
            if tracked.heldSince != nil { fingers[key] = nil } else { lifting[key] = .cancel }
        }
        var events: [[Contact]] = []
        if !changed.isEmpty || !lifting.isEmpty {
            events.append(snapshot { key, finger in lifting[key] ?? changed[finger.id] ?? .move })
            for key in lifting.keys { fingers[key] = nil }
        }
        if !tapped.isEmpty {
            events.append(snapshot { key, _ in tapped.contains(key) ? .up : .move })
            for key in tapped { fingers[key] = nil }
        }
        return events
    }

    /// Fingers held back at the edge long enough to be the person's go to the Mac now.
    mutating func releaseHeld(now: ContinuousClock.Instant = .now) -> [[Contact]] {
        var changed = false
        for (key, finger) in fingers {
            guard let since = finger.heldSince, now - since >= Self.edgeHold else { continue }
            fingers[key]?.heldSince = nil
            changed = true
        }
        guard changed else { return [] }
        let alreadySent = sent
        return [snapshot { _, finger in alreadySent.contains(finger.id) ? .move : .down }]
    }

    /// Every finger the Mac has, cancelled (the view left the screen, something came in front,
    /// Mac Touchscreen went off).
    mutating func cancelAll() -> [[Contact]] {
        defer { fingers.removeAll() }
        guard fingers.values.contains(where: { $0.heldSince == nil }) else { return [] }
        return [snapshot { _, _ in .cancel }]
    }

    // MARK: Helpers

    /// Ids sent down already; `releaseHeld` uses it to tell the newly released apart.
    private var sent: Set<UInt8> = []

    private mutating func snapshot(_ phase: (Key, Finger) -> TouchPhase) -> [Contact] {
        let contacts = fingers.filter { $0.value.heldSince == nil }
            .map { key, finger in (id: finger.id, phase: phase(key, finger), point: finger.point) }
            .sorted { $0.id < $1.id }
        for contact in contacts {
            if contact.phase == .up || contact.phase == .cancel { sent.remove(contact.id) } else { sent.insert(contact.id) }
        }
        return contacts
    }

    private func lowestFreeID() -> UInt8? {
        let used = Set(fingers.values.map(\.id))
        return (0 ..< UInt8(TouchEvent.maxContacts)).first { !used.contains($0) }
    }
}

/// Arbitrates clean two-finger taps ahead of raw `FingerTouches` delivery when Mac Touchscreen is
/// enabled, so a two-finger tap sends a right-click at the midpoint without first emitting raw HID
/// contacts to the Mac.
///
/// Any disqualifier (movement past `maxExcursion` from either finger's initial touch point, a
/// third finger, a system-edge touch, or exceeding the timing windows) replays the buffered
/// sequence in exact original contact order into `FingerTouches`. OS cancellations drop unemitted
/// buffered touches instead of synthesizing a right-click (or sending a cancel that macOS 27.2
/// treats as a click).
nonisolated struct TwoFingerTapArbiter {
    typealias Key = FingerTouches.Key

    struct BeganFinger {
        let key: Key
        let point: CGPoint
        let atSystemEdge: Bool
    }

    struct RecordedStep {
        let began: [BeganFinger]
        let moved: [(key: Key, point: CGPoint)]
        let ended: [(key: Key, point: CGPoint)]
        let cancelled: [Key]
        let at: ContinuousClock.Instant
        let sampleTimeMicros: UInt64?

        init(began: [BeganFinger], moved: [(key: Key, point: CGPoint)], ended: [(key: Key, point: CGPoint)],
             cancelled: [Key], at: ContinuousClock.Instant, sampleTimeMicros: UInt64? = nil) {
            self.began = began
            self.moved = moved
            self.ended = ended
            self.cancelled = cancelled
            self.at = at
            self.sampleTimeMicros = sampleTimeMicros
        }
    }

    enum Decision {
        /// Not arbitrating; caller should send straight to `FingerTouches`.
        case passThrough
        /// Candidate contacts remain buffered; caller should call `flushIfExpired(now:)` after `flushAfter`.
        case buffered(flushAfter: Duration)
        /// Candidate was disqualified; caller must replay these steps in order into `FingerTouches`.
        case replay([RecordedStep])
        /// Clean two-finger tap finished; drop buffered raw contacts and right-click at this view point.
        case rightClick(CGPoint)
        /// Candidate was cancelled by the OS before any contact reached the Mac; emit nothing.
        case drop
    }

    static let secondFingerWindow: Duration = .milliseconds(65)
    static let maxTapDuration: Duration = .milliseconds(300)
    static let maxExcursion: CGFloat = 8

    private struct CandidateFinger {
        let key: Key
        let initialPoint: CGPoint
        var lifted = false
    }

    private enum State {
        case idle
        case oneFinger(startedAt: ContinuousClock.Instant, f1: CandidateFinger)
        case twoFingers(startedAt: ContinuousClock.Instant, f1: CandidateFinger, f2: CandidateFinger)
    }

    private var state: State = .idle
    private var buffer: [RecordedStep] = []

    var isBuffering: Bool {
        if case .idle = state { return false }
        return true
    }

    func tracks(_ key: Key) -> Bool {
        switch state {
        case .idle:
            return false
        case .oneFinger(_, let f1):
            return f1.key == key
        case .twoFingers(_, let f1, let f2):
            return f1.key == key || f2.key == key
        }
    }

    mutating func update(began: [BeganFinger] = [], moved: [(key: Key, point: CGPoint)] = [],
                         ended: [(key: Key, point: CGPoint)] = [], cancelled: [Key] = [],
                         hasActiveRawTouches: Bool = false,
                         sampleTimeMicros: UInt64? = nil,
                         now: ContinuousClock.Instant = .now) -> Decision {
        if case .idle = state {
            guard !hasActiveRawTouches,
                  cancelled.isEmpty, moved.isEmpty, ended.isEmpty,
                  !began.isEmpty, began.count <= 2,
                  began.allSatisfy({ !$0.atSystemEdge }) else {
                return .passThrough
            }
            let step = RecordedStep(began: began, moved: [], ended: [], cancelled: [], at: now, sampleTimeMicros: sampleTimeMicros)
            buffer = [step]
            if began.count == 1 {
                state = .oneFinger(startedAt: now, f1: CandidateFinger(key: began[0].key, initialPoint: began[0].point))
                return .buffered(flushAfter: Self.secondFingerWindow)
            } else {
                state = .twoFingers(startedAt: now,
                                    f1: CandidateFinger(key: began[0].key, initialPoint: began[0].point),
                                    f2: CandidateFinger(key: began[1].key, initialPoint: began[1].point))
                return .buffered(flushAfter: Self.maxTapDuration)
            }
        }

        buffer.append(RecordedStep(began: began, moved: moved, ended: ended, cancelled: cancelled, at: now, sampleTimeMicros: sampleTimeMicros))

        // Never synthesize a right-click from an OS-cancelled gesture. Because none of the buffered
        // touches have been emitted to the Mac yet, dropping them also avoids phantom clicks.
        if !cancelled.isEmpty {
            reset()
            return .drop
        }

        if began.contains(where: { $0.atSystemEdge }) {
            return replayAndReset()
        }

        switch state {
        case .idle:
            return .passThrough

        case .oneFinger(let startedAt, var f1):
            let elapsed = now - startedAt
            if !began.isEmpty {
                guard elapsed <= Self.secondFingerWindow, began.count == 1 else {
                    return replayAndReset()
                }
                var f2 = CandidateFinger(key: began[0].key, initialPoint: began[0].point)
                if !withinSlop(moved: moved, ended: ended, f1: f1, f2: f2) {
                    return replayAndReset()
                }
                applyEnded(ended, f1: &f1, f2: &f2)
                if f1.lifted && f2.lifted {
                    return finishTwoFingerTap(startedAt: startedAt, now: now, f1: f1, f2: f2)
                }
                if elapsed >= Self.maxTapDuration {
                    return replayAndReset()
                }
                state = .twoFingers(startedAt: startedAt, f1: f1, f2: f2)
                return .buffered(flushAfter: max(.zero, Self.maxTapDuration - elapsed))
            }

            if elapsed >= Self.secondFingerWindow {
                return replayAndReset()
            }
            if !withinSlop(moved: moved, ended: ended, f1: f1, f2: nil) {
                return replayAndReset()
            }
            if ended.contains(where: { $0.key == f1.key }) {
                // Single-finger tap finished cleanly; emit immediately with zero lag.
                return replayAndReset()
            }
            state = .oneFinger(startedAt: startedAt, f1: f1)
            return .buffered(flushAfter: max(.zero, Self.secondFingerWindow - elapsed))

        case .twoFingers(let startedAt, var f1, var f2):
            let elapsed = now - startedAt
            if !began.isEmpty {
                // Third finger disqualifies immediately.
                return replayAndReset()
            }
            if !withinSlop(moved: moved, ended: ended, f1: f1, f2: f2) {
                return replayAndReset()
            }
            applyEnded(ended, f1: &f1, f2: &f2)
            if f1.lifted && f2.lifted {
                return finishTwoFingerTap(startedAt: startedAt, now: now, f1: f1, f2: f2)
            }
            if elapsed >= Self.maxTapDuration {
                return replayAndReset()
            }
            state = .twoFingers(startedAt: startedAt, f1: f1, f2: f2)
            return .buffered(flushAfter: max(.zero, Self.maxTapDuration - elapsed))
        }
    }

    mutating func flushIfExpired(now: ContinuousClock.Instant = .now) -> Decision {
        switch state {
        case .idle:
            return .passThrough
        case .oneFinger(let startedAt, _):
            let elapsed = now - startedAt
            if elapsed >= Self.secondFingerWindow {
                return replayAndReset()
            }
            return .buffered(flushAfter: Self.secondFingerWindow - elapsed)
        case .twoFingers(let startedAt, _, _):
            let elapsed = now - startedAt
            if elapsed >= Self.maxTapDuration {
                return replayAndReset()
            }
            return .buffered(flushAfter: Self.maxTapDuration - elapsed)
        }
    }

    mutating func reset() {
        state = .idle
        buffer.removeAll()
    }

    private mutating func replayAndReset() -> Decision {
        let steps = buffer
        reset()
        return .replay(steps)
    }

    private mutating func finishTwoFingerTap(startedAt: ContinuousClock.Instant, now: ContinuousClock.Instant,
                                             f1: CandidateFinger, f2: CandidateFinger) -> Decision {
        guard now - startedAt <= Self.maxTapDuration else {
            return replayAndReset()
        }
        let midpoint = CGPoint(x: (f1.initialPoint.x + f2.initialPoint.x) / 2,
                               y: (f1.initialPoint.y + f2.initialPoint.y) / 2)
        reset()
        return .rightClick(midpoint)
    }

    private func withinSlop(moved: [(key: Key, point: CGPoint)], ended: [(key: Key, point: CGPoint)],
                            f1: CandidateFinger, f2: CandidateFinger?) -> Bool {
        for sample in moved {
            if sample.key == f1.key && hypot(sample.point.x - f1.initialPoint.x, sample.point.y - f1.initialPoint.y) > Self.maxExcursion {
                return false
            }
            if let f2, sample.key == f2.key && hypot(sample.point.x - f2.initialPoint.x, sample.point.y - f2.initialPoint.y) > Self.maxExcursion {
                return false
            }
        }
        for sample in ended {
            if sample.key == f1.key && hypot(sample.point.x - f1.initialPoint.x, sample.point.y - f1.initialPoint.y) > Self.maxExcursion {
                return false
            }
            if let f2, sample.key == f2.key && hypot(sample.point.x - f2.initialPoint.x, sample.point.y - f2.initialPoint.y) > Self.maxExcursion {
                return false
            }
        }
        return true
    }

    private func applyEnded(_ ended: [(key: Key, point: CGPoint)], f1: inout CandidateFinger, f2: inout CandidateFinger) {
        for sample in ended {
            if sample.key == f1.key { f1.lifted = true }
            if sample.key == f2.key { f2.lifted = true }
        }
    }
}
