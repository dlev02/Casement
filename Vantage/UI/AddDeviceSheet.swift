import SwiftUI
import VantageCore

/// Adds or edits a computer by its Tailscale name or IP, and optionally the private address
/// where it answers on the person's own VPN or home network (tested on Save).
///
/// A PC (known once its host has answered) gets "⌘ Acts as Ctrl" instead of the Mac-only
/// codec setting (its host sends H.264), and a PIN or password alone where a Mac has an account
/// name, password and home address for Screen Sharing. Both get the display toggle (`useVirtualDisplay`): a virtual
/// display on a Mac, a matching display mode on a PC.
struct AddDeviceSheet: View {
    @Environment(DeviceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var existing: SavedDevice?
    /// A pairing link opened from outside (the Camera, a pasted `vantage://` link): the sheet opens
    /// filled in from it.
    var pairingLink: PairingLink?
    /// The link this new computer pairs with: it carries the computer's key, pinned before Casement
    /// connects, and the one-time secret the connection proves it saw.
    @State private var link: PairingLink?
    /// Which saved computer the link is for, decided once when it arrives (`PairingLinkMatch`).
    @State private var linkMatch: PairingLinkMatch = .new
    /// A known computer's link carries a private address it lacks: the person may add it.
    @State private var addsPrivateAddress = false
    @State private var scanning = false
    @State private var linkProblem: String?
    @State private var name = ""
    @State private var host = ""
    @State private var port = String(VantageProtocol.defaultPort)
    @State private var codec: VideoCodec = .hevc
    @State private var quality: QualityPreset = .auto
    @State private var naturalScroll = true
    /// What the toggle showed when the sheet opened: changing it makes it the person's choice.
    @State private var initialNaturalScroll = true
    @State private var useVirtualDisplay = true
    /// What the display toggle showed when the sheet opened: changing it makes it the person's choice.
    @State private var initialUseVirtualDisplay = true
    @State private var playAudio = true
    /// What the sound toggle showed when the sheet opened: changing it makes it the person's choice.
    @State private var initialPlayAudio = true
    @State private var curtain = false
    @State private var fillWindows = false
    @State private var password = ""
    /// The password as the Keychain had it: showing that one asks for Face ID first.
    @State private var savedPassword = ""
    @State private var saveError: String?
    @State private var username = ""
    @State private var homeAddress = ""
    /// Where Casement Host answers without Tailscale (`SavedDevice.privateAddress`).
    @State private var privateAddress = ""
    /// Save tests a new private address first (`PrivateAddressTest`).
    @State private var addressTest: AddressTest = .idle
    @State private var commandSendsControl = true
    @State private var optionTabSendsCommand = false
    /// Save clears the remembered host key.
    @State private var forgetsIdentity = false
    /// Kept here and saved with the rest, so Cancel also discards a controls change.
    @State private var controlStrip: ControlStripLayout?
    /// Per-computer Tracking Speed & Scrolling Speed overrides (nil = use Controls default).
    @State private var trackpadSensitivity: Double?
    @State private var scrollSpeed: Double?
    @State private var validationError: String?
    /// This device's Connect When Casement Opens choice (never synced), applied on save.
    @State private var connectsAtLaunch = false
    /// The saved computer as the fields were last filled from it: they are filled once, and a field
    /// left alone follows a change made elsewhere meanwhile (`follow(_:)`), so a session opening
    /// over the sheet never puts back what was typed.
    @State private var filledFrom: SavedDevice?
    /// The cover picker over this sheet (an existing computer only; it saves on its own Done).
    @State private var choosingCover = false
    /// The Mac's Customize Control Strip sheet over this one (where iOS pushes it).
    @State private var editingControls = false

    var body: some View {
        SheetStack(verbatim: title) {
            Group {
                switch linkMatch {
                case .known(let device) where existing == nil: knownComputerForm(device)
                case .identityChanged(let device) where existing == nil: changedIdentityForm(device)
                case .unpaired(let device) where existing == nil: unpairedComputerForm(device)
                default: computerForm
                }
            }
            #if os(iOS)
            .navigationSubtitle(sessionEndingNote)
            .sheet(isPresented: $scanning) {
                PairingCodeScanner { use($0) }
            }
            #endif
            #if os(macOS)
            .formStyle(.grouped)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { confirmButton }
            }
            .onAppear {
                // Again whenever the sheet comes back into the window (a session opened over it
                // and closed): only the first fills the fields.
                if filledFrom == nil { populate() }
                if let pairingLink, link == nil { use(pairingLink, animated: false) }
            }
            .onChange(of: savedNow) { _, fresh in if let fresh { follow(fresh) } }
            .sheet(isPresented: $choosingCover) {
                if let device = savedNow ?? existing { ComputerCoverPicker(device: device) }
            }
            #if os(macOS)
            // A Mac sheet pushes nothing (`SheetStack`): the controls come up over this one.
            .sheet(isPresented: $editingControls) {
                SheetStack("Customize Control Strip", subtitle: controlStripName) {
                    ControlStripEditor(macName: controlStripName, platform: platform, layout: $controlStrip)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button("Done") { editingControls = false } }
                        }
                }
                .frame(minWidth: 460, idealWidth: 520, minHeight: 520, idealHeight: 640)
            }
            #endif
            .offersHostDownloadThroughHandoff(existing == nil)
            .alert("Couldn't Save the Password", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(saveError ?? "")
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 520, minHeight: 520, idealHeight: 640)
        #endif
    }

    /// Who the controls are for, in Customize Control Strip.
    private var controlStripName: String { name.isEmpty ? "This \(hostNoun.name)" : name }

    private var title: String {
        if existing != nil { return "Edit Computer" }
        switch linkMatch {
        case .known(let device), .identityChanged(let device), .unpaired(let device): return device.name
        case .new: return "Add Computer"
        }
    }

    /// The computer whose session is on screen under this sheet, if any (iPhone and iPad).
    private var openSessionDevice: SavedDevice? {
        #if os(iOS)
        VisibleSessionCover.deviceID.flatMap { id in store.devices.first { $0.id == id } }
        #else
        nil
        #endif
    }

    /// Pairing or connecting to another computer ends the session under this sheet: said before
    /// the tap, not discovered after it.
    private var sessionEndingNote: String {
        guard existing == nil, link != nil, let open = openSessionDevice else { return "" }
        switch linkMatch {
        case .known(let device) where device.id == open.id, .identityChanged(let device) where device.id == open.id,
             .unpaired(let device) where device.id == open.id: return ""
        default: return "Ends your session with \(open.name)"
        }
    }

    @ViewBuilder private var confirmButton: some View {
        switch linkMatch {
        case .known(let device) where existing == nil:
            if openSessionDevice?.id == device.id {
                Button("Done") { keepKnown(device, connecting: false) }
            } else {
                Button("Connect") { keepKnown(device, connecting: true) }
            }
        case .identityChanged where existing == nil:
            EmptyView() // the form's own button: replacing an identity is never the default action
        case .unpaired(let device) where existing == nil:
            Button(openSessionDevice == nil || openSessionDevice?.id == device.id ? "Pair" : "Pair and Connect") { pairSaved(device) }
        default:
            Button(link == nil ? "Save" : openSessionDevice == nil ? "Pair" : "Pair and Connect") { save() }
                .disabled(name.isEmpty || host.isEmpty || addressTest == .testing)
        }
    }

    /// A link for a computer already saved under the link's key: nothing new to add but perhaps an
    /// address, offered rather than written.
    private func knownComputerForm(_ device: SavedDevice) -> some View {
        Form {
            Section {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Already added")
                        Text(DeviceIdentity.fingerprint(of: device.hostPublicKey ?? Data()))
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green).accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("addComputer.alreadyAdded")
            }
            if let link, let address = PairingLinkMatch.newPrivateAddress(in: link, for: device) {
                Section {
                    Toggle(isOn: $addsPrivateAddress) {
                        Text("Add Private Address")
                        Text(address)
                    }
                    .accessibilityIdentifier("addComputer.addPrivateAddress")
                }
            }
        }
    }

    /// A link for a computer already saved at the link's address that has never connected: pairing
    /// gives it the link's identity and keeps its name and choices, rather than adding another card.
    private func unpairedComputerForm(_ device: SavedDevice) -> some View {
        Form {
            Section {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Verified from the pairing link")
                        if let link {
                            Text(DeviceIdentity.fingerprint(of: link.hostPublicKey))
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green).accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("addComputer.pairsSaved")
            }
            if let link, let address = PairingLinkMatch.newPrivateAddress(in: link, for: device) {
                Section {
                    Toggle(isOn: $addsPrivateAddress) {
                        Text("Add Private Address")
                        Text(address)
                    }
                    .accessibilityIdentifier("addComputer.addPrivateAddress")
                }
            }
        }
    }

    /// A link for a computer saved at the link's address under another key. Replacing the key is
    /// the person's choice, made here with the reason in front of them, and it happens only once
    /// the computer proves the link's key and secret.
    private func changedIdentityForm(_ device: SavedDevice) -> some View {
        Form {
            Section {
                Label {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(device.name)'s identity has changed")
                            .font(.headline)
                        Text("This link carries a new identity for \(device.name). Use it only if Casement Host was reinstalled or reset there and this link came from its screen.")
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "exclamationmark.shield.fill").foregroundStyle(.orange).accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
                LabeledContent("Saved Identity") {
                    Text(DeviceIdentity.fingerprint(of: device.hostPublicKey ?? Data())).font(.footnote.monospaced())
                }
                if let link {
                    LabeledContent("New Identity") {
                        Text(DeviceIdentity.fingerprint(of: link.hostPublicKey)).font(.footnote.monospaced())
                    }
                }
            }
            Section {
                Button("Replace Identity and Pair") { replaceIdentity(of: device) }
                    .accessibilityIdentifier("addComputer.replaceIdentity")
            }
        }
    }

    private var computerForm: some View {
        Form {
            if existing == nil {
                pairingLinkSection
            }
            // What the computer is and how to reach it.
            Section("Computer") {
                TextField("Name", text: $name, prompt: Text("Required"))
                    #if canImport(UIKit)
                    .multilineTextAlignment(.trailing)
                    .labeledRow("Name")
                    #endif
                // Two addresses now, so each row says which it is, as Wi-Fi's manual IP rows do.
                addressField("Tailscale Address", text: $host, prompt: "Name or IP")
                addressField("Private Address", text: $privateAddress, prompt: "Optional")
                    .accessibilityIdentifier("editComputer.privateAddress")
                    .onChange(of: privateAddress) { addressTest = .idle }
                privateAddressStatus
                TextField("Port", text: $port)
                    #if canImport(UIKit)
                    .keyboardType(UIKeyboardType.digits)
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.trailing)
                    .labeledRow("Port")
                    #endif
                    // Digits only, at most five (a port is 1 to 65535; the check below says so past that).
                    .onChange(of: port) { _, typed in
                        let kept = String(typed.filter(\.isASCII).filter(\.isNumber).prefix(5))
                        if kept != typed { port = kept }
                    }
                if let validationError {
                    Text(validationError).foregroundStyle(.red)
                }
                Toggle("Connect When Casement Opens", isOn: $connectsAtLaunch)
                    .accessibilityIdentifier("editComputer.connectAtLaunch")
            }

            if let device = savedNow ?? existing {
                // How the computer looks in the list.
                Section("Appearance") {
                    Button { choosingCover = true } label: {
                        LabeledContent("Cover", value: (device.cover ?? .lastScreen).label)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("editComputer.cover")
                }
            }

            // What Casement shows of the computer, and how.
            Section {
                DisplayFitPicture(isOn: useVirtualDisplay, host: hostNoun)
                    .listRowSeparator(.hidden)
                Toggle(isPC ? "Fit Display" : "Virtual Display", isOn: $useVirtualDisplay)
                    .accessibilityIdentifier("editComputer.fitDisplay")
                Picker("Quality", selection: $quality) {
                    ForEach(QualityPreset.offered, id: \.self) { preset in
                        Text(preset.label).tag(preset)
                    }
                }
                if !isPC {
                    Picker("Codec", selection: $codec) {
                        Text("HEVC").tag(VideoCodec.hevc)
                        Text("H.264").tag(VideoCodec.h264)
                    }
                }
            } header: {
                Text("Display")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(isPC
                         ? "The PC's display goes back to how it was when you leave."
                         : "Off shows the Mac's main display, which connects fastest.")
                    Text(quality.summary)
                    if !isPC, codec == .h264 {
                        Text("HEVC looks sharper on the same connection; use H.264 only if the screen doesn't show.")
                    }
                }
            }

            // What happens on the computer while connected.
            Section {
                AudioPicture(isOn: playAudio, host: hostNoun)
                    .listRowSeparator(.hidden)
                Toggle("Play \(hostNoun.name) Audio", isOn: $playAudio)
                    .accessibilityIdentifier("editComputer.playAudio")
                CurtainPicture(isOn: curtain, host: hostNoun)
                    .listRowSeparator(.hidden)
                Toggle("Curtain", isOn: $curtain)
                    .accessibilityIdentifier("editComputer.curtain")
                #if os(iOS)
                if !isPC {
                    Toggle("Fill Windows", isOn: $fillWindows)
                }
                #endif
            } header: {
                Text("While Connected")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(isPC
                         ? "Curtain stays up until you turn it off, or someone presses Windows-L at the PC."
                         : "A minute after you leave, the Mac locks and Curtain lifts; ⌃⌥⌘L at the Mac does it at once.")
                    #if os(iOS)
                    if !isPC {
                        Text("Fill Windows makes each window you switch to fill the Mac's screen, and puts it back when you leave.")
                    }
                    #endif
                }
            }

            // How this device's input reaches the computer.
            Section {
                #if !os(macOS) // a Mac's own mouse and trackpad already scroll the way it's set up
                Toggle("Natural Scrolling", isOn: $naturalScroll)
                #endif
                #if os(iOS)
                NavigationLink {
                    ComputerSpeedSettings(name: controlStripName,
                                          trackpadSensitivity: $trackpadSensitivity,
                                          scrollSpeed: $scrollSpeed)
                } label: {
                    LabeledContent("Speeds", value: trackpadSensitivity == nil && scrollSpeed == nil ? "Default" : "Custom")
                }
                .accessibilityIdentifier("editComputer.speeds")
                #endif
                if isPC {
                    Toggle("⌘ Acts as Ctrl", isOn: $commandSendsControl)
                }
                #if !os(macOS) // iPadOS keeps ⌘Tab and ⌘Space; a Mac client's keyboard isn't remapped
                if !isPC {
                    Toggle("⌥Tab and ⌥Space Send ⌘Tab and ⌘Space", isOn: $optionTabSendsCommand)
                }
                #endif
                #if os(macOS)
                LabeledContent("Control Strip") {
                    HStack(spacing: 10) {
                        Text(controlStrip == nil ? "Default" : "Custom")
                            .foregroundStyle(.secondary)
                        Button("Customize…") { editingControls = true }
                            .accessibilityIdentifier("editComputer.controlStrip")
                    }
                }
                #else
                NavigationLink {
                    ControlStripEditor(macName: controlStripName, platform: platform, layout: $controlStrip)
                } label: {
                    LabeledContent("Control Strip", value: controlStrip == nil ? "Default" : "Custom")
                }
                #endif
            } header: {
                Text("Controls")
            } footer: {
                #if !os(macOS)
                if !isPC, optionTabSendsCommand {
                    Text("Option with Tab or Space presses ⌘ on the Mac, for its app switcher and ⌘Space. Option with any other key is Option.")
                }
                #endif
                if isPC {
                    Text(commandSendsControl
                         ? "⌘ presses Ctrl and Control presses the Windows key, so ⌘C and ⌘V work as on a Mac."
                         : "⌘ is the Windows key and Control is Ctrl.")
                }
            }

            if isPC {
                pcSignInSection
            } else {
                macSignInSection
            }

            if let key = existing?.hostPublicKey {
                Section {
                    LabeledContent("Identity", value: forgetsIdentity ? "Forgotten on save" : DeviceIdentity.fingerprint(of: key))
                    if !forgetsIdentity {
                        Button("Forget Identity", role: .destructive) { forgetsIdentity = true }
                    }
                } footer: {
                    Text("Checked on every connection. Forget it only after reinstalling Casement Host on \(hostNoun.the).")
                }
            }
        }
    }

    private func addressField(_ title: LocalizedStringKey, text: Binding<String>, prompt: LocalizedStringKey) -> some View {
        TextField(title, text: text, prompt: Text(prompt))
            #if canImport(UIKit)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
            .multilineTextAlignment(.trailing)
            .labeledRow(title)
            #endif
    }

    /// A new computer: scan or paste the pairing link Casement Host shows, which fills in the rest
    /// and pairs anywhere, Tailscale or not. Once there is one, the computer's verified identity.
    @ViewBuilder private var pairingLinkSection: some View {
        if let link {
            Section("Identity") {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Verified from the pairing link")
                        Text(DeviceIdentity.fingerprint(of: link.hostPublicKey))
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green).accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("addComputer.linkIdentity")
            }
        } else {
            Section {
                #if os(iOS)
                if PairingCodeScanner.isAvailable {
                    Button { scanning = true } label: {
                        Label("Scan Pairing QR Code", systemImage: "qrcode.viewfinder")
                    }
                    .accessibilityIdentifier("addComputer.scan")
                }
                #endif
                // The system's Paste button reads the clipboard without asking; its label is fixed,
                // so the row says what it takes.
                LabeledContent("Pairing Link") {
                    PasteButton(payloadType: String.self) { strings in
                        Task { @MainActor in
                            if let found = strings.lazy.compactMap(PairingLink.init(text:)).first {
                                use(found)
                            } else {
                                linkProblem = "That isn't a pairing link. In Casement Host, choose Pair a Device, then Copy Link."
                            }
                        }
                    }
                    .labelStyle(.titleAndIcon)
                    .buttonBorderShape(.capsule)
                    .accessibilityIdentifier("addComputer.paste")
                }
                if let linkProblem {
                    Text(linkProblem).foregroundStyle(.orange)
                }
            }
        }
    }

    /// Fills the sheet from a pairing link: the name, its Tailscale name if it has one, its private
    /// address, and its port; the key goes on the computer when it's saved.
    private func use(_ found: PairingLink, animated: Bool = true) {
        linkProblem = nil
        if existing == nil { linkMatch = PairingLinkMatch.match(found, in: store.devices) }
        withAnimation(animated && !reduceMotion ? .smooth : nil) { link = found }
        name = found.name
        port = String(found.port)
        if let tailnet = found.tailnetName {
            host = tailnet
            privateAddress = found.privateAddresses.first ?? ""
        } else {
            // No Tailscale on the computer: its first private address is the only way to it.
            host = found.privateAddresses.first ?? ""
            privateAddress = ""
        }
    }

    enum AddressTest: Equatable {
        case idle, testing
        case reached(Duration)
        case failed(String)
    }

    /// Under the private address: what Save's test found, or that there's nothing to test it
    /// against until this device has paired.
    @ViewBuilder private var privateAddressStatus: some View {
        let typed = !privateAddress.trimmingCharacters(in: .whitespaces).isEmpty
        switch addressTest {
        case .idle:
            if typed, existing?.hostPublicKey == nil, link == nil {
                Text("Pair first").foregroundStyle(.secondary)
                    .accessibilityIdentifier("editComputer.addressStatus")
            }
        case .testing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Testing…").foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("editComputer.addressStatus")
        case .reached(let time):
            Label("Reached in \(max(1, Int((time / .milliseconds(1)).rounded()))) ms", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityIdentifier("editComputer.addressStatus")
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 8) {
                Label(reason, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                Button("Save Anyway") { save(testingPrivateAddress: false) }
                    .accessibilityIdentifier("editComputer.saveAnyway")
            }
            .accessibilityIdentifier("editComputer.addressStatus")
        }
    }

    /// What the device runs, as far as Vantage knows: a pairing link names it; a computer added by
    /// hand counts as a Mac until its host answers.
    private var platform: HostPlatform { existing?.platform ?? link?.platform ?? .macOS }
    private var isPC: Bool { platform == .windows }
    private var hostNoun: HostNoun { HostNoun(platform) }

    /// The choices in the form (picture, sound, Curtain, controls), for a computer saved or added
    /// from a pairing link alike.
    private func applyChoices(to device: inout SavedDevice) {
        device.preferredCodec = codec
        device.quality = quality == .auto ? nil : quality
        if naturalScroll != initialNaturalScroll { device.naturalScrollChosen = true }
        device.naturalScroll = naturalScroll
        if useVirtualDisplay != initialUseVirtualDisplay {
            device.useVirtualDisplay = useVirtualDisplay
            device.fitDisplayChosen = true
        }
        if playAudio != initialPlayAudio {
            device.playMacAudio = playAudio
            device.playMacAudioChosen = true
        }
        device.curtain = curtain ? true : nil
        #if os(iOS)
        if !isPC { device.fillWindows = fillWindows ? true : nil }
        #endif
        device.controlStrip = controlStrip
        device.trackpadSensitivity = trackpadSensitivity
        device.scrollSpeed = scrollSpeed
        if isPC { device.commandSendsControl = commandSendsControl }
        #if !os(macOS)
        if !isPC { device.optionTabSendsCommand = optionTabSendsCommand ? true : nil }
        #endif
    }

    /// The saved account and password, which only a Mac uses (through its Screen Sharing).
    @ViewBuilder private var macSignInSection: some View {
        Section {
            SignInPicture()
                .listRowSeparator(.hidden)
            TextField("Account Name", text: $username)
                .textContentType(.username)
                #if canImport(UIKit)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
            PasswordField(title: "Mac Password", text: $password,
                          revealReason: !password.isEmpty && password == savedPassword ? "Show the password for \(name)" : nil)
            TextField("Home Network Address", text: $homeAddress, prompt: Text("Optional"))
                #if canImport(UIKit)
                .textInputAutocapitalization(.never)
                .keyboardType(.numbersAndPunctuation)
                .multilineTextAlignment(.trailing)
                .labeledRow("Home Network Address")
                #endif
                .autocorrectionDisabled()
        } header: {
            Text("Mac Sign-In")
        } footer: {
            Text("Kept in \(LocalDevice.this)'s Keychain. At the lock screen and in password fields, Type Password goes through the Mac's Screen Sharing, so turn that on for this account. A home network address (like 192.168.1.20) lets Log In reach the Mac at its login window after a restart, through a Tailscale subnet router.")
        }
    }

    /// A PC's PIN or password, typed at its lock screen through Casement Host: no account name
    /// (Windows knows who is signed in) and no Screen Sharing.
    @ViewBuilder private var pcSignInSection: some View {
        Section {
            PasswordField(title: "PIN or Password", text: $password,
                          revealReason: !password.isEmpty && password == savedPassword ? "Show the PIN or password for \(name)" : nil)
        } header: {
            Text("PC Sign-In")
        } footer: {
            Text("Kept in \(LocalDevice.this)'s Keychain and typed at the PC's lock screen. That needs Control administrator prompts and apps turned on in Casement Host on the PC.")
        }
    }

    /// The computer being edited as the store has it now (a session may have changed it).
    private var savedNow: SavedDevice? {
        existing.flatMap { existing in store.devices.first { $0.id == existing.id } }
    }

    /// A change made elsewhere while the sheet is open (the session panel's sound, a name from
    /// iCloud) shows in every field not touched here; what was typed stays until Save or Cancel.
    private func follow(_ fresh: SavedDevice) {
        guard let old = filledFrom, old != fresh else { return }
        func follow<Value: Equatable>(_ value: inout Value, _ read: (SavedDevice) -> Value) {
            if value == read(old) { value = read(fresh) }
        }
        follow(&name) { $0.name }
        follow(&host) { $0.host }
        follow(&port) { String($0.port) }
        follow(&codec) { $0.preferredCodec ?? .hevc }
        follow(&quality) { $0.quality ?? .auto }
        follow(&naturalScroll) { $0.naturalScroll }
        follow(&initialNaturalScroll) { $0.naturalScroll }
        follow(&useVirtualDisplay) { $0.fitsDisplay(on: $0.platform) }
        follow(&initialUseVirtualDisplay) { $0.fitsDisplay(on: $0.platform) }
        follow(&playAudio) { $0.playsAudio }
        follow(&initialPlayAudio) { $0.playsAudio }
        follow(&curtain) { $0.curtain == true }
        follow(&fillWindows) { $0.fillWindows == true }
        follow(&homeAddress) { $0.homeAddress ?? "" }
        follow(&privateAddress) { $0.privateAddress ?? "" }
        follow(&controlStrip) { $0.controlStrip }
        follow(&trackpadSensitivity) { $0.trackpadSensitivity }
        follow(&scrollSpeed) { $0.scrollSpeed }
        follow(&commandSendsControl) { $0.commandSendsControl ?? true }
        follow(&optionTabSendsCommand) { $0.optionTabSendsCommand == true }
        filledFrom = fresh
    }

    private func populate() {
        guard let existing = savedNow ?? existing else { return }
        filledFrom = existing
        connectsAtLaunch = ConnectAtLaunch.isChosen(existing.id)
        name = existing.name
        host = existing.host
        port = String(existing.port)
        codec = existing.preferredCodec ?? .hevc
        quality = existing.quality ?? .auto
        naturalScroll = existing.naturalScroll
        initialNaturalScroll = existing.naturalScroll
        useVirtualDisplay = existing.fitsDisplay(on: existing.platform)
        initialUseVirtualDisplay = useVirtualDisplay
        playAudio = existing.playsAudio
        initialPlayAudio = playAudio
        curtain = existing.curtain == true
        fillWindows = existing.fillWindows == true
        password = DeviceSecrets.password(for: existing) ?? ""
        savedPassword = password
        username = DeviceSecrets.username(for: existing) ?? ""
        homeAddress = existing.homeAddress ?? ""
        privateAddress = existing.privateAddress ?? ""
        controlStrip = existing.controlStrip
        trackpadSensitivity = existing.trackpadSensitivity
        scrollSpeed = existing.scrollSpeed
        commandSendsControl = existing.commandSendsControl ?? true
        optionTabSendsCommand = existing.optionTabSendsCommand == true
    }

    private func save(testingPrivateAddress: Bool = true) {
        let address: ConnectionAddress
        do {
            address = try ConnectionAddress(host: host, port: port)
        } catch {
            validationError = error.localizedDescription
            return
        }
        let privateText = privateAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if !privateText.isEmpty, let problem = ConnectionAddress.privateAddressProblem(privateText, port: address.port) {
            validationError = problem
            return
        }
        validationError = nil
        // A new private address is tried before it's kept: reached, it saves; not, it says why and
        // offers Save Anyway (the VPN may simply be off). Nothing to try it against before pairing.
        if let link, existing == nil {
            pair(with: link, address: address, privateText: privateText)
            return
        }
        if testingPrivateAddress, !privateText.isEmpty, privateText != (existing?.privateAddress ?? ""), var probed = existing,
           probed.hostPublicKey != nil, !forgetsIdentity {
            guard addressTest != .testing else { return }
            addressTest = .testing
            probed.port = address.port
            Task {
                #if DEBUG
                if let millis = ClientOptions.addressTestFixtureMillis {
                    try? await Task.sleep(for: .milliseconds(600))
                    addressTest = .reached(.milliseconds(millis))
                    return
                }
                #endif
                let identity = ClientIdentity.current
                let result = await PrivateAddressTest.run(privateText, for: probed, identity: identity)
                guard addressTest == .testing, privateAddress.trimmingCharacters(in: .whitespacesAndNewlines) == privateText else { return }
                switch result {
                case .reached(let time):
                    addressTest = .reached(time)
                    try? await Task.sleep(for: .milliseconds(700)) // long enough to read
                    save(testingPrivateAddress: false)
                case .pairFirst:
                    save(testingPrivateAddress: false)
                case .failed(let reason):
                    addressTest = .failed(reason)
                }
            }
            return
        }
        // On top of the computer as saved now, not as the sheet opened: a session meanwhile may have
        // learned its identity or platform.
        var device = savedNow ?? existing ?? SavedDevice(name: name, host: address.host, port: address.port)
        device.name = name
        device.host = address.host
        device.port = address.port
        applyChoices(to: &device)
        let home = homeAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        device.homeAddress = home.isEmpty ? nil : home
        device.privateAddress = privateText.isEmpty ? nil : privateText
        if forgetsIdentity { device.hostPublicKey = nil }
        if existing != nil {
            store.update(device)
        } else {
            device = store.add(device)
        }
        if connectsAtLaunch || existing.map({ ConnectAtLaunch.isChosen($0.id) }) == true {
            ConnectAtLaunch.set(connectsAtLaunch, for: device.id)
        }
        do {
            try DeviceSecrets.setPassword(password, for: device)
            if !isPC, !password.isEmpty { try DeviceSecrets.setUsername(username, for: device) } // a PC has no account name
        } catch {
            // The rest is saved; the sheet stays so Save can try the Keychain again.
            saveError = error.localizedDescription
            return
        }
        dismiss()
    }
}

