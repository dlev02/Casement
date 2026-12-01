import Foundation
import Testing
import VantageCore
@testable import VantageClientLogic

/// The connecting card's steps as a connection goes: each one starts when the one before it ends,
/// an Unlock step only for a computer found locked, and a lock Casement won't unlock waits on the
/// person.
@Suite struct ConnectingStagesTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func statuses(_ stages: [ConnectingStages.Stage]) -> [ConnectingStages.StageID: ConnectingStages.Status] {
        Dictionary(uniqueKeysWithValues: stages.map { ($0.id, $0.status) })
    }

    @Test func eachStepStartsWhenTheOneBeforeItEnds() {
        var progress = ConnectProgress(started: start)
        var stages = ConnectingStages.make(progress: progress, isConnected: false, unlock: nil)
        #expect(stages.map(\.id) == [.reach, .secure, .screen])
        #expect(statuses(stages)[.reach] == .active(since: start))
        #expect(statuses(stages)[.secure] == .waiting)

        progress.reached = start.addingTimeInterval(0.125) // exact in binary, like every time here
        stages = ConnectingStages.make(progress: progress, isConnected: false, unlock: nil)
        #expect(statuses(stages)[.reach] == .done(seconds: 0.125))
        #expect(statuses(stages)[.secure] == .active(since: progress.reached!))
        #expect(statuses(stages)[.screen] == .waiting)

        progress.signedIn = start.addingTimeInterval(0.375)
        stages = ConnectingStages.make(progress: progress, isConnected: true, unlock: nil)
        #expect(statuses(stages)[.secure] == .done(seconds: 0.25))
        #expect(statuses(stages)[.screen] == .active(since: progress.signedIn!))

        // A computer found locked: the step goes in before the screen's, and what it waits on shows.
        let unlocking = progress.signedIn!.addingTimeInterval(0.1)
        stages = ConnectingStages.make(progress: progress, isConnected: true, unlock: .confirming(since: unlocking))
        #expect(stages.map(\.id) == [.reach, .secure, .unlock, .screen])
        #expect(statuses(stages)[.unlock] == .active(since: unlocking))
        #expect(statuses(ConnectingStages.make(progress: progress, isConnected: true, unlock: .needsYou))[.unlock] == .needsYou)
        #expect(statuses(ConnectingStages.make(progress: progress, isConnected: true, unlock: .done(seconds: 2.4)))[.unlock] == .done(seconds: 2.4))

        // A dropped connection starts over: no unlock step before signing in again.
        stages = ConnectingStages.make(progress: ConnectProgress(started: start), isConnected: false, unlock: .needsYou)
        #expect(stages.map(\.id) == [.reach, .secure, .screen])
    }

    @Test func timesStayShort() {
        #expect(ConnectingStages.formatted(0.06) == "0.0 s")
        #expect(ConnectingStages.formatted(2.47) == "2.4 s")
        #expect(ConnectingStages.formatted(12.9) == "12 s")
        #expect(ConnectingStages.formatted(65) == "1:05")
    }
}
