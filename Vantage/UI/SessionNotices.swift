import SwiftUI
import VantageCore

// The screen session's banners, badges and the password sheet (`RemoteSessionLayout` places them).

/// Explains why input may be ignored: the host is locked, a secure field has focus, or (on a PC)
/// the app in front runs as administrator. Its button types the saved password after Face ID
/// (`HostUnlockOffer`: through Screen Sharing on a Mac, through Casement Host at a PC's lock
/// screen), or saves one first; while that runs the button turns into its progress
/// ("Unlocking…", then "Password sent") in the same capsule, so no second badge stacks under it.
/// A locked PC whose Casement Host can't reach the lock screen (no Casement Host Service, or a
/// session it is still bringing back) has no button, and says where to go.
struct HostStatusBanner: View {
    let status: HostStatus
    var host = HostNoun.mac
    var offer: HostUnlockOffer?
    /// Screen Sharing typing the password, shown in place of the button.
    var typingState: ScreenSharingTypingState?
    var onUnlock: () -> Void = {}
    var onEscape: (() -> Void)?
    var onFocusPrompt: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Whether there's anything to explain. A locked PC whose host controls the secure desktop
    /// shows its lock screen in the picture; the banner is there for its Unlock button.
    static func isShown(for status: HostStatus) -> Bool {
        status.isScreenLocked || status.isSecureInputActive || status.blockedAdminApp != nil
    }

    private var text: String {
        if host.isWindows {
            if status.isScreenLocked {
                return status.controlsSecureDesktop == true ? "The PC is locked" : "The PC is locked. Unlock it at the PC."
            }
            if !status.isSecureInputActive, let app = status.blockedAdminApp { return AdminAppText.banner(app: app) }
            return status.message ?? "Typing is blocked by a Windows security prompt"
        }
        return status.message ?? (status.isScreenLocked ? "The Mac is locked" : "A password field is focused")
    }

    private var symbol: String {
        if status.isScreenLocked { return "lock.fill" }
        if !status.isSecureInputActive, status.blockedAdminApp != nil { return "exclamationmark.shield.fill" }
        return "key.fill"
    }

    private var typingText: String? {
        switch typingState {
        case .typing?: status.isScreenLocked ? String(localized: "Unlocking…") : String(localized: "Typing password…")
        case .sent?: String(localized: "Password sent")
        case nil: nil
        }
    }

    /// The button's place holds either the button or the typing; the button keeps its size while
    /// hidden, so the capsule doesn't jump between them. Keep the Focus button's visibility
    /// independent from the password approval button while typing is in progress.
    private var showsUnlockButton: Bool { offer != nil && typingState == nil }
    private var showsButton: Bool { onEscape != nil || onFocusPrompt != nil || showsUnlockButton }
    private var hasAccessory: Bool { showsButton || typingState != nil }

