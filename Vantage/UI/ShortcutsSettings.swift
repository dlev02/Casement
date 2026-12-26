import SwiftUI
import VantageCore
#if canImport(UIKit)
import UIKit
#if os(iOS)
import GameController
#endif
#elseif canImport(AppKit)
import AppKit
#endif

/// Settings → Controls → Shortcuts: your own shortcuts, to add, change, reorder and delete. Each
/// can go on the control strip (Customize Control Strip) and shows among the app keys.
struct ShortcutsSettings: View {
    @Environment(DeviceStore.self) private var store
    private let library = ShortcutLibrary.shared
    @State private var editing: ShortcutEditorRequest?

    /// A new shortcut is written the way the computers you have do: a PC's when every saved
    /// computer is a PC. Each saved one keeps the notation it was made in (`madeFor`).
    private var platform: HostPlatform {
        !store.devices.isEmpty && store.devices.allSatisfy { $0.platform == .windows } ? .windows : .macOS
    }

    /// Presets the person hasn't already added under the same name.
    private var unaddedPresets: [CustomShortcut] {
        CustomShortcut.suggestedPresets(for: platform).filter { preset in
            !library.shortcuts.contains { $0.name.caseInsensitiveCompare(preset.name) == .orderedSame }
        }
    }

    var body: some View {
        List {
            Section {
                ForEach(library.shortcuts) { shortcut in
                    // Each in the notation of the kind of computer it was made for.
                    let written = shortcut.madeFor ?? platform
                    Button { editing = ShortcutEditorRequest(kind: .edit(shortcut.id), platform: written) } label: {
                        ShortcutRow(shortcut: shortcut, platform: written)
                    }
                    .tint(.primary)
                    .accessibilityIdentifier("shortcuts.row.\(shortcut.name)")
                }
                .onMove { library.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { offsets in
                    for index in offsets where library.shortcuts.indices.contains(index) {
                        library.delete(library.shortcuts[index].id)
                    }
                }
                Button {
                    editing = ShortcutEditorRequest(kind: .new(.blank(for: platform)), platform: platform)
                } label: {
                    Label("Add Shortcut", systemImage: "plus")
                }
                .accessibilityIdentifier("shortcuts.add")
            } footer: {
                Text("Shortcuts show in App Keys, and can go on the control strip.")
            }

            if !unaddedPresets.isEmpty {
                Section("Suggested") {
                    ForEach(unaddedPresets) { preset in
                        Button {
                            let draft = CustomShortcut(name: preset.name, symbol: preset.symbol, keyCode: preset.keyCode,
                                                       modifiers: preset.modifiers, scope: preset.scope, madeFor: platform)
                            editing = ShortcutEditorRequest(kind: .new(draft), platform: platform)
                        } label: {
                            HStack(spacing: 12) {
                                ShortcutTile(symbol: preset.symbol, chord: preset.notation(for: platform))
                                Text(preset.displayName(for: platform))
                                Spacer(minLength: 8)
                                Text(preset.notation(for: platform))
                                    .font(.body.monospaced())
                                    .foregroundStyle(.secondary)
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(Color.accentColor)
                                    .accessibilityHidden(true)
                            }
                            .contentShape(.rect)
                        }
                        .tint(.primary)
                        .accessibilityLabel("Add \(preset.displayName(for: platform))")
                        .accessibilityValue(ShortcutNotation.spoken(keyCode: preset.keyCode, modifiers: preset.modifiers, platform: platform))
                        .accessibilityIdentifier("shortcuts.preset.\(preset.name)")
                    }
                }
            }
        }
        .navigationTitle("Shortcuts")
        #if os(iOS)
        .toolbar { if !library.shortcuts.isEmpty { EditButton() } }
        #endif
        .sheet(item: $editing) { request in
            ShortcutEditorSheet(request: request)
                .appLockCurtain()
        }
    }
}

/// A row in the list: the tile, the name, the chord and where it applies.
private struct ShortcutRow: View {
    let shortcut: CustomShortcut
    let platform: HostPlatform

