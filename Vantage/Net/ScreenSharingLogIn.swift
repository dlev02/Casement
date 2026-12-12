import Foundation
import Network
import Observation
import VantageCore
import os

/// Log In with Screen Sharing, from the device list or a session's connecting screen, seen through
/// to the end: after Face ID (`PasswordConfirmation`) the saved password is typed at the Mac's
/// login window through its Screen Sharing (`ScreenSharingPassword.logIn`), then the signed
/// availability check starts at 350 ms and backs off to two seconds, for up to `waitLimit`, until Casement Host
/// has started. One log-in at a time; every view reads `progress`.
@MainActor @Observable
final class ScreenSharingLogIn {
    static let shared = ScreenSharingLogIn()

    enum Phase: Equatable {
        /// Signing in to Screen Sharing and typing.
        case typing
        /// Typed; waiting for Casement Host to answer.
        case waiting
        /// Casement Host answered: connect now.
        case ready
        /// Casement Host never answered in time.
        case notAnswering
        case failed(String)

        var isBusy: Bool { self == .typing || self == .waiting }
    }

    struct Progress: Equatable {
        let deviceID: UUID
        let name: String
        var phase: Phase
        /// Started from a session's connecting screen, which connects by itself once ready; from
        /// the list, the status offers Connect.
        let fromSession: Bool
    }

    /// The Mac didn't answer over Tailscale and has a home address: the person decides whether the
    /// password goes there (a plain local address).
    struct HomeAddressQuestion: Identifiable {
        let device: SavedDevice
        let fromSession: Bool
        var id: UUID { device.id }
    }

    private(set) var progress: Progress?
    var homeAddressQuestion: HomeAddressQuestion?

    /// How long to wait for Casement Host after the password went in, and how often to ask.
    static let waitLimit: Duration = .seconds(90)
    static let pollInterval: Duration = .seconds(2)

    private var task: Task<Void, Never>?
    private var sessionRequest: UUID?
    private let log = Log(.login)
    @ObservationIgnored private lazy var identity = ClientIdentity.current

    func progress(for id: UUID) -> Progress? { progress?.deviceID == id ? progress : nil }

    /// Asks for Face ID first unless `confirmed` (a password just typed into the sheet, or the
    /// home-address retry, already asked about), then types and waits.
    func start(_ device: SavedDevice, fromSession: Bool, confirmed: Bool = false, atHomeAddress: Bool = false) {
        guard progress?.phase.isBusy != true else { return }
        task?.cancel()
        sessionRequest = fromSession ? device.id : nil
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            if !confirmed {
                switch await PasswordConfirmation.confirm("Type your password at \(device.name)'s login window") {
                case .confirmed: break
                case .cancelled: return
                case .failed(let message):
                    guard !Task.isCancelled else { return }
                    self?.finish(device, fromSession: fromSession, .failed(message), clearAfter: .seconds(6))
                    return
                }
            }
            guard !Task.isCancelled else { return }
            await self?.run(device, fromSession: fromSession, atHomeAddress: atHomeAddress)
        }
    }

    /// The session closed or the host answered on its own, even if approval was still up.
    func cancelSessionRequest(for id: UUID) {
        guard sessionRequest == id else { return }
        task?.cancel()
        task = nil
        sessionRequest = nil
        if progress?.deviceID == id { progress = nil }
        if homeAddressQuestion?.id == id { homeAddressQuestion = nil }
    }

    /// Clears a finished status (the list's Connect, or a session that connected).
    func clear(_ id: UUID? = nil) {
        guard id == nil || progress?.deviceID == id else { return }
        if progress?.phase.isBusy == true { task?.cancel() }
        progress = nil
    }

    private func run(_ device: SavedDevice, fromSession: Bool, atHomeAddress: Bool) async {
        progress = Progress(deviceID: device.id, name: device.name, phase: .typing, fromSession: fromSession)
        do {
            #if DEBUG
            if ClientOptions.logInFixture {
                try await Task.sleep(for: .seconds(1))
            } else {
                try await ScreenSharingPassword.logIn(to: device, atHomeAddress: atHomeAddress)
            }
            #else
            try await ScreenSharingPassword.logIn(to: device, atHomeAddress: atHomeAddress)
            #endif
        } catch is CancellationError {
            return
        } catch is ScreenSharingPassword.HomeAddressAvailable {
            guard !Task.isCancelled else { return }
            progress = nil
            homeAddressQuestion = HomeAddressQuestion(device: device, fromSession: fromSession)
            return
        } catch {
            guard !Task.isCancelled else { return }
            log.error("log-in through Screen Sharing failed")
            finish(device, fromSession: fromSession, .failed(ScreenSharingPassword.message(for: error)), clearAfter: .seconds(8))
            return
        }
        guard !Task.isCancelled else { return }
        log.info("password typed through Screen Sharing; waiting for Casement Host")
        progress?.phase = .waiting
        let deadline = ContinuousClock.now + Self.waitLimit
        var interval: Duration = .milliseconds(350)
        while ContinuousClock.now < deadline {
            do { try await Task.sleep(for: interval) } catch { return }
            interval = min(Self.pollInterval, interval * 2)
            let answer = await HostAvailabilityProbe.check(device, identity: identity, timeout: .seconds(3))
            guard !Task.isCancelled else { return }
            if answer != .unavailable {
                log.info("Casement Host answered after the log-in")
                // A session connects by itself; the list offers Connect for a while.
                finish(device, fromSession: fromSession, .ready, clearAfter: fromSession ? .seconds(3) : .seconds(20))
                return
            }
        }
        log.info("Casement Host didn't answer within the wait after the log-in")
        finish(device, fromSession: fromSession, .notAnswering, clearAfter: fromSession ? nil : .seconds(15))
    }

    private func finish(_ device: SavedDevice, fromSession: Bool, _ phase: Phase, clearAfter: Duration?) {
        progress = Progress(deviceID: device.id, name: device.name, phase: phase, fromSession: fromSession)
        guard let clearAfter else { return }
        let shown = progress
        Task { [weak self] in
            try? await Task.sleep(for: clearAfter)
            if self?.progress == shown { self?.progress = nil }
        }
    }
}

/// Whether a Mac's Screen Sharing answers (TCP 5900) at its Tailscale address or its saved home
/// address. Only a connection is opened and closed: nothing is sent.
@MainActor enum ScreenSharingReachability {
    static func answers(_ device: SavedDevice, timeout: Duration = .seconds(2)) async -> Bool {
        #if DEBUG
        if ClientOptions.logInFixture { return true }
        #endif
        if await answers(host: device.host, timeout: timeout) { return true }
        if let home = ScreenSharingPassword.homeAddress(of: device) { return await answers(host: home, timeout: timeout) }
        return false
    }

    private static func answers(host: String, timeout: Duration) async -> Bool {
        let connection = NWConnection(host: NWEndpoint.Host(host), port: 5900, using: .tcp)
        let outcome = OneShot()
        return await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: if outcome.take() { done.resume(returning: true); connection.cancel() }
                case .failed, .cancelled: if outcome.take() { done.resume(returning: false); connection.cancel() }
                default: break
                }
            }
            connection.start(queue: .global(qos: .utility))
            Task {
                try? await Task.sleep(for: timeout)
                if outcome.take() { done.resume(returning: false); connection.cancel() }
            }
        }
    }

    /// True for the first caller only.
    private nonisolated final class OneShot: @unchecked Sendable {
        private let lock = NSLock()
        private var taken = false
        func take() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
    }
}