    var body: some View {
        // A one-line button can squeeze the status down to one letter per line.
        let stacked = dynamicTypeSize.isAccessibilitySize && hasAccessory
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .accessibilityHidden(true)
                Text(text)
                    .font(.callout)
            }
            if !stacked { Spacer(minLength: 0) }
            if let onFocusPrompt {
                Button("Focus", action: onFocusPrompt)
                    .font(.callout.weight(.semibold))
                    .buttonStyle(.onCard)
                    .fixedSize()
                    .accessibilityIdentifier("session.banner.focusPrompt")
            }
            if let onEscape {
                Button("Esc", action: onEscape)
                    .font(.callout.weight(.semibold))
                    .controlSize(.large)
                    .buttonStyle(.onCardProminent)
                    .prominentFill()
                    .fixedSize()
                    .accessibilityLabel("Send Escape to PC")
                    .accessibilityIdentifier("session.hiddenWindow.escape")
            } else if offer != nil || typingState != nil {
                ZStack(alignment: .trailing) {
                    if let offer {
                        unlockButton(offer)
                            .opacity(showsUnlockButton ? 1 : 0)
                            .accessibilityHidden(!showsUnlockButton)
                            .allowsHitTesting(showsUnlockButton)
                    }
                    if let typingState, let typingText {
                        typingProgress(typingState, typingText)
                            .transition(.opacity)
                    }
                }
                .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.3), value: typingState)
                .layoutPriority(1) // the status wraps before the button's place does
            }
        }
        .foregroundStyle(.primary)
        .padding(.leading, 14)
        .padding(.trailing, hasAccessory && !stacked ? 6 : 14)
        .padding(.vertical, hasAccessory && !stacked ? 6 : 10)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .platformGlass(in: .rect(cornerRadius: 28))
        .frame(maxWidth: 560)
        .accessibilityElement(children: showsButton ? .contain : .combine)
        .announcing(typingText ?? text)
    }

    private func unlockButton(_ offer: HostUnlockOffer) -> some View {
        Button(action: onUnlock) {
            // Face ID is up. While Screen Sharing types, the hidden button keeps its title so the
            // capsule's size holds from Unlock through "Password sent".
            if offer.isBusy && typingState == nil {
                ProgressView().controlSize(.small)
            } else {
                Label(offer.title(confirmation: PasswordConfirmation.willAsk ? PasswordConfirmation.biometryName : nil),
                      systemImage: offer.symbol)
            }
        }
        .font(.callout.weight(.semibold))
        .buttonStyle(.onCardProminent)
        .prominentFill()
        .disabled(offer.isBusy)
        .accessibilityIdentifier("session.unlock")
    }

    private func typingProgress(_ state: ScreenSharingTypingState, _ label: String) -> some View {
        HStack(spacing: 6) {
            if state == .typing {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
            }
            Text(label)
                .contentTransition(.opacity)
        }
        .font(.callout.weight(.semibold))
        .padding(.horizontal, 10)
        .accessibilityIdentifier("session.unlock.progress")
    }
}

/// What the session says about an app that runs as administrator on a PC whose Casement Host
/// isn't elevated: Windows shows it but drops every click and key sent to it.
enum AdminAppText {
    static func banner(app: String) -> String {
        "\(app) runs as administrator, so \(LocalDevice.tap == "tap" ? "taps" : "clicks") and typing don't reach it. \(LocalDevice.tap.capitalized) another window to carry on."
    }

    static func confirmation(app: String) -> String {
        "\(app) runs as administrator and Casement Host doesn't, so you won't be able to click, type in or close it from here. "
            + "To control it, turn on Control administrator prompts and apps in Casement Host on the PC."
    }
}

/// Asks before a shortcut opens an administrator app the PC's host can't control
/// (`ScreenSessionModel.adminShortcutToConfirm`).
struct AdminShortcutConfirmation: ViewModifier {
    @Bindable var model: ScreenSessionModel

    func body(content: Content) -> some View {
        let shortcut = model.adminShortcutToConfirm
        content.alert("Open \(shortcut?.label ?? "Task Manager")?",
                      isPresented: Binding(get: { model.adminShortcutToConfirm != nil },
                                           set: { if !$0 { model.adminShortcutToConfirm = nil } }),
                      presenting: shortcut) { _ in
            Button("Open") { model.confirmAdminShortcut() }
            Button("Cancel", role: .cancel) {}
        } message: { shortcut in
            Text(AdminAppText.confirmation(app: shortcut.label))
        }
    }
}

/// The session's haptics (see `Haptic`): the strip landing in a corner, dictation's microphone
/// opening and closing, a dropped or restored connection, and outcomes you'd otherwise have to
/// look for. Pointer and touch gestures buzz from `RemoteInteractionView`.
struct SessionHaptics: ViewModifier {
    let state: ClientSession.State
    let pairingError: String?
    let dock: ToolbarDock
    let dictationPhase: DictationController.Phase?
    let screenSharingTyping: ScreenSharingTypingState?
    let screenSharingError: String?
    @State private var connection = ConnectionHaptics()

