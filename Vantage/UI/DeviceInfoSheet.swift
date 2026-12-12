import Network
import SwiftUI
import VantageCore
#if canImport(UIKit)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// A computer's menu → Info, the computer's own page: its last screen, name, what it is and live
/// status, round actions under them (Connect, Trackpad & Keyboard, Send Files, Check Connection,
/// each only where it applies), Check Connection's results in place, then the facts in groups.
/// Edit opens the usual Edit sheet over it.
/// Every fact is true of how Casement works (`docs/guide/connection.md`): nothing here is a
/// guess dressed up as a fact.
struct DeviceInfoSheet: View {
    let deviceID: UUID
    /// Where Connect, Trackpad & Keyboard, Send Files and Remove go; nil shows no actions.
    var actions: DeviceActions?
    /// Opened from the menu's Check Connection: the check starts at once.
    var startsCheck = false
    @Environment(DeviceStore.self) private var store
    @Environment(TailscaleReachability.self) private var reachability
    @Environment(\.dismiss) private var dismiss
    @State private var status: HostAvailability = .checking
    @State private var check = ConnectionCheck()
    @State private var editing: SavedDevice?
    @State private var copiedIdentity = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        SheetStack("Info") {
            Group {
                if let device = store.devices.first(where: { $0.id == deviceID }) {
                    content(device)
                } else {
                    ContentUnavailableView("Computer Removed", systemImage: "display.trianglebadge.exclamationmark")
                }
            }
            #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Edit") { editing = store.devices.first { $0.id == deviceID } }
                        .accessibilityIdentifier("info.edit")
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(item: $editing) { device in AddDeviceSheet(existing: device).appLockCurtain() }
            .task(id: store.devices.first { $0.id == deviceID }.map { "\($0.host):\($0.port) \($0.privateAddress ?? "") \($0.identityCheckKey)" }) { await refreshStatus() }
            .task {
                if startsCheck, let device = store.devices.first(where: { $0.id == deviceID }) { await runCheck(device) }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 500, minHeight: 560, idealHeight: 680)
        #endif
    }

    private func content(_ device: SavedDevice) -> some View {
        Form {
            Section {
                VStack(spacing: 14) {
                    LastScreenThumbnail(device: device, cornerRadius: 16, glyphSize: 52)
                        .frame(maxWidth: 380)
                        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                    VStack(spacing: 4) {
                        Text(device.name)
                            .font(.title2.weight(.bold))
                            .multilineTextAlignment(.center)
                        heroSubtitle(device)
                    }
                    .accessibilityElement(children: .combine)
                    if actions != nil {
                        actionRow(device)
                            .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }

            if actions == nil || !check.steps.isEmpty || check.tailscaleIsOff {
                checkSection(device)
            }

            Section("Connection") {
                LabeledContent(routeLabel, value: routeText(device))
                LabeledContent("Address", value: address(of: device))
                    .textSelection(.enabled)
                if let privateAddress = device.privateAddress, !privateAddress.isEmpty {
                    LabeledContent("Private Address", value: privateAddress)
                        .textSelection(.enabled)
                }
                LabeledContent("Encryption") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("End to End")
                        Text(usesLocalNetwork(device) ? "Casement's own, outside Tailscale" : "WireGuard, inside Tailscale")
                            .font(.footnote)
                    }
                }
            }
            Section("Pairing") {
                LabeledContent("Paired", value: pairedText(device))
                identityRow(device)
            }
            Section("This Computer") {
                if let model = device.model {
                    LabeledContent("Model", value: model)
                }
                LabeledContent("Platform", value: device.platform == .windows ? "Windows" : "macOS")
            }
            Section("On \(LocalDevice.thisCapitalized)") {
                LabeledContent("Synced", value: syncText)
                LabeledContent("Last Connected", value: device.lastConnected.map(lastConnectedText) ?? "Never")
            }
            if let actions {
                Section {
                    Button("Remove \(device.hostNoun.name)…", role: .destructive) {
                        actions.closeInfo { actions.deviceToDelete = device }
                    }
                    .accessibilityIdentifier("info.remove")
                }
            }
        }
        .macGroupedForm()
    }

