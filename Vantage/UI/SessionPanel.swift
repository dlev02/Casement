#if os(iOS)
import SwiftUI
import VantageCore

/// The session panel (iPhone and iPad): what the control strip's session button opens in place of
/// a long menu. The computer and how it's connected at the top (a tap folds the Connection
/// figures out), the things done most as tiles, Display and Quality, then the rest of
/// what the menu held, one tap down. A short sheet on an iPhone held upright; elsewhere glass
/// beside the strip. The Mac's menu bar and visionOS keep the system menu.
struct SessionPanel: View {
    @Bindable var model: ScreenSessionModel
    /// Glass of its own, floating over the picture; false inside a sheet, which has its own.
    var floats = true
    @Binding var dock: ToolbarDock
    let isKeyboardShown: Bool
    let isControlsCollapsed: Bool
    /// Whether the session is showing `TabletopDeck` (Trackpad & Keyboard, tabletop, or external display).
    var isOnDeck = false
    @Binding var openingDestination: Bool
    let onToggleKeyboard: () -> Void
    let onToggleControlsCollapsed: () -> Void

    @AppStorage(DictationHistory.enabledKey) private var savesDictationHistory = true
    @AppStorage(TabletopKeyboardStyle.defaultsKey) private var storedKeyboardStyle = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var expanded: Set<MoreGroup> = []
    @State private var isShowingAppSwitcher = false
    @State private var pinForHomeScreen: PinnedMacApp?
    /// For the toggles' haptics: which way the last one went, and a count so two the same way both play.
    @State private var switched = ModifierTap()

    private var host: HostNoun { model.host }

