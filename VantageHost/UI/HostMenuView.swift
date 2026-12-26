import CoreImage.CIFilterBuiltins
import IOKit.ps
import SwiftUI
import VantageCore

/// The menu-bar popover, in System Settings' language (see `HostMenuComponents`): a hero with
/// this Mac (and whoever is connected to it), its name and one line of status; anything that
/// needs fixing; grouped Devices (Paired Devices opens in place) and Files sections; and glass
/// Settings and More (Restart Safely, Quit) buttons at the foot. Pair a Device is a big glass
/// button until something has paired, then the last row of Devices; either opens into the pairing
/// panel (this Mac's tailnet name and the code) in its place. Controls are glass; the sections
/// they sit beside are not.
struct HostMenuView: View {
    @Bindable var controller: HostController
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var moreAnchor = MenuAnchor()
    @AppStorage("menu.showsPairedDevices") private var showsPairedDevices = false

    var body: some View {
        VStack(spacing: 14) {
            hero
            if isFirstPairing { pairing }
            notices
            devicesSection
            if !isFirstPairing, controller.pairingCode != nil { pairing }
            HostFilesSection(controller: controller)
            HostAgentsSection(agents: controller.agents) { open(settingsTab: "agents") }
            UpdateMenuSection(updater: HostUpdater.shared)
            footer
        }
        .padding(.horizontal, 14)
        .padding(.top, 18)
        .padding(.bottom, 10)
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true) // rows whose subtitle wraps grow instead of clipping
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: controller.pairingCode)
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: controller.recentlyPaired)
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: controller.connectedDevices.map(\.id))
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: showsPairedDevices)
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: controller.trustedClients.map(\.id))
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: controller.pairingLockout)
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: controller.agents.snapshot.approvals.map(\.id))
        .task {
            controller.refreshTailscale()
            while !Task.isCancelled {
                controller.refreshPermissions()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        // Live numbers for connected devices, only while the menu is open.
        .task { await controller.followSessionStats() }
    }

    // MARK: Hero

    private var summary: HostStatusSummary { HostStatusSummary(controller: controller) }
    private var statusTint: Color { summary.tint }

    private var hero: some View {
        VStack(spacing: 8) {
            heroPicture
                .frame(height: 64)
            VStack(spacing: 3) {
                Text(controller.computerName)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                summary.line
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: .infinity)
    }

    /// This Mac on a soft glow of the status colour; while someone's connected, their device sits
    /// beside it with dots running between them.
    private var heroPicture: some View {
        HStack(spacing: 12) {
            if let device = controller.connectedDevices.last {
                Image(systemName: device.symbol)
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(Color.accentColor)
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
                ConnectionDots()
                    .transition(.opacity)
            }
            Image(systemName: Self.thisMacSymbol)
                .font(.system(size: 50, weight: .thin))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.primary)
                .background {
                    Circle()
                        .fill(RadialGradient(colors: [statusTint.opacity(0.35), .clear], center: .center, startRadius: 2, endRadius: 46))
                        .frame(width: 110, height: 110)
                }
        }
        .accessibilityHidden(true)
    }

    /// A laptop when this Mac has a battery, else a desktop.
    private static let thisMacSymbol: String = {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef]
        let hasBattery = sources.contains { source in
            let description = IOPSGetPowerSourceDescription(info, source).takeUnretainedValue() as? [String: Any]
            return description?[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
        }
        return hasBattery ? "laptopcomputer" : "desktopcomputer"
    }()

    // MARK: Pairing

    /// Nothing has paired yet, so pairing is the one thing to do: a big button under the hero.
    /// After that it's the last row of Devices.
    private var isFirstPairing: Bool { controller.trustedClients.isEmpty }

    @ViewBuilder
    private var pairing: some View {
        if let code = controller.pairingCode {
            PairingCodePanel(code: code, address: controller.tailscaleSelfName, expiresAt: controller.pairingCodeExpiresAt,
                             link: controller.pairingLink?.url,
                             onNewCode: { controller.generatePairingCode() },
                             onDone: { controller.cancelPairingCode() })
                .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
        } else {
            // The iPad's pairing prompt and the Windows host call this Show Pairing Code.
            // Glass, not a tinted bar: pairing is occasional, so it shouldn't outshout the status.
            VStack(spacing: 6) {
                Button { controller.generatePairingCode() } label: {
                    Label {
                        Text("Pair a Device")
                    } icon: {
                        Image(systemName: "plus.circle.fill")
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(Color.accentColor)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
                .controlSize(.large)
                .disabled(controller.pairingLockout != .open)
                .help("Show Pairing Code: a one-time code to enter in Casement on a new device")
                .accessibilityHint("Shows a one-time code to enter in Casement")
                if let blocked = pairingBlockedLine {
                    blocked
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// When Pair a Device can be used again, while wrong codes have paused or locked pairing.
    private var pairingBlockedLine: Text? {
        switch controller.pairingLockout {
        case .open: nil
        case .paused(let until): Text("Available again at \(Text(until, style: .time))")
        case .locked: Text("Locked after too many wrong codes")
        }
    }

    // MARK: Notices

    @ViewBuilder
    private var notices: some View {
        let needsScreen = !controller.hasScreenPermission, needsInput = !controller.hasInputPermission
        let failed: String? = if case .error(let message) = controller.status { message } else { nil }
        let pairingBlocked = controller.pairingLockout != .open
        if failed != nil || !controller.tailscaleRunning || needsScreen || needsInput || pairingBlocked || controller.canRestoreDisplay {
            GroupedSection(title: "Needs Attention") {
                if let failed {
                    SettingsRow("Can't accept connections", subtitle: failed, symbol: "exclamationmark.triangle.fill", color: .red)
                }
                if controller.canRestoreDisplay {
                    Button { controller.restoreDisplay() } label: {
                        SettingsRow("Virtual display is still active", subtitle: "No device is connected.",
                                    symbol: "display.trianglebadge.exclamationmark", color: .orange) { RowAction("Restore Display") }
                    }
                    .help("Remove Casement's virtual display and switch back to this Mac's screen.")
                }
                switch controller.pairingLockout {
                case .open:
                    EmptyView()
                case .paused(let until):
                    Button { controller.allowPairingAgain() } label: {
                        SettingsRow("Pairing paused", subtitle: "Opens again at \(until.formatted(date: .omitted, time: .shortened)).",
                                    symbol: "hand.raised.fill", color: .orange) { RowAction("Allow") }
                    }
                    .help("Three wrong codes paused pairing. Allow Pairing Again now; paired devices connect as usual.")
                case .locked:
                    Button { controller.allowPairingAgain() } label: {
                        SettingsRow("Pairing locked", subtitle: "Too many wrong codes.",
                                    symbol: "lock.fill", color: .red) { RowAction("Allow") }
                    }
                    .help("Allow Pairing Again: show codes and pair devices again. Paired devices connect as usual.")
                }
                if !controller.tailscaleRunning {
                    Button { controller.openTailscale() } label: {
                        SettingsRow("Tailscale isn't running", subtitle: "Devices connect through it.",
                                    symbol: "network.slash", color: .orange) { RowAction("Open") }
                    }
                }
                if needsScreen {
                    Button { controller.requestScreenPermission() } label: {
                        SettingsRow("Allow Screen Recording",
                                    subtitle: controller.askedForScreenPermission ? HostPermission.staleEntryHelpShort : "To show this Mac's screen.",
                                    symbol: "rectangle.dashed.badge.record", color: .orange) { RowAction("Allow") }
                    }
                }
                if needsInput {
                    Button { controller.requestInputPermission() } label: {
                        SettingsRow("Allow Accessibility",
                                    subtitle: controller.askedForInputPermission ? HostPermission.staleEntryHelpShort : "To click and type on this Mac.",
                                    symbol: "accessibility", color: .orange) { RowAction("Allow") }
                    }
                }
            }
            .buttonStyle(.settingsRow)
        }
    }

    // MARK: Devices

    private var devicesSection: some View {
        GroupedSection(title: "Devices") {
            if let name = controller.recentlyPaired {
                SettingsRow("Paired with \(name)", subtitle: "It can connect any time now.", symbol: "checkmark", color: .green)
                    .accessibilityElement(children: .combine)
            }
            ForEach(controller.connectedDevices) { device in
                let stats = controller.sessionStats[device.id]
                let channel = HostFilesSection.sendTargets(controller).first { $0.clientKey == device.fingerprint }
                ConnectedDeviceRow(device: device, stats: stats, sampled: controller.sessionStatsSampled,
                                   onSendFile: channel.map { channel in { controller.chooseFilesToSend(to: channel) } },
                                   onDisconnect: { controller.disconnect(device) })
                LiveSessionDetails(route: device.route, stats: stats)
            }
            Button { GuestSharing.shared.show(controller) } label: {
                SettingsRow(GuestSharing.shared.sharing ? "Manage Shared Window…" : "Share a Window…",
                            symbol: "macwindow", color: .blue)
            }
            .accessibilityIdentifier("host.shareWindow")
            if GuestSharing.shared.sharing {
                Button { GuestSharing.shared.close() } label: {
                    SettingsRow("Stop Sharing", symbol: "stop.circle.fill", color: .red)
                }
            }
            let clients = controller.trustedClients
            Button { showsPairedDevices.toggle() } label: {
                SettingsRow("Paired Devices", symbol: "ipad.and.iphone", color: .gray) {
                    HStack(spacing: 8) {
                        Text(clients.isEmpty ? "None" : "\(clients.count)")
                            .monospacedDigit()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(showsPairedDevices && !clients.isEmpty ? 90 : 0))
                    }
                }
            }
            .disabled(clients.isEmpty)
            .help(showsPairedDevices ? "Hide the devices that can connect" : "Show the devices that can connect")
            .accessibilityValue(clients.isEmpty ? "None" : "\(clients.count), \(showsPairedDevices ? "expanded" : "collapsed")")
            if showsPairedDevices {
                // Connected first, then newest first; a long list ends in Settings, not off screen.
                let connected = Set(controller.connectedDevices.map(\.fingerprint))
                let sorted = clients.sorted { (connected.contains($0.id) ? 1 : 0, $0.addedAt) > (connected.contains($1.id) ? 1 : 0, $1.addedAt) }
                ForEach(sorted.prefix(Self.pairedDevicesShown)) { client in
                    PairedDeviceRow(client: client, isConnected: connected.contains(client.id)) {
                        controller.revoke(client.fingerprint)
                    }
                    .transition(.opacity)
                }
                if sorted.count > Self.pairedDevicesShown {
                    Button { open(settingsTab: "devices") } label: {
                        HStack {
                            Text("Show All \(sorted.count) in Settings…")
                                .foregroundStyle(Color.accentColor)
                            Spacer()
                        }
                        .padding(.leading, 10 + MenuMetrics.iconSize + 10)
                        .padding(.trailing, 10)
                        .frame(minHeight: MenuMetrics.rowHeight)
                        .contentShape(.rect)
                    }
                    .transition(.opacity)
                }
            }
            if !isFirstPairing, controller.pairingCode == nil {
                // The iPad's pairing prompt and the Windows host call this Show Pairing Code.
                Button { controller.generatePairingCode() } label: {
                    SettingsRow("Pair a Device", symbol: "plus", color: .blue) {
                        switch controller.pairingLockout {
                        case .open: EmptyView()
                        case .paused(let until): Text("Until \(Text(until, style: .time))")
                        case .locked: Text("Locked")
                        }
                    }
                }
                .disabled(controller.pairingLockout != .open)
                .help("Show Pairing Code: a one-time code to enter in Casement on a new device")
                .accessibilityHint("Shows a one-time code to enter in Casement")
            }
        }
        .buttonStyle(.settingsRow)
    }

    /// How many paired devices the opened row lists before handing over to Settings.
    private static let pairedDevicesShown = 5

    // MARK: Footer

    /// The version on the left; round glass Settings and More buttons on the right, like the
    /// system's own menu bar extras.
    private var footer: some View {
        HStack(spacing: 8) {
            Text("Casement Host \(Self.version)")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.leading, 10)
            Spacer(minLength: 0)
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button { open(settingsTab: nil) } label: {
                        Image(systemName: "gearshape")
                            .frame(width: 18, height: 18)
                    }
                    .keyboardShortcut(",")
                    .help("Settings (⌘,)")
                    .accessibilityLabel("Settings")
                    // A SwiftUI Menu draws its own label and drops the glass, so this is a glass
                    // button that pops a native menu.
                    Button(action: showMoreMenu) {
                        Image(systemName: "ellipsis")
                            .frame(width: 18, height: 18)
                            .background(MenuAnchorView(anchor: moreAnchor))
                    }
                    .help("More")
                    .accessibilityLabel("More")
                }
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.large)
        }
        .background {
            // ⌘Q still quits while the popover is open, now that Quit lives in the More menu.
            Button("Quit", action: quit)
                .keyboardShortcut("q")
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }

    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""

    private func quit() {
        NSApplication.shared.terminate(nil)
    }

    /// Set Up Casement Host, Save a Report and Report a Problem, Restart Safely (when it can) and Quit, under the pointer.
    private func showMoreMenu() {
        let menu = NSMenu()
        menu.addItem(closureMenuItem("Set Up Casement Host…", symbol: "checklist") { HostSetup.shared.show(controller) })
        menu.addItem(.separator())
        menu.addItem(closureMenuItem("Save a Report…", symbol: "doc.text") { HostDiagnostics.saveReport(controller: controller) })
        menu.addItem(closureMenuItem("Report a Problem…", symbol: "exclamationmark.bubble") { HostDiagnostics.openIssue(controller: controller) })
        menu.addItem(.separator())
        if controller.canRestartSafely {
            menu.addItem(closureMenuItem("Restart Safely…", symbol: "restart") { controller.restartSafely() })
            menu.addItem(.separator())
        }
        let quitItem = closureMenuItem("Quit Casement Host", symbol: "power") { quit() }
        quitItem.keyEquivalent = "q"
        menu.addItem(quitItem)
        // Anchored to the button: a menu popped at a screen point from the menu bar's panel
        // could fail to show at all.
        if let view = moreAnchor.view {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY + 6 : -6), in: view)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    private func open(settingsTab tab: String?) {
        if let tab { HostSettingsNavigation.shared.tab = tab }
        // A menu bar app isn't active, so its Settings window would open behind everything.
        NSApp.activate()
        openSettings()
    }
}

/// The AppKit view under a SwiftUI button, so a native menu can pop up from it.
private final class MenuAnchor {
    weak var view: NSView?
}

private struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        anchor.view = view
    }
}

/// A menu item that runs a closure (the item holds its target, which `target` alone wouldn't).
private func closureMenuItem(_ title: String, symbol: String, handler: @escaping () -> Void) -> NSMenuItem {
    let target = MenuItemTarget(handler)
    let item = NSMenuItem(title: title, action: #selector(MenuItemTarget.run), keyEquivalent: "")
    item.target = target
    item.representedObject = target
    item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    return item
}

private final class MenuItemTarget: NSObject {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func run() { handler() }
}

/// A tailnet name in a capsule, with a copy button.
private struct AddressChip: View {
    let name: String

    var body: some View {
        HStack(spacing: 5) {
            Text(name)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            CopyButton(text: name)
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 3)
        .background(.quinary, in: .capsule)
        .help("This Mac's Tailscale name")
    }
}

/// Copies a string; the glyph turns into a checkmark for a moment.
private struct CopyButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.caption2)
                .frame(width: 16, height: 16)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.borderless)
        .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.tertiary))
        .help("Copy")
        .accessibilityLabel(copied ? "Copied" : "Copy Tailscale name")
    }
}

