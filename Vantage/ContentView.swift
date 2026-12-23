import SwiftUI
import VantageCore

#if !os(macOS) // the Mac's windows start at `MacRootView`
struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    #if os(visionOS)
    // Sessions open in windows of their own, so the list and every session share one store, reachability and lock.
    @State private var store = DeviceStore.shared
    @State private var reachability = TailscaleReachability.shared
    @Environment(\.openWindow) private var openWindow
    #else
    @State private var store = DeviceStore()
    @State private var reachability = TailscaleReachability()
    #endif
    @State private var lock = AppLock.shared
    @State private var tailscaleAccount = TailscaleAccount()
    @State private var selectedDevice: SavedDevice?
    @State private var pendingInitialApp: (deviceID: UUID, bundleID: String, appName: String)?
    @AppStorage("vantage.appearance") private var appearance = AppAppearance.automatic
    /// The app lock also decides whether Macs are listed in Spotlight.
    @AppStorage(MacSpotlight.appLockKey) private var requireBiometrics = false
    private let pending = PendingConnection.shared
    private let sharedFiles = SharedFileInbox.shared
    #if DEBUG
    @State private var debugScreen: DebugScreen?
    #endif

    var body: some View {
        ZStack {
            #if os(visionOS)
            if lock.isLocked {
                LockOverlay(errorMessage: lock.errorMessage) { lock.authenticate() }
            } else {
                deviceList
            }
            #else
            // The list stays alive underneath the lock so an open sheet, and anything typed
            // into it, survives a trip to another app (copying a Tailscale secret from Safari
            // on iPhone). `LockCurtain` hides it, sheets included, until Face ID clears.
            deviceList
            if lock.isLocked {
                LockOverlay(errorMessage: lock.errorMessage) { lock.authenticate() }
            }
            #endif
        }
        #if os(iOS)
        .preferredColorScheme(appearance == .automatic ? nil : (appearance == .light ? .light : .dark))
        #endif
        #if os(visionOS)
        // Look to Scroll: a glance at the top or bottom edge of the list, a settings page, or
        // Help scrolls it, as in Apple's apps. Apps have to opt in.
        .scrollInputBehavior(.enabled, for: .look)
        .onChange(of: selectedDevice) { _, device in
            guard let device else { return }
            openWindow(id: SessionWindow.sceneID, value: device.id)
            selectedDevice = nil
        }
        #else
        // Presented from UIKit, so the session can ask iPadOS for pointer lock (`SessionCover`).
        .sessionCover(item: $selectedDevice) { device in
            // The session stays up under the lock, as on the Mac: `AppPresence`'s curtain covers it
            // (and takes every touch and key) until Face ID clears, then it's there, already connected.
            let initialApp = pendingInitialApp?.deviceID == device.id ? pendingInitialApp : nil
            RemoteSessionScreen(device: device, initialAppBundleID: initialApp?.bundleID, initialAppName: initialApp?.appName)
                .environment(store)
                .environment(reachability)
                .preferredColorScheme(appearance == .automatic ? nil : (appearance == .light ? .light : .dark))
        }
        .onChange(of: selectedDevice) { _, newValue in
            if newValue == nil { pendingInitialApp = nil }
        }
        #endif
        #if os(iOS)
        .sheet(isPresented: Bindable(MacHostedSettingsRequest.shared).isPresented) {
            SettingsSheet()
                .environment(store)
                .environment(reachability)
                .environment(tailscaleAccount)
        }
        #endif
        #if DEBUG
        .sheet(item: $debugScreen) { screen in
            NavigationStack { DebugScreenView(screen: screen) }
                .environment(store)
                .environment(reachability)
                .environment(tailscaleAccount)
        }
        #endif
        .task {
            reachability.start()
            // Files finishing (or failing) with any Mac, in a session or from the device list.
            FileTransferCenter.shared.onFeedback = { Haptics.play($0) }
            FileTransferCenter.shared.onHostKeyVerified = { id, key in store.recordHostKey(key, for: id) }
            #if os(iOS)
            // Leaving, coming back and the lock are UIKit's to report: this view is out of the
            // window while a session is up, and SwiftUI holds its `onChange` actions until it's back.
            let presence = AppPresence.shared
            presence.openRequested = {
                openRequestedConnection(pending.destination)
                openSessionForSharedFiles()
            }
            VisibleSessionCover.onAppModeHandlerInstalled = {
                openRequestedConnection(pending.destination)
            }
            presence.pairingSheet = { link in
                AnyView(AddDeviceSheet(pairingLink: link).environment(store)
                    .preferredColorScheme(appearance == .automatic ? nil : (appearance == .light ? .light : .dark)))
            }
            presence.start()
            #else
            lock.authenticate()
            lock.watchProtectedData()
            #endif
            #if DEBUG
            debugScreen = ClientOptions.openScreen
            #endif
        }
        // Edit Computer → Connect When Casement Opens, on a cold launch only.
        .task { await ConnectAtLaunch.requestOnce() }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            reachability.refresh()
            #if os(visionOS)
            // `VantageApp` locks once every window has gone, not when the list closes.
            lock.appWillReturn()
            lock.authenticate()
            // Files cut off while the app was away pick up where they stopped.
            FileTransferCenter.shared.retryAll()
            #endif
        }
        // A file opened in Casement waits for the person's yes before it goes anywhere. In a
        // session on iPhone and iPad the session asks, naming its own computer.
        .modifier(SharedFileConfirmation(destination: sharedFilesDestination?.name,
                                         isActive: !lock.isLocked && sharedFilesAskHere,
                                         onSend: openSessionForSharedFiles))
        .onOpenURL { url in
            if url.isFileURL {
                sharedFiles.accept(url)
            } else if let link = PairingLink(url: url) {
                // The Camera app read Casement Host's pairing code: Add Computer, filled in from it.
                PairingLinkInbox.shared.opened = link
            } else if let pinID = PinnedAppsCatalog.pinID(from: url) {
                #if os(iOS)
                pending.destination = .pinnedApp(pinID)
                #else
                _ = pinID
                Log(.client).notice("ignoring pinned app URL on this platform: App Mode is available on iPhone and iPad")
                #endif
            } else if let id = DeviceCatalog.macID(from: url) {
                pending.destination = .desktop(id)
            }
        }
        // `initial: true` catches a request that arrived before this view existed — a cold
        // launch from Siri, a shortcut, Quick Action, or the Control Center control sets the slot first.
        .onChange(of: pending.destination, initial: true) { _, destination in openRequestedConnection(destination) }
        .onChange(of: lock.isLocked) { _, locked in
            if !locked {
                openRequestedConnection(pending.destination)
                openSessionForSharedFiles()
            }
        }
        .onChange(of: requireBiometrics) { _, _ in store.refreshSpotlight() }
    }

    private var deviceList: some View {
        DeviceListScreen(selectedDevice: $selectedDevice)
            // The welcome and Set Up a Computer; Connect at the end opens the first session.
            .firstRunPresentation { selectedDevice = $0 }
            .environment(store)
            .environment(reachability)
            .environment(tailscaleAccount)
            #if os(visionOS)
            .sheet(item: Binding(get: { lock.isLocked ? nil : PairingLinkInbox.shared.opened },
                                 set: { PairingLinkInbox.shared.opened = $0 })) { link in
                AddDeviceSheet(pairingLink: link).environment(store)
            }
            #endif
            // iPhone and iPad: `AppPresence` shows the link's Add Computer over whatever is in front.
    }

    /// Siri, Shortcuts, Spotlight, Quick Actions, controls, and widgets all land here. If the app
    /// is locked the request waits until Face ID clears it, so a Home Screen tap can't skip the lock.
    private func openRequestedConnection(_ destination: PendingConnection.Destination?) {
        guard let destination, !lock.isLocked else { return }

        let targetDevice: SavedDevice?
        let targetApp: (bundleID: String, appName: String)?
        switch destination {
        case .desktop(let id):
            targetDevice = store.devices.first { $0.id == id }
            targetApp = nil
        case .pinnedApp(let pinID):
            #if os(iOS)
            guard let pin = PinnedAppsStore.shared.pin(withID: pinID) else {
                pending.destination = nil
                return
            }
            targetDevice = store.devices.first { $0.id == pin.deviceID }
            targetApp = (pin.bundleID, pin.appName)
            #else
            _ = pinID
            pending.destination = nil
            Log(.client).notice("ignoring pinned app request on this platform: App Mode is available on iPhone and iPad")
            return
            #endif
        }
        guard let device = targetDevice else {
            pending.destination = nil
            return
        }

        let restarts = pending.restartsOpenSession
        #if os(iOS)
        if VisibleSessionCover.deviceID == device.id {
            if restarts {
                pending.destination = nil
                pending.restartsOpenSession = false
                pendingInitialApp = targetApp.map { (device.id, $0.bundleID, $0.appName) }
                VisibleSessionCover.reopenForANewStart()
                return
            }
            if VisibleSessionCover.sessionKind == .screen {
                if let handler = VisibleSessionCover.switchAppMode {
                    pending.destination = nil
                    pending.restartsOpenSession = false
                    if handler(targetApp?.bundleID, targetApp?.appName) {
                        return
                    }
                    // Stale screen cover for the same computer: reopen in place instead of calling
                    // `closeForAnotherChoice()`, whose `clearItem` callback clears `selectedDevice`.
                    pendingInitialApp = targetApp.map { (device.id, $0.bundleID, $0.appName) }
                    VisibleSessionCover.reopenForANewStart()
                    return
                } else {
                    // Screen cover is still mounting its model; retain `pending.destination`
                    // until `VisibleSessionCover.onAppModeHandlerInstalled` fires.
                    return
                }
            }
            // Incompatible cover (Trackpad & Keyboard or Window session) for the same Mac:
            // dismiss and replace it instead of swallowing the request.
        }
        #endif

        pending.destination = nil
        pending.restartsOpenSession = false
        let firstRun = FirstRun.shared
        if firstRun.phase != nil || firstRun.isShowingSetup {
            firstRun.finish()
            if SetupMemory.load().computerID == device.id { SetupMemory.forget() }
        }
        pendingInitialApp = targetApp.map { (device.id, $0.bundleID, $0.appName) }
        selectedDevice = device
        #if os(iOS)
        VisibleSessionCover.closeForAnotherChoice()
        #endif
    }

    /// A file opened in Vantage from another app goes to the Mac in the open session, or else
    /// straight to the Mac used most recently without opening its screen (its row in the list
    /// shows it moving). A Mac too old for that is opened as before. Waits for Face ID like any
    /// other request.
    /// The Mac used most recently: where files opened in Casement go when no session takes them.
    private var sharedFilesDestination: SavedDevice? {
        store.devices.max { ($0.lastConnected ?? .distantPast) < ($1.lastConnected ?? .distantPast) }
    }

    /// The list asks about files opened in Casement unless a session (iOS) is up to ask itself.
    private var sharedFilesAskHere: Bool {
        #if os(iOS)
        selectedDevice == nil
        #else
        true
        #endif
    }

    private func openSessionForSharedFiles() {
        guard !sharedFiles.pending.isEmpty, !lock.isLocked else { return }
        #if os(iOS)
        guard selectedDevice == nil else { return } // the open session takes them
        #endif
        guard let device = sharedFilesDestination else { return }
        let link = FileTransferCenter.shared.link(for: device)
        guard link.canSendWithoutScreen else {
            selectedDevice = device
            return
        }
        for copy in sharedFiles.take() { link.files.sendOutboxCopy(copy) }
    }

}