    var body: some View {
        Group {
            if floats {
                // As tall as it needs, scrolling only when the room runs out, and always the same
                // scroll view, so the Connection details fold open and shut in place.
                HuggingScrollView { content }
            } else if dynamicTypeSize.isAccessibilitySize {
                // At accessibility sizes the header alone would take most of the sheet, so it
                // scrolls with the rest.
                ScrollView { content.padding(.horizontal, 2).padding(.top, 10) }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.hidden)
                    .defaultScrollAnchor(.top)
                    .scrollEdgeEffectStyle(.soft, for: .all)
            } else {
                // In the sheet the header stays put and the rest scrolls under it, from the top
                // every time it opens. Fitting without a scroll view was measured against a
                // taller detent than the sheet stopped at, so the panel stood centred and
                // overflowing: the header cut off, the toggles' names drawn above the sheet over
                // the picture, where the sheet's glass edge also bent whatever scrolled up to it.
                VStack(alignment: .leading, spacing: 0) {
                    header
                        .padding(.horizontal, 20)
                        .padding(.top, 28)
                        .padding(.bottom, 12)
                    ScrollView { belowHeader.padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 20) }
                        .scrollBounceBehavior(.basedOnSize)
                        .scrollIndicators(.hidden)
                        .defaultScrollAnchor(.top)
                        .scrollEdgeEffectStyle(.soft, for: .all)
                }
            }
        }
        .modifier(PanelGlass(floats: floats))
        .haptic(trigger: switched) { _, tap in tap.latched ? .switchedOn : .switchedOff }
        .haptic(.changeApplied, trigger: model.quality)
        .haptic(.changeApplied, trigger: model.displaySizeApplied)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Session")
        .accessibilityIdentifier("session.panel")
        .accessibilityAction(.escape) { close() }
        .sheet(item: $pinForHomeScreen) { pin in
            AddAppToHomeScreenSheet(pin: pin) { model.requestSharpPinIcon(bundleID: pin.bundleID) }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            belowHeader
        }
        .padding(18)
    }

    private var belowHeader: some View {
        VStack(alignment: .leading, spacing: 18) {
            if model.isAppMode, isShowingAppSwitcher { appSwitcherList.transition(.opacity) }
            toggles
            if isOnDeck { keyboardStyleSection }
            if !model.isInputOnly { display }
            more
        }
    }

    // MARK: App Mode

    /// The other apps App Mode can go to: the pinned ones first, then what else is running.
    private var switchableApps: [SwitchableApp] {
        let current = model.activeAppModeBundleID
        let pinned = PinnedAppsStore.shared.pins(for: model.device.id).filter { $0.bundleID != current }
            .map { SwitchableApp(bundleID: $0.bundleID, name: $0.appName, isPinned: true) }
        var seen = Set(pinned.map(\.bundleID))
        return pinned + model.apps.apps.compactMap { app in
            guard let bundleID = app.bundleID, bundleID != current, seen.insert(bundleID).inserted else { return nil }
            return SwitchableApp(bundleID: bundleID, name: app.name, isPinned: false)
        }
    }

    private struct SwitchableApp: Identifiable {
        let bundleID: String
        let name: String
        let isPinned: Bool
        var id: String { bundleID }
    }

    /// App Mode's title: the app itself, which folds out the others under the header.
    private func appTitle(_ name: String) -> some View {
        let canSwitch = !switchableApps.isEmpty
        return Button {
            withAnimation(motion) { isShowingAppSwitcher.toggle() }
        } label: {
            HStack(spacing: 10) {
                MacAppIcon(artwork: model.activeAppModeBundleID.flatMap(artwork), size: 28)
                Text(name)
                    .font(.title3.weight(.semibold))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                if canSwitch {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 36)
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(.rect)
            .hoverEffect(.highlight, isEnabled: canSwitch)
        }
        .buttonStyle(.plain)
        .allowsHitTesting(canSwitch) // not disabled, which would dim the title
        .accessibilityRemoveTraits(canSwitch ? [] : .isButton)
        .accessibilityAddTraits(.isHeader)
        .accessibilityLabel(name)
        .accessibilityValue(canSwitch ? (isShowingAppSwitcher ? "Expanded" : "Collapsed") : "")
        .accessibilityHint(canSwitch ? "Shows other apps to switch to." : "")
        .accessibilityIdentifier("session.appMode.switchApp")
    }

    private var appSwitcherList: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(switchableApps) { app in
                appSwitcherRow(app.name, bundleID: app.bundleID, isPinned: app.isPinned)
            }
        }
    }

    private func appSwitcherRow(_ name: String, bundleID: String, isPinned: Bool) -> some View {
        Button {
            isShowingAppSwitcher = false
            close()
            model.switchToApp(bundleID: bundleID, name: name)
        } label: {
            HStack(spacing: 10) {
                MacAppIcon(artwork: artwork(bundleID), size: 24)
                    .frame(width: 28) // in line with the title's icon
                Text(name)
                Spacer(minLength: 8)
                if isPinned {
                    Image(systemName: "pin.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 6)
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(.rect)
            .hoverEffect(.highlight)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityValue(isPinned ? "Pinned" : "")
    }

    /// An app's icon whether or not it's running: the pinned one, or else the running app's.
    private func artwork(_ bundleID: String) -> MacAppIconArtwork? {
        let pins = PinnedAppsStore.shared
        if let pin = pins.pin(deviceID: model.device.id, bundleID: bundleID), let artwork = pins.artwork(for: pin.id) { return artwork }
        _ = model.apps.iconRevision // redraw when icons arrive
        guard let app = model.apps.apps.first(where: { $0.bundleID == bundleID }) else { return nil }
        return model.apps.icon(for: app).map(MacAppIconArtwork.init)
    }

    private var effectiveKeyboardStyle: TabletopKeyboardStyle {
        TabletopKeyboardStyle.resolve(stored: storedKeyboardStyle,
                                      isPortraitCompact: horizontalSizeClass == .compact && verticalSizeClass == .regular)
    }

    private var keyboardStyleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Keyboard")
            Picker("Keyboard Style", selection: Binding(
                get: { effectiveKeyboardStyle },
                set: { storedKeyboardStyle = $0.rawValue }
            )) {
                ForEach([TabletopKeyboardStyle.system, .macKeys]) { style in
                    Text(style.label(for: model.hostPlatform)).tag(style)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("session.panel.keyboardStyle")
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if model.isAppMode, let appName = model.activeAppDisplayName {
                        appTitle(appName)
                    } else {
                        Text(model.session.selectedWindow.map { "\($0.app) on \(model.device.name)" } ?? model.device.name)
                            .font(.title3.weight(.semibold))
                            .lineLimit(2)
                            .accessibilityAddTraits(.isHeader)
                    }
                    Spacer(minLength: 8)
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.onCard)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Close")
                    .accessibilityIdentifier("session.panel.close")
                }
                SessionPanelStatusLine(model: model, motion: motion)
                if model.isPictureHeldBack {
                    Label("Picture quality is lower until the connection improves", systemImage: "wifi.exclamationmark")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                        .accessibilityIdentifier("session.panel.heldBack")
                }
            }
            // The Connection figures fold out of their own clipped box under the status line, so
            // while they slide in nothing draws over the name or the lines above. Closed, the box
            // takes no room (this stack has no spacing); open, 14 pt is the old 6 pt gap plus 8.
            VStack(alignment: .leading, spacing: 0) {
                if model.isShowingConnection && !model.isInputOnly {
                    SessionPanelConnectionRows(model: model)
                        .padding(.top, 14)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                        .accessibilityIdentifier("session.connection")
                }
            }
            .clipped()
        }
        .animation(motion, value: model.isPictureHeldBack)
        .animation(motion, value: model.isShowingConnection)
    }

    // MARK: Toggles

    /// Three tiles across (two for two or four), edge to edge with the header and Display, each row
    /// as tall as its tallest name. Disconnect, always last, widens over what's left of its row.
    /// At accessibility sizes one column of rows (the circle, then its name), as Control Center's
    /// own lists do: two across broke "Disconnect" inside the word.
    private var toggles: some View {
        Group(subviews: toggleItems) { tiles in
            let perRow = dynamicTypeSize.isAccessibilitySize ? 1 : (tiles.count == 4 ? 2 : min(3, max(1, tiles.count)))
            Grid(horizontalSpacing: 8, verticalSpacing: dynamicTypeSize.isAccessibilitySize ? 14 : 8) {
                ForEach(Array(stride(from: 0, to: tiles.count, by: perRow)), id: \.self) { start in
                    GridRow {
                        let end = min(start + perRow, tiles.count)
                        ForEach(tiles[start..<end]) { tile in
                            tile.gridCellColumns(tile.id == tiles[end - 1].id ? start + perRow - end + 1 : 1)
                        }
                    }
                }
            }
            // Its rows as tall as their tiles need, never stretched to the column's height.
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var toggleItems: some View {
        // Trackpad & Keyboard has no picture or sound: Audio, Touch and Curtain are left out
        // rather than shown dimmed.
        if !model.isInputOnly {
            let audio = model.macAudioToggle
            PanelToggle(title: model.isWindowSession ? "App Audio" : StripItem.macAudio.label(for: model.hostPlatform),
                        symbol: audio.isOn ? "speaker.wave.2.fill" : "speaker.slash",
                        isOn: audio.isOn, unavailableReason: audio.unavailableReason,
                        identifier: "session.menu.macAudio") { flip(audio.isOn, audio.onToggle) }
        }

        if !model.windowIsViewOnly {
            PanelToggle(title: "Dictate", symbol: model.dictation.isListening ? "mic.fill" : "mic.slash",
                        isOn: model.dictation.isListening, unavailableReason: nil,
                        identifier: "session.panel.microphone") {
                let on = model.dictation.isListening
                model.dictationPressed(.toggle, source: .panel)
                switched = ModifierTap(count: switched.count + 1, latched: !on)
                if !on { close() } // the dictation panel takes its place
            }

            if !model.isInputOnly && !model.isWindowSession && model.session.hostOffersLiveMic {
                let liveMic = model.liveMic
                PanelToggle(title: "Live Mic",
                            symbol: liveMic.isActive ? (liveMic.isMuted ? "mic.slash.fill" : "waveform.circle.fill") : "waveform.circle",
                            isOn: liveMic.isActive,
                            unavailableReason: liveMic.isActive ? nil : liveMic.unavailableReason,
                            identifier: "session.panel.liveMic") {
                    let wasActive = liveMic.isActive
                    if wasActive {
                        liveMic.stopByPerson()
                    } else {
                        liveMic.start()
                        if liveMic.isActive { close() }
                    }
                    switched = ModifierTap(count: switched.count + 1, latched: !wasActive && liveMic.isActive)
                }
            }

            if !model.isInputOnly {
                PanelToggle(title: model.touchMode.label, symbol: model.touchMode.symbol,
                            isOn: model.touchMode == .direct, unavailableReason: nil, showsState: false,
                            identifier: "session.panel.touch") {
                    let direct = model.touchMode == .direct
                    withAnimation(.snappy(duration: 0.2)) { model.touchMode = direct ? .trackpad : .direct }
                    switched = ModifierTap(count: switched.count + 1, latched: !direct)
                }
                .accessibilityValue(model.touchMode.label)
                .accessibilityHint("Switches between \(InputController.TouchMode.trackpad.label) and \(InputController.TouchMode.direct.label).")
            }
        }

        if model.isWindowSession && model.session.mayResizeWindow {
            PanelToggle(title: "Resize to Fit", symbol: "arrow.up.left.and.arrow.down.right",
                        isOn: false, unavailableReason: nil, showsState: false,
                        identifier: "session.menu.resizeWindow") {
                close()
                model.fitWindowToViewer()
            }
        } else if !model.isInputOnly && !model.isWindowSession {
            let curtain = model.curtainToggle
            PanelToggle(title: StripItem.curtain.label, symbol: curtain.isOn ? "curtains.closed" : "curtains.open",
                        isOn: curtain.isOn, unavailableReason: curtain.unavailableReason,
                        identifier: "session.menu.curtain") { flip(curtain.isOn, curtain.onToggle) }
        }

        if !model.windowIsViewOnly && !isOnDeck {
            PanelToggle(title: "Keyboard", symbol: "keyboard", isOn: isKeyboardShown, unavailableReason: nil,
                        identifier: "session.panel.keyboard") {
                onToggleKeyboard()
                close()
            }
        }

        if model.canOfferPictureInPicture {
            PanelToggle(title: "Picture in Picture", symbol: "pip.enter",
                        isOn: model.pictureInPicture.isActiveOrStarting, unavailableReason: nil,
                        showsState: false,
                        identifier: "session.panel.pip") {
                closeThen { model.startPictureInPicture() }
            }
        }

        if model.isAppMode {
            PanelToggle(title: "Menu Bar", symbol: "menubar.rectangle",
                        isOn: model.isPeekingMenuBar, unavailableReason: nil,
                        identifier: "session.appMode.peekMenuBar") { flip(model.isPeekingMenuBar, model.togglePeekMenuBar) }
            PanelToggle(title: "Full Desktop", symbol: "display",
                        isOn: false, unavailableReason: nil, showsState: false,
                        identifier: "session.appMode.exit") {
                close()
                model.exitAppMode()
            }
        }

        PanelToggle(title: "Disconnect", symbol: "rectangle.on.rectangle.slash", isOn: false, unavailableReason: nil, showsState: false,
                    isDestructive: true,
                    identifier: "session.panel.disconnect") {
            close()
            model.disconnect()
        }
    }

    private func flip(_ wasOn: Bool, _ toggle: () -> Void) {
        withAnimation(.snappy(duration: 0.2)) { toggle() }
        switched = ModifierTap(count: switched.count + 1, latched: !wasOn)
    }

    // MARK: Display and Quality

    private var display: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.isWindowSession {
                sectionTitle("Window Quality")
            } else {
                sectionTitle("Display")
                let fit = model.fitDisplayToggle
                Toggle(isOn: Binding(get: { fit.isOn }, set: { _ in withAnimation(motion) { fit.onToggle() } })) {
                    Label(model.fitDisplayLabel, systemImage: "aspectratio")
                }
                .disabled(!fit.isAvailable)
                .accessibilityHint(fit.unavailableReason ?? "")
                .accessibilityIdentifier("session.menu.fitDisplay")
                if let reason = fit.unavailableReason {
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if model.isDisplaySizeAvailable {
                    displaySize
                        .transition(.opacity)
                }
            }

            Picker("Quality", selection: Binding(get: { model.quality }, set: { model.setQuality($0) })) {
                ForEach(QualityPreset.offered, id: \.self) { preset in
                    Text(preset.label).tag(preset)
                }
            }
            .pickerStyle(.segmented)
            .disabled(!model.qualityChoice.isAvailable)
            .accessibilityIdentifier("session.menu.quality")

            let apps = model.appsAction
            // App Mode always fills, so there's nothing to choose there.
            if apps.isFillAvailable, !model.isAppModeActive {
                Toggle(isOn: Binding(get: { apps.fillsWindows }, set: { _ in apps.onToggleFill() })) {
                    Label("Fill Windows", systemImage: "macwindow")
                }
                .accessibilityIdentifier("session.menu.fillWindows")
            }
        }
        .animation(motion, value: model.isDisplaySizeAvailable)
    }

    private var displaySize: some View {
        VStack(alignment: .leading, spacing: 8) {
            let titleLayout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
            titleLayout {
                Text("Display Size")
                if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 8) }
                if let size = model.fittedDisplaySize {
                    Text("\(Int(size.width)) × \(Int(size.height))")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                        .accessibilityLabel("\(Int(size.width)) by \(Int(size.height)) points")
                }
            }
            .animation(motion, value: model.fittedDisplaySize)
            // Three across, or at accessibility sizes one under another with the name beside its
            // picture: three across broke the names inside words ("Larg-er Te…", "De-fault").
            let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
            layout {
                ForEach(DisplaySize.allCases) { size in
                    DisplaySizeOption(size: size, isSelected: model.displaySizePosition == size.position,
                                      isRow: dynamicTypeSize.isAccessibilitySize) {
                        withAnimation(.snappy(duration: 0.2)) { model.setDisplaySize(size.position) }
                    }
                }
            }
            displaySizeSlider
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.panel.displaySize")
    }

    /// The three sizes at its ends and in the middle, and the ones between them.
    private var displaySizeSlider: some View {
        let step = 1 / DisplaySize.stepsPerSize
        return Slider(value: Binding(get: { model.displaySizePosition }, set: { model.moveDisplaySize(to: $0) }), in: -1...1, step: step) {
            Text("Display Size")
        } onEditingChanged: { isEditing in
            model.isDraggingDisplaySize = isEditing
        }
        // Closed under the finger, which then never lets go of it.
        .onDisappear { model.isDraggingDisplaySize = false }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Display Size")
        .accessibilityValue(spokenDisplaySize)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: model.moveDisplaySize(to: model.displaySizePosition + step)
            case .decrement: model.moveDisplaySize(to: model.displaySizePosition - step)
            @unknown default: break
            }
        }
        .accessibilityIdentifier("session.panel.displaySize.slider")
        // Three pictures across: brings each one's stop under its name.
        .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 0 : 36)
    }

    /// The size's name, or its points between two names.
    private var spokenDisplaySize: String {
        if let named = DisplaySize(position: model.displaySizePosition) { return named.label }
        return model.fittedDisplaySize.map { String(localized: "\(Int($0.width)) by \(Int($0.height)) points") } ?? ""
    }

    // MARK: More

    private enum MoreGroup: Hashable { case files, computer, controls }

    private var more: some View {
        VStack(alignment: .leading, spacing: 0) {
            // With dictation, not filed under Files & Clipboard: what the Microphone above took down.
            if savesDictationHistory {
                topRow("Dictation History", symbol: "clock", identifier: "session.menu.dictationHistory") {
                    closeThen { model.showDictationHistory() }
                }
                Divider()
            }
            disclosure(.files, title: "Files & Clipboard", symbol: "doc.on.clipboard") {
                row("Send Files to \(host.name)…", symbol: StripItem.sendFile.symbol, identifier: "session.menu.sendFile",
                    disabledReason: model.sendFileAction.unavailableReason) {
                    closeThen { model.sendFileAction.onSend() }
                }
                row("Send Photos to \(host.name)…", symbol: "photo.on.rectangle", identifier: "session.menu.sendPhotos",
                    disabledReason: model.sendFileAction.unavailableReason) {
                    closeThen { model.sendFileAction.onSendPhotos() }
                }
                row("Transfers…", symbol: "arrow.up.arrow.down", identifier: "session.menu.transfers") {
                    closeThen { model.isShowingTransfers = true }
                }
                if !model.windowIsViewOnly {
                    ForEach(ClipboardCommand.allCases, id: \.self) { command in
                        row(command.label(for: host), symbol: command.symbol(for: host),
                            identifier: "session.menu.\(command.rawValue)",
                            disabledReason: model.clipboardUnavailableReason(command)) {
                            // Reading the local clipboard before the sheet closes can hide "Allow Paste".
                            if command == .pasteFromComputer {
                                close()
                                model.performClipboardCommand(command)
                            } else {
                                closeThen { model.performClipboardCommand(command) }
                            }
                        }
                    }
                }
                if model.offersSelectText {
                    row(StripItem.selectText.label, symbol: StripItem.selectText.symbol, identifier: "session.panel.selectText",
                        disabledReason: model.canSelectText ? nil
                        : model.screenNote == .asleep ? "\(host.thePossessiveCapitalized) display is asleep." : "Waiting for \(host.thePossessive) screen.") {
                        // Once the panel's sheet has gone, so the picture it covered is in sight.
                        closeThen { model.beginSelectText() }
                    }
                }
            }
            Divider()
            if !model.isWindowSession {
                disclosure(.computer, title: host.name, symbol: host.symbol) {
                    if model.appsAction.apps != nil {
                        row(model.apps.isRailOpen ? "Hide Apps" : "Apps", symbol: StripItem.apps.symbol, identifier: "session.menu.apps") {
                            close()
                            model.toggleAppsRail()
                        }
                    }
                    if model.canPinApps, let front = model.frontApp, let bundleID = front.bundleID, !bundleID.isEmpty, !host.isWindows {
                        if let existingPin = PinnedAppsStore.shared.pin(deviceID: model.device.id, bundleID: bundleID) {
                            row("Add to Home Screen…", symbol: "plus.square.on.square",
                                identifier: "session.panel.addToHomeScreen") {
                                pinForHomeScreen = existingPin
                            }
                            row("Unpin \(front.name)", symbol: "pin.slash", identifier: "session.panel.unpinFrontApp") {
                                model.unpinApp(bundleID: bundleID)
                            }
                        } else {
                            row("Pin \(front.name)", symbol: "pin", identifier: "session.panel.pinFrontApp") {
                                if model.pinApp(bundleID: bundleID, name: front.name, iconID: front.iconID) != nil {
                                    Haptics.play(.success)
                                }
                            }
                        }
                    }
                    if model.isSiriAvailable {
                        row("Siri", symbol: StripItem.siri.symbol, identifier: "session.menu.siri") {
                            close()
                            model.openSiri()
                        }
                    }
                    ForEach(HostShortcut.sessionMenu(for: model.hostPlatform)) { shortcut in
                        row(shortcut.label, symbol: shortcut.symbol) {
                            if shortcut.expectsTextInput {
                                // Let an iPhone sheet finish dismissing before the software keyboard rises.
                                closeThen { model.sendShortcut(shortcut) }
                            } else {
                                close()
                                model.sendShortcut(shortcut)
                            }
                        }
                    }
                    if !host.isWindows {
                        row("Type Password", symbol: "key.radiowaves.forward") {
                            closeThen { model.typePassword() }
                        }
                    }
                    row("Sleep Display", symbol: "moon") {
                        close()
                        model.sendHostCommand(.sleepDisplay)
                    }
                    row("Lock \(host.name)", symbol: "lock") {
                        close()
                        model.sendHostCommand(.lockScreen)
                    }
                }
            }
            Divider()
            disclosure(.controls, title: "Controls", symbol: "slider.horizontal.3") {
                Picker(selection: Binding(get: { dock }, set: { corner in
                    withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.55, bounce: 0.2)) { dock = corner }
                })) {
                    ForEach(ToolbarDock.allCases) { position in
                        Image(systemName: position.symbol)
                            .accessibilityLabel(position.label)
                            .tag(position)
                    }
                } label: {
                    Text("Move Controls")
                }
                .pickerStyle(.segmented)
                .padding(.vertical, 8)
                .accessibilityIdentifier("session.panel.moveControls")
                row("Customize Control Strip…", symbol: "slider.horizontal.3") {
                    closeThen { model.isEditingControls = true }
                }
                row(isControlsCollapsed ? "Expand Controls" : "Collapse Controls",
                    symbol: isControlsCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical") {
                    close()
                    onToggleControlsCollapsed()
                }
                if model.offersZoomToArea {
                    row("Zoom to Area", symbol: "plus.magnifyingglass", identifier: "session.panel.zoomToArea") {
                        close()
                        model.beginManualFocus()
                    }
                }
            }
        }
        .animation(motion, value: expanded)
    }

    /// A group one tap away: its title, and its rows folded out under it.
    private func disclosure(_ group: MoreGroup, title: String, symbol: String,
                            @ViewBuilder rows: () -> some View) -> some View {
        let isOpen = expanded.contains(group)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if isOpen { expanded.remove(group) } else { expanded.insert(group) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: symbol)
                        .frame(minWidth: 26)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(title)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 12)
                .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(.rect)
                .hoverEffect(.highlight)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
            if isOpen {
                VStack(alignment: .leading, spacing: 0) { rows() }
                    .padding(.leading, 38)
                    .padding(.bottom, 6)
                    .transition(.opacity)
            }
        }
    }

    /// A row at the groups' level that opens a page: the groups' symbol column and a chevron.
    private func topRow(_ title: String, symbol: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .frame(minWidth: 26)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(title)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 12)
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(.rect)
            .hoverEffect(.highlight)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    private func row(_ title: String, symbol: String, identifier: String? = nil, disabledReason: String? = nil,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
                .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(.rect)
                .hoverEffect(.highlight)
        }
        .buttonStyle(.plain)
        .disabled(disabledReason != nil)
        .opacity(disabledReason == nil ? 1 : 0.4)
        .accessibilityHint(disabledReason ?? "")
        .accessibilityIdentifier(identifier ?? title)
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }

    // MARK: Actions

    private var motion: Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.35, bounce: 0.1)
    }

    private func close() {
        model.isShowingSessionPanel = false
    }

    /// Closes the panel, then opens what it leads to once the panel has gone (a sheet can't
    /// open over the panel's own sheet on an iPhone).
    private func closeThen(_ action: @escaping @MainActor () -> Void) {
        openingDestination = true
        close()
        let delay: Duration = floats ? .zero : .milliseconds(450)
        Task { @MainActor in
            if delay > .zero { try? await Task.sleep(for: delay) }
            action()
            openingDestination = false
        }
    }
}

