#if os(iOS)
import SwiftUI
import VantageCore

/// The app keys for the app in front on the computer: its built-in keys, then your shortcuts for
/// it, then yours for every app (`AppKeys`), with + at the end to make one for this app. The keys
/// change with the front app. Touch and hold a key to change it (one of yours), copy it into your
/// own (a built-in one), or add one for this app.
///
/// Two forms: glass by the control strip (the strip's App Keys), and the row above an iPhone's
/// software keyboard, which leads with esc and the modifier keys and ends with the button that
/// puts the keyboard away, with the viewport minimap beside it while the keyboard hides part of
/// the picture (`ViewportMinimap`).
struct AppKeysRow: View {
    enum Style { case floating, keyboard }

    let model: ScreenSessionModel
    var style = Style.floating
    var onHideKeyboard: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// A touch and hold opened the editor, so the release that follows mustn't also send the key.
    /// Cleared when the next press begins, never on a timer: a hold that lasted past a timer sent
    /// the key as well as opening the editor (holding Close Tab to change it closed the tab).
    @State private var heldKey: String?

    private var host: HostPlatform { model.hostPlatform }
    private var front: RunningApp? { model.frontApp }
    private var keys: [AppKey] { model.appKeys }

    var body: some View {
        switch style {
        case .floating: floating
        case .keyboard: keyboardRow
        }
    }

    // MARK: Forms

    private var floating: some View {
        ViewThatFits(in: .horizontal) {
            keyStrip
            ScrollView(.horizontal) { keyStrip }
                .scrollIndicators(.hidden)
        }
        .padding(4)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(rowLabel)
        .accessibilityIdentifier("session.appKeys")
    }

    private var keyboardRow: some View {
        HStack(spacing: 6) {
            HStack(spacing: 0) {
                keycapButton("esc", label: "Escape", keyCode: 0x35)
                modifierButton(.control, mac: "control", pc: "ctrl", label: "Control")
                modifierButton(.option, mac: "option", pc: "alt", label: "Option")
                modifierButton(.shift, mac: "shift", pc: nil, label: "Shift")
                modifierButton(.command, mac: "command", pc: "win", label: "Command")
            }
            .padding(2)
            .glassEffect(.regular.interactive(), in: .capsule)

            ViewThatFits(in: .horizontal) {
                keyStrip.padding(2)
                ScrollView(.horizontal) { keyStrip.padding(2) }
                    .scrollIndicators(.hidden)
            }
            .glassEffect(.regular.interactive(), in: .capsule)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(rowLabel)
            .accessibilityIdentifier("session.appKeys")

            Spacer(minLength: 0)

            if model.input.viewport.visibleRange != nil {
                ViewportMinimap(model: model, maxWidth: 56, maxHeight: 36)
                    .padding(4)
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 9))
                    .transition(.opacity)
            }

