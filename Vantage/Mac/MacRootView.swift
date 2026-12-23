#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VantageCore

/// The Mac's main window: saved Macs in a sidebar, the selected one's details and actions beside
/// it. Each Mac connects in a window of its own (`SessionWindow`), so this list stays put while
/// sessions come and go. There is only ever one of these (`Window`, not `WindowGroup`), so ⌘N can
/// mean Add Mac… rather than a second copy of the list.
struct MacRootView: View {
    static let sceneID = "main"

    @Environment(DeviceStore.self) private var store
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @AppStorage(MacSpotlight.appLockKey) private var requireBiometrics = false
    @AppStorage("vantage.availabilityChecks") private var availabilityChecks = true
    @SceneStorage("vantage.mac.selection") private var selectionID: String?
    @State private var availability = HostAvailabilityStore()
    private let actions = DeviceActions.shared
    private let transfers = FileTransferCenter.shared
    #if DEBUG
    @State private var debugScreen: DebugScreen?
    #endif

    var body: some View {
        @Bindable var store = store
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 360)
        } detail: {
            detail
        }
        .searchable(text: $store.searchText, placement: .sidebar, prompt: "Search")
        .focusedSceneValue(\.selectedMac, selectedDevice)
        .deviceActionPresentations(actions)
        .whatsNewPresentation(actions: actions)
        .firstRunPresentation { MacWindowRouter.shared.connect(to: $0) }
        // A file opened in Casement waits for a yes before it goes anywhere.
        .modifier(SharedFileConfirmation(destination: MacWindowRouter.shared.sharedFilesDestination,
                                         isActive: !AppLock.shared.isLocked,
                                         onSend: { MacWindowRouter.shared.sendSharedFiles() }))
        .task {
            // Runs before the window root's onAppear hands the router its openWindow.
            MacWindowRouter.shared.attach(openWindow)
            FileTransferCenter.shared.onHostKeyVerified = { id, key in DeviceStore.shared.recordHostKey(key, for: id) }
            if let host = ClientOptions.takeAutoConnectHost(), let device = ClientOptions.savedDevice(host, in: listedDevices) {
                selectionID = device.id.uuidString
                if ClientOptions.autoConnectWindow { MacWindowRouter.shared.openWindowSession(on: device) }
                else { MacWindowRouter.shared.connect(to: device) }
            }
            // Edit Computer → Connect When Casement Opens, on a cold launch only; never this Mac,
            // which an iPhone or iPad may have chosen for itself and synced here.
            Task {
                await ConnectAtLaunch.requestOnce(skipping: { id in
                    DeviceStore.shared.devices.first { $0.id == id }.map(ThisMac.isSavedDevice) ?? false
                })
            }
            #if DEBUG
            if ClientOptions.autoConnectHost == nil, let bytes = ClientOptions.takeSendTestFileBytes(),
               let device = listedDevices.first {
                transfers.link(for: device).files.queueTestFile(bytes: bytes)
            }
            if ClientOptions.openScreen == .settings {
                openSettings()
            } else {
                debugScreen = ClientOptions.openScreen
            }
            #endif
            if ClientOptions.openTailscaleDevices { actions.showTailscaleDevices = true }
            if selectedDevice == nil { selectionID = sortedDevices.first?.id.uuidString }
        }
        .task(id: availabilityKey) {
            guard availabilityKey != "paused" else { return }
            await availability.monitor(listedDevices)
        }
        .onChange(of: availability.platforms) { _, platforms in store.recordPlatforms(platforms) }
        .onChange(of: availability.models) { _, models in store.recordModels(models) }
        .onChange(of: requireBiometrics) { _, _ in store.refreshSpotlight() }
        // A pairing link opened in Casement (`vantage://pair…`): Add Computer, filled in from it.
        .sheet(item: Binding(get: { AppLock.shared.isLocked ? nil : PairingLinkInbox.shared.opened },
                             set: { PairingLinkInbox.shared.opened = $0 })) { link in
            AddDeviceSheet(pairingLink: link).appLockCurtain()
        }
        #if DEBUG
        .sheet(item: $debugScreen) { screen in
            NavigationStack { DebugScreenView(screen: screen) }
                .frame(minWidth: 480, minHeight: 520)
                .macGroupedForm()
        }
        #endif
    }

    // MARK: Sidebar

    private var sidebar: some View {
        List(selection: selection) {
            ForEach(sortedDevices) { device in
                MacSidebarRow(device: device, availability: status(of: device),
                              files: transfers.files(for: device.id),
                              onShowTransfers: { actions.transfersDevice = device })
                    .tag(device.id)
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let device = device(ids.first) {
                Button("Connect") { MacWindowRouter.shared.connect(to: device) }
                Divider()
                DeviceMenu(device: device, actions: actions)
            }
        } primaryAction: { ids in
            // Double-click or Return.
            if let device = device(ids.first) { MacWindowRouter.shared.connect(to: device) }
        }
        // Delete (⌘⌫ or Edit › Delete) asks before removing the selected Mac, like its context menu.
        .onDeleteCommand {
            if let selectedDevice { actions.deviceToDelete = selectedDevice }
        }
        .overlay {
            if !listedDevices.isEmpty && sortedDevices.isEmpty {
                ContentUnavailableView.search(text: store.searchText)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            TailscaleBanner().padding(.bottom, 10)
        }
        .toolbar {
            // Sorting and adding share one group: both are about the list.
            ToolbarItemGroup {
                Menu {
                    DeviceSortPicker()
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
                .menuIndicator(.hidden)
                .help("Sort the list")
                AddDeviceMenu(actions: actions)
                    .menuIndicator(.hidden)
                    .help("Add a Mac or PC")
            }
        }
        .accessibilityIdentifier("devices.sidebar")
    }

    // MARK: Detail

    @ViewBuilder private var detail: some View {
        if listedDevices.isEmpty {
            DeviceListEmptyState(actions: actions)
        } else if let device = selectedDevice {
            MacDeviceDetail(device: device, availability: status(of: device),
                            files: transfers.files(for: device.id), actions: actions)
                .id(device.id)
        } else {
            ContentUnavailableView("Select a Computer", systemImage: "macbook")
        }
    }

    // MARK: State

    private var selection: Binding<UUID?> {
        Binding(get: { selectionID.flatMap(UUID.init(uuidString:)) },
                set: { selectionID = $0?.uuidString })
    }

    private var selectedDevice: SavedDevice? { device(selection.wrappedValue) }

    private func device(_ id: UUID?) -> SavedDevice? {
        id.flatMap { id in listedDevices.first { $0.id == id } }
    }

    /// Every saved computer but this Mac (`ThisMac.isSavedDevice`): iCloud brings this Mac's own
    /// entry over from the iPhone or iPad that added it, and it stays saved for them, but here it
    /// could only show this Mac to itself.
    private var listedDevices: [SavedDevice] { ThisMac.others(in: store.devices) }

    /// The list as sorted and searched, without this Mac.
    private var sortedDevices: [SavedDevice] { ThisMac.others(in: store.sortedDevices) }

    /// Checks run while the device list window is open and checks are on (Settings › Connection).
    private var availabilityKey: String {
        guard availabilityChecks else { return "paused" }
        return listedDevices.map { "\($0.id):\($0.host):\($0.port):\($0.identityCheckKey)" }.joined(separator: "|")
    }

    /// Nothing at all while checks are off, rather than a "Checking…" that never ends.
    private func status(of device: SavedDevice) -> HostAvailability? {
        availabilityChecks ? availability.statuses[device.id] ?? .checking : nil
    }
}

/// A Mac in the sidebar: its name, whether it's reachable, and the files moving with it. Files
/// dropped on it go to that Mac without opening its screen.
private struct MacSidebarRow: View {
    let device: SavedDevice
    let availability: HostAvailability?
    let files: FileTransferController?
    let onShowTransfers: () -> Void
    @State private var isDropTargeted = false

    var body: some View {
        // A Label, so the sidebar tints the symbol like Finder's and turns it white on a selected
        // row, where the tinted tile would vanish into the accent fill.
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                    .lineLimit(1)
                if isDropTargeted {
                    Label("Drop to send", systemImage: StripItem.sendFile.symbol)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Drop to send to \(device.name)")
                } else if let files, files.hasActiveTransfers {
                    DeviceTransferBadge(files: files, macName: device.name, onOpen: onShowTransfers)
                } else if let availability {
                    AvailabilityLabel(status: availability)
                }
            }
        } icon: {
            Image(systemName: osSymbol(device.os))
        }
        .padding(.vertical, 3)
        .animation(.easeOut(duration: isDropTargeted ? 0.2 : 0.15), value: isDropTargeted)
        .onDrop(of: [.item], delegate: FileDropDelegate(isEnabled: !AppLock.shared.isLocked, isTargeted: $isDropTargeted,
                                                        files: { FileTransferCenter.shared.link(for: device).files }))
        .accessibilityElement(children: .combine)
        // Combining the row swallows the transfers line's own button; keep it as an action.
        .accessibilityActions {
            if let files, files.hasActiveTransfers {
                Button("Show Transfers", action: onShowTransfers)
            }
        }
        .accessibilityIdentifier("devices.row.\(device.host)")
    }
}