/// Leaf status line for the session panel so 1 Hz `model.connectionDetails` updates only
/// re-evaluate this line rather than `SessionPanel` or `RemoteSessionLayout`.
private struct SessionPanelStatusLine: View {
    let model: ScreenSessionModel
    let motion: Animation
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button {
            // One transaction for the details and the panel's height around them, so the panel
            // grows and shrinks with its contents (only the header animated before, and the
            // panel's height jumped).
            withAnimation(motion) { model.isShowingConnection.toggle() }
        } label: {
            // At accessibility sizes the route and Encrypted take a line each: side by side they
            // broke inside words ("Lo-cal Ne…").
            let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 6))
            layout {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: route.symbol)
                        .accessibilityHidden(true)
                    Text(statusText)
                        .monospacedDigit()
                        .truncationMode(.middle) // a long computer name keeps the figure after it
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                        .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                }
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .imageScale(.small)
                        .accessibilityHidden(true)
                    Text("Encrypted")
                    if !model.isInputOnly {
                        Image(systemName: "chevron.down")
                            .imageScale(.small)
                            .rotationEffect(.degrees(model.isShowingConnection ? 180 : 0))
                            .accessibilityHidden(true)
                    }
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(.rect)
            .hoverEffect(.highlight)
        }
        .buttonStyle(.plain)
        .disabled(model.isInputOnly)
        .accessibilityLabel(model.isAppMode ? "\(model.device.name), \(routeName), Encrypted" : "\(statusText), Encrypted")
        .accessibilityHint(model.isShowingConnection ? "Hides the connection's details." : "Shows the connection's details.")
        .accessibilityIdentifier("session.menu.connection")
    }

    private var isLocal: Bool { model.session.isOffTailnet == true }

    /// How this session reaches the computer, with the same name and symbol as its card.
    private var route: ConnectionHistory.Route {
        model.session.route?.kind == .privateAddress ? .privateAddress : isLocal ? .localNetwork : .tailscale
    }

    private var routeName: String { ConnectionHistory.Route.testHostName(model.device.host) ?? route.name }

    /// The route and the round trip. In App Mode the app has the title, so the computer is named
    /// here and the route is left to its symbol and the details.
    private var statusText: String {
        let name = model.isAppMode ? model.device.name : routeName
        guard let millis = model.connectionDetails?.roundTripMillis else { return name }
        return "\(name) · \(Int(millis.rounded()))\u{00A0}ms"
    }
}

