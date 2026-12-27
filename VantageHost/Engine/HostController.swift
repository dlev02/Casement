import AppKit
import Foundation
import Network
import Observation
import SystemConfiguration
import VantageCore
import os

/// Top-level host runtime: owns the identity, trust store, listener, and active sessions.
/// Observable so the menu bar UI can reflect live status.
@MainActor
@Observable
final class HostController {
    enum Status: Equatable {
        case idle
        case listening
        case connected(clientCount: Int)
        case error(String)
    }

    private let log = Log(.controller)
    private let identity: DeviceIdentity
    let trust = TrustStore()
    /// Settings › Devices › Pair My Devices Automatically (Apple Account pairing).
    let accountPairing: AccountPairingHost
    /// The real Mac or the synthetic stand-ins, chosen once here and handed to every session.
    let environment: HostEnvironment
    private let listener = TailscaleListener(port: HostOptions.shared.port)
    private var sessions: [HostSession] = []
    /// Files-only sessions (Send Files from the iPad's device list): authenticated, no screen.
    private var fileSessions: [HostSession] = []
    /// Tokens a session's second (file) connection presents to join it.
    private let attachTokens = AttachTokenRegistry<HostSession>()
    /// One screen at a time: a device signing in for the screen takes it from any other.
    private let screenHandoff = ScreenHandoff()
    /// Connected clients with a file channel, most recent last.
    private(set) var fileChannels: [HostFileChannel] = []
    /// Files moving this run (both ways), newest last, for the menu.
    private(set) var transfers: [HostTransfer] = []
    /// Notifications, the on-screen notice, Finder, and Dock progress for files as they move.
    private let arrivals = FileArrivals()
    let loginItem = LoginItem()
    /// Settings › Agents: agents on this Mac using it through the local endpoint.
    let agents: AgentService
    /// Settings › General › Keep This Mac Awake, for as long as the app runs.
    let keepAwake = KeepAwake()
    private var displayObservers: [any NSObjectProtocol] = []

    private(set) var status: Status = .idle
    /// Why the listener isn't taking connections, while it isn't; cleared the moment one is ready.
    private var listenerError: String?
    /// The one retry of a failed listener waiting to run, and how long the next one waits.
    private var listenerRetry: Task<Void, Never>?
    private var listenerRetryDelay: Duration = HostController.firstListenerRetry
    static let firstListenerRetry: Duration = .seconds(1)
    static let maxListenerRetry: Duration = .seconds(30)
    private(set) var tailscaleRunning = false
    private(set) var tailscaleSelfName: String = ""
    private(set) var hasScreenPermission = false
    private(set) var hasInputPermission = false
    /// The user has asked for Screen Recording since launch (Allow…), so if it's still missing,
    /// the UI explains the stale-entry fix (`HostPermission.staleEntryHelp`).
    private(set) var askedForScreenPermission = false
    /// The same for Accessibility.
    private(set) var askedForInputPermission = false
    private(set) var trustedClients: [TrustStore.TrustedClient] = []
    private(set) var readiness: Readiness.Report?
    /// The code on show, until it's used, burned, withdrawn (Done), or its ten minutes run out.
    private(set) var pairingCode: String?
    /// When `pairingCode` stops working; nil for a fixed DEBUG code, which never expires.
    private(set) var pairingCodeExpiresAt: Date?
    /// The pairing link shown beside the code as a QR code (and behind Copy Link): this Mac's key
    /// and a one-time secret, so a device can pair without Tailscale.
    private(set) var pairingLink: PairingLink?
    private var pairingExpiryTask: Task<Void, Never>?
    /// A device that paired a moment ago, for a short "Paired with ⟨name⟩" in the menu.
    private(set) var recentlyPaired: String?
    private var recentlyPairedTask: Task<Void, Never>?
    private var trustLoaded = false
    /// Who is watching right now: screen sessions that got past authentication, oldest first.
    private(set) var connectedDevices: [ConnectedDevice] = []
    /// Each connected device's live numbers, by `ConnectedDevice.id`; filled only while the menu
    /// is open (`followSessionStats`), empty otherwise.
    private(set) var sessionStats: [ObjectIdentifier: HostSessionStats] = [:]
    /// `sessionStats` has been sampled at least once since the menu opened.
    private(set) var sessionStatsSampled = false
    /// Whether a pairing code can be shown: open, paused after wrong codes, or locked until
    /// someone here chooses Allow Pairing Again (`PairingLockout`, kept by `TrustStore`).
    private(set) var pairingLockout: PairingLockout.State = .open
    private var pairingPauseTask: Task<Void, Never>?
    /// When a device last went away (a screen, a files-only session, a file channel), for the
    /// updater's quiet period: availability checks don't count.
    private(set) var lastConnectionEndedAt: Date?
    /// A FileVault unlock key is waiting for the next restart, so don't ask again.
    private(set) var safeRestartStaged = false
    /// True when a Casement virtual display (native or BetterDisplay fallback) is still active
    /// while no session holds it.
    private(set) var canRestoreDisplay = false

    /// This Mac's name as Sharing settings has it ("Alex's MacBook Pro"); never `Host.current()`,
    /// which can block on DNS.
    let computerName = readComputerName()