    var body: some View {
        HStack(spacing: 12) {
            ShortcutTile(symbol: shortcut.symbol, chord: shortcut.notation(for: platform))
            VStack(alignment: .leading, spacing: 1) {
                Text(shortcut.displayName(for: platform))
                Text(shortcut.scope.label)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(shortcut.notation(for: platform))
                .font(.body.monospaced())
                .foregroundStyle(.secondary)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(shortcut.displayName(for: platform))
        .accessibilityValue("\(ShortcutNotation.spoken(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers, platform: platform)), \(shortcut.scope.label)")
    }
}

/// The shortcut's symbol, or its chord, on a teal tile like the strip editor's.
struct ShortcutTile: View {
    let symbol: String?
    let chord: String
    @ScaledMetric(relativeTo: .body) private var scaledSide: CGFloat = 30
    private var side: CGFloat { min(scaledSide, 40) }

    var body: some View {
        RoundedRectangle(cornerRadius: side * 0.27, style: .continuous)
            .fill(Color.teal.gradient)
            .frame(width: side, height: side)
            .overlay {
                Group {
                    if let symbol {
                        Image(systemName: symbol)
                            .font(.system(size: side * 0.5, weight: .semibold))
                    } else {
                        Text(chord)
                            .font(.system(size: side * 0.34, weight: .bold))
                            .minimumScaleFactor(0.5)
                            .lineLimit(1)
                            .padding(.horizontal, 2)
                    }
                }
                .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
}

/// Makes or changes one shortcut: its keys (pressed on a keyboard, or built from the modifier
/// buttons and a key), its name and symbol, and the app it's for.
/// A shortcut's editor in a sheet of its own.
struct ShortcutEditorSheet: View {
    let request: ShortcutEditorRequest

    var body: some View {
        SheetStack(isNew ? "New Shortcut" : "Edit Shortcut") {
            ShortcutEditor(request: request)
        }
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 480, minHeight: 520, idealHeight: 600)
        #endif
    }

    private var isNew: Bool { if case .new = request.kind { true } else { false } }
}

struct ShortcutEditor: View {
    let request: ShortcutEditorRequest
    @Environment(\.dismiss) private var dismiss
    private let library = ShortcutLibrary.shared
    @State private var draft: CustomShortcut
    @State private var isRecording = false
    @State private var isConfirmingDelete = false
    /// Recording needs a keyboard to press the keys on (always there on a Mac).
    @State private var hasKeyboard = ShortcutEditor.keyboardAttached

    init(request: ShortcutEditorRequest) {
        self.request = request
        switch request.kind {
        case .edit(let id):
            _draft = State(initialValue: ShortcutLibrary.shared.shortcut(id) ?? .blank(for: request.platform))
        case .new(let shortcut):
            _draft = State(initialValue: shortcut)
        }
    }

    private var isNew: Bool { if case .new = request.kind { true } else { false } }
    private var platform: HostPlatform? { request.platform }
    private var isPC: Bool { platform == .windows }
    /// The keys so far: empty until one is chosen (the modifiers alone before that).
    private var chord: String {
        guard draft.hasKey else {
            return isPC ? ShortcutNotation.pcModifiers(draft.modifiers) : ShortcutNotation.macModifiers(draft.modifiers)
        }
        return draft.notation(for: platform)
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 12) {
                    ShortcutTile(symbol: draft.symbol ?? (draft.hasKey ? nil : "keyboard"), chord: chord)
                        .scaleEffect(1.6)
                        .frame(height: 52)
                    Text(draft.hasKey || !chord.isEmpty ? chord : "No Keys")
                        .font(draft.hasKey || !chord.isEmpty ? .largeTitle.weight(.semibold).monospaced() : .largeTitle.weight(.semibold))
                        .foregroundStyle(draft.hasKey ? .primary : .tertiary)
                        .contentTransition(.numericText())
                        .animation(.snappy(duration: 0.2), value: chord)
                        .accessibilityLabel(draft.hasKey
                            ? ShortcutNotation.spoken(keyCode: draft.keyCode, modifiers: draft.modifiers, platform: platform)
                            : "No key chosen")
                        .accessibilityIdentifier("shortcutEditor.chord")
                    if hasKeyboard {
                        KeyRecorderButton(isRecording: $isRecording) { keyCode, modifiers in
                            draft.keyCode = keyCode
                            draft.modifiers = modifiers.intersection(ShortcutNotation.recordable)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }

            Section("Keys") {
                ModifierToggles(modifiers: $draft.modifiers, platform: platform)
                Picker("Key", selection: $draft.keyCode) {
                    if !draft.hasKey { Text("None").tag(CustomShortcut.noKey) }
                    ForEach(ShortcutKey.Group.allCases, id: \.self) { group in
                        Section(group.label) {
                            ForEach(ShortcutKey.all.filter { $0.group == group }) { key in
                                Text(keyLabel(key)).tag(key.keyCode)
                            }
                        }
                    }
                }
                .accessibilityIdentifier("shortcutEditor.key")
            }

            Section {
                TextField("Name", text: $draft.name, prompt: Text(draft.hasKey ? chord : "Name"))
                    .accessibilityIdentifier("shortcutEditor.name")
                // A PC lists no apps, so its shortcuts are for every app; no choice to offer.
                if !isPC {
                    Picker("For", selection: scopeBinding) {
                        Text("Every App").tag(String?.none)
                        ForEach(appChoices) { app in
                            Text(app.name).tag(Optional(app.bundleID))
                        }
                    }
                    .accessibilityIdentifier("shortcutEditor.scope")
                }
            }

            Section {
                Toggle("Keep When Collapsed", isOn: $draft.keepWhenCollapsed)
                    .disabled(!draft.keepWhenCollapsed && library.shortcuts.filter { $0.id != draft.id && $0.keepWhenCollapsed }.count >= 2)
                    .accessibilityIdentifier("shortcutEditor.keepWhenCollapsed")
            } footer: {
                Text("Up to two shortcuts on the control strip can stay visible when it collapses.")
            }

            Section("Symbol") {
                SymbolGrid(selection: $draft.symbol, chord: draft.hasKey ? chord : "", platform: platform)
            }

            if !isNew {
                Section {
                    Button("Delete Shortcut", role: .destructive) { isConfirmingDelete = true }
                }
            }
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidConnect)) { _ in hasKeyboard = Self.keyboardAttached }
        .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidDisconnect)) { _ in hasKeyboard = Self.keyboardAttached }
        #endif
        .navigationTitle(isNew ? "New Shortcut" : "Edit Shortcut")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isNew ? "Add" : "Save") {
                    library.save(draft)
                    dismiss()
                }
                .disabled(!draft.hasKey)
                .accessibilityIdentifier("shortcutEditor.save")
            }
        }
        .confirmationDialog("Delete this shortcut?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete Shortcut", role: .destructive) {
                library.delete(draft.id)
                dismiss()
            }
        } message: {
            Text("It also leaves the control strip.")
        }
    }

    static var keyboardAttached: Bool {
        #if os(iOS)
        GCKeyboard.coalesced != nil
        #else
        true
        #endif
    }

    private func keyLabel(_ key: ShortcutKey) -> String {
        let shown = platform == .windows ? key.pc : key.mac
        return shown == key.spoken ? shown : "\(shown)  \(key.spoken)"
    }

    /// Every App, the apps with built-in keys, the apps the Apps rail has seen, and the draft's own
    /// app if it's none of those.
    private var appChoices: [SeenApp] {
        var choices = library.appChoices
        if case .app(let bundleID, let name) = draft.scope, !choices.contains(where: { $0.bundleID == bundleID }) {
            choices.insert(SeenApp(bundleID: bundleID, name: name), at: 0)
        }
        return choices
    }

    private var scopeBinding: Binding<String?> {
        Binding(get: { draft.scope.bundleID }, set: { bundleID in
            guard let bundleID, let app = appChoices.first(where: { $0.bundleID == bundleID }) else {
                draft.scope = .everyApp
                return
            }
            draft.scope = .app(bundleID: app.bundleID, name: app.name)
        })
    }
}