    func body(content: Content) -> some View {
        content
            .haptic(.snap, trigger: dock)
            .haptic(trigger: dictationPhase, Self.dictation)
            .haptic(trigger: pairingError, Self.failure)
            .haptic(trigger: screenSharingTyping, Self.typed)
            .haptic(trigger: screenSharingError, Self.failure)
            .onChange(of: state) { old, new in
                if let haptic = connection.haptic(from: old, to: new) { Haptics.play(haptic) }
            }
            #if DEBUG
            .overlay(alignment: .bottomLeading) {
                if ClientOptions.hapticProbe {
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        Color.clear
                            .frame(width: 1, height: 1)
                            .accessibilityElement()
                            .accessibilityIdentifier("session.hapticProbe")
                            .accessibilityValue(Haptics.played.map { "\($0)" }.joined(separator: " "))
                    }
                    .allowsHitTesting(false)
                }
            }
            #endif
    }

    private static func dictation(_ old: DictationController.Phase?, _ new: DictationController.Phase?) -> Haptic? {
        guard let old, let new else { return nil }
        return DictationController.Phase.haptic(from: old, to: new)
    }

    /// An error message appeared: a rejected pairing code, a password Screen Sharing couldn't type.
    private static func failure(_ old: String?, _ new: String?) -> Haptic? { new == nil ? nil : .error }

    private static func typed(_ old: ScreenSharingTypingState?, _ new: ScreenSharingTypingState?) -> Haptic? {
        new == .sent ? .success : nil
    }
}

/// Why the Mac's sound stopped or didn't start; clears itself after a few seconds.
struct MacAudioNotice: View {
    let message: String
    var symbol = "speaker.slash"

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .accessibilityHidden(true)
            Text(message)
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .platformGlass(in: .capsule)
        .frame(maxWidth: 520)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("session.macAudioNotice")
        .announcing(message)
    }
}

/// A short notice that clears itself (`TimedNotice`), in the same capsule as the other notices.
struct SessionHintNotice: View {
    let symbol: String
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .accessibilityHidden(true)
            Text(message)
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .platformGlass(in: .capsule)
        .frame(maxWidth: 520)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("session.hintNotice")
        .announcing(message)
    }
}

/// Unmistakable floating indicator shown while Live Mic is starting or streaming this device's
/// microphone into Casement Microphone on the computer: by the control strip, or at the top of the
/// session while there's no strip to sit by.
struct LiveMicPill: View {
    @Bindable var liveMic: LiveMicController
    let host: HostNoun
    /// By the control strip: once live, the dot and the moving level say it without the words.
    var isCompact = false
    @State private var showingInputHelp = false

    private var showRoutingHint: Bool {
        !host.isWindows && liveMic.needsInputSelection && !liveMic.isMuted
    }

    private var showsStatusText: Bool {
        !isCompact || liveMic.state != .live || liveMic.isMuted
    }

    private var statusText: String {
        if liveMic.state == .starting { return "Starting Live Mic…" }
        if liveMic.isMuted { return "Live Mic Muted" }
        return "Live Mic"
    }

    private var levelColor: Color {
        if liveMic.state == .starting { return .orange }
        if liveMic.isMuted { return .secondary }
        return .red
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(levelColor)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)

            if liveMic.state == .live {
                LiveMicLevelMeter(level: liveMic.isMuted ? 0 : liveMic.level)
                    .frame(width: 22, height: 14)
                    .accessibilityElement()
                    .accessibilityLabel(statusText)
                    .accessibilityHidden(showRoutingHint || showsStatusText)
            } else {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityHidden(true)
            }

