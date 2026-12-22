import SwiftUI
import VantageCore

#if os(iOS)
/// Settings → Controls on iPhone and iPad: Touch, Touch and Hold and Trackpad, each choice shown
/// as a small moving picture (`ControlPictures.swift`) rather than explained in a paragraph.
struct TouchSettingsSections: View {
    @AppStorage(ScreenSessionModel.touchModeKey) private var touchMode = InputController.TouchMode.direct
    @AppStorage(PointerPreferences.directTouchWithPointerKey) private var directWithPointer = true
    @AppStorage(PointerPreferences.directTouchOneFingerScrollKey) private var directTouchOneFingerScroll = true
    @AppStorage(PointerPreferences.macTouchKey) private var macTouch = true
    @AppStorage(ScreenSessionModel.threeFingerSwipesKey) private var threeFingerSwipes = true
    @AppStorage(PromptLoupe.autoZoomKey) private var autoZoomPrompts = true
    @AppStorage(TouchAndHold.defaultsKey) private var touchAndHold = TouchAndHold.drag
    @AppStorage(ScreenSessionModel.trackpadSensitivityKey) private var sensitivity = InputController.defaultTrackpadSensitivity
    @AppStorage(ScrollSpeed.defaultsKey) private var scrollSpeed = ScrollSpeed.standard

    private static let defaultSensitivity = InputController.defaultTrackpadSensitivity

    private var speedsAreDefault: Bool {
        abs(sensitivity - Self.defaultSensitivity) < 0.01 && abs(scrollSpeed - ScrollSpeed.standard) < 0.01
    }

    var body: some View {
        Section {
            PictureChoice(selection: $touchMode, options: [
                .init(value: .direct, picture: .directTouch, title: "Direct",
                      accessibilityDescription: "The pointer goes where your finger touches."),
                .init(value: .trackpad, picture: .trackpad, title: "Trackpad",
                      accessibilityDescription: "Your finger moves the pointer from wherever it is, like a laptop's trackpad."),
            ])
            .accessibilityIdentifier("settings.touchMode")
            .settingsAnchor("Touch")
            Toggle("Direct Touch with a Mouse or Trackpad", isOn: $directWithPointer)
                .accessibilityIdentifier("settings.directTouchWithPointer")
                .settingsAnchor("Direct Touch with a Mouse or Trackpad")
            Toggle(isOn: $directTouchOneFingerScroll) {
                Text("One-Finger Scroll in Direct Touch")
                if macTouch { Text("Only when Native Touch isn't active") }
            }
            .foregroundStyle(macTouch ? .secondary : .primary)
            .accessibilityIdentifier("settings.directTouchOneFingerScroll")
            .settingsAnchor("One-Finger Scroll in Direct Touch")
            Toggle("Native Touch", isOn: $macTouch)
                .accessibilityIdentifier("settings.macTouch")
                .settingsAnchor("Native Touch")
            Toggle("Three-Finger Swipes", isOn: $threeFingerSwipes)
                .accessibilityIdentifier("settings.threeFingerSwipes")
                .settingsAnchor("Three-Finger Swipes")
            Toggle("Auto-Zoom Permission Prompts", isOn: $autoZoomPrompts)
                .accessibilityIdentifier("settings.autoZoomPrompts")
                .settingsAnchor("Auto-Zoom Permission Prompts")
        } header: {
            Text("Touch")
        } footer: {
            Text("In Direct Touch, swiping with one finger scrolls and Touch and Hold drags. While a mouse or trackpad is connected, it points and your fingers touch the computer directly. With Native Touch, a Mac on macOS 27 or a Windows PC takes your fingers as real multi-touch input instead.")
        }

        Section {
            PictureChoice(selection: $touchAndHold, options: [
                .init(value: .drag, picture: .holdToDrag, title: "Drag",
                      accessibilityDescription: "Holding a finger still picks up what's under the pointer; move to drag it, lift to drop it."),
                .init(value: .secondaryClick, picture: .holdForSecondaryClick, title: "Secondary Click",
                      accessibilityDescription: "Holding a finger still opens the menu for what's under the pointer."),
            ])
            .accessibilityIdentifier("settings.touchAndHold")
            .settingsAnchor("Touch and Hold")
        } header: {
            Text("Touch and Hold")
        } footer: {
            if macTouch { Text("Applies in Trackpad mode, or when Native Touch isn't active.") }
        }

        Section {
            SpeedSlider(title: "Tracking Speed",
                        value: Binding(get: { sensitivity }, set: { sensitivity = ($0 * 10).rounded() / 10 }), range: 0.5...3,
                        spokenValue: "\(sensitivity.formatted(.number.precision(.fractionLength(1)))) times")
                .accessibilityIdentifier("settings.trackingSpeed")
                .settingsAnchor("Tracking Speed")
            SpeedSlider(title: "Scrolling Speed",
                        value: Binding(get: { ScrollSpeed.sliderValue(for: scrollSpeed) },
                                       set: { scrollSpeed = ScrollSpeed.speed(forSliderValue: $0) }),
                        range: ScrollSpeed.sliderRange,
                        spokenValue: "\(scrollSpeed.formatted(.number.precision(.fractionLength(0...2)))) times")
                .accessibilityIdentifier("settings.scrollingSpeed")
                .settingsAnchor("Scrolling Speed")
            Button("Reset Speeds") {
                sensitivity = Self.defaultSensitivity
                scrollSpeed = ScrollSpeed.standard
            }
            .disabled(speedsAreDefault)
            .accessibilityIdentifier("settings.resetTrackpadSpeeds")
            .settingsAnchor("Reset Speeds")
            NavigationLink { NaturalScrollingSettings() } label: { Text("Natural Scrolling") }
                .settingsAnchor("Natural Scrolling")
        } header: {
            Text("Trackpad")
        }
    }
}

