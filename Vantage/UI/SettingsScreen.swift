import SwiftUI
import VantageCore

struct SettingsScreen: View {
    var body: some View {
        List {
            Section {
                #if !os(visionOS) // visionOS has no light or dark appearance; windows are always glass
                NavigationLink { AppearanceSettings() } label: { Label("Appearance", systemImage: "circle.lefthalf.filled") }
                #endif
                NavigationLink { ControlSettings() } label: { Label("Controls", systemImage: "keyboard") }
                #if os(iOS)
                NavigationLink { ExternalDisplaySettings() } label: { Label("External Display", systemImage: "display") }
                #endif
            }
            Section {
                NavigationLink { ConnectionSettings() } label: { Label("Connection", systemImage: "network") }
                NavigationLink { SecuritySettings() } label: { Label("Privacy & Security", systemImage: "lock") }
            }
            #if !os(macOS) // the Mac has Help › Casement Help and Casement › About Casement windows
            Section {
                SetUpComputerRow()
                NavigationLink { HelpScreen() } label: { Label("Help & FAQ", systemImage: "questionmark.circle") }
                NavigationLink { ReportProblemScreen() } label: { Label("Report a Problem", systemImage: "exclamationmark.bubble") }
                NavigationLink { AboutScreen() } label: {
                    HStack {
                        Label("About Casement", systemImage: "info.circle")
                        Spacer()
                        Text(AppInfo.versionString).foregroundStyle(.secondary)
                    }
                }
            }
            #endif
        }
        .navigationTitle("Settings")
    }
}

/// Settings › Help › Set Up a Computer: closes Settings and opens the setup steps over the list.
private struct SetUpComputerRow: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button {
            dismiss()
            // One sheet at a time: the steps open once Settings has gone.
            Task {
                try? await Task.sleep(for: .milliseconds(450))
                FirstRun.shared.showSetup()
            }
        } label: {
            Label {
                Text("Set Up a Computer")
            } icon: {
                Image(systemName: "checklist").foregroundStyle(Color.accentColor)
            }
        }
        .foregroundStyle(.primary) // a row like its neighbours, not a blue link
        .accessibilityIdentifier("settings.setUpComputer")
    }
}

enum AppInfo {
    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0" }
    static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—" }
    static var versionString: String { "\(version) (\(build))" }
    static let websiteURL = URL(string: "https://drewlevinson.me")!
    static let githubURL = URL(string: "https://github.com/dlev02/Casement")!
    static let privacyURL = URL(string: "https://github.com/dlev02/Casement/blob/main/PRIVACY.md")!
    static let supportURL = URL(string: "https://github.com/dlev02/Casement/issues")!
    /// Casement Host for Mac and Windows: downloads on the GitHub releases page.
    static let hostDownloadURL = URL(string: "https://github.com/dlev02/Casement/releases/latest")!
}

extension View {
    /// Mac forms read best as grouped boxes, like System Settings; iOS forms already are.
    @ViewBuilder func macGroupedForm() -> some View {
        #if os(macOS)
        formStyle(.grouped)
        #else
        self
        #endif
    }
}

struct AppearanceSettings: View {
    @AppStorage("vantage.appearance") private var appearance = AppAppearance.automatic
    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: $appearance) {
                    ForEach(AppAppearance.allCases) { choice in Text(choice.label).tag(choice) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } footer: {
                Text("Automatic follows the system setting. This changes Casement's own screens and controls, not the Mac you're viewing.")
            }
            #if os(iOS)
            DeviceListLayoutSection()
            #endif
        }
        .navigationTitle("Appearance")
    }
}

#if os(iOS)
/// Settings → Appearance → Device List: the same choice as the list's own Grid/List button.
private struct DeviceListLayoutSection: View {
    @Environment(DeviceStore.self) private var store

