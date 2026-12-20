import Foundation
import Testing
@testable import VantageHostDisplays

@Suite struct VirtualDisplayOwnershipTests {
    private final class Holder {}

    @Test func duplicateReleaseFromAlreadyReleasedHolderIsIgnored() {
        var ownership = VirtualDisplayOwnership()
        let first = Holder()
        let firstID = ObjectIdentifier(first)

        ownership.acquire(firstID)
        #expect(ownership.release(firstID, immediate: false) == .scheduleGrace(generation: 1))
        #expect(ownership.release(firstID, immediate: true) == .ignored)
        #expect(!ownership.immediateReleaseRequested)
        #expect(ownership.canRestoreNow)
    }

    @Test func repeatedAcquireFromExistingHolderPreservesImmediateIntent() {
        var ownership = VirtualDisplayOwnership()
        let a = Holder(), b = Holder()
        let aID = ObjectIdentifier(a), bID = ObjectIdentifier(b)

        ownership.acquire(aID)
        ownership.acquire(bID)
        let gen = ownership.generation

        #expect(ownership.release(aID, immediate: true) == .stillHeld)
        #expect(ownership.immediateReleaseRequested)
        #expect(!ownership.canRestoreNow)

        // Repeated retain/provision from existing holder B must not clear immediate intent.
        ownership.acquire(bID)
        #expect(ownership.generation == gen)
        #expect(ownership.immediateReleaseRequested)
        #expect(ownership.release(bID, immediate: false) == .releaseNow(generation: gen))
        #expect(ownership.canRestoreNow)
    }

    @Test func successorSessionResetsImmediateIntentAndBlocksStaleRemoval() {
        var ownership = VirtualDisplayOwnership()
        let a = Holder(), b = Holder()
        let aID = ObjectIdentifier(a), bID = ObjectIdentifier(b)

        ownership.acquire(aID)
        guard case .releaseNow(let staleGeneration) = ownership.release(aID, immediate: true) else {
            Issue.record("expected immediate release for generation 1")
            return
        }
        #expect(ownership.shouldRemove(forGeneration: staleGeneration))

        // Before the serialized removal runs, a brand-new successor session B acquires the display.
        ownership.acquire(bID)
        #expect(!ownership.shouldRemove(forGeneration: staleGeneration))
        #expect(!ownership.immediateReleaseRequested)
        #expect(!ownership.canRestoreNow)

        // When B later drops unexpectedly, it keeps its full reconnect grace window.
        #expect(ownership.release(bID, immediate: false) == .scheduleGrace(generation: ownership.generation))
    }

    @Test func handoffToNewHolderDuringActiveImmediateIntentResetsForSuccessor() {
        var ownership = VirtualDisplayOwnership()
        let a = Holder(), b = Holder(), c = Holder()
        let aID = ObjectIdentifier(a), bID = ObjectIdentifier(b), cID = ObjectIdentifier(c)

        ownership.acquire(aID)
        ownership.acquire(bID)
        #expect(ownership.release(aID, immediate: true) == .stillHeld)
        #expect(ownership.immediateReleaseRequested)

        // Brand-new successor C joins before B finishes releasing: starts a fresh generation.
        ownership.acquire(cID)
        #expect(!ownership.immediateReleaseRequested)
        #expect(ownership.release(bID, immediate: false) == .stillHeld)
        #expect(ownership.release(cID, immediate: false) == .scheduleGrace(generation: ownership.generation))
    }
}