#Preview {
    ContentView()
}
#endif

#if DEBUG
/// Opens one screen straight from a launch argument so screenshots don't depend on driving
/// the UI. Never compiled into a release build.
struct DebugScreenView: View {
    let screen: DebugScreen
    @Environment(DeviceStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        content
            .toolbar {
                // Screens that are pages in Settings have no Done of their own as a sheet.
                if [.report, .help, .about, .whatsNew, .controls, .security, .appearance, .connection, .dictation].contains(screen) {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                }
            }
    }

    @ViewBuilder private var content: some View {
        switch screen {
        case .settings: SettingsScreen()
        case .controls: ControlSettings().settingsPickers()
        case .security: SecuritySettings()
        case .help: HelpScreen()
        case .report: ReportProblemScreen()
        case .about: AboutScreen()
        case .whatsNew: UpdateLogView()
        case .tailscale: TailscaleAccountScreen()
        case .tailscaleOAuth: TailscaleOAuthSetup()
        case .tailscaleToken: TailscaleTokenSetup()
        case .addDevice: AddDeviceSheet()
        case .widgets: WidgetGalleryScreen()
        case .transfers: TransfersFixtureScreen()
        case .controlStrip: ControlStripEditor()
        case .controlStripMac: MacControlStripEditor(deviceID: store.devices.first?.id ?? UUID())
        case .controlStripPC: MacControlStripEditor(deviceID: firstPC?.id ?? UUID())
        case .editPC: AddDeviceSheet(existing: firstPC)
        case .editMac: AddDeviceSheet(existing: store.devices.first { $0.platform != .windows })
        case .pairing, .pairingPC:
            PairingPrompt(host: screen == .pairingPC ? .pc : .mac) { _ in }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black)
                .environment(\.colorScheme, .dark)
        case .appearance: AppearanceSettings()
        case .connection: ConnectionSettings()
        case .dictation: DictationSettings()
        case .externalDisplay:
            #if os(iOS)
            ExternalDisplaySettings()
            #else
            EmptyView()
            #endif
        }
    }

    private var firstPC: SavedDevice? { store.devices.first { $0.platform == .windows } }
}
#endif

