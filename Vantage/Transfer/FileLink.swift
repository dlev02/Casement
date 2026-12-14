import Foundation
import Network
import Observation
import VantageCore
import os

/// The file side of one Mac: its transfer queue (`files`) and the file channel that moves it.
///
/// The channel comes from the Mac's screen session while one is connected (its token), or else
/// from a files-only session this opens itself (`ClientFeatures.filesOnly`: authenticate, take a
/// token, attach the file channel, and keep that primary open beside it). On a Mac that says
/// `HostCapabilities.filesOnlySessions` the channel outlives the screen: Disconnect leaves the
/// screen, the files keep moving, and the link closes once nothing has moved for `idleTimeout`.
/// A dropped channel comes back through a files-only session while there is still work (or a
/// screen), and cut-off files resume. A Mac without it keeps the old rule: the channel lives and
/// dies with the screen session, which reconnects both.
@MainActor
@Observable
final class FileLink {
    enum Phase: Equatable {
        case idle
        case connecting
        case connected
        /// Gave up; the reason is also on the files that were waiting.
        case unavailable(String)
    }

    let files: FileTransferController
    private(set) var device: SavedDevice?
    private(set) var phase: Phase = .idle
    /// What the Mac said last: it keeps file channels after sessions end and takes files-only
    /// sessions. Nil until a session with it has authenticated.
    private(set) var macKeepsFiles: Bool?
    /// A screen and several window scenes can share one device's queue. Ending one
    /// shouldn't stop the others receiving files or change their reconnect behavior.
    private var sessions: [ObjectIdentifier: ScreenState] = [:]
    var screen: ScreenState {
        if sessions.values.contains(.connected) { return .connected }
        return sessions.isEmpty ? .none : .reconnecting
    }
    enum ScreenState: Equatable { case none, connected, reconnecting }
    private var screenConnected: Bool { screen == .connected }

    /// Nothing moving, nothing queued, no screen: close after this long.
    var idleTimeout: Duration = .seconds(30)
    /// Attempts to reach the Mac for queued files before they fail (about three minutes).
    var maxAttempts = 16
    /// A Mac without `filesOnlySessions` dropped the screen session's file channel after it had
    /// been up a while: drop the session too, so both come back together.
    var onLegacyChannelLost: (() -> Void)?

    private let identity: DeviceIdentity
    private let clientName: String
    private let clientModel: String
    private let log = Log(.files)
    private var engine: FileTransferEngine?
    private var linkTask: Task<Void, Never>?
    private var primary: MessageChannel?

    /// A files-only session verified the host's key: the saved device should remember it
    /// (`DeviceStore.recordHostKey`), as the session screen does for a screen session.
    var onHostKeyVerified: ((SavedDevice, Data) -> Void)?

    init(files: FileTransferController, identity: DeviceIdentity, clientName: String, clientModel: String) {
        self.files = files
        self.identity = identity
        self.clientName = clientName
        self.clientModel = clientModel
        files.onWork = { [weak self] in self?.ensureConnected() }
    }

    /// The Mac's latest address and name (the saved device can be edited or synced).
    func update(_ device: SavedDevice) {
        self.device = device
    }

    var macName: String { device?.name ?? "the Mac" }
    /// Files can move without opening the screen (the Mac said so, or hasn't said otherwise yet).
    var canSendWithoutScreen: Bool { macKeepsFiles != false }
    var isConnected: Bool { engine != nil }

    // MARK: Screen session

    /// The screen session authenticated. `token` is its file channel ticket, if it got one.
    /// `endpoint` is where the session's connection went (its resolved address), `keys` the
    /// session's when it's encrypted: the file channel is sealed too then.
    func screenDidConnect(_ id: ObjectIdentifier, token: Data?, capabilities: HostCapabilities?, endpoint: NWEndpoint, keys: SessionKeys?) {
        sessions[id] = .connected
        macKeepsFiles = capabilities?.filesOnlySessions == true
        guard capabilities?.fileTransfer == true else {
            files.failWaiting("The Mac's Casement Host can't receive files. Update Casement Host on the Mac.")
            return
        }
        // One channel at a time: one that outlived an earlier screen session carries on.
        guard linkTask == nil, let token else { return }
        start { link in await link.runScreenChannel(token: token, endpoint: endpoint, keys: keys) }
    }