/// The selected Mac: Connect front and centre, then what else you can do with it, then what
/// Vantage remembers about it.
private struct MacDeviceDetail: View {
    let device: SavedDevice
    let availability: HostAvailability?
    let files: FileTransferController?
    let actions: DeviceActions
    @Environment(DeviceStore.self) private var store

    var body: some View {
        Form {
            Section {
                header
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 4, trailing: 0))
            }

            Section {
                LabeledContent("Address", value: address)
                    .textSelection(.enabled)
                LabeledContent("Last Connected", value: device.lastConnected.map(lastConnectedText) ?? "Never")
                if device.connectionCount > 0 {
                    LabeledContent("Connections", value: device.connectionCount.formatted())
                }
            } header: {
                Text("Connection")
            }

            if device.platform == .windows {
                Section {
                    Toggle("Play PC Audio", isOn: Binding(get: { device.playsAudio },
                                                         set: { store.setPlayMacAudio($0, for: device.id) }))
                    Toggle("Fit Display", isOn: Binding(get: { device.fitsDisplay(on: device.platform) },
                                                        set: { store.setUseVirtualDisplay($0, for: device.id) }))
                    curtainToggle(for: device)
                    qualityPicker(for: device)
                    LabeledContent("⌘ Acts as Ctrl", value: device.keyRemap.swapsCommandAndControl ? "On" : "Off")
                    LabeledContent("Controls", value: device.controlStrip == nil ? "Default" : "Custom")
                    LabeledContent("PC Sign-In", value: DeviceSecrets.hasPassword(for: device) ? "Saved" : "Not Saved")
                } header: {
                    Text("Session")
                }
            } else {
                Section {
                    Toggle("Play Mac Audio", isOn: Binding(get: { device.playsAudio },
                                                          set: { store.setPlayMacAudio($0, for: device.id) }))
                    Toggle("Virtual Display", isOn: Binding(get: { device.fitsDisplay(on: device.platform) },
                                                            set: { store.setUseVirtualDisplay($0, for: device.id) }))
                    curtainToggle(for: device)
                    qualityPicker(for: device)
                    LabeledContent("Video", value: (device.preferredCodec ?? .hevc) == .hevc ? "HEVC" : "H.264")
                    LabeledContent("Controls", value: device.controlStrip == nil ? "Default" : "Custom")
                    LabeledContent("Mac Sign-In", value: DeviceSecrets.hasPassword(for: device) ? "Saved" : "Not Saved")
                } header: {
                    Text("Session")
                }
            }
        }
        .formStyle(.grouped)
    }

    private func curtainToggle(for device: SavedDevice) -> some View {
        Toggle("Curtain", isOn: Binding(get: { device.curtain == true }, set: { store.setCurtain($0, for: device.id) }))
            .accessibilityIdentifier("macDetail.curtain")
    }

    private func qualityPicker(for device: SavedDevice) -> some View {
        Picker("Quality", selection: Binding(get: { device.quality ?? .auto }, set: { store.setQuality($0, for: device.id) })) {
            ForEach(QualityPreset.offered, id: \.self) { preset in
                Text(preset.label).tag(preset)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 16) {
                if DevicePicture.isShown(for: device) {
                    LastScreenThumbnail(device: device, cornerRadius: 10, glyphSize: 30)
                        .frame(width: 128)
                } else {
                    DeviceIconTile(os: device.os, size: 64)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(device.name)
                        .font(.title.weight(.bold))
                        .lineLimit(1)
                    Text(device.kindName)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let availability { AvailabilityLabel(status: availability) }
                }
            }
            // One row where the pane is wide enough; otherwise Connect on its own line with the
            // rest under it, and in a narrow pane the rest as icons (each keeps its tooltip).
            // Every button is the same size and shape: one filled push button and plain
            // bordered ones, as in a Mac inspector, rather than a row of glass pills.
            // Asked once here, not in each of ViewThatFits' three layouts.
            let canLogIn = ScreenSharingPassword.canLogIn(device)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    connectButton
                    secondaryButtons(canLogIn: canLogIn)
                        .labelStyle(.titleAndIcon)
                }
                VStack(alignment: .leading, spacing: 8) {
                    connectButton
                    HStack(spacing: 8) { secondaryButtons(canLogIn: canLogIn) }
                        .labelStyle(.titleAndIcon)
                }
                VStack(alignment: .leading, spacing: 8) {
                    connectButton
                    HStack(spacing: 8) { secondaryButtons(canLogIn: canLogIn) }
                        .labelStyle(.iconOnly)
                }
            }
            .controlSize(.large)
            if let files, files.hasActiveTransfers {
                DeviceTransferBadge(files: files, macName: device.name) { actions.transfersDevice = device }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var connectButton: some View {
        Button {
            MacWindowRouter.shared.connect(to: device)
        } label: {
            Label("Connect", systemImage: "play.display")
                .padding(.horizontal, 6)
        }
        .buttonStyle(.borderedProminent)
        .labelStyle(.titleAndIcon)
        .keyboardShortcut(.defaultAction)
        .help("Open \(device.name)'s screen in a window")
        .accessibilityIdentifier("devices.connect")
    }

    @ViewBuilder private func secondaryButtons(canLogIn: Bool) -> some View {
        Group {
            if device.platform == .macOS {
                Button { actions.openWindow(on: device) } label: {
                    Label("Open a Window…", systemImage: "macwindow")
                }
                .help("Open one window from \(device.name)")
                .accessibilityIdentifier("macDetail.openWindow")
            }
            Button { actions.sendFiles(to: device) } label: {
                Label("Send Files…", systemImage: StripItem.sendFile.symbol)
            }
            .help("Send files to \(device.name) without opening its screen")
            if files?.hasTransfers == true {
                Button { actions.transfersDevice = device } label: {
                    Label("Transfers…", systemImage: "arrow.up.arrow.down")
                }
                .help("Files moving with \(device.name)")
            }
            Button { actions.editingDevice = device } label: {
                Label("Edit…", systemImage: "pencil")
            }
            .help("Change \(device.name)'s settings")
            if canLogIn {
                Button { actions.requestLogIn(to: device) } label: {
                    Label("Log In…", systemImage: "key")
                }
                .help("Log in with Screen Sharing: type \(device.name)'s saved password at its login or lock screen")
                .accessibilityLabel("Log In with Screen Sharing")
            }
        }
        .buttonStyle(.bordered)
    }

    private var address: String {
        device.port == VantageProtocol.defaultPort ? device.host : "\(device.host):\(device.port)"
    }
}

