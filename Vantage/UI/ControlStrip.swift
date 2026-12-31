import SwiftUI
import VantageCore

/// Floating session controls: the controls in the Mac's `ControlStripLayout`, then the session
/// menu and the collapse button. Collapses to a compact pill. Both states sit on one glass
/// surface that resizes between them instead of cutting.
struct ControlStrip: View {
    @Binding var isCollapsed: Bool
    @Binding var dock: ToolbarDock
    @Binding var stickyModifiers: KeyModifiers
    @Binding var touchMode: InputController.TouchMode
    let onKey: (UInt16, KeyModifiers) -> Void
    /// Sends a host shortcut (the session may ask first, see `ScreenSessionModel.sendShortcut`);
    /// nil sends its chord through `onKey`.
    var onShortcut: ((HostShortcut) -> Void)?
    let onShowKeyboard: () -> Void
    let onClipboard: (ClipboardCommand) -> Void
    var clipboardUnavailable: (ClipboardCommand) -> String? = { _ in nil }
    let onSendPassword: () -> Void
    let onHostCommand: (HostCommand) -> Void
    let onDisconnect: () -> Void
    /// Dictation is listening (the mic button shows as active).
    var isDictating = false
    var onDictation: (DictationPress) -> Void = { _ in }
    /// Opens the recent dictations from the session menu; nil (history off) leaves the item out.
    var onShowDictationHistory: (() -> Void)?
    /// Set while the strip is being dragged between corners, so the button under the finger
    /// doesn't also fire when it's let go.
    var tapGuard: StripTapGuard?
    /// The controls and your shortcuts to show, in order (the session resolves the Mac's own
    /// layout or the default). The session menu and the collapse button always follow them.
    var entries: [StripEntry] = ControlStripLayout.platformStandard.visibleItems().map(StripEntry.item)
    /// Your shortcuts, for the places in `entries` that name one; a place whose shortcut isn't
    /// here is left out.
    var shortcuts: [CustomShortcut] = []
    /// App Keys, and sending your shortcuts.
    var appKeys = AppKeysAction()
    /// Opens the controls editor from the session menu; nil leaves the menu item out.
    var onCustomize: (() -> Void)?
    /// The Mac Audio toggle (the session owns the player and the per-Mac setting).
    var macAudio = MacAudioToggle()
    var curtain = CurtainToggle()
    var fitDisplay = FitDisplayToggle()
    var quality = QualityChoice()
    /// The Connection card is showing; `onToggleConnection` nil leaves the item out (Trackpad &
    /// Keyboard has no picture to describe).
    var isShowingConnection = false
    var onToggleConnection: (() -> Void)?
    /// Send File and the Transfers list (the session owns the transfers).
    var files = SendFileAction()
    /// The Apps rail and Fill Windows (iPhone and iPad, a Mac host).
    var apps = AppsAction()
    /// Starts Siri on the computer; the session leaves the item out where the host can't.
    var onOpenSiri: () -> Void = {}
    /// Opens the session panel in place of the session menu (iPhone and iPad); nil keeps the menu
    /// (the Mac, visionOS, the editor's preview).
    var onShowSessionPanel: (() -> Void)?
    var isShowingSessionPanel = false
    /// Freezes the picture to select its text (iPhone, iPad and Vision Pro, where Live Text runs);
    /// nil leaves the item and the menu row out.
    var onSelectText: (() -> Void)?
    /// What the host runs: names the controls (Search or Spotlight, Win or ⌘) and picks the
    /// shortcuts they send. Nil (the default layout's preview) shows the Mac's names.
    var host: HostPlatform?
    var isWindowSession = false
    /// Whether the collapse/expand button sits at the trailing end of the strip (always on in
    /// floating sessions; omitted on a deck while a keyboard is showing to keep one compact row).
    var showsCollapseButton = true
    var isLiveMicActive = false
    /// Which way the strip runs, and for a vertical one the height its columns have. A deck, the
    /// visionOS ornament and the editor's preview are always horizontal.
    var orientation = StripOrientation.horizontal
    var availableHeight: CGFloat = .infinity
    /// The saved choice behind `orientation`, for the Mac's menus; nil leaves it out of them.
    var layoutChoice: Binding<StripOrientation>?
    var onAutoCollapse: () -> Void = {}
    /// A picture of the strip for the controls editor: plain glass, and nothing for VoiceOver
    /// (the editor describes it instead).
    var isPreview = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    /// The last modifier the user tapped, for its haptic. Modifiers that clear themselves after a
    /// key press stay quiet; only your own tap latches or releases one.
    @State private var modifierTap = ModifierTap()
    #if os(iOS)
    /// The strip's Send Files popover: Choose Files… or Choose Photos… (never a system `Menu`,
    /// which raises the software keyboard in an iOS session).
    @State private var isChoosingSendSource = false
    @State private var isChoosingClipboard = false
    #endif

    private var noun: HostNoun { HostNoun(host) }
    private var items: [StripItem] { entries.compactMap(\.item) }
    private var isVertical: Bool { orientation == .vertical }

    var body: some View {
        if isPreview {
            glassSurface // its buttons are hidden inside the glass, see `expanded`
        } else {
            liveSurface
        }
    }

