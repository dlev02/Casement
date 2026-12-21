import Foundation
import VantageCore

/// Why the key button couldn't just type the password.
nonisolated enum PasswordPrompt: String, Identifiable, Sendable {
    /// No password saved for this Mac yet — offer to save one without leaving the session.
    case missing
    /// macOS is blocking ordinary keystrokes; Screen Sharing can type it but needs the account name.
    case needsAccount
    /// The Mac is at its login window: Log In needs the password and the account name.
    case logIn
    var id: String { rawValue }
}

/// The host reports the kind of input it will accept. Moving between kinds invalidates
/// an approval even if a second change brings the original kind back before Face ID ends.
nonisolated enum PasswordFocus: Equatable, Sendable {
    case unknown, ordinary, secureField, lockScreen, blocked

    init(_ status: HostStatus?, host: HostNoun) {
        guard let status else { self = .unknown; return }
        if status.isDisplayAsleep == true || status.isScreenUnavailable == true || status.goingAway != nil {
            self = .blocked
        } else if status.isScreenLocked {
            self = host.isWindows && status.controlsSecureDesktop != true ? .blocked : .lockScreen
        } else if status.isSecureInputActive {
            self = host.isWindows ? .blocked : .secureField
        } else {
            self = status.blockedAdminApp == nil ? .ordinary : .blocked
        }
    }
}

/// What Type Password does, decided from what is saved and what the host reports. macOS drops
/// Casement Host's keystrokes while a password field, auth dialog, or the lock screen holds
/// Secure Event Input, so then the password goes through the Mac's own Screen Sharing server
/// instead (which signs in, so it needs the account name). A PC's saved PIN or password goes
/// through Casement Host as keys: at its lock screen that needs Casement Host Service
/// (`HostStatus.controlsSecureDesktop`), and it's typed the way a lock screen needs (`lockScreen`).
nonisolated enum TypePasswordDecision: Equatable, Sendable {
    /// Nowhere to type it: a PC whose lock screen or security prompt Casement Host can't reach.
    case nothing
    /// Ask for one of the two things Type Password still needs.
    case ask(PasswordPrompt)
    /// Type it as keystrokes through the host, then Return.
    case type
    /// Type it through the Mac's Screen Sharing server.
    case screenSharing
    /// Type it at a PC's lock screen through Casement Host (`LockScreenTyping`).
    case lockScreen

    static func decide(host: HostNoun, hasPassword: Bool, hasAccountName: Bool, status: HostStatus?) -> TypePasswordDecision {
        let focus = PasswordFocus(status, host: host)
        guard focus != .blocked else { return .nothing }
        guard hasPassword else { return .ask(.missing) }
        switch focus {
        case .unknown, .ordinary: return .type
        case .lockScreen where host.isWindows: return .lockScreen
        case .lockScreen, .secureField: return hasAccountName ? .screenSharing : .ask(.needsAccount)
        case .blocked: return .nothing
        }
    }
}

/// Settings for Type Password (`vantage.passwordPressReturn`, default on): when off, typing a
/// password into a password field or authentication/Keychain dialog skips pressing Return so you
/// can pick a button such as Always Allow. Lock screens and Log In still press Return.
nonisolated enum TypePasswordSettings {
    static let pressReturnKey = "vantage.passwordPressReturn"
    static var pressesReturn: Bool { UserDefaults.standard.object(forKey: pressReturnKey) as? Bool ?? true }
}

/// Progress of a password typed through the Mac's Screen Sharing server.
nonisolated enum ScreenSharingTypingState: Equatable, Sendable {
    case typing, sent
}

/// How a PC's saved PIN or password is typed at its lock screen. The keys go through Casement
/// Host like any others (its service puts them on the secure desktop), so the lock screen has to
/// be brought to its field first and never given a key it would pass on to the desktop.
nonisolated enum LockScreenTyping {
    /// Backspace: any key slides the lock screen's picture away, and in a field that is already
    /// up this one only deletes.
    static let wakeKey: UInt16 = 0x33
    /// The picture sliding away and the field taking the keyboard.
    static let wake: Duration = .milliseconds(900)
    /// After Ctrl A and Backspace, which clear what an earlier try left.
    static let afterClearing: Duration = .milliseconds(80)
    /// Between characters: a burst can drop keys.
    static let betweenKeys: Duration = .milliseconds(30)

    /// How long to wait for the PC to unlock before pressing Return. A PIN of digits signs in at
    /// its last digit, and a Return sent after that would land on the desktop, so it's given time
    /// and Return goes only if the PC still says locked. Anything else needs Return at once.
    static func waitBeforeReturn(for secret: String) -> Duration {
        secret.allSatisfy { $0.isASCII && $0.isNumber } ? .milliseconds(2500) : .milliseconds(150)
    }
}