/// Leaf connection metrics rows inside the session panel so 1 Hz `model.connectionDetails` updates
/// stay confined to these rows.
private struct SessionPanelConnectionRows: View {
    let model: ScreenSessionModel

    var body: some View {
        ConnectionFactRows(facts: ConnectionCard.Facts.make(from: model))
    }
}

/// One of the panel's toggles: a tile filling its column, the symbol over its name, like Control
/// Center's. On is filled with the accent colour; dimmed, with the reason as its VoiceOver hint,
/// when it can't be used. At accessibility sizes a row: the symbol in a circle, its name beside it.
private struct PanelToggle: View {
    let title: String
    let symbol: String
    let isOn: Bool
    let unavailableReason: String?
    /// False for a choice between two modes (Touch), whose name says which, and for an action
    /// (Disconnect), which VoiceOver read as a switch that was Off.
    var showsState = true
    var isDestructive = false
    var glyphColor: Color = .primary
    let identifier: String
    let action: () -> Void

    @ScaledMetric(relativeTo: .body) private var scaledSide: CGFloat = 58
    @ScaledMetric(relativeTo: .caption) private var tileHeight: CGFloat = 66
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var isRow: Bool { dynamicTypeSize.isAccessibilitySize }
    private var side: CGFloat { min(scaledSide, 64) }
    private var lit: Bool { showsState && isOn }
    private static let tileShape = RoundedRectangle(cornerRadius: 18, style: .continuous)