    @ViewBuilder private var liveSurface: some View {
        #if os(visionOS)
        // On visionOS the strip sits in an ornament under the window, so there are no corners to
        // move it between; it only collapses.
        glassSurface
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: isCollapsed ? "Expand controls" : "Collapse controls") { toggleCollapsed() }
        #else
        glassSurface
            #if os(macOS)
            .pointerStyle(.default) // the session hides the pointer over the Mac's picture only
            #endif
            .haptic(trigger: modifierTap) { _, tap in tap.latched ? .latch : .unlatch }
            .accessibilityElement(children: .contain)
            .accessibilityValue(dock.label)
            .accessibilityAction(named: isCollapsed ? "Expand controls" : "Collapse controls") { toggleCollapsed() }
            .accessibilityAction(named: "Move to top left") { move(to: .topLeft) }
            .accessibilityAction(named: "Move to top right") { move(to: .topRight) }
            .accessibilityAction(named: "Move to bottom left") { move(to: .bottomLeft) }
            .accessibilityAction(named: "Move to bottom right") { move(to: .bottomRight) }
            #if os(macOS)
            // Not on iPhone and iPad: any system menu in a session leaves iOS's type-to-select
            // keyboard input on the picture, and the software keyboard comes up and stays (the
            // session panel's Move Controls and dragging do the same there).
            .contextMenu {
                Section("Move Controls") {
                    ForEach(ToolbarDock.allCases) { position in
                        Button { move(to: position) } label: { Label(position.label, systemImage: position.symbol) }
                    }
                }
                layoutPicker
            }
            #endif
        #endif
    }

    #if os(visionOS)
    /// visionOS has no Liquid Glass; each category group sits in its own system glass pill inside
    /// the ornament.
    @ViewBuilder private var glassSurface: some View {
        if isCollapsed {
            compact
                .glassBackgroundEffect(in: .capsule)
                .transition(.blurReplace)
        } else {
            expanded
                .transition(.blurReplace)
        }
    }
    #else
    /// Separate Liquid Glass pills per category group when expanded, collapsing into one compact
    /// pill anchored at the docked corner. `GlassEffectContainer` keeps the pills visually cohesive
    /// as one draggable strip.
    private var glassSurface: some View {
        GlassEffectContainer(spacing: Self.pillSpacing) {
            ZStack(alignment: dock.alignment) {
                if isCollapsed {
                    compact
                        .clipShape(.rect(cornerRadius: stripCornerRadius))
                        .glassEffect(glass, in: .rect(cornerRadius: stripCornerRadius))
                        .transition(contentTransition)
                } else {
                    expanded
                        .transition(contentTransition)
                }
            }
        }
    }

    /// Glass that answers a finger on iPad; a plain pane on the Mac, where the buttons on it
    /// highlight under the pointer instead.
    private var glass: Glass {
        #if os(macOS)
        .regular
        #else
        isPreview ? .regular : .regular.interactive()
        #endif
    }

    private var contentTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: AnyTransition(StripContentTransition(anchor: dock.anchor))
                .animation(.smooth(duration: 0.26).delay(0.07)),
            removal: AnyTransition(StripContentTransition(anchor: dock.anchor))
                .animation(.easeOut(duration: 0.12)))
    }
    #endif

    // MARK: States

    private var compactItems: [StripItem] {
        #if os(iOS)
        let keyboard = !ConnectedInputDevices.shared.hasKeyboard
        #else
        let keyboard = !StripItem.unavailableHere.contains(.keyboard)
        #endif
        return items.filter { ($0 == .dictate && !isLiveMicActive) || ($0 == .keyboard && keyboard) }
    }

    private var keptShortcuts: ArraySlice<CustomShortcut> {
        slots.compactMap { slot -> CustomShortcut? in
            guard case .shortcut(let shortcut) = slot, shortcut.keepWhenCollapsed else { return nil }
            return shortcut
        }.prefix(2)
    }

    @ViewBuilder private var compact: some View {
        if isVertical {
            // The corner's end first, as in `columns`, so the collapse button never moves.
            VStack(spacing: 0) {
                if dock.isTop {
                    if showsCollapseButton { collapseButton }
                    sessionMenu
                }
                compactControls
                if !dock.isTop {
                    sessionMenu
                    if showsCollapseButton { collapseButton }
                }
            }
            .padding(4)
        } else {
            HStack(spacing: 0) {
                compactControls
                sessionMenu
                if showsCollapseButton { collapseButton }
            }
            .padding(4)
        }
    }

    @ViewBuilder private var compactControls: some View {
        ForEach(keptShortcuts) { ownShortcutButton($0) }
        ForEach(compactItems) { item in
            itemView(item)
        }
    }

    /// The layout in one row where it fits, otherwise in two to five rows split where the
    /// category changes (see `ControlStripLayout.rows`), or, where whole groups would need
    /// another row, carrying a group on into the next one.
    private var expanded: some View {
        Group {
            if isVertical {
                columnsView
            } else {
                ViewThatFits(in: .horizontal) {
                    ForEach(Array(rowLayouts.enumerated()), id: \.offset) { _, rows in
                        rowsView(rows)
                    }
                }
            }
        }
        // Glass hosts its content in a view of its own, so hiding the preview has to happen in
        // here: an `accessibilityHidden` outside the glass doesn't reach these buttons.
        .accessibilityHidden(isPreview)
    }

    /// The layout followed by the fixed trailing buttons.
    private var slots: [StripSlot] { placedSlots + fixedSlots }

    private var fixedSlots: [StripSlot] { showsCollapseButton ? [.menu, .collapse] : [.menu] }

    private var placedSlots: [StripSlot] {
        let known = Dictionary(shortcuts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return entries.compactMap { entry in
            switch entry {
            case .item(let item): .item(item)
            case .shortcut(let id): known[id].map(StripSlot.shortcut)
            }
        }
    }

    private static let pillSpacing: CGFloat = 8
    /// Disconnect keeps a little distance from whatever it follows.
    private static let disconnectGap: CGFloat = 12
    private static let columnMetrics = ControlStripLayout.ColumnMetrics(button: stripButtonSide, gap: pillSpacing)

    /// A vertical strip's columns, side by side (`ControlStripLayout.columns`).
    private var columns: [[StripSlot]] {
        ControlStripLayout.columns(placedSlots, fixed: fixedSlots, dock: dock, maxLength: availableHeight,
                                   metrics: Self.columnMetrics,
                                   extra: { $0 == .item(.disconnect) ? Self.disconnectGap : 0 }) { $0.category }
    }

    /// How wide the strip is when vertical, for the session to tell whether its cards fit beside it.
    var verticalWidth: CGFloat { Self.columnMetrics.width(columns: isCollapsed ? 1 : columns.count) }

    /// Candidates from fewest rows to most, dropping counts that can't be filled. Each count
    /// tries whole groups first, then the same count with a group carried on into the next row,
    /// so a phone gets three rows rather than four before it gets another row.
    private var rowLayouts: [[[StripSlot]]] {
        let slots = self.slots
        // Each category change opens a new pill: 8 pt gap plus 4 pt padding on each facing end.
        let pillBreakWeight = (Self.pillSpacing + 8) / stripButtonSide
        var layouts: [[[StripSlot]]] = []
        for count in 1...5 {
            for splitting in [false, true] {
                let rows = ControlStripLayout.rows(slots, count: count, separatorWeight: pillBreakWeight,
                                                   splittingGroups: splitting) { $0.category }
                guard rows.count == count, !layouts.contains(rows) else { continue }
                layouts.append(rows)
            }
        }
        return layouts
    }

    /// Splits a row into contiguous runs of the same category so each group renders in its own pill.
    private func pillGroups(in row: [StripSlot]) -> [[StripSlot]] {
        var groups: [[StripSlot]] = []
        for slot in row {
            if let last = groups.last?.last, last.category == slot.category {
                groups[groups.count - 1].append(slot)
            } else {
                groups.append([slot])
            }
        }
        return groups
    }

    /// Columns meet the docked edge, so the collapse button stays in the corner.
    private var columnsView: some View {
        HStack(alignment: dock.isTop ? .top : .bottom, spacing: Self.pillSpacing) {
            ForEach(columns, id: \.first) { column in
                VStack(spacing: Self.pillSpacing) {
                    ForEach(pillGroups(in: column), id: \.first) { group in
                        pillView(group)
                    }
                }
            }
        }
    }

    private func rowsView(_ rows: [[StripSlot]]) -> some View {
        VStack(alignment: rowAlignment, spacing: Self.pillSpacing) {
            ForEach(rows, id: \.first) { row in
                HStack(spacing: Self.pillSpacing) {
                    ForEach(pillGroups(in: row), id: \.first) { group in
                        pillView(group)
                    }
                }
            }
        }
    }

    @ViewBuilder private func pillView(_ group: [StripSlot]) -> some View {
        let line = isVertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        let content = line {
            ForEach(Array(group.enumerated()), id: \.element) { index, slot in
                slotView(slot)
                    .padding(isVertical ? .top : .leading, index > 0 && slot == .item(.disconnect) ? Self.disconnectGap : 0)
            }
        }
        .padding(4)
        #if os(visionOS)
        content.glassBackgroundEffect(in: .capsule)
        #else
        content
            .clipShape(.rect(cornerRadius: stripCornerRadius))
            .glassEffect(glass, in: .rect(cornerRadius: stripCornerRadius))
        #endif
    }

    /// Short rows line up with the docked edge, so the collapse button stays in the corner.
    private var rowAlignment: HorizontalAlignment {
        #if os(visionOS)
        .center
        #else
        dock.isLeading ? .leading : .trailing
        #endif
    }

    // MARK: Items

    @ViewBuilder private func slotView(_ slot: StripSlot) -> some View {
        switch slot {
        case .item(let item): itemView(item)
        case .shortcut(let shortcut): ownShortcutButton(shortcut)
        case .menu: sessionMenu
        case .collapse: collapseButton
        }
    }

    @ViewBuilder private func itemView(_ item: StripItem) -> some View {
        switch item {
        case .control: modifierButton(item, .control)
        case .option: modifierButton(item, .option)
        case .command: modifierButton(item, .command)
        case .shift: modifierButton(item, .shift)
        case .escape: keyButton(item, 0x35)
        case .tab: keyButton(item, 0x30)
        case .leftArrow: keyButton(item, 0x7B)
        case .upArrow: keyButton(item, 0x7E)
        case .downArrow: keyButton(item, 0x7D)
        case .rightArrow: keyButton(item, 0x7C)
        case .startMenu, .spotlight, .missionControl, .applicationWindows, .showDesktop, .taskManager, .undo, .redo: shortcutButton(item)
        case .typePassword: passwordButton
        case .sendClipboard: clipboardButton
        case .sendFile: sendFileButton
        case .macAudio: macAudioButton
        case .curtain: curtainButton
        case .dictate: dictationButton
        case .keyboard: keyboardButton
        case .disconnect: disconnectButton
        case .apps: appsButton
        case .appKeys: appKeysButton
        case .siri: siriButton
        case .touchMode: touchModeButton
        case .selectText: selectTextButton
        }
    }

    /// Freezes the picture with Live Text over it; the strip gives way to Done until it closes.
    @ViewBuilder private var selectTextButton: some View {
        if let onSelectText {
            Button { guarded(onSelectText) } label: {
                Image(systemName: StripItem.selectText.symbol)
            }
            .buttonStyle(StripButtonStyle())
            .help(StripItem.selectText.label)
            .accessibilityLabel(StripItem.selectText.label)
            .accessibilityHint("Freezes \(noun.thePossessive) screen so you can select and copy its text.")
            .accessibilityIdentifier("session.toolbar.selectText")
        }
    }

    /// Trackpad or Direct Touch, one tap to switch: the glyph is the mode in use, as in the
    /// session panel. Left off a Mac and Vision Pro (`StripItem.unavailableHere`).
    private var touchModeButton: some View {
        Button {
            guarded {
                withAnimation(.snappy(duration: 0.2)) { touchMode = touchMode == .direct ? .trackpad : .direct }
            }
        } label: {
            Image(systemName: touchMode.symbol)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(StripButtonStyle())
        .help(StripItem.touchMode.label)
        .accessibilityLabel(StripItem.touchMode.label)
        .accessibilityValue(touchMode.label)
        .accessibilityHint("Switches between \(InputController.TouchMode.trackpad.label) and \(InputController.TouchMode.direct.label).")
        .accessibilityIdentifier("session.toolbar.touchMode")
    }

    /// The front app's icon with ⌘ on its corner: opens the row of keys for that app. A PC (no
    /// apps listed) shows a plain keyboard glyph with no ⌘, and the row holds only your shortcuts.
    private var appKeysButton: some View {
        Button { guarded(appKeys.onToggle) } label: {
            AppKeysGlyph(apps: appKeys.apps, front: appKeys.frontApp, host: host)
        }
        .buttonStyle(StripButtonStyle(isActive: appKeys.isOpen))
        .help(StripItem.appKeys.label)
        .accessibilityLabel(StripItem.appKeys.label)
        .accessibilityValue([appKeys.frontApp?.name, appKeys.isOpen ? "Open" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(host == .windows ? "Shows your own shortcuts."
                           : "Shows shortcuts for the app in front on \(noun.the), and your own.")
        .accessibilityIdentifier("session.toolbar.appKeys")
    }

    /// One of your shortcuts: its symbol, or its chord written out when it has none.
    private func ownShortcutButton(_ shortcut: CustomShortcut) -> some View {
        Button {
            guarded {
                appKeys.onSend(shortcut)
                if !stickyModifiers.isEmpty { withAnimation(.snappy(duration: 0.2)) { stickyModifiers = [] } }
            }
        } label: {
            if let symbol = shortcut.symbol {
                Image(systemName: symbol)
            } else {
                Text(shortcut.notation(for: host))
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: stripButtonSide - 6)
            }
        }
        .buttonStyle(StripButtonStyle())
        .help("\(shortcut.displayName(for: host)) (\(shortcut.notation(for: host)))")
        .accessibilityLabel(shortcut.displayName(for: host))
        .accessibilityHint(ShortcutNotation.spoken(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers, platform: host))
        .accessibilityIdentifier("session.toolbar.shortcut.\(shortcut.id.uuidString)")
    }

    private var siriButton: some View {
        Button { guarded { onOpenSiri(); afterAction(.siri) } } label: {
            Image(systemName: StripItem.siri.symbol)
        }
        .buttonStyle(StripButtonStyle())
        .help("Siri")
        .accessibilityLabel("Siri")
        .accessibilityHint("Starts Siri on \(noun.the).")
        .accessibilityIdentifier("session.toolbar.siri")
    }

    /// The front apps' icons fanned like a small deck; it opens the Apps rail, and the icons fly
    /// out of it. Shown only where the host lists its apps (the session leaves it out otherwise).
    @ViewBuilder private var appsButton: some View {
        if let model = apps.apps {
            Button { guarded(apps.onToggleRail) } label: {
                AppsStackGlyph(apps: model, isLifted: apps.isRailOpen)
            }
            .buttonStyle(StripButtonStyle(isActive: apps.isRailOpen))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { apps.onStackFrame($0) }
            .help(StripItem.apps.label)
            .accessibilityLabel(StripItem.apps.label)
            .accessibilityValue(apps.isRailOpen ? "Open" : "")
            .accessibilityHint("Shows the apps open on \(noun.the).")
            .accessibilityIdentifier("session.toolbar.apps")
        }
    }

    /// Red so it reads as the way out. No confirmation: reconnecting is one tap, and the tap
    /// guard already keeps a drag of the strip from landing here.
    private var disconnectButton: some View {
        Button { guarded(onDisconnect) } label: {
            Image(systemName: StripItem.disconnect.symbol)
        }
        .buttonStyle(StripButtonStyle(tint: .red))
        .help("Disconnect")
        .accessibilityLabel("Disconnect")
        .accessibilityIdentifier("session.toolbar.disconnect")
    }

    /// A toggle like the modifier keys: tinted and filled while the host's sound plays here. Dimmed,
    /// with the reason as its VoiceOver hint, when the host can't send audio.
    private var curtainButton: some View {
        Button { guarded(toggleCurtain) } label: {
            Image(systemName: curtain.isOn ? "curtains.closed" : StripItem.curtain.symbol)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(StripButtonStyle(isActive: curtain.isOn, isDimmed: curtain.unavailableReason != nil))
        .disabled(curtain.unavailableReason != nil)
        .help(StripItem.curtain.label)
        .accessibilityLabel(StripItem.curtain.label)
        .accessibilityValue(curtain.isOn ? "On" : "Off")
        .accessibilityHint(curtain.unavailableReason ?? StripItem.curtain.detail(for: host))
        .accessibilityIdentifier("session.toolbar.curtain")
    }

    private var macAudioButton: some View {
        let isOn = macAudio.isOn
        return Button { guarded(toggleMacAudio) } label: {
            Image(systemName: isOn ? "speaker.wave.2.fill" : StripItem.macAudio.symbol)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(StripButtonStyle(isActive: isOn, isDimmed: macAudio.unavailableReason != nil))
        .disabled(macAudio.unavailableReason != nil)
        .help(StripItem.macAudio.label(for: host))
        .accessibilityLabel(StripItem.macAudio.label(for: host))
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityHint(macAudio.unavailableReason ?? "Plays \(noun.thePossessive) sound on \(LocalDevice.this).")
        .accessibilityIdentifier("session.toolbar.macAudio")
    }

    /// Opens the Files picker (on iPhone and iPad, a compact popover choosing Files or Photos).
    /// Isolated in its own leaf view so 10 Hz transfer progress updates only re-evaluate this
    /// button rather than `ControlStrip` or `RemoteSessionLayout`.
    @ViewBuilder private var sendFileButton: some View {
        #if os(iOS)
        SendFileStripButton(files: files, noun: noun, tapGuard: tapGuard,
                            isChoosingSendSource: $isChoosingSendSource,
                            onPickSource: { pickSendSource($0) })
        #else
        SendFileStripButton(files: files, noun: noun, tapGuard: tapGuard,
                            onAfterSend: { afterAction(.sendFile) })
        #endif
    }

    #if os(iOS)
    /// Closes the popover first, then opens the chosen picker once it has gone so the system sheet
    /// never fights the popover's dismissal.
    private func pickSendSource(_ action: @escaping @MainActor () -> Void) {
        isChoosingSendSource = false
        afterAction(.sendFile)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            action()
        }
    }
    #endif

    private func toggleCurtain() {
        withAnimation(.snappy(duration: 0.2)) { curtain.onToggle() }
    }

    private func toggleMacAudio() {
        withAnimation(.snappy(duration: 0.2)) { macAudio.onToggle() }
    }

    private var clipboardButton: some View {
        Group {
            #if os(iOS)
            // A system menu can leave the session's software keyboard up after dismissal.
            Button { guarded { isChoosingClipboard = true } } label: {
                Image(systemName: StripItem.sendClipboard.symbol)
            }
            .popover(isPresented: $isChoosingClipboard) {
                VStack(alignment: .leading, spacing: 0) {
                    clipboardCommands
                }
                .buttonStyle(.plain)
                .padding(.vertical, 6)
                .frame(minWidth: 236)
                .fixedSize(horizontal: false, vertical: true)
                .preferredColorScheme(colorScheme)
                .presentationCompactAdaptation(.popover)
            }
            #else
            Menu {
                clipboardCommands
            } label: {
                Image(systemName: StripItem.sendClipboard.symbol)
            }
            .menuOrder(.fixed)
            .menuIndicator(.hidden)
            #endif
        }
        .buttonStyle(StripButtonStyle())
        .disabled(tapGuard?.isDragging == true)
        .help("Clipboard")
        .accessibilityLabel("Clipboard")
        .accessibilityHint("Choose whether to paste from \(noun.the) or \(LocalDevice.this).")
        .accessibilityIdentifier("session.toolbar.clipboard")
    }

    @ViewBuilder private var clipboardCommands: some View {
        ForEach(ClipboardCommand.allCases, id: \.self) { command in
            if command != .pasteFromComputer { Divider() }
            Button {
                guarded {
                    #if os(iOS)
                    isChoosingClipboard = false
                    #endif
                    onClipboard(command)
                    afterAction(.sendClipboard)
                }
            } label: {
                Label(command.label(for: noun), systemImage: command.symbol(for: noun))
                    #if os(iOS)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(.rect)
                    #endif
            }
            .disabled(clipboardUnavailable(command) != nil)
            .accessibilityIdentifier("session.menu.\(command.rawValue)")
        }
    }

    private var passwordButton: some View {
        Button { guarded { onSendPassword(); afterAction(.typePassword) } } label: {
            Image(systemName: "key.radiowaves.forward")
        }
        .buttonStyle(StripButtonStyle())
        .help("Type Password")
        .accessibilityLabel("Type Password")
        .accessibilityHint("Types \(noun.thePossessive) saved password and presses Return.")
    }

    /// The host's shortcut for this slot. Start and Task Manager have none on a Mac, where the
    /// strip never shows them; the default layout's preview shows them as on a PC.
    @ViewBuilder private func shortcutButton(_ item: StripItem) -> some View {
        if let shortcut = HostShortcut.forItem(item, on: host) ?? HostShortcut.forItem(item, on: .windows) {
            Button { guarded { send(shortcut); afterAction(item) } } label: {
                Image(systemName: shortcut.symbol)
            }
            .buttonStyle(StripButtonStyle())
            .help(shortcut.label)
            .accessibilityLabel(shortcut.label)
        }
    }

    /// Collapses an expanded strip after a one-shot action on compact screens so multi-row pills
    /// don't linger over whatever just opened (Spotlight, Mission Control, file picker).
    private func afterAction(_ item: StripItem) {
        #if os(iOS)
        guard item.collapsesStrip, !isCollapsed, !isPreview,
              horizontalSizeClass == .compact || verticalSizeClass == .compact else { return }
        withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.35, bounce: 0.1)) {
            onAutoCollapse()
        }
        #endif
    }

    /// Shortcuts ignore whatever modifiers are being held — ⌃↑ means Mission Control, not
    /// ⇧⌃↑ — and clear them, the same as tapping a key.
    private func send(_ shortcut: HostShortcut) {
        if let onShortcut { onShortcut(shortcut) } else { onKey(shortcut.keyCode, shortcut.modifiers) }
        if !stickyModifiers.isEmpty {
            withAnimation(.snappy(duration: 0.2)) { stickyModifiers = [] }
        }
    }

    // MARK: Buttons

    /// Hold to talk (release stops), or tap to start and tap again to stop. A drag gesture
    /// rather than a Button so push-to-talk and cancellation are both visible.
    private var dictationButton: some View {
        DictationStripButton(isActive: isDictating, tapGuard: tapGuard, onPress: onDictation)
    }

    private var keyboardButton: some View {
        Button { guarded(onShowKeyboard) } label: {
            Image(systemName: "keyboard")
        }
        .buttonStyle(StripButtonStyle())
        .help("Keyboard")
        .accessibilityLabel("Keyboard")
    }

    private var collapseButton: some View {
        Button { guarded(toggleCollapsed) } label: {
            Image(systemName: collapseSymbol)
                .font(.system(size: stripGlyphSize, weight: .semibold)) // fixed like the other glyphs; it outgrew its 44 pt at large text sizes
        }
        .buttonStyle(StripButtonStyle())
        .help(isCollapsed ? "Expand Controls" : "Collapse Controls")
        .accessibilityLabel(isCollapsed ? "Expand controls" : "Collapse controls")
        .accessibilityIdentifier("session.toolbar.collapse")
        .accessibilityHint("Drag the controls to move them to another corner.")
    }

    /// Points the way the strip will go. The vertical ones are the wide, flat chevrons: a plain
    /// chevron up is the Control key's glyph.
    private var collapseSymbol: String {
        if isVertical { return isCollapsed == dock.isTop ? "chevron.compact.down" : "chevron.compact.up" }
        return isCollapsed == dock.isLeading ? "chevron.right" : "chevron.left"
    }

    @ViewBuilder private var sessionMenu: some View {
        if let onShowSessionPanel {
            Button { guarded(onShowSessionPanel) } label: {
                Image(systemName: "ellipsis.circle")
            }
            .buttonStyle(StripButtonStyle(isActive: isShowingSessionPanel))
            .help("Session Panel")
            .accessibilityLabel("Session Panel")
            .accessibilityValue(isShowingSessionPanel ? "Open" : "")
            .accessibilityIdentifier("session.toolbar.sessionPanel")
        } else {
            systemSessionMenu
        }
    }

    private var systemSessionMenu: some View {
        Menu {
            #if os(iOS)
            if usesShortMenu {
                shortMenu
            } else {
                fullMenu
            }
            #else
            fullMenu
            #endif
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuOrder(.fixed)
        .buttonStyle(StripButtonStyle())
        .disabled(tapGuard?.isDragging == true) // a drag that starts here mustn't open the menu
        .help("Session Menu")
        .accessibilityLabel("Session Menu")
    }

    #if os(iOS)
    /// A phone shows about seven rows in landscape, far fewer than the full menu has. Its menu
    /// stays short enough to read without scrolling, with the longer lists one level down.
    private var usesShortMenu: Bool { horizontalSizeClass == .compact || verticalSizeClass == .compact }

    @ViewBuilder private var shortMenu: some View {
        Section {
            Menu {
                touchPicker
            } label: {
                Label(touchMode.label, systemImage: touchMode.symbol)
            }
            audioAndCurtainRows
            Menu {
                fileRows
            } label: {
                Label("Files & Clipboard", systemImage: "doc.on.clipboard")
            }
            Menu {
                appsRows
                if !isWindowSession { fitDisplayRow }
                qualityPicker
                connectionRow
                if !isWindowSession {
                    passwordRow
                    hostRows
                }
            } label: {
                Label(noun.name, systemImage: noun.symbol)
            }
            Menu {
                controlsRows
            } label: {
                Label("Controls", systemImage: "slider.horizontal.3")
            }
        }
        Section { disconnectRow }
    }

    private var touchPicker: some View {
        Picker("Touch", selection: $touchMode) {
            ForEach(InputController.TouchMode.allCases) { mode in
                Label(mode.label, systemImage: mode.symbol).tag(mode)
            }
        }
        .pickerStyle(.inline)
    }
    #endif

    @ViewBuilder private var fullMenu: some View {
        #if os(iOS) // look and pinch, and a Mac's own pointer, always point absolutely
        touchPicker
        #endif

        Section {
            audioAndCurtainRows
            appsRows
            if !isWindowSession { fitDisplayRow }
            qualityPicker
            connectionRow
            fileRows
            selectTextRow
            if !isWindowSession { passwordRow }
        }

        if !isWindowSession { Section(noun.name) { hostRows } }

        Section { controlsRows }

        Section { disconnectRow }
    }

    /// Any host may send sound; one that can't (`HostCapabilities.audio`) dims it.
    @ViewBuilder private var audioAndCurtainRows: some View {
        Toggle(isOn: Binding(get: { macAudio.isOn }, set: { _ in toggleMacAudio() })) {
            Label(isWindowSession ? "App Audio" : StripItem.macAudio.label(for: host), systemImage: StripItem.macAudio.symbol)
        }
        .disabled(macAudio.unavailableReason != nil)
        .accessibilityIdentifier("session.menu.macAudio")
        if !isWindowSession {
            Toggle(isOn: Binding(get: { curtain.isOn }, set: { _ in toggleCurtain() })) {
                Label(StripItem.curtain.label, systemImage: curtain.isOn ? "curtains.closed" : StripItem.curtain.symbol)
            }
            .disabled(curtain.unavailableReason != nil)
            .accessibilityIdentifier("session.menu.curtain")
        }
    }

    /// Apps (for people who took it off the strip) and Fill Windows, where the host offers them.
    @ViewBuilder private var appsRows: some View {
        if apps.apps != nil {
            Toggle(isOn: Binding(get: { apps.isRailOpen }, set: { _ in apps.onToggleRail() })) {
                Label(StripItem.apps.label, systemImage: StripItem.apps.symbol)
            }
            .accessibilityIdentifier("session.menu.apps")
        }
        if apps.isFillAvailable {
            Toggle(isOn: Binding(get: { apps.fillsWindows }, set: { _ in apps.onToggleFill() })) {
                Label("Fill Windows", systemImage: "macwindow")
            }
            .accessibilityIdentifier("session.menu.fillWindows")
        }
    }

    private var fitDisplayRow: some View {
        Toggle(isOn: Binding(get: { fitDisplay.isOn }, set: { _ in fitDisplay.onToggle() })) {
            Label(noun.isWindows ? "Fit Display" : "Virtual Display", systemImage: "aspectratio")
        }
        .disabled(!fitDisplay.isAvailable)
        .accessibilityHint(fitDisplay.unavailableReason ?? "")
        .accessibilityIdentifier("session.menu.fitDisplay")
    }

    /// Fluid, Balanced or Sharp Text, saved for this computer and applied at once.
    private var qualityPicker: some View {
        Picker(selection: Binding(get: { quality.selection }, set: { quality.onSelect($0) })) {
            ForEach(QualityPreset.offered, id: \.self) { preset in
                Text(preset.label).tag(preset)
            }
        } label: {
            Label("Quality", systemImage: "dial.medium")
        }
        .pickerStyle(.menu)
        .disabled(!quality.isAvailable)
        .accessibilityIdentifier("session.menu.quality")
    }

    /// Shows the Connection card, and the same item hides it.
    @ViewBuilder private var connectionRow: some View {
        if let onToggleConnection {
            Toggle(isOn: Binding(get: { isShowingConnection }, set: { _ in onToggleConnection() })) {
                Label("Connection", systemImage: "gauge.with.dots.needle.33percent")
            }
            .accessibilityIdentifier("session.menu.connection")
        }
    }

    @ViewBuilder private var fileRows: some View {
        Button(action: files.onSend) {
            Label("Send Files to \(noun.name)…", systemImage: StripItem.sendFile.symbol)
        }
        .disabled(files.unavailableReason != nil)
        .accessibilityIdentifier("session.menu.sendFile")
        #if os(iOS)
        Button(action: files.onSendPhotos) {
            Label("Send Photos to \(noun.name)…", systemImage: "photo.on.rectangle")
        }
        .disabled(files.unavailableReason != nil)
        .accessibilityIdentifier("session.menu.sendPhotos")
        #endif
        Button(action: files.onShowTransfers) {
            Label("Transfers…", systemImage: "arrow.up.arrow.down")
        }
        .accessibilityIdentifier("session.menu.transfers")
        Menu("Clipboard", systemImage: StripItem.sendClipboard.symbol) {
            clipboardCommands
        }
        .menuOrder(.fixed)
        if let onShowDictationHistory {
            Button(action: onShowDictationHistory) {
                Label("Dictation History…", systemImage: "clock")
            }
            .accessibilityIdentifier("session.menu.dictationHistory")
        }
    }

    /// Select Text, where Live Text runs (visionOS's menu; iPhone and iPad have it in the panel).
    @ViewBuilder private var selectTextRow: some View {
        if let onSelectText {
            Button(action: onSelectText) {
                Label(StripItem.selectText.label, systemImage: StripItem.selectText.symbol)
            }
            .accessibilityIdentifier("session.menu.selectText")
        }
    }

    /// The saved password: a Mac's, or a PC's PIN or password.
    private var passwordRow: some View {
        Button(action: onSendPassword) {
            Label("Type Password", systemImage: "key.radiowaves.forward")
        }
    }

    @ViewBuilder private var hostRows: some View {
        ForEach(HostShortcut.sessionMenu(for: host)) { shortcut in
            Button { send(shortcut) } label: { Label(shortcut.label, systemImage: shortcut.symbol) }
        }
        Button { onHostCommand(.sleepDisplay) } label: {
            Label("Sleep Display", systemImage: "moon")
        }
        Button { onHostCommand(.lockScreen) } label: {
            Label("Lock \(noun.name)", systemImage: "lock")
        }
    }

    @ViewBuilder private var controlsRows: some View {
        #if !os(visionOS)
        Menu {
            Picker("Corner", selection: Binding(get: { dock }, set: { move(to: $0) })) {
                ForEach(ToolbarDock.allCases) { position in
                    Label(position.label, systemImage: position.symbol).tag(position)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label("Move Controls", systemImage: "arrow.up.left.and.arrow.down.right")
        }
        layoutPicker
        #endif
        if let onCustomize {
            Button(action: onCustomize) {
                Label("Customize Control Strip…", systemImage: "slider.horizontal.3")
            }
        }
        #if !os(visionOS)
        Button(action: toggleCollapsed) {
            Label(isCollapsed ? "Expand Controls" : "Collapse Controls",
                  systemImage: isCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
        }
        #endif
    }

    #if !os(visionOS)
    @ViewBuilder private var layoutPicker: some View {
        if let layoutChoice {
            Picker(selection: layoutChoice) {
                ForEach(StripOrientation.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
            } label: {
                Label("Layout", systemImage: layoutChoice.wrappedValue.symbol)
            }
            .pickerStyle(.menu)
        }
    }
    #endif

    private var disconnectRow: some View {
        Button(role: .destructive, action: onDisconnect) {
            Label("Disconnect", systemImage: "xmark.circle")
        }
    }

    private func modifierButton(_ item: StripItem, _ modifier: KeyModifiers) -> some View {
        let isOn = stickyModifiers.contains(modifier)
        return Button {
            guarded {
                withAnimation(.snappy(duration: 0.2)) {
                    if isOn { stickyModifiers.remove(modifier) } else { stickyModifiers.insert(modifier) }
                }
                modifierTap = ModifierTap(count: modifierTap.count + 1, latched: !isOn)
            }
        } label: {
            if let keycap = item.keycapText(for: host) {
                Text(keycap).font(.system(size: 13, weight: .semibold)).fixedSize()
            } else {
                Image(systemName: item.symbol)
            }
        }
        .buttonStyle(StripButtonStyle(isActive: isOn))
        .help(item.label(for: host))
        .accessibilityLabel(item.label(for: host))
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func keyButton(_ item: StripItem, _ keyCode: UInt16) -> some View {
        Button {
            guarded {
                onKey(keyCode, stickyModifiers)
                withAnimation(.snappy(duration: 0.2)) { stickyModifiers = [] }
            }
        } label: {
            if let keycap = item.keycapText(for: host) {
                Text(keycap).font(.system(size: 14, weight: .semibold)).fixedSize()
            } else {
                Image(systemName: item.symbol)
            }
        }
        .buttonStyle(StripButtonStyle())
        .help(item.label)
        .accessibilityLabel(item.label)
        .accessibilityIdentifier("session.toolbar.\(item.rawValue)")
    }

    // MARK: Actions

    private func guarded(_ action: () -> Void) {
        if tapGuard?.allowsTap ?? true { action() }
    }

    /// One family of spring both ways so opening and closing feel like the same object: a touch
    /// of life on the way out, none on the way back. Reduce Motion keeps both short.
    private func toggleCollapsed() {
        let animation: Animation = isCollapsed
            ? .spring(duration: 0.38, bounce: 0.12)
            : .spring(duration: 0.32, bounce: 0)
        withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : animation) {
            isCollapsed.toggle()
        }
    }

    private func move(to position: ToolbarDock) {
        withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.55, bounce: 0.2)) {
            dock = position
        }
    }
}

#if os(visionOS)
/// Look and pinch needs roomier targets than a finger on glass (the HIG asks for about 60 points
/// per control, spacing included).
private let stripButtonSide: CGFloat = 56
private let stripGlyphSize: CGFloat = 17
#elseif os(macOS)
/// A pointer needs less room than a finger; Mac toolbar-sized buttons.
private let stripButtonSide: CGFloat = 36
private let stripGlyphSize: CGFloat = 15
#else
private let stripButtonSide: CGFloat = 44
private let stripGlyphSize: CGFloat = 17
#endif
/// Concentric with the buttons: half a button plus the strip's 4 pt inset.
private let stripCornerRadius: CGFloat = stripButtonSide / 2 + 4

/// A 44-point glyph button (36 on the Mac) that lives on glass: no chrome of its own, a soft
/// press highlight (and hover highlight on the Mac), and a tinted ring when the key is held
/// (sticky modifiers).
private struct StripButtonStyle: ButtonStyle {
    var isActive = false
    /// The glyph colour when it isn't active (Disconnect is red).
    var tint: Color?
    /// Shown as unavailable (the audio toggle on a host that can't send it).
    var isDimmed = false

    init(isActive: Bool = false, tint: Color? = nil, isDimmed: Bool = false) {
        self.isActive = isActive
        self.tint = tint
        self.isDimmed = isDimmed
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(StripGlyph(isActive: isActive, isPressed: configuration.isPressed, tint: tint))
            .opacity(isDimmed ? 0.35 : 1)
    }
}

/// The tabletop trackpad keeps its modifier keys alongside the horizontal mode picker.
extension EnvironmentValues {
    @Entry var compactDeckButtons = false
}

/// The strip button look, shared by `StripButtonStyle` and controls that track their own press.
private struct StripGlyph: ViewModifier {
    @Environment(\.compactDeckButtons) private var compactDeckButtons
    var isActive: Bool
    var isPressed: Bool
    var tint: Color?
    #if os(macOS)
    @State private var isHovered = false
    #endif

    func body(content: Content) -> some View {
        content
            .font(.system(size: stripGlyphSize, weight: .medium))
            .foregroundStyle(isActive ? Color.accentColor : (tint ?? Color.primary))
            .frame(width: compactDeckButtons ? 34 : stripButtonSide, height: stripButtonSide)
            .background {
                Circle()
                    .fill(isActive ? Color.accentColor.opacity(0.2) : Color.primary.opacity(highlight))
                    .padding(4)
            }
            .contentShape(Rectangle())
            #if os(visionOS)
            .contentShape(.hoverEffect, Circle().inset(by: 4))
            .hoverEffect()
            #elseif os(iOS)
            .contentShape(.hoverEffect, Circle().inset(by: 4))
            .hoverEffect(.highlight)
            #elseif os(macOS)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) { isHovered = hovering }
            }
            #endif
            // At the largest text sizes, a long press shows the glyph big (the strip itself
            // stays a fixed size so it fits the Mac's screen).
            .accessibilityShowsLargeContentViewer()
            .scaleEffect(isPressed ? 0.88 : 1)
            .animation(.snappy(duration: 0.18), value: isPressed)
            .animation(.snappy(duration: 0.2), value: isActive)
    }

    private var highlight: Double {
        if isPressed { return 0.12 }
        #if os(macOS)
        if isHovered { return 0.07 }
        #endif
        return 0
    }
}

extension ToolbarDock {
    var alignment: Alignment {
        switch self {
        case .topLeft: .topLeading
        case .topRight: .topTrailing
        case .bottomLeft: .bottomLeading
        case .bottomRight: .bottomTrailing
        }
    }

    /// The corner the strip grows from.
    var anchor: UnitPoint {
        switch self {
        case .topLeft: .topLeading
        case .topRight: .topTrailing
        case .bottomLeft: .bottomLeading
        case .bottomRight: .bottomTrailing
        }
    }
}

/// Tells the strip's buttons a drag is moving the strip. SwiftUI still counts the release as a
/// tap, since the button travels along under the finger, so the buttons check this first. Taps
/// stay blocked for a moment after the drag, whichever of the two callbacks arrives first.
@MainActor @Observable
final class StripTapGuard {
    private(set) var isDragging = false
    @ObservationIgnored private var blockedUntil = Date.distantPast

    var allowsTap: Bool { !isDragging && Date.now >= blockedUntil }

    func dragMoved() {
        if !isDragging { isDragging = true }
    }

    func dragEnded() {
        isDragging = false
        blockedUntil = .now.addingTimeInterval(0.3)
    }
}

/// The strip's buttons fading, shrinking slightly toward the docked corner, and softening as
/// they go. Never from nothing: 0.94 scale and a 3-point blur are enough to read as motion.
private struct StripContentTransition: Transition {
    var anchor: UnitPoint

    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .opacity(phase.isIdentity ? 1 : 0)
            .scaleEffect(phase.isIdentity ? 1 : 0.94, anchor: anchor)
            .blur(radius: phase.isIdentity ? 0 : 3)
    }
}

/// A tap on a sticky modifier: which way it went, and a count so two taps the same way both play.
struct ModifierTap: Equatable {
    var count = 0
    var latched = false
}

private struct DictationStripButton: View {
    let isActive: Bool
    let tapGuard: StripTapGuard?
    let onPress: (DictationPress) -> Void
    @State private var tracker = DictationPressTracker()
    @State private var holdTask: Task<Void, Never>?
    @GestureState private var isGestureActive = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: isActive ? "mic.fill" : "mic")
            .contentTransition(.symbolEffect(.replace))
            .symbolEffect(.pulse, isActive: isActive && !reduceMotion) // the fill and tint still say it's on
            .modifier(StripGlyph(isActive: isActive, isPressed: tracker.showsPressed))
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .updating($isGestureActive) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    let wasPressed = tracker.isPressed
                    let tapAllowed = tapGuard?.allowsTap ?? true
                    let events = tracker.changed(location: value.location, translation: value.translation,
                                                 at: .now, tapAllowed: tapAllowed)
                    if !events.isEmpty || tracker.cancelled {
                        holdTask?.cancel()
                        holdTask = nil
                        events.forEach(onPress)
                    } else if !wasPressed, tracker.isPressed {
                        scheduleHoldTimer()
                    }
                }
                .onEnded { value in
                    holdTask?.cancel()
                    holdTask = nil
                    let tapAllowed = tapGuard?.allowsTap ?? true
                    let events = tracker.ended(location: value.location, translation: value.translation,
                                               at: .now, tapAllowed: tapAllowed)
                    events.forEach(onPress)
                })
            .onChange(of: isGestureActive) { _, active in
                guard !active else { return }
                // Defer by one turn so a normal `onEnded` always commits and resets before
                // interruption cleanup runs.
                Task { @MainActor in
                    guard !isGestureActive, tracker.isPressed else { return }
                    holdTask?.cancel()
                    holdTask = nil
                    tracker.interrupted().forEach(onPress)
                }
            }
            .onDisappear {
                holdTask?.cancel()
                holdTask = nil
                tracker.interrupted().forEach(onPress)
            }
            .help(isActive ? "Stop Dictation" : "Dictate")
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(isActive ? "Stop Dictation" : "Dictate")
            .accessibilityHint("Hold to talk, or \(LocalDevice.tap) to start and \(LocalDevice.tap) again to stop.")
            .accessibilityAction { onPress(.toggle) }
            .accessibilityIdentifier("session.toolbar.dictate")
    }

    private func scheduleHoldTimer() {
        holdTask?.cancel()
        holdTask = Task { @MainActor in
            do {
                try await Task.sleep(for: DictationPressTracker.holdDuration)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let tapAllowed = tapGuard?.allowsTap ?? true
            tracker.holdTimerFired(at: .now, tapAllowed: tapAllowed).forEach(onPress)
        }
    }
}

