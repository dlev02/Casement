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
    @AppStorage("vantage.availabilityChecks") private var availabilityChecks = true
    /// Files keep moving with a Mac after its session closes; its row shows them.
    private let transfers = FileTransferCenter.shared
    private let previews = LastScreenStore.shared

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
            .searchable(text: $store.searchText, prompt: "Search computers")
            .toolbar { toolbarContent }
            .safeAreaInset(edge: .top) { TailscaleBanner() }
            .deviceActionPresentations(actions)
            .task {
                if selectedDevice == nil, let host = ClientOptions.takeAutoConnectHost() {
                    let device = store.devices.first { $0.host == host }
                    #if os(iOS)
                    if ClientOptions.autoConnectInputOnly { actions.inputOnlyDevice = device } else { selectedDevice = device }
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
                guard scenePhase == .active, selectedDevice == nil, availabilityChecks else { return }
                await availability.monitor(store.devices)
            }
            .onChange(of: availability.platforms) { _, platforms in store.recordPlatforms(platforms) }
            // Settings → Connection → Local Network: look for paired computers here while in front.
            .onChange(of: scenePhase, initial: true) { _, phase in LocalDiscovery.shared.update(active: phase == .active) }
        }
    }

    private var listView: some View {
        List {
            let devices = store.sortedDevices
            ForEach(devices) { device in
                DeviceListItem(device: device, isFirst: device.id == devices.first?.id, isLast: device.id == devices.last?.id,
                               showsPicture: showsPictures, availability: status(of: device),
                               files: transfers.files(for: device.id),
                               onOpen: { selectedDevice = device }, onShowTransfers: { actions.transfersDevice = device },
                               onSendFiles: { actions.sendFiles(to: device) }, dropFiles: { transfers.link(for: device).files })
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
    }

    private var gridView: some View {
        ScrollView {
            // Cards with a picture are tall, so they go two across even on a phone.
            LazyVGrid(columns: [GridItem(.adaptive(minimum: showsPictures ? 160 : 200), spacing: 16)], spacing: 16) {
                ForEach(store.sortedDevices) { device in
                    DeviceCard(device: device, showsPicture: showsPictures, availability: status(of: device),
                               files: transfers.files(for: device.id),
                               onOpen: { selectedDevice = device }, onShowTransfers: { actions.transfersDevice = device },
                               onSendFiles: { actions.sendFiles(to: device) }, dropFiles: { transfers.link(for: device).files })
                    .contextMenu { DeviceMenu(device: device, actions: actions) }
                }
            }
            .padding()
            #if os(visionOS)
            .padding(.horizontal, 8) // line the cards up with the window's toolbar and list insets
            #endif
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .listLeading) {
            // A sheet over the list on every device, rather than a page that replaces it.
            Button { actions.showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                .accessibilityIdentifier("deviceList.settings")
        }
        ToolbarItemGroup(placement: .listTrailing) {
            // Layout is its own button, not an item tucked under Sort: it shows what a click
            // switches to (also Settings → Appearance → Device List).
            Button { store.isGridLayout.toggle() } label: {
                Label(store.isGridLayout ? "Show as List" : "Show as Grid",
                      systemImage: store.isGridLayout ? "list.bullet" : "square.grid.2x2")
            }
            .accessibilityIdentifier("deviceList.layout")
            Menu {
                DeviceSortPicker()
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down")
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

    /// Once any computer has a last screen, every card and row makes room for one, so the grid
    /// and the list stay even; those without one show their glyph there.
    private var showsPictures: Bool {
        previews.isEnabled && store.devices.contains { previews.hasPicture($0.id) }
    }

    private var availabilityKey: String {
        guard scenePhase == .active, selectedDevice == nil, availabilityChecks else { return "paused" }
        return store.devices.map { "\($0.id):\($0.host):\($0.port)" }.joined(separator: "|")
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
    var deviceToDelete: SavedDevice?
    var deviceToLogIn: SavedDevice?
    var logInStatus: LogInStatus?
    /// A Mac that didn't answer over Tailscale, waiting for a yes before its home address is tried.
    var deviceToLogInAtHome: SavedDevice?
    var transfersDevice: SavedDevice?
    /// Send Files… picks files for this Mac without opening its screen.
    var sendFilesDevice: SavedDevice?
    var showSendFiles = false
    /// Trackpad & Keyboard: this device as the Mac's trackpad and keyboard, with no picture.
    var inputOnlyDevice: SavedDevice?

    /// Files for this Mac, straight from the Files picker: they go over a files-only session, and
    /// the Mac's row shows them moving.
    func sendFiles(to device: SavedDevice) {
        sendFilesDevice = device
        showSendFiles = true
    }

    /// Log In from a menu or swipe. Where Face ID (or Touch ID, or the passcode) is asked before
    /// the password leaves the Keychain, that prompt is the confirmation; elsewhere a dialog asks.
    func requestLogIn(to device: SavedDevice) {
        if PasswordConfirmation.willAsk {
            logIn(to: device)
        } else {
            deviceToLogIn = device
        }
    }

    /// Asks for Face ID first unless `confirmed` (the home-address retry, already asked about).
    func logIn(to device: SavedDevice, atHomeAddress: Bool = false, confirmed: Bool = false) {
        guard logInStatus?.isTyping != true else { return }
        Task {
            if !confirmed {
                switch await PasswordConfirmation.confirm("Log in to \(device.name)") {
                case .confirmed: break
                case .cancelled: return
                case .failed(let message):
                    logInStatus = .failed(message)
                    try? await Task.sleep(for: .seconds(6))
                    logInStatus = nil
                    return
                }
            }
            logInStatus = .typing(device.name)
            do {
                try await ScreenSharingPassword.logIn(to: device, atHomeAddress: atHomeAddress)
                logInStatus = .sent(device.name)
                try? await Task.sleep(for: .seconds(3))
            } catch is ScreenSharingPassword.HomeAddressAvailable {
                // The Mac didn't answer over Tailscale; ask before typing the password anywhere else.
                logInStatus = nil
                deviceToLogInAtHome = device
                return
            } catch {
                logInStatus = .failed(ScreenSharingPassword.message(for: error))
                try? await Task.sleep(for: .seconds(6))
            }
            logInStatus = nil
        }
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
    @Environment(DeviceStore.self) private var store
    private let transfers = FileTransferCenter.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $actions.showAddDevice) {
                AddDeviceSheet().appLockCurtain()
            }
            #if os(iOS)
            .fullScreenCover(item: $actions.inputOnlyDevice) { device in
                RemoteSessionScreen(device: device, inputOnly: true).environment(store)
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
            .sheet(item: $actions.infoDevice) { device in
                DeviceInfoSheet(deviceID: device.id).appLockCurtain()
            }
            .sheet(item: $actions.transfersDevice) { device in
                NavigationStack {
                    TransfersView(files: transfers.link(for: device).files, macName: device.name, host: device.hostNoun)
                }
                #if os(macOS)
                .frame(minWidth: 460, idealWidth: 520, minHeight: 360, idealHeight: 480)
                #endif
                .appLockCurtain()
            }
            .fileImporter(isPresented: $actions.showSendFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result, !urls.isEmpty, let device = actions.sendFilesDevice else { return }
                transfers.link(for: device).files.send(urls, securityScoped: true)
            }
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
                Text("Casement signs in to the Mac's Screen Sharing and types your saved password and Return. Use this when the Mac is at its login or lock screen, for example after a restart.")
            }
            .confirmationDialog(
                actions.deviceToLogInAtHome.map { "Type the password at \(ScreenSharingPassword.homeAddress(of: $0) ?? "its home address")?" } ?? "",
                isPresented: Binding(get: { actions.deviceToLogInAtHome != nil }, set: { if !$0 { actions.deviceToLogInAtHome = nil } }),
                titleVisibility: .visible,
                presenting: actions.deviceToLogInAtHome
            ) { device in
                Button("Type Password") { actions.logIn(to: device, atHomeAddress: true, confirmed: true) }
                Button("Cancel", role: .cancel) {}
            } message: { device in
                Text("“\(device.name)” didn't answer over Tailscale. Its home network address is a plain local address: away from home, whatever answers there would receive the password. Continue only on your home network or through your Tailscale subnet router.")
            }
            .overlay(alignment: .bottom) {
                if let logInStatus = actions.logInStatus {
                    LogInStatusBadge(status: logInStatus)
                        .padding(.bottom, 24)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.smooth(duration: 0.3), value: actions.logInStatus)
    }
}

/// A Mac's context menu, in the list and grid, and in the Mac's sidebar.
struct DeviceMenu: View {
    let device: SavedDevice
    let actions: DeviceActions
    private let transfers = FileTransferCenter.shared

    var body: some View {
        Section {
            #if os(iOS)
            if device.platform == .macOS {
                Button { actions.inputOnlyDevice = device } label: {
                    Label("Trackpad & Keyboard", systemImage: "rectangle.and.hand.point.up.left")
                }
            }
            #endif
            Button { actions.sendFiles(to: device) } label: { Label("Send Files…", systemImage: StripItem.sendFile.symbol) }
            if transfers.files(for: device.id)?.hasTransfers == true {
                Button { actions.transfersDevice = device } label: { Label("Transfers…", systemImage: "arrow.up.arrow.down") }
            }
        }
        Button { actions.infoDevice = device } label: { Label(Self.infoTitle, systemImage: "info.circle") }
        Button { actions.editingDevice = device } label: { Label(Self.editTitle, systemImage: "pencil") }
        if ScreenSharingPassword.canLogIn(device) {
            Button { actions.requestLogIn(to: device) } label: { Label("Log In with Screen Sharing", systemImage: "key") }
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
            Button { actions.showTailscaleDevices = true } label: { Label("Add from Tailscale…", systemImage: "network") }
            Button { actions.showAddDevice = true } label: { Label("Add Manually…", systemImage: "keyboard") }
        } label: {
            Label("Add Computer", systemImage: "plus")
        }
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
    }
}

/// No computers saved yet: the three steps to the first one, with the two ways to add it. The
/// steps are the setup itself (Casement Host is a separate download), so they're spelled out
/// rather than left to a one-line description.
struct DeviceListEmptyState: View {
    let actions: DeviceActions
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 14) {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                        .frame(width: 76, height: 76)
                        .overlay {
                            Image(systemName: "desktopcomputer.and.macbook")
                                .font(.system(size: 34, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                        }
                        .accessibilityHidden(true)
                    Text("Add a Mac or PC")
                        .font(.title2.weight(.bold))
                        .accessibilityAddTraits(.isHeader)
                }

                VStack(alignment: .leading, spacing: 14) {
                    step(1) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Install Casement Host on the computer")
                            Link(destination: AppInfo.hostDownloadURL) {
                                Label("Get Casement Host", systemImage: "arrow.up.right")
                                    .labelStyle(.titleAndIcon)
                                    .font(.subheadline)
                            }
                        }
                    }
                    step(2) { Text("Add the computer here") }
                    step(3) { Text("Pair once with the code Casement Host shows") }
                }
                .frame(maxWidth: 340, alignment: .leading)

                // Side by side where there's room; stacked and full width on a phone.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { addButtons }
                    VStack(spacing: 10) { addButtons }
                }
                .controlSize(.large)
                .frame(maxWidth: 440)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 32)
            .frame(maxWidth: .infinity)
            .containerRelativeFrame(.vertical, alignment: .center) { length, _ in length }
        }
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityIdentifier("deviceList.empty")
    }

    /// The same width each, so neither button looks like an afterthought.
    @ViewBuilder private var addButtons: some View {
        // Titles never wrap: when the pair doesn't fit on a line, `ViewThatFits` stacks them.
        Button { actions.showTailscaleDevices = true } label: {
            Text("Add from Tailscale…").fixedSize().frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        Button { actions.showAddDevice = true } label: {
            Text("Add Manually…").fixedSize().frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
    }

    private func step(_ number: Int, @ViewBuilder _ text: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "\(number).circle.fill")
                .font(.title3)
                .foregroundStyle(.tint)
                .accessibilityLabel("Step \(number)")
            text()
                .fixedSize(horizontal: false, vertical: true) // wrap, never truncate
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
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
                Text("Tailscale isn’t connected")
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

struct DeviceRow: View {
    let device: SavedDevice
    var showsPicture = false
    var availability: HostAvailability? = .checking
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The last screen's thumbnail, 16:10 at the icon tile's height.
    static let pictureWidth: CGFloat = 64
    var body: some View {
        HStack(spacing: 14) {
            if showsPicture {
                LastScreenThumbnail(device: device, cornerRadius: 9, glyphSize: 19)
                    .frame(width: Self.pictureWidth)
            } else {
                DeviceIconTile(os: device.os, size: 44)
            }
            VStack(alignment: .leading, spacing: 3) {
                // One line each, except at accessibility sizes, where they wrap rather than truncate.
                Text(device.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                Text(device.host)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                if let availability { AvailabilityLabel(status: availability) }
            }
            Spacer(minLength: 12)
            if let last = device.lastConnected {
                Text(lastConnectedText(last))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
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
    let files: FileTransferController?
    let onOpen: () -> Void
    let onShowTransfers: () -> Void
    let onSendFiles: () -> Void
    /// Files dropped on the row go to this Mac's queue.
    let dropFiles: () -> FileTransferController
    @State private var isDropTargeted = false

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
                DeviceRow(device: device, showsPicture: showsPicture, availability: availability)
                    #if os(visionOS)
                    // The row's own insets, inside the button, so the gaze highlight fills the
                    // whole row rather than hugging its text (the list adds none; see below).
                    .padding(.horizontal, Self.rowInsets.leading)
                    .padding(.vertical, Self.rowInsets.top)
                    #endif
            }
            .rowButtonStyle(in: cellShape)
            .accessibilityAction(named: "Send Files") { onSendFiles() }
            if let files, files.hasActiveTransfers {
                DeviceTransferBadge(files: files, macName: device.name, onOpen: onShowTransfers)
                    // Under the name, past the icon (or picture) and its spacing.
                    .padding(.leading, (showsPicture ? DeviceRow.pictureWidth : 44) + 14 + Self.rowInsets.leading)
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

/// A Mac in the grid: the card opens the session; while files move with it a line at the
/// bottom shows them.
struct DeviceCard: View {
    let device: SavedDevice
    var showsPicture = false
    var availability: HostAvailability? = .checking
    var files: FileTransferController?
    var onOpen: () -> Void = {}
    var onShowTransfers: () -> Void = {}
    var onSendFiles: () -> Void = {}
    var dropFiles: (() -> FileTransferController)?
    @State private var isDropTargeted = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onOpen) {
                Group {
                    if showsPicture {
                        // The picture inset by the same margin all round, its corners concentric
                        // with the card's.
                        VStack(alignment: .leading, spacing: 12) {
                            LastScreenThumbnail(device: device, cornerRadius: 20 - Self.pictureInset, glyphSize: 34) { showsPicture in
                                LastScreenCardBadges(device: device, showsPicture: showsPicture)
                            }
                            .padding([.horizontal, .top], Self.pictureInset)
                            details
                                .padding(.horizontal, 16)
                                .padding(.bottom, 16)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(alignment: .top) {
                                DeviceIconTile(os: device.os, size: 48)
                                Spacer()
                                if let last = device.lastConnected {
                                    Text(lastConnectedText(last))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            details
                        }
                        .padding(16)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // The button reaches the card's edges, so all of it opens the Mac and, on
                // visionOS, the gaze highlight fills the card.
                .contentShape(.rect)
                .accessibilityElement(children: .combine)
                // The time over the picture goes with it; VoiceOver still hears it.
                .accessibilityValue(showsPicture ? device.lastConnected.map(lastConnectedText) ?? "" : "")
            }
            .rowButtonStyle(in: .rect(cornerRadius: 20, style: .continuous))
            .accessibilityAction(named: "Send Files") { onSendFiles() }
            if let files, files.hasActiveTransfers {
                DeviceTransferBadge(files: files, macName: device.name, onOpen: onShowTransfers)
                    .padding([.horizontal, .bottom], 16)
                    .padding(.top, -6) // 10 pt under the card's text
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .platformGlass(in: .rect(cornerRadius: 20))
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
        VStack(alignment: .leading, spacing: 3) {
            Text(device.name).font(.body.weight(.semibold)).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            Text(device.host).font(.subheadline).foregroundStyle(.secondary).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            if let availability { AvailabilityLabel(status: availability) }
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
                ProgressView().controlSize(.mini)
            } else {
                Circle().fill(status.tint).frame(width: 7, height: 7)
            }
            Text(status.label)
                .font(.footnote)
                .foregroundStyle(status.isWarning && prominence != .increased ? status.tint : .secondary)
        }
        .padding(.top, 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Host status: \(status.label)")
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

/// Progress of "Log In with Screen Sharing" from the device list.
enum LogInStatus: Equatable {
    case typing(String), sent(String), failed(String)

    var isTyping: Bool {
        if case .typing = self { true } else { false }
    }
}

struct LogInStatusBadge: View {
    let status: LogInStatus

    var body: some View {
        HStack(spacing: 10) {
            switch status {
            case .typing(let name):
                ProgressView().controlSize(.small)
                Text("Logging in to \(name)…")
            case .sent(let name):
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text("Password sent to \(name). Connect once it finishes logging in.")
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(message)
            }
        }
        .font(.callout)
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .platformGlass(in: .rect(cornerRadius: 22))
        .frame(maxWidth: 560)
        .padding(.horizontal)
        .accessibilityElement(children: .combine)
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