// MARK: - Windows

/// Opens session windows from anywhere: the list, the menu bar, and requests from Siri,
/// Shortcuts, Spotlight, or a `vantage://` link, which wait until Vantage is unlocked. Holds
/// on to an `openWindow` from the first window that appeared, so a request still opens its
/// session when no window is open to watch for it.
@MainActor
final class MacWindowRouter {
    static let shared = MacWindowRouter()
    private var openWindow: OpenWindowAction?
    /// Session windows open right now; files opened in Vantage go straight to a Mac without one.
    private(set) var openSessions = 0

    func attach(_ action: OpenWindowAction) {
        openWindow = action
    }

    func connect(to device: SavedDevice) {
        openWindow?(id: SessionWindow.sceneID, value: device.id)
    }

    func openWindowSession(on device: SavedDevice) {
        guard device.platform == .macOS, !AppLock.shared.isLocked else { return }
        MacWindowLaunch.launch(for: device) { [weak self] in
            guard !AppLock.shared.isLocked else { return }
            self?.openWindow?(id: WindowSessionRequest.sceneID, value: WindowSessionRequest(deviceID: device.id))
        }
    }

    func showDeviceList() {
        openWindow?(id: MacRootView.sceneID)
    }

    /// The Mac Siri, Shortcuts, Spotlight, or a link asked for, once Vantage is unlocked. A Mac
    /// that no longer exists is dropped rather than left to fire later.
    func openPendingConnection() {
        let pending = PendingConnection.shared
        guard !MacWindowLaunch.isWindowProcess, let destination = pending.destination, !AppLock.shared.isLocked, let openWindow else { return }
        pending.destination = nil
        let id: UUID
        switch destination {
        case .desktop(let deviceID):
            id = deviceID
        case .pinnedApp:
            // App Mode and pinned app launches live on iPhone and iPad; don't silently open a plain desktop.
            Log(.client).notice("ignoring pinned app request on macOS: App Mode is available on iPhone and iPad")
            return
        }
        guard DeviceStore.shared.devices.contains(where: { $0.id == id }) else { return }
        openWindow(id: SessionWindow.sceneID, value: id)
    }

