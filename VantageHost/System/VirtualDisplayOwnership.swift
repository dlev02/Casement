import Foundation

/// Pure generation-scoped ownership state for the Mac's virtual display.
///
/// Tracks which active sessions hold the virtual display and whether any holder in the current
/// ownership generation asked for immediate teardown on disconnect.
/// - Duplicate releases from already-released holders are ignored so a late duplicate release
///   can never strip reconnect grace from an active session or pending grace window.
/// - Repeated `acquire` calls (`provision` / `retain`) from an existing holder keep the current
///   generation and do not clear an immediate-release request already recorded in that generation.
/// - A brand-new holder joining (either after all previous holders released or during a handoff)
///   starts a new ownership generation and resets immediate-release intent so the successor keeps
///   its normal reconnect grace.
nonisolated struct VirtualDisplayOwnership: Sendable {
    enum ReleaseOutcome: Equatable, Sendable {
        case ignored
        case stillHeld
        case releaseNow(generation: UInt64)
        case scheduleGrace(generation: UInt64)
    }

    private(set) var generation: UInt64 = 0
    private(set) var holders: Set<ObjectIdentifier> = []
    private(set) var immediateReleaseRequested = false

    var isEmpty: Bool { holders.isEmpty }
    var count: Int { holders.count }
    func contains(_ holder: ObjectIdentifier) -> Bool { holders.contains(holder) }

    /// Adds or refreshes `holder` as an owner of the virtual display.
    mutating func acquire(_ holder: ObjectIdentifier) {
        if holders.contains(holder) {
            return
        }
        generation &+= 1
        immediateReleaseRequested = false
        holders.insert(holder)
    }

    /// Removes `holder` from the current ownership set.
    mutating func release(_ holder: ObjectIdentifier, immediate: Bool) -> ReleaseOutcome {
        guard holders.remove(holder) != nil else { return .ignored }
        if immediate { immediateReleaseRequested = true }
        guard holders.isEmpty else { return .stillHeld }
        if immediateReleaseRequested {
            return .releaseNow(generation: generation)
        }
        return .scheduleGrace(generation: generation)
    }

    /// True when a serialized removal scheduled for `scheduledGeneration` is still allowed to
    /// tear down the display.
    func shouldRemove(forGeneration scheduledGeneration: UInt64) -> Bool {
        holders.isEmpty && generation == scheduledGeneration
    }

    /// True when a manual restore ("Restore Display") is allowed to tear down the display.
    var canRestoreNow: Bool { holders.isEmpty }
}