/// Leaf button for Send File so 10 Hz `FileTransferController.transfers` progress ticks only
/// invalidate this button instead of `ControlStrip` or `RemoteSessionLayout`.
private struct SendFileStripButton: View {
    let files: SendFileAction
    let noun: HostNoun
    let tapGuard: StripTapGuard?
    #if os(iOS)
    @Environment(\.colorScheme) private var colorScheme
    @Binding var isChoosingSendSource: Bool
    let onPickSource: (@escaping @MainActor () -> Void) -> Void
    #else
    let onAfterSend: () -> Void
    #endif

    var body: some View {
        let fraction = files.liveProgress
        Button {
            if tapGuard?.allowsTap ?? true {
                #if os(iOS)
                isChoosingSendSource = true
                #else
                files.onSend()
                onAfterSend()
                #endif
            }
        } label: {
            Image(systemName: StripItem.sendFile.symbol)
                .overlay {
                    if let fraction {
                        SendFileProgressRing(fraction: fraction)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.2), value: fraction == nil)
        }
        .buttonStyle(StripButtonStyle(isDimmed: files.unavailableReason != nil))
        .disabled(files.unavailableReason != nil)
        .help(StripItem.sendFile.label)
        .accessibilityLabel(StripItem.sendFile.label)
        .accessibilityValue(fraction.map { "Sending, \(Int(($0 * 100).rounded())) percent" } ?? "")
        #if os(iOS)
        .accessibilityHint(files.unavailableReason ?? "Choose files or photos on \(LocalDevice.this) to send to \(noun.the).")
        .popover(isPresented: $isChoosingSendSource) {
            SendSourcePopover(hasTransfers: files.liveHasTransfers,
                              onChooseFiles: { onPickSource { files.onSend() } },
                              onChoosePhotos: { onPickSource { files.onSendPhotos() } },
                              onShowTransfers: { onPickSource { files.onShowTransfers() } })
                .preferredColorScheme(colorScheme)
                .presentationCompactAdaptation(.popover)
        }
        #else
        .accessibilityHint(files.unavailableReason ?? "Choose files on \(LocalDevice.this) to send to \(noun.the).")
        .contextMenu {
            Button(action: files.onSend) {
                Label("Send Files…", systemImage: StripItem.sendFile.symbol)
            }
            .disabled(files.unavailableReason != nil)
            Button(action: files.onShowTransfers) {
                Label("Transfers…", systemImage: "arrow.up.arrow.down")
            }
        }
        #endif
        .accessibilityIdentifier("session.toolbar.sendFile")
    }
}