/// Natural Scrolling belongs to each computer (Edit Computer → Controls); this lists them so it
/// can be set from Controls too, without a second, global switch.
struct NaturalScrollingSettings: View {
    @Environment(DeviceStore.self) private var store

    var body: some View {
        List {
            Section {
                ForEach(store.devices) { device in
                    Toggle(isOn: Binding(get: { store.savedDevice(device.id)?.naturalScroll ?? device.naturalScroll },
                                         set: { natural in
                                             guard var saved = store.savedDevice(device.id) else { return }
                                             saved.naturalScroll = natural
                                             saved.naturalScrollChosen = true
                                             store.update(saved)
                                         })) {
                        Label(device.name, systemImage: HostNoun(device.platform).symbol)
                    }
                }
            } footer: {
                Text("Content follows your fingers, as on an iPhone. Until you change it, each computer uses its own setting.")
            }
        }
        .overlay {
            if store.devices.isEmpty {
                ContentUnavailableView("No Computers", systemImage: "desktopcomputer")
            }
        }
        .navigationTitle("Natural Scrolling")
    }
}

/// Per-computer Tracking Speed and Scrolling Speed overrides (Edit Computer → Controls → Speeds).
/// Nil values follow the global sliders in Settings → Controls → Trackpad.
struct ComputerSpeedSettings: View {
    let name: String
    @Binding var trackpadSensitivity: Double?
    @Binding var scrollSpeed: Double?
    @AppStorage(ScreenSessionModel.trackpadSensitivityKey) private var defaultSensitivity = InputController.defaultTrackpadSensitivity
    @AppStorage(ScrollSpeed.defaultsKey) private var defaultScrollSpeed = ScrollSpeed.standard

    private var effectiveSensitivity: Double { trackpadSensitivity ?? defaultSensitivity }
    private var effectiveScrollSpeed: Double { scrollSpeed ?? defaultScrollSpeed }
    private var usesDefaults: Bool { trackpadSensitivity == nil && scrollSpeed == nil }