    var body: some View {
        Section("Computer List") {
            Picker("Show Computers As", selection: Binding(get: { store.isGridLayout }, set: { store.isGridLayout = $0 })) {
                Label("Grid", systemImage: "square.grid.2x2").tag(true)
                Label("List", systemImage: "list.bullet").tag(false)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }
}
#endif

struct ControlSettings: View {
    @AppStorage(ScreenSessionModel.keyboardForTextFieldsKey) private var keyboardForTextFields = true
    @AppStorage("vantage.softwareKeyboardMode") private var keyboardMode = SoftwareKeyboardMode.unicode
    @AppStorage("vantage.toolbarDock") private var dock = ToolbarDock.bottomLeft
    @AppStorage("vantage.toolbarCollapsed") private var collapsed = false
    @AppStorage("vantage.pencilSqueeze") private var pencilSqueeze = PencilAction.collapseControls
    @AppStorage("vantage.pencilDoubleTap") private var pencilDoubleTap = PencilAction.rightClick
    @AppStorage(MouseButtonAction.defaultsKey(for: .middle)) private var middleButton = MouseButtonAction.click
    @AppStorage(MouseButtonAction.defaultsKey(for: .back)) private var backButton = MouseButtonAction.click
    @AppStorage(MouseButtonAction.defaultsKey(for: .forward)) private var forwardButton = MouseButtonAction.click
    @AppStorage("vantage.dictationEngine") private var dictationEngine = DictationEnginePreference.mac
    @AppStorage(DictationHistory.enabledKey) private var savesDictationHistory = true
    @State private var isConfirmingClearHistory = false
    private let dictationHistory = DictationHistory.shared
    @AppStorage(Haptic.settingKey) private var haptics = true
    @AppStorage(TabletopDeckMode.enabledKey) private var tabletopLayout = true
    @AppStorage(TabletopDeckMode.defaultsKey) private var tabletopDeck = TabletopDeckMode.trackpad
    @AppStorage(MacKeyboardSettings.captureShortcutsKey) private var captureShortcuts = true
    @AppStorage(MacKeyboardSettings.swapCommandControlKey) private var swapCommandControl = false

    var body: some View {
        Form {
            #if os(macOS)
            macKeyboardSection
            mouseSection
            Section {
                ScrollSpeedRow()
            } header: {
                Text("Trackpad and Wheel")
            }
            dictationSection
            Section {
                customizeLink
                Picker("Position", selection: $dock) {
                    ForEach(ToolbarDock.allCases) { position in
                        Label(position.label, systemImage: position.symbol).tag(position)
                    }
                }
                Toggle("Start Collapsed", isOn: $collapsed)
            } header: {
                Text("Control Strip")
            } footer: {
                Text("Choose which controls float over a session and in what order. A Mac or PC can have its own set, from its settings or the Session menu. You can also drag the controls to any corner of the window.")
            }
            #else
            #if os(visionOS)
            Section {
                LabeledContent("Click", value: "Look and pinch")
                LabeledContent("Drag", value: "Pinch and move")
                LabeledContent("Right-Click", value: "Pinch and hold")
                ScrollSpeedRow()
            } header: {
                Text("Pointer")
            } footer: {
                Text("The Mac's pointer goes where you were looking when you pinch.")
            }
            #else
            TouchSettingsSections()
            #endif

            Section {
                Picker("On-Screen Keyboard", selection: $keyboardMode) {
                    ForEach(SoftwareKeyboardMode.allCases) { mode in Text(mode.label).tag(mode) }
                }
                #if os(iOS)
                Toggle("Show Keyboard for Text Fields", isOn: $keyboardForTextFields)
                    .accessibilityIdentifier("settings.keyboardForTextFields")
                #endif
            } header: {
                Text("Keyboard")
            } footer: {
                Text("Unicode Text sends exactly what you type, including accents, emoji, and dictation. Keystrokes sends real key presses using the Mac's US layout, which some apps, games, terminals, and virtual machines require. Holding ⌘, ⌥, or ⌃ in the control strip always sends keystrokes, so ⌘C works from either mode. Hardware keyboards always send keystrokes.")
            }

            dictationSection

            #if os(visionOS)
            Section {
                customizeLink
                Toggle("Start Collapsed", isOn: $collapsed)
            } header: {
                Text("Control Strip")
            } footer: {
                Text("The controls sit below the session window. Choose which ones show, and give a Mac its own set from its settings.")
            }
            #else
            Section {
                customizeLink
                Picker("Position", selection: $dock) {
                    ForEach(ToolbarDock.allCases) { position in
                        Label(position.label, systemImage: position.symbol).tag(position)
                    }
                }
                Toggle("Start Collapsed", isOn: $collapsed)
            } header: {
                Text("Control Strip")
            } footer: {
                Text("Choose which controls show and in what order. A Mac or PC can have its own set, from its settings or the session menu. You can also drag the controls to any corner during a session.")
            }

            #if os(iOS)
            if UIDevice.current.userInterfaceIdiom == .phone {
                Section {
                    Toggle("Laptop Layout", isOn: $tabletopLayout)
                    Picker("Lower Half", selection: $tabletopDeck) {
                        ForEach(TabletopDeckMode.allCases) { mode in
                            Label(mode.label, systemImage: mode.symbol).tag(mode)
                        }
                    }
                    .disabled(!tabletopLayout)
                } header: {
                    Text("Folded Like a Laptop")
                } footer: {
                    Text("On an iPhone that folds, standing the top half up like a laptop moves the screen to the top half and the controls, a trackpad, and a keyboard to the half on the desk. You can switch what the lower half shows during the session too.")
                }
            }
            #endif

            if Haptics.isSupported {
                Section {
                    Toggle("Haptics", isOn: $haptics)
                        .accessibilityIdentifier("settings.haptics")
                } footer: {
                    Text("Light taps confirm held keys, keys on the on-screen Mac keyboard, dictation, moving the controls, and dropped connections.")
                }
            }

            mouseSection

            Section {
                Picker("Squeeze", selection: $pencilSqueeze) {
                    ForEach(PencilAction.allCases) { action in
                        Label(action.label, systemImage: action.symbol).tag(action)
                    }
                }
                Picker("Double-Tap", selection: $pencilDoubleTap) {
                    ForEach(PencilAction.allCases) { action in
                        Label(action.label, systemImage: action.symbol).tag(action)
                    }
                }
            } header: {
                Text("Apple Pencil")
            } footer: {
                Text("The Pencil always clicks exactly where it touches, and Pencil Pro moves the Mac's pointer while hovering. Squeeze needs Pencil Pro; double-tap works on Pencil (2nd generation) and later. Collapse Controls also brings hidden controls back.")
            }
            #endif
            #endif
        }
        .navigationTitle("Controls")
    }

    /// What the mouse's extra buttons do. The Mac delivers middle, back and forward; iPadOS the
    /// middle button through UIKit and the side buttons through GameController.
    @ViewBuilder private var mouseSection: some View {
        Section {
            #if os(iOS)
            if UIDevice.current.userInterfaceIdiom == .phone {
                NavigationLink { MouseSetupScreen() } label: { Text("Set Up a Mouse on iPhone") }
            }
            #endif
            mouseButtonPicker("Middle Button", button: .middle, selection: $middleButton)
            mouseButtonPicker("Back Button", button: .back, selection: $backButton)
            mouseButtonPicker("Forward Button", button: .forward, selection: $forwardButton)
        } header: {
            Text("Mouse")
        } footer: {
            Text("A PC gets Task View, Switch Apps and Show Desktop instead. Start works on a PC only.")
        }
    }

    private func mouseButtonPicker(_ title: String, button: PointerButton, selection: Binding<MouseButtonAction>) -> some View {
        Picker(title, selection: selection) {
            Label(MouseButtonAction.click.label(for: button), systemImage: MouseButtonAction.click.symbol(for: button))
                .tag(MouseButtonAction.click)
            Section {
                ForEach(MouseButtonAction.allCases.filter { $0 != .click }) { action in
                    Label(action.label(for: button), systemImage: action.symbol(for: button)).tag(action)
                }
            }
        }
    }

    @ViewBuilder private var dictationSection: some View {
        Section {
            Picker("Transcribe", selection: $dictationEngine) {
                ForEach(DictationEnginePreference.allCases) { engine in
                    Text(engine.label).tag(engine)
                }
            }
        } header: {
            Text("Dictation")
        } footer: {
            #if os(macOS)
            Text("Choose Dictate in the Session menu (⌃⌥⌘D), or hold the microphone button in the control strip to talk. On the other Mac, Casement Host transcribes with the engine chosen in its Settings → Dictation: MacWhisper, its built-in Parakeet, or Apple Speech. When that Mac has only Apple Speech, this Mac transcribes instead. This Mac works offline and shows words as you speak.")
            #else
            Text("Hold the microphone button in the control strip to talk, or tap it to start and tap again to stop. On the Mac, Casement Host transcribes with the engine chosen in its Settings → Dictation: MacWhisper, its built-in Parakeet, or Apple Speech. When the Mac has only Apple Speech, this \(LocalDevice.noun) transcribes instead. On this \(LocalDevice.noun) works offline and shows words as you speak.")
            #endif
        }

        #if canImport(FluidAudio)
        OnDeviceParakeetSection()
        #endif

        Section {
            Toggle("Save Dictation History", isOn: $savesDictationHistory)
                .accessibilityIdentifier("settings.dictationHistory")
            #if os(macOS)
            // System Settings puts a section's buttons on the trailing edge.
            HStack {
                Spacer()
                clearHistoryButton
            }
            #else
            clearHistoryButton
            #endif
        } footer: {
            Text("The last \(DictationHistory.limit) dictations you sent, kept on \(LocalDevice.this) only, to copy or send again from the dictation panel. Turning this off deletes them.")
        }
        .onChange(of: savesDictationHistory) { _, saves in
            if !saves { dictationHistory.clear() }
        }
        .task { dictationHistory.load() }
        .confirmationDialog("Clear dictation history?", isPresented: $isConfirmingClearHistory, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { dictationHistory.clear() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var clearHistoryButton: some View {
        Button("Clear History…", role: .destructive) { isConfirmingClearHistory = true }
            .disabled(dictationHistory.entries.isEmpty)
            .accessibilityIdentifier("settings.clearDictationHistory")
    }

    #if os(macOS)
    private var macKeyboardSection: some View {
        Section {
            Toggle("Send keyboard shortcuts to the Mac", isOn: $captureShortcuts)
                .accessibilityIdentifier("settings.captureShortcuts")
            Toggle("Swap ⌘ and ⌃", isOn: $swapCommandControl)
                .accessibilityIdentifier("settings.swapCommandControl")
        } header: {
            Text("Keyboard")
        } footer: {
            Text("While a session window is in front, shortcuts like ⌘Q, ⌘W, and ⌘C go to the Mac you're controlling. To reach Casement instead, hold ⌃⌥⌘ with the key: ⌃⌥⌘W disconnects, and ⌃⌥⌘K turns this setting on or off. macOS keeps ⌘Tab and ⌘Space for itself; send them from the Session menu. Swap ⌘ and ⌃ presses Control when you press Command, and Command when you press Control, for a Mac; a PC has its own ⌘ Acts as Ctrl in its settings, on unless you turn it off.")
        }
    }
    #endif

    private var customizeLink: some View {
        NavigationLink { ControlStripEditor() } label: {
            Text("Customize Control Strip")
        }
    }
}

struct ConnectionSettings: View {
    @Environment(TailscaleReachability.self) private var reachability
    @Environment(TailscaleAccount.self) private var account
    @AppStorage("vantage.availabilityChecks") private var availabilityChecks = true
    @AppStorage(LocalDiscovery.enabledKey) private var localNetwork = false
    @AppStorage(ScreenSessionModel.backgroundGraceKey) private var backgroundGrace = ScreenSessionModel.standardBackgroundGrace
    #if os(iOS)
    @AppStorage(ClipboardOffer.settingKey) private var offersClipboard = true
    #endif

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    TailscaleAccountScreen()
                } label: {
                    HStack {
                        Text("Tailscale Account")
                        Spacer()
                        Text(account.isSignedIn ? "Signed In" : "Not Signed In").foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("Sign in with a read-only key to add Macs straight from your tailnet's device list.")
            }
            Section {
                HStack {
                    Text("Tailscale")
                    Spacer()
                    HStack(spacing: 6) {
                        Circle()
                            .fill(reachability.isActive ? Color.green : Color.secondary)
                            .frame(width: 8, height: 8)
                        Text(reachability.isActive ? "Connected" : "Not Connected")
                    }
                    .foregroundStyle(.secondary)
                }
                if let address = reachability.address {
                    HStack {
                        Text("This Device")
                        Spacer()
                        Text(address).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                #if os(macOS)
                // System Settings puts a section's buttons together on the trailing edge.
                HStack {
                    Spacer()
                    Link("Manage Devices", destination: URL(string: "https://login.tailscale.com/admin/machines")!)
                        .buttonStyle(.bordered)
                    Button("Open Tailscale") { TailscaleReachability.openTailscaleApp() }
                }
                #else
                Button("Open Tailscale") { TailscaleReachability.openTailscaleApp() }
                Link("Manage Tailscale Devices", destination: URL(string: "https://login.tailscale.com/admin/machines")!)
                #endif
            } header: {
                Text("Network")
            } footer: {
                Text("Casement connects over Tailscale, your own VPN, or your home network.")
            }

            Section {
                Toggle("Local Network", isOn: $localNetwork)
                    .onChange(of: localNetwork) { LocalDiscovery.shared.update(active: true) }
            } footer: {
                Text("Finds computers you've paired on the same Wi-Fi or a cable.")
            }

            #if os(iOS)
            // The native Mac app and Vision Pro aren't suspended in the background; nothing to keep.
            Section {
                // Stored in seconds (0 is off); iOS allows about 25, so the switch names no number.
                Toggle("Stay Connected After Leaving", isOn: Binding(
                    get: { backgroundGrace != 0 },
                    set: { backgroundGrace = $0 ? ScreenSessionModel.standardBackgroundGrace : 0 }))
                    .accessibilityIdentifier("settings.backgroundGrace")
            }

            Section {
                Toggle("Offer to Send What I Copy", isOn: $offersClipboard)
                    .accessibilityIdentifier("settings.offerClipboard")
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                } label: {
                    HStack {
                        Text("Paste from Other Apps")
                            .foregroundStyle(Color.primary)
                        Spacer()
                        Text("Settings")
                            .foregroundStyle(.secondary)
                        Image(systemName: "arrow.up.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityHint("Opens Casement's page in the Settings app.")
                .accessibilityIdentifier("settings.pasteFromOtherApps")
            } header: {
                Text("Clipboard")
            } footer: {
                Text("When you come back from another app with something new copied, a button by the control strip sends it to the computer. iOS asks before Casement reads it; set Paste from Other Apps to Allow on Casement's page in Settings and it won't.")
            }
            #endif

            Section {
                Toggle("Check Availability", isOn: $availabilityChecks)
            } header: {
                Text("Computer List")
            } footer: {
                Text("Shows whether each saved Mac is reachable and ready while the list is open. Nothing from the Mac's screen is captured for this.")
            }
        }
        .navigationTitle("Connection")
    }
}

struct SecuritySettings: View {
    @AppStorage("vantage.requireBiometrics") private var requireBiometrics = false
    @AppStorage(AppLockDelay.settingKey) private var lockDelay = AppLockDelay.standard.rawValue
    @AppStorage(PasswordConfirmation.settingKey) private var confirmPasswords = true
    @Environment(DeviceStore.self) private var store
    private let previews = LastScreenStore.shared

    var body: some View {
        Form {
            #if os(macOS)
            Section {
                Toggle("Require Touch ID", isOn: $requireBiometrics)
                    .accessibilityIdentifier("settings.requireBiometrics")
            } footer: {
                Text("Casement locks when this Mac's screen locks or it goes to sleep, and asks for Touch ID or your password when you're back. Sessions stay connected behind the lock.")
            }
            #else
            Section {
                #if os(visionOS)
                Toggle("Require Optic ID", isOn: $requireBiometrics)
                #else
                Toggle("Require Face ID / Touch ID", isOn: $requireBiometrics)
                #endif
                if requireBiometrics {
                    Picker("Lock", selection: $lockDelay) {
                        ForEach(AppLockDelay.allCases) { delay in
                            Text(delay.title).tag(delay.rawValue)
                        }
                    }
                    .accessibilityIdentifier("settings.lockDelay")
                }
            } footer: {
                if requireBiometrics {
                    Text("Counts from when you leave Casement. An open session resumes after you unlock.")
                } else {
                    Text("Unlock Casement with biometrics or your device passcode after leaving the app.")
                }
            }

            #endif

            Section {
                Toggle("Require \(PasswordConfirmation.biometryName ?? "Passcode") to Type Passwords", isOn: $confirmPasswords)
                    .accessibilityIdentifier("settings.confirmPasswords")
            }

            Section {
                Toggle("Show Last Screen", isOn: Binding(get: { previews.isEnabled }, set: { previews.isEnabled = $0 }))
                    .accessibilityIdentifier("settings.lastScreen")
            } footer: {
                Text("Shows each computer in the list as you left it. The pictures stay on \(LocalDevice.this); turning this off deletes them.")
            }

            cloudSection
            LogsPrivacySection()
        }
        .navigationTitle("Privacy & Security")
    }

    private var cloudSection: some View {
        let cloud = store.cloud
        return Section {
            Toggle("Sync with iCloud", isOn: Binding(
                get: { cloud.isEnabled },
                set: { store.setCloudSync($0) }
            ))
            .accessibilityIdentifier("settings.iCloudSync")
            if cloud.isEnabled, let explanation = cloud.explanation {
                Label(explanation, systemImage: "info.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("iCloud")
        } footer: {
            Text("Keeps your saved computers, their passwords, and your Tailscale key the same on every iPhone, iPad, Mac, and Vision Pro signed into your iCloud account, so you set Casement up once. Secrets travel through iCloud Keychain, end-to-end encrypted; Apple can't read them and neither can anyone else. The app lock and other settings stay with each device.")
        }
    }
}

struct AboutScreen: View {

    var body: some View {
        SettingsContainer {
            Section {
                VStack(spacing: 10) {
                    AppIconTile()
                        .padding(.bottom, 6)
                    Text("Casement")
                        .font(.title.weight(.bold))
                    Text("Your Mac or PC, wherever you are.")
                        .foregroundStyle(.secondary)
                    Text("Version \(AppInfo.versionString)")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            Section {
                LinkRow(title: "Website", symbol: "globe", destination: AppInfo.websiteURL)
                LinkRow(title: "Source Code", symbol: "chevron.left.forwardslash.chevron.right", destination: AppInfo.githubURL)
                LinkRow(title: "Privacy Policy", symbol: "hand.raised", destination: AppInfo.privacyURL)
                NavigationLink { ReportProblemScreen() } label: { Label("Report a Problem", systemImage: "exclamationmark.bubble") }
            }

            Section {
                NavigationLink { HelpScreen() } label: {
                    Label("Help & FAQ", systemImage: "questionmark.circle")
                }
            } footer: {
                Text("Casement streams your Mac or PC with hardware video encoding, across your own Tailscale network only. There is no account, no relay server, and no tracking.")
            }
        }
        .navigationTitle("About")
    }
}

/// A List on iOS and visionOS; a grouped Form on the Mac, where a List's section footers stay
/// on one line and rows lose their boxes.
private struct SettingsContainer<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        #if os(macOS)
        Form { content }.formStyle(.grouped)
        #else
        List { content }
        #endif
    }
}

/// Answers the questions that come up when setting Vantage up or living with its limits.
/// Kept as plain text so it reads the same on iPhone, iPad, and Vision Pro. Searching matches
/// questions and answers and opens every match, since the words you type are often in the answer.
struct HelpScreen: View {
    @State private var query = ""

    var body: some View {
        List {
            ForEach(results) { section in
                Section(section.title) {
                    ForEach(section.entries) { entry in
                        // A new identity when search starts or ends, so rows open for results
                        // and fold back up afterwards.
                        FAQRow(entry, expanded: isSearching).id("\(entry.id)|\(isSearching)")
                    }
                }
            }
        }
        .overlay {
            if isSearching && results.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
        .searchable(text: $query, prompt: "Search Help")
        .navigationTitle("Help & FAQ")
    }

    private var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// Every word of the query must appear somewhere in the question or answer, ignoring case
    /// and accents, so "password restart" finds the restart answers that mention passwords.
    private var results: [FAQSection] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return Self.sections }
        return Self.sections.compactMap { section in
            let matches = section.entries.filter { entry in
                let text = entry.question + " " + entry.answer
                return words.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
            }
            return matches.isEmpty ? nil : FAQSection(section.title, matches)
        }
    }

    static let sections: [FAQSection] = [
        FAQSection("Getting Connected", [
            FAQEntry("How do I set up a computer?",
                     "Settings › Set Up a Computer (Help › Set Up a Computer… on a Mac) walks you through it, checking each step off as it happens: install Casement Host on the Mac or PC, turn on Tailscale here, add the computer, then pair with the code Casement Host shows and connect. You can leave for Safari, the App Store or the computer at any point; setup picks up where you were."),
            FAQEntry("What do I need on the Mac?",
                     "Install Casement Host (from the Casement page on GitHub), then grant it Screen Recording and Accessibility in System Settings → Privacy & Security. The host's menu-bar icon has a button for each. Tailscale has to be running on the Mac and on this device."),
            FAQEntry("Can I control a Windows PC?",
                     "Yes, with Casement Host for Windows running on the PC and Tailscale on both devices. A PC shows up in Add from Tailscale next to your Macs and pairs the same way. In a session, your keyboard's ⌘ presses Ctrl (turn off ⌘ Acts as Ctrl in the PC's settings to send the Windows key instead), and the control strip offer Start, Search, Task View and Task Manager, with Ctrl, Alt and Win keys. With Casement Host 1.3 or later the PC also sends its sound (PC Audio in the control strip) and can fit its display to \(LocalDevice.this) (Fit the PC's display in its settings). Type Password is Mac-only."),
            FAQEntry("What do the dot and the small symbol on a computer mean?",
                     "The dot is how the computer answered just now: green is ready, orange means something needs doing (the words beside it say what, such as Needs pairing), red means its identity changed, and grey means it didn't answer. The symbol after its name is how this device last reached it: over Tailscale, on your local network, or at its private address. Under the name is what the computer is, as Casement Host on a Mac reports it once it has been updated (a PC shows PC for now). Its address and when you last connected are in Info, from its menu."),
            FAQEntry("What happens when a computer doesn't answer?",
                     "Within a few seconds Casement says so by name, gives the likely reason (asleep or off, Tailscale off on this device, or Casement Host not running there) and offers Try Again, Check Connection, and on a Mac whose Screen Sharing answers, Log In. It keeps trying in the background and opens the session as soon as the computer answers."),
            FAQEntry("Why did it ask me to pair?",
                     "Every device gets its own signing key. The first time you connect, Casement Host on the Mac or PC shows a pairing code to prove it's really you: a QR code to scan (on a Mac) and a six-digit code to type over Tailscale; after that the host remembers this device and connects straight away. A code works for ten minutes and stops working after five wrong tries, so if it's rejected, show a fresh one on the host. Each code works once; Done withdraws it. On a Mac, three wrong codes in a row also pause pairing for five minutes, and ten lock it until someone at the Mac chooses Allow Pairing Again; devices already paired connect as usual."),
            siriEntry,
            FAQEntry("Does Casement work away from home?",
                     "Yes. Casement connects over Tailscale, so it works from any network — including cellular — as long as both the computer and this device are on your tailnet. It also works over your own VPN with a Private Address."),
            FAQEntry("Can Casement connect without going through Tailscale?",
                     "Yes. At home, turn on Local and VPN Connections in Casement Host on the Mac and Local Network in Settings → Connection here, and Casement finds the Mac by itself. Over your own VPN (WireGuard, ZeroTier, a work VPN), add the Mac's address on that VPN as its Private Address in Edit Computer. Either way Casement encrypts the connection itself, with fresh keys each time. Windows PCs connect over Tailscale only for now."),
            FAQEntry("Why didn't it ask for a code?",
                     "When \(LocalDevice.this) is signed in to the same Apple Account as the Mac, with iCloud Keychain on, it pairs through your Apple Account: Casement Host keeps a secret in iCloud Keychain that only Casement can read, and \(LocalDevice.this) proves it has it. The Mac shows a notification each time, and its Settings › Devices says how each device paired. Turn it off there with Pair My Devices Automatically. A device you remove on the Mac needs a code or the QR code to pair again. A Windows PC always asks for the code."),
            FAQEntry("How do I pair without Tailscale?",
                     "Choose Pair a Device in Casement Host on the Mac and scan the QR code with the Camera, or use Add Computer → Scan Pairing Code. On a Mac or Apple Vision Pro, choose Copy Link in Casement Host and paste it in Add Computer → Pairing Link. The link works once, for ten minutes; treat it like a key. The six-digit code works over Tailscale only."),
            FAQEntry("Can I use my public IP address or forward a port?",
                     "No. Casement Host refuses connections from the internet, so an open port can't expose your computer. Use Tailscale, or your own VPN with a Private Address. A VPN that gives out public IPv6 addresses won't work either; use its IPv4 or private IPv6 address."),
            FAQEntry("Why does Casement want a Tailscale key?",
                     "Only to read your device list, so it can offer your Macs and PCs by name instead of making you type IP addresses. The key is read-only, lives in this device's Keychain, and is sent only to api.tailscale.com. Adding computers by name or IP by hand works without one."),
        ] + leavingEntries),
        FAQSection("Windows PCs", [
            FAQEntry("Why can't I control Task Manager or administrator prompts?",
                     "Windows keeps administrator (UAC) prompts, the lock screen and apps that run as administrator, such as Task Manager, out of reach of ordinary apps, Casement Host included. In Casement Host on the PC, turn on General → Control administrator prompts and apps. Windows asks for permission once, at the PC, to install Casement Host Service, which lets this device see and answer those too. Programs running on the PC as you could also answer administrator prompts through it, so turn it on only if you need it. Without it, Casement asks before opening Task Manager and says when an app ignores you because it runs as administrator."),
            FAQEntry("Does turning administrator access off remove it?",
                     "Yes. Turning Control administrator prompts and apps off, or uninstalling Casement Host, removes Casement Host Service and its files after Windows asks for permission. If Windows cannot remove it, Casement Host restores the switch and shows an error."),
            FAQEntry("Why is my iPad called localhost on the PC?",
                     "Older versions of Casement Host for Windows used the generic name reported by Tailscale on some iPads. The updated one uses the tailnet name instead. For an existing pairing, open Casement Host → Devices → the three dots → Rename device. The label changes on that PC only, without re-pairing."),
            FAQEntry("Can I unlock Windows or connect after a restart?",
                     "With Control administrator prompts and apps on in Casement Host, you can see the PC's lock screen and type its PIN or password from here. Without it, unlock it at the PC or sign in with Remote Desktop. Either way, after a restart someone must sign in at the PC before Casement Host starts. Type Password is Mac-only."),
            FAQEntry("Where is help for Casement Host for Windows?",
                     "The updated Casement Host for Windows includes Help & FAQ in its settings sidebar, covering pairing, devices, administrator access, files, audio, display fitting and updates. About offers logs and Report a problem."),
        ]),
        FAQSection("Controlling the Mac", controllingTheMac),
        FAQSection("Video & Displays", [
            FAQEntry("HEVC or H.264?",
                     "HEVC looks better at the same bandwidth and is the default. Choose H.264 only if something in the path can't decode HEVC."),
            FAQEntry("What does Virtual Display do?",
                     "It asks the Mac for a BetterDisplay virtual screen shaped like this device, so the Mac's windows fit your screen instead of being letterboxed. With it off, Casement streams the Mac's main display, which connects fastest."),
            FAQEntry("Do I need BetterDisplay or MacWhisper?",
                     "No. Without BetterDisplay, Casement streams the Mac's main display. Without MacWhisper, dictation is transcribed on this device, or on the Mac by Casement Host's optional built-in Parakeet model. Both are optional extras that Casement uses when they're there."),
            FAQEntry("The picture went soft for a moment.",
                     "Casement drops detail before it drops smoothness when the network narrows, then sharpens again within a second or two. Still images sharpen fastest because nothing is moving."),
        ]),
        FAQSection("Restarts & Locked Macs", [
            FAQEntry("What happens if my Mac restarts while I'm away?",
                     "Casement Host starts again once someone logs in (Start at Login, in its Settings → General), and this device reconnects on its own. To keep an idle Mac from going to sleep, turn on Keep This Mac Awake there too. With FileVault on, a restart stops at the FileVault unlock screen before macOS or Tailscale start, so nothing remote can reach the Mac until it's unlocked. To recover from afar, turn on Remote Login and keep a Tailscale subnet router on your home network (macOS 26 and later can unlock FileVault over SSH), or turn on automatic login on a Mac that never leaves home."),
            FAQEntry("Can Casement stop an accidental restart?",
                     "Yes. While a device is connected, Casement Host asks before the Mac restarts, shuts down, or logs out, including restarts started by Software Update, and you can cancel. Turn this off in Casement Host's Settings → Restart. It can't catch a crash, a power cut, or a restart forced from Terminal."),
            FAQEntry("Can I unlock a locked Mac?",
                     "If the Mac is asleep at its lock screen, \(typePasswordGesture): Casement types your saved password through Screen Sharing. That needs the account name and password saved for this Mac and Screen Sharing turned on."),
            FAQEntry("How do I log in after a restart?",
                     "At the login window the Mac's own Tailscale isn't running yet, so Casement can't connect. Add the Mac's home network address (like 192.168.1.20) in its settings, keep a Tailscale subnet router at home (an always-on PC or Apple TV advertising your home network), then \(logInGesture) and choose Log In with Screen Sharing. Casement types your password there and tells you when the Mac is ready to connect. When you open a Mac that's waiting at its login window, Casement offers Log In to it right there and connects once it's ready."),
            FAQEntry("What does Restart Safely do?",
                     "It's in Casement Host's menu and settings, and it's offered when you restart while connected. You enter your Mac password once, FileVault unlocks by itself for that one restart, and the Mac comes back at the login window instead of the FileVault screen. From there, Log In with Screen Sharing gets you back in."),
        ]),
        FAQSection("Curtain", [
            FAQEntry("What does Curtain do?",
                     "It blacks out the computer's own screen and ignores its own keyboard and mouse while you work, so someone near it can't see or touch what you're doing. Your picture stays the same. Turn it on in the session menu, or in a computer's settings to have it on from the moment you connect. The computer's speakers still play, and the pointer may still show on a Mac's screen."),
            FAQEntry("How does Curtain end?",
                     "Turning it off lifts it straight away. A Mac locks itself a minute after your last device leaves, then lifts it, and someone at the Mac can press Control-Option-Command-L to lock it and lift it sooner. A PC stays curtained for your next connection, because a locked PC can't be unlocked from your device; pressing Windows-L at the PC locks it and lifts the curtain."),
        ]),
        FAQSection("Files, Sound & Clipboard", [
            FAQEntry("How do I send files?",
                     sendFilesAnswer),
            FAQEntry("Where do files end up?",
                     "On a Mac, in Downloads, or the folder chosen in Casement Host's Settings → Files; the Mac can show them in Finder or open them as they arrive. On a PC, in Downloads or the folder chosen in Casement Host's settings. Files from the computer land \(receivedFilesPlace). A transfer cut off by a dropped connection picks up where it stopped, and a file only appears once it has arrived whole."),
            FAQEntry("Can I hear the Mac's or PC's sound?",
                     "Yes. Turn on Mac Audio (PC Audio for a PC) in the control strip or the session menu, and the computer's sound plays on \(LocalDevice.this) while you're connected (the computer keeps playing it too). Casement remembers the choice for each Mac and PC, and you can set it ahead of time in a computer's settings. A PC sends its sound with Casement Host 1.3 or later; an older one dims the button and says why."),
            FAQEntry("How does the clipboard work?",
                     clipboardAnswer),
        ]),
        FAQSection("Privacy", [
            FAQEntry("Do pairings expire, and how do I remove an old device?",
                     "Pairings do not expire automatically. Remove a lost, sold or unused device in Casement Host → Settings → Devices on the computer. Removing it disconnects it and requires a new pairing code next time, even if it's on your Apple Account. Deleting the saved computer from the client app does not revoke the client's pairing on the host."),
            FAQEntry("Does my screen go through a server?",
                     "No. There is no Casement account or Casement relay. Video and input travel between your own devices inside Tailscale's encrypted tunnel; Tailscale may relay encrypted traffic when a direct connection is unavailable. Casement has no ads, analytics, or tracking; the privacy policy is linked in About."),
            FAQEntry("Does Casement Host connect to anything else?",
                     "Casement Host checks GitHub for its own updates about once a day, and downloads them from there. Nothing about you or your devices is sent, and each update is signed, so only a real release installs. You can turn it off in Casement Host's settings. On a Mac, if you turn on its built-in dictation model, that downloads from Hugging Face. The Casement app does the same only if you choose to download its own Parakeet model in Settings → Controls."),
            FAQEntry("Can AI agents use my Mac?",
                     "Only if you turn on Let Agents Use This Mac in Casement Host → Settings → Agents (it's off). Each agent you connect gets its own token, and Casement Host listens for them on the Mac itself only. Agents see your screen and use your Mac with Casement Host's permissions, and what they see goes to their own AI provider; Casement sends nothing anywhere. They're kept out of password fields, password managers, security prompts and a locked Mac, anything you do pauses them, you answer their approvals here or on the Mac, and every call is logged on the Mac."),
            FAQEntry("Can someone else connect to my Mac or PC?",
                     "Only a device you've paired, using a key the computer has already trusted. Casement Host refuses connections from the internet; with Local and VPN Connections on (Mac only), it also takes your home network and your own VPN, always encrypted by Casement."),
            FAQEntry("What does Casement store on this device?",
                     "Your saved Macs (with any private address you added, and the model each one reported, such as MacBook Pro) and preferences, plus keys in the Keychain: this device's identity and, if you added them, your Tailscale key and Mac account name and password, readable only while this device is unlocked. Removing a computer forgets its saved secrets too. Unless you turn them off, it also keeps the last \(DictationHistory.limit) dictations you sent (Settings → Controls) and a small picture of each computer's screen as you left it, for the list (Settings → Privacy & Security → Show Last Screen), both on this device only and never synced."),
            FAQEntry("Does Casement keep logs?",
                     "A short one, on \(LocalDevice.this) only: what Casement did, such as connecting, the route it took, and errors with their codes, without names, addresses, file names, clipboard or dictation text, codes or keys. It's at most 512 KB, never synced or backed up, and only leaves \(LocalDevice.this) in a report you send yourself (Settings → Help → Report a Problem, where Show Report shows every line first). Clear Logs in Settings → Privacy & Security deletes it."),
            FAQEntry("What does iCloud sync share?",
                     "Your saved Macs (their names, addresses, models and settings), their passwords, and your Tailscale key — the things you'd otherwise set up again on each device. Passwords and keys go through iCloud Keychain, which is end-to-end encrypted. Each device keeps its own identity key, so a new device still pairs with the Mac once (without a code when the Mac's Pair My Devices Automatically is on: its secret is in your iCloud Keychain too, whether or not this setting is on). Turn it on in Settings → Privacy & Security."),
        ]),
        FAQSection("About Casement", [
            FAQEntry("Is Casement free?",
                     "Yes. Casement and Casement Host are free and open source, with no ads, subscriptions, or in-app purchases. The source code is on GitHub."),
            FAQEntry("Where can I get help or report a bug?",
                     "Settings → Help → Report a Problem (on a Mac, Help → Report a Problem…). Say what happened, then share the report it makes, or choose Open an Issue and attach the report there. The report holds Casement's recent log, versions and settings, with names and addresses taken out; Show Report shows every line before you send it, and nothing leaves this device until you do. For connection problems, mention whether Tailscale shows both devices as connected."),
        ]),
    ]
}

extension HelpScreen {
    private static let dictationHistoryEntry = FAQEntry(
        "Can I get back something I dictated?",
        "Yes. The clock in the dictation panel, or Dictation History… in the session menu, lists the last \(DictationHistory.limit) dictations you sent, each with Copy and Send. They're kept on \(LocalDevice.this) only and never synced. Turn off Save Dictation History in Settings → Controls to stop keeping them, which also deletes them.")

    #if os(macOS)
    private static let siriEntry = FAQEntry("Can I connect from Siri, Shortcuts, or Spotlight?",
                                           "Yes. Say \"Connect to Studio Mac in Casement\" to Siri, search the Mac's name in Spotlight, or add the Connect to Mac action to a Shortcut. The Mac opens in a window of its own. If Casement is locked with Touch ID, the connection waits until you unlock.")
    private static let logInGesture = "select the Mac in the sidebar"
    private static let leavingEntries: [FAQEntry] = [] // the Mac app isn't suspended when it's in the background
    private static let typePasswordGesture = "choose Type Password in the Session menu (⌃⌥⌘P)"
    private static let receivedFilesPlace = "in this Mac's Downloads folder"
    private static let sendFilesAnswer = "Drag files onto a session window or onto a Mac in the sidebar, or choose Send File… in the Session menu (⌃⌥⌘U) or Send Files… on the Mac's page. Transfers keep going after you disconnect or close the window; Transfers… shows their progress."
    private static let clipboardAnswer = "What you copy on the other computer arrives on this Mac by itself. Going the other way, ⌘V in a session sends this Mac's clipboard just before it pastes, or choose Send Clipboard in the Session menu (⌃⌥⌘V). Text, rich text, and images are supported; files go through Send File instead."
    private static let controllingTheMac: [FAQEntry] = [
        FAQEntry("Which shortcuts go to the Mac?",
                 "While a session window is in front, almost all of them: ⌘Q, ⌘W, ⌘C and the rest act on the Mac you're controlling, not on Casement. Hold ⌃⌥⌘ with a key to reach Casement instead, for example ⌃⌥⌘W to disconnect. Turn this off in Settings → Controls to keep the usual shortcuts for Casement."),
        FAQEntry("How do I send ⌘Tab or ⌘Space?",
                 "macOS keeps those for itself, so Casement can't pass them along from the keyboard. Choose them from the Session menu's Mac submenu, or put Spotlight in the control strip."),
        FAQEntry("Can I click Little Snitch alerts and other security prompts?",
                 "Yes, with a current Casement Host for Mac: it clicks and types through a virtual mouse and keyboard that macOS treats like ones plugged into the Mac, so apps that ignore other remote-control input, such as Little Snitch's alerts and Raycast, answer it. Older versions can't click them; there, Little Snitch's Settings → Security → Allow GUI Scripting lets them through, but it lets every app on the Mac click its alerts."),
        FAQEntry("How do I right-click or scroll?",
                 "The same way as on this Mac: your mouse and trackpad buttons, gestures, and scrolling go straight through, and the other Mac's pointer follows yours inside the window."),
        FAQEntry("Why can't I type into a password box?",
                 "macOS turns on Secure Event Input whenever a password field has focus, at the lock screen, or when Terminal's Secure Keyboard Entry is on. While it's on, macOS drops keystrokes from apps, and Casement shows a banner. Your saved password still gets through: choose Type Password in the Session menu (⌃⌥⌘P) and Casement types it using the Mac's own Screen Sharing, which macOS allows. Anything else you type waits until the field loses focus."),
        FAQEntry("How does Type Password get into password fields?",
                 "Save the Mac's account name and password in its settings in Casement. When macOS is blocking ordinary typing, Casement signs in to the Mac's built-in Screen Sharing over Tailscale, types the password and Return, then disconnects — the same way Screens does it. Turn on Screen Sharing in System Settings → General → Sharing and allow your account. The Mac may briefly show that someone is sharing its screen."),
        FAQEntry("Can I change the buttons in the control strip?",
                 "Yes. Go to Settings → Controls → Customize Control Strip to choose which buttons show and drag them into the order you want. To give one Mac its own set, choose Customize Control Strip… in the Session menu, or the Controls row in that Mac's settings. Every control is also in the Session menu."),
        FAQEntry("Can I dictate to the Mac?",
                 "Yes. Choose Dictate in the Session menu (⌃⌥⌘D) or use the microphone in the control strip, speak, then Send (or Send + Return). Casement can transcribe on the other Mac with MacWhisper (using the model you've picked there) or with Casement Host's built-in Parakeet model, and the other Mac picks which in Casement Host Settings → Dictation; otherwise this Mac transcribes on its own, with Apple's speech recognition or with Parakeet if you download it in Settings → Controls (handy for a PC, which has no engine of its own). Pause holds the recording while you think and Resume carries on. Choose the Mac or this one in Settings → Controls. Audio is only used for that one transcript and isn't kept."),
        dictationHistoryEntry,
    ]
    #else
    #if os(visionOS)
    private static let siriEntry = FAQEntry("Can I connect from Siri, Shortcuts, or Spotlight?",
                                           "Yes. Say \"Connect to Studio Mac in Casement\" to Siri, search the Mac's name in Spotlight, or add the Connect to Mac action to a Shortcut. The Mac opens in a window of its own. If Casement is locked with Optic ID, the connection waits until you unlock.")
    private static let logInGesture = "pinch and hold the Mac in the list"
    private static let typePasswordGesture = "pinch the key button"
    private static let receivedFilesPlace = "in the Files app, under On My Apple Vision Pro › Casement › Received"
    private static let listMenuGesture = "pinch and hold"
    private static let leavingEntries: [FAQEntry] = []
    #else
    private static let leavingEntries = [
        FAQEntry("Does the session end when I switch apps?",
                 "Not straight away. Casement keeps the connection for about 25 seconds after you leave (iOS decides exactly how long), with nothing sent from the computer's screen meanwhile, so coming back picks up where you were. Anything you were holding down is let go and dictation stops. After that, Casement disconnects and reconnects when you return. Change it in Settings → Connection → Stay Connected After Leaving."),
    ]
    private static let siriEntry = FAQEntry("Can I connect from Siri, Shortcuts, or a widget?",
                                           "Yes. Say \"Connect to Studio Mac in Casement\" to Siri, search the Mac's name in Spotlight, add the Connect to Mac action to a Shortcut or the Action button, put the Connect widget on your Home Screen, or add the Connect to Mac control to Control Center (it opens the Mac you used last). If Casement is locked with Face ID, the connection waits until you unlock.")
    private static let logInGesture = "long-press the Mac in the list"
    private static let typePasswordGesture = "tap the key button"
    private static let receivedFilesPlace = "in the Files app, under On My iPad (or On My iPhone) › Casement › Received"
    private static let listMenuGesture = "long-press"
    #endif
    private static let sendFilesAnswer = "Use Send File in the control strip, drop files onto the computer's screen, or choose Send Files… when you \(listMenuGesture) a computer in the list, without opening its screen at all. You can also pick Casement from Open In or the share sheet in another app. Transfers keep going after you disconnect, and if you leave Casement partway through, anything that pauses picks up where it stopped when you come back. Transfers in the session menu shows their progress."
    private static let clipboardAnswer = "What you copy on the computer arrives on this device by itself, and never replaces something you've copied here since. Going the other way, come back to Casement after copying something in another app and a button by the control strip offers to send it (Send, or Paste to paste it on the computer too); it goes away by itself. Or use Send Clipboard in the control strip or the session panel. Casement only reads what you copied when you tap one of those. iOS asks before Casement reads another app's copy; to stop it asking, set Settings → Apps → Casement → Paste from Other Apps to Allow (Settings → Connection in Casement has a shortcut). Turn the offer off in Settings → Connection → Offer to Send What I Copy. Text, rich text, and images are supported; files go through Send File instead."
    #if os(visionOS) // look and pinch always points absolutely
    private static let touchEntries: [FAQEntry] = []
    #else
    private static let touchEntries: [FAQEntry] = [
                FAQEntry("Trackpad or Direct Touch?",
                         "Trackpad moves the Mac's pointer relative to your finger, like a laptop trackpad — better for precision on a big desktop. Direct Touch puts the pointer exactly where you tap. Switch in the control strip or in Settings → Controls, where a small picture of each shows the difference. While a mouse or trackpad is connected, your fingers touch directly whichever you choose; turn off Direct Touch with a Mouse or Trackpad to keep Trackpad."),
                FAQEntry("How do I right-click or middle-click?",
                         "Two-finger tap is a right-click and three-finger tap is a middle-click. Holding a finger still picks up what's under the pointer to drag it, or, with Settings → Controls → Touch and Hold set to Secondary Click, right-clicks. With a mouse or trackpad attached, the real buttons work, including dragging with the right or middle button held. Settings → Controls → Mouse can give a mouse's middle and side buttons a shortcut instead, like Mission Control."),
                FAQEntry("How do I switch apps on the Mac?",
                         "Tap Apps in the control strip (the small stack of icons) to see every app open on the Mac, the one in front marked with a dot. Tap one to bring it forward, or touch and hold it to hide or quit it. If you've taken Apps off the strip, it's in the session menu too. To have each window you switch to fill the Mac's screen, turn on Fill Windows in the session menu or the Mac's settings in Casement; Casement Host puts the windows back when you turn it off or disconnect."),
                FAQEntry("Why doesn't the keyboard come up when I tap a text field?",
                         "Casement opens the keyboard when the Mac says your tap landed in a text field, unless a keyboard is attached. Chrome, Slack, VS Code and other apps built on Chromium or Electron don't tell macOS where their text fields are, so tap the keyboard button in those. Turn it off in Settings → Controls → Show Keyboard for Text Fields."),
                FAQEntry("Can I use a monitor or TV?",
                         "Yes. During a session, plug this device into a display or choose a TV in Screen Mirroring: the computer fills the display at its own shape and size (with Virtual Display on for a Mac), and this device becomes its trackpad and keyboard. Unplug it and the picture comes back. A hardware keyboard types and hides the on-screen keys; on iPad a mouse moves the computer's pointer. Turn it off in Settings → External Display. An iPad that extends its desktop with Stage Manager doesn't need this: drag the session's window onto the display."),
                FAQEntry("Can I use a mouse with my iPhone?",
                         "Yes, through AssistiveTouch. Settings → Controls → Mouse → Set Up a Mouse on iPhone walks through the four switches, and lists what each button does in a session."),
                FAQEntry("What do three-finger swipes do?",
                         "In Trackpad mode they work as on a Mac's own trackpad: swipe three fingers left or right to move between Spaces, up for Mission Control, and down for the front app's windows. On a PC the same swipes move between desktops, open Task View, and show the desktop. They also work on the trackpad half of an iPhone folded like a laptop. Turn them off in Settings → Controls → Three-Finger Swipes."),
    ]
    #endif
    private static let controllingTheMac: [FAQEntry] = touchEntries + [
                FAQEntry("How does it work on Apple Vision Pro?",
                         "Each Mac opens in its own window that keeps the Mac's shape as you resize it, with the controls in a bar underneath. Look at something and pinch to click, pinch and drag to drag, and pinch and hold to right-click. A paired keyboard or trackpad works as it does on iPad."),
                FAQEntry("Unicode Text or Keystrokes for the keyboard?",
                         "Unicode Text sends exactly the characters you type, including emoji, accents, and dictation. Keystrokes sends real key presses using the Mac's US layout, which terminals, games, and virtual machines need. Hardware keyboards always send keystrokes."),
                FAQEntry("Why can't I type into a password box?",
                         "macOS turns on Secure Event Input whenever a password field has focus, at the lock screen, or when Terminal's Secure Keyboard Entry is on. While it's on, macOS drops keystrokes from apps, and Casement shows a banner. Your saved password still gets through: tap the key button and Casement types it using the Mac's own Screen Sharing, which macOS allows. Anything else you type waits until the field loses focus."),
                FAQEntry("How does the key button type into password fields?",
                         "Save your Mac's account name and password in the Mac's settings in Casement. When macOS is blocking ordinary typing, the key button signs in to the Mac's built-in Screen Sharing over Tailscale, types the password and Return, then disconnects — the same way Screens does it. Turn on Screen Sharing in System Settings → General → Sharing and allow your account. The Mac may briefly show that someone is sharing its screen."),
                FAQEntry("Can I change the buttons in the control strip?",
                         "Yes. Go to Settings → Controls → Customize Control Strip to choose which buttons show and drag them into the order you want; Siri, which starts Siri on a Mac, is one you can add. To give one Mac its own set, open Customize Control Strip… from the session panel's Controls, or the Controls row in that Mac's settings. The red button ends the session; reconnecting is one tap."),
                FAQEntry("What's in the session panel?",
                         "The ⋯ button at the end of the control strip opens it: the computer and how it's connected (tap that line for every figure, and it says when the picture is lower until the connection improves), big buttons for the computer's sound, the microphone, Trackpad or Direct Touch, Curtain, the keyboard and Disconnect, then Display, Quality and the rest, one tap down. While the computer's display is fitted to this device, Display Size makes everything larger or gives you more room, remembered for each computer."),
                FAQEntry("Can I dictate to the Mac?",
                         "Yes. Tap the microphone in the control strip, speak, then Send (or Send + Return). Casement can transcribe on the Mac with MacWhisper (using the model you've picked there) or with Casement Host's built-in Parakeet model, and the Mac picks which in Casement Host Settings → Dictation; otherwise this device transcribes on its own, with Apple's speech recognition or, on iPhone, iPad and Mac, with Parakeet if you download it in Settings → Controls (handy for a PC, which has no engine of its own). The microphone button on the dictation panel mutes and unmutes without losing your words, the language button picks what you're speaking (remembered on this device), and Undo, right after Send, takes the text back off the computer and back into the panel to fix. Choose the Mac or this device in Settings → Controls. Audio is only used for that one transcript and isn't kept."),
                dictationHistoryEntry,
    ]
    #endif
}

struct FAQSection: Identifiable {
    let title: String
    let entries: [FAQEntry]
    var id: String { title }
    init(_ title: String, _ entries: [FAQEntry]) {
        self.title = title
        self.entries = entries
    }
}

struct FAQEntry: Identifiable {
    let question: String
    let answer: String
    var id: String { question }
    init(_ question: String, _ answer: String) {
        self.question = question
        self.answer = answer
    }
}

/// A question that expands to its answer. Collapsed by default so the list stays scannable.
private struct FAQRow: View {
    let entry: FAQEntry
    @State private var isExpanded: Bool

    init(_ entry: FAQEntry, expanded: Bool) {
        self.entry = entry
        _isExpanded = State(initialValue: expanded)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            Text(entry.answer)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.vertical, 2)
        } label: {
            Text(entry.question).font(.body)
        }
    }
}

private struct AppIconTile: View {
    var body: some View {
        Group {
            #if os(macOS)
            Image(nsImage: NSApplication.shared.applicationIconImage).resizable()
            #else
            if let icon = Bundle.main.primaryIconName, let image = UIImage(named: icon) {
                Image(uiImage: image).resizable()
            } else {
                ZStack {
                    LinearGradient(colors: [Color(red: 0.18, green: 0.45, blue: 1.0), Color(red: 0.05, green: 0.2, blue: 0.6)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "macbook.and.ipad")
                        .font(.system(size: 40, weight: .medium))
                        .foregroundStyle(.white)
                }
            }
            #endif
        }
        .frame(width: 96, height: 96)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 6)
        .accessibilityHidden(true)
    }
}

private struct LinkRow: View {
    let title: String
    let symbol: String
    let destination: URL

    var body: some View {
        Link(destination: destination) {
            HStack {
                Label(title, systemImage: symbol)
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

private extension Bundle {
    /// Name of the primary app icon set, if the bundle declares one.
    var primaryIconName: String? {
        guard let icons = infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String] else { return nil }
        return files.last
    }
}

#if canImport(UIKit)
import UIKit
#endif

#if canImport(FluidAudio)
/// Settings → Controls → Dictation: the optional Parakeet model for this device. One row holds
/// its state, its size and the one thing to do with it; nothing is fetched until Download.
private struct OnDeviceParakeetSection: View {
    private let parakeet = OnDeviceParakeet.shared
    @State private var isConfirmingMeteredDownload = false

    var body: some View {
        Section {
            LabeledContent("Parakeet") { modelRow }
            if case .failed(let message) = parakeet.state {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            if parakeet.state == .installed {
                Toggle("Use Parakeet", isOn: Binding(get: { parakeet.isEnabled }, set: { parakeet.setEnabled($0) }))
                    .accessibilityIdentifier("settings.useParakeet")
            }
        } header: {
            Text("On \(LocalDevice.thisCapitalized)")
        } footer: {
            Text("NVIDIA's Parakeet model transcribes English and 24 other European languages on \(LocalDevice.this), in place of Apple's speech recognition: for dictating to a PC, or to a Mac without MacWhisper. It is about \(downloadSize), downloaded from Hugging Face only when you choose Download.")
        }
        .confirmationDialog("Download \(downloadSize) on this connection?", isPresented: $isConfirmingMeteredDownload, titleVisibility: .visible) {
            Button("Download") { parakeet.download() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(LocalDevice.thisCapitalized) is on cellular or a personal hotspot.")
        }
    }

    private var downloadSize: String {
        OnDeviceParakeet.approximateDownloadSize.formatted(.byteCount(style: .file))
    }

    @ViewBuilder private var modelRow: some View {
        HStack(spacing: 10) {
            switch parakeet.state {
            case .notInstalled, .failed:
                Text(parakeet.hasModelFiles ? "Incomplete" : downloadSize).foregroundStyle(.secondary)
                if parakeet.hasModelFiles {
                    Button("Remove", role: .destructive) { parakeet.remove() }
                }
                if !OnDeviceParakeet.isInstalled {
                    Button("Download") { requestDownload() }
                        .accessibilityIdentifier("settings.parakeetDownload")
                }
            case .downloading(let fraction):
                if let fraction {
                    ProgressView(value: fraction).frame(width: 72)
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit().foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
                Button("Cancel") { parakeet.cancelDownload() }
            case .preparing:
                ProgressView().controlSize(.small)
                Text("Getting Ready…").foregroundStyle(.secondary)
            case .installed:
                Text(parakeet.installedBytes.map { $0.formatted(.byteCount(style: .file)) } ?? "Downloaded")
                    .foregroundStyle(.secondary)
                Button("Remove", role: .destructive) { parakeet.remove() }
                    .accessibilityIdentifier("settings.parakeetRemove")
            }
        }
        #if !os(macOS)
        .buttonStyle(.bordered)
        .controlSize(.small)
        #endif
    }

    /// Half a gigabyte over cellular or a hotspot asks first.
    private func requestDownload() {
        #if os(iOS)
        Task {
            if await OnDeviceParakeet.isOnExpensiveNetwork() {
                isConfirmingMeteredDownload = true
            } else {
                parakeet.download()
            }
        }
        #else
        parakeet.download()
        #endif
    }
}
#endif

#if !os(macOS)
/// Settings in a sheet with Done: from the list's gear button, and from Casement › Settings… (⌘,)
/// when the iPad app runs on a Mac. The Mac's own sheet is `MacSettingsSheet`.
struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SettingsScreen()
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .accessibilityIdentifier("settings.done")
                    }
                }
        }
    }
}
#endif