#if os(visionOS) || os(macOS)
/// visionOS and the Mac open each Mac in a window of its own, which the session shapes to the Mac's display.
struct WindowSessionRequest: Codable, Hashable {
    static let sceneID = "remote-window"
    let deviceID: UUID
    let instance: UUID

    init(deviceID: UUID) {
        self.deviceID = deviceID
        instance = UUID()
    }
}

struct SessionWindow: View {
    static let sceneID = "session"
    let deviceID: UUID?
    var window = false
    #if os(visionOS) // the Mac's window root handles it
    @Environment(\.scenePhase) private var scenePhase
    #endif
    private let store = DeviceStore.shared
    private let lock = AppLock.shared

    var body: some View {
        #if os(macOS)
        // The lock covers the session instead of replacing it: swapping the view out would
        // disconnect it, and the Mac locks whenever its screen does.
        content
            .frame(minWidth: 480, minHeight: 300)
            .macWindowRoot()
            .onAppear { MacWindowRouter.shared.sessionWindowOpened() }
            .onDisappear { MacWindowRouter.shared.sessionWindowClosed() }
        #else
        Group {
            if lock.isLocked {
                LockOverlay(errorMessage: lock.errorMessage) { lock.authenticate() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .glassBackgroundEffect(in: .rect(cornerRadius: VisionSessionPicture.cornerRadius, style: .continuous))
            } else {
                content
            }
        }
        .frame(minWidth: 480, minHeight: 300)
        .scrollInputBehavior(.enabled, for: .look) // the session menu, Transfers, and other sheets
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                TailscaleReachability.shared.refresh()
                lock.appWillReturn()
                lock.authenticate()
            }
        }
        #endif
    }

    @ViewBuilder private var content: some View {
        if let device = store.devices.first(where: { $0.id == deviceID }) {
            RemoteSessionScreen(device: device, window: window)
                .environment(store)
                #if os(visionOS)
                .environment(TailscaleReachability.shared)
                #endif
        } else {
            ContentUnavailableView("Mac Not Found", systemImage: "display.trianglebadge.exclamationmark",
                                   description: Text("This Mac is no longer in your list of computers."))
                #if os(visionOS) // the session window is plain
                .glassBackgroundEffect(in: .rect(cornerRadius: VisionSessionPicture.cornerRadius, style: .continuous))
                #endif
        }
    }
}
#endif