    var body: some View {
        Button(action: action) {
            if isRow { row } else { tile }
        }
        .buttonStyle(PanelPressStyle())
        .disabled(unavailableReason != nil)
        .opacity(unavailableReason == nil ? 1 : 0.35)
        .animation(.snappy(duration: 0.2), value: isOn)
        .accessibilityLabel(title)
        .accessibilityValue(showsState ? (isOn ? "On" : "Off") : "")
        .accessibilityAddTraits(showsState && isOn ? .isSelected : [])
        .accessibilityHint(unavailableReason ?? "")
        .accessibilityIdentifier(identifier)
    }

    private var fill: AnyShapeStyle {
        if lit { return AnyShapeStyle(Color.accentColor) }
        if isDestructive { return AnyShapeStyle(Color.red.opacity(0.14)) }
        return AnyShapeStyle(Color.primary.opacity(0.09))
    }

    private var glyph: some View {
        Image(systemName: symbol)
            .font(.title3.weight(.medium))
            .contentTransition(.symbolEffect(.replace))
            .foregroundStyle(lit ? Color.white : (isDestructive ? Color.red : glyphColor))
    }

    private var labelColor: Color {
        if lit { return .white }
        return isDestructive ? .red : .primary
    }

    private var tile: some View {
        VStack(spacing: 5) {
            glyph
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(labelColor)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: tileHeight, maxHeight: .infinity)
        .background(Self.tileShape.fill(fill))
        .contentShape(.hoverEffect, Self.tileShape)
        .contentShape(Self.tileShape)
        #if os(iOS)
        .hoverEffect(.highlight)
        #endif
    }

