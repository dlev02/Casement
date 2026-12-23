import SwiftUI
import UniformTypeIdentifiers
import VantageCore

/// Home screen: a searchable, sortable list/grid of saved devices with Tailscale status.
struct DeviceListScreen: View {
    @Environment(DeviceStore.self) private var store
    @State private var actions = DeviceActions()
    @Binding var selectedDevice: SavedDevice?
    @Environment(\.scenePhase) private var scenePhase
    @State private var availability = HostAvailabilityStore()
    @State private var homeScreenPin: PinnedMacApp?
    @AppStorage("vantage.availabilityChecks") private var availabilityChecks = true
    private let pinnedApps = PinnedAppsStore.shared
    @State private var listWidth: CGFloat = 0
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    /// Files keep moving with a Mac after its session closes; its row shows them.
    private let transfers = FileTransferCenter.shared

    var body: some View {
        @Bindable var store = store
        NavigationStack {
            Group {
                if store.devices.isEmpty {
                    DeviceListEmptyState(actions: actions)
                } else if store.sortedDevices.isEmpty {
                    ContentUnavailableView.search(text: store.searchText)
                } else if store.isGridLayout {
                    gridView
                } else {
                    listView
                }
            }
            .navigationTitle("Casement")
            #if os(iOS)
            .modifier(MacHostedListBar())
            #endif
            // Nothing to search, sort or lay out until there's a computer (the empty state, and the
            // welcome in front of it, carry only the way forward).
            .modifier(SearchableWhen(isOn: !store.devices.isEmpty, text: $store.searchText, prompt: "Search computers"))
            .toolbar { toolbarContent }
            .safeAreaInset(edge: .top) { TailscaleBanner() }
            .deviceActionPresentations(actions)
            #if os(iOS)
            .sheet(item: $homeScreenPin) { pin in
                AddAppToHomeScreenSheet(pin: pin)
            }
            #endif
            .whatsNewPresentation(actions: actions, sessionIsOpen: selectedDevice != nil)
            .task {
                if selectedDevice == nil, let host = ClientOptions.takeAutoConnectHost() {
                    let device = ClientOptions.savedDevice(host, in: store.devices)
                    #if os(iOS)
                    if let bundleID = ClientOptions.autoConnectAppBundleID, let device {
                        if let pin = pinnedApps.pin(deviceID: device.id, deviceName: device.name, bundleID: bundleID,
                                                    appName: bundleID.components(separatedBy: ".").last ?? bundleID) {
                            PendingConnection.shared.destination = .pinnedApp(pin.id)
                        } else {
                            selectedDevice = device
                        }
                    } else if ClientOptions.autoConnectWindow { actions.windowDevice = device }
                    else if ClientOptions.autoConnectInputOnly { actions.inputOnlyDevice = device }
                    else { selectedDevice = device }
                    #else
                    selectedDevice = device
                    #endif
                }
                #if DEBUG
                // `-VantageSendTestFile` without a session: as if picked with Send Files… on the first Mac.
                if ClientOptions.autoConnectHost == nil, let bytes = ClientOptions.takeSendTestFileBytes(),
                   let device = store.devices.first {
                    transfers.link(for: device).files.queueTestFile(bytes: bytes)
                }
                #endif
                if ClientOptions.openTailscaleDevices { actions.showTailscaleDevices = true }
            }
            .task(id: availabilityKey) {
                guard availabilityKey != "paused" else { return }
                await availability.monitor(store.devices)
            }
            .onChange(of: availability.platforms) { _, platforms in store.recordPlatforms(platforms) }
            .onChange(of: availability.models) { _, models in store.recordModels(models) }
            .onChange(of: actions.connectDevice) { _, device in
                guard let device else { return }
                actions.connectDevice = nil
                selectedDevice = device
            }
            // Settings → Connection → Local Network: look for paired computers here while in front.
            .onChange(of: scenePhase, initial: true) { _, phase in LocalDiscovery.shared.update(active: phase == .active) }
        }
    }

