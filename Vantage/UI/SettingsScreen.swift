import SwiftUI
import VantageCore

struct SettingsScreen: View {
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if isSearching {
                SettingsSearchResults(query: query, onSetUpComputer: setUpComputer)
            } else {
                Section {
                    SettingsHeaderRow()
                }
                Section {
                    #if !os(visionOS) // visionOS has no light or dark appearance; windows are always glass
                    pageRow(.appearance)
                    #endif
                    pageRow(.controls)
                    pageRow(.dictation)
                    #if os(iOS)
                    pageRow(.externalDisplay)
                    #endif
                }
                Section {
                    pageRow(.connection)
                    pageRow(.privacy)
                }
                #if !os(macOS) // the Mac has Help › Casement Help and Casement › About Casement windows
                Section {
                    SetUpComputerRow(action: setUpComputer)
                    pageRow(.help)
                    pageRow(.report)
                    pageRow(.whatsNew)
                    pageRow(.about)
                }
                #endif
            }
        }
        #if os(iOS)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Settings")
        #else
        .searchable(text: $query, prompt: "Search Settings")
        #endif
        .navigationTitle("Settings")
    }

    private var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    private func pageRow(_ page: SettingsPage) -> some View {
        NavigationLink { page.destination } label: { SettingsPageLabel(page: page) }
            .accessibilityIdentifier("settings.page.\(page.rawValue)")
    }

    /// Closes Settings and opens the setup steps over the list.
    private func setUpComputer() {
        dismiss()
        // One sheet at a time: the steps open once Settings has gone.
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            FirstRun.shared.showSetup()
        }
    }
}

/// Settings › Help › Set Up a Computer: closes Settings and opens the setup steps over the list.
private struct SetUpComputerRow: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                Text("Set Up a Computer")
            } icon: {
                SettingsRowIcon(symbol: "checklist")
            }
            .labelStyle(.settingsRow)
        }
        .foregroundStyle(.primary) // a row like its neighbours, not a tinted link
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
                .settingsAnchor("Appearance")
            } footer: {
                Text("Changes Casement's own screens, not the computer's.")
            }
            #if os(iOS)
            DeviceListLayoutSection()
            #endif
        }
        .settingsSearchLanding()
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
            .settingsAnchor("Computer List")
        }
    }
}
#endif

struct ControlSettings: View {
    @AppStorage(ScreenSessionModel.keyboardForTextFieldsKey) private var keyboardForTextFields = true
    @AppStorage("vantage.softwareKeyboardMode") private var keyboardMode = SoftwareKeyboardMode.unicode
    @AppStorage("vantage.toolbarDock") private var dock = ToolbarDock.bottomLeft
    @AppStorage(StripOrientation.defaultsKey) private var orientation: StripOrientation?
    #if os(visionOS)
    @AppStorage("vantage.toolbarCollapsed") private var collapsed = false
    #else
    @AppStorage("vantage.autoCollapseControls") private var autoCollapseControls = true
    #endif
    @AppStorage("vantage.pencilSqueeze") private var pencilSqueeze = PencilAction.collapseControls
    @AppStorage("vantage.pencilDoubleTap") private var pencilDoubleTap = PencilAction.rightClick
    @AppStorage("vantage.pencilHoverMovesPointer") private var pencilHoverMovesPointer = true
    @AppStorage(MouseButtonAction.defaultsKey(for: .middle)) private var middleButton = MouseButtonAction.click
    @AppStorage(MouseButtonAction.defaultsKey(for: .back)) private var backButton = MouseButtonAction.click
    @AppStorage(MouseButtonAction.defaultsKey(for: .forward)) private var forwardButton = MouseButtonAction.click
    @AppStorage(Haptic.settingKey) private var haptics = true
    @AppStorage(TabletopDeckMode.enabledKey) private var tabletopLayout = true
    @AppStorage(TabletopDeckMode.defaultsKey) private var tabletopDeck = TabletopDeckMode.trackpad
    @AppStorage(MacKeyboardSettings.captureShortcutsKey) private var captureShortcuts = true
    @AppStorage(MacKeyboardSettings.swapCommandControlKey) private var swapCommandControl = false

    #if !os(visionOS)
    /// Which way the strip runs. Only an iPhone has Automatic: it changes with how it's held.
    private var layoutPicker: some View {
        #if os(iOS)
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        #else
        let isPhone = false
        #endif
        return Picker("Layout", selection: Binding(get: { isPhone ? orientation : orientation ?? .horizontal },
                                                   set: { orientation = $0 })) {
            if isPhone { Text("Automatic").tag(StripOrientation?.none) }
            ForEach(StripOrientation.allCases) { Text($0.label).tag(Optional($0)) }
        }
        .accessibilityIdentifier("settings.stripLayout")
        .settingsAnchor("Layout")
    }
    #endif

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
            Section {
                customizeLink
                Picker("Position", selection: $dock) {
                    ForEach(ToolbarDock.allCases) { position in
                        Label(position.label, systemImage: position.symbol).tag(position)
                    }
                }
                layoutPicker
                Toggle("Collapse Automatically", isOn: $autoCollapseControls)
                    .settingsAnchor("Collapse Automatically")
            } header: {
                Text("Control Strip")
            } footer: {
                Text("Folds the strip once per session when Live Mic starts. Drag the controls to any corner of a session window. Each computer can have its own set, from its settings or the Session menu.")
            }
            #else
            #if os(visionOS)
            Section {
                LabeledContent("Click", value: "Look and pinch")
                    .settingsAnchor("Pointer")
                LabeledContent("Drag", value: "Pinch and move")
                LabeledContent("Right-Click", value: "Pinch and hold")
                ScrollSpeedRow()
            } header: {
                Text("Pointer")
            } footer: {
                Text("The pointer goes where you're looking when you pinch.")
            }
            #else
            TouchSettingsSections()
            #endif

            Section {
                Picker("On-Screen Keyboard", selection: $keyboardMode) {
                    ForEach(SoftwareKeyboardMode.allCases) { mode in Text(mode.label).tag(mode) }
                }
                .settingsAnchor("On-Screen Keyboard")
                #if os(iOS)
                Toggle("Show Keyboard for Text Fields", isOn: $keyboardForTextFields)
                    .accessibilityIdentifier("settings.keyboardForTextFields")
                    .settingsAnchor("Show Keyboard for Text Fields")
                #endif
            } header: {
                Text("Keyboard")
            } footer: {
                Text("Unicode Text types exactly what you enter, accents and emoji included. Keystrokes presses real keys in a US layout, for terminals, games and apps that need them. A hardware keyboard always sends keystrokes.")
            }


            #if os(visionOS)
            Section {
                customizeLink
                Toggle("Start Collapsed", isOn: $collapsed)
                    .settingsAnchor("Start Collapsed")
            } header: {
                Text("Control Strip")
            } footer: {
                Text("The controls sit below the session window. Each computer can have its own set, from its settings.")
            }
            #else
            Section {
                customizeLink
                Picker("Position", selection: $dock) {
                    ForEach(ToolbarDock.allCases) { position in
                        Label(position.label, systemImage: position.symbol).tag(position)
                    }
                .settingsAnchor("Position")
                }
                layoutPicker
                Toggle("Collapse Automatically", isOn: $autoCollapseControls)
                    .settingsAnchor("Collapse Automatically")
            } header: {
                Text("Control Strip")
            } footer: {
                Text("Folds once per session when you type on a hardware keyboard, use a mouse or trackpad with it, or start Live Mic. Expanding it keeps keyboards and Live Mic from folding it again in that session.")
            }

            #if os(iOS)
            if UIDevice.current.userInterfaceIdiom == .phone {
                Section {
                    Toggle("Laptop Layout", isOn: $tabletopLayout)
                        .settingsAnchor("Laptop Layout")
                    Picker("Lower Half", selection: $tabletopDeck) {
                        ForEach(TabletopDeckMode.allCases) { mode in
                            Label(mode.label, systemImage: mode.symbol).tag(mode)
                        }
                    }
                    .disabled(!tabletopLayout)
                } header: {
                    Text("Folded Like a Laptop")
                } footer: {
                    Text("Stand an iPhone that folds up like a laptop and the screen moves to the top half, with the controls on the half on the desk.")
                }
            }
            #endif

            if Haptics.isSupported {
                Section {
                    Toggle("Haptics", isOn: $haptics)
                        .accessibilityIdentifier("settings.haptics")
                        .settingsAnchor("Haptics")
                } footer: {
                    Text("Light taps for trackpad clicks, held keys, the on-screen Mac keyboard, dictation, moving the control strip and dropped connections.")
                }
            }

            mouseSection

