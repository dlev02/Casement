import Foundation

/// What the Apple Watch app and the iPhone app say to each other over WatchConnectivity. Compiled
/// into both (and the widget extension, which shares this folder), so nothing here may import a
/// framework one of them lacks.
///
/// Passwords, account names, addresses and keys are never in it: the watch learns a computer's
/// name and what the iPhone can do for it, and asks the iPhone to do it.

/// A saved computer, as the watch lists it.
nonisolated struct WatchComputer: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    /// "MacBook Pro (14-inch)", else "Mac" or "PC".
    var kindName: String
    var isWindows: Bool
    var hasPassword: Bool
    /// The Mac account name Unlock signs in to Screen Sharing with. A PC doesn't need one.
    var hasAccountName: Bool
    var lastConnected: Date?

    /// The iPhone has saved what unlocking this computer takes.
    var canUnlock: Bool { hasPassword && (isWindows || hasAccountName) }
}

nonisolated enum WatchCommand: String, Codable, CaseIterable, Sendable {
    case wake, unlock, lock, sleep
}

nonisolated struct WatchCommandResult: Codable, Equatable, Sendable {
    var ok: Bool
    var message: String
}

/// A message from the watch.
nonisolated enum WatchRequest: Equatable, Sendable {
    /// Send the saved computers again.
    case refresh
    /// `ownerConfirmed`: the watch checked who's wearing it (its passcode, entered now or since it
    /// went on the wrist), which stands in for the iPhone's Face ID before a saved password is typed.
    case command(WatchCommand, deviceID: UUID, ownerConfirmed: Bool)
}

/// The dictionaries `WCSession` carries.
nonisolated enum WatchBridgeCoding {
    private enum Key {
        static let request = "request"
        static let refresh = "refresh"
        static let command = "command"
        static let deviceID = "deviceID"
        static let ownerConfirmed = "ownerConfirmed"
        static let computers = "computers"
        static let ok = "ok"
        static let message = "message"
    }

    static func encode(_ request: WatchRequest) -> [String: Any] {
        switch request {
        case .refresh:
            [Key.request: Key.refresh]
        case .command(let command, let deviceID, let ownerConfirmed):
            [Key.request: Key.command, Key.command: command.rawValue, Key.deviceID: deviceID.uuidString,
             Key.ownerConfirmed: ownerConfirmed]
        }
    }

    static func request(from message: [String: Any]) -> WatchRequest? {
        switch message[Key.request] as? String {
        case Key.refresh:
            return .refresh
        case Key.command:
            guard let command = (message[Key.command] as? String).flatMap(WatchCommand.init),
                  let deviceID = (message[Key.deviceID] as? String).flatMap(UUID.init) else { return nil }
            return .command(command, deviceID: deviceID, ownerConfirmed: message[Key.ownerConfirmed] as? Bool ?? false)
        default:
            return nil
        }
    }

    /// The application context, and the answer to `refresh`.
    static func encode(_ computers: [WatchComputer]) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(computers) else { return [:] }
        return [Key.computers: data]
    }

    /// Nil when the dictionary holds no list, which is not the same as an empty one.
    static func computers(from dictionary: [String: Any]) -> [WatchComputer]? {
        (dictionary[Key.computers] as? Data).flatMap { try? JSONDecoder().decode([WatchComputer].self, from: $0) }
    }

    static func encode(_ result: WatchCommandResult) -> [String: Any] {
        [Key.ok: result.ok, Key.message: result.message]
    }

    static func result(from dictionary: [String: Any]) -> WatchCommandResult? {
        guard let ok = dictionary[Key.ok] as? Bool, let message = dictionary[Key.message] as? String else { return nil }
        return WatchCommandResult(ok: ok, message: message)
    }
}
