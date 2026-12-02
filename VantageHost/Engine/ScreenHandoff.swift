import Foundation
import VantageCore

/// One screen at a time: which screen sessions are up, so a device that signs in for the screen
/// takes it from any other device instead of two devices fighting over the display (each fitting
/// it to its own shape) and the picture. One per Casement Host, shared by every session.
///
/// A screen session claims the screen once it has signed in, before it lists displays. Every
/// other device's screen session is told where the screen went (`disconnect` with `movedToName`
/// and `movedToModel`) and ended, and the claim returns once they have torn down (a virtual display
/// one of them made is gone) or `wait` has passed. Files-only sessions, availability checks and
/// Trackpad & Keyboard never claim, so they never displace anything and are never displaced. The
/// same device's older screen session is ended too: one left behind when the app was quit or
/// relaunched would otherwise sit in the menu as a second device with no picture, and keep
/// holding Curtain after the new session turned it off.
actor ScreenHandoff {
    /// How long a new screen session waits for the ones it displaces to finish tearing down.
    static let wait: Duration = .seconds(4)

    private let log = Log(.session)
    private var screens: [ObjectIdentifier: (session: HostSession, key: String)] = [:]

    init() {}

    /// `session`, of the device whose key fingerprint is `key`, takes the screen; `name` and
    /// `model` are what that device calls itself (`Hello.clientName`, `Hello.deviceModel`).
    func claim(_ session: HostSession, key: String, name: String, model: String) async {
        let displaced = screens.values.filter { $0.session !== session }.map(\.session)
        screens[ObjectIdentifier(session)] = (session, key)
        guard !displaced.isEmpty else { return }
        log.info("handing the screen to a new session: ending \(displaced.count) older one(s)")
        let started = ContinuousClock.now
        let (ended, finished) = AsyncStream<Void>.makeStream()
        for other in displaced {
            screens[ObjectIdentifier(other)] = nil
            // Owned by the displaced session's own teardown, which always finishes.
            Task {
                await other.endMovedTo(name: name, model: model)
                finished.yield()
            }
        }
        let limit = Task {
            try? await Task.sleep(for: Self.wait)
            finished.finish()
        }
        var count = 0
        for await _ in ended {
            count += 1
            if count == displaced.count { break }
        }
        limit.cancel()
        finished.finish()
        let millis = Int((ContinuousClock.now - started) / .milliseconds(1))
        if count == displaced.count {
            log.info("handed the screen over in \(millis) ms")
        } else {
            log.error("\(displaced.count - count) displaced session(s) hadn't torn down after \(Self.wait.components.seconds) s; starting anyway")
        }
    }

    /// `session` ended: it no longer holds the screen.
    func release(_ session: HostSession) {
        screens[ObjectIdentifier(session)] = nil
    }
}
