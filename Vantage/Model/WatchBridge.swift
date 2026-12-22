#if os(iOS)
import Foundation
import UIKit
import VantageCore
import WatchConnectivity

/// The iPhone's half of the Apple Watch app (`docs/guide/watch.md`): tells the watch which
/// computers are saved, and does what it asks (Wake, Unlock, Lock, Sleep) through a short
/// input-only session, since the watch has no Tailscale, identity or passwords of its own.
///
/// A message from the watch launches Casement in the background when it isn't running, before any
/// scene or `DeviceStore` exists, so commands read the saved list from the defaults.
@MainActor
final class WatchBridge: NSObject {
    static let shared = WatchBridge()

    private let log = Log(.client)
    /// The list to send, kept until there's a watch app to send it to.
    private var devices: [SavedDevice]?
    /// Computers a command is running on, so a second one can't type or lock across the first.
    private var busy: Set<UUID> = []

    /// Once, at launch: the system only hands over a watch's message after this.
    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
        // Leaving the app catches a password saved without the list itself changing.
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.push() }
        }
    }

    // MARK: The list

    /// The saved computers changed (`DeviceStore.publishCatalog`).
    func syncComputers(_ devices: [SavedDevice]) {
        self.devices = devices
        push()
    }

    /// Sends the list if it differs from what the watch last got. Without a watch app there is
    /// nothing to do, and no Keychain to read for it.
    private func push() {
        let session = WCSession.default
        guard WCSession.isSupported(), session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else { return }
        let computers = watchComputers(devices ?? Self.savedDevices())
        guard computers != WatchBridgeCoding.computers(from: session.applicationContext) else { return }
        do {
            try session.updateApplicationContext(WatchBridgeCoding.encode(computers))
            log.info("sent \(computers.count) computers to Apple Watch")
        } catch {
            log.error("couldn't send the computers to Apple Watch: \(String(describing: error), privacy: .public)")
        }
    }

    /// Most recently used first.
    private func watchComputers(_ devices: [SavedDevice]) -> [WatchComputer] {
        // While the iPhone is locked the Keychain may hide what's saved: what the watch was last
        // told still stands.
        let locked = !UIApplication.shared.isProtectedDataAvailable
        let last = locked ? WatchBridgeCoding.computers(from: WCSession.default.applicationContext) ?? [] : []
        return devices.sorted { ($0.lastConnected ?? .distantPast) > ($1.lastConnected ?? .distantPast) }.map { device in
            let known = last.first { $0.id == device.id }
            return WatchComputer(id: device.id, name: device.name, kindName: device.kindName,
                                 isWindows: device.platform == .windows,
                                 hasPassword: DeviceSecrets.hasPassword(for: device) || known?.hasPassword == true,
                                 hasAccountName: DeviceSecrets.hasUsername(for: device) || known?.hasAccountName == true,
                                 lastConnected: device.lastConnected)
        }
    }

    private static func savedDevices() -> [SavedDevice] {
        UserDefaults.standard.data(forKey: "vantage.savedDevices")
            .flatMap { try? JSONDecoder().decode([SavedDevice].self, from: $0) } ?? []
    }

    // MARK: Answering the watch

    private func answer(_ request: WatchRequest, reply: Reply) async {
        switch request {
        case .refresh:
            reply.send(WatchBridgeCoding.encode(watchComputers(Self.savedDevices())))
        case .command(let command, let id, let ownerConfirmed):
            let work = Task { await run(command, on: id, ownerConfirmed: ownerConfirmed) }
            let background = UIApplication.shared.beginBackgroundTask(withName: "Apple Watch command") { work.cancel() }
            reply.send(WatchBridgeCoding.encode(await work.value))
            try? await Task.sleep(for: .milliseconds(300)) // the goodbye to the computer, and the answer to the watch
            UIApplication.shared.endBackgroundTask(background)
        }
    }

    private func run(_ command: WatchCommand, on id: UUID, ownerConfirmed: Bool) async -> WatchCommandResult {
        guard let device = Self.savedDevices().first(where: { $0.id == id }) else {
            return WatchCommandResult(ok: false, message: "Computer not found. Refresh on iPhone.")
        }
        guard busy.insert(id).inserted else {
            return WatchCommandResult(ok: false, message: "Still working on \(device.name). Try again in a moment.")
        }
        defer { busy.remove(id) }
        let started = ContinuousClock.now
        do {
            let message = switch command {
            case .wake: try await send(.wakeDisplay, to: device, done: "Woke \(device.name)")
            case .lock: try await send(.lockScreen, to: device, done: "Locked \(device.name)")
            case .sleep: try await send(.sleepDisplay, to: device, done: "Put \(device.name) to sleep")
            case .unlock: try await unlock(device, ownerConfirmed: ownerConfirmed)
            }
            log.notice("Apple Watch asked for \(command.rawValue, privacy: .public): done in \((ContinuousClock.now - started).components.seconds) s")
            return WatchCommandResult(ok: true, message: message)
        } catch {
            let message = switch error {
            case let failure as Failure: failure.message
            case is CancellationError: "\(device.name) took too long to answer. Try again."
            default: ScreenSharingPassword.message(for: error)
            }
            log.error("Apple Watch asked for \(command.rawValue, privacy: .public): failed after \((ContinuousClock.now - started).components.seconds) s: \(message, privacy: .private)")
            return WatchCommandResult(ok: false, message: message)
        }
    }

    /// Why a command didn't work, in words for the watch.
    private struct Failure: Error {
        let message: String
        /// Nothing answered at the computer's address, as at a Mac's login window.
        var isUnreachable = false
    }

    // MARK: A short session

    private static let connectLimit: Duration = .seconds(8)
    /// Long enough for a command to leave before the connection closes behind it.
    private static let flush: Duration = .milliseconds(350)

    private func send(_ command: HostCommand, to device: SavedDevice, done: String) async throws -> String {
        try await withSession(on: device) { session in
            session.send(.hostCommand(HostCommandMessage(command: command)))
            try await Task.sleep(for: Self.flush)
            guard session.state == .connected else { throw Failure(message: "Lost the connection to \(device.name). Try again.") }
            return done
        }
    }

    /// Input only: no picture, sound or display change on the computer, and it neither takes the
    /// screen from another device nor needs Screen Recording there.
    private func withSession<T>(on device: SavedDevice, _ body: (ClientSession) async throws -> T) async throws -> T {
        // The first connection learns the computer's identity and pairs, which is for the person to see.
        guard device.hostPublicKey != nil else {
            throw Failure(message: "Connect to \(device.name) once in Casement on iPhone first.")
        }
        let session = ClientSession()
        defer { session.disconnect(endingSession: true) }
        session.connect(to: device, viewport: Viewport(widthPoints: 402, heightPoints: 874, scale: 3), inputOnly: true)
        try await waitUntilConnected(session, to: device)
        let result: T
        do { result = try await body(session) } catch {
            ConnectionHistory.recordHostLeft(for: device.id, goingAway: session.goingAway)
            throw error
        }
        ConnectionHistory.recordHostLeft(for: device.id, goingAway: session.goingAway)
        return result
    }

    private func waitUntilConnected(_ session: ClientSession, to device: SavedDevice) async throws {
        let answered = try await wait(Self.connectLimit) {
            switch session.state {
            case .connected, .pairingRequired, .failed, .handedOff: true
            default: session.lastFailure == .refused // the computer is up and Casement Host isn't
            }
        }
        switch session.state {
        case .connected: return
        case .pairingRequired: throw Failure(message: "\(device.name) no longer knows this iPhone. Pair again in Casement on iPhone.")
        case .failed where session.capabilities != nil && session.capabilities?.inputOnlySessions != true:
            throw Failure(message: "Update Casement Host on \(device.name).")
        case .failed(let message): throw Failure(message: message)
        default:
            throw Failure(message: answered ? "Casement Host isn't running on \(device.name)."
                                            : "Couldn't reach \(device.name). It may be asleep or off, or Tailscale may be off on your iPhone.",
                          isUnreachable: true)
        }
    }

    /// Checks `condition` until it holds or the time is up; returns whether it held.
    private func wait(_ limit: Duration, for condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    // MARK: Unlock

    /// The password is typed only at a lock screen the computer itself reports: at an unlocked
    /// desktop it would land in whatever app is in front.
    private func unlock(_ device: SavedDevice, ownerConfirmed: Bool) async throws -> String {
        // Saved passwords can be read only while the iPhone is unlocked.
        guard UIApplication.shared.isProtectedDataAvailable else {
            throw Failure(message: "Unlock your iPhone to unlock \(device.name).")
        }
        guard !AppLock.shared.isLocked else {
            throw Failure(message: "Casement is locked. Open it on your iPhone, then unlock \(device.name).")
        }
        // Face ID can't be asked for from the background; the watch's own check stands in for it.
        guard ownerConfirmed || !PasswordConfirmation.isRequired else {
            throw Failure(message: "Set a passcode on your Apple Watch to unlock \(device.name) from it.")
        }
        let password = DeviceSecrets.password(for: device)
        if device.platform == .windows {
            guard let password else { throw Failure(message: "Save your PC password in Casement on iPhone.") }
            return try await withSession(on: device) { try await unlockPC(device, password: password, through: $0) }
        }
        guard password != nil, DeviceSecrets.username(for: device) != nil else {
            throw Failure(message: "Save your Mac password and account name in Casement on iPhone.")
        }
        let earlier = ConnectionHistory.entry(for: device.id)
        do {
            return try await withSession(on: device) { try await unlockMac(device, through: $0) }
        } catch let failure as Failure where failure.isUnreachable {
            return try await logIn(to: device, earlier: earlier, unreachable: failure)
        }
    }

    /// A locked Mac takes the password through its own Screen Sharing (`ScreenSharingPassword`).
    private func unlockMac(_ device: SavedDevice, through session: ClientSession) async throws -> String {
        guard try await isLocked(session, device: device, settle: AutoUnlock.settle) else { return "\(device.name) is already unlocked" }
        // Keeps the lock's state fresh, so typing stops the moment the Mac unlocks.
        let watching = Task {
            while !Task.isCancelled {
                askForStatus(session)
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        defer { watching.cancel() }
        do {
            try await ScreenSharingPassword.type(for: device, atLockScreen: true) {
                await session.hostStatus?.isScreenLocked == true
            }
        } catch is CancellationError {
            try Task.checkCancellation()
            guard session.hostStatus?.isScreenLocked == false else {
                throw Failure(message: "Lost the connection to \(device.name). Try again.")
            }
        }
        return try await confirmUnlocked(session, device: device)
    }

    /// Casement Host doesn't answer, as at the login window after a restart. Screen Sharing answers
    /// the same way on a Mac that's logged in with Casement Host quit, so `LogInOffer`'s rule
    /// decides whether the password may be typed. It never goes to the home address from here: that
    /// takes the person's yes.
    private func logIn(to device: SavedDevice, earlier: ConnectionHistory.Entry?, unreachable: Failure) async throws -> String {
        let host = LogInOffer.carriedOver(lastReached: earlier?.hostLastReached, goingAway: earlier?.hostGoingAway, now: Date())
        guard !host.quit, LogInOffer.offers(hostSeenAgo: host.seenAgo) else { throw unreachable }
        do {
            try await ScreenSharingPassword.logIn(to: device)
        } catch is ScreenSharingPassword.HomeAddressAvailable {
            throw Failure(message: "Couldn't reach \(device.name) over Tailscale.")
        } catch let error as ScreenSharingTyper.TypeError {
            switch error {
            case .unreachable, .timedOut, .notScreenSharing: throw unreachable
            default: throw error
            }
        }
        return "Logging in to \(device.name)"
    }

    /// The same strokes as a session's own unlock (`ScreenSessionModel.typeAtLockScreen`), each
    /// sent only while the PC still says it's locked.
    private func unlockPC(_ device: SavedDevice, password: String, through session: ClientSession) async throws -> String {
        guard try await isLocked(session, device: device, settle: AutoUnlock.windowsSettle) else { return "\(device.name) is already unlocked" }
        // Its service may still be bringing a session Remote Desktop left back to the PC's screen.
        guard try await wait(.seconds(4), for: { session.hostStatus?.controlsSecureDesktop == true }) else {
            throw Failure(message: "Turn on “Control administrator prompts and apps” in Casement Host on \(device.name) to unlock it from here.")
        }
        let input = InputController()
        input.send = { [weak session] in session?.send($0) }
        func type(_ stroke: () -> Void, then pause: Duration) async throws -> Bool {
            guard session.state == .connected, let status = session.hostStatus, status.isScreenLocked,
                  status.controlsSecureDesktop == true else { return false }
            stroke()
            try await Task.sleep(for: pause)
            return true
        }
        var isTyping = try await type({ input.tapChord(keyCode: LockScreenTyping.wakeKey, modifiers: []) }, then: LockScreenTyping.wake)
        if isTyping {
            isTyping = try await type({
                input.tapChord(keyCode: 0x00, modifiers: .control)
                input.tapChord(keyCode: 0x33, modifiers: [])
            }, then: LockScreenTyping.afterClearing)
        }
        for character in password where isTyping {
            isTyping = try await type({ input.typeCharacters(String(character)) }, then: LockScreenTyping.betweenKeys)
        }
        if isTyping {
            try await Task.sleep(for: LockScreenTyping.waitBeforeReturn(for: password))
            _ = try await type({ input.tapChord(keyCode: 0x24, modifiers: []) }, then: Self.flush)
        }
        return try await confirmUnlocked(session, device: device)
    }

    /// Wake Display is also how an input-only session has a Mac look at its lock again: its status
    /// monitor runs only for sessions with a picture.
    private func askForStatus(_ session: ClientSession) {
        session.wakeDisplay()
    }

    /// Whether the computer is at its lock screen, once its display is awake and the answer has
    /// held for `settle` (a Mac's display sleep can report a lock that is gone a moment later).
    private func isLocked(_ session: ClientSession, device: SavedDevice, settle: Duration) async throws -> Bool {
        askForStatus(session)
        try await Task.sleep(for: settle)
        askForStatus(session)
        try await Task.sleep(for: Self.flush)
        guard try await wait(.seconds(2), for: { session.hostStatus != nil }), let status = session.hostStatus else {
            throw Failure(message: "\(device.name) didn't say whether it's locked. Try again.")
        }
        return status.isScreenLocked
    }

    private func confirmUnlocked(_ session: ClientSession, device: SavedDevice) async throws -> String {
        for _ in 0..<10 {
            if session.hostStatus?.isScreenLocked == false { return "Unlocked \(device.name)" }
            askForStatus(session)
            try await Task.sleep(for: .milliseconds(500))
        }
        guard session.hostStatus?.isScreenLocked == false else {
            throw Failure(message: "\(device.name) is still locked. Check its password in Casement on iPhone.")
        }
        return "Unlocked \(device.name)"
    }

    /// WatchConnectivity's reply block may be called from any thread, once.
    private nonisolated struct Reply: @unchecked Sendable {
        let handler: ([String: Any]) -> Void
        func send(_ answer: [String: Any]) { handler(answer) }
    }
}

extension WatchBridge: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: (any Error)?) {
        Task { @MainActor in push() }
    }

    /// A watch was paired, or Casement was installed on it.
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in push() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    /// The person moved to another Apple Watch.
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        let reply = Reply(handler: replyHandler)
        guard let request = WatchBridgeCoding.request(from: message) else {
            // A newer watch app than this one.
            reply.send(WatchBridgeCoding.encode(WatchCommandResult(ok: false, message: "Update Casement on your iPhone.")))
            return
        }
        Task { @MainActor in await answer(request, reply: reply) }
    }
}
#endif