    private var listView: some View {
        List {
            #if os(iOS)
            if showsPinnedApps {
                Section {
                    pinnedAppsDock(inset: 0)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            }
            #endif
            let devices = store.sortedDevices
            ForEach(devices) { device in
                DeviceListItem(device: device, isFirst: device.id == devices.first?.id, isLast: device.id == devices.last?.id,
                               showsPicture: showsPictures, availability: status(of: device), isStale: availability.stale.contains(device.id),
                               files: transfers.files(for: device.id),
                               onOpen: { selectedDevice = device }, onShowTransfers: { actions.transfersDevice = device },
                               onSendFiles: { actions.sendFiles(to: device) },
                               onSendPhotos: {
                                   #if os(iOS)
                                   actions.sendPhotos(to: device)
                                   #endif
                               },
                               dropFiles: { transfers.link(for: device).files })
                .swipeActions {
                    Button(role: .destructive) { actions.deviceToDelete = device } label: { Label("Remove", systemImage: "trash") }
                    Button { actions.editingDevice = device } label: { Label("Edit", systemImage: "pencil") }.tint(.blue)
                    if ScreenSharingPassword.canLogIn(device) {
                        Button { actions.requestLogIn(to: device) } label: { Label("Log In", systemImage: "key") }.tint(.orange)
                    }
                }
                .contextMenu { DeviceMenu(device: device, actions: actions) }
                #if os(visionOS)
                .listRowInsets(EdgeInsets()) // the row pads itself (`DeviceListItem.rowInsets`)
                #endif
            }
        }
        // A 13-inch iPad's rows would run a thousand points; keep them at a readable width.
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
        .contentMargins(.horizontal, max(20, (listWidth - 920) / 2), for: .scrollContent)
    }

    private var gridView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: gridInset) {
                #if os(iOS)
                if showsPinnedApps {
                    pinnedAppsDock(inset: gridInset)
                        .padding(.top, gridInset)
                }
                #endif
                LazyVGrid(columns: [gridColumn], spacing: gridColumn.spacing ?? 16) {
                    ForEach(store.sortedDevices) { device in
                        DeviceCard(device: device, showsPicture: showsPictures, availability: status(of: device),
                                   isStale: availability.stale.contains(device.id),
                                   files: transfers.files(for: device.id),
                                   onOpen: { selectedDevice = device }, onShowTransfers: { actions.transfersDevice = device },
                                   onSendFiles: { actions.sendFiles(to: device) },
                                   onSendPhotos: {
                                       #if os(iOS)
                                       actions.sendPhotos(to: device)
                                       #endif
                                   },
                                   dropFiles: { transfers.link(for: device).files })
                        .contextMenu { DeviceMenu(device: device, actions: actions) }
                    }
                    if store.searchText.isEmpty {
                        AddComputerTile(actions: actions, showsPicture: showsPictures)
                    }
                }
                .padding([.horizontal, .bottom], gridInset)
                .padding(.top, showsPinnedApps ? 0 : gridInset)
                #if os(visionOS)
                .padding(.horizontal, 8) // line the cards up with the window's toolbar and list insets
                #endif
            }
        }
        #if os(iOS)
        .background(Color(uiColor: .systemGroupedBackground))
        #endif
    }

    #if os(iOS)
    /// The pinned apps as a small Dock: icons alone on one tray, a line between computers when the
    /// pins are on several. A long one scrolls to the screen's edges past `inset`.
    private func pinnedAppsDock(inset: CGFloat) -> some View {
        let groups = pinsByComputer
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(Array(groups.enumerated()), id: \.element.first?.deviceID) { index, pins in
                    if index > 0 {
                        Capsule()
                            .fill(Color(uiColor: .separator))
                            .frame(width: 1, height: 36)
                            .accessibilityHidden(true)
                    }
                    ForEach(pins) { dockIcon($0) }
                }
            }
            .padding(PinnedAppsDock.padding)
            .background(Color.computerCardBackground, in: .rect(cornerRadius: 20, style: .continuous))
        }
        .contentMargins(.horizontal, inset, for: .scrollContent)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .scrollClipDisabled() // a lifted icon's shadow, and in the list a long Dock's end
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pinned Apps")
        .accessibilityIdentifier("deviceList.pinnedApps")
    }

    /// Each computer's pins together, computers and pins in the order they were pinned.
    private var pinsByComputer: [[PinnedMacApp]] {
        var order: [UUID] = []
        for pin in pinnedApps.pins where !order.contains(pin.deviceID) { order.append(pin.deviceID) }
        return order.map(pinnedApps.pins(for:))
    }

    private func dockIcon(_ pin: PinnedMacApp) -> some View {
        let icon = MacAppIcon(artwork: pinnedApps.artwork(for: pin.id), size: PinnedAppsDock.iconSize, name: pin.appName)
        let shape = RoundedRectangle(cornerRadius: PinnedAppsDock.iconSize * MacAppIconArtwork.cornerRatio, style: .continuous)
        return Button {
            PendingConnection.shared.destination = .pinnedApp(pin.id)
        } label: {
            icon
                .contentShape(shape)
                .contentShape([.hoverEffect, .contextMenuPreview], shape)
                .hoverEffect(.lift)
        }
        .buttonStyle(.plain)
        .contextMenu {
            // The menu names what the icon stands for, and which computer it's on.
            Section("\(pin.appName) on \(pin.deviceName)") {
                Button { PendingConnection.shared.destination = .pinnedApp(pin.id) } label: {
                    Label("Open", systemImage: "play.fill")
                }
                Button { homeScreenPin = pin } label: {
                    Label("Add to Home Screen…", systemImage: "plus.square.on.square")
                }
            }
            Button(role: .destructive) { pinnedApps.unpin(pin.id) } label: {
                Label("Unpin", systemImage: "pin.slash")
            }
        }
        .accessibilityLabel("\(pin.appName) on \(pin.deviceName)")
        .accessibilityShowsLargeContentViewer {
            icon
            Text(pin.appName)
        }
        .accessibilityIdentifier("deviceList.pinnedApp.\(pin.appName)")
    }
    #endif

    /// An upright phone shows one picture card across, big enough to read the name and see the
    /// picture (two across cut "Studio MacBook Pro" to "Studio MacB…"); a sideways phone fits two
    /// or three. On an iPad one or two computers get large cards, more share the width.
    private var gridColumn: GridItem {
        #if os(iOS)
        if verticalSizeClass == .compact { return GridItem(.adaptive(minimum: 220, maximum: 320), spacing: 16) }
        if isRegularWidth {
            return hasFewComputers ? GridItem(.adaptive(minimum: 340, maximum: 520), spacing: 24)
                                   : GridItem(.adaptive(minimum: 280, maximum: 400), spacing: 20)
        }
        // Without pictures a card is a glyph and two lines, so two still fit across.
        return showsPictures ? GridItem(.flexible(), spacing: 16) : GridItem(.adaptive(minimum: 160), spacing: 16)
        #else
        return GridItem(.adaptive(minimum: 240, maximum: 360), spacing: 16)
        #endif
    }

    /// One or two computers in the grid (as searched), which then get the larger cards.
    private var hasFewComputers: Bool { store.sortedDevices.count <= 2 }

    /// The one left edge on this screen: the large title, the pinned apps and the cards all start here.
    private var gridInset: CGFloat { isRegularWidth ? 20 : 16 }

    private var showsPinnedApps: Bool {
        #if os(iOS)
        !pinnedApps.pins.isEmpty && store.searchText.isEmpty
        #else
        false
        #endif
    }

    private var isRegularWidth: Bool {
        #if os(iOS)
        horizontalSizeClass == .regular
        #else
        false
        #endif
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .listLeading) {
            // A sheet over the list on every device, rather than a page that replaces it.
            Button { actions.showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                .accessibilityIdentifier("deviceList.settings")
        }
        ToolbarItemGroup(placement: .listTrailing) {
            if !store.devices.isEmpty {
                // Layout is its own button, not an item tucked under Sort: it shows what a click
                // switches to (also Settings → Appearance → Computer List). An iPad with one or two
                // computers on the grid has nothing a list would add, so the button waits for a
                // third; in the list it always stays, one tap back to the grid.
                if !(isRegularWidth && store.isGridLayout && store.devices.count <= 2) {
                    Button { store.isGridLayout.toggle() } label: {
                        Label(store.isGridLayout ? "Show as List" : "Show as Grid",
                              systemImage: store.isGridLayout ? "list.bullet" : "square.grid.2x2")
                    }
                    .accessibilityIdentifier("deviceList.layout")
                }
                Menu {
                    DeviceSortPicker()
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
            }
            AddDeviceMenu(actions: actions)
        }
        #if os(iOS)
        // The iPad app on a Mac already says "Casement" in the window's title bar; a second copy
        // in the bar (and a third, centred, in Mission Control) only repeats it.
        if MacHostedIPadApp.isRunning {
            ToolbarItem(placement: .principal) { Color.clear.frame(width: 0, height: 0).accessibilityHidden(true) }
        }
        #endif
    }

    /// Nothing at all while checks are off, rather than a "Checking…" that never ends.
    private func status(of device: SavedDevice) -> HostAvailability? {
        availabilityChecks ? availability.statuses[device.id] ?? .checking : nil
    }

    /// Once any computer has a picture (a cover, or a last screen), every card and row makes room
    /// for one, so the grid and the list stay even; those without one show their glyph there.
    private var showsPictures: Bool {
        store.devices.contains { DevicePicture.isShown(for: $0) }
    }

    private var availabilityKey: String {
        guard scenePhase == .active, selectedDevice == nil, availabilityChecks else { return "paused" }
        return store.devices.map { "\($0.id):\($0.host):\($0.port):\($0.identityCheckKey)" }.joined(separator: "|")
    }
}

