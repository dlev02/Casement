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