            Button(action: onHideKeyboard) {
                Image(systemName: "keyboard.chevron.compact.down")
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 44, height: 40)
                    .contentShape(.rect)
            }
            .buttonStyle(AppKeyButtonStyle())
            .glassEffect(.regular.interactive(), in: .capsule)
            .accessibilityLabel("Hide Keyboard")
            .accessibilityIdentifier("session.keyboardRow.hide")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.25), value: model.input.viewport.visibleRange != nil)
    }

    /// The front app's icon, then its keys and yours, then +.
    private var keyStrip: some View {
        HStack(spacing: 0) {
            if let apps = model.isAppsAvailable ? model.apps : nil, let front {
                AppIconImage(apps: apps, app: front, size: 24)
                    .frame(width: 34, height: 40)
                    .transition(.opacity.combined(with: .scale(scale: 0.7)))
                    .id("icon." + (front.bundleID ?? front.name))
            }
            ForEach(keys) { key in
                keyButton(key)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.8)))
            }
            Button { model.addShortcutForFrontApp() } label: {
                Image(systemName: "plus")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 40, height: 40)
                    .contentShape(.rect)
            }
            .buttonStyle(AppKeyButtonStyle())
            .foregroundStyle(.secondary)
            .accessibilityLabel(front.map { "Add Shortcut for \($0.name)" } ?? "Add Shortcut")
            .accessibilityIdentifier("session.appKeys.add")
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0.1), value: keys.map(\.id))
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0.1), value: front?.bundleID)
    }

    private func edit(_ key: AppKey) {
        if let id = key.shortcutID { model.editShortcut(id) } else { model.addShortcutForFrontApp(startingFrom: key) }
    }

    private var rowLabel: String {
        front.map { "App Keys for \($0.name)" } ?? "Your Shortcuts"
    }

    // MARK: Keys

    /// Tap sends the key. Touch and hold opens the editor straight away (no menu: a system menu
    /// in the session leaves iOS's keyboard up): one of yours to change, a built-in one as a copy
    /// for this app.
    private func keyButton(_ key: AppKey) -> some View {
        Button {
            if heldKey == key.id { heldKey = nil; return }
            model.send(key)
        } label: {
            Group {
                if let symbol = key.symbol {
                    Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                } else {
                    Text(key.notation(for: host))
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 6)
                }
            }
            .frame(minWidth: 40, minHeight: 40)
            .contentShape(.rect)
        }
        .buttonStyle(AppKeyButtonStyle(onPress: { heldKey = nil }))
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in
            heldKey = key.id
            edit(key)
        })
        .accessibilityAction(named: key.isOwn ? "Edit Shortcut" : "Edit a Copy") { edit(key) }
        .accessibilityLabel(key.name)
        .accessibilityHint(ShortcutNotation.spoken(keyCode: key.keyCode, modifiers: key.modifiers, platform: host))
        .accessibilityIdentifier("session.appKey.\(key.id)")
    }

    private func keycapButton(_ text: String, label: String, keyCode: UInt16) -> some View {
        Button {
            model.tapChord(keyCode: keyCode, modifiers: model.stickyModifiers)
            model.stickyModifiers = []
        } label: {
            Text(text)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 40, height: 40)
                .contentShape(.rect)
        }
        .buttonStyle(AppKeyButtonStyle())
        .accessibilityLabel(label)
        .accessibilityIdentifier("session.keyboardRow.escape")
    }

    /// Held for the next key, like the strip's.
    private func modifierButton(_ modifier: KeyModifiers, mac: String, pc: String?, label: String) -> some View {
        let isOn = model.stickyModifiers.contains(modifier)
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                if isOn { model.stickyModifiers.remove(modifier) } else { model.stickyModifiers.insert(modifier) }
            }
        } label: {
            Group {
                if host == .windows, let pc {
                    Text(pc).font(.system(size: 13, weight: .semibold))
                } else {
                    Image(systemName: mac).font(.system(size: 16, weight: .medium))
                }
            }
            .frame(width: 36, height: 40)
            .contentShape(.rect)
        }
        .buttonStyle(AppKeyButtonStyle(isActive: isOn))
        .accessibilityLabel(
            host == .windows
                ? (modifier == .option ? "Alt" : modifier == .command ? "Windows" : label)
                : label
        )
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .haptic(trigger: isOn) { _, on in on ? .latch : .unlatch }
    }
}

/// A key on glass: no chrome of its own, a soft press highlight, tinted while held.
private struct AppKeyButtonStyle: ButtonStyle {
    var isActive = false
    /// Told when a press begins, before any hold on it can be recognized.
    var onPress: (() -> Void)?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, pressed in if pressed { onPress?() } }
            .foregroundStyle(isActive ? Color.accentColor : Color.primary)
            .background {
                Capsule()
                    .fill(isActive ? Color.accentColor.opacity(0.2) : Color.primary.opacity(configuration.isPressed ? 0.12 : 0))
                    .padding(2)
            }
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
            .accessibilityShowsLargeContentViewer()
    }
}
#endif