#if canImport(UIKit)
private extension View {
    /// A form row with `title` leading and this field trailing (on the Mac, the grouped form labels
    /// a titled field itself).
    func labeledRow(_ title: LocalizedStringKey) -> some View {
        LabeledContent { self } label: { Text(title).layoutPriority(1) }
    }
}
#endif

extension AddDeviceSheet {
    /// Saves the computer with the key from its pairing link (or updates the one already saved
    /// under that key), keeps the link for the connection, and opens it: the session pairs this
    /// device by proving it saw the link. A computer saved at the same address under another key
    /// keeps that key, and the connection says its identity changed: a key is never replaced quietly.
    fileprivate func pair(with link: PairingLink, address: ConnectionAddress, privateText: String) {
        var device: SavedDevice
        if let known = store.devices.first(where: { $0.hostPublicKey == link.hostPublicKey }) {
            device = known // its addresses stay as saved
        } else {
            device = SavedDevice(name: name, host: address.host, port: address.port, os: link.platform.savedOS,
                                 hostPublicKey: link.hostPublicKey, privateAddress: privateText.isEmpty ? nil : privateText)
            // What the form shows was chosen too (until 2026-11-29 a link's computer was saved without it).
            applyChoices(to: &device)
            let home = homeAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            device.homeAddress = home.isEmpty ? nil : home
            device = store.add(device)
            if connectsAtLaunch { ConnectAtLaunch.set(true, for: device.id) }
            if !password.isEmpty {
                // Pairing goes ahead whatever the Keychain says; Edit Computer can save them again.
                try? DeviceSecrets.setPassword(password, for: device)
                if !isPC { try? DeviceSecrets.setUsername(username, for: device) }
            }
            // Saved before at this address but never connected: it had no key, so it takes the
            // link's (one with another key is `PairingLinkMatch.identityChanged`, never here).
            if device.hostPublicKey == nil {
                device.hostPublicKey = link.hostPublicKey
                store.update(device)
            }
        }
        PairingLinkInbox.shared.remember(link, for: device.id)
        PendingConnection.shared.requestedMacID = device.id
        dismiss()
    }

