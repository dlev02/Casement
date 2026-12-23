import CoreGraphics
import Foundation
import Testing
import VantageCore
@testable import VantageClientLogic

@MainActor
struct PromptLoupeTests {
    private func makeDefaults() -> UserDefaults {
        let name = "vantage.tests.promptLoupe.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func autoZoomSettlesGracefullyAndReframes() async {
        let defaults = makeDefaults()
        let loupe = PromptLoupe(defaults: defaults, settleDelay: .milliseconds(20), graceDelay: .seconds(5))

        let first = PromptFocusSnapshot(displayID: 1, revision: 1, prompts: [
            PromptTarget(id: "p1", x: 0.35, y: 0.35, width: 0.25, height: 0.2, acceptsPassword: true)
        ])
        loupe.setSnapshot(first)
        #expect(!loupe.isZoomed) // waiting for settle

        #expect(await waitUntil { loupe.isZoomed })
        #expect(loupe.activePrompt?.id == "p1")

        // Prompt disappears: stays zoomed during grace window.
        loupe.setSnapshot(PromptFocusSnapshot(displayID: 1, revision: 2, prompts: []))
        await Task.yield()
        #expect(loupe.isZoomed)

        // Follow-up prompt arrives inside grace window: stays zoomed and reframes immediately.
        let second = PromptFocusSnapshot(displayID: 1, revision: 3, prompts: [
            PromptTarget(id: "p2", x: 0.1, y: 0.1, width: 0.25, height: 0.2, acceptsPassword: false)
        ])
        loupe.setSnapshot(second)
        #expect(loupe.isZoomed)
        #expect(loupe.activePrompt?.id == "p2")

        // Separate short grace window: once prompts stay gone past grace, zooms smoothly back out.
        let shortGrace = PromptLoupe(defaults: defaults, settleDelay: .milliseconds(10), graceDelay: .milliseconds(40))
        shortGrace.setSnapshot(first)
        #expect(await waitUntil { shortGrace.isZoomed })
        shortGrace.setSnapshot(PromptFocusSnapshot(displayID: 1, revision: 4, prompts: []))
        #expect(await waitUntil { !shortGrace.isZoomed })
    }

    @Test func dismissSuppressesRezoomForSamePromptOnly() async {
        let defaults = makeDefaults()
        let loupe = PromptLoupe(defaults: defaults, settleDelay: .milliseconds(20), graceDelay: .milliseconds(100))

        let p1 = PromptFocusSnapshot(displayID: 1, revision: 1, prompts: [
            PromptTarget(id: "p1", x: 0.3, y: 0.3, width: 0.2, height: 0.2, acceptsPassword: true)
        ])
        loupe.setSnapshot(p1)
        #expect(await waitUntil { loupe.isZoomed })

        loupe.dismiss()
        #expect(!loupe.isZoomed)
        #expect(loupe.dismissedPromptIDs.contains("p1"))

        // Re-sending same prompt does not pop back up.
        loupe.setSnapshot(p1)
        try? await Task.sleep(for: .milliseconds(60))
        #expect(!loupe.isZoomed)

        // New prompt zooms normally.
        let p2 = PromptFocusSnapshot(displayID: 1, revision: 2, prompts: [
            PromptTarget(id: "p2", x: 0.4, y: 0.4, width: 0.2, height: 0.2, acceptsPassword: true)
        ])
        loupe.setSnapshot(p2)
        #expect(await waitUntil { loupe.isZoomed })
        #expect(loupe.activePrompt?.id == "p2")
    }

    @Test func manualFocusCreatesZoomRect() {
        let defaults = makeDefaults()
        let loupe = PromptLoupe(defaults: defaults)
        loupe.beginManualFocus()
        #expect(loupe.isSelectingManualArea)

        loupe.applyManualFocus(at: CGPoint(x: 600, y: 400), displaySize: CGSize(width: 1200, height: 800), viewportSize: CGSize(width: 1200, height: 800))
        #expect(!loupe.isSelectingManualArea)
        #expect(loupe.isActive)
        #expect(loupe.isManualZoom)
        let rect = loupe.focusRect(displaySize: CGSize(width: 1200, height: 800), viewportSize: CGSize(width: 1200, height: 800))
        #expect(rect != nil)
    }

    @Test func promptTargetRevisionAdvancesSynchronouslyIncludingABATransition() {
        let session = ClientSession()
        var notifications = 0
        session.onPromptTargetChange = { notifications += 1 }

        let initial = session.promptTargetRevision
        let promptA = PromptFocusSnapshot(displayID: 1, revision: 1, prompts: [
            PromptTarget(id: "prompt-A", x: 0.3, y: 0.3, width: 0.2, height: 0.2, acceptsPassword: true)
        ])
        let promptAMoved = PromptFocusSnapshot(displayID: 1, revision: 2, prompts: [
            PromptTarget(id: "prompt-A", x: 0.32, y: 0.31, width: 0.2, height: 0.2, acceptsPassword: true)
        ])
        let promptB = PromptFocusSnapshot(displayID: 1, revision: 3, prompts: [
            PromptTarget(id: "prompt-B", x: 0.3, y: 0.3, width: 0.2, height: 0.2, acceptsPassword: true)
        ])
        let promptAAgain = PromptFocusSnapshot(displayID: 1, revision: 4, prompts: [
            PromptTarget(id: "prompt-A", x: 0.3, y: 0.3, width: 0.2, height: 0.2, acceptsPassword: true)
        ])
        let cleared = PromptFocusSnapshot(displayID: 1, revision: 5, prompts: [])

        // First prompt A advances revision and fires synchronous invalidation.
        #expect(session.recordPromptFocus(promptA))
        let revA = session.promptTargetRevision
        #expect(revA > initial)
        #expect(notifications == 1)

        // Same frontmost ID with moved bounds does not advance revision or spam cancellation.
        #expect(!session.recordPromptFocus(promptAMoved))
        #expect(session.promptTargetRevision == revA)
        #expect(notifications == 1)

        // Switching to B advances revision and fires callback immediately.
        #expect(session.recordPromptFocus(promptB))
        let revB = session.promptTargetRevision
        #expect(revB > revA)
        #expect(notifications == 2)

        // Returning A -> B -> A yields a strictly newer revision so prior A approval stays invalid.
        #expect(session.recordPromptFocus(promptAAgain))
        let revA2 = session.promptTargetRevision
        #expect(revA2 > revB)
        #expect(revA2 != revA)
        #expect(notifications == 3)

        // Clearing to nil also advances revision and cancels pending approvals.
        #expect(session.recordPromptFocus(cleared))
        let revCleared = session.promptTargetRevision
        #expect(revCleared > revA2)
        #expect(notifications == 4)
    }
}