            Section {
                Toggle("Hover Moves Pointer", isOn: $pencilHoverMovesPointer)
                    .settingsAnchor("Hover Moves Pointer")
                Picker("Squeeze", selection: $pencilSqueeze) {
                    ForEach(PencilAction.allCases) { action in
                        Label(action.label, systemImage: action.symbol).tag(action)
                    }
                .settingsAnchor("Squeeze")
                }
                Picker("Double-Tap", selection: $pencilDoubleTap) {
                    ForEach(PencilAction.allCases) { action in
                        Label(action.label, systemImage: action.symbol).tag(action)
                    }
                .settingsAnchor("Double-Tap")
                }
            } header: {
                Text("Apple Pencil")
            } footer: {
                Text("Apple Pencil clicks exactly where it touches. Hover Moves Pointer needs Apple Pencil (2nd generation) on a supported iPad or Apple Pencil Pro. Squeeze needs Apple Pencil Pro, double-tap Apple Pencil (2nd generation) or later. Collapse Control Strip also brings back a hidden one.")
            }
            #endif
            #endif
        }
        .settingsSearchLanding()
        .navigationTitle("Controls")
    }

    /// What the mouse's extra buttons do. The Mac delivers middle, back and forward; iPadOS the
    /// middle button through UIKit and the side buttons through GameController.
    @ViewBuilder private var mouseSection: some View {
        Section {
            #if os(iOS)
            if UIDevice.current.userInterfaceIdiom == .phone {
                NavigationLink { MouseSetupScreen() } label: { Text("Set Up a Mouse on iPhone") }
                    .settingsAnchor("Set Up a Mouse on iPhone")
            }
            #endif
            mouseButtonPicker("Middle Button", button: .middle, selection: $middleButton)
            mouseButtonPicker("Back Button", button: .back, selection: $backButton)
            mouseButtonPicker("Forward Button", button: .forward, selection: $forwardButton)
        } header: {
            Text("Mouse")
        } footer: {
            Text("On a PC these do the Windows equivalents. Start works on a PC only.")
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
        .settingsAnchor(title)
    }

    #if os(macOS)
    private var macKeyboardSection: some View {
        Section {
            Toggle("Send Keyboard Shortcuts", isOn: $captureShortcuts)
                .accessibilityIdentifier("settings.captureShortcuts")
            Toggle("Swap ⌘ and ⌃", isOn: $swapCommandControl)
                .accessibilityIdentifier("settings.swapCommandControl")
        } header: {
            Text("Keyboard")
        } footer: {
            Text("In a screen session, ⌘Q, ⌘W and ⌘C go to the computer when Send Keyboard Shortcuts is on. In an individual window, ⌘Q and ⌘W stay on this Mac. Use ⌃⌥⌘W to disconnect. A PC has its own ⌘ Acts as Ctrl setting.")
        }
    }
    #endif

    /// The strip's editor, and your own shortcuts (which the strip and App Keys show).
    @ViewBuilder private var customizeLink: some View {
        NavigationLink { ControlStripEditor() } label: {
            Text("Customize Control Strip")
        }
        .settingsAnchor("Customize Control Strip")
        NavigationLink { ShortcutsSettings() } label: {
            LabeledContent("Shortcuts", value: ShortcutLibrary.shared.shortcuts.isEmpty ? "" : "\(ShortcutLibrary.shared.shortcuts.count)")
        }
        .accessibilityIdentifier("settings.shortcuts")
        .settingsAnchor("Shortcuts")
    }
}

/// Settings → Dictation: who transcribes, the optional Parakeet model on this device, and the
/// history the dictation panel keeps.
struct DictationSettings: View {
    @AppStorage("vantage.dictationEngine") private var dictationEngine = DictationEnginePreference.mac
    @AppStorage(DictationHistory.enabledKey) private var savesDictationHistory = true
    @AppStorage(ScreenSessionModel.autoStartLiveMicKey) private var autoStartsLiveMic = true
    @State private var isConfirmingClearHistory = false
    private let dictationHistory = DictationHistory.shared

    var body: some View {
        Form {
            Section {
                Picker("Transcribe", selection: $dictationEngine) {
                    ForEach(DictationEnginePreference.allCases) { engine in
                        Text(engine.label).tag(engine)
                    }
                }
                .settingsAnchor("Transcribe")
            } footer: {
                Text("On the Mac uses MacWhisper or Parakeet in Casement Host when the Mac has one; otherwise, and for a PC, \(LocalDevice.this) transcribes.")
            }

            #if canImport(FluidAudio)
            OnDeviceParakeetSection()
            #endif

            Section {
                Toggle("Save Dictation History", isOn: $savesDictationHistory)
                    .accessibilityIdentifier("settings.dictationHistory")
                    .settingsAnchor("Save Dictation History")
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
                Text("Keeps the last \(DictationHistory.limit) dictations you sent on \(LocalDevice.this) only, to copy or send again. Turning this off deletes them.")
            }
            .onChange(of: savesDictationHistory) { _, saves in
                if !saves { dictationHistory.clear() }
            }
            .task { dictationHistory.load() }
            .confirmationDialog("Clear Dictation History?", isPresented: $isConfirmingClearHistory, titleVisibility: .visible) {
                Button("Clear History", role: .destructive) { dictationHistory.clear() }
                Button("Cancel", role: .cancel) {}
            }

            Section {
                Toggle("Auto-Start Live Mic", isOn: $autoStartsLiveMic)
                    .accessibilityIdentifier("settings.autoStartLiveMic")
                    .settingsAnchor("Auto-Start Live Mic")
            } header: {
                Text("Live Mic")
            } footer: {
                Text("Live Mic starts when an app uses Casement Microphone on a Mac or a recognized virtual microphone on a PC. It stops when the last app finishes.")
            }
        }
        .macGroupedForm()
        .settingsSearchLanding()
        .navigationTitle("Dictation")
    }

    private var clearHistoryButton: some View {
        Button("Clear History…", role: .destructive) { isConfirmingClearHistory = true }
            .disabled(dictationHistory.entries.isEmpty)
            .accessibilityIdentifier("settings.clearDictationHistory")
    }

}

struct ConnectionSettings: View {
    @Environment(TailscaleReachability.self) private var reachability
    @Environment(TailscaleAccount.self) private var account
    @AppStorage("vantage.availabilityChecks") private var availabilityChecks = true
    @AppStorage(LocalDiscovery.enabledKey) private var localNetwork = false
    @AppStorage(ScreenSessionModel.backgroundGraceKey) private var backgroundGrace = ScreenSessionModel.standardBackgroundGrace
    #if os(iOS)
    @AppStorage(ScreenSessionModel.pictureInPictureKey) private var pictureInPicture = true
    @AppStorage(ClipboardOffer.settingKey) private var offersClipboard = true
    #endif

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    TailscaleAccountScreen()
                } label: {
                    // A labeled row stacks its value under its name at the largest sizes; an
                    // HStack broke both inside words ("Tailsc ale Ac-count").
                    LabeledContent("Tailscale Account", value: account.isSignedIn ? "Signed In" : "Not Signed In")
                }
                .settingsAnchor("Tailscale Account")
            } footer: {
                Text("Add Macs and PCs from your Tailscale device list without typing their addresses.")
            }
            Section {
                LabeledContent("Tailscale") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(reachability.isActive ? Color.green : (reachability.otherVPNActive ? Color.orange : Color.secondary))
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        Text(reachability.isActive ? "Connected" : "Not Connected")
                    }
                }
                .settingsAnchor("Tailscale")
                if let address = reachability.address {
                    LabeledContent("This Device") {
                        Text(address).monospacedDigit()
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
                if !reachability.isActive && reachability.otherVPNActive {
                    Text("Another VPN is active on \(LocalDevice.this) and may have disconnected Tailscale.")
                }
            }

            Section {
                Toggle("Local Network", isOn: $localNetwork)
                    .onChange(of: localNetwork) { LocalDiscovery.shared.update(active: true) }
                    .settingsAnchor("Local Network")
            } footer: {
                Text("Finds Macs you've paired on the same Wi-Fi or a cable, once Local and VPN Connections is on in Casement Host.")
            }

            #if os(iOS)
            // The native Mac app and Vision Pro aren't suspended in the background; nothing to keep.
            Section {
                // Stored in seconds (0 is off); iOS allows about 25, so the switch names no number.
                Toggle("Stay Connected After Leaving", isOn: Binding(
                    get: { backgroundGrace != 0 },
                    set: { backgroundGrace = $0 ? ScreenSessionModel.standardBackgroundGrace : 0 }))
                    .accessibilityIdentifier("settings.backgroundGrace")
                    .settingsAnchor("Stay Connected After Leaving")
                if PictureInPictureController.deviceSupportsPiP {
                    Toggle("Picture in Picture", isOn: $pictureInPicture)
                        .accessibilityIdentifier("settings.pictureInPicture")
                        .settingsAnchor("Picture in Picture")
                }
            } footer: {
                if PictureInPictureController.deviceSupportsPiP {
                    Text("Keeps a live window of the computer on screen when you leave Casement. Turn it off to pause the session in the background instead.")
                }
            }

            Section {
                ClipboardPicture(host: .mac)
                    .listRowSeparator(.hidden)
                Toggle("Offer to Send What I Copy", isOn: $offersClipboard)
                    .accessibilityIdentifier("settings.offerClipboard")
                    .settingsAnchor("Offer to Send What I Copy")
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                } label: {
                    LabeledContent {
                        HStack(spacing: 4) {
                            Text("Settings")
                            Image(systemName: "arrow.up.forward")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                    } label: {
                        Text("Paste from Other Apps").foregroundStyle(Color.primary)
                    }
                }
                .accessibilityHint("Opens Casement's page in the Settings app.")
                .accessibilityIdentifier("settings.pasteFromOtherApps")
                .settingsAnchor("Paste from Other Apps")
            } header: {
                Text("Clipboard")
            } footer: {
                Text("The Clipboard button lets you paste from the computer or \(LocalDevice.this). When you return with something copied, the control strip can also offer to send it. Set Paste from Other Apps to Allow to skip the iOS prompt.")
            }
            #endif

            Section {
                Toggle("Check Availability", isOn: $availabilityChecks)
                    .settingsAnchor("Check Availability")
            } header: {
                Text("Computer List")
            } footer: {
                Text("Shows whether each saved computer is reachable while the list is open, without capturing its screen.")
            }
        }
        .onAppear { reachability.refresh() }
        .settingsSearchLanding()
        .navigationTitle("Connection")
    }
}