            if showRoutingHint {
                Button {
                    showingInputHelp = true
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Live Mic")
                            .font(.callout.weight(.medium))
                        Label("No app listening", systemImage: "info.circle")
                            .labelStyle(.titleAndIcon)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Live Mic. No Mac app is listening.")
                .accessibilityHint("Shows how to select Casement Microphone.")
                .accessibilityIdentifier("session.liveMic.inputHelp")
            } else if showsStatusText {
                Text(statusText)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
            }

            Button {
                liveMic.toggleMute()
            } label: {
                Image(systemName: liveMic.isMuted ? "mic.slash.fill" : "mic.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.onCard)
            .buttonBorderShape(.circle)
            .controlSize(.small)
            .accessibilityLabel(liveMic.isMuted ? "Unmute Live Mic" : "Mute Live Mic")
            .accessibilityIdentifier("session.liveMic.mute")

            Button {
                liveMic.stopByPerson()
            } label: {
                Text("Stop")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 20)
            }
            .buttonStyle(.onCardProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .accessibilityLabel("Stop Live Mic")
            .accessibilityIdentifier("session.liveMic.stop")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        #if os(visionOS)
        .platformGlass(in: .capsule)
        #else
        .glassEffect(.regular.tint(isCompact && liveMic.state == .live && !liveMic.isMuted ? .red.opacity(0.14) : nil), in: .capsule)
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.liveMic.pill")
        .announcing(showRoutingHint ? "Live Mic. No Mac app is listening." : statusText)
        .alert("Use Live Mic on the Mac", isPresented: $showingInputHelp) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Choose Casement Microphone as the app’s input. For apps that use the default input, open Casement Host → Settings → Dictation and turn on Switch Default Input While Connected. Then start dictation or recording again.")
        }
    }
}

private struct LiveMicLevelMeter: View {
    let level: Float
    private static let weights: [Float] = [0.55, 0.9, 1.0, 0.7]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<Self.weights.count, id: \.self) { index in
                let height = max(3, CGFloat(min(1, level * Self.weights[index])) * 14)
                Capsule()
                    .fill(level > 0.03 ? Color.red : Color.secondary.opacity(0.45))
                    .frame(width: 3, height: height)
            }
        }
        .animation(.linear(duration: 0.08), value: level)
    }
}

/// Screen Sharing typing the password when no status banner is up to show it (a sleeping Mac's
/// display hides the banner); otherwise the banner shows it in place of its button.
struct ScreenSharingTypingBadge: View {
    let state: ScreenSharingTypingState
    /// A lock screen the session is unlocking by itself (`AutoUnlock`), in place of the banner.
    var isUnlocking = false

    private var typingText: String {
        isUnlocking ? String(localized: "Unlocking…") : String(localized: "Typing password with Screen Sharing…")
    }

    var body: some View {
        HStack(spacing: 8) {
            if state == .typing {
                ProgressView().controlSize(.small)
                Text(typingText)
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text("Password sent")
            }
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .platformGlass(in: .capsule)
        .accessibilityElement(children: .combine)
        .announcing(state == .typing ? typingText : "Password sent")
        .accessibilityIdentifier(isUnlocking ? "session.unlock.automatic" : "session.passwordTyping")
    }
}

extension View {
    /// Reads `text` aloud when the view appears and whenever it changes: these notices show up
    /// without VoiceOver's focus moving to them.
    func announcing(_ text: String) -> some View {
        onChange(of: text, initial: true) { _, text in
            AccessibilityNotification.Announcement(text).post()
        }
    }
}

/// Saves a Mac's password (and the account name Screen Sharing needs) mid-session. The fields
/// are its own, so the password never sits in the session's state.
struct PasswordPromptSheet: View {
    let prompt: PasswordPrompt
    /// A PC is signed in to with a PIN or password alone: no account name, no Screen Sharing.
    var host = HostNoun.mac
    let onCancel: () -> Void
    /// Save & Type: the password (for `.missing`) and the account name, empty when not given.
    /// Returns why the Keychain didn't take them (the sheet stays and says so), or nil.
    let onSave: (_ password: String?, _ accountName: String?) -> String?
    @State private var password = ""
    @State private var username = ""
    @State private var saveError: String?