    var body: some View {
        Form {
            Section {
                SpeedSlider(title: "Tracking Speed",
                            value: Binding(get: { effectiveSensitivity },
                                           set: { trackpadSensitivity = ($0 * 10).rounded() / 10 }),
                            range: 0.5...3,
                            spokenValue: "\(effectiveSensitivity.formatted(.number.precision(.fractionLength(1)))) times")
                    .accessibilityIdentifier("editComputer.trackingSpeed")
                SpeedSlider(title: "Scrolling Speed",
                            value: Binding(get: { ScrollSpeed.sliderValue(for: effectiveScrollSpeed) },
                                           set: { scrollSpeed = ScrollSpeed.speed(forSliderValue: $0) }),
                            range: ScrollSpeed.sliderRange,
                            spokenValue: "\(effectiveScrollSpeed.formatted(.number.precision(.fractionLength(0...2)))) times")
                    .accessibilityIdentifier("editComputer.scrollingSpeed")
                Button("Use Default Speeds") {
                    trackpadSensitivity = nil
                    scrollSpeed = nil
                }
                .disabled(usesDefaults)
                .accessibilityIdentifier("editComputer.resetSpeeds")
            } footer: {
                Text("Overrides Tracking Speed and Scrolling Speed in Settings → Controls for \(name) only.")
            }
        }
        .navigationTitle("Speeds")
    }
}

/// Settings → External Display: a display connected by cable or AirPlay shows the computer at the
/// display's own shape and size while this device becomes its trackpad and keyboard.
struct ExternalDisplaySettings: View {
    @AppStorage(ExternalDisplay.enabledKey) private var showsComputer = true
    @AppStorage(ExternalDisplay.deckKey) private var deck = TabletopDeckMode.trackpad

    var body: some View {
        Form {
            Section {
                ExternalDisplayPicture(deck: showsComputer ? deck : nil)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
            }
            Section {
                Toggle("Show the Computer on a Connected Display", isOn: $showsComputer)
                    .accessibilityIdentifier("settings.externalDisplay")
                    .settingsAnchor("Show the Computer on a Connected Display")
                Picker("This \(LocalDevice.noun) Shows", selection: $deck) {
                    ForEach(TabletopDeckMode.allCases) { mode in
                        Label(mode.label, systemImage: mode.symbol).tag(mode)
                    }
                }
                .disabled(!showsComputer)
            } footer: {
                Text("During a session, plug this \(LocalDevice.noun) into a display or choose a TV in Screen Mirroring. The computer fills the display at its own shape, and this \(LocalDevice.noun) becomes its trackpad and keyboard.")
            }
        }
        .settingsSearchLanding()
        .navigationTitle("External Display")
    }
}

