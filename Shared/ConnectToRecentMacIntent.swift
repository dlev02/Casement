import AppIntents
import Foundation
import Observation

/// "Connect to Recent Mac" — the Control Center / Lock Screen / Action button control, and a
/// Shortcuts action. Parameterless on purpose: a control has no room to ask which Mac.
///
/// Compiled into both the app and the widget extension (the control needs the type), but it runs
/// in the app: `.foreground` brings Vantage forward and `perform` hands the Mac to
/// `PendingConnection`, the same slot Siri and widget taps use.
struct ConnectToRecentMacIntent: AppIntent {
    static let title: LocalizedStringResource = "Connect to Recent Mac"
    static let description = IntentDescription("Opens Casement and connects to the computer you used most recently.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        // No Macs yet: opening the app is still the right answer, it shows how to add one.
        if let mac = DeviceCatalog.recents().first {
            PendingConnection.shared.destination = .desktop(mac.id)
        }
        return .result()
    }
}

/// The one-slot mailbox between an intent, Quick Action, or URL and the device list.
/// `ContentView` and `AppPresence` watch it (including its value at launch) and open the session
/// once the app is on screen and unlocked.
@MainActor
@Observable
final class PendingConnection {
    enum Destination: Equatable, Sendable {
        case desktop(UUID)
        case pinnedApp(UUID)
    }

    static let shared = PendingConnection()
    /// Records whether any external launch request (deep link, Shortcut, Quick Action, widget)
    /// arrived during startup, even after `destination` has been consumed and cleared.
    private(set) var hasReceivedRequest = false
    var destination: Destination? {
        didSet {
            if destination != nil { hasReceivedRequest = true }
        }
    }
    /// Convenience accessor for desktop connections; preserves existing callers.
    var requestedMacID: UUID? {
        get {
            if case .desktop(let id) = destination { return id }
            return nil
        }
        set {
            if let newValue {
                destination = .desktop(newValue)
            } else if case .desktop = destination {
                destination = nil
            }
        }
    }
    /// The request is for the computer whose session may already be on screen, and that session
    /// should start over (a changed identity was just replaced from a pairing link).
    var restartsOpenSession = false
    private init() {}
}