/// Everything the device list asks for besides opening a session: adding, editing, and removing
/// Macs, sending them files, and logging in through Screen Sharing. The list (and on the Mac, the
/// sidebar and the menu bar) sets these; `deviceActionPresentations` presents them.
@MainActor
@Observable
final class DeviceActions {
    #if os(macOS)
    /// The Mac has one device list window; the menu bar reaches it from any window, a session's too.
    static let shared = DeviceActions()
    #endif

    var showAddDevice = false
    /// The read-only Info sheet (a computer's menu → Info).
    var infoDevice: SavedDevice?
    var showSettings = false
    var showTailscaleDevices = false
    var editingDevice: SavedDevice?
    /// Choose Cover… (`ComputerCoverPicker`).
    var coverDevice: SavedDevice?
    var deviceToDelete: SavedDevice?
    var deviceToLogIn: SavedDevice?
    var transfersDevice: SavedDevice?
    /// Send Files… / Send Photos… picks items for this computer without opening its screen.
    var sendFilesDevice: SavedDevice?
    var showSendFiles = false
    #if os(iOS)
    var showSendPhotos = false
    #endif
    /// Trackpad & Keyboard: this device as the computer's trackpad and keyboard, with no picture.
    var inputOnlyDevice: SavedDevice?
    var windowDevice: SavedDevice?

