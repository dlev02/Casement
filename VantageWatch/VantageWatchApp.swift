import LocalAuthentication
import SwiftUI
import WatchConnectivity
import os

@main
struct VantageWatchApp: App {
    @State private var client = WatchSessionClient()

    var body: some Scene {
        WindowGroup {
            WatchContentView()
                .environment(client)
        }
    }
}

/// The saved computers as the iPhone last sent them, and the way to ask it to do something to one.
/// The iPhone does the work (`WatchBridge`); a message wakes Casement there when it isn't running.
@MainActor @Observable
final class WatchSessionClient: NSObject {
    private(set) var computers: [WatchComputer] = []
    private(set) var isRefreshing = false
    /// Why the last refresh didn't get through; nil once one has.
    private(set) var refreshError: String?

    private static let cacheKey = "watch.computers"
    private static let log = Logger(subsystem: "com.benjaminlevinson.vantage.watch", category: "bridge")
    @ObservationIgnored private var isSample = false

    override init() {
        super.init()
        #if DEBUG
        if WatchDebug.usesSampleDevices {
            isSample = true
            computers = WatchDebug.sampleComputers
            return
        }
        #endif
        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           let cached = try? JSONDecoder().decode([WatchComputer].self, from: data) {
            computers = cached
        }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private func update(_ computers: [WatchComputer]) {
        guard computers != self.computers else { return }
        self.computers = computers
        UserDefaults.standard.set(try? JSONEncoder().encode(computers), forKey: Self.cacheKey)
    }

    func refresh() async {
        guard !isSample, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            if case .computers(let computers) = try await Self.ask(.refresh) { update(computers) }
            refreshError = nil
        } catch {
            refreshError = Self.words(for: error)
        }
    }

    /// Nil when the person cancelled the watch's passcode: there's nothing to say.
    func send(_ command: WatchCommand, to computer: WatchComputer) async -> WatchCommandResult? {
        #if DEBUG
        if isSample { return await WatchDebug.sampleResult(of: command, on: computer) }
        #endif
        var ownerConfirmed = false
        if command == .unlock {
            switch await Self.confirmOwner() {
            case .confirmed: ownerConfirmed = true
            case .noPasscode: break // the iPhone decides, by its own setting
            case .cancelled: return nil
            }
        }
        do {
            guard case .result(let result) = try await Self.ask(.command(command, deviceID: computer.id, ownerConfirmed: ownerConfirmed)) else {
                return WatchCommandResult(ok: false, message: String(localized: "Update Casement on your iPhone."))
            }
            return result
        } catch {
            return WatchCommandResult(ok: false, message: Self.words(for: error))
        }
    }

    // MARK: Who's wearing it

    private enum Owner { case confirmed, noPasscode, cancelled }