    private var canSave: Bool {
        switch prompt {
        case .missing: !password.isEmpty
        case .needsAccount: !username.trimmingCharacters(in: .whitespaces).isEmpty
        case .logIn: !password.isEmpty && !username.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    var body: some View {
        SheetStack(prompt == .needsAccount ? "Mac Account" : "Save Password") {
            Form {
                if prompt == .needsAccount {
                    Section {
                        SignInPicture()
                    } footer: {
                        Text("A password field or the lock screen is blocking ordinary typing. Casement can type the password through the Mac's own Screen Sharing, which signs in with your account name.")
                    }
                }
                Section {
                    if !host.isWindows {
                        TextField("Account Name", text: $username)
                            .textContentType(.username)
                            #if !os(macOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .autocorrectionDisabled()
                    }
                    if prompt != .needsAccount {
                        PasswordField(title: host.isWindows ? "PIN or Password" : "Mac Password", text: $password)
                    }
                } footer: {
                    switch prompt {
                    case .missing where host.isWindows:
                        Text("What you sign in to the PC with. Kept in the Keychain and typed at the PC's lock screen.")
                    case .missing:
                        Text("Kept in the Keychain; Type Password types the password. With the account name, it also works in password fields and at the lock screen.")
                    case .needsAccount:
                        Text("Your account name or full name from System Settings → Users & Groups, with Screen Sharing on for it in System Settings → General → Sharing.")
                    case .logIn:
                        Text("Casement keeps these in the Keychain and types them at the Mac's login window through Screen Sharing.")
                    }
                }
            }
            .macGroupedForm()
            #if !os(macOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(prompt == .logIn ? "Save & Log In" : "Save & Type") {
                        saveError = onSave(prompt != .needsAccount ? password : nil, username.isEmpty ? nil : username)
                    }
                    .disabled(!canSave)
                }
            }
            .alert("Couldn't Save the Password", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(saveError ?? "")
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 460, minHeight: 260, idealHeight: 320)
        #endif
        .presentationDetents([.medium])
    }
}

#if os(iOS)
/// "Send Link to Mac": something copied in another app while Casement was away, offered by the
/// control strip when the session comes back. Send puts it on the computer's clipboard; Paste also
/// pastes it there. It goes by itself after a few seconds, or with the next input.
struct ClipboardOfferPill: View {
    let kind: ClipboardOfferKind
    let host: HostNoun
    let onSend: () -> Void
    let onPaste: () -> Void

    private var title: String { String(localized: "Send \(kind.noun) to \(host.name)") }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onSend) {
                Label(title, systemImage: kind.symbol)
                    .padding(.leading, 16)
                    .padding(.trailing, 12)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
            .accessibilityIdentifier("session.clipboardOffer.send")
            Capsule()
                .fill(.primary.opacity(0.15))
                .frame(width: 1, height: 22)
                .accessibilityHidden(true)
            Button(action: onPaste) {
                Text("Paste")
                    .padding(.leading, 12)
                    .padding(.trailing, 16)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Send and paste on \(host.the)")
            .accessibilityIdentifier("session.clipboardOffer.paste")
        }
        .buttonStyle(.plain)
        .font(.callout.weight(.medium))
        .lineLimit(1)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.clipboardOffer")
        .announcing(title)
    }
}

/// Once, after iOS first asked "Allow Paste?": where to make it stop asking.
struct PastePermissionNote: View {
    let note: PasteNote
    let host: HostNoun
    let onPaste: (SystemClipboardItem?) -> Void
    let onOpenSettings: () -> Void

    private var text: String {
        switch note {
        case .declined: "Casement wasn't allowed to paste. Set Paste from Other Apps to Allow in Settings."
        case .unreadable(let command, _, _):
            command == .pasteFromDevice ? "Try Paste to insert your copy on \(host.the)." : "Try Paste to send your copy to \(host.the)."
        case .allowTip: "To send without iOS asking each time, set Paste from Other Apps to Allow."
        }
    }

    private var announcement: String {
        switch note {
        case .declined: "Casement wasn't allowed to paste."
        case .unreadable: "Casement couldn't read what you copied."
        case .allowTip: "Set Paste from Other Apps to Allow to send without iOS asking."
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.on.clipboard")
                .accessibilityHidden(true)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
            if case .unreadable = note {
                PasteButton(payloadType: SystemClipboardItem.self) { items in
                    Task { @MainActor in onPaste(items.first) }
                }
                .labelStyle(.titleOnly)
                .buttonBorderShape(.capsule)
                .accessibilityIdentifier("session.pasteNote.retry")
            }
            Button("Settings", action: onOpenSettings)
                .buttonStyle(.onCardProminent)
                .prominentFill()
                .controlSize(.small)
                .accessibilityLabel("Open Casement's Settings")
                .accessibilityIdentifier("session.pasteNote.settings")
        }
        .font(.callout)
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .platformGlass(in: .rect(cornerRadius: 22))
        .frame(maxWidth: 520)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.pasteNote")
        .announcing(announcement)
    }
}
#endif