    /// A sheet, picker, question or session of the list's own is up (or about to be).
    var isPresenting: Bool {
        #if os(iOS)
        if showSendPhotos { return true }
        #endif
        return showAddDevice || showSettings || showTailscaleDevices || showSendFiles
            || [infoDevice, editingDevice, coverDevice, deviceToDelete, deviceToLogIn, transfersDevice,
                inputOnlyDevice, windowDevice, connectDevice].contains { $0 != nil }
    }

    func openWindow(on device: SavedDevice) {
        guard device.platform == .macOS else { return }
        #if os(macOS)
        MacWindowRouter.shared.openWindowSession(on: device)
        #else
        windowDevice = device
        #endif
    }
    /// Connect from a menu or Info: the list opens this computer's session and clears it.
    var connectDevice: SavedDevice?
    /// Info opens running Check Connection (the menu's Check Connection).
    var infoStartsCheck = false
    /// What Info asked for once it has closed (Connect, Trackpad & Keyboard, Send Files), so the
    /// next presentation never fights the sheet on its way out.
    private var afterInfo: (() -> Void)?

    func showInfo(_ device: SavedDevice, checking: Bool = false) {
        infoStartsCheck = checking
        infoDevice = device
    }

    /// Closes Info, then does `action`.
    func closeInfo(then action: @escaping () -> Void) {
        afterInfo = action
        infoDevice = nil
    }

    func infoDidClose() {
        infoStartsCheck = false
        let action = afterInfo
        afterInfo = nil
        action?()
    }

    /// Files for this Mac, straight from the Files picker: they go over a files-only session, and
    /// the Mac's row shows them moving.
    func sendFiles(to device: SavedDevice) {
        sendFilesDevice = device
        showSendFiles = true
    }

    #if os(iOS)
    /// Photos, screenshots and videos from Photos, sent over the same resumable file channel.
    func sendPhotos(to device: SavedDevice) {
        sendFilesDevice = device
        showSendPhotos = true
    }
    #endif

    /// Log In from a menu or swipe. Where Face ID (or Touch ID, or the passcode) is asked before
    /// the password leaves the Keychain, that prompt is the confirmation; elsewhere a dialog asks.
    func requestLogIn(to device: SavedDevice) {
        if PasswordConfirmation.willAsk {
            logIn(to: device)
        } else {
            deviceToLogIn = device
        }
    }

    /// Asks for Face ID, types the password through Screen Sharing, then waits for Casement Host
    /// and offers Connect (`ScreenSharingLogIn`).
    func logIn(to device: SavedDevice) {
        ScreenSharingLogIn.shared.start(device, fromSession: false)
    }
}

extension View {
    /// The sheets, file picker, and confirmations behind `DeviceActions`.
    func deviceActionPresentations(_ actions: DeviceActions) -> some View {
        modifier(DeviceActionPresentations(actions: actions))
    }
}