    private static func readComputerName() -> String {
        if HostOptions.shared.syntheticCapture, let name = HostOptions.shared.syntheticName { return name }
        if HostOptions.shared.demoNames { return "Studio" }
        return (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "This Mac"
    }

    /// The composition root: a synthetic host (`--synthetic-capture`) gets a pretend display,
    /// test pattern and chime and never touches the real displays, input or permissions; a real
    /// host gets the Mac.
    private static func makeEnvironment(hostName: String, agents: AgentService) -> HostEnvironment {
        var environment = makeEnvironment(hostName: hostName, agentDesktopPicture: agents.syntheticDesktop?.picture())
        environment.agents = agents.hub
        return environment
    }

    private static func makeEnvironment(hostName: String, agentDesktopPicture: CGImage?) -> HostEnvironment {
        let options = HostOptions.shared
        let files: @Sendable () -> FileDestination = {
            let store = HostFileStore.current
            return FileDestination(directory: store.directory, configuration: store.configuration)
        }
        let captureFailsFor = options.captureFailsForSeconds.map { Duration.seconds($0) }
        if options.syntheticCapture {
            return SyntheticHostEnvironment.make(hostName: hostName, platform: options.platform, model: options.syntheticModel,
                                                 display: FakeDisplay(asleep: options.fakeDisplaySleep),
                                                 // With agents on, the device watches the pretend desktop they work on.
                                                 picture: SyntheticHostEnvironment.loadPicture(atPath: options.syntheticImage)
                                                    ?? (options.agentsForTesting ? agentDesktopPicture : nil),
                                                 refreshRate: options.syntheticRefresh, fitsDisplay: options.syntheticFitsDisplay,
                                                 fileDestination: files, resumeFolder: { ResumeFolders.shared.folder(for: $0) },
                                                 captureFailsFor: captureFailsFor,
                                                 apps: SyntheticApps(cycleEvery: options.syntheticAppCycleSeconds.map { .seconds($0) }),
                                                 textFocusOnClick: options.syntheticTextFocus, prompt: options.syntheticPrompt,
                                                 touch: options.touchTest)
        }
        return MacHostEnvironment.make(hostName: hostName, platform: options.platform, allowsSelfCurtain: options.allowsSelfCurtain,
                                       fileDestination: files, captureFailsFor: captureFailsFor)
    }

    var fingerprint: String { identity.fingerprint }
    /// A screen session is up (files-only sessions live in `fileSessions` and never count): the
    /// restart guard and "is this Mac being watched" (`FileArrivals.isViewedRemotely`) go by it.
    var hasConnectedClients: Bool { !connectedDevices.isEmpty }
    /// What an unattended update waits for: sessions of any kind, file channels, moving or paused
    /// files, and a pairing code on show. Whether a window is open is the updater's to add.
    var updateActivity: UpdateActivity {
        UpdateActivity(connections: sessions.count + fileSessions.count + fileChannels.count,
                       activeTransfers: transfers.filter(\.isActive).count,
                       showingPairingCode: pairingCode != nil)
    }
    /// Sessions that said hello and haven't finished signing in. Each has `HostSession.handshakeLimit`
    /// to do so; past this many at once, new ones are turned away rather than buffered.
    private var pendingHandshakes: Set<ObjectIdentifier> = []
    static let maxPendingHandshakes = 8
    /// Connections accepted that haven't said what they are yet, capped in total and per address.
    private var greeting = GreetingGate()
    /// How long a new connection has to send its first message.
    static let helloLimit: Duration = .seconds(5)
    /// The largest frame a connection may send before it has signed in (a hello is well under 4 KB).
    static let preAuthFrameLimit: UInt32 = 64 * 1024

    init() {
        self.identity = Self.loadIdentity()
        let agents = AgentService()
        self.agents = agents
        self.environment = Self.makeEnvironment(hostName: Self.readComputerName(), agents: agents)
        agents.attach(makeInputSink: environment.makeInputSink)
        self.accountPairing = AccountPairingHost(trust: trust, hostKey: identity.publicKeyData)
        trust.onChange = { [weak self] in
            Task { @MainActor in self?.refreshTrusted() }
        }
        trust.onPairingCodeCleared = { [weak self] in
            Task { @MainActor in self?.pairingCodeCleared() }
        }
        trust.onPairingLockoutChanged = { [weak self] state, started in
            Task { @MainActor in self?.pairingLockoutChanged(state, started: started) }
        }
        trust.onPairedThroughAccount = { name in
            Task { @MainActor in HostNotifications.shared.pairedThroughAccount(name) }
        }
        accountPairing.start(name: computerName)
        LogFile.shared.keepOut([computerName], from: "this Mac")
        #if DEBUG
        if let fingerprint = HostOptions.shared.removeDeviceAtLaunch { trust.revoke(fingerprint: fingerprint) }
        #endif
        arrivals.isViewedRemotely = { [weak self] in self?.hasConnectedClients ?? false }
        arrivals.onCancel = { [weak self] id in self?.cancelTransfer(id) }
        refreshTrusted()
        refreshPermissions()
        refreshTailscale()
        refreshReadiness()
        pairingLockoutChanged(trust.pairingLockoutState(), started: false)
    }

    private static func loadIdentity() -> DeviceIdentity {
        #if DEBUG
        // An update test host is signed for the test and replaces itself: it stays out of the Keychain.
        if (HostOptions.shared.syntheticCapture && HostOptions.shared.updateFeed != nil) || HostOptions.shared.allowsSelfCurtain { return DeviceIdentity() }
        // A synthetic host never touches the Keychain: an unsigned build would raise a prompt and
        // hang on it. Its key lives in a file of its own, the same across launches.
        // `--fresh-identity` gives this launch a throwaway key, so a device that saved the shared one
        // meets it as a new computer.
        if HostOptions.shared.syntheticCapture {
            return HostOptions.shared.freshIdentity ? DeviceIdentity() : SyntheticHostEnvironment.loadOrCreateIdentity()
        }
        #endif
        let keychain = KeychainStore(service: "com.benjaminlevinson.vantage.host")
        return (try? keychain.loadOrCreateIdentity()) ?? DeviceIdentity()
    }

    func start() {
        #if DEBUG
        if HostOptions.shared.virtualHID { VirtualHIDProbe.run() }
        if let script = HostOptions.shared.inputScript {
            InputEventLog.startIfRequested()
            InputScript.run(script)
        }
        #endif
        refreshPermissions()
        refreshTailscale()
        monitorPermissions()
        observeDisplayChanges()
        if !HostOptions.shared.syntheticCapture {
            Task {
                await VirtualDisplayManager.shared.setStateObserver { [weak self] lingering in
                    Task { @MainActor in self?.canRestoreDisplay = lingering }
                }
            }
        }
        ScreenCurtain.shared.onWindowsChanged = { [weak self] in
            let sessions = self?.sessions ?? []
            await withTaskGroup(of: Void.self) { group in
                for session in sessions {
                    group.addTask { await session.curtainWindowsChanged() }
                }
            }
        }
        listener.onAccept = { [weak self] connection in
            Task { @MainActor in self?.accept(connection) }
        }
        listener.onStateChange = { [weak self] source, state in
            Task { @MainActor in self?.handleListenerState(state, from: source) }
        }
        startListener()
        agents.start()
    }

    private func startListener() {
        removeReadyFile()
        listener.localAdvertisement = acceptsLocalNetwork
            ? TailscaleListener.LocalAdvertisement(fingerprint: identity.fingerprint, platform: environment.platform)
            : nil
        do {
            try listener.start()
            if status == .idle { status = .listening }
        } catch {
            listenerError = error.localizedDescription
            refreshStatus()
            log.error("listener failed: \(error)")
            retryListener()
        }
    }

    /// The menu's status: the listener's failure while there is one, otherwise the devices
    /// connected or none. Issue #48 saw "Can't accept connections" on a host that was listening:
    /// a listener that recovered used to clear the error only when no device was connected, and a
    /// replaced listener's late failure could set it again over the one now listening.
    private func refreshStatus() {
        guard status != .idle else { return }
        if let listenerError {
            status = .error(listenerError)
        } else {
            status = connectedDevices.isEmpty ? .listening : .connected(clientCount: connectedDevices.count)
        }
    }

    /// Starts the listener again after a wait that doubles from 1 s to 30 s while it keeps
    /// failing (a port still held by a host that just quit or crashed frees itself). One at a time.
    private func retryListener() {
        guard listenerRetry == nil else { return }
        let delay = listenerRetryDelay
        listenerRetryDelay = min(listenerRetryDelay * 2, Self.maxListenerRetry)
        log.info("starting the listener again in \(delay.components.seconds) s")
        listenerRetry = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.listenerRetry = nil
            guard self.status != .idle else { return }
            self.listener.stop()
            self.startListener()
        }
    }