/// A hairline ring hugging the Send File glyph, filled to the transfer's progress.
private struct SendFileProgressRing: View {
    let fraction: Double

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.12), lineWidth: 2)
            Circle()
                .trim(from: 0, to: max(0.02, fraction))
                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                // Progress arrives every tenth of a second; linear over the same span reads as
                // one continuous fill instead of steps.
                .animation(.linear(duration: 0.12), value: fraction)
        }
        .frame(width: stripButtonSide - 10, height: stripButtonSide - 10)
        .accessibilityHidden(true)
    }
}

/// A place on the strip: one of the layout's controls, one of your shortcuts, or a fixed
/// trailing button.
private enum StripSlot: Hashable {
    case item(StripItem)
    case shortcut(CustomShortcut)
    case menu
    case collapse

    /// The fixed buttons group with the actions, so no separator splits them from Disconnect.
    var category: StripItem.Category {
        switch self {
        case .item(let item): item.category
        case .shortcut: .shortcuts
        case .menu, .collapse: .actions
        }
    }
}

/// The App Keys button: the front app's icon with a small ⌘ badge, or the plain glyph when no
/// app is known (a PC, before the first list).
struct AppKeysGlyph: View {
    let apps: RemoteApps?
    let front: RunningApp?
    var host: HostPlatform?

    var body: some View {
        glyph.accessibilityHidden(true) // the button names it; the badge read as "Command"
    }

    @ViewBuilder private var glyph: some View {
        if let apps, let front, host != .windows {
            AppIconImage(apps: apps, app: front, size: 24)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "command")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 14, height: 14)
                        .background(Circle().fill(Color.black.opacity(0.75)))
                        .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.5))
                        .offset(x: 4, y: 4)
                }
                .frame(width: 30, height: 30)
                .transition(.opacity)
                .id(front.bundleID ?? front.name)
        } else {
            Image(systemName: StripItem.appKeys.symbol(for: host))
        }
    }
}