private struct DeviceActionPresentations: ViewModifier {
    @Bindable var actions: DeviceActions
    #if os(visionOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    @Environment(DeviceStore.self) private var store
    @Environment(TailscaleReachability.self) private var reachability
    private let transfers = FileTransferCenter.shared
    private let logIn = ScreenSharingLogIn.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $actions.showAddDevice) {
                AddDeviceSheet().appLockCurtain()
            }
            #if os(iOS)
            // From UIKit, so an iPad's mouse can drive the computer through pointer lock (`SessionCover`).
            .sessionCover(item: $actions.inputOnlyDevice, offersExternalDisplay: false, sessionKind: .trackpad) { device in
                RemoteSessionScreen(device: device, inputOnly: true)
                    .environment(store)
                    .environment(reachability)
            }
            .sessionCover(item: $actions.windowDevice, offersExternalDisplay: false, sessionKind: .window) { device in
                RemoteSessionScreen(device: device, window: true)
                    .environment(store)
                    .environment(reachability)
            }
            #elseif os(visionOS)
            .onChange(of: actions.windowDevice) { _, device in
                guard let device else { return }
                actions.windowDevice = nil
                openWindow(id: WindowSessionRequest.sceneID, value: WindowSessionRequest(deviceID: device.id))
            }
            #endif
            .sheet(isPresented: $actions.showSettings) {
                #if os(macOS)
                MacSettingsSheet().appLockCurtain()
                #else
                SettingsSheet().appLockCurtain()
                #endif
            }
            .sheet(isPresented: $actions.showTailscaleDevices) {
                TailscaleDevicesSheet().appLockCurtain()
            }
            .sheet(item: $actions.editingDevice) { device in
                AddDeviceSheet(existing: device).appLockCurtain()
            }
            .sheet(item: $actions.coverDevice) { device in
                ComputerCoverPicker(device: device).appLockCurtain()
            }
            .sheet(item: $actions.infoDevice, onDismiss: { actions.infoDidClose() }) { device in
                DeviceInfoSheet(deviceID: device.id, actions: actions, startsCheck: actions.infoStartsCheck).appLockCurtain()
            }
            .sheet(item: $actions.transfersDevice) { device in
                TransfersSheet(files: transfers.link(for: device).files, macName: device.name, host: device.hostNoun)
                    .appLockCurtain()
            }
            .fileImporter(isPresented: $actions.showSendFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result, !urls.isEmpty, let device = actions.sendFilesDevice else { return }
                transfers.link(for: device).files.send(urls, securityScoped: true)
            }
            #if os(iOS)
            .photoTransferPicker(isPresented: $actions.showSendPhotos) {
                actions.sendFilesDevice.map { transfers.link(for: $0).files }
            }
            #endif
            .confirmationDialog(
                actions.deviceToDelete.map { "Remove “\($0.name)”?" } ?? "",
                isPresented: Binding(get: { actions.deviceToDelete != nil }, set: { if !$0 { actions.deviceToDelete = nil } }),
                titleVisibility: .visible,
                presenting: actions.deviceToDelete
            ) { device in
                Button("Remove", role: .destructive) { store.remove(device) }
                Button("Cancel", role: .cancel) {}
            } message: { device in
                Text("“\(device.name)” will be removed from Casement. \(device.hostNoun.theCapitalized) itself is not affected, and you can add it again later.")
            }
            .confirmationDialog(
                actions.deviceToLogIn.map { "Log in to “\($0.name)”?" } ?? "",
                isPresented: Binding(get: { actions.deviceToLogIn != nil }, set: { if !$0 { actions.deviceToLogIn = nil } }),
                titleVisibility: .visible,
                presenting: actions.deviceToLogIn
            ) { device in
                Button("Type Password") { actions.logIn(to: device) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Casement signs in to the Mac's Screen Sharing, types your saved password and Return, and tells you when the Mac is ready. Use this when the Mac is at its login or lock screen, for example after a restart.")
            }
            .logInHomeAddressQuestion(fromSession: false)
            .overlay(alignment: .bottom) {
                if let progress = logIn.progress, !progress.fromSession {
                    LogInStatusBadge(progress: progress) {
                        logIn.clear(progress.deviceID)
                        PendingConnection.shared.requestedMacID = progress.deviceID
                    } onDismiss: {
                        logIn.clear(progress.deviceID)
                    }
                    .padding(.bottom, 24)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.smooth(duration: 0.3), value: logIn.progress)
    }
}

/// A computer's context menu, in the list and grid, and in the Mac's sidebar: what you can do
/// with it, then about it, then Remove.
struct DeviceMenu: View {
    let device: SavedDevice
    let actions: DeviceActions
    private let transfers = FileTransferCenter.shared

    var body: some View {
        Section {
            #if !os(macOS) // the Mac's sidebar connects on selection and its own button
            Button { actions.connectDevice = device } label: { Label("Connect", systemImage: "play.fill") }
            #endif
            if device.platform == .macOS {
                Button { actions.openWindow(on: device) } label: {
                    Label("Open a Window…", systemImage: "macwindow")
                }
                .accessibilityIdentifier("devices.openWindow")
            }
            #if os(iOS)
            Button { actions.inputOnlyDevice = device } label: {
                Label("Trackpad & Keyboard", systemImage: "rectangle.and.hand.point.up.left")
            }
            #endif
            Button { actions.sendFiles(to: device) } label: { Label("Send Files…", systemImage: StripItem.sendFile.symbol) }
            #if os(iOS)
            Button { actions.sendPhotos(to: device) } label: { Label("Send Photos…", systemImage: "photo.on.rectangle") }
            #endif
            if transfers.files(for: device.id)?.hasTransfers == true {
                Button { actions.transfersDevice = device } label: { Label("Transfers…", systemImage: "arrow.up.arrow.down") }
            }
        }
        Section {
            Button { actions.showInfo(device) } label: { Label(Self.infoTitle, systemImage: "info.circle") }
            Button { actions.showInfo(device, checking: true) } label: {
                Label("Check Connection", systemImage: "stethoscope")
            }
            Button { actions.editingDevice = device } label: { Label(Self.editTitle, systemImage: "pencil") }
            Button { actions.coverDevice = device } label: { Label("Choose Cover…", systemImage: "photo.on.rectangle.angled") }
            if ScreenSharingPassword.canLogIn(device) {
                Button { actions.requestLogIn(to: device) } label: { Label("Log In with Screen Sharing", systemImage: "key") }
            }
        }
        Button(role: .destructive) { actions.deviceToDelete = device } label: { Label("Remove", systemImage: "trash") }
    }