/// ⌃ ⌥ ⇧ ⌘ (Ctrl Alt Shift Win on a PC) as four buttons that stay pressed.
private struct ModifierToggles: View {
    @Binding var modifiers: KeyModifiers
    let platform: HostPlatform?

    private var keys: [(KeyModifiers, String, String)] {
        platform == .windows
            ? [(.control, "Ctrl", "Ctrl"), (.option, "Alt", "Alt"), (.shift, "Shift", "Shift"), (.command, "Win", "Windows")]
            : [(.control, "⌃", "Control"), (.option, "⌥", "Option"), (.shift, "⇧", "Shift"), (.command, "⌘", "Command")]
    }

    var body: some View {
        HStack(spacing: 8) {
            ForEach(keys, id: \.1) { modifier, text, spoken in
                let isOn = modifiers.contains(modifier)
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        if isOn { modifiers.remove(modifier) } else { modifiers.insert(modifier) }
                    }
                } label: {
                    Text(text)
                        .font(platform == .windows ? .callout.weight(.semibold) : .title3.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(isOn ? Color.white : Color.primary)
                        .background(isOn ? Color.accentColor : Color.primary.opacity(0.08), in: .rect(cornerRadius: 10, style: .continuous))
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(spoken)
                .accessibilityValue(isOn ? "On" : "Off")
                .accessibilityAddTraits(isOn ? .isSelected : [])
                .accessibilityIdentifier("shortcutEditor.modifier.\(spoken)")
            }
        }
        .padding(.vertical, 4)
    }
}