    private var row: some View {
        HStack(spacing: 14) {
            glyph
                .frame(width: side, height: side)
                .background(Circle().fill(fill))
            Text(title)
                .font(.body)
                .foregroundStyle(labelColor)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(.rect)
        #if os(iOS)
        .hoverEffect(.highlight)
        #endif
    }
}

/// A press that shrinks a little, like the strip's buttons.
private struct PanelPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}

/// A Display Size choice: a small desktop whose windows are larger or smaller, like what the
/// computer's screen will look like, with the name under it.
private struct DisplaySizeOption: View {
    let size: DisplaySize
    let isSelected: Bool
    /// The picture small on the leading side and the name beside it (accessibility sizes).
    var isRow = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            let layout = isRow ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 6))
            layout {
                DesktopPicture(scale: 1 / size.factor)
                    .aspectRatio(1.6, contentMode: .fit)
                    .padding(3)
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: isSelected ? 2.5 : 1)
                    }
                    .frame(width: isRow ? 72 : nil)
                Text(size.label)
                    .font(.caption)
                    .foregroundStyle(.primary) // the outline shows the choice; plum fades on grey glass
                    .lineLimit(isRow ? nil : 2)
                    .multilineTextAlignment(isRow ? .leading : .center)
                    .fixedSize(horizontal: false, vertical: true)
                if isRow { Spacer(minLength: 0) }
            }
            .frame(maxWidth: .infinity)
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(.rect)
            .hoverEffect(.highlight)
        }
        .buttonStyle(PanelPressStyle())
        .accessibilityLabel(size.label)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityIdentifier("session.panel.displaySize.\(size.rawValue)")
    }
}