    #if os(macOS)
    static let editTitle = "Edit…" // it opens a sheet
    static let infoTitle = "Get Info"
    #else
    static let editTitle = "Edit"
    static let infoTitle = "Info"
    #endif
}

/// Add from Tailscale, or by name or address.
struct AddDeviceMenu: View {
    let actions: DeviceActions

    var body: some View {
        Menu {
            AddDeviceMenuItems(actions: actions)
        } label: {
            Label("Add Computer", systemImage: "plus")
        }
    }
}

struct AddDeviceMenuItems: View {
    let actions: DeviceActions

    var body: some View {
        Button { actions.showTailscaleDevices = true } label: { Label("Add from Tailscale…", systemImage: "network") }
        Button { actions.showAddDevice = true } label: { Label("Add Manually…", systemImage: "keyboard") }
    }
}

/// How the device list is ordered.
struct DeviceSortPicker: View {
    @Environment(DeviceStore.self) private var store

    var body: some View {
        Picker("Sort", selection: Binding(get: { store.sort }, set: { store.sort = $0 })) {
            ForEach(DeviceSort.allCases) { sort in
                Label(sort.label, systemImage: sort.symbol).tag(sort)
            }
        }
        // The choices sit in the Sort menu itself, not in a "Sort" submenu inside it.
        .pickerStyle(.inline)
        .labelsHidden()
    }
}

/// No computers saved yet: the way into Set Up a Computer (the same steps as the first launch,
/// not a second copy of them), with the two ways to add one for those who know what they want.
struct DeviceListEmptyState: View {
    let actions: DeviceActions

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 18) {
                    ComputerSearchAnimation(computerSymbol: "desktopcomputer.and.macbook")
                        .accessibilityHidden(true)
                    VStack(spacing: 8) {
                        Text("Add a Mac or PC")
                            .font(.title2.weight(.bold))
                            .accessibilityAddTraits(.isHeader)
                        Text("Install Casement Host on the computer, then pair once.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: 360)
                }

                VStack(spacing: 14) {
                    Button { FirstRun.shared.showSetup() } label: {
                        Text("Set Up a Computer").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .prominentFill()
                    .controlSize(.large)
                    .accessibilityIdentifier("deviceList.setUp")
                    // Side by side where there's room; stacked on a narrow phone or large text.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { addButtons }
                        VStack(spacing: 10) { addButtons }
                    }
                }
                .frame(maxWidth: 400)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 32)
            .frame(maxWidth: .infinity)
            .containerRelativeFrame(.vertical, alignment: .center) { length, _ in length }
        }
        .scrollBounceBehavior(.basedOnSize)
        .offersHostDownloadThroughHandoff()
        .accessibilityIdentifier("deviceList.empty")
    }

    /// The same width each, so neither looks like an afterthought. Titles never wrap: when the
    /// pair doesn't fit on a line, `ViewThatFits` stacks them.
    @ViewBuilder private var addButtons: some View {
        Button { actions.showTailscaleDevices = true } label: {
            Text("Add from Tailscale…").fixedSize().frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        Button { actions.showAddDevice = true } label: {
            Text("Add Manually…").fixedSize().frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }
}

/// Shown above the list while Tailscale is off on this device, with a way to open it.
struct TailscaleBanner: View {
    @Environment(TailscaleReachability.self) private var reachability

    var body: some View {
        if !reachability.isActive {
            HStack(spacing: 8) {
                Image(systemName: "network.slash")
                    .accessibilityHidden(true)
                Text(reachability.otherVPNActive ? "Tailscale isn’t connected (another VPN is active)" : "Tailscale isn’t connected")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Open") { TailscaleReachability.openTailscaleApp() }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Open Tailscale")
            }
            .font(.callout)
            .padding(12)
            #if os(macOS)
            // Flat in the Mac's sidebar, which is glass already.
            .background(.fill.tertiary, in: .rect(cornerRadius: 10))
            #else
            .platformGlass(in: .rect(cornerRadius: 16))
            #endif
            .padding(.horizontal)
        }
    }
}

/// A computer in the list: its picture or glyph with the status dot, its name and how it's
/// reached, what it is and (only then) what needs doing. At accessibility sizes it stacks, so
/// names wrap at word boundaries instead of a letter at a time.
struct DeviceRow: View {
    let device: SavedDevice
    var showsPicture = false
    var availability: HostAvailability? = .checking
    var isStale = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The last screen's thumbnail, 16:10 at the icon tile's height.
    static let pictureWidth: CGFloat = 64