struct SecuritySettings: View {
    @AppStorage("vantage.requireBiometrics") private var requireBiometrics = false
    @AppStorage(AppLockDelay.settingKey) private var lockDelay = AppLockDelay.standard.rawValue
    @AppStorage(PasswordConfirmation.settingKey) private var confirmPasswords = true
    @AppStorage(TypePasswordSettings.pressReturnKey) private var pressReturnAfterPassword = true
    @AppStorage(AutoUnlock.settingKey) private var unlocksAutomatically = true
    @Environment(DeviceStore.self) private var store
    private let previews = LastScreenStore.shared

    var body: some View {
        Form {
            #if os(macOS)
            Section {
                Toggle("Require Touch ID", isOn: $requireBiometrics)
                    .accessibilityIdentifier("settings.requireBiometrics")
            } footer: {
                Text("Casement locks when this Mac locks or sleeps. Sessions stay connected behind the lock.")
            }
            #else
            Section {
                Toggle(Self.lockTitle, isOn: $requireBiometrics)
                    .settingsAnchor(Self.lockTitle)
                if requireBiometrics {
                    Picker("Lock", selection: $lockDelay) {
                        ForEach(AppLockDelay.allCases) { delay in
                            Text(delay.title).tag(delay.rawValue)
                        }
                    }
                    .accessibilityIdentifier("settings.lockDelay")
                    .settingsAnchor("Lock")
                }
            } footer: {
                if requireBiometrics {
                    Text("Counts from when you leave Casement. An open session is still there after you unlock.")
                }
            }

            #endif

            Section {
                Toggle("Require \(PasswordConfirmation.biometryName ?? "Passcode") to Type Passwords", isOn: $confirmPasswords)
                    .accessibilityIdentifier("settings.confirmPasswords")
                    .settingsAnchor("Require \(PasswordConfirmation.biometryName ?? "Passcode") to Type Passwords")
                Toggle("Press Return After Typing Passwords", isOn: $pressReturnAfterPassword)
                    .accessibilityIdentifier("settings.passwordPressReturn")
                    .settingsAnchor("Press Return After Typing Passwords")
                Toggle("Unlock Computers Automatically", isOn: $unlocksAutomatically)
                    .accessibilityIdentifier("settings.unlockAutomatically")
                    .settingsAnchor("Unlock Computers Automatically")
            } footer: {
                Text("Turn off Press Return to choose a button such as Always Allow in Keychain prompts. Lock screens still submit automatically.")
            }

            Section {
                Toggle("Show Last Screen", isOn: Binding(get: { previews.isEnabled }, set: { previews.isEnabled = $0 }))
                    .accessibilityIdentifier("settings.lastScreen")
                    .settingsAnchor("Show Last Screen")
            } footer: {
                Text("Shows each computer in the list as you left it. The pictures stay on \(LocalDevice.this); turning this off deletes them.")
            }

            cloudSection
            LogsPrivacySection()
        }
        .settingsSearchLanding()
        .navigationTitle("Privacy & Security")
    }

    /// The app lock's switch, named for the biometry this device has.
    static var lockTitle: String {
        #if os(macOS)
        "Require Touch ID"
        #else
        "Require \(PasswordConfirmation.biometryName ?? "Passcode")"
        #endif
    }

    private var cloudSection: some View {
        let cloud = store.cloud
        return Section {
            Toggle("Sync with iCloud", isOn: Binding(
                get: { cloud.isEnabled },
                set: { store.setCloudSync($0) }
            ))
            .accessibilityIdentifier("settings.iCloudSync")
            .settingsAnchor("Sync with iCloud")
        } header: {
            Text("iCloud")
        } footer: {
            if cloud.isEnabled, let explanation = cloud.explanation {
                Text("\(explanation) The app lock and the rest of Settings stay with each device.")
            } else {
                Text("Keeps your saved computers, their passwords, your shortcuts and your Tailscale key the same on each device signed in to your iCloud account. Passwords and keys go through iCloud Keychain, end-to-end encrypted. The app lock and the rest of Settings stay with each device.")
            }
        }
    }
}

struct AboutScreen: View {

    var body: some View {
        SettingsContainer {
            Section {
                VStack(spacing: 10) {
                    CasementIconImage()
                        .padding(.bottom, 6)
                    Text("Casement")
                        .font(.title.weight(.bold))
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
            } footer: {
                Text("Casement connects straight to your own computers, over Tailscale or your own network. There is no Casement account, no relay server and no tracking.")
            }
        }
        .navigationTitle("About")
    }
}

/// A List on iOS and visionOS; a grouped Form on the Mac, where a List's section footers stay
/// on one line and rows lose their boxes.
struct SettingsContainer<Content: View>: View {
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
    @State private var query: String

    /// Opens already searching, from a Help result in Settings' search.
    init(query: String = "") {
        _query = State(initialValue: query)
    }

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
        return words.isEmpty ? Self.sections : Self.matchingSections(words)
    }

    // Keep command names like "Open a Window" ahead of answers that happen to
    // contain "open" and "Windows". Settings shows only the first six matches.
    private static func matchingSections(_ words: [String]) -> [FAQSection] {
        let phrase = words.joined(separator: " ")
        let ranked = sections.compactMap { section -> (rank: Int, section: FAQSection)? in
            let entries = section.entries.compactMap { entry -> (rank: Int, entry: FAQEntry)? in
                guard let rank = entry.matchRank(words, phrase: phrase) else { return nil }
                return (rank, entry)
            }.sorted { $0.rank > $1.rank }
            guard let first = entries.first else { return nil }
            return (first.rank, FAQSection(section.title, entries.map(\.entry)))
        }
        return ranked.sorted { $0.rank > $1.rank }.map(\.section)
    }

    static func matching(_ words: [String]) -> [FAQEntry] {
        guard !words.isEmpty else { return [] }
        return matchingSections(words).flatMap(\.entries)
    }

