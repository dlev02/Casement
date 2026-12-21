import CoreGraphics
import Darwin
import Foundation
import VantageCore

/// Maps client-reported `TouchTiming` (monotonic microseconds + send age) into strictly monotonic
/// `mach_absolute_time()` timestamps on the host.
///
/// Backdating is capped at 250 ms behind `now`. Samples within the same gesture or burst project
/// forward from the previous sample's host timestamp using the client's exact delta so replayed
/// bursts preserve their original spacing and scroll velocity. Re-anchors after an idle gap over
/// 500 ms, a backwards client clock, or drift exceeding 50 ms behind `now - age`.
nonisolated struct TouchTimestampMapper: Sendable {
    static let maxBackdateMicros: UInt64 = 250_000
    static let idleResetMicros: UInt64 = 500_000
    static let driftReanchorMicros: UInt64 = 50_000

    private let numer: UInt64
    private let denom: UInt64
    private var lastClientMicros: UInt64?
    private var lastHostMach: UInt64?
    private var lastSubmittedMach: UInt64?

    init(numer: UInt32? = nil, denom: UInt32? = nil) {
        if let numer, let denom, numer > 0, denom > 0 {
            self.numer = UInt64(numer)
            self.denom = UInt64(denom)
        } else {
            var info = mach_timebase_info_data_t()
            mach_timebase_info(&info)
            self.numer = max(1, UInt64(info.numer))
            self.denom = max(1, UInt64(info.denom))
        }
    }

    mutating func map(timing: TouchTiming?, now: UInt64) -> UInt64 {
        guard let timing else {
            lastClientMicros = nil
            lastHostMach = nil
            let result: UInt64
            if let last = lastSubmittedMach, now <= last {
                result = last &+ 1
            } else {
                result = now
            }
            lastSubmittedMach = result
            return result
        }

        let clampedAgeMicros = min(UInt64(timing.sampleAgeMicros), Self.maxBackdateMicros)
        let ageTicks = microsToTicks(clampedAgeMicros)
        let maxBackdateTicks = microsToTicks(Self.maxBackdateMicros)
        let anchored = now > ageTicks ? (now - ageTicks) : 0
        let floorMach = now > maxBackdateTicks ? (now - maxBackdateTicks) : 0

        let candidate: UInt64
        if let prevClient = lastClientMicros,
           let prevHost = lastHostMach,
           timing.sampleTimeMicros > prevClient,
           timing.sampleTimeMicros - prevClient <= Self.idleResetMicros {
            let deltaTicks = microsToTicks(timing.sampleTimeMicros - prevClient)
            var projected = prevHost &+ deltaTicks
            if projected < prevHost { projected = now } // overflow guard
            if projected < floorMach { projected = floorMach }
            if projected > now { projected = now }
            if anchored > projected && ticksToMicros(anchored - projected) > Self.driftReanchorMicros {
                projected = anchored
            }
            candidate = projected
        } else {
            candidate = anchored
        }

        let finalMach: UInt64
        if let last = lastSubmittedMach, candidate <= last {
            finalMach = last &+ 1
        } else {
            finalMach = candidate
        }

        lastClientMicros = timing.sampleTimeMicros
        lastHostMach = finalMach
        lastSubmittedMach = finalMach
        return finalMach
    }

    /// Timestamp for a follow-up split report emitted immediately after a terminal-lift report.
    mutating func nextFollowUpTimestamp(fallbackNow: UInt64) -> UInt64 {
        let next = (lastSubmittedMach ?? fallbackNow) &+ 1
        lastSubmittedMach = next
        return next
    }

    private func microsToTicks(_ micros: UInt64) -> UInt64 {
        let nanosProduct = micros.multipliedFullWidth(by: 1_000)
        // Compute (nanos * denom) / numer using safe 128-bit arithmetic.
        let lowProduct = nanosProduct.low.multipliedFullWidth(by: denom)
        let highPart = nanosProduct.high &* denom &+ lowProduct.high
        if highPart >= numer { return .max }
        let (quotient, _) = numer.dividingFullWidth((high: highPart, low: lowProduct.low))
        return quotient
    }

    private func ticksToMicros(_ ticks: UInt64) -> UInt64 {
        let product = ticks.multipliedFullWidth(by: numer)
        let divisor = denom.multipliedFullWidth(by: 1_000)
        let d = divisor.high == 0 ? divisor.low : .max
        if product.high >= d { return .max }
        let (quotient, _) = d.dividingFullWidth(product)
        return quotient
    }
}

