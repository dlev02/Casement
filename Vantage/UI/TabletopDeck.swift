import SwiftUI
import VantageCore

/// Where things go while an iPhone Duo sits like a laptop: the inner display folded part way with
/// the fold running across it. The picture takes the half that stands up, to be seen from a
/// distance; the keyboard, trackpad and control strip take the half on the desk, a steady
/// surface to tap (the HIG's tabletop rule). Rects are in full-screen points.
nonisolated struct TabletopLayout: Equatable, Sendable {
    var picture: CGRect
    var deck: CGRect

    /// Neither half is worth splitting for below this.
    private static let minimumHalf: CGFloat = 160

    #if os(iOS)
    /// From the fold's reserved region, never the hinge angle. Nil when there's no active fold,
    /// when it runs top to bottom (held like a book, which keeps today's layout), or when a half
    /// would be too small to use.
    @available(iOS 27.1, *)
    init?(_ proxy: GeometryProxy) {
        let folds = proxy.reservedRegions(kind: .division)
            .filter { $0.isActive && $0.frame.width > $0.frame.height }
        guard let fold = folds.first else { return nil }
        // A keyboard can push the origin of the full-bleed background above the window.
        // Keep the fold in window coordinates so this never asks the host to refit.
        let frame = proxy.frame(in: .global)
        let pictureBottom = frame.minY + fold.frame.minY
        let deckTop = frame.minY + fold.frame.maxY + fold.margins.bottom
        guard pictureBottom >= Self.minimumHalf, frame.maxY - deckTop >= Self.minimumHalf else { return nil }
        picture = CGRect(x: 0, y: 0, width: frame.width, height: pictureBottom)
        deck = CGRect(x: 0, y: deckTop, width: frame.width, height: frame.maxY - deckTop)
    }

    func aboveKeyboard(bottomInset: CGFloat, accessoryHeight: CGFloat, besideTrackpad: Bool,
                       direction: LayoutDirection) -> Self {
        var layout = self
        // iOS can report only the keys in the safe area, with the separate accessory
        // on the standing panel, 16 pt clear of the division.
        let keyRowTop = min(picture.maxY - 16 - accessoryHeight, deck.maxY - bottomInset)
        let height = max(100, keyRowTop - 8)
        layout.deck = CGRect(x: 0, y: 0, width: deck.width, height: height)
        layout.picture.size.height = height - 60 // one 52 pt header and its gap
        if besideTrackpad {
            layout.picture.size.width = min(picture.width * 0.7, layout.picture.height * picture.width / picture.height)
            if direction == .rightToLeft { layout.picture.origin.x = picture.width - layout.picture.width }
        }
        return layout
    }
    #endif
}

/// What the lower half holds in tabletop. Trackpad first: a quick visit to a Mac is mostly
/// pointing and clicking.
enum TabletopDeckMode: String, CaseIterable, Identifiable {
    case trackpad, keyboard, both
    static let defaultsKey = "vantage.tabletopDeck"
    /// Whether an iPhone Duo set up like a laptop gets the split layout at all.
    static let enabledKey = "vantage.tabletopLayout"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .trackpad: "Trackpad"
        case .keyboard: "Keyboard"
        case .both: "Keyboard and Trackpad"
        }
    }
    var symbol: String {
        switch self {
        case .trackpad: "rectangle.and.hand.point.up.left"
        case .keyboard: "keyboard"
        case .both: "rectangle.split.1x2"
        }
    }
}

/// Whether the deck shows the custom drawn computer keyboard or the native iOS system keyboard
/// (QuickPath swipe typing, autocorrect, third-party keyboards) with Casement's modifier row.
enum TabletopKeyboardStyle: String, CaseIterable, Identifiable {
    case macKeys, system
    static let defaultsKey = "vantage.tabletopKeyboardStyle"

    var id: String { rawValue }
    func label(for host: HostPlatform) -> String {
        switch self {
        case .macKeys: host == .windows ? "PC Keys" : "Mac Keys"
        case .system: "System Keyboard"
        }
    }

    /// Resolves the stored preference (`""` or unknown = smart default: System Keyboard on a
    /// portrait compact screen, Mac/PC Keys on wider decks).
    static func resolve(stored: String, isPortraitCompact: Bool) -> TabletopKeyboardStyle {
        if let explicit = TabletopKeyboardStyle(rawValue: stored) {
            return explicit
        }
        return isPortraitCompact ? .system : .macKeys
    }
}

