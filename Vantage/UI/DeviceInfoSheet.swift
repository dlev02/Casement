import Network
import SwiftUI
import VantageCore
#if canImport(UIKit)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// A computer's menu → Info: what Casement knows about it, read-only, with its last screen, its
/// live status, a table of facts and Check Connection. Edit opens the usual Edit sheet over it.
/// Every fact is true of how Casement works (`docs/guide/connection.md`): nothing here is a
/// guess dressed up as a fact.
struct DeviceInfoSheet: View {
    let deviceID: UUID
    @Environment(DeviceStore.self) private var store
    @Environment(TailscaleReachability.self) private var reachability
    @Environment(\.dismiss) private var dismiss
    @State private var status: HostAvailability = .checking
    @State private var check = ConnectionCheck()
    @State private var editing: SavedDevice?
    @State private var copiedIdentity = false

    var body: some View {
        NavigationStack {
            Group {
                if let device = store.devices.first(where: { $0.id == deviceID }) {
                    content(device)
                } else {
                    ContentUnavailableView("Computer Removed", systemImage: "display.trianglebadge.exclamationmark")
                }
            }
            .navigationTitle("Info")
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
            .task(id: store.devices.first { $0.id == deviceID }.map { "\($0.host):\($0.port) \($0.privateAddress ?? "")" }) { await refreshStatus() }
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
                        AvailabilityLabel(status: status)
                    }
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .accessibilityElement(children: .combine)
            }

            Section {
                LabeledContent("Address", value: address(of: device))
                    .textSelection(.enabled)
                if let privateAddress = device.privateAddress, !privateAddress.isEmpty {
                    LabeledContent("Private Address", value: privateAddress)
                        .textSelection(.enabled)
                }
                LabeledContent(routeLabel, value: routeText(device))
                LabeledContent("Paired", value: pairedText(device))
                LabeledContent("Encryption") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("End to End")
                        Text(usesLocalNetwork(device) ? "Casement's own, outside Tailscale" : "WireGuard, inside Tailscale")
                            .font(.footnote)
                    }
                }
                identityRow(device)
                LabeledContent("Synced", value: syncText)
                LabeledContent("Platform", value: device.platform == .windows ? "Windows" : "macOS")
                LabeledContent("Last Connected", value: device.lastConnected.map(lastConnectedText) ?? "Never")
            }

            Section {
                if check.tailscaleIsOff {
                    HStack {
                        Label("Tailscale isn't connected on \(LocalDevice.this)", systemImage: "network.slash")
                        Spacer()
                        Button("Open") { TailscaleReachability.openTailscaleApp() }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Open Tailscale")
                    }
                }
                ForEach(check.steps) { step in CheckStepRow(step: step) }
                Button {
                    Task {
                        reachability.refresh()
                        await check.run(device, tailscaleActive: reachability.isActive)
                        await refreshStatus()
                    }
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
        .macGroupedForm()
    }

    // MARK: Facts

    private func address(of device: SavedDevice) -> String {
        device.port == VantageProtocol.defaultPort ? device.host : "\(device.host):\(device.port)"
    }

    private var history: ConnectionHistory.Entry? { ConnectionHistory.entry(for: deviceID) }

    private var routeLabel: String { history == nil ? "Route" : "Last Route" }

    private func routeText(_ device: SavedDevice) -> String {
        if let local = history?.lastRouteWasLocal { return local ? "Local or VPN" : "Tailscale" }
        return "None Yet"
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
        case .code?: "With a code"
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
        let identity = (try? KeychainStore(service: "com.benjaminlevinson.vantage.client").loadOrCreateIdentity()) ?? DeviceIdentity()
        let result = await HostAvailabilityProbe.probe(device, identity: identity)
        guard !Task.isCancelled else { return }
        status = result.availability
        if let platform = result.platform { store.recordPlatform(platform, for: device.id) }
    }
}

/// One way of reaching the computer and how it went.
private struct CheckStepRow: View {
    let step: ConnectionCheck.Step

    var body: some View {
        HStack(spacing: 12) {
            icon.frame(width: 22)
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