/// A handful of symbols that suit shortcuts, and None, which shows the keys themselves.
private struct SymbolGrid: View {
    @Binding var selection: String?
    let chord: String
    var platform: HostPlatform?

    /// A PC has no ⌘ key, so its shortcuts aren't offered the ⌘ symbol.
    private var symbols: [String] {
        platform == .windows ? Self.symbols.filter { $0 != "command" } : Self.symbols
    }

    static let symbols = [
        "command", "star", "bolt", "wand.and.stars", "waveform", "mic", "arrow.clockwise", "arrow.uturn.backward",
        "chevron.backward", "chevron.forward", "plus.square.on.square", "xmark.square", "magnifyingglass", "link",
        "doc.on.doc", "square.and.arrow.down", "trash", "folder", "terminal", "hammer",
        "play", "stop", "sidebar.left", "rectangle.split.2x1", "camera.viewfinder", "text.cursor",
    ]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 8)], spacing: 8) {
            cell(nil)
            ForEach(symbols, id: \.self) { cell($0) }
        }
        .padding(.vertical, 4)
    }

    private func cell(_ symbol: String?) -> some View {
        let isOn = selection == symbol
        return Button { selection = symbol } label: {
            Group {
                if let symbol {
                    Image(systemName: symbol).font(.title3)
                } else if chord.isEmpty {
                    Image(systemName: "keyboard").font(.title3) // no key chosen yet: the keys go here
                } else {
                    Text(chord).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.5)
                }
            }
            .frame(width: 44, height: 44)
            .foregroundStyle(isOn ? Color.white : Color.primary)
            .background(isOn ? Color.teal : Color.primary.opacity(0.06), in: .rect(cornerRadius: 10, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(symbol.map { $0.replacingOccurrences(of: ".", with: " ") } ?? "None, show the keys")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Record from a Keyboard: while on, the next key pressed on an attached keyboard, with whatever
/// modifiers are held, becomes the shortcut. Modifier keys alone don't count; Escape with no
/// modifiers stops recording.
private struct KeyRecorderButton: View {
    @Binding var isRecording: Bool
    let onKey: (UInt16, KeyModifiers) -> Void

    var body: some View {
        Button {
            isRecording.toggle()
        } label: {
            Label(isRecording ? "Press the Keys…" : "Record from a Keyboard", systemImage: isRecording ? "record.circle" : "keyboard")
                .symbolEffect(.pulse, isActive: isRecording)
        }
        .buttonStyle(.bordered)
        .tint(isRecording ? .red : .accentColor)
        .background {
            KeyRecorder(isRecording: $isRecording, onKey: onKey)
                .frame(width: 1, height: 1)
                .accessibilityHidden(true)
        }
        .accessibilityIdentifier("shortcutEditor.record")
    }
}

#if canImport(UIKit)
private struct KeyRecorder: UIViewRepresentable {
    @Binding var isRecording: Bool
    let onKey: (UInt16, KeyModifiers) -> Void

    func makeUIView(context: Context) -> KeyRecorderView { KeyRecorderView() }

    func updateUIView(_ view: KeyRecorderView, context: Context) {
        view.onKey = { keyCode, modifiers in
            onKey(keyCode, modifiers)
            isRecording = false
        }
        view.onCancel = { isRecording = false }
        if isRecording, !view.isFirstResponder { view.becomeFirstResponder() }
        if !isRecording, view.isFirstResponder { view.resignFirstResponder() }
    }
}

final class KeyRecorderView: UIView {
    var onKey: ((UInt16, KeyModifiers) -> Void)?
    var onCancel: (() -> Void)?
    override var canBecomeFirstResponder: Bool { true }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            guard let key = press.key, let keyCode = HIDKeyMap.virtualKey(forHIDUsage: UInt16(key.keyCode.rawValue)) else { continue }
            if KeyRecorderView.modifierKeyCodes.contains(keyCode) { continue }
            var modifiers: KeyModifiers = []
            if key.modifierFlags.contains(.control) { modifiers.insert(.control) }
            if key.modifierFlags.contains(.alternate) { modifiers.insert(.option) }
            if key.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
            if key.modifierFlags.contains(.command) { modifiers.insert(.command) }
            if keyCode == 0x35, modifiers.isEmpty { onCancel?(); return }
            onKey?(keyCode, modifiers)
            return
        }
        super.pressesBegan(presses, with: event)
    }

    /// ⌘ ⇧ ⇪ ⌥ ⌃ and their right-hand twins, and Fn.
    static let modifierKeyCodes: Set<UInt16> = [0x36, 0x37, 0x38, 0x39, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x3F]
}
#else
private struct KeyRecorder: NSViewRepresentable {
    @Binding var isRecording: Bool
    let onKey: (UInt16, KeyModifiers) -> Void

    func makeNSView(context: Context) -> KeyRecorderView { KeyRecorderView() }

    func updateNSView(_ view: KeyRecorderView, context: Context) {
        view.onKey = { keyCode, modifiers in
            onKey(keyCode, modifiers)
            isRecording = false
        }
        view.onCancel = { isRecording = false }
        if isRecording, view.window?.firstResponder !== view { view.window?.makeFirstResponder(view) }
        if !isRecording, view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) }
    }
}

final class KeyRecorderView: NSView {
    var onKey: ((UInt16, KeyModifiers) -> Void)?
    var onCancel: (() -> Void)?
    override var acceptsFirstResponder: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags
        var modifiers: KeyModifiers = []
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.command) { modifiers.insert(.command) }
        if event.keyCode == 0x35, modifiers.isEmpty { onCancel?(); return }
        onKey?(event.keyCode, modifiers)
    }
}
#endif