    /// A file opened in Vantage from Finder or another app goes to an open session (the session
    /// takes it from the inbox), or else straight to the Mac used most recently without opening
    /// its screen. A Mac too old for that is opened instead. Waits for Touch ID like any request.
    func sendSharedFiles() {
        let inbox = SharedFileInbox.shared
        guard !inbox.pending.isEmpty, !AppLock.shared.isLocked, openSessions == 0 else { return }
        guard let device = mostRecentComputer else { return }
        let link = FileTransferCenter.shared.link(for: device)
        guard link.canSendWithoutScreen else {
            connect(to: device)
            return
        }
        for copy in inbox.take() { link.files.sendOutboxCopy(copy) }
    }

    /// Where files opened in Casement would go, named for the confirmation: an open session
    /// takes them, else the Mac used most recently.
    var sharedFilesDestination: String? {
        if openSessions > 0 { return "the computer you're connected to" }
        return mostRecentComputer?.name
    }

    /// The computer used most recently, never this Mac itself.
    private var mostRecentComputer: SavedDevice? {
        ThisMac.others(in: DeviceStore.shared.devices)
            .max(by: { ($0.lastConnected ?? .distantPast) < ($1.lastConnected ?? .distantPast) })
    }

    func sessionWindowOpened() { openSessions += 1 }
    func sessionWindowClosed() { openSessions = max(0, openSessions - 1) }
}