    /// The screen session ended. On a Mac that keeps files the channel stays for whatever is
    /// still moving; otherwise it goes with the screen.
    func screenDidEnd(_ id: ObjectIdentifier) {
        guard sessions.removeValue(forKey: id) != nil, !screenConnected else { return }
        if macKeepsFiles != true { close() }
    }

    /// The screen session dropped and is reconnecting. An older Mac's channel goes with it and
    /// the files wait for the session's next one.
    func screenDidDrop(_ id: ObjectIdentifier) {
        guard sessions[id] == .connected else { return }
        sessions[id] = .reconnecting
        guard !screenConnected else { return }
        if macKeepsFiles != true { close() }
    }

    // MARK: Files-only

    /// Makes sure queued files have a way to the Mac: the channel that's up, the screen
    /// session's, or a files-only session of their own.
    func ensureConnected() {
        guard linkTask == nil, files.hasPendingWork else { return }
        if macKeepsFiles == false {
            // An older Mac only takes files over a screen session; that session connects them.
            if screen == .none { files.failWaiting("Update Casement Host on \(macName) to send files without opening its screen.") }
            return
        }
        guard device != nil else { return }
        start { link in await link.runFilesOnly() }
    }

    /// Back in the foreground: anything waiting tries again straight away.
    func retryNow() {
        if case .unavailable = phase { phase = .idle }
        ensureConnected()
    }

    /// Stops moving files for now (the app is about to be suspended): the channel closes, both
    /// sides keep their partial files, and `retryNow` picks everything up where it stopped.
    func pause() {
        log.info("pausing file transfers with \(self.macName, privacy: .private)")
        close()
    }

    /// Closes the channel (and a files-only session's primary). Files still queued wait.
    func close() {
        linkTask?.cancel()
        linkTask = nil
        if let engine {
            self.engine = nil
            files.detach(engine)
            Task { await engine.close() }
        }
        if let primary {
            self.primary = nil
            Task { await primary.close() }
        }
        if phase == .connected || phase == .connecting { phase = .idle }
    }

    private func start(_ body: @escaping @MainActor (FileLink) async -> Void) {
        linkTask = Task { [weak self] in
            guard let self else { return }
            await body(self)
            // Ending on its own (not through `close`): let the next request start fresh.
            if !Task.isCancelled { self.linkTask = nil }
        }
    }

    /// The screen session's channel. On a Mac that keeps files, losing it while the screen is up
    /// or files are waiting falls through to a files-only session.
    private func runScreenChannel(token: Data, endpoint: NWEndpoint, keys: SessionKeys?) async {
        phase = .connecting
        let opened = ContinuousClock.now
        await runChannel(token: token, endpoint: endpoint, keys: keys, isFilesOnly: !screenConnected)
        guard !Task.isCancelled else { return }
        if macKeepsFiles == true {
            if screenConnected || files.hasPendingWork { await runFilesOnly() } else { phase = .idle }
        } else {
            phase = .idle
            if screenConnected, ContinuousClock.now - opened > .seconds(10) {
                log.error("file channel dropped mid-session; reconnecting the session")
                onLegacyChannelLost?()
            } else if screenConnected {
                log.error("the Mac closed the file channel; file transfer is off until the next connection")
            }
        }
    }

    /// Files-only sessions, again with backoff after each drop, for as long as there's something
    /// to move (or a screen session to receive for).
    private func runFilesOnly() async {
        var attempt = 0
        while !Task.isCancelled, screenConnected || files.hasPendingWork, let device {
            phase = .connecting
            do {
                let session = try await FilesOnlySession.open(to: device, identity: identity, clientName: clientName, clientModel: clientModel)
                guard !Task.isCancelled else { await session.primary.close(); return }
                guard session.capabilities?.filesOnlySessions == true, session.capabilities?.fileTransfer == true, let token = session.token else {
                    await session.primary.close()
                    macKeepsFiles = false
                    let reason = "Update Casement Host on \(device.name) to send files without opening its screen."
                    files.failWaiting(reason)
                    phase = .unavailable(reason)
                    return
                }
                macKeepsFiles = true
                onHostKeyVerified?(device, session.hostPublicKey)
                primary = session.primary
                let opened = ContinuousClock.now
                await runChannel(token: token, endpoint: session.endpoint, keys: session.keys, isFilesOnly: !screenConnected)
                if let primary { self.primary = nil; await primary.close() }
                if ContinuousClock.now - opened > .seconds(10) { attempt = 0 }
            } catch let failure as FilesOnlySession.Failure {
                files.failWaiting(failure.message(macName: device.name))
                phase = .unavailable(failure.message(macName: device.name))
                return
            } catch {
                log.error("couldn't reach the Mac for files: \(error.localizedDescription, privacy: .public)")
            }
            guard !Task.isCancelled, screenConnected || files.hasPendingWork else { break }
            attempt += 1
            guard attempt <= maxAttempts || screenConnected else {
                let reason = "Couldn't reach \(device.name). Check that Casement Host and Tailscale are running on both devices."
                files.failWaiting(reason)
                phase = .unavailable(reason)
                return
            }
            do { try await Task.sleep(for: .seconds(min(pow(1.6, Double(attempt)), 15))) } catch { return }
        }
        if !Task.isCancelled { phase = .idle }
    }

