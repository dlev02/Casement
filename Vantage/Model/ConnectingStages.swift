import Foundation

/// When a connection attempt passed each step on the way to the computer (`ClientSession.progress`):
/// a route opened, then Casement signed in over it. Reset for every attempt.
nonisolated struct ConnectProgress: Equatable, Sendable {
    /// The attempt began.
    var started: Date?
    /// A route to the computer opened.
    var reached: Date?
    /// Signed in (encrypted, whether by Tailscale or by Casement).
    var signedIn: Date?
}

/// The steps the connecting card lists until the picture is up, each with its state and how long
/// it took: reaching the computer, the encrypted sign-in, unlocking a computer found locked (only
/// when there's a lock), and starting the screen. Worked out from what the session knows, so the
/// card never guesses.
nonisolated enum ConnectingStages {
    enum StageID: String, Equatable, Sendable {
        case reach, secure, unlock, screen
    }

    struct Stage: Equatable, Sendable, Identifiable {
        let id: StageID
        let status: Status
    }

    enum Status: Equatable, Sendable {
        /// Not begun.
        case waiting
        /// Under way since then.
        case active(since: Date)
        /// Finished, after that many seconds.
        case done(seconds: TimeInterval)
        /// Can't go on without the person (a lock Casement won't unlock by itself).
        case needsYou
    }

    /// Unlocking a computer the session found locked, as far as it has gone.
    enum Unlock: Equatable, Sendable {
        /// Face ID (or Touch ID, Optic ID, the passcode) is up first.
        case confirming(since: Date)
        /// The password is on its way.
        case typing(since: Date)
        /// Locked, and Casement isn't unlocking it by itself: the card offers Unlock.
        case needsYou
        /// Unlocked after that many seconds.
        case done(seconds: TimeInterval)
    }

    /// The steps for a session that isn't live yet. `isConnected`: signed in; `unlock`: nil when
    /// the computer isn't locked (and wasn't unlocked on the way).
    static func make(progress: ConnectProgress, isConnected: Bool, unlock: Unlock?) -> [Stage] {
        var stages: [Stage] = []
        let reach: Status = if let started = progress.started, let reached = progress.reached {
            .done(seconds: reached.timeIntervalSince(started))
        } else if let started = progress.started {
            .active(since: started)
        } else {
            .waiting
        }
        stages.append(Stage(id: .reach, status: reach))

        let secure: Status = if isConnected, let reached = progress.reached, let signedIn = progress.signedIn {
            .done(seconds: signedIn.timeIntervalSince(reached))
        } else if let reached = progress.reached {
            .active(since: reached)
        } else {
            .waiting
        }
        stages.append(Stage(id: .secure, status: secure))

        if isConnected, let unlock {
            let status: Status = switch unlock {
            case .confirming(let since), .typing(let since): .active(since: since)
            case .needsYou: .needsYou
            case .done(let seconds): .done(seconds: seconds)
            }
            stages.append(Stage(id: .unlock, status: status))
        }

        let screen: Status = if isConnected, let signedIn = progress.signedIn { .active(since: signedIn) } else { .waiting }
        stages.append(Stage(id: .screen, status: screen))
        return stages
    }

    /// "0.1 s", "2.4 s", "12 s", "1:05": short enough to sit at the end of a row.
    static func formatted(_ seconds: TimeInterval) -> String {
        let seconds = max(0, seconds)
        if seconds < 10 { return String(format: "%.1f s", (seconds * 10).rounded(.down) / 10) }
        if seconds < 60 { return "\(Int(seconds)) s" }
        let whole = Int(seconds)
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}