/// A display showing the computer, with this device in front of it as the trackpad and keyboard
/// (or, with the setting off, simply mirroring). Drawn, not a screenshot, so it follows the accent
/// colour and appearance.
private struct ExternalDisplayPicture: View {
    /// What the device shows meanwhile; nil when the display just mirrors.
    let deck: TabletopDeckMode?

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            VStack(spacing: 0) {
                screen
                    .frame(width: 200, height: 118)
                    .padding(5)
                    .background(Color(white: 0.12), in: .rect(cornerRadius: 9, style: .continuous))
                Rectangle().fill(Color(.systemGray3)).frame(width: 26, height: 16)
                Capsule().fill(Color(.systemGray3)).frame(width: 70, height: 5)
            }
            .padding(.trailing, 34)
            phone
                .offset(y: 6)
        }
        .padding(.vertical, 6)
        .animation(.smooth(duration: 0.3), value: deck)
        .accessibilityHidden(true)
    }

    private var screen: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color.accentColor.opacity(0.6), Color.accentColor.opacity(0.25)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Rectangle().fill(.white.opacity(0.55)).frame(height: 5)
            RoundedRectangle(cornerRadius: 3).fill(.white.opacity(0.92))
                .frame(width: 92, height: 56)
                .offset(x: 26, y: 22)
        }
        .clipShape(.rect(cornerRadius: 5, style: .continuous))
    }

    /// The device: the deck it shows, or the same picture as the display when it mirrors.
    private var phone: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(Color(white: 0.12))
            .frame(width: 50, height: 96)
            .overlay {
                Group {
                    if let deck {
                        VStack(spacing: 3) {
                            if deck != .keyboard {
                                RoundedRectangle(cornerRadius: 4).fill(Color(white: 0.24))
                            }
                            if deck != .trackpad {
                                VStack(spacing: 2) {
                                    ForEach(0..<4, id: \.self) { _ in
                                        HStack(spacing: 2) {
                                            ForEach(0..<6, id: \.self) { _ in
                                                RoundedRectangle(cornerRadius: 1).fill(Color(white: 0.32))
                                            }
                                        }
                                    }
                                }
                                .frame(height: deck == .both ? 26 : nil)
                            }
                        }
                        .padding(4)
                    } else {
                        screen.padding(3)
                    }
                }
                .clipShape(.rect(cornerRadius: 8, style: .continuous))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(.primary.opacity(0.2), lineWidth: 1)
            }
    }
}

/// What each mouse button does in a session, from Settings (`MouseButtonAction`), as a compact table.
struct MouseButtonTable: View {
    @AppStorage(MouseButtonAction.defaultsKey(for: .middle)) private var middle = MouseButtonAction.click
    @AppStorage(MouseButtonAction.defaultsKey(for: .back)) private var back = MouseButtonAction.click
    @AppStorage(MouseButtonAction.defaultsKey(for: .forward)) private var forward = MouseButtonAction.click

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
            row("Move", symbol: "computermouse", does: "Moves the pointer")
            row("Left Button", symbol: "cursorarrow.click", does: "Click")
            row("Left Button Twice", symbol: "cursorarrow.click.2", does: "Double-Click")
            row("Right Button", symbol: "contextualmenu.and.cursorarrow", does: "Secondary Click")
            row("Middle Button", symbol: "computermouse", does: middle.label(for: .middle))
            row("Side Buttons", symbol: "arrow.left.arrow.right", does: "\(back.label(for: .back)), \(forward.label(for: .forward))")
            row("Hold and Move", symbol: "hand.draw", does: "Drag")
            row("Wheel", symbol: "arrow.up.arrow.down", does: "Scroll")
        }
        .padding(.vertical, 4)
    }

    private func row(_ input: LocalizedStringKey, symbol: String, does action: String) -> some View {
        GridRow {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(input)
            Text(action)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Settings → Controls → Mouse → Set Up a Mouse on iPhone. iOS takes a mouse only through
/// AssistiveTouch; these are the four switches to flip, each with a small picture of it.
/// iOS opens only an app's own page in Settings, so the button goes there and the steps start
/// from Settings' first screen. The paths are Apple's; the simulator has no AssistiveTouch, so
/// their wording still needs a look on a device.
struct MouseSetupScreen: View {
    @Environment(\.openURL) private var openURL

    private struct Step: Identifiable {
        let id: Int
        let title: LocalizedStringKey
        let path: LocalizedStringKey
        let symbol: String
        let control: StepPicture.Control
    }

    private let steps = [
        Step(id: 1, title: "Turn On AssistiveTouch", path: "Settings › Accessibility › Touch › AssistiveTouch",
             symbol: "hand.point.up.braille", control: .switchOn),
        Step(id: 2, title: "Pair the Mouse", path: "AssistiveTouch › Devices › Bluetooth Devices, with the mouse ready to pair",
             symbol: "computermouse", control: .check),
        Step(id: 3, title: "Turn Off Perform Touch Gestures", path: "Back on the AssistiveTouch screen",
             symbol: "hand.tap", control: .switchOff),
        Step(id: 4, title: "Choose a Secondary Click", path: "Settings › General › Trackpad & Mouse › Secondary Click",
             symbol: "contextualmenu.and.cursorarrow", control: .check),
    ]

    var body: some View {
        List {
            Section {
                ForEach(steps) { step in
                    HStack(alignment: .center, spacing: 14) {
                        Text("\(step.id)")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(.tint, in: .circle)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(step.title).font(.body.weight(.semibold))
                            Text(step.path).font(.subheadline).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        StepPicture(symbol: step.symbol, control: step.control)
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                }
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            } footer: {
                Text("If the mouse is paired with another device, unpair it there first.")
            }

            Section("In a Session") {
                MouseButtonTable()
            }
        }
        .navigationTitle("Mouse on iPhone")
    }
}

/// A sliver of a phone with the row to change floating over it: its symbol and the switch or
/// tick as it should end up.
private struct StepPicture: View {
    enum Control { case switchOn, switchOff, check }
    let symbol: String
    let control: Control

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color(.systemGray5))
                .overlay {
                    VStack(spacing: 5) {
                        Capsule().fill(Color(.systemGray3)).frame(width: 14, height: 3)
                        ForEach(0..<4, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 2).fill(Color(.systemGray4)).frame(height: 5)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 5)
                    .frame(maxHeight: .infinity, alignment: .top)
                }
                .frame(width: 40, height: 64)
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                switch control {
                case .switchOn, .switchOff:
                    Capsule()
                        .fill(control == .switchOn ? Color.green : Color(.systemGray4))
                        .frame(width: 26, height: 16)
                        .overlay(alignment: control == .switchOn ? .trailing : .leading) {
                            Circle().fill(.white).padding(2)
                        }
                case .check:
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 8, style: .continuous))
            .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
            .offset(x: 12)
        }
        .frame(width: 76, height: 64)
        .accessibilityHidden(true)
    }
}
#endif