    /// A known computer's link: keeps the link for the connection (it pairs this device again if
    /// the computer has removed it), adds the address only if the person said so, and opens it
    /// unless its session is already on screen.
    fileprivate func keepKnown(_ device: SavedDevice, connecting: Bool) {
        if addsPrivateAddress, let link, let address = PairingLinkMatch.newPrivateAddress(in: link, for: device) {
            var updated = device
            updated.privateAddress = address
            store.update(updated)
        }
        if connecting, let link {
            PairingLinkInbox.shared.remember(link, for: device.id)
            PendingConnection.shared.requestedMacID = device.id
        }
        dismiss()
    }

    /// A link for a saved computer that never connected: it takes the link's identity (and, if the
    /// person said so, its private address) and keeps its name, addresses and choices; the
    /// connection then pairs by proving the link.
    fileprivate func pairSaved(_ device: SavedDevice) {
        guard let link else { return }
        var updated = store.devices.first { $0.id == device.id } ?? device
        guard updated.hostPublicKey == nil else { return } // paired meanwhile: never across identities
        updated.hostPublicKey = link.hostPublicKey
        updated.os = link.platform.savedOS
        if addsPrivateAddress, let address = PairingLinkMatch.newPrivateAddress(in: link, for: updated) {
            updated.privateAddress = address
        }
        store.update(updated)
        PairingLinkInbox.shared.remember(link, for: updated.id)
        if openSessionDevice?.id == updated.id { PendingConnection.shared.restartsOpenSession = true }
        PendingConnection.shared.requestedMacID = updated.id
        dismiss()
    }

