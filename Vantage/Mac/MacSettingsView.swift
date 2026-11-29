#if os(macOS)
import SwiftUI

/// Vantage › Settings… (⌘,): the same settings as the iPad's, as tabs. Settings is a scene of
/// its own, so it gets the store, the lock, and Tailscale state from `macWindowRoot` rather than
/// from the device list (`ConnectionSettings` reads Tailscale from the environment).
struct MacSettingsView: View {
    @AppStorage("vantage.mac.settingsTab") private var tab = Tab.general

    enum Tab: String {
        case general, controls, dictation, connection, security
    }

    var body: some View {
        MacSettingsTabs(tab: $tab)
            .frame(width: 560)
            .macWindowRoot()
            .accessibilityIdentifier("settings")
    }
}

/// The same pages in a sheet over the device list, from its gear button: Settings without
/// leaving the window. ⌘, still opens the Settings window, which works from any window.
///
/// A segmented control picks the page rather than a `TabView`: outside a Settings scene a Mac
/// `TabView` puts its tabs in the window's toolbar, and a sheet has none.
struct MacSettingsSheet: View {
    @AppStorage("vantage.mac.settingsTab") private var tab = MacSettingsView.Tab.general
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Picker("Settings", selection: $tab) {
                Text("General").tag(MacSettingsView.Tab.general)
                Text("Controls").tag(MacSettingsView.Tab.controls)
                Text("Dictation").tag(MacSettingsView.Tab.dictation)
                Text("Connection").tag(MacSettingsView.Tab.connection)
                Text("Privacy & Security").tag(MacSettingsView.Tab.security)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 6)
            .accessibilityIdentifier("settings.sheet.tabs")

            Group {
                switch tab {
                case .general: MacSettingsPage(content: MacGeneralSettings())
                case .controls: MacSettingsPage(content: ControlSettings())
                case .dictation: MacSettingsPage(content: DictationSettings())
                case .connection: MacSettingsPage(content: ConnectionSettings())
                case .security: MacSettingsPage(content: SecuritySettings())
                }
            }
            .id(tab) // each page measures its own height

            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("settings.done")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 580)
        .onExitCommand { dismiss() }
        .accessibilityIdentifier("settings.sheet")
    }
}

private struct MacSettingsTabs: View {
    @Binding var tab: MacSettingsView.Tab

    var body: some View {
        TabView(selection: $tab) {
            SwiftUI.Tab("General", systemImage: "gearshape", value: MacSettingsView.Tab.general) {
                page { MacGeneralSettings() }
            }
            SwiftUI.Tab("Controls", systemImage: "keyboard", value: MacSettingsView.Tab.controls) {
                page { ControlSettings() }
            }
            SwiftUI.Tab("Dictation", systemImage: "mic", value: MacSettingsView.Tab.dictation) {
                page { DictationSettings() }
            }
            SwiftUI.Tab("Connection", systemImage: "network", value: MacSettingsView.Tab.connection) {
                page { ConnectionSettings() }
            }
            SwiftUI.Tab("Privacy & Security", systemImage: "hand.raised", value: MacSettingsView.Tab.security) {
                page { SecuritySettings() }
            }
        }
    }

    /// Each tab can drill in (Customize Controls, the Tailscale account), so each has a stack.
    private func page<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        MacSettingsPage(content: content())
    }
}

/// One tab, sized to what it shows, like the Settings windows of Apple's own apps: a short tab
/// makes a short window rather than a tall one that's mostly empty, and a long one stops at
/// `maxHeight` and scrolls.
private struct MacSettingsPage<Content: View>: View {
    let content: Content
    @State private var contentHeight: CGFloat?

    private static var minHeight: CGFloat { 160 }
    private static var maxHeight: CGFloat { 620 }

    var body: some View {
        NavigationStack {
            content
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    // The toolbar's inset is outside this frame already; keep a margin under the
                    // last footer like System Settings.
                    geometry.contentSize.height + 20
                } action: { _, height in
                    contentHeight = height
                }
        }
        .formStyle(.grouped)
        .frame(height: contentHeight.map { min(max($0, Self.minHeight), Self.maxHeight) } ?? 420)
    }
}

/// Whether this Mac syncs with iCloud, and how Casement looks.
private struct MacGeneralSettings: View {
    @AppStorage("vantage.appearance") private var appearance = AppAppearance.automatic

    var body: some View {
        Form {
            Section {
                MacSyncHeader()
            }
            Section {
                Picker("Appearance", selection: $appearance) {
                    ForEach(AppAppearance.allCases) { choice in Text(choice.label).tag(choice) }
                }
                .pickerStyle(.segmented)
            } footer: {
                Text("Changes Casement's own windows, not the computer's.")
            }
        }
        .navigationTitle("General")
    }
}

/// The top of General: the app, and whether this Mac's computers sync with iCloud (the switch is
/// in Privacy & Security).
private struct MacSyncHeader: View {
    @Environment(DeviceStore.self) private var store

    var body: some View {
        HStack(spacing: 14) {
            CasementIconImage(size: 52)
            VStack(alignment: .leading, spacing: 2) {
                Text("Casement").font(.title3.weight(.semibold))
                Text(SettingsHeaderRow.syncLine(store.cloud)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
#endif