/// The code on show, in place of the Pair a Device button: the pairing link as a QR code to scan
/// with an iPhone or iPad (and Copy Link for a Mac or Vision Pro), which pairs anywhere, even
/// without Tailscale; then, for pairing over Tailscale, this Mac's tailnet name to add it by and six
/// big digits in two groups of three; how long they last, a new code, and Done (which withdraws
/// both, rather than leaving a live code nobody can see).
struct PairingCodePanel: View {
    let code: String
    /// This Mac's tailnet name; empty while Tailscale isn't running.
    let address: String
    let expiresAt: Date?
    /// The pairing link for the QR code and Copy Link; nil leaves just the code.
    var link: URL? = nil
    let onNewCode: () -> Void
    let onDone: () -> Void
    @State private var copiedLink = false

    var body: some View {
        VStack(spacing: 12) {
            if let link {
                VStack(spacing: 8) {
                    PairingQRCode(url: link)
                        .frame(width: 168, height: 168)
                    Text("Scan with the Camera on your iPhone or iPad.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(link.absoluteString, forType: .string)
                        copiedLink = true
                    } label: {
                        Label(copiedLink ? "Copied" : "Copy Link", systemImage: copiedLink ? "checkmark" : "link")
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(.glass)
                    .help("Copy the pairing link to paste in Casement on a Mac or Apple Vision Pro. Treat it like a key: it works once, for ten minutes.")
                    .task(id: copiedLink) {
                        guard copiedLink else { return }
                        try? await Task.sleep(for: .seconds(2))
                        copiedLink = false
                    }
                }
                Divider()
            }
            if !address.isEmpty {
                VStack(spacing: 6) {
                    Text(link == nil ? "In Casement on your device, add this Mac" : "Or, over Tailscale, add this Mac")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    AddressChip(name: address)
                    Text("or choose it from your Tailscale devices.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            Text(address.isEmpty ? "Enter this code in Casement on your device" : "Then enter this code")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack(spacing: 14) {
                digits(code.prefix(3))
                digits(code.dropFirst(3))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Pairing code")
            .accessibilityValue(code.map(String.init).joined(separator: " "))
            HStack(spacing: 10) {
                expiry
                Spacer(minLength: 4)
                Button("New Code", action: onNewCode)
                    .buttonStyle(.glass)
                    .help("Replace this code with a new one")
                Button("Done", action: onDone)
                    .buttonStyle(.glassProminent)
                    .help("Hide the code; it stops working")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .background(.quinary, in: .rect(cornerRadius: MenuMetrics.sectionRadius))
    }

    private func digits(_ group: Substring) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(group.enumerated()), id: \.offset) { _, digit in
                Text(String(digit))
                    .font(.system(size: 30, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .frame(width: 36, height: 48)
                    .background(.background.opacity(0.7), in: .rect(cornerRadius: 8, style: .continuous))
                    .shadow(color: .black.opacity(0.08), radius: 1, y: 1)
            }
        }
    }

    @ViewBuilder
    private var expiry: some View {
        Group {
            if let expiresAt, expiresAt > .now {
                Label {
                    Text(timerInterval: Date.now...expiresAt, countsDown: true)
                } icon: {
                    Image(systemName: "timer")
                }
            } else if expiresAt == nil {
                Text("Test code")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .help("The code works once, for ten minutes")
    }
}

/// The pairing link drawn as a QR code: crisp modules on white with a quiet zone, which every
/// camera reads whatever the menu's appearance.
struct PairingQRCode: View {
    let url: URL

    var body: some View {
        Group {
            if let image = Self.image(for: url) {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .padding(10)
                    .background(.white, in: .rect(cornerRadius: 12, style: .continuous))
            } else {
                Color.clear
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Pairing QR code")
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static var cached: (url: URL, image: CGImage)?

    static func image(for url: URL) -> CGImage? {
        if let cached, cached.url == url { return cached.image }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let rendered = context.createCGImage(output, from: output.extent) else { return nil }
        cached = (url, rendered)
        return rendered
    }
}