/// A desktop in miniature: a menu bar and two windows, drawn at `scale` (larger for Larger Text).
private struct DesktopPicture: View {
    let scale: CGFloat

    var body: some View {
        Canvas { context, canvas in
            let corner: CGFloat = 7
            let screen = CGRect(origin: .zero, size: canvas).insetBy(dx: 0.5, dy: 0.5)
            context.fill(Path(roundedRect: screen, cornerRadius: corner, style: .continuous),
                         with: .linearGradient(Gradient(colors: [Color.accentColor.opacity(0.35), Color.accentColor.opacity(0.12)]),
                                               startPoint: .zero, endPoint: CGPoint(x: canvas.width, y: canvas.height)))
            let unit = canvas.height / 10 * scale
            let bar = CGRect(x: 0, y: 0, width: canvas.width, height: max(2, unit * 0.9))
            context.clip(to: Path(roundedRect: screen, cornerRadius: corner, style: .continuous))
            context.fill(Path(bar), with: .color(.primary.opacity(0.18)))
            let back = CGRect(x: unit * 2.6, y: bar.maxY + unit * 1.4, width: unit * 9, height: unit * 5.4)
            let front = CGRect(x: unit * 0.9, y: bar.maxY + unit * 0.8, width: unit * 7.5, height: unit * 4.6)
            for window in [back, front] {
                let shape = Path(roundedRect: window, cornerRadius: unit * 0.5, style: .continuous)
                context.fill(shape, with: .color(Color(white: window == front ? 0.98 : 0.9)))
                context.stroke(shape, with: .color(.black.opacity(0.08)), lineWidth: 0.5)
                for (index, color) in [Color.red, .yellow, .green].enumerated() {
                    let dot = CGRect(x: window.minX + unit * (0.45 + CGFloat(index) * 0.55), y: window.minY + unit * 0.4,
                                     width: unit * 0.35, height: unit * 0.35)
                    context.fill(Path(ellipseIn: dot), with: .color(color.opacity(0.8)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// The panel's own glass when it floats over the picture.
private struct PanelGlass: ViewModifier {
    let floats: Bool

    func body(content: Content) -> some View {
        if floats {
            content
                .clipShape(.rect(cornerRadius: 28, style: .continuous))
                .glassEffect(.regular, in: .rect(cornerRadius: 28, style: .continuous))
        } else {
            content
        }
    }
}

/// Where the floating panel goes: on a phone held sideways, a column the screen's height on the
/// strip's side; on an iPad, beside the strip's corner, above it (or below a strip at the top).
struct SessionPanelPlacement: Equatable {
    var frame: CGRect
    /// The corner it grows from: the session button's.
    var anchor: UnitPoint

    static let margin: CGFloat = 12

    static func make(screen: CGSize, insets: EdgeInsets, strip: CGRect?, dockIsLeading: Bool, dockIsTop: Bool,
                     isPhoneLandscape: Bool, isAccessibilitySize: Bool,
                     tabletopDeckTop: CGFloat? = nil) -> SessionPanelPlacement {
        let width = min(isAccessibilitySize ? 440 : 372, screen.width - 2 * margin)
        let top = max(insets.top, margin)
        let bottom = screen.height - max(insets.bottom, margin)
        let leadingEdge = max(insets.leading, margin)
        let trailingEdge = screen.width - max(insets.trailing, margin)
        if let tabletopDeckTop {
            // In tabletop mode, stay on the flat lower half below the hinge so rows never
            // bend across the crease and the standing picture remains unobstructed.
            let y = tabletopDeckTop
            let x = max(leadingEdge, 16)
            // Level with the foot of the trackpad (`tabletopDeck`'s bottom inset and padding).
            let bottom = screen.height - min(insets.bottom, 34) - 12
            return SessionPanelPlacement(frame: CGRect(x: x, y: y, width: width, height: max(0, bottom - y)),
                                         anchor: .topLeading)
        }
        let x = dockIsLeading ? leadingEdge : trailingEdge - width
        let anchor: UnitPoint = switch (dockIsLeading, dockIsTop) {
        case (true, true): .topLeading
        case (false, true): .topTrailing
        case (true, false): .bottomLeading
        case (false, false): .bottomTrailing
        }
        if isPhoneLandscape, dockIsTop, let strip {
            // Under a strip in a top corner, not over it: the column covered its leading half.
            let y = strip.maxY + margin
            return SessionPanelPlacement(frame: CGRect(x: x, y: y, width: width, height: max(0, bottom - y)), anchor: anchor)
        }
        if isPhoneLandscape || strip == nil {
            return SessionPanelPlacement(frame: CGRect(x: x, y: top, width: width, height: max(0, bottom - top)), anchor: anchor)
        }
        let strip = strip!
        let stripX = dockIsLeading ? max(leadingEdge, strip.minX) : min(trailingEdge, strip.maxX) - width
        if dockIsTop {
            let y = strip.maxY + margin
            return SessionPanelPlacement(frame: CGRect(x: stripX, y: y, width: width, height: max(0, bottom - y)), anchor: anchor)
        }
        let maxY = strip.minY - margin
        return SessionPanelPlacement(frame: CGRect(x: stripX, y: top, width: width, height: max(0, maxY - top)), anchor: anchor)
    }
}
#endif