extension View {
    /// What every Mac window's root needs: the shared store and Tailscale state, the lock over
    /// the window, the chosen appearance, and a watch on pending connections and opened files.
    func macWindowRoot() -> some View {
        modifier(MacWindowRoot())
    }
}

private struct MacWindowRoot: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    @AppStorage("vantage.appearance") private var appearance = AppAppearance.automatic
    private let pending = PendingConnection.shared
    private let lock = AppLock.shared

    func body(content: Content) -> some View {
        content
            .appLockCurtain()
            .environment(DeviceStore.shared)
            .environment(MacApp.reachability)
            .environment(MacApp.tailscaleAccount)
            // One AppKit override for every scene, including Settings. Clearing it
            // restores inheritance from macOS even with multiple windows open.
            .onChange(of: appearance, initial: true) { _, choice in
                NSApp.appearance = switch choice {
                case .automatic: nil
                case .light: NSAppearance(named: .aqua)
                case .dark: NSAppearance(named: .darkAqua)
                }
            }
            .onAppear {
                MacWindowRouter.shared.attach(openWindow)
                lock.authenticate()
            }
            // `initial: true` catches a request that arrived before this window existed.
            .onChange(of: pending.destination, initial: true) { _, _ in MacWindowRouter.shared.openPendingConnection() }
            .onChange(of: lock.isLocked) { _, locked in
                guard !locked else { return }
                MacWindowRouter.shared.openPendingConnection()
                MacWindowRouter.shared.sendSharedFiles()
            }
            .onOpenURL { url in
                guard !MacWindowLaunch.isWindowProcess else { return }
                if url.isFileURL {
                    SharedFileInbox.shared.accept(url)
                    MacWindowRouter.shared.sendSharedFiles()
                } else if let link = PairingLink(url: url) {
                    PairingLinkInbox.shared.opened = link
                } else if let pinID = PinnedAppsCatalog.pinID(from: url) {
                    _ = pinID
                    Log(.client).notice("ignoring pinned app URL on macOS: App Mode is available on iPhone and iPad")
                } else if let id = DeviceCatalog.macID(from: url) {
                    pending.destination = .desktop(id)
                }
            }
    }
}