    var body: some View {
        let stacked = dynamicTypeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 14))
        layout {
            DeviceThumbnail(device: device, showsPicture: showsPicture, status: availability, isStale: isStale)
                .frame(width: showsPicture && !stacked ? Self.pictureWidth : nil)
            VStack(alignment: .leading, spacing: 2) {
                DeviceNameLine(device: device)
                DeviceKindLine(device: device, status: availability)
            }
            if !stacked { Spacer(minLength: 0) }
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(DeviceAccessibility.label(device, status: availability))
        .accessibilityAddTraits(.isButton)
    }
}

/// A Mac in the list: its row opens the session, and while files move with it a line under the
/// name shows them (its own button, so it isn't swallowed by the row's).
private struct DeviceListItem: View {
    let device: SavedDevice
    /// Where the row sits in its section, which rounds only its outer corners.
    let isFirst: Bool
    let isLast: Bool
    let showsPicture: Bool
    let availability: HostAvailability?
    let isStale: Bool
    let files: FileTransferController?
    let onOpen: () -> Void
    let onShowTransfers: () -> Void
    let onSendFiles: () -> Void
    var onSendPhotos: () -> Void = {}
    /// Files dropped on the row go to this Mac's queue.
    let dropFiles: () -> FileTransferController
    @State private var isDropTargeted = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    #if os(visionOS)
    static let rowInsets = EdgeInsets(top: 8, leading: 20, bottom: 8, trailing: 20)
    /// The list section's corner radius (checked against it in the simulator).
    private static let sectionCornerRadius: CGFloat = 32
    #else
    static let rowInsets = EdgeInsets()
    private static let sectionCornerRadius: CGFloat = 0
    #endif

    /// The row's cell: square, except for the section's rounded corners at either end, so the gaze
    /// highlight fills it exactly.
    private var cellShape: UnevenRoundedRectangle {
        let top = isFirst ? Self.sectionCornerRadius : 0
        let bottom = isLast ? Self.sectionCornerRadius : 0
        return UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                                      bottomTrailingRadius: bottom, topTrailingRadius: top)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onOpen) {
                DeviceRow(device: device, showsPicture: showsPicture, availability: availability, isStale: isStale)
                    #if os(visionOS)
                    // The row's own insets, inside the button, so the gaze highlight fills the
                    // whole row rather than hugging its text (the list adds none; see below).
                    .padding(.horizontal, Self.rowInsets.leading)
                    .padding(.vertical, Self.rowInsets.top)
                    #endif
            }
            .rowButtonStyle(in: cellShape)
            .accessibilityAction(named: "Send Files") { onSendFiles() }
            #if os(iOS)
            .accessibilityAction(named: "Send Photos") { onSendPhotos() }
            #endif
            if let files, files.hasActiveTransfers {
                DeviceTransferBadge(files: files, macName: device.name, onOpen: onShowTransfers)
                    // Under the name, past the icon (or picture) and its spacing.
                    .padding(.leading, (dynamicTypeSize.isAccessibilitySize ? 0 : (showsPicture ? DeviceRow.pictureWidth : 44) + 14) + Self.rowInsets.leading)
                    .padding(.bottom, 6 + Self.rowInsets.bottom)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: files?.hasActiveTransfers == true)
        .overlay(alignment: .trailing) {
            if isDropTargeted { DropTargetHint(macName: device.name).transition(.opacity) }
        }
        .animation(.easeOut(duration: isDropTargeted ? 0.2 : 0.15), value: isDropTargeted)
        .onDrop(of: [.item], delegate: FileDropDelegate(isEnabled: true, isTargeted: $isDropTargeted, files: dropFiles))
    }
}

/// "Drop to send to ⟨Mac⟩" at the end of a row or the foot of a card while files hover over it.
struct DropTargetHint: View {
    let macName: String

    var body: some View {
        Label("Drop to send", systemImage: StripItem.sendFile.symbol)
            .font(.callout.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.accentColor, in: .capsule)
            .accessibilityLabel("Drop to send to \(macName)")
    }
}

#if os(iOS)
/// The pinned apps' tray. An icon's own corner (about 12 pt) plus the padding makes 20 pt, the
/// computers' cards' corner, so the two curves share a centre.
private enum PinnedAppsDock {
    static let iconSize: CGFloat = 52
    static let padding: CGFloat = 8
}
#endif

