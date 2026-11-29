import Network
import SwiftUI
import VantageCore

/// Which Settings tab is up, so the menu can open Settings on one (Paired Devices → Devices).
@MainActor
@Observable
final class HostSettingsNavigation {
    static let shared = HostSettingsNavigation()
    var tab = HostSettingsNavigation.tag(for: HostOptions.shared.openSettingsTab ?? "general")

    /// A tab's tag from a name, including names tabs used to have (`--open-settings reboot`).
    static func tag(for name: String) -> String {
        switch name {
        case "reboot": "restart"
        default: name
        }
    }
}

struct HostSettingsView: View {
    let controller: HostController
    @Bindable private var navigation = HostSettingsNavigation.shared

    var body: some View {
        TabView(selection: $navigation.tab) {
            GeneralSettingsTab(controller: controller)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag("general")
            DevicesSettingsTab(controller: controller)
                .tabItem { Label("Devices", systemImage: "ipad.and.iphone") }
                .tag("devices")
            FilesSettingsTab()
                .tabItem { Label("Files", systemImage: "arrow.down.doc") }
                .tag("files")
            RestartSettingsTab(controller: controller)
                .tabItem { Label("Restart", systemImage: "restart.circle") }
                .tag("restart")
            DictationSettingsTab(parakeet: ParakeetModel.shared)
                .tabItem { Label("Dictation", systemImage: "waveform") }
                .tag("dictation")
            AgentsSettingsTab(agents: controller.agents)
                .tabItem { Label("Agents", systemImage: "cursorarrow.rays") }
                .tag("agents")
            HelpSettingsTab(controller: controller)
                .tabItem { Label("Help", systemImage: "questionmark.circle") }
                .tag("help")
        }
        .frame(width: 500, height: 570)
    }
}

// Every tab follows System Settings: a row says what it is (and at most one short line under
// it says what it does); anything longer goes in the section's footer; values and buttons sit
// on the trailing edge, and a button names what it will do in the current state.
//

/// What happens around a restart: the guard while a device is connected, Restart Safely, and
/// what this Mac can do before anyone logs in. Start at Login lives in General.
private struct RestartSettingsTab: View {
    @Bindable var controller: HostController
    @AppStorage(RestartGuard.defaultsKey) private var confirmRestart = true

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $confirmRestart) {
                    Text("Ask before restarting, shutting down, or logging out")
                    Text("Including restarts from Software Update")
                }
                if controller.canRestartSafely {
                    LabeledContent("Restart without stopping at FileVault") {
                        Button("Restart Safely…") { controller.restartSafely() }
                    }
                }
            } header: {
                Text("While a device is connected")
            } footer: {
                Footer(controller.canRestartSafely
                       ? "Casement Host asks first and can cancel the restart. Restart Safely unlocks FileVault by itself for one restart, so the Mac comes back at the login window; it's also offered when you restart while connected."
                       : "Casement Host asks first and can cancel the restart.")
            }
            Section {
                if let report = controller.readiness {
                    LabeledContent("FileVault") {
                        Text(report.fileVaultOn.map { $0 ? "On" : "Off" } ?? "Unknown").foregroundStyle(.secondary)
                    }
                    LabeledContent("Remote Login (SSH)") { serviceState(report.remoteLoginEnabled) }
                    LabeledContent {
                        serviceState(report.screenSharingEnabled)
                    } label: {
                        Text("Screen Sharing")
                        Text("Types your password at the lock screen")
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            } header: {
                HStack {
                    Text("Before login")
                    Spacer()
                    Button("Check Again") { controller.refreshReadiness() }
                        .controlSize(.small)
                }
            } footer: {
                Footer(beforeLoginFooter)
            }
        }
        .formStyle(.grouped)
    }

    private var beforeLoginFooter: String {
        let lockScreen = "macOS blocks apps from typing into the lock screen and password fields, so the key button on your iPad types your saved password through this Mac's own Screen Sharing instead."
        guard controller.readiness?.fileVaultOn == true else { return lockScreen }
        return "With FileVault on, an unexpected restart waits at the FileVault screen, where Tailscale isn't running. To recover from afar, keep Remote Login on and a Tailscale subnet router at home, then SSH to this Mac's home address to unlock it. " + lockScreen
    }

    /// On, or Off with a button to Sharing settings.
    @ViewBuilder private func serviceState(_ on: Bool) -> some View {
        if on {
            Label("On", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .labelStyle(.titleAndIcon)
        } else {
            HStack(spacing: 10) {
                Text("Off").foregroundStyle(.secondary)
                Button("Turn On…") { Self.openSharingSettings() }
            }
        }
    }

    private static func openSharingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

}