    /// Before a saved password is typed. Passes without asking while the watch has stayed on the
    /// wrist since its passcode was entered, and asks for the passcode otherwise.
    private static func confirmOwner() async -> Owner {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithWristDetection, error: &error) else {
            log.info("no owner check on this watch: \(error?.code ?? 0, privacy: .public)")
            return .noPasscode
        }
        let approved = try? await context.evaluatePolicy(.deviceOwnerAuthenticationWithWristDetection,
                                                         localizedReason: String(localized: "Unlock your computer"))
        return approved == true ? .confirmed : .cancelled
    }

    // MARK: Asking the iPhone

    private nonisolated enum Answer: Sendable {
        case computers([WatchComputer])
        case result(WatchCommandResult)
    }

    private nonisolated enum Problem: Error { case noAnswer, unknownAnswer }

    /// Longer than any command takes on the iPhone (about half a minute at worst).
    private nonisolated static let answerLimit: Duration = .seconds(45)

    private nonisolated static func ask(_ request: WatchRequest) async throws -> Answer {
        // Just after launch the session is still activating, and then says for a moment that the
        // iPhone isn't reachable when it is, which fails a message sent right away. An iPhone
        // that's really away still gets the message, for its error.
        for _ in 0..<60 where WCSession.default.activationState != .activated || !WCSession.default.isReachable {
            try await Task.sleep(for: .milliseconds(50))
        }
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            WCSession.default.sendMessage(WatchBridgeCoding.encode(request), replyHandler: { @Sendable reply in
                if let computers = WatchBridgeCoding.computers(from: reply) {
                    once.resume(.success(.computers(computers)))
                } else if let result = WatchBridgeCoding.result(from: reply) {
                    once.resume(.success(.result(result)))
                } else {
                    once.resume(.failure(Problem.unknownAnswer))
                }
            }, errorHandler: { @Sendable error in
                once.resume(.failure(error))
            })
            Task {
                try? await Task.sleep(for: answerLimit)
                once.resume(.failure(Problem.noAnswer))
            }
        }
    }

    /// The reply, the error and the time limit race; the first one counts.
    private nonisolated final class Once: Sendable {
        private let continuation: OSAllocatedUnfairLock<CheckedContinuation<Answer, any Error>?>
        init(_ continuation: CheckedContinuation<Answer, any Error>) {
            self.continuation = OSAllocatedUnfairLock(initialState: continuation)
        }
        func resume(_ result: Result<Answer, any Error>) {
            continuation.withLock { waiting in
                defer { waiting = nil }
                return waiting
            }?.resume(with: result)
        }
    }

    private static func words(for error: any Error) -> String {
        log.error("the iPhone didn't answer: \(String(describing: error), privacy: .public)")
        if WCSession.default.iOSDeviceNeedsUnlockAfterRebootForReachability {
            return String(localized: "Unlock your iPhone once after its restart.")
        }
        switch (error as? WCError)?.code {
        case .companionAppNotInstalled: return String(localized: "Install Casement on your iPhone.")
        case .notReachable, .deviceNotPaired: return String(localized: "Couldn't reach your iPhone. Keep it nearby.")
        default: return String(localized: "Your iPhone didn't answer. Open Casement on it and try again.")
        }
    }
}

extension WatchSessionClient: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: (any Error)?) {
        receive(session.receivedApplicationContext)
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        receive(applicationContext)
    }

    private nonisolated func receive(_ context: [String: Any]) {
        guard let computers = WatchBridgeCoding.computers(from: context) else { return }
        Task { @MainActor in update(computers) }
    }
}

#if DEBUG
/// Launch arguments for the simulator:
/// `-VantageWatchSampleDevices` lists made-up computers and answers without an iPhone,
/// `-VantageWatchOpen <n>` opens the nth computer, and `-VantageWatchRun <wake|unlock|lock|sleep>`
/// runs that on it once.
enum WatchDebug {
    private static let arguments = ProcessInfo.processInfo.arguments
    private static func value(for flag: String) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    static let usesSampleDevices = arguments.contains("-VantageWatchSampleDevices")
    static let opens = value(for: "-VantageWatchOpen").flatMap(Int.init)
    private static var command = value(for: "-VantageWatchRun").flatMap(WatchCommand.init)
    static func takeCommand() -> WatchCommand? {
        defer { command = nil }
        return command
    }

    static let sampleComputers = [
        WatchComputer(id: UUID(), name: "Studio", kindName: "Mac Studio (2023)", isWindows: false, hasPassword: true, hasAccountName: true, lastConnected: .now),
        WatchComputer(id: UUID(), name: "MacBook Pro", kindName: "MacBook Pro (14-inch)", isWindows: false, hasPassword: true, hasAccountName: false, lastConnected: .now),
        WatchComputer(id: UUID(), name: "Desk PC", kindName: "PC", isWindows: true, hasPassword: true, hasAccountName: false, lastConnected: nil),
        WatchComputer(id: UUID(), name: "Office Mac", kindName: "iMac (24-inch)", isWindows: false, hasPassword: false, hasAccountName: false, lastConnected: nil),
    ]

    static func sampleResult(of command: WatchCommand, on computer: WatchComputer) async -> WatchCommandResult {
        try? await Task.sleep(for: .seconds(2))
        return switch command {
        case .wake: WatchCommandResult(ok: true, message: "Woke \(computer.name)")
        case .unlock: WatchCommandResult(ok: true, message: "Unlocked \(computer.name)")
        case .lock: WatchCommandResult(ok: true, message: "Locked \(computer.name)")
        case .sleep: WatchCommandResult(ok: false, message: "Couldn't reach \(computer.name). It may be asleep or off, or Tailscale may be off on your iPhone.")
        }
    }
}
#endif