    static let sections: [FAQSection] = [
        FAQSection("Getting Connected", [
            FAQEntry("How do I set up a computer?",
                     "Settings › Set Up a Computer (Help › Set Up a Computer… on a Mac) walks you through it, checking each step off as it happens: install Casement Host on the Mac or PC, turn on Tailscale here, add the computer, then pair with the code Casement Host shows and connect. You can leave for Safari, the App Store or the computer at any point; setup picks up where you were."),
            FAQEntry("What do I need on the Mac?",
                     "Install Casement Host (from the Casement page on GitHub), then grant it Screen Recording and Accessibility in System Settings → Privacy & Security. Casement Host's menu-bar icon has a button for each. Then Casement reaches the Mac over Tailscale (running on both the Mac and this device), on your home network with Local Network on, or over your own VPN with a Private Address."),
            FAQEntry("Can I control a Windows PC?",
                     "Yes, with Casement Host for Windows running on the PC and Tailscale on both devices. A PC shows up in Add from Tailscale next to your Macs and pairs the same way. In a session, your keyboard's ⌘ presses Ctrl (turn off ⌘ Acts as Ctrl in the PC's settings to send the Windows key instead), and the control strip can show Start, Search, Task View and Task Manager, with Ctrl, Alt and Win keys. With Casement Host 1.3 or later the PC also sends its sound (PC Audio in the \(sessionPlace)) and fits its display to \(LocalDevice.this) unless you turn that off in its settings. Type Password is Mac-only."),
            FAQEntry("What do the dot and the small symbol on a computer mean?",
                     "The dot is how the computer answered just now: green is ready, orange means something needs doing (the words beside it say what, such as Needs pairing), red means its identity changed, and grey means it didn't answer. The symbol after its name is how this device last reached it: over Tailscale, on your local network, or at its private address. Under the name is what the computer is, as Casement Host on a Mac reports it once it has been updated (a PC shows PC for now). Its address and when you last connected are in \(infoTitle), from its menu."),
            FAQEntry("Can I choose a cover for a computer?",
                     "Yes. By default each computer shows its last screen from \(LocalDevice.this), kept here only (turn that off in Settings → Privacy & Security → Show Last Screen). To show a cover instead, \(listMenuAction) and choose Choose Cover…, or open its settings and pick Appearance → Cover. You can pick one of six drawn covers (in its own colors, or with Tint with Accent Color) or a photo from \(LocalDevice.this). Drawn covers sync with iCloud; a photo stays on \(LocalDevice.this) only and is deleted if you change covers or remove the computer."),
            FAQEntry("What's in \(infoTitle)?",
                     infoAnswer),
            FAQEntry("What happens when a computer doesn't answer?",
                     "Within a few seconds Casement says so by name, gives the likely reason (asleep or off, Tailscale off on this device, or Casement Host not running there) and offers Try Again, Check Connection, and on a Mac whose Screen Sharing answers, Log In. It keeps trying in the background and opens the session as soon as the computer answers."),
            FAQEntry("Why does it say Now on another device?",
                     "A computer shows its screen to one device at a time. Opening it on another device moves the screen there, and this one says where it went; Use Here takes it back. Sending files and checking whether a computer answers don't move it. It needs the newest Casement Host on the computer."),
            FAQEntry("Why did it ask me to pair?",
                     "Every device gets its own signing key. The first time you connect, Casement Host on the Mac or PC shows a way to prove it's really you: a pairing QR code to scan (on a Mac) and a six-digit pairing code to type over Tailscale; after that Casement Host remembers this device and connects straight away. A code works for ten minutes and stops working after five wrong tries, so if it's rejected, show a fresh one in Casement Host. Each code works once; Done withdraws it. On a Mac, three wrong codes in a row also pause pairing for five minutes, and ten lock it until someone at the Mac chooses Allow Pairing Again; devices already paired connect as usual.", picture: .pairing),
            siriEntry,
            FAQEntry("Does Casement work away from home?",
                     "Yes. Casement connects over Tailscale, so it works from any network — including cellular — as long as both the computer and this device are signed in to your Tailscale network. It also works over your own VPN with a Private Address."),
            FAQEntry("Can Casement connect without going through Tailscale?",
                     "Yes. At home, turn on Local and VPN Connections in Casement Host on the Mac and Local Network in Settings → Connection here, and Casement finds the Mac by itself. Over your own VPN (WireGuard, ZeroTier, a work VPN), add the Mac's address on that VPN as its Private Address in Edit Computer. Either way Casement encrypts the connection itself, with fresh keys each time. Windows PCs connect over Tailscale only for now."),
            FAQEntry("Why didn't it ask for a code?",
                     "When \(LocalDevice.this) is signed in to the same Apple Account as the Mac, with iCloud Keychain on, it pairs through your Apple Account: Casement Host keeps a secret in iCloud Keychain that only Casement can read, and \(LocalDevice.this) proves it has it. The Mac shows a notification each time, and its Settings › Devices says how each device paired. Turn it off there with Pair My Devices Automatically. A device you remove on the Mac needs a code or the QR code to pair again. A Windows PC always asks for the code."),
            FAQEntry("How do I pair without Tailscale?",
                     "Choose Pair a Device in Casement Host on the Mac and scan the pairing QR code with the Camera, or use Add Computer → Scan Pairing QR Code. On a Mac or Apple Vision Pro, choose Copy Link in Casement Host and paste it in Add Computer → Pairing Link. The link works once, for ten minutes; treat it like a key. The six-digit code works over Tailscale only."),
            FAQEntry("Can I use my public IP address or forward a port?",
                     "No. Casement Host refuses connections from the internet, so an open port can't expose your computer. Use Tailscale, or your own VPN with a Private Address. A VPN that gives out public IPv6 addresses won't work either; use its IPv4 or private IPv6 address."),
            FAQEntry("Why does Casement want a Tailscale key?",
                     "Only to read your device list, so it can offer your Macs and PCs by name instead of making you type IP addresses. The key is read-only, lives in this device's Keychain, and is sent only to api.tailscale.com. Adding computers by name or IP by hand works without one."),
        ] + leavingEntries),
        FAQSection("Windows PCs", [
            FAQEntry("Why can't I control Task Manager or administrator prompts?",
                     "Windows keeps administrator (UAC) prompts, the lock screen and apps that run as administrator, such as Task Manager, out of reach of ordinary apps, Casement Host included. In Casement Host on the PC, turn on General → Control administrator prompts and apps. Windows asks for permission once, at the PC, to install Casement Host Service, which lets this device see and answer those too. Programs running on the PC as you could also answer administrator prompts through it, so turn it on only if you need it. Without it, Casement asks before opening Task Manager and says when an app ignores you because it runs as administrator."),
            FAQEntry("Why can’t I see a Windows passkey prompt?",
                     "Windows or an app can hide a protected window from screen sharing, even with administrator access on. Finish the prompt at the PC, or try Esc to cancel it. Casement checks for a new picture when you return."),
            FAQEntry("Does turning administrator access off remove it?",
                     "Yes. Turning Control administrator prompts and apps off, or uninstalling Casement Host, removes Casement Host Service and its files after Windows asks for permission. If Windows cannot remove it, Casement Host restores the switch and shows an error."),
            FAQEntry("Why is my iPad called localhost on the PC?",
                     "Older versions of Casement Host for Windows used the generic name reported by Tailscale on some iPads. The updated one uses the device's Tailscale name instead. For an existing pairing, open Casement Host → Devices → the three dots → Rename device. The label changes on that PC only, without re-pairing."),
            FAQEntry("Can I unlock Windows or connect after a restart?",
                     "With Control administrator prompts and apps on in Casement Host, Casement shows the PC's lock screen and can unlock it: save the PIN or password you sign in with (Save Password… on the lock banner, or Edit Computer) and it's typed after \(PasswordConfirmation.biometryName ?? "your passcode"), by itself when you connect to a locked PC. If Remote Desktop left your session off the PC's screen, Casement Host brings it back to the lock screen first. Without that setting, unlock it at the PC. Either way, after a restart someone must sign in at the PC before Casement Host starts."),
            FAQEntry("Where is help for Casement Host for Windows?",
                     "The updated Casement Host for Windows includes Help & FAQ in its settings sidebar, covering pairing, devices, administrator access, files, audio, display fitting and updates. About offers logs and Report a problem."),
        ]),
        FAQSection("Controlling the Mac", controllingTheMac),
        FAQSection("Window Sharing", [
            FAQEntry("How do I open a window from a Mac?",
                     "Select a paired Mac. Choose Open a Window… \(openWindowPlace), then pick the window you want. On a Mac, move the pointer to the bottom edge. Drag the computer name to move the window or use the red Disconnect icon to leave the remote app open. The traffic lights in the picture belong to the remote app. You can leave a full-screen session running on another device. \(openWindowResizeNote) If Stage Manager puts the window aside, choose Bring Forward. If Casement Host can’t match the window through Accessibility, you can still watch in View Only. An idle window lets the Mac’s display sleep. Display sleep, locking the Mac, or closing, hiding or minimizing the window ends the session. Windows PCs share a full desktop."),
            FAQEntry("How do App Audio, clipboard, and files work in a window?",
                     "Turn on App Audio in \(appAudioPlace) to hear the app, including its other windows. It starts off for each window and pauses during App Lock. If Casement can't isolate its sound, reopen the app from Finder or the Dock. Use Copy, Cut, Paste or Send Clipboard to move text, rich text or images. Casement skips items marked private. \(windowFilesNote)"),
            FAQEntry("How do I share a window in a browser?",
                     "Choose Share a Window… from the Mac’s Casement Host menu. Pick a window, click Next and choose 1 hour, 1 day or 1 week. In Quick Setup, paste the private code from Casement Relay. For an existing HTTPS relay, choose Custom Server and enter its address and publisher key. Choose Create Link, then Copy Link. Casement doesn’t run a public server. Anyone with the link can watch that window, including new tabs or documents you open in it. One guest can join at a time without pairing. Use Stop Sharing or close the panel to end the link. Minimize the panel to keep sharing."),
            FAQEntry("Do I need a server for window sharing?",
                     "Open a Window connects paired devices directly. For a guest link, you can run Casement Relay on your own Mac or Windows PC with Tailscale. Confirm that you want a public viewer and approve Funnel if Tailscale asks. It may need an administrator and makes the computer’s Tailscale name public. Keep the relay open and the computer awake. Give the guest only the link, never your setup code."),
            FAQEntry("Which browsers can open a shared window?",
                     "Use a current version of Safari, Microsoft Edge, Google Chrome or Firefox. All four include JavaScript, Web Crypto and WebSockets. Guests need no app, account or Tailscale. Open the full HTTPS link in the browser itself. If it won’t open, allow JavaScript and check whether a content blocker or network rule blocks secure WebSockets."),
            FAQEntry("What can a browser guest do?",
                     "Every visit starts in View Only. Compare the six digits with your guest before choosing Allow Clicks…. They can then press supported buttons and links while your window is in front. Those controls can reveal another page, change content or delete it. Choose Stop Allowing Clicks to take that permission away. Guests can’t type, hear audio, use the clipboard, transfer files or see the rest of the desktop."),
        ]),
        FAQSection("Video & Displays", [
            FAQEntry("HEVC or H.264?",
                     "HEVC looks better at the same bandwidth and is the default. Choose H.264 only if something in the path can't decode HEVC."),
            FAQEntry("What does Virtual Display do?",
                     "Casement Host adds a display to the Mac shaped exactly like this device and makes it the Mac's main display, so the Mac's windows fit your screen instead of being letterboxed. It goes a minute after you leave. It's on until you turn it off for a Mac; then Casement streams the Mac's main display, which connects fastest. Older versions of Casement Host need BetterDisplay for it."),
            FAQEntry("Do I need BetterDisplay or MacWhisper?",
                     "No. Casement Host makes its own virtual display. Without MacWhisper, dictation is transcribed on this device, or on the Mac by Casement Host's optional built-in Parakeet model."),
            FAQEntry("The picture went soft for a moment.",
                     "Casement drops detail before it drops smoothness when the network narrows, then sharpens again within a second or two. Still images sharpen fastest because nothing is moving."),
        ]),
        FAQSection("Restarts & Locked Macs", [
            FAQEntry("What happens if my Mac restarts while I'm away?",
                     "Casement Host starts again once someone logs in (Start at Login, in its Settings → General), and this device reconnects on its own. To keep an idle Mac from going to sleep, turn on Keep This Mac Awake there too. With FileVault on, a restart stops at the FileVault unlock screen before macOS or Tailscale start, so nothing remote can reach the Mac until it's unlocked. To recover from afar, turn on Remote Login and keep a Tailscale subnet router on your home network (macOS 26 and later can unlock FileVault over SSH), or turn on automatic login on a Mac that never leaves home."),
            FAQEntry("Can Casement stop an accidental restart?",
                     "Yes. While a device is connected, Casement Host asks before the Mac restarts, shuts down, or logs out, including restarts started by Software Update, and you can cancel. Turn this off in Casement Host's Settings → Restart. It can't catch a crash, a power cut, or a restart forced from Terminal."),
            FAQEntry("Can I unlock a locked Mac?",
                     "Turn on Screen Sharing on the Mac and save its account name and password in Casement. Casement tries to unlock it when you connect. If you turn off Unlock Computers Automatically in Settings → Privacy & Security, \(typePasswordGesture) to unlock it. Screen Sharing stays connected but idle to help prevent an immediate relock. The Mac may lock again when you leave the session."),
            FAQEntry("How do I log in after a restart?",
                     "At the login window the Mac's own Tailscale isn't running yet, so Casement can't connect. Add the Mac's home network address (like 192.168.1.20) in its settings, keep a Tailscale subnet router at home (an always-on PC or Apple TV advertising your home network), then \(logInGesture) and choose Log In with Screen Sharing. Casement types your password there and tells you when the Mac is ready to connect. When you open a Mac that's waiting at its login window, Casement offers Log In to it right there and connects once it's ready. It doesn't offer that for an hour after Casement Host said it was quitting, or for a minute and a half after it last reached Casement Host, even after closing the session or Casement, because the Mac was logged in then and the password would go to whatever app is open."),
            FAQEntry("What does Restart Safely do?",
                     "It's in Casement Host's menu and settings, and it's offered when you restart while connected. You enter your Mac password once, FileVault unlocks by itself for that one restart, and the Mac comes back at the login window instead of the FileVault screen. From there, Log In with Screen Sharing gets you back in."),
        ]),
        FAQSection("Curtain", [
            FAQEntry("What does Curtain do?",
                     "It blacks out the computer's own screen and ignores its own keyboard and mouse while you work, so someone near it can't see or touch what you're doing. What you see in Casement stays the same. Turn it on in the \(sessionPlace), or in a computer's settings to have it on from the moment you connect. The computer's speakers still play, and the pointer may still show on a Mac's screen.", picture: .curtain),
            FAQEntry("How does Curtain end?",
                     "Turning it off lifts it straight away. A Mac locks itself a minute after your last device leaves, then lifts it, and someone at the Mac can press Control-Option-Command-L to lock it and lift it sooner. A PC stays curtained for your next connection, because a locked PC can't be unlocked from your device; pressing Windows-L at the PC locks it and lifts the curtain."),
        ]),
        FAQSection("Files, Sound & Clipboard", [
            FAQEntry("How do I send files?",
                     sendFilesAnswer),
            FAQEntry("Where do files end up?",
                     "On a Mac, in Downloads, or the folder chosen in Casement Host's Settings → Files; the Mac can show them in Finder or open them as they arrive. On a PC, in Downloads or the folder chosen in Casement Host's settings. Files from the computer land \(receivedFilesPlace). A transfer cut off by a dropped connection picks up where it stopped, and a file only appears once it has arrived whole."),
            FAQEntry("Can I hear the Mac's or PC's sound?",
                     "Yes. The computer's sound plays on \(LocalDevice.this) while you're connected (the computer keeps playing it too), until you turn off Mac Audio (PC Audio for a PC) in the control strip or the \(sessionPlace). Casement remembers the choice for each Mac and PC, and you can set it ahead of time in a computer's settings. A PC sends its sound with Casement Host 1.3 or later; an older one dims the button and says why."),
            FAQEntry("How does the clipboard work?",
                     clipboardAnswer, picture: .clipboard),
        ] + selectTextEntries),
        FAQSection("Privacy", [
            FAQEntry("Do pairings expire, and how do I remove an old device?",
                     "Pairings do not expire automatically. Remove a lost, sold or unused device in Casement Host → Settings → Devices on the computer. Removing it disconnects it and requires a new pairing code next time, even if it's on your Apple Account. Removing a computer from Casement doesn't unpair this device in Casement Host."),
            FAQEntry("Does my screen go through a server?",
                     "A paired session uses Tailscale’s encrypted tunnel or Casement’s own encryption on your home network or VPN. Tailscale may relay encrypted traffic. Browser links use the HTTPS server you choose. The server relays encrypted pictures and clicks and can see network addresses, the room ID, share duration, traffic sizes and timing. Choose an operator you trust because they supply the viewer code that runs in the guest’s browser. Casement has no ads, analytics or tracking. See the privacy policy in About."),
            FAQEntry("Does Casement Host connect to anything else?",
                     "Casement Host checks GitHub for its own updates about once a day, and downloads them from there. Nothing about you or your devices is sent, and each update is signed, so only a real release installs. You can turn it off in Casement Host's settings. On a Mac, if you turn on its built-in dictation model, that downloads from Hugging Face, and with Local and VPN Connections on, Casement Host announces itself to devices on your local network. When you start Share a Window… on a Mac, Casement Host opens an outbound HTTPS connection to your relay. Quick Setup uses Tailscale Funnel, which makes the relay’s Tailscale name public. Only Custom Server remembers the server address. Casement Host keeps keys in memory. The private setup code can remain in your terminal and clipboard. The Casement app downloads from Hugging Face only if you choose to download its own Parakeet model in Settings → Dictation."),
            FAQEntry("Can AI agents use my Mac?",
                     "Only if you turn on Let Agents Use This Mac in Casement Host → Settings → Agents (it's off). Each agent you connect gets its own token, and Casement Host listens for them on the Mac itself only. Agents see your screen and use your Mac with Casement Host's permissions, and what they see goes to their own AI provider; Casement sends nothing anywhere. They're kept out of password fields, password managers, security prompts and a locked Mac, anything you do pauses them, you answer their approvals here or on the Mac, and every call is logged on the Mac."),
            FAQEntry("Can someone else connect to my Mac or PC?",
                     "Native sessions accept only devices you have paired, using a key the computer has already trusted. Casement Host refuses inbound connections from the internet. With Local and VPN Connections on (Mac only), it also takes your home network and your own VPN, always encrypted by Casement. Separately, if you create a Share a Window… link in Casement Host on a Mac, anyone with that link can view that one window in a browser until it expires or you stop sharing."),
            FAQEntry("What does Casement store on this device?",
                     "Your saved computers (with any private address you added, and the model each one reported, such as MacBook Pro), the shortcuts you made (synced with your computers when iCloud sync is on) and preferences, plus keys in the Keychain: this device's identity and, if you added them, your Tailscale key, Mac account names and passwords, and PC PINs or passwords, readable only while this device is unlocked. Removing a computer forgets its saved secrets too. Unless you turn them off, it also keeps the last \(DictationHistory.limit) dictations you sent (Settings → Dictation) and a small picture of each computer's screen as you left it, for the list (Settings → Privacy & Security → Show Last Screen), both on this device only and never synced, as is any photo you chose as a computer's cover."),
            FAQEntry("Does Casement keep logs?",
                     "A short one, on \(LocalDevice.this) only: what Casement did, such as connecting, the route it took, and errors with their codes, without names, addresses, file names, clipboard or dictation text, codes or keys. It's at most 512 KB, never synced or backed up, and only leaves \(LocalDevice.this) in a report you send yourself (Settings → Report a Problem, where Show Report shows every line first). Clear Logs in Settings → Privacy & Security deletes it."),
            FAQEntry("What does iCloud sync share?",
                     "Your saved computers (their names, addresses, models and settings), their passwords, your Tailscale key, and the shortcuts you made — the things you'd otherwise set up again on each device. Passwords and keys go through iCloud Keychain, which is end-to-end encrypted. Each device keeps its own identity key, so a new device still pairs with the Mac once (without a code when the Mac's Pair My Devices Automatically is on: its secret is in your iCloud Keychain too, whether or not this setting is on). Turn it on in Settings → Privacy & Security."),
        ]),
        FAQSection("About Casement", [
            FAQEntry("Is Casement free?",
                     "Yes. Casement and Casement Host are free and open source, with no ads, subscriptions, or in-app purchases. The source code is on GitHub."),
            FAQEntry("What changed in the last update?",
                     "Settings → What's New (on a Mac, Help → What's New) lists what's new, improved and fixed in each version. After an update, Casement also shows the newest one once."),
            FAQEntry("Where can I get help or report a bug?",
                     "Settings → Report a Problem (on a Mac, Help → Report a Problem…; after a failed connection, the Report a Problem… button on its card). Say what happened, then share the report it makes, or choose Open an Issue and attach the report there. The report holds Casement's recent log, versions and settings, with names and addresses taken out; Show Report shows every line before you send it, and nothing leaves this device until you do. For connection problems, mention whether Tailscale shows both devices as connected."),
        ]),
    ]
}