/// Settings → Controls → Scrolling Speed on the Mac and Vision Pro (iPhone and iPad show it with
/// Tracking Speed under Trackpad).
struct ScrollSpeedRow: View {
    @AppStorage(ScrollSpeed.defaultsKey) private var scrollSpeed = ScrollSpeed.standard

    var body: some View {
        Slider(value: Binding(get: { ScrollSpeed.sliderValue(for: scrollSpeed) },
                              set: { scrollSpeed = ScrollSpeed.speed(forSliderValue: $0) }),
               in: ScrollSpeed.sliderRange) {
            Text("Scrolling Speed")
        } minimumValueLabel: {
            Image(systemName: "tortoise.fill").accessibilityHidden(true)
        } maximumValueLabel: {
            Image(systemName: "hare.fill").accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Scrolling Speed")
        .accessibilityValue("\(SpeedWords.word(for: (ScrollSpeed.sliderValue(for: scrollSpeed) - ScrollSpeed.sliderRange.lowerBound) / (ScrollSpeed.sliderRange.upperBound - ScrollSpeed.sliderRange.lowerBound))), \(scrollSpeed.formatted(.number.precision(.fractionLength(0...2)))) times")
        .accessibilityAdjustableAction { direction in
            let range = ScrollSpeed.sliderRange, step = (range.upperBound - range.lowerBound) / 10
            let now = ScrollSpeed.sliderValue(for: scrollSpeed)
            let next = direction == .increment ? min(range.upperBound, now + step) : max(range.lowerBound, now - step)
            scrollSpeed = ScrollSpeed.speed(forSliderValue: next)
        }
    }
}

/// Slowest…Fastest for VoiceOver, as the tortoise and hare at a speed slider's ends say it.
enum SpeedWords {
    static func word(for fraction: Double) -> String {
        switch fraction {
        case ..<0.1: "Slowest"
        case ..<0.4: "Slow"
        case ..<0.6: "Medium"
        case ..<0.9: "Fast"
        default: "Fastest"
        }
    }
}