/// The button in the status banner while a lock screen or a secure field blocks typing: Unlock
/// or Approve types the saved password after Face ID, through Screen Sharing on a Mac and through
/// Casement Host at a PC's lock screen. Without what it needs saved (a Mac: password and account
/// name; a PC: its PIN or password) it offers to save that first. Nothing for a PC whose lock
/// screen Casement Host can't reach, or for a PC's security prompts.
nonisolated struct HostUnlockOffer: Equatable, Sendable {
    enum Purpose: Equatable, Sendable {
        /// The lock screen (a hot corner, the Mac's own timer, ⌃⌘Q).
        case unlock
        /// A password field, an authentication or Keychain dialog, sudo in Terminal.
        case approve
    }

    var purpose: Purpose
    var hasPassword: Bool
    var hasAccountName: Bool
    /// Screen Sharing is typing it now.
    var isBusy: Bool

    static func make(host: HostNoun, status: HostStatus?, hasPassword: Bool, hasAccountName: Bool, isTyping: Bool) -> HostUnlockOffer? {
        guard let status else { return nil }
        if host.isWindows {
            guard status.isScreenLocked, status.controlsSecureDesktop == true else { return nil }
            return HostUnlockOffer(purpose: .unlock, hasPassword: hasPassword, hasAccountName: true, isBusy: isTyping)
        }
        let purpose: Purpose
        if status.isScreenLocked { purpose = .unlock } else if status.isSecureInputActive { purpose = .approve } else { return nil }
        return HostUnlockOffer(purpose: purpose, hasPassword: hasPassword, hasAccountName: hasAccountName, isBusy: isTyping)
    }

    /// "Unlock with Face ID", "Approve with Touch ID", "Unlock" where nothing is asked first, or
    /// what's missing.
    func title(confirmation biometry: String?) -> String {
        if !hasPassword { return "Save Password…" }
        if !hasAccountName { return "Add Account Name…" }
        let verb = purpose == .unlock ? "Unlock" : "Approve"
        return biometry.map { "\(verb) with \($0)" } ?? verb
    }

    var symbol: String {
        guard hasPassword, hasAccountName else { return "key" }
        return purpose == .unlock ? "lock.open" : "checkmark.shield"
    }
}

/// Unlocking by itself: a session that finds its computer locked types the saved password
/// without waiting for the banner's button (Settings → Privacy & Security → Unlock Computers
/// Automatically, on unless turned off), through Screen Sharing on a Mac and through Casement
/// Host at a PC's lock screen. Face ID still comes first where it's required.
///
/// Once per lock. A try that doesn't unlock (Face ID cancelled, a wrong password) leaves the
/// banner and its button, and nothing fires again until the computer has been seen unlocked. A
/// lock that begins while the session is in front is the person's own (Lock in the session menu,
/// a hot corner, Windows L) and stays locked.
nonisolated struct AutoUnlock: Equatable, Sendable {
    static let settingKey = "vantage.unlockAutomatically"
    static var isOn: Bool { UserDefaults.standard.object(forKey: settingKey) as? Bool ?? true }

    /// How long a lock must hold before the try starts. On some Macs display sleep posts a lock
    /// that the next one-second poll takes back (Display sleep in connection.md), and a password
    /// typed at a Mac that isn't locked would land in whatever has the keyboard.
    static let settle: Duration = .milliseconds(1200)
    /// Windows reports a session lock plus a connected helper. Its sign-in field has
    /// its own wake delay, independent of the transient sleep report on a Mac.
    static let windowsSettle: Duration = .milliseconds(200)

    /// App Lock is up, so its own Face ID comes first (set by `AppLock`, which the session
    /// model's test target doesn't build).
    @MainActor static var isAppLocked: @MainActor () -> Bool = { false }

    enum Phase: Equatable, Sendable {
        /// Not locked.
        case idle
        /// Found locked: the try starts once the lock has held for `settle`.
        case due
        /// Face ID is up, or Screen Sharing is typing.
        case trying
        /// Tried, or not this lock's business: the banner's button is the way until the Mac unlocks.
        case left
    }

    /// What the computer's status says about its lock.
    enum Lock: Equatable, Sendable {
        /// No connection, so no status.
        case none
        case unlocked
        /// Locked, with nowhere to type yet: a PC whose lock screen Casement Host doesn't reach,
        /// as while its service brings a session Remote Desktop parked back to the PC's screen.
        case unreachable
        case locked
    }

    private(set) var phase = Phase.idle
    /// The computer has reported a lock or its absence on this connection, so a lock that comes
    /// now began during the session rather than before it.
    private var hasStatus = false

    /// The banner steps aside for a slim "Unlocking…" while this is true.
    var isInProgress: Bool { phase == .due || phase == .trying }

    /// The computer's status arrived or changed. `inFront`: the session was on screen, not held
    /// in the background. `canUnlock`: the setting is on and what the computer needs is saved.
    mutating func statusChanged(_ lock: Lock, inFront: Bool, canUnlock: Bool) {
        switch lock {
        case .none:
            hasStatus = false
            if phase == .due { phase = .idle } // the next connection looks again
        case .unlocked:
            hasStatus = true
            phase = .idle
        case .unreachable:
            // Not a lock to act on, and not yet the status that tells found from watched.
            if phase == .due { phase = .idle }
        case .locked:
            defer { hasStatus = true }
            guard phase == .idle else { return }
            phase = canUnlock && !(hasStatus && inFront) ? .due : .left
        }
    }

    /// The lock held: the try begins. False when there's nothing due.
    mutating func begin() -> Bool {
        guard phase == .due else { return false }
        phase = .trying
        return true
    }

    /// The try is over, whatever came of it. A Mac that took the password says so itself
    /// (`statusChanged`).
    mutating func ended() {
        if phase == .trying { phase = .left }
    }
}
