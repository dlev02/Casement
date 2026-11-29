#if os(iOS)
import UIKit

/// UIKit's background time for a screen session kept while the app is away
/// (`ScreenSessionModel.leave`). Separate from `TransferBackgroundActivity`'s, which files moving
/// on their own ask for and end themselves: each holds its own task.
@MainActor
final class BackgroundTime {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    /// Starts a background task; `expired` runs (on the main actor, before UIKit's handler
    /// returns) if the system takes the time back early. Returns the call that ends it and a
    /// reading of how long the system says the app has left: on iOS 27 that's under 30 s, and an
    /// app still running near it was frozen before its expiry handler ran (seen in the simulator:
    /// frozen at 26 s, the handler only called on return), so the session lets go before then.
    /// Nil while the system hasn't set a deadline (it reads as practically infinite at first).
    static func begin(expired: @escaping @MainActor @Sendable () -> Void) -> (end: () -> Void, remaining: () -> Duration?)? {
        let time = BackgroundTime()
        time.identifier = UIApplication.shared.beginBackgroundTask(withName: "Casement session") { @Sendable in
            MainActor.assumeIsolated {
                expired()
                time.end()
            }
        }
        guard time.identifier != .invalid else { return nil }
        return ({ time.end() }, {
            let seconds = UIApplication.shared.backgroundTimeRemaining
            return seconds.isFinite && seconds < 600 ? .seconds(seconds) : nil
        })
    }

    private func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
#endif