private struct GeneralSettingsTab: View {
    @Bindable var controller: HostController

    var body: some View {
        Form {
            Section {
                SettingsHeader(controller: controller)
            }
            Section {
                Toggle(isOn: Binding(get: { controller.loginItem.isEnabled }, set: { controller.loginItem.setEnabled($0) })) {
                    Text("Start at Login")
                    Text("Your devices reconnect after the Mac restarts")
                }
                if controller.loginItem.requiresApproval {
                    LabeledContent("Waiting for your approval") {
                        Button("Open Login Items…") { controller.loginItem.openLoginItemsSettings() }
                    }
                }
                Toggle(isOn: Binding(get: { controller.keepAwake.isOn }, set: { controller.keepAwake.isOn = $0 })) {
                    Text("Keep This Mac Awake")
                    Text("So your devices can reach it any time")
                }
            } footer: {
                Footer("With Keep This Mac Awake on, the display can still sleep, and closing the lid still puts the Mac to sleep unless it's on power with an external display.")
            }
            UpdatesSection(updater: HostUpdater.shared)
            Section("This Mac") {
                LabeledContent("Name on your tailnet") {
                    Text(controller.tailscaleSelfName.isEmpty ? "—" : controller.tailscaleSelfName)
                        .textSelection(.enabled)
                }
                LabeledContent("Tailscale admin console") {
                    Button("Open") { controller.openTailscaleAdmin() }
                }
                LabeledContent {
                    Text(controller.fingerprint)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                } label: {
                    Text("Identity")
                    Text("Paired devices check this key")
                }
            }
            Section {
                Toggle(isOn: $controller.localNetworkEnabled) {
                    Text("Local and VPN Connections")
                    Text("Paired devices on this network, a cable or your own VPN, encrypted by Casement")
                }
                if controller.localNetworkEnabled {
                    ThisMacsAddresses()
                }
            }
            Section {
                LabeledContent {
                    permissionState(controller.hasScreenPermission) { controller.requestScreenPermission() }
                } label: {
                    Text("Screen Recording")
                    Text("To show this Mac's screen")
                }
                LabeledContent {
                    permissionState(controller.hasInputPermission) { controller.requestInputPermission() }
                } label: {
                    Text("Accessibility")
                    Text("To click and type on this Mac")
                }
            } header: {
                Text("Permissions")
            } footer: {
                if controller.permissionStillMissingAfterAsking {
                    Footer(HostPermission.staleEntryHelp)
                }
            }
        }
        .formStyle(.grouped)
        .task {
            // Live while the tab is up, so Allowed appears as soon as macOS grants it.
            while !Task.isCancelled {
                controller.refreshPermissions()
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    /// Allowed, or a button that asks for it.
    @ViewBuilder private func permissionState(_ granted: Bool, request: @escaping () -> Void) -> some View {
        if granted {
            Label("Allowed", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .labelStyle(.titleAndIcon)
        } else {
            Button("Allow…", action: request)
        }
    }
}

private struct DevicesSettingsTab: View {
    @Bindable var controller: HostController
    @State private var removing: TrustStore.TrustedClient?
    @State private var renaming: TrustStore.TrustedClient?
    @State private var newName = ""

    var body: some View {
        Form {
            if controller.pairingLockout != .open {
                Section {
                    LabeledContent {
                        Button("Allow Pairing Again") { controller.allowPairingAgain() }
                    } label: {
                        switch controller.pairingLockout {
                        case .paused(let until):
                            Text("Pairing paused")
                            Text("Opens again at \(Text(until, style: .time))")
                        default:
                            Text("Pairing locked")
                            Text("After too many wrong codes")
                        }
                    }
                } footer: {
                    Footer("Three wrong pairing codes in a row pause pairing for five minutes; ten with no pairing in between lock it until you allow it again. Paired devices connect as usual.")
                }
            }
            if controller.accountPairing.isAvailable {
                Section {
                    Toggle(isOn: Binding(get: { controller.accountPairing.isOn },
                                         set: { controller.accountPairing.set($0, name: controller.computerName) })) {
                        Text("Pair My Devices Automatically")
                        Text("Your iPhone, iPad, Mac and Vision Pro signed in to this Mac's Apple Account, with iCloud Keychain on")
                    }
                    .accessibilityIdentifier("settings.accountPairing")
                }
            }
            Section {
                if controller.trustedClients.isEmpty {
                    ContentUnavailableView("No Paired Devices", systemImage: "ipad.and.iphone",
                                           description: Text("Choose Pair a Device in the menu bar and enter the code in Casement."))
                } else {
                    let connected = Set(controller.connectedDevices.map(\.fingerprint))
                    ForEach(controller.trustedClients.sorted { $0.addedAt > $1.addedAt }) { client in
                        PairedDeviceSettingsRow(client: client, isConnected: connected.contains(client.id),
                                                onRename: { newName = client.name; renaming = client },
                                                onRemove: { removing = client })
                    }
                }
            } header: {
                Text("Paired devices")
            } footer: {
                Footer("A removed device is disconnected and needs a new pairing code to connect again.")
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Remove \(removing?.name ?? "this device")?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { client in
            Button("Remove", role: .destructive) { controller.revoke(client.fingerprint) }
        } message: { _ in
            Text("It's disconnected now and needs a new pairing code to connect again.")
        }
        .alert("Rename \(renaming?.name ?? "Device")", isPresented: Binding(
            get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { client in
            TextField("Name", text: $newName)
            Button("Rename") { controller.rename(client.fingerprint, to: newName) }
                .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// One paired device in Settings › Devices: what it is, when it paired and last connected and
/// how; details (its key among them) behind the info button; Remove asks first.
private struct PairedDeviceSettingsRow: View {
    let client: TrustStore.TrustedClient
    let isConnected: Bool
    let onRename: () -> Void
    let onRemove: () -> Void
    @State private var showingDetails = false

    var body: some View {
        LabeledContent {
            HStack(spacing: 10) {
                if isConnected { ConnectedBadge() }
                Button { showingDetails = true } label: {
                    Image(systemName: "info.circle")
                }
                .buttonStyle(.borderless)
                .help("Details and key")
                .accessibilityLabel("Details for \(client.name)")
                .popover(isPresented: $showingDetails, arrowEdge: .trailing) {
                    PairedDeviceDetails(client: client, onRename: { showingDetails = false; onRename() })
                }
                Button("Remove…", action: onRemove)
            }
        } label: {
            Label {
                Text(client.name)
                Text(PairedDeviceText.summary(client))
            } icon: {
                // One width for every glyph, so the names line up.
                Image(systemName: client.symbol)
                    .frame(width: 22)
            }
        }
        .contextMenu {
            Button("Rename…", action: onRename)
            Button("Remove…", role: .destructive, action: onRemove)
        }
    }
}

/// The info popover: when the device paired and last connected, how, and its key.
private struct PairedDeviceDetails: View {
    let client: TrustStore.TrustedClient
    let onRename: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: client.symbol)
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .frame(width: 30)
                    .accessibilityHidden(true)
                Text(client.name)
                    .font(.headline)
                Spacer(minLength: 12)
                Button("Rename…", action: onRename)
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow(alignment: .firstTextBaseline) {
                    Text("Paired").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(client.addedAt.formatted(date: .abbreviated, time: .shortened))
                        if let method = PairedDeviceText.method(client) { Text(method) }
                    }
                }
                GridRow {
                    Text("Last connected").foregroundStyle(.secondary)
                    Text(client.lastConnectedAt?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "Not since this was recorded"))
                }
                if let route = PairedDeviceText.route(client) {
                    GridRow {
                        Text("Connects over").foregroundStyle(.secondary)
                        Text(route)
                    }
                }
                GridRow(alignment: .firstTextBaseline) {
                    Text("Key").foregroundStyle(.secondary)
                    Text(client.fingerprint)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.callout)
        }
        .padding(16)
        .frame(width: 340)
    }
}

/// How Settings › Devices words a paired device.
enum PairedDeviceText {
    /// "Paired Nov 3 · Tailscale, 2 hr. ago": when it paired, then how and when it last connected.
    static func summary(_ client: TrustStore.TrustedClient) -> String {
        let date = client.addedAt.formatted(.dateTime.month(.abbreviated).day())
        let paired = switch client.pairedBy {
        case .appleAccount?: String(localized: "Paired \(date) through your Apple Account")
        case .link?: String(localized: "Paired \(date) with a pairing link")
        case .code?: String(localized: "Paired \(date) with a code")
        case nil: String(localized: "Paired \(date)")
        }
        guard let last = client.lastConnectedAt else { return paired }
        // Under a minute reads "now" (a connection recorded a moment after this draws would say "in 0 sec.").
        let when = Date.now.timeIntervalSince(last) < 60 ? String(localized: "now")
            : last.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
        if let route = route(client) { return String(localized: "\(paired) · \(route), \(when)") }
        return String(localized: "\(paired) · Connected \(when)")
    }

    /// How it paired, for the details; nil for pairings from before this was kept.
    static func method(_ client: TrustStore.TrustedClient) -> String? {
        switch client.pairedBy {
        case .appleAccount?: String(localized: "Through your Apple Account")
        case .link?: String(localized: "With a pairing link")
        case .code?: String(localized: "With a code")
        case nil: nil
        }
    }

    static func route(_ client: TrustStore.TrustedClient) -> String? {
        switch client.lastRoute {
        case "tailnet": String(localized: "Tailscale")
        case "localNetwork": String(localized: "Local or VPN")
        case "loopback": String(localized: "This Mac")
        default: nil
        }
    }
}

/// Settings › General, under Local and VPN Connections: the addresses a device can save as this
/// Mac's private address, each with Copy. Read when shown and when the network changes.
private struct ThisMacsAddresses: View {
    @State private var addresses: [LocalAddresses.Entry] = []
    @State private var copied: String?

    var body: some View {
        LabeledContent("This Mac's Addresses") {
            if addresses.isEmpty { Text("None") }
        }
        .task {
            for await _ in NWPathMonitor() {
                addresses = await LocalAddresses.current()
            }
        }
        ForEach(addresses) { entry in
            LabeledContent(entry.kind) {
                HStack(spacing: 8) {
                    Text(entry.address)
                        .monospacedDigit()
                        .textSelection(.enabled)
                    Button(copied == entry.address ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(entry.address, forType: .string)
                        copied = entry.address
                    }
                    .accessibilityLabel(copied == entry.address ? "Copied" : "Copy \(entry.address)")
                }
            }
        }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = nil
        }
    }
}

/// The top of Settings › General: the app, its version, and where it stands, in the words the
/// menu's hero uses.
private struct SettingsHeader: View {
    let controller: HostController

    var body: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 52, height: 52)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Casement Host")
                        .font(.title3.weight(.semibold))
                    Text(HostUpdater.currentVersion)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                HostStatusSummary(controller: controller).line
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// A section footer in Settings: caption, secondary, wrapping.
struct Footer: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