extension HelpScreen {
    /// Where the rest of a session's settings are: the session panel on iPhone and iPad, the
    /// session menu on the Mac and Vision Pro (GLOSSARY.md).
    #if os(iOS)
    private static let sessionPlace = "session panel"
    #else
    private static let sessionPlace = "session menu"
    #endif
    private static let dictationHistoryEntry = FAQEntry(
        "Can I get back something I dictated?",
        "Yes. The clock in the dictation panel, or Dictation History… in the \(sessionPlace), lists the last \(DictationHistory.limit) dictations you sent, each with Copy and Send. They're kept on \(LocalDevice.this) only and never synced. Turn off Save Dictation History in Settings → Dictation to stop keeping them, which also deletes them.")

    /// Select Text (iPhone, iPad and Vision Pro; a Mac has its own tools for text in a window).
    #if os(macOS)
    private static let selectTextEntries: [FAQEntry] = []
    #else
    private static let selectTextEntries = [FAQEntry(
        "How do I copy text I can't select on the computer?",
        "Use Select Text, \(selectTextPlace). The computer's screen holds still and Live Text finds the text on it, a serial number in a dialog or the words in a picture: \(selectTextGesture) to select it, then Copy, and pinch to zoom in on small print. Nothing reaches the computer until you choose Done, and \(selectTextCopyNote) The text is read on \(LocalDevice.this); nothing is kept or sent anywhere. It needs a device with Live Text."
    )]
    #endif
    #if os(visionOS)
    private static let selectTextPlace = "in the session menu or the control strip"
    private static let selectTextGesture = "pinch and hold"
    private static let selectTextCopyNote = "what you copied stays on Apple Vision Pro; Send Clipboard sends it to the computer."
    #elseif os(iOS)
    private static let selectTextPlace = "under Files & Clipboard in the session panel, in the control strip if you add it there, or with Control-Option-Command-S on a keyboard"
    private static let selectTextGesture = "touch and hold"
    private static let selectTextCopyNote = "a button by the control strip then offers to send what you copied."
    #endif