/// A computer in the grid: the card opens the session; while files move with it a line at the
/// bottom shows them. Content on the grouped background, not glass (glass is for controls).
struct DeviceCard: View {
    let device: SavedDevice
    var showsPicture = false
    var availability: HostAvailability? = .checking
    var isStale = false
    var files: FileTransferController?
    var onOpen: () -> Void = {}
    var onShowTransfers: () -> Void = {}
    var onSendFiles: () -> Void = {}
    var onSendPhotos: () -> Void = {}
    var dropFiles: (() -> FileTransferController)?
    @State private var isDropTargeted = false
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onOpen) {
                Group {
                    if showsPicture {
                        // The picture inset by the same margin all round, its corners concentric
                        // with the card's.
                        VStack(alignment: .leading, spacing: 12) {
                            DeviceThumbnail(device: device, showsPicture: true, status: availability, isStale: isStale,
                                            pictureCornerRadius: 20 - Self.pictureInset, glyphSize: 34)
                                .padding([.horizontal, .top], Self.pictureInset)
                            details
                                .padding(.horizontal, 16)
                                .padding(.bottom, 16)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 14) {
                            DeviceThumbnail(device: device, showsPicture: false, status: availability, isStale: isStale, tileSize: 48)
                            details
                        }
                        .padding(16)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                // The button reaches the card's edges, so all of it opens the Mac and, on
                // visionOS, the gaze highlight fills the card.
                .contentShape(.rect)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(DeviceAccessibility.label(device, status: availability))
            }
            .rowButtonStyle(in: .rect(cornerRadius: 20, style: .continuous))
            .accessibilityAction(named: "Send Files") { onSendFiles() }
            #if os(iOS)
            .accessibilityAction(named: "Send Photos") { onSendPhotos() }
            #endif
            if let files, files.hasActiveTransfers {
                DeviceTransferBadge(files: files, macName: device.name, onOpen: onShowTransfers)
                    .padding([.horizontal, .bottom], 16)
                    .padding(.top, -6) // 10 pt under the card's text
                    .transition(.opacity)
            }
        }
        // As tall as the row's tallest card, so a name on two lines doesn't leave its neighbours short.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        #if os(visionOS)
        .platformGlass(in: .rect(cornerRadius: 20))
        #else
        .background(Color.computerCardBackground, in: .rect(cornerRadius: 20, style: .continuous))
        #endif
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .overlay(alignment: .bottomTrailing) { DropTargetHint(macName: device.name).padding(12) }
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: files?.hasActiveTransfers == true)
        .animation(.easeOut(duration: isDropTargeted ? 0.2 : 0.15), value: isDropTargeted)
        .onDrop(of: [.item], delegate: FileDropDelegate(isEnabled: dropFiles != nil, isTargeted: $isDropTargeted,
                                                        files: { dropFiles?() ?? FileTransferController() }))
    }

    private static let pictureInset: CGFloat = 8

    private var details: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Up to two lines, so a long name wraps between words instead of losing its end.
            DeviceNameLine(device: device, maxLines: 2)
            // A computer named for its kind has no second line; its space stays, so every card
            // in a row is the same height.
            ZStack(alignment: .topLeading) {
                Text(verbatim: " ").font(.subheadline).hidden()
                DeviceKindLine(device: device, status: availability)
            }
        }
    }
}

/// The rounded, tinted tile used for device icons in the list and grid.
struct DeviceIconTile: View {
    let os: String
    var size: CGFloat = 44
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(Color.accentColor.opacity(0.14))
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: osSymbol(os))
                    .font(.system(size: size * 0.46, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
            .accessibilityHidden(true)
    }
}

struct AvailabilityLabel: View {
    let status: HostAvailability
    /// Increased on a selected Mac sidebar row, where an orange word on the accent fill is hard to read.
    @Environment(\.backgroundProminence) private var prominence
    var body: some View {
        HStack(spacing: 6) {
            if status == .checking {
                ProgressView().controlSize(.mini).accessibilityHidden(true)
            } else {
                Circle().fill(status.tint).frame(width: 7, height: 7)
            }
            Text(status.label)
                .font(.footnote)
                .foregroundStyle(status.isWarning && prominence != .increased ? status.tint : .secondary)
        }
        .padding(.top, 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.label)
    }
}

func lastConnectedText(_ date: Date) -> String {
    if Date().timeIntervalSince(date) < 60 { return "Just now" }
    return date.formatted(.relative(presentation: .named))
}

extension HostAvailability {
    var tint: Color {
        switch self {
        case .ready, .online: .green
        case .pairingRequired, .needsPermission, .incompatible: .orange
        case .identityChanged: .red
        case .checking, .unavailable: .secondary
        }
    }
    var isWarning: Bool {
        switch self {
        case .pairingRequired, .needsPermission, .incompatible, .identityChanged: true
        default: false
        }
    }
}

func osSymbol(_ os: String) -> String {
    switch os.lowercased() {
    case let value where value.contains("mac"): "macbook"
    case let value where value.contains("windows"): "pc"
    case let value where value.contains("ios"): "ipad"
    default: "display"
    }
}

/// `.searchable` only while there's something to search.
private struct SearchableWhen: ViewModifier {
    let isOn: Bool
    @Binding var text: String
    let prompt: String

    func body(content: Content) -> some View {
        if isOn {
            content.searchable(text: $text, prompt: prompt)
        } else {
            content
        }
    }
}

private extension ToolbarItemPlacement {
    #if os(macOS) // the Mac has no top bar
    static var listLeading: Self { .navigation }
    static var listTrailing: Self { .primaryAction }
    #else
    static var listLeading: Self { .topBarLeading }
    static var listTrailing: Self { .topBarTrailing }
    #endif
}