#if os(iOS)
/// The lower half in tabletop, or a full-screen companion deck.
struct TabletopDeck<Strip: View, Subheader: View>: View {
    let input: InputController
    @Binding var stickyModifiers: KeyModifiers
    let host: HostPlatform
    /// The trackpad takes the hardware keyboard (Trackpad & Keyboard, where there's no picture to).
    var takesHardwareKeyboard = false
    /// The deck is all this device's screen shows (Trackpad & Keyboard, or the picture on a
    /// connected display): a mouse moves the computer's pointer from the trackpad, a hardware
    /// keyboard keeps the on-screen keys away, an upright phone stacks the keys under the trackpad,
    /// and a phone on its side switches between the two rather than squeezing both in.
    var fillsScreen = false
    var floatsControls = false
    let headerInsets: EdgeInsets
    let besidePicture: CGFloat?
    @State private var choosingStyleFor: TabletopDeckMode?
    @State private var pendingStyle: TabletopKeyboardStyle?
    @Binding var showSystemKeyboard: Bool
    let onKey: (UInt16, KeyModifiers) -> Void
    @ViewBuilder let strip: (_ keyboardShown: Bool) -> Strip
    @ViewBuilder let subheader: () -> Subheader
    @AppStorage private var mode: TabletopDeckMode
    @AppStorage(TabletopKeyboardStyle.defaultsKey) private var storedKeyboardStyle = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private let devices = ConnectedInputDevices.shared

    /// `modeKey`: where the choice is kept (the fold's, or `ExternalDisplay.deckKey`).
    init(input: InputController, stickyModifiers: Binding<KeyModifiers>, host: HostPlatform, takesHardwareKeyboard: Bool = false,
         fillsScreen: Bool = false, floatsControls: Bool = false, headerInsets: EdgeInsets = EdgeInsets(),
         modeKey: String = TabletopDeckMode.defaultsKey,
         besidePicture: CGFloat? = nil, showSystemKeyboard: Binding<Bool> = .constant(false),
         onKey: @escaping (UInt16, KeyModifiers) -> Void, @ViewBuilder strip: @escaping (_ keyboardShown: Bool) -> Strip,
         @ViewBuilder subheader: @escaping () -> Subheader = { EmptyView() }) {
        self.input = input
        _stickyModifiers = stickyModifiers
        self.host = host
        self.takesHardwareKeyboard = takesHardwareKeyboard
        self.fillsScreen = fillsScreen
        self.floatsControls = floatsControls
        self.headerInsets = headerInsets
        self.besidePicture = besidePicture
        _showSystemKeyboard = showSystemKeyboard
        self.onKey = onKey
        self.strip = strip
        self.subheader = subheader
        _mode = AppStorage(wrappedValue: .trackpad, modeKey)
    }

    /// A phone on its side has room for one or the other.
    private var switchesInsteadOfBoth: Bool { fillsScreen && verticalSizeClass == .compact }
    /// A hardware keyboard is the keyboard.
    private var keysAway: Bool { fillsScreen && devices.hasKeyboard }
    private var shown: TabletopDeckMode {
        if keysAway { return .trackpad }
        if mode == .both && switchesInsteadOfBoth { return .trackpad }
        return mode
    }
    private var isKeyboardShown: Bool { !keysAway && shown != .trackpad }
    private var effectiveKeyboardStyle: TabletopKeyboardStyle {
        TabletopKeyboardStyle.resolve(stored: storedKeyboardStyle, isPortraitCompact: switchOnTrackpad)
    }
    private var usesSystemKeyboard: Bool { isKeyboardShown && effectiveKeyboardStyle == .system }

    private var switchOnTrackpad: Bool { horizontalSizeClass == .compact && verticalSizeClass == .regular }
    /// Past this the keys turn into tall slabs. A portrait iPad or open Duo has height to spare
    /// but not width, so there the width sets it.
    private func maxKeyboardHeight(width: CGFloat) -> CGFloat {
        fillsScreen && !switchOnTrackpad ? min(440, width * 0.42) : 440
    }
    private var floatsHeader: Bool { floatsControls && shown == .trackpad }
    private var overlaysPicker: Bool { !keysAway && switchOnTrackpad && !isKeyboardShown && !floatsHeader }