    /// Settings → General → Local and VPN Connections: devices that already paired (or bring the
    /// pairing link on show) may also connect over this Mac's local network, a cable or the
    /// person's own VPN, encrypted end to end by Casement, and the Mac advertises itself on the
    /// local network over Bonjour. Off by default.
    var localNetworkEnabled: Bool = UserDefaults.standard.bool(forKey: HostController.localNetworkKey) {
        didSet {
            guard localNetworkEnabled != oldValue else { return }
            UserDefaults.standard.set(localNetworkEnabled, forKey: Self.localNetworkKey)
            restartListener()
        }
    }
    static let localNetworkKey = "vantage.localNetwork"
    /// The setting, or DEBUG `--local-network` for a test host (which never writes the setting).
    private var acceptsLocalNetwork: Bool { localNetworkEnabled || HostOptions.shared.localNetwork }

    /// Picks up a changed Local Network setting. Sessions already open carry on.
    private func restartListener() {
        guard status != .idle else { return }
        listener.stop()
        startListener()
    }

    /// The sessions to tell why Casement Host is going away (`sayGoingAway(_:to:)`).
    var sessionsToSayGoodbyeTo: [HostSession] { sessions }

    /// Tells every screen session why Casement Host is going away, waiting at most half a second:
    /// the app is quitting, and a dead connection mustn't hold the quit up. Off the main actor:
    /// while AppKit waits for `terminateLater`'s answer it runs a modal loop that doesn't run
    /// main-actor work.
    nonisolated static func sayGoingAway(_ reason: HostGoingAway, to sessions: [HostSession]) async {
        guard !sessions.isEmpty else { return }
        Log(.controller).info("going away: \(reason.rawValue, privacy: .public); telling \(sessions.count) session(s)")
        let once = OSAllocatedUnfairLock(initialState: false)
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            let finish: @Sendable () -> Void = { if once.withLock({ let first = !$0; $0 = true; return first }) { finished.resume() } }
            Task.detached {
                await withTaskGroup(of: Void.self) { group in
                    for session in sessions { group.addTask { await session.sayGoingAway(reason) } }
                }
                finish()
            }
            Task.detached {
                try? await Task.sleep(for: .milliseconds(500))
                finish()
            }
        }
    }

    func stop() {
        agents.stop()
        keepAwake.release()
        removeReadyFile()
        listener.stop()
        listenerRetry?.cancel()
        listenerRetry = nil
        sessions.removeAll()
        fileSessions.removeAll()
        for channel in fileChannels { Task { await channel.engine.close() } }
        status = .idle
    }

    func refreshReadiness() {
        Task.detached {
            let report = Readiness.probe()
            await MainActor.run { self.readiness = report }
        }
    }

    /// Display wake / reconfiguration: rebuild capture on every active session.
    private func observeDisplayChanges() {
        guard displayObservers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        displayObservers.append(workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.restartSessions() }
        })
        displayObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.restartSessionsIfDisplayChanged() }
        })
    }

    private func restartSessions() {
        for session in sessions {
            Task { await session.restartCapture() }
        }
    }

    private func restartSessionsIfDisplayChanged() {
        for session in sessions {
            Task { await session.restartCaptureIfDisplayChanged() }
        }
    }

    var canRestartSafely: Bool {
        readiness?.fileVaultOn == true && readiness?.authRestartSupported == true
    }

    /// Menu-bar "Restart Safely…": stage the unlock key, then let the user restart the usual way so
    /// every app gets to save first.
    func restartSafely() {
        guard SafeRestartPrompt.run(explanation: SafeRestart.promptExplanation) else { return }
        safeRestartStaged = true
        if SafeRestart.requestRestart() { return }
        let done = NSAlert()
        done.messageText = "Ready to Restart"
        done.informativeText = "Choose Restart from the Apple menu now. FileVault will unlock by itself for this one restart, and the Mac will come back at the login window."
        done.addButton(withTitle: "OK")
        NSApp.activate()
        done.runModal()
    }

    /// Shows a fresh code, replacing any old one, and hides it when its ten minutes are up. While
    /// pairing is paused or locked there's no code, and the menu says why.
    func generatePairingCode() {
        guard let code = trust.newPairingCode() else {
            pairingLockoutChanged(trust.pairingLockoutState(), started: false)
            return
        }
        pairingCode = code
        updatePairingLink()
        pairingExpiryTask?.cancel()
        guard HostOptions.shared.fixedPairingCode == nil else {
            pairingCodeExpiresAt = nil
            return
        }
        let expiry = Date().addingTimeInterval(TrustStore.pairingLifetime)
        pairingCodeExpiresAt = expiry
        pairingExpiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(expiry.timeIntervalSinceNow)) } catch { return }
            self?.cancelPairingCode()
        }
    }

    /// Done, or the code ran out: it stops working on the spot, not just off the screen.
    func cancelPairingCode() {
        trust.cancelPairingCode()
        pairingCodeCleared()
    }

    private func pairingCodeCleared() {
        // A new code may have replaced the one that cleared.
        guard trust.currentPairingCode == nil else { return }
        pairingCode = nil
        pairingCodeExpiresAt = nil
        pairingLink = nil
        pairingExpiryTask?.cancel()
        pairingExpiryTask = nil
    }

    /// Builds the link for the code on show: this Mac's key, name, port and tailnet name, and, while
    /// Local and VPN Connections is on, its own private addresses (filled in a moment later).
    private func updatePairingLink() {
        guard let current = trust.currentPairingLink else {
            pairingLink = nil
            return
        }
        var link = PairingLink(hostPublicKey: identity.publicKeyData, id: current.id, secret: current.secret, name: computerName,
                               platform: environment.platform, port: HostOptions.shared.port,
                               tailnetName: tailscaleSelfName.isEmpty ? nil : tailscaleSelfName)
        pairingLink = link
        guard acceptsLocalNetwork else { return printForTest(link) }
        Task {
            link.privateAddresses = await LocalAddresses.current().prefix(3).map(\.address)
            if pairingLink?.id == link.id { pairingLink = link }
            printForTest(link)
        }
    }

    /// DEBUG `--print-pairing-link`: the link on standard output, for a simulator test to open.
    private func printForTest(_ link: PairingLink) {
        #if DEBUG
        guard HostOptions.shared.printPairingLink else { return }
        FileHandle.standardOutput.write(Data((link.url.absoluteString + "\n").utf8))
        #endif
    }

    /// Allow Pairing Again (menu, Settings › Devices): someone at this Mac ends a pause or lock.
    func allowPairingAgain() {
        trust.allowPairingAgain()
    }

    private func pairingLockoutChanged(_ state: PairingLockout.State, started: Bool) {
        pairingLockout = state
        pairingPauseTask?.cancel()
        pairingPauseTask = nil
        switch state {
        case .open:
            break
        case .paused(let until):
            if started { HostNotifications.shared.pairingPaused(until: until) }
            // The menu offers a code again by itself once the pause is over.
            pairingPauseTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow) + 0.5)) } catch { return }
                guard let self else { return }
                self.pairingLockoutChanged(self.trust.pairingLockoutState(), started: false)
            }
        case .locked:
            if started { HostNotifications.shared.pairingLocked() }
        }
    }

    /// Opens the Tailscale app (whichever flavour is installed), for when it isn't running.
    func openTailscale() {
        let ids = ["io.tailscale.ipn.macsys", "io.tailscale.ipn.macos"]
        if let url = ids.lazy.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(URL(string: "https://tailscale.com/download/mac")!)
        }
    }

    /// Asks macOS (which adds Casement Host to the list) and opens the list itself: with a stale
    /// entry from another copy of the app, macOS shows no prompt at all, so the pane is the one
    /// place the user can fix it.
    func requestScreenPermission() {
        ScreenCapture.requestPermission()
        HostPermission.screenRecording.openSettings()
        askedForScreenPermission = true
        refreshPermissions()
    }

    func requestInputPermission() {
        InputInjector.requestPermission()
        HostPermission.accessibility.openSettings()
        askedForInputPermission = true
        refreshPermissions()
    }

    /// A permission was asked for and macOS still says no: time to explain the stale entry.
    var permissionStillMissingAfterAsking: Bool {
        (askedForScreenPermission && !hasScreenPermission) || (askedForInputPermission && !hasInputPermission)
    }

    func rename(_ fingerprint: String, to name: String) {
        trust.rename(fingerprint: fingerprint, to: name)
    }

    func revoke(_ fingerprint: String) {
        trust.revoke(fingerprint: fingerprint)
        // A revoked device loses what it has open too, not just its next connection.
        for session in sessions + fileSessions { Task { await session.endIfClient(fingerprint) } }
        // A file channel can outlive its session, so it doesn't end with one: close it here.
        for channel in fileChannels where channel.clientKey == fingerprint { Task { await channel.engine.close() } }
    }

    /// Disconnect on a connected device's row: the session ends and the device is told.
    func disconnect(_ device: ConnectedDevice) {
        Task { await device.session.endFromThisMac() }
    }

    /// Removes a lingering virtual display when no active session holds it.
    func restoreDisplay() {
        Task { await VirtualDisplayManager.shared.restoreDisplayIfUnused() }
    }

    /// The menu's live numbers, once a second for as long as the calling view's task runs (the
    /// menu, while it's open); nothing is sampled when it's closed.
    func followSessionStats() async {
        defer { sessionStats = [:]; sessionStatsSampled = false }
        while !Task.isCancelled {
            var stats: [ObjectIdentifier: HostSessionStats] = [:]
            for device in connectedDevices {
                if let sample = await device.session.liveStats() { stats[device.id] = sample }
            }
            if stats != sessionStats { sessionStats = stats }
            if !sessionStatsSampled { sessionStatsSampled = true }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    func openTailscaleAdmin() {
        NSWorkspace.shared.open(TailscaleCLI.adminConsoleURL)
    }

    /// Every connection starts by saying what it is: a `hello` opens a session; an
    /// `attachMedia` with a live token from the same address becomes that session's file channel.
    /// Anything else, or silence for 5 s (`helloLimit`), is dropped.
    ///
    /// Before reading anything, the connection is classified by the address it arrived at
    /// (`PeerReach.classify`): a peer in Tailscale's range that didn't reach this Mac's own
    /// Tailscale address is a private-network peer, refused unless Local and VPN Connections is on.
    private func accept(_ connection: NWConnection) {
        let peer = Self.describe(connection.endpoint)
        let peerHost = Self.hostPart(connection.endpoint)
        let acceptsPrivate = acceptsLocalNetwork
        guard greeting.enter(peerHost) else {
            log.error("refusing \(peer, privacy: .public): too many connections that haven't said hello (\(self.greeting.total, privacy: .public))")
            connection.cancel()
            return
        }
        // Bounded so a file arriving faster than the disk takes it pushes back through TCP; small
        // frames only until it signs in.
        let channel = MessageChannel(connection: connection, label: "vantage.host.session", maxBufferedMessages: 64,
                                     frameLimit: Self.preAuthFrameLimit)
        Task {
            var greeted = false
            let timeout = Task {
                do { try await Task.sleep(for: Self.helloLimit) } catch { return }
                await channel.close()
            }
            defer {
                timeout.cancel()
                if !greeted { greeting.leave(peerHost) }
            }
            let reach: PeerReach
            let first: Message?
            do {
                try await channel.start()
                guard let classified = Self.reach(of: channel, acceptsPrivate: acceptsPrivate) else {
                    log.error("rejecting \(peer, privacy: .public): it didn't arrive through Tailscale (at \(String(describing: channel.localEndpoint), privacy: .public)) and Local and VPN Connections is off")
                    await channel.close()
                    return
                }
                reach = classified
                first = try await channel.receive()
            } catch {
                log.error("connection from \(peer, privacy: .public) ended before it said anything")
                await channel.close()
                return
            }
            timeout.cancel()
            greeted = true
            greeting.leave(peerHost)
            switch first {
            case .hello(let hello):
                log.info("\(String(describing: reach), privacy: .public) connection from \(peer, privacy: .public)")
                startSession(hello: hello, channel: channel, peer: peer, peerHost: peerHost, reach: reach)
            case .attachMedia(let attach):
                guard let session = attachTokens.claim(attach.sessionToken, peer: peerHost) else {
                    log.error("refusing a file channel from \(peer, privacy: .public): unknown, used, or foreign token")
                    await channel.close()
                    return
                }
                log.info("file channel from \(peer, privacy: .public)")
                await channel.liftFrameLimit()
                await session.attachFileChannel(channel)
            case nil:
                log.error("connection from \(peer, privacy: .public) said nothing in time")
            default:
                log.error("refusing a connection from \(peer, privacy: .public) that opened with \(String(describing: first?.kind), privacy: .public)")
                await channel.close()
            }
        }
    }

    /// What a started connection is (`PeerReach.classify` against this Mac's Tailscale addresses
    /// right now), or nil when this Mac doesn't take it. DEBUG `--loopback-as-private` treats a
    /// loopback peer as a private-network one, so a test runs the rules a VPN or home-network
    /// peer meets.
    nonisolated private static func reach(of channel: MessageChannel, acceptsPrivate: Bool) -> PeerReach? {
        guard case let .hostPort(remote, _)? = channel.remoteEndpoint ?? Optional(channel.endpoint) else { return nil }
        let local: NWEndpoint.Host? = if case let .hostPort(host, _)? = channel.localEndpoint { host } else { nil }
        guard let reach = PeerReach.classify(remote: remote, local: local, ownTailscaleAddresses: VantageNetwork.localTailscaleAddressBytes()) else {
            return nil
        }
        switch reach {
        case .tailnet: return .tailnet
        case .privateNetwork: return acceptsPrivate ? .privateNetwork : nil
        case .loopback:
            #if DEBUG
            return HostOptions.shared.loopbackAsPrivate ? .privateNetwork : .loopback
            #else
            return nil
            #endif
        }
    }

    private func startSession(hello: Hello, channel: MessageChannel, peer: String, peerHost: String, reach: PeerReach) {
        guard pendingHandshakes.count < Self.maxPendingHandshakes else {
            log.error("refusing a session from \(peer, privacy: .public): \(self.pendingHandshakes.count) connections are still signing in")
            Task { await channel.close() }
            return
        }
        let session = HostSession(channel: channel, identity: identity, trust: trust, environment: environment,
                                  peerDescription: peer, peerHost: peerHost, reach: reach, attachTokens: attachTokens,
                                  onFileChannel: { [weak self] fileChannel in Task { @MainActor in self?.fileChannelOpened(fileChannel) } },
                                  onStreaming: { [weak self] session, name, model, key in
                                      Task { @MainActor in
                                          guard let self else { return }
                                          let route = RouteName.of(reach, peerHost: peerHost)
                                          self.connectedDevices.append(ConnectedDevice(session: session, name: name, model: model, fingerprint: key,
                                                                                       reach: reach, route: route))
                                          self.refreshStatus()
                                          self.trust.recordConnection(fingerprint: key, route: route)
                                      }
                                  },
                                  onAuthenticated: { [weak self] session in
                                      Task { @MainActor in self?.pendingHandshakes.remove(ObjectIdentifier(session)) }
                                  },
                                  handoff: screenHandoff,
                                  onEnded: { [weak self] ended in Task { @MainActor in self?.remove(ended) } })
        pendingHandshakes.insert(ObjectIdentifier(session))
        // A files-only session isn't a connected screen: it stays out of the status and the
        // restart guard, and shows up only as its transfers.
        if hello.features?.filesOnly == true {
            fileSessions.append(session)
            log.info("files-only session created for \(peer, privacy: .public)")
        } else {
            // Not connected yet: the status, the restart guard and "is this Mac being watched"
            // only count a session once it has signed in and started streaming.
            sessions.append(session)
            log.info("session created for \(peer, privacy: .public)")
        }
        Task { await session.run(hello: hello) }
        watch(session)
    }

    /// How often each session is asked whether it still answers, and how long it has to.
    static let sessionCheckInterval: Duration = .seconds(5)
    static let sessionAnswerLimit: Duration = .seconds(8)

    /// Gives up on a session that has stopped answering (`HostSession.answers`): one frozen
    /// session used to stay Connected in the menu, deaf to Disconnect, and keep the virtual
    /// display as the main display (so the Mac's own screen showed an empty desktop) until
    /// Casement Host was quit. Ends with the session.
    private func watch(_ session: HostSession) {
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: Self.sessionCheckInterval, clock: .suspending)
                guard let self, (self.sessions + self.fileSessions).contains(where: { $0 === session }) else { return }
                if await session.answers(within: Self.sessionAnswerLimit) { continue }
                guard (self.sessions + self.fileSessions).contains(where: { $0 === session }) else { return }
                self.log.error("a session hasn't answered for \(Self.sessionAnswerLimit.components.seconds) s; ending it from outside")
                Self.sampleThreads()
                await session.abandon()
                return
            }
        }
    }

    /// Writes where every thread is to `Diagnostics/session-freeze-….txt` beside the log, so a
    /// frozen session names the call it is stuck in. Doesn't wait for it.
    private nonisolated static func sampleThreads() {
        let folder = HostDiagnostics.logDirectory.appending(path: "Diagnostics", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = Date.now.formatted(.iso8601.timeSeparator(.omitted).dateSeparator(.omitted))
        let sample = Process()
        sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        sample.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "1", "-file", folder.appending(path: "session-freeze-\(stamp).txt").path]
        sample.standardOutput = FileHandle.nullDevice
        sample.standardError = FileHandle.nullDevice
        try? sample.run()
    }

    private func remove(_ session: HostSession) {
        if connectedDevices.contains(where: { $0.session === session }) || fileSessions.contains(where: { $0 === session }) {
            lastConnectionEndedAt = .now
        }
        sessions.removeAll { $0 === session }
        fileSessions.removeAll { $0 === session }
        connectedDevices.removeAll { $0.session === session }
        pendingHandshakes.remove(ObjectIdentifier(session))
        // Its file channel carries on until the iPad closes it.
        for index in fileChannels.indices where fileChannels[index].session === session {
            fileChannels[index].sessionEnded = true
            watchDetached(fileChannels[index].engine)
        }
        refreshStatus()
    }

    // MARK: File transfer

    /// How long a file channel whose session has ended may sit with nothing moving before the Mac
    /// closes it. The iPad normally closes it itself after 30 s; this covers one that went away.
    static let detachedIdleLimit: Duration = .seconds(120)

    private func fileChannelOpened(_ fileChannel: HostFileChannel) {
        var fileChannel = fileChannel
        // The session may have ended between the attach and now; the channel still runs.
        fileChannel.sessionEnded = !(sessions + fileSessions).contains { $0 === fileChannel.session }
        fileChannels.removeAll { $0.session === fileChannel.session }
        fileChannels.append(fileChannel)
        if fileChannel.sessionEnded { watchDetached(fileChannel.engine) }
        log.info("file channel from \(fileChannel.clientName, privacy: .private(mask: .hash)) is up\(fileChannel.isFilesOnly ? " (files only)" : "", privacy: .public)")
        if HostFileStore.current.unavailableChoice != nil {
            log.error("configured receive folder is unavailable; using Downloads")
        }
        let engine = fileChannel.engine
        Task {
            for await event in engine.events {
                // A file cut off by the connection waits for the iPad to come back and resume it,
                // rather than counting as failed. Sends are settled by `startSending`.
                if case .finished(let id, .failed) = event, await engine.hasClosed, holdForResume(id, on: fileChannel) { continue }
                handle(event, on: fileChannel)
            }
            fileChannels.removeAll { $0.engine === engine }
            lastConnectionEndedAt = .now
        }
        resumeInterruptedSends(on: fileChannel)
        #if DEBUG
        if let path = HostOptions.shared.sendFileOnConnect {
            send([URL(fileURLWithPath: path)], to: fileChannel)
        }
        #endif
    }

    private func handle(_ event: FileTransferEvent, on channel: HostFileChannel) {
        switch event {
        case .started(let item):
            if let index = transfers.firstIndex(where: { $0.id == item.id }) {
                transfers[index].state = .active
            } else {
                transfers.append(HostTransfer(id: item.id, name: item.name, byteCount: item.byteCount, direction: item.direction,
                                              deviceName: channel.clientName, state: .active))
            }
            if let transfer = transfers.first(where: { $0.id == item.id }) {
                // The folder this channel's engine saves into (Settings can change it for later
                // channels; a channel can outlive its session, so it travels with the channel), or
                // where a resumed file's partial already is.
                arrivals.started(transfer, receivingInto: ResumeFolders.shared.folder(for: item.id) ?? channel.receiveDirectory)
            }
        case .progress(let id, let bytes):
            if let index = transfers.firstIndex(where: { $0.id == id }) {
                transfers[index].record(bytes: bytes)
                arrivals.progressed(transfers[index])
            }
        case .finished(let id, let outcome):
            ResumeFolders.shared.set(nil, for: id)
            guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
            transfers[index].finish(outcome)
            // Notifications, the on-screen notice, and Finder, per Settings → Files.
            arrivals.finished(transfers[index], outcome)
        }
        trimTransfers()
    }

    /// Queues files for the iPad; they go one at a time, in order.
    func send(_ urls: [URL], to fileChannel: HostFileChannel) {
        let queued = urls.map { url in
            HostTransfer(id: UUID(), name: url.lastPathComponent, byteCount: Self.size(of: url), direction: .sending,
                         deviceName: fileChannel.clientName, state: .waiting, source: url, clientKey: fileChannel.clientKey,
                         destination: fileChannel.clientDestination)
        }
        transfers.append(contentsOf: queued)
        startSending(queued.map(\.id), on: fileChannel)
    }

    /// Sends the rows with these ids in order, each under its own id so the iPad can resume one
    /// it already has part of.
    private func startSending(_ ids: [UUID], on fileChannel: HostFileChannel) {
        let engine = fileChannel.engine
        Task {
            for id in ids {
                guard let row = transfers.first(where: { $0.id == id }), row.isActive, let source = row.source else { continue }
                let outcome = await engine.send(fileAt: source, id: id)
                // A closed channel ends its event stream, so settle the row here too.
                guard let index = transfers.firstIndex(where: { $0.id == id }), transfers[index].isActive else { continue }
                if case .failed = outcome, await engine.hasClosed {
                    interrupt(index) // resumes on the iPad's next file channel
                } else {
                    transfers[index].finish(outcome)
                }
            }
        }
    }

    /// The iPad is back: carry on with the files that were on their way to it when it dropped.
    private func resumeInterruptedSends(on fileChannel: HostFileChannel) {
        expireInterruptions()
        let ids = transfers.filter { $0.direction == .sending && $0.interruptedAt != nil && $0.clientKey == fileChannel.clientKey }.map(\.id)
        guard !ids.isEmpty else { return }
        log.info("resuming \(ids.count, privacy: .public) interrupted file(s) to \(fileChannel.clientName, privacy: .private(mask: .hash))")
        for id in ids {
            if let index = transfers.firstIndex(where: { $0.id == id }) { transfers[index].interruptedAt = nil }
        }
        startSending(ids, on: fileChannel)
    }

    /// Marks a file the connection cut off as waiting for its iPad; false if there's no such
    /// active row. A receive remembers where its partial is, and drops its Finder/Dock progress
    /// until it resumes (a bar stalled for up to an hour helps no one).
    private func holdForResume(_ id: UUID, on channel: HostFileChannel) -> Bool {
        guard let index = transfers.firstIndex(where: { $0.id == id }), transfers[index].isActive else { return false }
        if transfers[index].direction == .sending { return true } // `startSending` settles it
        if ResumeFolders.shared.folder(for: id) == nil { ResumeFolders.shared.set(channel.receiveDirectory, for: id) }
        interrupt(index)
        arrivals.paused(transfers[index])
        return true
    }

    private func interrupt(_ index: Int) {
        transfers[index].state = .waiting
        transfers[index].interruptedAt = .now
        scheduleInterruptionExpiry()
    }

    private var expiryTask: Task<Void, Never>?

    /// Checks every minute for interrupted files whose iPad hasn't come back in time.
    private func scheduleInterruptionExpiry() {
        guard expiryTask == nil else { return }
        expiryTask = Task {
            while transfers.contains(where: { $0.interruptedAt != nil }) {
                try? await Task.sleep(for: .seconds(60))
                expireInterruptions()
            }
            expiryTask = nil
        }
    }

    private func expireInterruptions() {
        let cutoff = Date.now.addingTimeInterval(-HostTransfer.resumeWindow)
        for index in transfers.indices {
            guard let since = transfers[index].interruptedAt, since < cutoff else { continue }
            let outcome = FileTransferOutcome.failed("The connection was lost.")
            transfers[index].finish(outcome)
            if transfers[index].direction == .receiving { Self.discardPartial(transfers[index].id) }
            // It never came back: now it's a failure, and says so like any other.
            arrivals.finished(transfers[index], outcome)
        }
        trimTransfers()
    }

    func cancelTransfer(_ id: UUID) {
        guard let index = transfers.firstIndex(where: { $0.id == id }), transfers[index].isActive else { return }
        // A received file waiting for its iPad to come back has only a partial file here.
        if transfers[index].interruptedAt != nil, transfers[index].direction == .receiving { Self.discardPartial(id) }
        // One still waiting its turn is settled now; the engine skips it when the turn comes.
        if transfers[index].state == .waiting { transfers[index].finish(.cancelled(byPeer: false)) }
        for channel in fileChannels { Task { await channel.engine.cancel(id) } }
    }

    /// Deletes a paused receive's partial, wherever it was being written.
    private static func discardPartial(_ id: UUID) {
        let name = FileTransferEngine.partialPrefix + id.uuidString + FileTransferEngine.partialSuffix
        let folder = ResumeFolders.shared.folder(for: id) ?? HostFileStore.current.directory
        try? FileManager.default.removeItem(at: folder.appending(path: name))
        ResumeFolders.shared.set(nil, for: id)
    }

    /// "Send Files to ⟨device⟩…": an open panel, then the queue.
    func chooseFilesToSend(to fileChannel: HostFileChannel) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = true
        panel.title = "Send to \(fileChannel.clientName)"
        panel.message = "Choose files to send to \(fileChannel.clientName). They'll be in \(fileChannel.clientDestination)."
        panel.prompt = "Send"
        NSApp.activate()
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        // The channel may have closed while the panel was open; another from the same iPad will do.
        guard let live = fileChannels.first(where: { $0.engine === fileChannel.engine })
                ?? fileChannels.last(where: { $0.clientKey == fileChannel.clientKey }) else { return }
        send(panel.urls, to: live)
    }

    /// Closes a file channel whose session has ended once nothing has moved on it for
    /// `detachedIdleLimit`: the iPad normally closes it first, but it may have gone away.
    private func watchDetached(_ engine: FileTransferEngine) {
        Task {
            var idleSince = ContinuousClock.now
            while fileChannels.contains(where: { $0.engine === engine }) {
                try? await Task.sleep(for: .seconds(15))
                if await engine.isBusy { idleSince = .now; continue }
                if ContinuousClock.now - idleSince >= Self.detachedIdleLimit {
                    log.info("closing an idle file channel whose session ended")
                    await engine.close()
                    return
                }
            }
        }
    }

    /// Keeps finished rows for a minute, and never more than a handful.
    private func trimTransfers() {
        let cutoff = Date.now.addingTimeInterval(-60)
        transfers.removeAll { !$0.isActive && ($0.finishedAt ?? .now) < cutoff }
        let finished = transfers.filter { !$0.isActive }
        if finished.count > 5 {
            let drop = Set(finished.prefix(finished.count - 5).map(\.id))
            transfers.removeAll { drop.contains($0.id) }
        }
    }

    private static func size(of url: URL) -> UInt64 {
        UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    /// Only the listener running now counts. The check is here, on the main actor that starts and
    /// stops listeners, so a late word from a replaced one can't take away the new one's ready
    /// file, mark it as failed or restart it.
    private func handleListenerState(_ state: NWListener.State, from source: NWListener) {
        guard listener.isCurrent(source) else { return }
        switch state {
        case .failed(let error):
            removeReadyFile()
            listenerError = error.localizedDescription
            refreshStatus()
            log.error("listener failed: \(error)")
            retryListener()
        case .waiting(let error):
            // No network to listen on yet; it becomes ready by itself when there is.
            removeReadyFile()
            listenerError = error.localizedDescription
            refreshStatus()
            log.error("listener waiting: \(error)")
        case .ready:
            guard source.state == .ready else { return }
            if listenerError != nil { log.info("listener ready again") }
            listenerError = nil
            listenerRetryDelay = Self.firstListenerRetry
            writeReadyFile()
            refreshStatus()
        case .cancelled:
            removeReadyFile()
        default: break
        }
    }

    /// `--ready-file` (DEBUG): the port, once the listener takes connections.
    private func writeReadyFile() {
        #if DEBUG
        guard let path = HostOptions.shared.readyFile else { return }
        let url = URL(fileURLWithPath: path)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "\(HostOptions.shared.port)\n".write(to: url, atomically: true, encoding: .utf8)
        } catch {
            log.error("couldn't write the ready file \(path, privacy: .private): \(error)")
        }
        #endif
    }

    /// Takes the ready file away whenever the listener isn't taking connections. `unlink` rather
    /// than `FileManager`, which would delete a whole folder given by mistake.
    private func removeReadyFile() {
        #if DEBUG
        guard let path = HostOptions.shared.readyFile, unlink(path) != 0 else { return }
        let code = errno
        if code != ENOENT { log.error("couldn't remove the ready file \(path, privacy: .private): errno \(code)") }
        #endif
    }

    private func refreshTrusted() {
        let known = Set(trustedClients.map(\.fingerprint))
        let clients = trust.trustedClients()
        // A device that wasn't trusted a moment ago just used the code (not the first load).
        if trustLoaded, let added = clients.last(where: { !known.contains($0.fingerprint) }) {
            showRecentlyPaired(added.name)
        }
        trustedClients = clients
        trustLoaded = true
        for index in connectedDevices.indices {
            if let client = clients.first(where: { $0.fingerprint == connectedDevices[index].fingerprint }) {
                connectedDevices[index].name = client.name
            }
        }
    }

    private func showRecentlyPaired(_ name: String) {
        recentlyPaired = name
        recentlyPairedTask?.cancel()
        recentlyPairedTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.recentlyPaired = nil
        }
    }

    /// Called when Screen Recording or Accessibility was allowed and no longer is (the setup
    /// window opens again).
    var onRequiredPermissionLost: (() -> Void)?
    private var permissionMonitor: Task<Void, Never>?

    /// Live: both checks ask macOS again every time (the views poll this while they're open).
    func refreshPermissions() {
        let screen = ScreenCapture.preflightPermission()
        let input = InputInjector.hasPermission()
        let lost = (hasScreenPermission && !screen) || (hasInputPermission && !input)
        if screen != hasScreenPermission {
            hasScreenPermission = screen
            Log(.permissions).notice("Screen Recording \(screen ? "allowed" : "not allowed", privacy: .public)")
        }
        if input != hasInputPermission {
            hasInputPermission = input
            Log(.permissions).notice("Accessibility \(input ? "allowed" : "not allowed", privacy: .public)")
        }
        if lost { onRequiredPermissionLost?() }
    }

    /// A slow check in the background, so a permission turned off in System Settings is noticed
    /// without the menu being open.
    private func monitorPermissions() {
        guard permissionMonitor == nil else { return }
        permissionMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                self?.refreshPermissions()
            }
        }
    }

    func refreshTailscale() {
        Task.detached {
            let (running, name) = TailscaleCLI.selfState()
            await MainActor.run {
                if running != self.tailscaleRunning { Log(.tailscale).notice("Tailscale \(running ? "running" : "not running", privacy: .public)") }
                self.tailscaleRunning = running
                let selfName = HostOptions.shared.demoNames ? "studio.tail1234.ts.net"
                    : name.hasSuffix(".") ? String(name.dropLast()) : name
                guard selfName != self.tailscaleSelfName else { return }
                self.tailscaleSelfName = selfName
                // A link made before Tailscale answered gets the name too.
                if self.pairingLink != nil { self.updatePairingLink() }
            }
        }
    }

    /// The address alone ("100.64.0.40", "fd7a:…", "127.0.0.1"): what the file channel's peer
    /// must match.
    private static func hostPart(_ endpoint: NWEndpoint) -> String {
        guard case let .hostPort(host, _) = endpoint else { return String(describing: endpoint) }
        switch host {
        case .ipv4(let address): return address.debugDescription
        case .ipv6(let address): return address.debugDescription
        case .name(let name, _): return name
        @unknown default: return String(describing: host)
        }
    }

    private static func describe(_ endpoint: NWEndpoint) -> String {
        if case let .hostPort(host, port) = endpoint {
            return "\(host):\(port)"
        }
        return String(describing: endpoint)
    }
}

