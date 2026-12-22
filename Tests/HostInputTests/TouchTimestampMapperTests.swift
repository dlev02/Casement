import CoreGraphics
import Foundation
import Testing
@testable import VantageHostInput
import VantageCore

@Suite struct TouchTimestampMapperTests {
    private func makeMapper() -> TouchTimestampMapper {
        TouchTimestampMapper(numer: 1, denom: 1)
    }

    @Test func burstReplayPreservesExact15MsSpacing() {
        var mapper = makeMapper()
        let ms: UInt64 = 1_000_000
        let hostNow: UInt64 = 5_000 * ms

        let t0 = mapper.map(timing: TouchTiming(sampleTimeMicros: 1_000_000, sampleAgeMicros: 45_000), now: hostNow)
        let t1 = mapper.map(timing: TouchTiming(sampleTimeMicros: 1_015_000, sampleAgeMicros: 30_000), now: hostNow + 200_000)
        let t2 = mapper.map(timing: TouchTiming(sampleTimeMicros: 1_030_000, sampleAgeMicros: 15_000), now: hostNow + 400_000)

        #expect(t0 == 4_955 * ms)
        #expect(t1 - t0 == 15 * ms)
        #expect(t2 - t1 == 15 * ms)
    }

    @Test func backdatingAgeClampsTo250Ms() {
        var mapper = makeMapper()
        let ms: UInt64 = 1_000_000
        let hostNow: UInt64 = 2_000 * ms

        let clamped = mapper.map(timing: TouchTiming(sampleTimeMicros: 500_000, sampleAgeMicros: 480_000), now: hostNow)
        #expect(clamped == hostNow - 250 * ms)
    }

    @Test func enforcesStrictMonotonicityAndReanchorsAfterIdleOrDrift() {
        var mapper = makeMapper()
        let ms: UInt64 = 1_000_000
        let base: UInt64 = 10_000 * ms

        let t0 = mapper.map(timing: TouchTiming(sampleTimeMicros: 1_000_000, sampleAgeMicros: 10_000), now: base)
        let t1 = mapper.map(timing: TouchTiming(sampleTimeMicros: 1_000_000, sampleAgeMicros: 10_000), now: base)
        #expect(t1 == t0 + 1)

        let t2 = mapper.map(timing: TouchTiming(sampleTimeMicros: 900_000, sampleAgeMicros: 5_000), now: base + 20 * ms)
        #expect(t2 == base + 15 * ms)
        #expect(t2 > t1)

        let t3 = mapper.map(timing: TouchTiming(sampleTimeMicros: 2_000_000, sampleAgeMicros: 5_000), now: base + 2_000 * ms)
        #expect(t3 == base + 1_995 * ms)

        let t4 = mapper.map(timing: TouchTiming(sampleTimeMicros: 2_010_000, sampleAgeMicros: 5_000), now: base + 2_120 * ms)
        #expect(t4 == base + 2_115 * ms)
    }

    @Test func plannerDeduplicatesIgnoresUnknownMovesAndEmitsLiftsFirst() {
        let planner = TouchReportPlanner(maxContacts: 5)

        let unknownMove = TouchEvent(contacts: [TouchContact(id: 3, phase: .move, x: 50, y: 50)])
        #expect(planner.plan(event: unknownMove, down: [:]).isEmpty)

        let dedup = TouchEvent(contacts: [
            TouchContact(id: 1, phase: .down, x: 10, y: 20),
            TouchContact(id: 17, phase: .down, x: 99, y: 99),
        ])
        let dedupReports = planner.plan(event: dedup, down: [:])
        #expect(dedupReports.count == 1)
        #expect(dedupReports[0].contacts.count == 1)
        #expect(dedupReports[0].contacts[0].point == CGPoint(x: 10, y: 20))

        let existing: [UInt8: CGPoint] = [
            0: CGPoint(x: 0, y: 0),
            1: CGPoint(x: 10, y: 0),
            2: CGPoint(x: 20, y: 0),
            3: CGPoint(x: 30, y: 0),
            4: CGPoint(x: 40, y: 0),
        ]
        let combined = TouchEvent(contacts: [
            TouchContact(id: 0, phase: .up, x: 0, y: 0),
            TouchContact(id: 1, phase: .cancel, x: 10, y: 0),
            TouchContact(id: 2, phase: .move, x: 25, y: 0),
            TouchContact(id: 3, phase: .move, x: 35, y: 0),
            TouchContact(id: 4, phase: .move, x: 45, y: 0),
            TouchContact(id: 5, phase: .down, x: 50, y: 0),
            TouchContact(id: 6, phase: .down, x: 60, y: 0),
        ])
        let split = planner.plan(event: combined, down: existing)
        #expect(split.count == 2)
        #expect(split[0].contacts.count == 5)
        #expect(split[0].contacts[0].id == 0 && !split[0].contacts[0].touching && split[0].contacts[0].confident)
        #expect(split[0].contacts[1].id == 1 && !split[0].contacts[1].touching && !split[0].contacts[1].confident)
        #expect(Set(split[0].removedIDs) == Set([0, 1]))
        #expect(split[1].contacts.count == 5)
        #expect(Set(split[1].contacts.map(\.id)) == Set([2, 3, 4, 5, 6]))
        #expect(split[1].contacts.allSatisfy { $0.touching })
    }
}