    var body: some View {
        VStack(spacing: 8) {
            if !floatsHeader && besidePicture == nil {
                header.padding(headerInsets)
                subheader().padding(headerInsets)
            }
            Group {
                if let besidePicture {
                    if shown == .both {
                        trackpad.padding(.leading, besidePicture).padding(.top, 12)
                    } else {
                        Spacer(minLength: 0)
                    }
                } else if usesSystemKeyboard {
                    systemKeyboardSurface
                } else if shown == .both {
                    GeometryReader { geometry in
                        // Give the pad every point above the full-width keys. Keep the
                        // phone's bottom third and the folded deck's larger key share.
                        let fraction: CGFloat = fillsScreen ? (switchOnTrackpad ? 1.0 / 3 : 0.55) : 0.6
                        let height = min(maxKeyboardHeight(width: geometry.size.width), geometry.size.height * fraction)
                        VStack(spacing: 12) {
                            trackpad
                            TabletopKeyboard(host: host, modifiers: $stickyModifiers, onKey: onKey)
                                .frame(height: height)
                        }
                    }
                } else if shown == .keyboard {
                    GeometryReader { geometry in
                        TabletopKeyboard(host: host, modifiers: $stickyModifiers, onKey: onKey)
                            .frame(height: min(maxKeyboardHeight(width: geometry.size.width), geometry.size.height))
                            .frame(maxHeight: .infinity, alignment: .bottom)
                    }
                } else {
                    trackpad
                }
            }
            .overlay(alignment: .topTrailing) {
                if floatsHeader {
                    VStack(alignment: .leading, spacing: 8) {
                        header
                        subheader()
                    }
                    .padding(8)
                    .padding(headerInsets)
                } else if overlaysPicker {
                    modePicker.padding(8)
                }
            }
            if besidePicture != nil { header }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.3), value: shown)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.25), value: effectiveKeyboardStyle)
        .onChange(of: usesSystemKeyboard, initial: true) { old, uses in
            if uses || old { showSystemKeyboard = uses }
        }
        .onDisappear {
            if usesSystemKeyboard { showSystemKeyboard = false }
        }
    }

    @ViewBuilder
    private var header: some View {
        if keysAway || overlaysPicker {
            strip(isKeyboardShown).frame(maxWidth: .infinity, alignment: floatsHeader ? .leading : .center)
        } else {
            HStack(spacing: 8) {
                if fillsScreen && (!isKeyboardShown || headerInsets == EdgeInsets()) {
                    strip(isKeyboardShown)
                } else {
                    // Keep the same single row even for a long custom strip. Start at
                    // the session button so the panel is always within reach.
                    ScrollView(.horizontal) {
                        strip(isKeyboardShown)
                            .environment(\.compactDeckButtons, !isKeyboardShown)
                            .fixedSize()
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize)
                    .defaultScrollAnchor(.trailing, for: .initialOffset)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                modePicker
            }
        }
    }

    @ViewBuilder
    private var systemKeyboardSurface: some View {
        if shown == .both {
            VStack(spacing: 8) {
                trackpad
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if !showSystemKeyboard {
                    showKeyboardButton
                        .transition(.opacity)
                }
            }
            .transition(.opacity)
        } else {
            ZStack {
                Color.clear
                if !showSystemKeyboard {
                    showKeyboardButton
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)
        }
    }

    private var showKeyboardButton: some View {
        Button {
            showSystemKeyboard = true
        } label: {
            Label("Show Keyboard", systemImage: "keyboard")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 18)
                .frame(minHeight: 44)
                .contentShape(.capsule)
                .glassEffect(.regular.interactive(), in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("deck.showSystemKeyboard")
    }

    private var trackpad: some View {
        TrackpadSurface(input: input, stickyModifiers: stickyModifiers, takesHardwareKeyboard: takesHardwareKeyboard,
                        readsMouse: fillsScreen)
            .background(.white.opacity(0.08), in: .rect(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.white.opacity(0.12), lineWidth: 1)
            }
    }

    private var modePicker: some View {
        HStack(spacing: 2) {
            ForEach(switchesInsteadOfBoth ? [.trackpad, .keyboard] : TabletopDeckMode.allCases) { option in
                let selected = shown == option
                let offersStyle = selected && option != .trackpad
                Button {
                    if offersStyle {
                        choosingStyleFor = option
                    } else if choosingStyleFor == nil {
                        mode = option
                    }
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: option.symbol)
                            .font(.system(size: 15, weight: .medium))
                        if offersStyle {
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                        }
                    }
                    .frame(width: 44, height: 44) // 52 pt with the capsule, like the strip's pills
                    .foregroundStyle(selected ? Color.white : .primary)
                    .background(selected ? Color.accentColor : .clear, in: .capsule)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .simultaneousGesture(LongPressGesture().onEnded { _ in
                    if option != .trackpad { choosingStyleFor = option }
                })
                .popover(isPresented: Binding(
                    get: { choosingStyleFor == option },
                    set: { if !$0 && choosingStyleFor == option { choosingStyleFor = nil } }
                ), arrowEdge: besidePicture == nil ? .top : .bottom) {
                    stylePicker(option)
                        .preferredColorScheme(.dark)
                        .presentationCompactAdaptation(.popover)
                }
                .accessibilityLabel(offersStyle ? "\(option.label), \(effectiveKeyboardStyle.label(for: host))" : option.label)
                .accessibilityHint(offersStyle ? "Choose keyboard style" : "")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier(offersStyle ? "deck.keyboardStyle" : "deck.\(option.rawValue)")
            }
        }
        .padding(4)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Lower Half")
    }

    /// A popover keeps the header in place and leaves the keyboard responder alone.
    private func stylePicker(_ target: TabletopDeckMode) -> some View {
        VStack(spacing: 0) {
            ForEach([TabletopKeyboardStyle.system, .macKeys]) { style in
                let selected = effectiveKeyboardStyle == style
                Button {
                    pendingStyle = style
                    choosingStyleFor = nil
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark")
                            .font(.body.weight(.semibold))
                            .opacity(selected ? 1 : 0)
                            .accessibilityHidden(true)
                        Text(style.label(for: host))
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .padding(.horizontal, 18)
                    .contentShape(.rect)
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .buttonStyle(.plain)
        .padding(.vertical, 6)
        .frame(minWidth: 220)
        .fixedSize()
        .onDisappear {
            // UIKit restores the previous responder as the popover closes. Changing
            // the style earlier can leave the software keyboard over Mac Keys.
            guard let pendingStyle else { return }
            self.pendingStyle = nil
            storedKeyboardStyle = pendingStyle.rawValue
            mode = target
        }
    }
}

/// A US Mac keyboard drawn on screen, five rows to fit the lower half. Every key is a real key
/// press (so ⌘C, ⌥←, Esc and the rest work) and the modifier keys are the strip's sticky
/// modifiers: tap one, then the key.
struct TabletopKeyboard: View {
    let host: HostPlatform
    @Binding var modifiers: KeyModifiers
    let onKey: (UInt16, KeyModifiers) -> Void
    /// Modifier keys latch and release with the strip's haptics; every other key plays a light
    /// `.keyPress` on iPhone, which Drew asked for: these keys are glass, with no travel to feel.
    @State private var modifierTap = ModifierTap()
    @State private var keyPresses = 0

    private static let spacing: CGFloat = 5

    var body: some View {
        GeometryReader { geometry in
            let rowHeight = (geometry.size.height - Self.spacing * CGFloat(rows.count - 1)) / CGFloat(rows.count)
            // One size for the whole keyboard, from a letter key: 17 pt on a phone, up to 25 on an iPad.
            let keyWidth = (geometry.size.width - Self.spacing * CGFloat(rows[0].count - 1)) / rows[0].reduce(0) { $0 + $1.units }
            let letterSize = min(max(min(keyWidth, rowHeight) * 0.33, 17), 25)
            VStack(spacing: Self.spacing) {
                ForEach(rows.indices, id: \.self) { index in
                    row(rows[index], width: geometry.size.width, height: rowHeight, letterSize: letterSize)
                }
            }
        }
        .haptic(trigger: modifierTap) { _, tap in tap.latched ? .latch : .unlatch }
        .haptic(.keyPress, trigger: keyPresses)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Keyboard")
    }

    private func row(_ keys: [KeyCap], width: CGFloat, height: CGFloat, letterSize: CGFloat) -> some View {
        let units = keys.reduce(0) { $0 + $1.units }
        let unit = (width - Self.spacing * CGFloat(keys.count - 1)) / units
        return HStack(spacing: Self.spacing) {
            ForEach(keys) { key in
                Group {
                    if case .arrowsUpDown = key.kind {
                        VStack(spacing: 2) {
                            keyButton(KeyCap("↑", 0x7E, name: "Up Arrow"), width: unit, height: (height - 2) / 2, letterSize: letterSize)
                            keyButton(KeyCap("↓", 0x7D, name: "Down Arrow"), width: unit, height: (height - 2) / 2, letterSize: letterSize)
                        }
                    } else {
                        keyButton(key, width: unit * key.units, height: height, letterSize: letterSize)
                    }
                }
                .frame(width: unit * key.units)
            }
        }
    }

    private func keyButton(_ key: KeyCap, width: CGFloat, height: CGFloat, letterSize: CGFloat) -> some View {
        let latched = key.modifier.map { modifiers.contains($0) } ?? false
        return Button {
            press(key)
        } label: {
            label(for: key, width: width, letterSize: letterSize)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .padding(.horizontal, key.units > 1.2 ? 6 : 0)
                .padding(.vertical, key.units > 1.2 ? 4 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: key.alignment)
        }
        .buttonStyle(KeyCapStyle(latched: latched))
        .frame(height: height)
        .accessibilityLabel(keyAccessibilityName(key))
        .accessibilityAddTraits(latched ? .isSelected : [])
    }

    private func keyAccessibilityName(_ key: KeyCap) -> String {
        guard host == .windows, let modifier = key.modifier else { return key.name }
        switch (modifier, key.code) {
        case (.option, 0x3D): return "Right Alt"
        case (.option, _): return "Alt"
        case (.command, 0x36): return "Right Windows"
        case (.command, _): return "Windows"
        default: return key.name
        }
    }

    /// Letters at `letterSize`; the other keys keep their 11, 13, 15 and 16 pt to a letter's 17.
    @ViewBuilder
    private func label(for key: KeyCap, width: CGFloat, letterSize: CGFloat) -> some View {
        let shifted = modifiers.contains(.shift)
        let scale = letterSize / 17
        if let shiftLabel = key.shiftLabel {
            VStack(spacing: 0) {
                Text(shiftLabel).font(.system(size: 11 * scale)).opacity(shifted ? 1 : 0.6)
                Text(key.label).font(.system(size: 15 * scale)).opacity(shifted ? 0.6 : 1)
            }
        } else if key.kind == .letter {
            Text(shifted ? key.label.uppercased() : key.label).font(.system(size: letterSize))
        } else {
            let text = keycapText(key, width: width)
            Text(text).font(.system(size: (text.count > 2 ? 13 : 16) * scale))
        }
    }

    /// A PC's modifiers wear their own names; the codes are the same (the host maps ⌘ to Win).
    /// On a narrow keyboard (a phone held upright) delete and caps lock wear their symbols, which
    /// a Mac keyboard also prints, instead of a cut-off word.
    private func keycapText(_ key: KeyCap, width: CGFloat) -> String {
        if width < 56 {
            if key.code == 0x33 { return "⌫" }
            if key.code == 0x39 { return "⇪" }
        }
        guard host == .windows, let modifier = key.modifier else { return key.label }
        switch modifier {
        case .control: return "ctrl"
        case .option: return "alt"
        case .command: return "win"
        default: return key.label
        }
    }

    private func press(_ key: KeyCap) {
        if let modifier = key.modifier {
            let latched = !modifiers.contains(modifier)
            if latched { modifiers.insert(modifier) } else { modifiers.remove(modifier) }
            modifierTap = ModifierTap(count: modifierTap.count + 1, latched: latched)
            return
        }
        onKey(key.code, modifiers)
        keyPresses &+= 1
        modifiers = []
    }

    private var rows: [[KeyCap]] { Self.layout }

    private static let layout: [[KeyCap]] = [
        [KeyCap("`", 0x32, shift: "~"), KeyCap("1", 0x12, shift: "!"), KeyCap("2", 0x13, shift: "@"),
         KeyCap("3", 0x14, shift: "#"), KeyCap("4", 0x15, shift: "$"), KeyCap("5", 0x17, shift: "%"),
         KeyCap("6", 0x16, shift: "^"), KeyCap("7", 0x1A, shift: "&"), KeyCap("8", 0x1C, shift: "*"),
         KeyCap("9", 0x19, shift: "("), KeyCap("0", 0x1D, shift: ")"), KeyCap("-", 0x1B, shift: "_"),
         KeyCap("=", 0x18, shift: "+"), KeyCap("delete", 0x33, units: 1.5, alignment: .bottomTrailing, name: "Delete")],
        [KeyCap("tab", 0x30, units: 1.5, alignment: .bottomLeading, name: "Tab")]
            + KeyCap.letters("qwertyuiop", codes: [0x0C, 0x0D, 0x0E, 0x0F, 0x11, 0x10, 0x20, 0x22, 0x1F, 0x23])
            + [KeyCap("[", 0x21, shift: "{"), KeyCap("]", 0x1E, shift: "}"), KeyCap("\\", 0x2A, shift: "|")],
        [KeyCap("caps lock", 0x39, units: 1.75, alignment: .bottomLeading, name: "Caps Lock")]
            + KeyCap.letters("asdfghjkl", codes: [0x00, 0x01, 0x02, 0x03, 0x05, 0x04, 0x26, 0x28, 0x25])
            + [KeyCap(";", 0x29, shift: ":"), KeyCap("'", 0x27, shift: "\""),
               KeyCap("return", 0x24, units: 1.75, alignment: .bottomTrailing, name: "Return")],
        [KeyCap("shift", 0x38, units: 2.25, alignment: .bottomLeading, modifier: .shift, name: "Shift")]
            + KeyCap.letters("zxcvbnm", codes: [0x06, 0x07, 0x08, 0x09, 0x0B, 0x2D, 0x2E])
            + [KeyCap(",", 0x2B, shift: "<"), KeyCap(".", 0x2F, shift: ">"), KeyCap("/", 0x2C, shift: "?"),
               KeyCap("shift", 0x3C, units: 2.25, alignment: .bottomTrailing, modifier: .shift, name: "Right Shift")],
        [KeyCap("esc", 0x35, name: "Escape"),
         KeyCap("⌃", 0x3B, modifier: .control, name: "Control"),
         KeyCap("⌥", 0x3A, modifier: .option, name: "Option"),
         KeyCap("⌘", 0x37, units: 1.25, modifier: .command, name: "Command"),
         KeyCap("", 0x31, units: 5, name: "Space"),
         KeyCap("⌘", 0x36, units: 1.25, modifier: .command, name: "Right Command"),
         KeyCap("⌥", 0x3D, modifier: .option, name: "Right Option"),
         KeyCap("←", 0x7B, name: "Left Arrow"),
         KeyCap(kind: .arrowsUpDown),
         KeyCap("→", 0x7C, name: "Right Arrow")],
    ]
}

/// One key: what it shows, the macOS virtual key code it sends, and its width in key units.
struct KeyCap: Identifiable {
    enum Kind: Equatable { case key, letter, arrowsUpDown }

    let id = UUID()
    var label = ""
    var shiftLabel: String?
    var code: UInt16 = 0
    var units: CGFloat = 1
    var alignment: Alignment = .center
    var modifier: KeyModifiers?
    var name = ""
    var kind = Kind.key

    init(_ label: String, _ code: UInt16, shift: String? = nil, units: CGFloat = 1, alignment: Alignment = .center,
         modifier: KeyModifiers? = nil, name: String? = nil, kind: Kind = .key) {
        self.label = label
        self.shiftLabel = shift
        self.code = code
        self.units = units
        self.alignment = alignment
        self.modifier = modifier
        self.name = name ?? label
        self.kind = kind
    }

    init(kind: Kind) {
        self.kind = kind
        self.name = "Up and Down Arrows"
    }

    static func letters(_ letters: String, codes: [UInt16]) -> [KeyCap] {
        zip(letters, codes).map { KeyCap(String($0), $1, name: String($0).uppercased(), kind: .letter) }
    }
}

/// Dark keys on the black deck, lighter while pressed; a latched modifier turns white
/// with a black label, as Shift does on the iOS keyboard.
private struct KeyCapStyle: ButtonStyle {
    let latched: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(latched ? .black : .white)
            .background(background(pressed: configuration.isPressed),
                        in: .rect(cornerRadius: 7, style: .continuous))
            .contentShape(.rect(cornerRadius: 7, style: .continuous))
    }

    private func background(pressed: Bool) -> Color {
        if latched { return .white.opacity(pressed ? 0.75 : 1) }
        return .white.opacity(pressed ? 0.32 : 0.14)
    }
}
#endif