    /// What the computer is and whether it's there, on one line ("PC · Available"). At
    /// accessibility sizes, or when one line can't hold both, they stack.
    @ViewBuilder private func heroSubtitle(_ device: SavedDevice) -> some View {
        let kind = Text(device.kindName)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        let stacked = VStack(spacing: 4) {
            kind
            AvailabilityLabel(status: status)
        }
        if dynamicTypeSize.isAccessibilitySize {
            stacked
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    kind.lineLimit(1)
                    Text("·")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    AvailabilityLabel(status: status)
                }
                stacked
            }
        }
    }

    // MARK: Actions

    /// Round buttons under the name, as on a device's page in Find My or Home: only the ones
    /// that apply to this computer on this device.
    @ViewBuilder private func actionRow(_ device: SavedDevice) -> some View {
        let items = actionItems(device)
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: 10) {
                ForEach(items) { item in
                    // Words only: beside a symbol they broke inside the word ("Track-pad", "Senc").
                    #if os(iOS)
                    if item.id == "sendFiles", let actions {
                        Menu {
                            sendFilesMenuItems(device, actions: actions)
                        } label: {
                            Text(item.title)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(.accentColor)
                        .accessibilityIdentifier(item.identifier)
                    } else {
                        accessibilityActionButton(item)
                    }
                    #else
                    accessibilityActionButton(item)
                    #endif
                }
            }
            .padding(.horizontal, 16)
        } else {
            HStack(alignment: .top, spacing: 8) {
                ForEach(items) { item in
                    #if os(iOS)
                    if item.id == "sendFiles", let actions {
                        Menu {
                            sendFilesMenuItems(device, actions: actions)
                        } label: {
                            RoundActionLabel(title: item.title, symbol: item.symbol, isProminent: item.isProminent, isBusy: item.isBusy)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(item.title)
                        .accessibilityIdentifier(item.identifier)
                    } else {
                        RoundActionButton(title: item.title, symbol: item.symbol, isProminent: item.isProminent,
                                          isBusy: item.isBusy, action: item.action)
                            .accessibilityIdentifier(item.identifier)
                    }
                    #else
                    RoundActionButton(title: item.title, symbol: item.symbol, isProminent: item.isProminent,
                                      isBusy: item.isBusy, action: item.action)
                        .accessibilityIdentifier(item.identifier)
                    #endif
                }
            }
            .frame(maxWidth: 420)
            .padding(.horizontal, 8)
        }
    }

    private func accessibilityActionButton(_ item: ActionItem) -> some View {
        Button(action: item.action) {
            Text(item.title)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(item.isProminent ? AnyPrimitiveButtonStyle(.borderedProminent) : AnyPrimitiveButtonStyle(.bordered))
        .tint(item.isProminent ? Color("ProminentFill") : .accentColor)
        .accessibilityIdentifier(item.identifier)
    }

    #if os(iOS)
    @ViewBuilder private func sendFilesMenuItems(_ device: SavedDevice, actions: DeviceActions) -> some View {
        Button {
            actions.closeInfo { actions.sendFiles(to: device) }
        } label: {
            Label("Choose Files…", systemImage: StripItem.sendFile.symbol)
        }
        Button {
            actions.closeInfo { actions.sendPhotos(to: device) }
        } label: {
            Label("Choose Photos…", systemImage: "photo.on.rectangle")
        }
    }
    #endif

    private struct ActionItem: Identifiable {
        let id: String
        let title: String
        let symbol: String
        var isProminent = false
        var isBusy = false
        let action: () -> Void
        var identifier: String { "info.action.\(id)" }
    }

    private func actionItems(_ device: SavedDevice) -> [ActionItem] {
        guard let actions else { return [] }
        var items: [ActionItem] = []
        #if !os(macOS) // the Mac connects from its sidebar and detail pane
        items.append(ActionItem(id: "connect", title: "Connect", symbol: "play.fill", isProminent: true) {
            actions.closeInfo { actions.connectDevice = device }
        })
        #endif
        if device.platform == .macOS {
            items.append(ActionItem(id: "window", title: "Open a Window", symbol: "macwindow") {
                actions.closeInfo { actions.openWindow(on: device) }
            })
        }
        #if os(iOS)
        if device.platform == .macOS {
            items.append(ActionItem(id: "trackpad", title: "Trackpad & Keyboard", symbol: "rectangle.and.hand.point.up.left") {
                actions.closeInfo { actions.inputOnlyDevice = device }
            })
        }
        #endif
        items.append(ActionItem(id: "sendFiles", title: "Send Files", symbol: StripItem.sendFile.symbol) {
            actions.closeInfo { actions.sendFiles(to: device) }
        })
        items.append(ActionItem(id: "check", title: "Check Connection", symbol: "stethoscope", isBusy: check.isRunning) {
            Task { await runCheck(device) }
        })
        return items
    }

    private func runCheck(_ device: SavedDevice) async {
        reachability.refresh()
        await check.run(device, tailscaleActive: reachability.isActive, otherVPNActive: reachability.otherVPNActive)
        await refreshStatus()
    }

    // MARK: Check Connection

    private func checkSection(_ device: SavedDevice) -> some View {
        Section {
            if check.tailscaleIsOff {
                HStack {
                    Label(check.otherVPNActive
                          ? "Tailscale isn't connected on \(LocalDevice.this) (another VPN is active)"
                          : "Tailscale isn't connected on \(LocalDevice.this)",
                          systemImage: "network.slash")
                    Spacer()
                    Button("Open") { TailscaleReachability.openTailscaleApp() }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Open Tailscale")
                }
            }
            ForEach(check.steps) { step in CheckStepRow(step: step) }
            Button {
                Task { await runCheck(device) }
            } label: {
                HStack {
                    Text(check.steps.isEmpty ? "Check Connection" : "Check Again")
                    if check.isRunning {
                        Spacer()
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .disabled(check.isRunning)
            .accessibilityIdentifier("info.checkConnection")
        } header: {
            if let network = check.network, !check.steps.isEmpty {
                Text("Checked on \(network)")
            }
        } footer: {
            if let summary = check.summary {
                Text(summary)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("info.checkSummary")
            }
        }
        .animation(.smooth(duration: 0.3), value: check.steps)
        .animation(.smooth(duration: 0.3), value: check.summary)
    }

    // MARK: Facts

    private func address(of device: SavedDevice) -> String {
        device.port == VantageProtocol.defaultPort ? device.host : "\(device.host):\(device.port)"
    }

    private var history: ConnectionHistory.Entry? { ConnectionHistory.entry(for: deviceID) }

    private var routeLabel: String { history == nil ? "Route" : "Last Route" }

    private func routeText(_ device: SavedDevice) -> String {
        guard let route = history?.route else { return "None Yet" }
        return ConnectionHistory.Route.testHostName(device.host) ?? route.name
    }

    /// The last connection went over the local network; otherwise the saved address, which is
    /// Tailscale unless it's itself a private address (then Casement seals it too).
    private func usesLocalNetwork(_ device: SavedDevice) -> Bool {
        if let local = history?.lastRouteWasLocal { return local }
        return VantageNetwork.isLocalNetworkAddress(NWEndpoint.Host(device.host))
    }

    private func pairedText(_ device: SavedDevice) -> String {
        if status == .pairingRequired { return "Not Yet" }
        // Nil: paired before this device kept how, so only when.
        let how: String? = switch history?.pairedBy {
        case .appleAccount?: "Through your Apple Account"
        case .link?: "With a pairing link"
        case .code?: "With a pairing code"
        case nil: nil
        }
        if let date = history?.pairedAt ?? history?.firstConnected {
            let day = date.formatted(date: .abbreviated, time: .omitted)
            return how.map { "\($0), \(day)" } ?? day
        }
        switch status {
        case .ready, .online, .needsPermission, .incompatible: return how ?? "Yes"
        case .checking: return "Checking…"
        default: return "Not Known Yet"
        }
    }

    private var syncText: String {
        store.cloud.isEnabled && store.cloud.deviceListAvailability == .available ? "With iCloud" : "\(LocalDevice.thisCapitalized) Only"
    }

    @ViewBuilder private func identityRow(_ device: SavedDevice) -> some View {
        if let key = device.hostPublicKey {
            let fingerprint = DeviceIdentity.fingerprint(of: key)
            LabeledContent("Identity") {
                HStack(spacing: 8) {
                    Text(fingerprint)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                    Button {
                        copy(fingerprint)
                        copiedIdentity = true
                    } label: {
                        Image(systemName: copiedIdentity ? "checkmark" : "doc.on.doc")
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(copiedIdentity ? "Copied" : "Copy Identity")
                    .help("Copy Identity")
                }
            }
            .task(id: copiedIdentity) {
                guard copiedIdentity else { return }
                try? await Task.sleep(for: .seconds(2))
                copiedIdentity = false
            }
        } else {
            LabeledContent("Identity", value: "Not Known Yet")
        }
    }

    private func copy(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    private func refreshStatus() async {
        guard let device = store.devices.first(where: { $0.id == deviceID }) else { return }
        let identity = ClientIdentity.current
        let result = await HostAvailabilityProbe.probe(device, identity: identity)
        guard !Task.isCancelled else { return }
        status = result.availability
        if let platform = result.platform { store.recordPlatform(platform, for: device.id) }
        if let model = result.model { store.recordModel(model, for: device.id) }
    }
}

/// One way of reaching the computer and how it went.
struct CheckStepRow: View {
    let step: ConnectionCheck.Step

    var body: some View {
        HStack(spacing: 12) {
            // Hidden: a checkmark symbol made VoiceOver call the row Selected; the value says how it went.
            icon.frame(width: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.title)
                if let detail = step.detail { Text(detail).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled) }
                if let note { Text(note).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            if let time {
                Text(time).font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(accessibilityResult)
    }

    @ViewBuilder private var icon: some View {
        switch step.outcome {
        case .checking: ProgressView().controlSize(.small)
        case .passed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .warning: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }

    private var note: String? {
        switch step.outcome {
        case .warning(let text, _), .failed(let text): text
        default: nil
        }
    }

    private var time: String? {
        switch step.outcome {
        case .passed(let duration?), .warning(_, let duration?):
            "\(max(1, Int((duration / .milliseconds(1)).rounded()))) ms"
        default: nil
        }
    }

    private var accessibilityResult: String {
        switch step.outcome {
        case .checking: "Checking"
        case .passed: "Reached" + (time.map { ", \($0)" } ?? "")
        case .warning(let text, _): text
        case .failed(let text): text
        }
    }
}
