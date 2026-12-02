import SwiftUI
import VantageCore

/// Lists the tailnet's devices from the Tailscale API so a Mac or PC can be added with one tap.
/// Macs and PCs are probed for a running Vantage Host; other platforms are shown but can't be added.
struct TailscaleDevicesSheet: View {
    @Environment(DeviceStore.self) private var store
    @Environment(TailscaleAccount.self) private var account
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var devices: [TailscaleDevice] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var probes: [String: HostAvailability] = [:]
    @State private var justAdded: Set<String> = []
    @State private var showsUnsupported = false

    var body: some View {
        stack {
            Group {
                if !isSignedIn {
                    TailscaleAccountScreen { _ in Task { await load() } }
                } else {
                    deviceList
                }
            }
            #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                #if !os(macOS) // the Mac's is in the sheet's header
                if isSignedIn {
                    ToolbarItem(placement: .primaryAction) { refreshButton }
                }
                #endif
            }
            .task { if isSignedIn { await load() } }
        }
        .offersHostDownloadThroughHandoff()
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 540, minHeight: 440, idealHeight: 560)
        #endif
    }

    private var isSignedIn: Bool { account.isSignedIn || ClientOptions.tailscaleFixture != nil }

    /// The sheet's title and navigation. Signing in pushes its steps, so until then the sheet is a
    /// navigation stack on the Mac too; the list of devices pushes nothing and has the Mac's own
    /// header (`SheetStack`), Refresh on its trailing edge.
    @ViewBuilder private func stack(@ViewBuilder _ content: () -> some View) -> some View {
        #if os(macOS)
        if isSignedIn {
            SheetStack("Add from Tailscale") {
                refreshButton.labelStyle(.iconOnly).help("Refresh")
            } content: {
                content()
            }
        } else {
            NavigationStack { content().navigationTitle("Add from Tailscale") }
        }
        #else
        NavigationStack { content().navigationTitle("Add from Tailscale") }
        #endif
    }

    @ViewBuilder private var refreshButton: some View {
        if isLoading {
            ProgressView()
                #if os(macOS)
                .controlSize(.small)
                .frame(width: 28, height: 28)
                #endif
                .accessibilityLabel("Refreshing")
        } else {
            Button { Task { await load() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
        }
    }

    @ViewBuilder private var deviceList: some View {
        if isLoading && devices.isEmpty {
            VStack(spacing: 18) {
                ComputerSearchAnimation()
                Text("Looking for computers…")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage, devices.isEmpty {
            ContentUnavailableView {
                Label("Couldn't Load Devices", systemImage: "exclamationmark.triangle")
            } description: {
                Text(errorMessage)
            } actions: {
                Button("Try Again") { Task { await load() } }.buttonStyle(.onCardProminent).prominentFill()
                Button("Sign Out") { account.signOut() }
            }
        } else {
            rows {
                if isChecking {
                    Section {
                        VStack(spacing: 12) {
                            ComputerSearchAnimation(accessibilityText: LocalizedStringKey(checkingText))
                            // The whole scan's state, once, rather than a line under every computer.
                            Text(checkingText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .listRowBackground(Color.clear)
                    }
                    .transition(.opacity)
                }
                if !addedJustNow.isEmpty {
                    Section {
                        ForEach(addedJustNow) { device in nextStepRow(device) }
                    } header: {
                        Text("Next Step")
                    }
                }
                if macs.isEmpty {
                    Section {
                        Text("No Macs or PCs on your Tailscale network yet.").foregroundStyle(.secondary)
                    } header: {
                        Text("Macs and PCs")
                    }
                } else {
                    Section {
                        ForEach(macs) { device in macRow(device) }
                    } header: {
                        Text("Macs and PCs")
                    } footer: {
                        GetHostLink()
                    }
                }
                if !unsupported.isEmpty {
                    // A row that opens the rest below it in the same section, rather than a
                    // disclosure group: a Mac list indents a group's label past its triangle and
                    // its rows past that, so neither lined up with the computers above.
                    Section {
                        unsupportedToggle
                        if showsUnsupported {
                            ForEach(unsupported) { device in unsupportedRow(device) }
                        }
                    }
                }
            }
            .refreshable { await load() }
            .animation(.smooth(duration: 0.35), value: isChecking)
            .animation(.smooth(duration: 0.3), value: showsUnsupported)
        }
    }

    /// A grouped form on the Mac, like Add Computer and Info; a list elsewhere.
    @ViewBuilder private func rows(@ViewBuilder _ content: () -> some View) -> some View {
        #if os(macOS)
        Form { content() }.formStyle(.grouped)
        #else
        List { content() }
        #endif
    }

    private var unsupportedToggle: some View {
        Button {
            showsUnsupported.toggle()
        } label: {
            HStack(spacing: 8) {
                Text(unsupported.count == 1 ? "1 device can't be controlled" : "\(unsupported.count) devices can't be controlled")
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(showsUnsupported ? 90 : 0))
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityValue(showsUnsupported ? Text("Expanded") : Text("Collapsed"))
        .accessibilityIdentifier("tailscale.unsupported")
    }

    private func macRow(_ device: TailscaleDevice) -> some View {
        let existing = isAlreadySaved(device)
        return HStack(spacing: 14) {
            DeviceIconTile(os: device.os, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(device.displayName).font(.body.weight(.semibold)).lineLimit(lineLimit)
                Text(device.magicDNSName).font(.subheadline).foregroundStyle(.secondary).lineLimit(lineLimit)
                probeLabel(for: device)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(device.displayName), \(probeText(probes[device.id] ?? .checking, device: device))")
            Spacer(minLength: 12)
            if existing || justAdded.contains(device.id) {
                Label("Added", systemImage: "checkmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .labelStyle(.titleAndIcon)
            } else {
                Button("Add") { add(device) }
                    #if os(macOS)
                    .buttonStyle(.bordered) // a glass button in every row of a sheet is a lot of glass
                    #else
                    .buttonStyle(.glassProminent)
                    .prominentFill()
                    #endif
                    .controlSize(.small)
                    .accessibilityLabel("Add \(device.displayName)")
            }
        }
        .padding(.vertical, 4)
    }

    /// Casement Host is being looked for on any computer listed.
    private var isChecking: Bool { macs.contains { probes[$0.id] == .checking } }

    /// Computers added in this sheet, in the order they're listed.
    private var addedJustNow: [TailscaleDevice] { macs.filter { justAdded.contains($0.id) } }

    /// What to do on a computer just added: pairing happens there, in Casement Host, and nothing
    /// in this app says so until the first connection asks for a code.
    private func nextStepRow(_ device: TailscaleDevice) -> some View {
        let host = HostNoun(device.platform == .windows ? .windows : .macOS)
        return HStack(alignment: .top, spacing: 14) {
            Image(systemName: "key.horizontal.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(Color.accentColor.gradient, in: .rect(cornerRadius: 9, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Pair with \(device.displayName)").font(.body.weight(.semibold))
                Text("On \(device.displayName), \(host.pairingInstruction) Then connect from here and type in the code.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("tailscale.nextStep")
    }

    private func unsupportedRow(_ device: TailscaleDevice) -> some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 10.5, style: .continuous)
                .fill(Color.secondary.opacity(0.12))
                .frame(width: 44, height: 44)
                .overlay { Image(systemName: device.platform.symbol).font(.system(size: 20, weight: .medium)).foregroundStyle(.secondary) }
            VStack(alignment: .leading, spacing: 3) {
                Text(device.displayName).font(.body.weight(.semibold)).lineLimit(lineLimit)
                Text(device.magicDNSName).font(.subheadline).foregroundStyle(.secondary).lineLimit(lineLimit)
                Text(unsupportedReason(device.platform)).font(.footnote).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .foregroundStyle(.secondary)
    }

    /// Names and addresses stay on one line, except at accessibility sizes, where they wrap.
    private var lineLimit: Int? { dynamicTypeSize.isAccessibilitySize ? nil : 1 }

    /// One short phrase in the dot's colour that never wraps; the long form is VoiceOver's.
    @ViewBuilder private func probeLabel(for device: TailscaleDevice) -> some View {
        let status = probes[device.id] ?? .checking
        HStack(spacing: 6) {
            Circle().fill(probeTint(status, device: device)).frame(width: 7, height: 7)
            Text(probeShortText(status, device: device))
                .foregroundStyle(probeTint(status, device: device) == .secondary ? AnyShapeStyle(.secondary) : AnyShapeStyle(probeTint(status, device: device)))
                .lineLimit(1)
        }
        .font(.footnote)
        .animation(.smooth(duration: 0.25), value: status)
    }

    private func probeShortText(_ status: HostAvailability, device: TailscaleDevice) -> String {
        switch status {
        case .checking: device.isRecentlySeen ? "Checking…" : "Seen \(lastSeenText(device))"
        case .ready, .online, .pairingRequired: isAlreadySaved(device) || justAdded.contains(device.id) ? "Ready" : "Ready to add"
        case .needsPermission: "Needs permission"
        case .incompatible: "Needs an update"
        case .identityChanged: "Identity changed"
        case .unavailable: device.isRecentlySeen ? "No Casement Host" : "Seen \(lastSeenText(device))"
        }
    }

    private func probeTint(_ status: HostAvailability, device: TailscaleDevice) -> Color {
        switch status {
        case .ready, .online, .pairingRequired: .green
        case .needsPermission, .incompatible: .orange
        case .identityChanged: .red
        case .checking, .unavailable: .secondary
        }
    }

    /// The long form, for VoiceOver.
    private func probeText(_ status: HostAvailability, device: TailscaleDevice) -> String {
        switch status {
        case .ready: "Ready"
        case .online: "Casement Host is running"
        case .pairingRequired: "Casement Host is running, pair to connect"
        case .needsPermission: device.platform == .windows ? "Casement Host needs permissions" : "Casement Host needs Mac permissions"
        case .incompatible: "Casement Host needs an update"
        case .identityChanged: "Casement Host's identity has changed"
        case .unavailable: device.isRecentlySeen ? "Casement Host isn't reachable" : "Last seen \(lastSeenText(device))"
        case .checking: device.isRecentlySeen ? "Checking for Casement Host" : "Last seen \(lastSeenText(device))"
        }
    }

    /// "Checking 3 computers…"
    private var checkingText: String {
        let count = macs.filter { probes[$0.id] == .checking }.count
        return count == 1 ? "Checking 1 computer…" : "Checking \(count) computers…"
    }

    private func unsupportedReason(_ platform: TailscaleDevice.Platform) -> String {
        switch platform {
        case .linux: "Linux isn't supported"
        case .iOS, .android: "Can't be controlled remotely"
        case .mac, .windows: ""
        case .other: "Not supported"
        }
    }

    private func lastSeenText(_ device: TailscaleDevice) -> String {
        guard let date = device.lastSeenDate else { return "a while ago" }
        return date.formatted(.relative(presentation: .named))
    }

    private var localAddresses: Set<String> { Set(VantageNetwork.localTailscaleAddresses()) }

    /// Macs and PCs, the ones ready to add first.
    private var macs: [TailscaleDevice] {
        let all = devices.filter { $0.platform.isSupported && $0.addresses.allSatisfy { !localAddresses.contains($0) } }
        let ready: Set<HostAvailability> = [.ready, .online, .pairingRequired]
        return all.filter { probes[$0.id].map(ready.contains) == true } + all.filter { probes[$0.id].map(ready.contains) != true }
    }

    private var unsupported: [TailscaleDevice] {
        devices.filter { !$0.platform.isSupported && $0.addresses.allSatisfy { !localAddresses.contains($0) } }
    }

    private func isAlreadySaved(_ device: TailscaleDevice) -> Bool {
        store.devices.contains { saved in
            saved.host.caseInsensitiveCompare(device.magicDNSName) == .orderedSame || device.addresses.contains(saved.host)
        }
    }

    private func add(_ device: TailscaleDevice) {
        let host = device.tailnetIPv4 ?? device.magicDNSName
        store.add(SavedDevice(name: device.displayName, host: host,
                              os: device.platform == .windows ? HostPlatform.windows.savedOS : HostPlatform.macOS.savedOS))
        withAnimation(.snappy) { _ = justAdded.insert(device.id) }
    }

    private func load() async {
        // Signing in on the Mac swaps the sheet's navigation stack for its header, which starts
        // the list's own load beside the one the sign-in asked for.
        guard !isLoading else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            devices = try await account.devices()
            #if DEBUG
            // `-VantageTailscaleJustAdded 1` (with the fixture): a Mac and a PC as if just added,
            // to screenshot the pairing step without tapping (AXe taps don't reach this app).
            if ProcessInfo.processInfo.arguments.contains("-VantageTailscaleJustAdded") { justAdded = ["1", "3"] }
            #endif
            await probeMacs()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Probes each Mac and PC for a running Vantage Host using the normal readiness check.
    private func probeMacs() async {
        let identity = (try? KeychainStore(service: "com.benjaminlevinson.vantage.client").loadOrCreateIdentity()) ?? DeviceIdentity()
        let targets = macs
        for device in targets { probes[device.id] = .checking }
        await withTaskGroup(of: (String, HostAvailability).self) { group in
            for device in targets {
                guard let host = device.tailnetIPv4 ?? Optional(device.magicDNSName) else { continue }
                let probe = SavedDevice(name: device.displayName, host: host)
                group.addTask { (device.id, await HostAvailabilityProbe.check(probe, identity: identity, timeout: .seconds(4))) }
            }
            for await (id, status) in group { probes[id] = status }
        }
    }
}