    /// The person chose the link's identity over the saved one: the next connection expects the
    /// link's key at the saved addresses and proves the link's secret; only then is the saved key
    /// replaced (`ClientSession.replacedHostKey`). The saved name and addresses stay as they are.
    fileprivate func replaceIdentity(of device: SavedDevice) {
        guard let link else { return }
        PairingLinkInbox.shared.remember(link, for: device.id, replacesIdentity: true)
        PendingConnection.shared.restartsOpenSession = true
        PendingConnection.shared.requestedMacID = device.id
        dismiss()
    }
}

/// A Mac password field with an eye button that shows what was typed.
struct PasswordField: View {
    let title: String
    @Binding var text: String
    /// Showing what's there asks for Face ID first, with this reason (a saved password).
    var revealReason: String?
    @State private var isRevealed = false
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack {
            Group {
                if isRevealed {
                    TextField(title, text: $text)
                } else {
                    SecureField(title, text: $text)
                }
            }
            .textContentType(.password)
            #if canImport(UIKit)
            .textInputAutocapitalization(.never)
            #endif
            .autocorrectionDisabled()
            .focused($isFocused)
            Button {
                // Swapping fields drops focus; once the other one is in place, keep typing there.
                let wasFocused = isFocused
                Task {
                    if !isRevealed, let revealReason, await PasswordConfirmation.confirm(revealReason) != .confirmed { return }
                    isRevealed.toggle()
                    guard wasFocused else { return }
                    await Task.yield()
                    isFocused = true
                }
            } label: {
                Image(systemName: isRevealed ? "eye.slash" : "eye")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isRevealed ? "Hide Password" : "Show Password")
            .help(isRevealed ? "Hide Password" : "Show Password")
        }
    }
}
