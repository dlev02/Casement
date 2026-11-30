import Foundation
import Testing
import VantageCore
@testable import VantageClientLogic

/// Log In must never be offered to a Mac that is logged in: what one session heard from Casement
/// Host (it quit; it answered moments ago) holds for the next session and the next launch, ends by
/// itself, and any connection clears it.
@MainActor @Suite struct LogInAcrossSessionsTests {
    let defaults = UserDefaults(suiteName: "LogInAcrossSessionsTests-\(UUID().uuidString)")!
    let mac = UUID()

    private func carried(at now: Date) -> (seenAgo: Duration?, quit: Bool) {
        let entry = ConnectionHistory.entry(for: mac, defaults: defaults)
        return LogInOffer.carriedOver(lastReached: entry?.hostLastReached, goingAway: entry?.hostGoingAway, now: now)
    }

    private func offers(at now: Date) -> Bool {
        let earlier = carried(at: now)
        return !earlier.quit && LogInOffer.offers(hostSeenAgo: earlier.seenAgo)
    }

    @Test func aQuitHoldsForTheNextSessionUntilItRunsOutOrAConnectionClearsIt() {
        let left = Date()
        #expect(offers(at: left)) // never connected: offered as before
        ConnectionHistory.recordHostLeft(for: mac, goingAway: .quitting, at: left, defaults: defaults)
        #expect(!offers(at: left.addingTimeInterval(5)))
        #expect(!offers(at: left.addingTimeInterval(50 * 60)))
        // The Mac may have restarted to its login window since.
        #expect(offers(at: left.addingTimeInterval(61 * 60)))

        ConnectionHistory.recordHostLeft(for: mac, goingAway: .quitting, at: Date(), defaults: defaults)
        ConnectionHistory.recordConnection(for: mac, route: .tailscale, defaults: defaults)
        #expect(!carried(at: Date()).quit)
    }

    @Test func aHostThatSaidNothingKeepsTheNinetySecondRule() {
        let left = Date()
        ConnectionHistory.recordHostLeft(for: mac, goingAway: nil, at: left, defaults: defaults)
        #expect(!offers(at: left.addingTimeInterval(30)))
        #expect(offers(at: left.addingTimeInterval(95)))
        // A restart said so, but it is the clock that decides.
        ConnectionHistory.recordHostLeft(for: mac, goingAway: .restarting, at: left, defaults: defaults)
        #expect(!offers(at: left.addingTimeInterval(30)))
        #expect(offers(at: left.addingTimeInterval(95)))
    }
}