/// Caps connections that haven't said what they are yet: `maxTotal` at once and `maxPerSource`
/// from one address (loopback, a DEBUG test client, only the total), so nobody who can reach the
/// port holds sockets and buffers open before signing in. A slot is held from accept until the
/// first message or `HostController.helloLimit`. The Windows host's `GreetingGate` has the same numbers.
struct GreetingGate {
    static let maxTotal = 16
    static let maxPerSource = 2
    private var bySource: [String: Int] = [:]
    private(set) var total = 0

    mutating func enter(_ source: String) -> Bool {
        guard total < Self.maxTotal else { return false }
        let current = bySource[source, default: 0]
        if !VantageNetwork.isLoopback(NWEndpoint.Host(source)), current >= Self.maxPerSource { return false }
        bySource[source] = current + 1
        total += 1
        return true
    }

    mutating func leave(_ source: String) {
        guard let current = bySource[source] else { return }
        bySource[source] = current > 1 ? current - 1 : nil
        total -= 1
    }
}

/// A device watching this Mac's screen, as the menu lists it.
struct ConnectedDevice: Identifiable {
    let session: HostSession
    var name: String
    /// The client's hardware model ("iPad16,6", "Mac16,1", "RealityDevice14,1").
    let model: String
    /// Its key's fingerprint, matching `TrustStore.TrustedClient.fingerprint`.
    let fingerprint: String
    /// Tailscale or the local network (loopback for a DEBUG test client).
    let reach: PeerReach
    /// How it reached this Mac, in the device's words (Tailscale, Local Network, Private Address).
    let route: RouteName
    var id: ObjectIdentifier { ObjectIdentifier(session) }

    var symbol: String { DeviceSymbol.for(model: model, name: name) }
}

/// The SF Symbol for a client device, from its hardware model ("iPhone17,1", "Mac16,1",
/// "RealityDevice14,1") or, for pairings saved before the model was, its name.
nonisolated enum DeviceSymbol {
    static func `for`(model: String?, name: String) -> String {
        if let model, !model.isEmpty {
            if model.hasPrefix("iPhone") { return "iphone" }
            if model.hasPrefix("iPad") { return "ipad.landscape" }
            if model.hasPrefix("Mac") { return "laptopcomputer" }
            if model.hasPrefix("RealityDevice") { return "vision.pro" }
            // Anything else ("arm64", which a simulator from before 2026-11-29 reported) says
            // nothing: the name decides.
        }
        // A name says "Alex's iPad Pro" or "Files Mac iPad": the most specific word wins.
        for (word, symbol) in [("iPad", "ipad.landscape"), ("iPhone", "iphone"), ("Vision", "vision.pro"),
                               ("MacBook", "laptopcomputer"), ("iMac", "desktopcomputer"), ("Mac", "desktopcomputer")]
        where name.localizedStandardContains(word) { return symbol }
        return "ipad.landscape"
    }
}