/// Pure report planner for `VirtualTouchscreen`.
///
/// Enforces:
/// - Contact ID deduplication per event (masked to `0...15`).
/// - Unknown-ID `.move`, `.up`, and `.cancel` entries are ignored (no phantom contact down).
/// - Terminal lifts (explicit `.up`/`.cancel` plus implicitly missing held contacts) are never
///   dropped when truncating to `maxContacts`: if combined contacts exceed `maxContacts`, lifts
///   plus currently held contacts are emitted first, followed by a second report carrying the
///   remaining active/new contacts.
/// - State transitions are committed explicitly per report only after the HID send succeeds.
nonisolated struct TouchReportPlanner: Sendable {
    struct PlannedContact: Sendable, Equatable {
        let id: UInt8
        let point: CGPoint
        let touching: Bool
        let confident: Bool
    }

    struct PlannedReport: Sendable, Equatable {
        let contacts: [PlannedContact]
        let removedIDs: [UInt8]
        let upserted: [UInt8: CGPoint]
    }

    let maxContacts: Int

    init(maxContacts: Int = 5) {
        self.maxContacts = max(1, maxContacts)
    }

    func plan(event: TouchEvent, down: [UInt8: CGPoint]) -> [PlannedReport] {
        var seenIDs: Set<UInt8> = []
        var lifts: [PlannedContact] = []
        var liftedIDs: Set<UInt8> = []
        var heldMoves: [PlannedContact] = []
        var newDowns: [PlannedContact] = []
        var nextDownCount = down.count

        for contact in event.contacts {
            let id = contact.id & 0x0F
            guard seenIDs.insert(id).inserted else { continue }
            let point = CGPoint(x: Double(contact.x), y: Double(contact.y))
            switch contact.phase {
            case .down:
                if down[id] != nil {
                    heldMoves.append(PlannedContact(id: id, point: point, touching: true, confident: true))
                } else {
                    newDowns.append(PlannedContact(id: id, point: point, touching: true, confident: true))
                }
            case .move:
                // Never fabricate a phantom contact-down for an unknown ID.
                guard down[id] != nil else { continue }
                heldMoves.append(PlannedContact(id: id, point: point, touching: true, confident: true))
            case .up, .cancel:
                guard down[id] != nil else { continue }
                liftedIDs.insert(id)
                lifts.append(PlannedContact(id: id, point: point, touching: false, confident: contact.phase == .up))
            }
        }

        // Any currently held contact omitted from this event is implicitly lifted as cancelled.
        for (id, point) in down.sorted(by: { $0.key < $1.key }) where !seenIDs.contains(id) {
            liftedIDs.insert(id)
            lifts.append(PlannedContact(id: id, point: point, touching: false, confident: false))
        }

        nextDownCount -= liftedIDs.count
        var acceptedNewDowns: [PlannedContact] = []
        for contact in newDowns {
            guard nextDownCount < maxContacts else { continue }
            acceptedNewDowns.append(contact)
            nextDownCount += 1
        }

        let active = heldMoves + acceptedNewDowns
        guard !lifts.isEmpty || !active.isEmpty else { return [] }

        if lifts.count + active.count <= maxContacts {
            let upserted = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0.point) })
            return [PlannedReport(contacts: lifts + active, removedIDs: Array(liftedIDs), upserted: upserted)]
        }

        // Combined list exceeds maxContacts: emit ALL terminal lifts first (plus held moves that
        // fit), then emit all active/new contacts in a follow-up report.
        var firstContacts = Array(lifts.prefix(maxContacts))
        let remainingSlots = max(0, maxContacts - firstContacts.count)
        let firstHeld = Array(heldMoves.prefix(remainingSlots))
        firstContacts.append(contentsOf: firstHeld)
        let firstUpserted = Dictionary(uniqueKeysWithValues: firstHeld.map { ($0.id, $0.point) })

        var reports = [PlannedReport(contacts: firstContacts, removedIDs: Array(liftedIDs), upserted: firstUpserted)]

        let secondContacts = Array(active.prefix(maxContacts))
        if !secondContacts.isEmpty {
            let secondUpserted = Dictionary(uniqueKeysWithValues: secondContacts.map { ($0.id, $0.point) })
            reports.append(PlannedReport(contacts: secondContacts, removedIDs: [], upserted: secondUpserted))
        }
        return reports
    }
}
