import Foundation
import VantageCore

/// One screen at a time: which screen sessions are up, so a device that signs in for the screen
/// takes it from any other device instead of two devices fighting over the display (each fitting
/// it to its own shape) and the picture. One per Casement Host, shared by every session.
///
/// A screen session claims the screen once it has signed in, before it lists displays. Every
/// other device's screen session is told where the screen went (`disconnect` with `movedToName`
/// and `movedToModel`) and ended, and the claim returns once they have released the screen
/// (a fitted display can stay warm) or `wait` has passed. Files-only sessions, availability checks and
/// Trackpad & Keyboard never claim, so they never displace anything and are never displaced. The
/// same device's older screen session is ended too: one left behind when the app was quit or
/// relaunched would otherwise sit in the menu as a second device with no picture, and keep
/// holding Curtain after the new session turned it off.
actor ScreenHandoff {
    /// How long a new screen session waits for the ones it displaces to finish tearing down.
    static let wait: Duration = .seconds(4)

    private let log = Log(.session)
    // A closing session stays here until it has actually released its input and display.
    // With three quick connections the newest waits for both earlier sessions, not just
    // the middle one that may itself still be waiting for the first.
    private var screens: [ObjectIdentifier: HostSession] = [:]
    private var current: ObjectIdentifier?
    private var waiters: [ObjectIdentifier: AsyncStream<ObjectIdentifier>.Continuation] = [:]

    func claim(_ session: HostSession, name: String, model: String) async -> Bool {
        let id = ObjectIdentifier(session)
        let previous = current.flatMap { screens[$0] }
        current = id
        screens[id] = session
        var pending = Set(screens.keys).subtracting([id])
        guard !pending.isEmpty else { return true }

        let started = ContinuousClock.now
        let (releases, continuation) = AsyncStream<ObjectIdentifier>.makeStream()
        waiters[id] = continuation
        if let previous, previous !== session {
            Task { await previous.endMovedTo(name: name, model: model) }
        }
        let limit = Task {
            do { try await Task.sleep(for: Self.wait) } catch { return }
            continuation.finish()
        }
        for await released in releases {
            pending.remove(released)
            if pending.isEmpty { break }
        }
        limit.cancel()
        waiters[id] = nil
        continuation.finish()
        guard current == id, !Task.isCancelled else { return false }
        if pending.isEmpty {
            let millis = Int((ContinuousClock.now - started) / .milliseconds(1))
            log.info("handed the screen over in \(millis) ms")
        } else {
            log.error("\(pending.count) older session(s) still releasing the screen after \(Self.wait.components.seconds) s")
        }
        return true
    }

    func release(_ session: HostSession) {
        let id = ObjectIdentifier(session)
        guard screens.removeValue(forKey: id) != nil else { return }
        if current == id { current = nil }
        waiters.removeValue(forKey: id)?.finish()
        for other in waiters.values { other.yield(id) }
    }
}
