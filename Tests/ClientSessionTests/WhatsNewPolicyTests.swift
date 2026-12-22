import Foundation
import Testing
@testable import VantageClientLogic

/// When What's New shows by itself: once per release to someone who used Casement before, never to
/// someone new, and never over a launch a test set up.
@Suite struct WhatsNewPolicyTests {
    private func decide(_ current: String = "1.7", seen: String? = nil, used: Bool = true, enabled: Bool = true,
                        forced: Bool = false, suppressed: Bool = false) -> WhatsNewDecision {
        WhatsNewPolicy.evaluate(currentReleaseID: current, lastSeenReleaseID: seen, hasExistingUserData: used,
                                isAutoPresentEnabled: enabled, forcePresentation: forced, suppressAutoPresentation: suppressed)
    }

    @Test func showsOncePerReleaseAfterAnUpdate() {
        #expect(decide(seen: nil, used: true) == .present)
        #expect(decide(seen: "1.6") == .present)
        #expect(decide(seen: "1.6", used: false) == .present)
        #expect(decide(seen: "1.7") == .skip)
        #expect(decide(" 1.7\n", seen: "1.7") == .skip)
    }

    @Test func aNewInstallIsRecordedRatherThanShown() {
        #expect(decide(seen: nil, used: false) == .recordFreshInstall)
    }

    @Test func suppressionForcingAndAnEmptyReleaseWinInOrder() {
        #expect(decide(seen: "1.6", suppressed: true) == .skip)
        #expect(decide(seen: nil, used: false, suppressed: true) == .skip)
        #expect(decide(seen: "1.6", enabled: false) == .skip)
        #expect(decide(seen: "1.7", enabled: false, forced: true, suppressed: true) == .present)
        #expect(decide("  \n", forced: true) == .skip)
    }

    @Test func anyOtherDebugFlagCompetes() {
        #expect(!WhatsNewPolicy.hasCompetingLaunchArgument(in: ["/path/Casement", "-AppleLanguages", "(en)"]))
        #expect(!WhatsNewPolicy.hasCompetingLaunchArgument(in: ["Casement", "-VantageWhatsNew"]))
        #expect(WhatsNewPolicy.hasCompetingLaunchArgument(in: ["Casement", "-VantageWhatsNew", "-VantageSeedSamples", "1"]))
        #expect(WhatsNewPolicy.hasCompetingLaunchArgument(in: ["Casement", "-vantage.requireBiometrics", "NO"]))
    }

    @Test func onlySomethingThePersonDidCountsAsEarlierUse() {
        // What a first launch writes by itself, and the system's own keys.
        #expect(!WhatsNewPolicy.hasPriorPersistedPreference(in: []))
        #expect(!WhatsNewPolicy.hasPriorPersistedPreference(in: [
            "vantage.controlStripStandardVersion", "vantage.iCloudSync", "vantage.secretsFilledIn", "vantage.firstRun.welcomed",
            "vantage.firstRun.inSetup", "vantage.defaultsMigrated.directTouchV1", WhatsNewPolicy.lastSeenReleaseIDKey, "NSWindow Frame main", "AppleLanguages",
        ]))
        #expect(WhatsNewPolicy.hasPriorPersistedPreference(in: ["vantage.firstRun.welcomed", "vantage.savedDevices"]))
        #expect(WhatsNewPolicy.hasPriorPersistedPreference(in: ["vantage.appearance"]))
    }

    @Test func eachPlatformSeesOnlyItsOwnEntries() {
        let release = WhatsNewRelease(
            id: "t", version: "1", dateLabel: "", title: "", subtitle: "", sections: [
                WhatsNewSection(id: "new", kind: .new, entries: [
                    WhatsNewEntry(id: "everywhere", title: "", detail: "", symbolName: ""),
                    WhatsNewEntry(id: "phone", title: "", detail: "", symbolName: "", platforms: [.iOS]),
                    WhatsNewEntry(id: "phoneAndVision", title: "", detail: "", symbolName: "", platforms: [.iOS, .visionOS]),
                ]),
                WhatsNewSection(id: "fixed", kind: .fixed, entries: [
                    WhatsNewEntry(id: "mac", title: "", detail: "", symbolName: "", platforms: [.macOS]),
                ]),
            ])
        func shown(_ platform: WhatsNewPlatforms) -> [String: [String]] {
            Dictionary(uniqueKeysWithValues: release.visibleSections(for: platform).map { ($0.id, $0.entries.map(\.id)) })
        }
        #expect(shown(.iOS) == ["new": ["everywhere", "phone", "phoneAndVision"]])
        #expect(shown(.visionOS) == ["new": ["everywhere", "phoneAndVision"]])
        #expect(shown(.macOS) == ["new": ["everywhere"], "fixed": ["mac"]])
    }
}