/// App-wide state the Mac's windows share. Settings and each session are scenes of their own,
/// so they can't inherit it from the device list the way iOS screens do.
@MainActor
enum MacApp {
    static let reachability: TailscaleReachability = {
        let reachability = TailscaleReachability()
        reachability.start()
        return reachability
    }()
    static let tailscaleAccount = TailscaleAccount()
}

/// Vantage Help in a window of its own (Help › Vantage Help, ⌘?).
struct MacHelpWindow: View {
    static let sceneID = "help"

    var body: some View {
        NavigationStack { HelpScreen() }
            .frame(minWidth: 460, idealWidth: 560, minHeight: 420, idealHeight: 640)
            .macWindowRoot()
    }
}

/// Help › What's New: every release's notes in a window of their own.
struct MacWhatsNewWindow: View {
    static let sceneID = "whats-new"

    var body: some View {
        NavigationStack { UpdateLogView() }
            .frame(minWidth: 460, idealWidth: 560, minHeight: 420, idealHeight: 680)
            .macWindowRoot()
    }
}

/// Vantage › About Vantage: the About page (version, links, help) in a small window of its own,
/// in place of the standard About panel, so it lives in one place rather than also in Settings.
struct MacAboutWindow: View {
    static let sceneID = "about"

    var body: some View {
        NavigationStack { AboutScreen() }
            .frame(width: 400, height: 600)
            .macWindowRoot()
    }
}

/// App-level behaviour SwiftUI has no scene modifier for.
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    /// Closing the device list shouldn't quit Vantage: sessions live in their own windows, and
    /// files keep moving with a Mac after its window closes. Quit with ⌘Q (from the device list;
    /// a session sends ⌘Q to the Mac it controls) or the Dock.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard MacWindowLaunch.isWindowProcess else { return false }
        return transfersFinished()
    }

    /// Clicking the Dock icon with every window closed brings the device list back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows, !MacWindowLaunch.isWindowProcess { MacWindowRouter.shared.showDeviceList() }
        return true
    }

    /// Keeps idle sleep and App Nap away from files and sessions in flight.
    func applicationDidFinishLaunching(_ notification: Notification) {
        MacTransferActivity.shared.start()
    }

    /// The paired window owns its file link. Let a transfer outlive the last window,
    /// then retire the Dock tile unless someone opened another window in this app.
    private func transfersFinished() -> Bool {
        withObservationTracking {
            !FileTransferCenter.shared.hasActiveTransfers
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.transfersFinished(),
                      !NSApp.windows.contains(where: { $0.isMiniaturized || $0.isVisible && $0.canBecomeMain }) else { return }
                NSApp.terminate(nil)
            }
        }
    }

    /// Siri and Shortcuts bring Vantage forward with a Mac to open, even with no window open to
    /// notice. Files cut off while Vantage was away pick up where they stopped.
    func applicationDidBecomeActive(_ notification: Notification) {
        MacWindowRouter.shared.openPendingConnection()
        MacApp.reachability.refresh()
        FileTransferCenter.shared.retryAll()
    }
}
#endif