    #if os(macOS)
    private static let siriEntry = FAQEntry("Can I connect from Siri, Shortcuts, or Spotlight?",
                                           "Yes. Say \"Connect to Studio Mac in Casement\" to Siri, search the Mac's name in Spotlight, or add the Connect to Mac action to a Shortcut. The Mac opens in a window of its own. If Casement is locked with Touch ID, the connection waits until you unlock.")
    private static let logInGesture = "select the Mac in the sidebar"
    private static let listMenuAction = "right-click a computer in the sidebar"
    private static let infoTitle = "Get Info"
    private static let infoAnswer = "Right-click a computer in the sidebar and choose Get Info for its live status, quick actions (Open a Window for a Mac, Send Files, and Check Connection), and its details: how it connects and is encrypted, its addresses, how and when this Mac paired, its identity, model, iCloud sync, and when you last connected. Check Connection tries every route at once — Local Network, Private Address, Tailscale, and Screen Sharing on a Mac — with round-trip times and a one-line summary."
    private static let openWindowPlace = "from the sidebar menu, Get Info, the Mac's page, or File → Open a Window…"
    private static let openWindowResizeNote = "On a Mac, a paired window normally has its own Dock icon and ⌘Tab entry. If macOS can’t start a separate instance, it opens inside Casement. Drag an edge to resize the original window when the app allows it."
    private static let appAudioPlace = "the toolbar or the Session menu"
    private static let windowFilesNote = "Drop files on the window or copy them in Finder and press ⌘V to send them to the other Mac’s receive folder. In Transfers or the arrival notice, drag a received filename into another window or click Copy."
    private static let leavingEntries: [FAQEntry] = [] // the Mac app isn't suspended when it's in the background
    private static let typePasswordGesture = "choose Type Password in the Session menu (⌃⌥⌘P)"
    private static let receivedFilesPlace = "in this Mac's Downloads folder"
    private static let sendFilesAnswer = "Drag files onto a session window or onto a Mac in the sidebar, or choose Send Files… in the Session menu (⌃⌥⌘U) or Send Files… on the Mac's page. Transfers keep going after you disconnect or close the window; Transfers… shows their progress."
    private static let clipboardAnswer = "Open Clipboard in the control strip or Session menu. Choose the remote Mac or PC to paste what’s already there, or This Mac to send and paste what you copied here. Send Clipboard (⌃⌥⌘V) transfers it without pasting. ⌘V still sends a new copy from this Mac before it pastes. In a screen session, copies arrive automatically. In an individual window, use ⌘C or ⌘X in the remote app to bring back a copy. Paste a Finder copy into the window with ⌘V to send a file, or choose Send Files."
    private static let controllingTheMac: [FAQEntry] = [
        FAQEntry("Which shortcuts go to the Mac?",
                 "In a screen session, ⌘Q, ⌘W, ⌘C and most other shortcuts go to the computer by default. Change this in Settings → Controls. When you open one Mac window, ⌘C still copies there and ⌘Q, ⌘W, ⌘H and ⌘M stay here. Hold ⌃⌥⌘ to reach Casement. Use ⌃⌥⌘W to disconnect and ⌃⌥⌘O to open another window."),
        FAQEntry("How do I send ⌘Tab or ⌘Space?",
                 "macOS keeps both shortcuts on this Mac. In a screen session, choose them from the Session menu’s Mac submenu, or put Spotlight in the control strip."),
        FAQEntry("Can I click Little Snitch alerts and other security prompts?",
                 "Sometimes. A Casement Host for Mac built for it clicks and types through a virtual mouse and keyboard that macOS treats like ones plugged into the Mac, and apps that ignore other remote-control input, such as Raycast, answer those. Whether Little Snitch's alerts do hasn't been confirmed yet. If one doesn't take a click, Little Snitch's Settings → Security → Allow GUI Scripting lets it through, but it lets every app on the Mac click its alerts."),
        FAQEntry("How do I right-click or scroll?",
                 "The same way as on this Mac: your mouse and trackpad buttons, gestures, and scrolling go straight through, and the other Mac's pointer follows yours inside the window."),
        FAQEntry("Why can't I type into a password box?",
                 "macOS turns on Secure Event Input whenever a password field has focus, at the lock screen, or when Terminal's Secure Keyboard Entry is on. While it's on, macOS drops keystrokes from apps, and Casement shows a banner. Your saved password still gets through: choose Type Password in the Session menu (⌃⌥⌘P) and Casement types it using the Mac's own Screen Sharing, which macOS allows. Anything else you type waits until the field loses focus."),
        FAQEntry("How does Type Password get into password fields?",
                 "Save the Mac's account name and password in its settings in Casement. When macOS is blocking ordinary typing, Casement signs in to the Mac's built-in Screen Sharing over Tailscale, types the password and Return, then disconnects. Turn on Screen Sharing in System Settings → General → Sharing and allow your account. The Mac may briefly show that someone is sharing its screen."),
        FAQEntry("Can I change the buttons in the control strip?",
                 "Yes. Go to Settings → Controls → Customize Control Strip to choose which buttons show and drag them into the order you want. To give one Mac its own set, choose Customize Control Strip… in the Session menu, or the Controls row in that Mac's settings. To stand the strip on end, choose Vertical in the Session menu or under Layout in Settings → Controls. Every control is also in the Session menu."),
        FAQEntry("Can I dictate to the Mac?",
                 "Yes. Choose Dictate in the Session menu (⌃⌥⌘D) or use the microphone in the control strip, speak, then Send (or Send + Return). Casement can transcribe on the other Mac with MacWhisper (using the model you've picked there) or with Casement Host's built-in Parakeet model, and the other Mac picks which in Casement Host Settings → Dictation; otherwise this Mac transcribes on its own, with Apple's speech recognition or with Parakeet if you download it in Settings → Dictation (handy for a PC, which has no engine of its own). Pause holds the recording while you think and Resume carries on. Choose the Mac or this one with Transcribe in Settings → Dictation. Audio is only used for that one transcript and isn't kept."),
        dictationHistoryEntry,
    ]
    #else
    #if os(visionOS)
    private static let siriEntry = FAQEntry("Can I connect from Siri, Shortcuts, or Spotlight?",
                                           "Yes. Say \"Connect to Studio Mac in Casement\" to Siri, search the Mac's name in Spotlight, or add the Connect to Mac action to a Shortcut. The Mac opens in a window of its own. If Casement is locked with Optic ID, the connection waits until you unlock.")
    private static let logInGesture = "pinch and hold the Mac in the list"
    private static let listMenuAction = "pinch and hold a computer in the list"
    private static let infoTitle = "Info"
    private static let infoAnswer = "Pinch and hold a computer in the list and choose Info for its live status, quick actions (Connect, Open a Window for a Mac, Send Files, and Check Connection), and its details: how it connects and is encrypted, its addresses, how and when this device paired, its identity, model, iCloud sync, and when you last connected. Check Connection tries every route at once — Local Network, Private Address, Tailscale, and Screen Sharing on a Mac — with round-trip times and a one-line summary."
    private static let openWindowPlace = "from its menu in the list or on its Info page"
    private static let openWindowResizeNote = "Each window opens in a window of its own on Apple Vision Pro."
    private static let appAudioPlace = "the session menu"
    private static let windowFilesNote = "Dropping files onto the window sends them to the remote Mac's receive folder, and files sent back land \(receivedFilesPlace)."
    private static let typePasswordGesture = "pinch Type Password (the key) in the control strip"
    private static let receivedFilesPlace = "in the Files app, under On My Apple Vision Pro › Casement › Received"
    private static let listMenuGesture = "pinch and hold"
    private static let leavingEntries: [FAQEntry] = []
    #else
    private static let leavingEntries = [
        FAQEntry("Does the session end when I switch apps?",
                 "Not straight away. With Picture in Picture on, Casement keeps a live window of the computer on screen (you can also start it from the session panel) until you close it, disconnect, or App Lock locks Casement. Otherwise, Casement keeps the connection for about 25 seconds after you leave (iOS decides exactly how long), with nothing sent from the computer's screen meanwhile, so coming back picks up where you were. Either way, anything you were holding down is let go and dictation stops. Change these in Settings → Connection."),
    ]
    private static let siriEntry = FAQEntry("Can I connect from Siri, Shortcuts, or a widget?",
                                           "Yes. Say \"Connect to Studio Mac in Casement\" to Siri, search the Mac's name in Spotlight, add the Connect to Mac action to a Shortcut or the Action button, put the Connect widget on your Home Screen, or add the Connect to Mac control to Control Center (it opens the Mac you used last). If Casement is locked with Face ID, the connection waits until you unlock.")
    private static let logInGesture = "long-press the Mac in the list"
    private static let listMenuAction = "long-press a computer in the list"
    private static let infoTitle = "Info"
    private static let infoAnswer = "Long-press a computer in the list and choose Info for its live status, quick actions (Connect, Open a Window for a Mac, Trackpad & Keyboard, Send Files, and Check Connection), and its details: how it connects and is encrypted, its addresses, how and when \(LocalDevice.this) paired, its identity, model, iCloud sync, and when you last connected. Check Connection tries every route at once — Local Network, Private Address, Tailscale, and Screen Sharing on a Mac — with round-trip times and a one-line summary."
    private static let openWindowPlace = "from its menu in the list or on its Info page"
    private static let openWindowResizeNote = "Tap Resize to Fit in the session panel to size the remote Mac window to \(LocalDevice.this) when that app allows resizing."
    private static let appAudioPlace = "the session panel"
    private static let windowFilesNote = "Dropping files onto the window sends them to the remote Mac's receive folder, and files sent back land \(receivedFilesPlace)."
    private static let typePasswordGesture = "tap Type Password (the key) in the control strip"
    private static let receivedFilesPlace = "in the Files app, under On My iPad (or On My iPhone) › Casement › Received"
    private static let listMenuGesture = "long-press"
    #endif
    #if os(visionOS)
    private static let sendFilesAnswer = "Use Send Files in the control strip, drop files onto the computer's screen, or choose Send Files… when you \(listMenuGesture) a computer in the list, without opening its screen at all. You can also pick Casement from Open In or the share sheet in another app. Transfers keep going after you disconnect, and if you leave Casement partway through, anything that pauses picks up where it stopped when you come back. Transfers in the \(sessionPlace) shows their progress."
    #else
    private static let sendFilesAnswer = "Use Send Files in the control strip to choose files or photos, pick Send Files… or Send Photos… in the session panel, in Transfers, or when you \(listMenuGesture) a computer in the list (without opening its screen at all), or drop files onto the computer's screen. You can also pick Casement from Open In or the share sheet in another app. Transfers keep going after you disconnect, and if you leave Casement partway through, anything that pauses picks up where it stopped when you come back. Transfers in the \(sessionPlace) shows their progress."
    #endif
    #if os(visionOS)
    private static let clipboardAnswer = "Open Clipboard in the control strip or session menu. Choose the Mac or PC to paste what’s already there, or This Apple Vision Pro to send and paste what you copied here. Send Clipboard transfers it without pasting. In a screen session, copies arrive automatically. In an individual window, use ⌘C or ⌘X in the remote app to bring back a copy. For files, use Send Files."
    #else
    private static let clipboardAnswer = "Open Clipboard in the control strip or Files & Clipboard in the session panel. Choose the Mac or PC to paste what’s already there, or \(LocalDevice.thisCapitalized) to send and paste what you copied here. Send Clipboard transfers it without pasting. In a screen session, copies arrive automatically. In an individual window, use ⌘C or ⌘X in the remote app to bring back a copy.\n\nWhen you return from another app, Casement can offer to send your new copy. It reads the contents only when you choose to send or paste from \(LocalDevice.this). Change the offer or paste permission in Settings → Connection → Clipboard. For files, use Send Files."
    #endif
    #if os(visionOS) // look and pinch always points absolutely
    private static let touchEntries: [FAQEntry] = []
    #else
    private static let touchEntries: [FAQEntry] = [
                FAQEntry("Trackpad or Direct Touch?",
                         "Trackpad moves the pointer relative to your finger, like a laptop trackpad — better for precision on a big desktop. Direct Touch, the default, puts the pointer exactly where you tap; swipe with one finger to scroll, or touch and hold to drag (turn off One-Finger Scroll in Direct Touch to drag with a swipe instead). Switch with Touch in the session panel or in Settings → Controls, where a small picture of each shows the difference. While a mouse or trackpad is connected, your fingers touch directly whichever you choose; turn off Direct Touch with a Mouse or Trackpad to keep Trackpad."),
                FAQEntry("How do I right-click or middle-click?",
                         "Two-finger tap is a right-click and three-finger tap is a middle-click. Holding a finger still picks up what's under the pointer to drag it, or, with Settings → Controls → Touch and Hold set to Secondary Click, right-clicks. With a mouse or trackpad attached, the real buttons work, including dragging with the right or middle button held. Settings → Controls → Mouse can give a mouse's middle and side buttons a shortcut instead, like Mission Control. On a Mac with macOS 27 or a Windows PC with the newest Casement Host, Native Touch hands your fingers straight to the computer itself: touch and hold for the menu (or tap ⌃ on the control strip, then tap), scroll natively, drag a window by its title bar, and pinch to zoom."),
                FAQEntry("How do I switch apps on the Mac?",
                         "Tap Apps in the control strip (the small stack of icons) to see every app open on the Mac, the one in front marked with a dot. Tap one to bring it forward, or touch and hold it to hide or quit it. If you've taken Apps off the strip, it's in the \(sessionPlace) too. To have each window you switch to fill the Mac's screen, turn on Fill Windows in the \(sessionPlace) or the Mac's settings in Casement; Casement Host puts the windows back when you turn it off or disconnect."),
                FAQEntry("Why doesn't the keyboard come up when I tap a text field?",
                         "Casement opens the keyboard when the Mac says your tap landed in a text field, unless a keyboard is attached. Chrome, Slack, VS Code and other apps built on Chromium or Electron don't tell macOS where their text fields are, so tap the keyboard button in those. Turn it off in Settings → Controls → Show Keyboard for Text Fields."),
                FAQEntry("Can I use a monitor or TV?",
                         "Yes. During a session, plug this device into a display or choose a TV in Screen Mirroring: the computer fills the display at its own shape and size (with Virtual Display on for a Mac), and this device becomes its trackpad and keyboard. Unplug it and the picture comes back. A hardware keyboard types and hides the on-screen keys; on iPad a mouse moves the computer's pointer. Turn it off in Settings → External Display. An iPad that extends its desktop with Stage Manager doesn't need this: drag the session's window onto the display."),
                FAQEntry("What does Trackpad & Keyboard do?",
                         "It turns \(LocalDevice.this) into a Mac or PC's trackpad and keyboard with no picture — handy when you can already see the computer's display, or while watching it on an iPad. Long-press a computer in the list and choose Trackpad & Keyboard (it's on its Info page too) to show a trackpad, a keyboard, or both. Both puts a full-width trackpad above the keyboard, even on a landscape iPad. Collapse the controls in Trackpad mode to use the whole pad. Portrait iPhone defaults to System Keyboard (with QuickPath swipe typing, autocorrect, and Casement's modifier and shortcut row above it), while wider screens default to Mac Keys (or PC Keys). With System Keyboard on iPad, Escape and the modifier keys lead the controls at the top. Tap the selected Keyboard or Both button again, hold either button, or open the session panel to switch styles. A hardware keyboard works through it, and on iPad a mouse does too. It doesn't take the screen away from another device."),
                FAQEntry("Can I use a mouse with my iPhone?",
                         "Yes, through AssistiveTouch. Settings → Controls → Mouse → Set Up a Mouse on iPhone walks through the four switches, and lists what each button does in a session."),
                FAQEntry("What do three-finger swipes do?",
                         "In Trackpad mode they work as on a Mac's own trackpad: swipe three fingers left or right to move between Spaces, up for Mission Control, and down for the front app's windows. On a PC the same swipes move between desktops, open Task View, and show the desktop. They also work on the trackpad half of an iPhone folded like a laptop. Turn them off in Settings → Controls → Three-Finger Swipes."),
    ]
    #endif
    private static let controllingTheMac: [FAQEntry] = touchEntries + [
                FAQEntry("How does it work on Apple Vision Pro?",
                         "Each Mac opens in its own window that keeps the Mac's shape as you resize it, with the controls in a bar underneath. Look at something and pinch to click, pinch and drag to drag, and pinch and hold to right-click. A paired keyboard or trackpad works as it does on iPad."),
                FAQEntry("How do I send ⌘Tab or ⌘Space from a keyboard?",
                         "iPadOS keeps ⌘Tab and ⌘Space for itself. In a Mac's Edit Computer settings, turn on ⌥Tab and ⌥Space Send ⌘Tab and ⌘Space so Option stands in for ⌘ with Tab or Space on a hardware keyboard. Option with any other key stays Option."),
                FAQEntry("Unicode Text or Keystrokes for the keyboard?",
                         "Unicode Text sends exactly the characters you type, including emoji, accents, and dictation. Keystrokes sends real key presses using a US layout, which terminals, games, and virtual machines need. Hardware keyboards always send keystrokes."),
                FAQEntry("Why can't I type into a password box?",
                         "macOS turns on Secure Event Input whenever a password field has focus, at the lock screen, or when Terminal's Secure Keyboard Entry is on. While it's on, macOS drops keystrokes from apps, and Casement shows a banner. Your saved password still gets through: tap Type Password and Casement types it using the Mac's own Screen Sharing, which macOS allows. Anything else you type waits until the field loses focus."),
                FAQEntry("How does Type Password type into password fields?",
                         "Save your Mac's account name and password in the Mac's settings in Casement. When macOS is blocking ordinary typing, Type Password signs in to the Mac's built-in Screen Sharing over Tailscale, types the password (and Return, unless you turn off Press Return After Typing Passwords in Settings → Privacy & Security), then disconnects. Turn on Screen Sharing in System Settings → General → Sharing and allow your account. The Mac may briefly show that someone is sharing its screen."),
                FAQEntry("Can I change the buttons in the control strip?",
                         "Yes. Go to Settings → Controls → Customize Control Strip to choose which buttons show and drag them into the order you want; Siri, which starts Siri on a Mac, is one you can add, and so is any shortcut of your own. To give one Mac its own set, open Customize Control Strip… from the session panel's Controls, or the Controls row in that Mac's settings. On iPhone and iPad, turn off Collapse Automatically in Settings → Controls to keep the strip open while typing or using Live Mic. On an iPhone held upright the strip starts as a column along the side. To change that, choose Horizontal or Vertical in the session panel's Controls, or under Layout in Settings → Controls. Disconnect is in the session panel, and you can add it back. While the keyboard is up on iPhone, the strip steps aside and the row above the keyboard has esc, ⌃ ⌥ ⇧ ⌘, the app keys, and the button that puts the keyboard away."),
                FAQEntry("Can I make my own keyboard shortcuts?",
                         "Yes. In Settings → Controls → Shortcuts, tap Add Shortcut, then press the keys on an attached keyboard or pick the modifiers and a key. Give it a name and a symbol, and choose whether it's for every app or one app on the Mac. Add them in Customize Control Strip. Turn on Keep When Collapsed for up to two shortcuts to keep them in reach. A shortcut goes to the computer exactly as written; on a PC, ⌘ is the Windows key. With iCloud sync on, your shortcuts are on every device."),
                FAQEntry("What are App Keys?",
                         "A row of shortcuts for the app in front on the Mac, which changes as you switch apps: back, forward, reload and the address bar in Safari, Chrome, Arc and Firefox, and a handful each for Finder, Mail, Messages, Notes, Xcode, VS Code, Terminal, Slack and Preview, then your own shortcuts for that app and for every app. Open it with App Keys in the control strip (the front app's icon), or bring up the keyboard on iPhone. Touch and hold a key to change it, or + to add one for that app. A PC doesn't say which app is in front, so it shows only your shortcuts."),
                FAQEntry("How do App Mode and pinned Mac apps work?",
                         "App Mode keeps a full Mac screen session open while following one app, turning Fill Windows on automatically and letting you switch apps in place: \(LocalDevice.tap) the app's name at the top of the session panel, or use the Apps rail. Menu Bar in the session panel shows the Mac's menu bar, and Full Desktop leaves App Mode. Open a Window… opens a separate window session instead. With a current Casement Host on the Mac, you can pin an app from the Apps rail or session panel to launch it from the row of icons above your computers in Casement, Home Screen widgets, Quick Actions, or Shortcuts, and use Add to Home Screen to place it on your Home Screen or iPad Dock."),
                FAQEntry("What does Fill Windows do?",
                         "On iPhone and iPad, Fill Windows resizes each Mac window you bring forward to fill the screen below the menu bar, clear of the Dock and, on wider displays, the Stage Manager strip. Turn it on in the session panel. App Mode always fills, so the switch isn't shown there. Casement Host puts windows back when you turn it off or leave the session."),
                FAQEntry("What are Prompt Loupe and Zoom to Area?",
                         "When a permission or password prompt appears on the Mac, Prompt Loupe zooms in on its location without reading its text (turn off auto-zoom in Settings → Controls). When macOS confirms a password field is focused, Fill Password types your saved password without pressing Return so you can tap Always Allow, while Fill & Return submits right away. Zoom Out goes back to the whole screen. For any other part of the screen, choose Zoom to Area under Controls in the session panel and \(LocalDevice.tap) where you want to zoom without clicking the Mac."),
                FAQEntry("What's in the session panel?",
                         "The ⋯ button at the end of the control strip opens it: the computer and how it's connected (tap that line for every figure, and it says when the picture is lower until the connection improves), big buttons for the computer's sound, Dictate, Live Mic, Trackpad or Direct Touch, Curtain, and the keyboard, then Display and Quality. While the display is fitted to this device, drag the Display Size slider or tap Larger Text, Default or More Space below it. Casement remembers the size for each computer. Scroll to the bottom for Disconnect."),
                FAQEntry("Can I dictate to the Mac?",
                         "Yes. Tap the microphone in the control strip, speak, then Send (or Send + Return). Casement can transcribe on the Mac with MacWhisper (using the model you've picked there) or with Casement Host's built-in Parakeet model, and the Mac picks which in Casement Host Settings → Dictation; otherwise this device transcribes on its own, with Apple's speech recognition or, on iPhone, iPad and Mac, with Parakeet if you download it in Settings → Dictation (handy for a PC, which has no engine of its own). The microphone button on the dictation panel mutes and unmutes without losing your words, the language button picks what you're speaking (remembered on this device), and Undo, right after Send, takes the text back off the computer and back into the panel to fix. Choose the Mac or this device with Transcribe in Settings → Dictation. Audio is only used for that one transcript and isn't kept."),
                FAQEntry("Can I use this device's microphone live in apps on my Mac or PC?",
                         "Yes. In a desktop session, open the session panel (⋯) and tap Live Mic. On a Mac, your microphone streams live into Casement Microphone—install it once in Casement Host Settings → Dictation, then choose it in the app, or turn on Switch Default Input While Connected there. On a PC, choose a virtual cable in Casement Host Settings → General → Live microphone, then choose its other end as the microphone in your app. Live Mic can start and stop automatically when apps use Casement Microphone, VB-CABLE or Steam Streaming Microphone. Turn that off with Auto-Start Live Mic in Settings → Dictation. If you press Stop, it stays off until an app starts listening again. While Live Mic is active, a pill with a level meter, Mute, and Stop stays at the top of the screen. Live Mic stops automatically if you leave Casement, enter Picture in Picture, lock the app, start dictation, or disconnect."),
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
    /// A picture shown above the answer.
    var picture: FAQPicture?
    var id: String { question }
    init(_ question: String, _ answer: String, picture: FAQPicture? = nil) {
        self.question = question
        self.answer = answer
        self.picture = picture
    }

    func matchRank(_ words: [String], phrase: String) -> Int? {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        if question.range(of: phrase, options: options) != nil { return 2 }
        if answer.range(of: phrase, options: options) != nil { return 1 }
        let text = question + " " + answer
        return words.allSatisfy { text.range(of: $0, options: options) != nil } ? 0 : nil
    }
}

enum FAQPicture {
    case clipboard, pairing, curtain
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
            VStack(alignment: .leading, spacing: 10) {
                switch entry.picture {
                case .clipboard: ClipboardPicture(host: .mac)
                case .pairing: PairingPicture(host: .mac)
                case .curtain: CurtainPicture(isOn: true, host: .mac)
                case nil: EmptyView()
                }
                Text(entry.answer)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        } label: {
            Text(entry.question).font(.body)
        }
    }
}