    /// Opens the file channel with `token`, runs it until it closes (or goes idle), and hands the
    /// queue back. Uses `.responsiveData` when no live screen stream is active so files-only
    /// transfers saturate the link instead of throttling behind LEDBAT `.background`.
    private func runChannel(token: Data, endpoint: NWEndpoint, keys: SessionKeys?, isFilesOnly: Bool) async {
        let parameters = VantageNetwork.bulkParameters(serviceClass: isFilesOnly ? .responsiveData : .background)
        let connection = NWConnection(to: endpoint, using: parameters)
        let channel = MessageChannel(connection: connection, label: "vantage.client.files", maxBufferedMessages: 64)
        do {
            try await channel.start()
            try await channel.send(.attachMedia(AttachMedia(sessionToken: token)))
            // The attach goes as it is (the host needs the token to know the keys); everything
            // after it is sealed with keys only this session's two ends can work out.
            if let keys { await channel.encrypt(with: keys.fileChannelKeys(token: token)) }
        } catch {
            log.error("file channel didn't open: \(error.localizedDescription, privacy: .public)")
            await channel.close()
            return
        }
        guard !Task.isCancelled else { await channel.close(); return }
        let engine = FileTransferEngine(channel: channel, role: .client, configuration: files.configuration)
        self.engine = engine
        phase = .connected
        files.attach(engine)
        let idle = Task { [weak self] in await self?.closeWhenIdle(engine) }
        await withTaskCancellationHandler {
            await engine.run()
        } onCancel: {
            Task { await engine.close() }
        }
        idle.cancel()
        files.detach(engine)
        if self.engine === engine { self.engine = nil }
    }

    /// Closes the channel once there's no screen and nothing has moved or waited for
    /// `idleTimeout`.
    private func closeWhenIdle(_ engine: FileTransferEngine) async {
        let step = min(idleTimeout / 4, .seconds(2))
        var idleSince: ContinuousClock.Instant?
        while !Task.isCancelled {
            do { try await Task.sleep(for: step) } catch { return }
            let busy = await engine.isBusy
            guard screen == .none, !files.hasPendingWork, !busy else { idleSince = nil; continue }
            let since = idleSince ?? .now
            idleSince = since
            if ContinuousClock.now - since >= idleTimeout {
                log.info("closing the file channel to \(self.macName, privacy: .private): nothing to move")
                await engine.close()
                return
            }
        }
    }
}

/// A files-only session's handshake: `hello` with `features.filesOnly`, the challenge signed,
/// and the host's answer. Never sends a pairing code; a Mac that doesn't know this iPad yet says
/// so, and the user pairs by opening its screen once.
enum FilesOnlySession {
    struct Opened {
        let primary: MessageChannel
        let token: Data?
        let capabilities: HostCapabilities?
        /// Where the session's connection went, for its file channel.
        let endpoint: NWEndpoint
        /// The session's keys when it's encrypted (the local network).
        let keys: SessionKeys?
        /// The host's verified key, for the saved device to remember.
        let hostPublicKey: Data
    }

    enum Failure: Error, Equatable {
        case pairingRequired
        case incompatible
        case refused(String)

        func message(macName: String) -> String {
            switch self {
            case .pairingRequired: "Open \(macName) once in Casement to pair it, then send again."
            case .incompatible: "Update Casement Host on \(macName)."
            case .refused(let message): message
            }
        }
    }