/// The app's icon at `size` points, for About and the top of Settings.
struct CasementIconImage: View {
    var size: CGFloat = 96

    var body: some View {
        Group {
            #if os(macOS)
            Image(nsImage: NSApplication.shared.applicationIconImage).resizable()
            #else
            if let icon = Bundle.main.primaryIconName, let image = UIImage(named: icon) {
                Image(uiImage: image).resizable()
            } else {
                // The icon's own drawing: the mark on its pale ground.
                ZStack {
                    Color.casementIconBackground
                    CasementMark().padding(size * 0.16)
                }
            }
            #endif
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.23, style: .continuous))
        .shadow(color: .black.opacity(size > 70 ? 0.18 : 0.1), radius: size / 8, y: size / 16)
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
/// Settings → Dictation: the optional Parakeet model for this device. One row holds
/// its state, its size and the one thing to do with it; nothing is fetched until Download.
private struct OnDeviceParakeetSection: View {
    private let parakeet = OnDeviceParakeet.shared
    @State private var isConfirmingMeteredDownload = false

    var body: some View {
        Section {
            LabeledContent("Parakeet") { modelRow }
                .settingsAnchor("Parakeet")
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
            Text("Parakeet on \(LocalDevice.thisCapitalized)")
        } footer: {
            Text("Transcribes English and 24 other European languages on \(LocalDevice.this) in place of Apple's speech recognition. It's about \(downloadSize), downloaded from Hugging Face only when you \(LocalDevice.tap) Download.")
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