    /// Over the local network first when the Mac is advertising there, then its saved address.
    @MainActor
    static func open(to device: SavedDevice, identity: DeviceIdentity, clientName: String, clientModel: String,
                     timeout: Duration = .seconds(15)) async throws -> Opened {
        let address = try ConnectionAddress(host: device.host, port: String(device.port))
        guard let port = NWEndpoint.Port(rawValue: address.port) else { throw ConnectionAddress.AddressError.invalidPort }
        var saved = device
        saved.host = address.host
        let routes = HostRoute.candidates(for: saved, port: port)
        for route in routes.dropLast() {
            if let opened = try? await open(route, to: device, identity: identity, clientName: clientName, clientModel: clientModel,
                                            timeout: route.connectTimeout) {
                return opened
            }
        }
        return try await open(routes[routes.count - 1], to: device, identity: identity, clientName: clientName, clientModel: clientModel,
                              timeout: timeout)
    }

    @MainActor
    private static func open(_ route: HostRoute, to device: SavedDevice, identity: DeviceIdentity, clientName: String, clientModel: String,
                             timeout: Duration) async throws -> Opened {
        let channel = MessageChannel(connection: NWConnection(to: route.endpoint, using: VantageNetwork.tcpParameters()),
                                     label: "vantage.client.filesOnly")
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            await channel.close()
        }
        defer { timer.cancel() }
        do {
            try await channel.start()
            let rules: HostRoute.Rules
            do {
                rules = try route.rules(on: HostRoute.pathReach(of: channel))
            } catch {
                throw Failure.refused(error.message(deviceName: device.name, host: device.hostNoun))
            }
            if device.hostPublicKey == nil, !rules.mayLearnKey { throw Failure.pairingRequired }
            let exchange = ClientHandshake(clientPublicKey: identity.publicKeyData, offersEncryption: rules.offersEncryption,
                                           requiresEncryption: rules.requiresEncryption)
            try await channel.send(.hello(exchange.prepare(Hello(clientName: clientName, deviceModel: clientModel, appVersion: "1.0",
                                                                 clientPublicKey: identity.publicKeyData, supportedCodecs: [],
                                                                 maxDecodeWidth: 0, maxDecodeHeight: 0, viewport: nil,
                                                                 features: ClientFeatures(fileTransfer: true, filesOnly: true)))))
            let first = try await channel.receive()
            if case .authResult(let result)? = first, result.status == .versionMismatch { throw Failure.incompatible }
            guard case .challenge(let challenge)? = first else { throw ClientHandshakeError.badHandshake }
            let hostKey: Data
            do {
                hostKey = try exchange.verify(challenge, expected: device.hostPublicKey)
            } catch HostIdentityCheck.Failure.unsigned {
                throw Failure.incompatible
            } catch let failure as HostIdentityCheck.Failure {
                throw Failure.refused(failure.message(deviceName: device.name, host: device.hostNoun))
            }
            // As a screen session does: no signature for a never-seen computer that proves another
            // saved computer's identity.
            if device.hostPublicKey == nil, let owner = SavedIdentities.shared.owner(of: hostKey, otherThan: device.id) {
                throw Failure.refused(SavedIdentities.refusal(name: device.name, owner: owner))
            }
            let signature = try identity.sign(exchange.transcript(for: challenge, purpose: .files))
            let keys = try exchange.sessionKeys(for: challenge)
            if let keys { await channel.encrypt(with: keys) }
            try await channel.send(.authenticate(Authenticate(signature: signature)))
            guard case .authResult(let result)? = try await channel.receive() else { throw ClientHandshakeError.badHandshake }
            switch result.status {
            case .ok:
                return Opened(primary: channel, token: result.sessionToken, capabilities: result.capabilities,
                              endpoint: channel.remoteEndpoint ?? route.endpoint, keys: keys, hostPublicKey: hostKey)
            case .pairingRequired, .badPairingCode:
                throw Failure.pairingRequired
            case .versionMismatch:
                throw Failure.incompatible
            case .denied, .badSignature:
                throw Failure.refused(result.message ?? "\(device.hostNoun.theCapitalized) refused the connection.")
            }
        } catch {
            await channel.close()
            throw error
        }
    }
}
