import SwiftUI
import UniformTypeIdentifiers
import VantageCore
#if os(macOS)
import AppKit
#endif

/// Full-screen remote session: makes the screen session's model once, then lays it out
/// (`RemoteSessionLayout`). The model is made when the screen appears rather than in `init`, so
/// a parent re-rendering never makes a second connection or Keychain identity.
struct RemoteSessionScreen: View {
    let device: SavedDevice
    /// Trackpad & Keyboard: the computer's input, with no picture.
    var inputOnly = false
    var window = false
    /// When set on a desktop session, opens directly in native App Mode following this app.
    var initialAppBundleID: String? = nil
    var initialAppName: String? = nil
    @Environment(DeviceStore.self) private var store
    @State private var model: ScreenSessionModel?

    var body: some View {
        if let model {
            RemoteSessionLayout(model: model)
        } else {
            placeholder.onAppear {
                // Takes this computer's shared `FileLink`, so files keep moving after the screen closes.
                let created = ScreenSessionModel(device: device, store: store, fileLink: FileTransferCenter.shared.link(for: device),
                                                 inputOnly: inputOnly, window: window,
                                                 initialAppBundleID: initialAppBundleID, initialAppName: initialAppName)
                #if os(iOS)
                if !created.isWindowSession && !created.isInputOnly {
                    VisibleSessionCover.setAppModeHandler(owner: ObjectIdentifier(created)) { [weak created] bundleID, appName in
                        guard let created, !created.isWindowSession, !created.isInputOnly else { return false }
                        if let bundleID {
                            // Even when the host declines App Mode, `switchToApp` already falls
                            // back in place with a notice; keep the active desktop session open.
                            _ = created.switchToApp(bundleID: bundleID, name: appName)
                        } else {
                            created.exitAppMode()
                        }
                        return true
                    }
                }
                #endif
                model = created
            }
        }
    }

    @ViewBuilder private var placeholder: some View {
        #if os(visionOS)
        Color.clear
        #else
        Color.black.ignoresSafeArea()
        #endif
    }
}

/// The screen session laid out: the picture, input capture, the control strip and dictation
/// panel, notices and the connection overlay, all reading one `ScreenSessionModel`.
struct RemoteSessionLayout: View {
    @Bindable var model: ScreenSessionModel
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.closeSessionCover) private var closeSessionCover
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @Environment(DeviceStore.self) private var store

    @FocusState private var transcriptFocused: Bool
    /// Keep the request while a sheet owns first responder, including the interval
    /// between dismissing a compact session panel and presenting its destination.
    @State private var wantsKeyboard = false
    @State private var openingPanelDestination = false
    private var showKeyboard: Bool {
        wantsKeyboard && !model.isShowingSessionPanel && !openingPanelDestination
            && !model.isEditingControls && !model.isShowingTransfers && !model.isShowingDictationHistory
            && !model.isPickingFiles && !model.isPickingPhotos && model.passwordPrompt == nil && model.shortcutEditor == nil
    }
    /// The Apps rail is on screen (it stays a moment after closing, to fly its icons home).
    @State private var railPresented = false
    /// Where the strip's stack of app icons is, on screen, for the rail's icons to fly out of.
    @State private var appsStackFrame: CGRect?
    @State private var stripScreenFrame: CGRect?
    /// Where Live Mic's pill last sat by the strip, on screen.
    @State private var liveMicScreenFrame: CGRect?
    /// The bottom of the agents' banner and approval cards, on screen, while they're up.
    @State private var agentBannerBottom: CGFloat?
    /// Width of the visible top-banner stack, used to clear a colliding top-docked control strip.
    @State private var topBannerWidth: CGFloat = 0
    /// Safe-area width (same space as `toolbarSpace`), measured alongside `screenSize`.
    @State private var safeAreaWidth: CGFloat = 0
    /// Bounding frame of the entire floating controls stack (strip plus any stacked App Keys,
    /// dictation panel or clipboard offer) in `toolbarSpace`, for top-banner clearance.
    @State private var topControlsFrame = CGRect.zero
    /// The cards alone, which a vertical strip has beside it, and the room they and the strip share.
    @State private var stripCardsFrame = CGRect.zero
    @State private var controlsSize = CGSize.zero
    /// The whole screen, under the safe area; nil until the first layout pass measures it so the
    /// initial connect sends the real viewport instead of a hardcoded iPad size.
    @State private var screenSize: CGSize?
    @State private var screenInsets = EdgeInsets()
    @State private var cameraAtBottom = false
    /// An iPhone Duo set up like a laptop: the picture above the fold, keyboard and trackpad below.
    @State private var foldedLikeALaptop: TabletopLayout?
    @AppStorage(TabletopDeckMode.enabledKey) private var tabletopEnabled = true
    @AppStorage(TabletopDeckMode.defaultsKey) private var tabletopMode = TabletopDeckMode.trackpad
    @AppStorage(TabletopKeyboardStyle.defaultsKey) private var tabletopKeyboardStyle = ""
    private var tabletop: TabletopLayout? { tabletopEnabled && externalScreen == nil ? foldedLikeALaptop : nil }
    #if os(iOS)
    /// A display connected by cable or AirPlay: the picture moves there, fitted to its shape, and
    /// this device becomes the trackpad and keyboard (`ExternalDisplay`).
    private let externalDisplay = ExternalDisplay.shared
    @AppStorage(ExternalDisplay.enabledKey) private var usesExternalDisplay = true
    private var externalScreen: ExternalDisplay.Screen? {
        usesExternalDisplay && !model.isInputOnly && !model.isWindowSession ? externalDisplay.screen : nil
    }
    #else
    private var externalScreen: (size: CGSize, scale: CGFloat)? { nil }
    #endif
    @Environment(\.displayScale) private var displayScale
    /// The strip's collapsed state and corner: seeded from the defaults and written back on
    /// change, not `@AppStorage`. UI tests and screenshot launches pin these keys in the
    /// argument domain (`-vantage.toolbarDock bottomLeft`), which outranks every write, so an
    /// `@AppStorage` strip could never move or collapse during such a launch.
    @State private var collapse = ControlStripCollapseState(collapsed: UserDefaults.standard.bool(forKey: "vantage.toolbarCollapsed"))
    @AppStorage("vantage.autoCollapseControls") private var autoCollapseControls = true
    private var toolbarCollapsed: Bool { collapse.isCollapsed }

    private var canAutoCollapse: Bool {
        #if os(visionOS)
        false
        #else
        autoCollapseControls && collapse.canAutoCollapse && !model.areControlsHidden
            && !model.isInputOnly && externalScreen == nil && tabletop == nil
        #endif
    }

    private func collapseAnimation() -> Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.35, bounce: 0.08)
    }

    private func autoCollapse() {
        guard canAutoCollapse else { return }
        withAnimation(collapseAnimation()) {
            collapse.collapseAutomatically()
        }
    }

    private func collapseAfterAction() {
        guard autoCollapseControls, !model.isInputOnly, externalScreen == nil, tabletop == nil else { return }
        collapse.collapseForAction()
    }

    @State private var toolbarDock = ToolbarDock(rawValue: UserDefaults.standard.string(forKey: "vantage.toolbarDock") ?? "") ?? .bottomLeft
    /// Horizontal or vertical once someone has chosen; nil is `StripOrientation.automatic`.
    @State private var savedOrientation = StripOrientation(rawValue: UserDefaults.standard.string(forKey: StripOrientation.defaultsKey) ?? "")
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    /// Which way the window is turned, for which side of a sideways iPhone has the camera.
    @State private var interfaceOrientation = UIInterfaceOrientation.unknown
    /// This session window's physical screen scale (differs from `displayScale` in iPadOS More Space).
    @State private var panelNativeScale: CGFloat?
    #endif
    /// Where the finger has dragged the strip from its corner. Plain state rather than
    /// `@GestureState`, so the release can animate it back in the same transaction that moves
    /// the corner and the strip travels one path instead of two competing springs.
    @State private var toolbarOffset = CGSize.zero
    /// The strip's resting frame in `toolbarSpace`, measured whenever it isn't being dragged.
    @State private var toolbarFrame = CGRect.zero
    @GestureState private var isDraggingToolbar = false
    @State private var stripTapGuard = StripTapGuard()
    @AppStorage("vantage.pencilSqueeze") private var pencilSqueeze = PencilAction.collapseControls
    @AppStorage("vantage.pencilDoubleTap") private var pencilDoubleTap = PencilAction.rightClick
    @AppStorage("vantage.pencilHoverMovesPointer") private var pencilHoverMovesPointer = true
    @AppStorage(DictationHistory.enabledKey) private var savesDictationHistory = true
    #if os(macOS)
    @AppStorage(MacKeyboardSettings.swapCommandControlKey) private var swapsCommandAndControl = false
    @State private var windowShape = SessionWindowShape()
    #if DEBUG
    @State private var keyProbe = KeyProbe()
    #endif
    #endif

    var session: ClientSession { model.session }
    var device: SavedDevice { model.device }
    #if os(macOS)
    // For the Mac layout in `RemoteSessionScreen+macOS.swift`; the stored properties stay private so `@State` defers.
    var macSwapsCommandAndControl: Bool { swapsCommandAndControl }
    #if DEBUG
    var macKeyProbe: KeyProbe { keyProbe }
    #endif
    #endif
    /// "Mac" or "PC", for everything the session says about the computer.
    var host: HostNoun { model.host }
    /// What the host fits its picture to: the screen, the half above the fold in tabletop, or on
    /// an iPhone the part clear of the camera, the home indicator and the rounded corners (so a
    /// virtual display takes that shape and fills it).
    private var viewportSize: CGSize? { externalScreen?.size ?? tabletop?.picture.size ?? phonePictureArea?.size ?? screenSize }
    private var measuredViewport: Viewport? {
        #if os(iOS)
        let scale = externalScreen?.scale ?? displayScale
        #else
        let scale = displayScale
        #endif
        return viewportSize.map { Viewport(widthPoints: Double($0.width), heightPoints: Double($0.height), scale: Double(scale)) }
    }
    private var effectivePanelNativeScale: Double? {
        #if os(iOS)
        externalScreen == nil ? panelNativeScale.map(Double.init) : nil
        #else
        nil
        #endif
    }
    #if os(visionOS)
    /// The Mac display's width over its height (16:10 until the host says which display).
    private var visionPictureAspect: CGFloat {
        session.activeConfig.map { CGFloat($0.display.pointWidth) / CGFloat(max($0.display.pointHeight, 1)) } ?? 16 / 10
    }
    #endif
    /// The deck fills the screen (Trackpad & Keyboard, or the picture on a connected display), so an
    /// agent's banner and approval card sit in it under the strip rather than over it.
    private var showsAgentBannerOnDeck: Bool {
        #if os(iOS)
        model.isInputOnly || externalScreen != nil
        #else
        false
        #endif
    }
    #if canImport(UIKit)
    private var interactivePicture: RemoteSessionRepresentable {
        var picture = RemoteSessionRepresentable(input: model.input, video: model.video,
                                                stickyModifiers: model.stickyModifiers, screenLabel: screenLabel,
                                                pencilSqueeze: pencilSqueeze, pencilDoubleTap: pencilDoubleTap,
                                                pencilHoverMovesPointer: pencilHoverMovesPointer,
                                                onPencilAction: performPencilAction)
        picture.isFrozen = model.isSelectingText
        picture.onSelectTextShortcut = selectTextAction
        #if os(iOS)
        if model.isLive && canAutoCollapse { picture.onHardwareInput = { autoCollapse() } }
        picture.stylus = session.capabilities?.stylus == true
        picture.touch = session.capabilities?.touch == true
        picture.touchTimestamps = session.capabilities?.touchTimestamps == true
        picture.windowButtonsSnapshot = model.windowButtonsSnapshot
        picture.activeDisplayID = session.activeConfig?.display.id
        picture.windowButtonsActive = model.wantsWindowButtons && model.windowButtonsSnapshot != nil && !model.isSelectingText
        picture.trafficLightsBubble = model.trafficLightsBubble
        picture.onTrafficLightsBubbleChange = { [weak model] state in
            model?.trafficLightsBubble = state
        }
        picture.onWindowButtonAction = { [weak model] action in
            model?.performWindowButtonAction(action)
        }
        picture.pictureLayout = pictureLayout
        picture.pictureFocusRect = model.activePictureFocusRect
        picture.isSelectingManualFocus = model.promptLoupe.isSelectingManualArea
        picture.onManualFocusTap = model.promptLoupe.isSelectingManualArea ? { [weak model] displayPoint in
            model?.applyManualFocus(at: displayPoint)
        } : nil
        picture.onGestureActiveChange = { [weak model] active in
            model?.setGestureActive(active)
        }
        #endif
        return picture
    }
    #endif

    @ViewBuilder private var sessionSurface: some View {
        #if os(iOS)
        if model.isInputOnly || externalScreen != nil {
            if model.isConnected { inputOnlyDeck }
        } else if model.isConnected, !model.isChoosingWindow {
            interactivePicture
                .overlay { pictureCover }
                .overlay { AgentPointers(agents: model.agents, mapping: model.input.pointerMapping, displayID: session.activeConfig?.display.id) }
                .overlay {
                    if let bubble = model.trafficLightsBubble, !model.promptLoupe.isActive {
                        TrafficLightsBubble(state: bubble) { action in
                            model.performWindowButtonAction(action)
                        }
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.92).combined(with: .opacity))
                    }
                }
                .animation(reduceMotion ? .easeInOut(duration: 0.14) : .snappy(duration: 0.2), value: model.trafficLightsBubble != nil)
                // The half above the fold in tabletop; nil sizes fill the screen as always.
                .frame(width: tabletop?.picture.width, height: tabletop?.picture.height)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea()
        }
        #elseif canImport(UIKit) // visionOS
        if model.isConnected, !model.isChoosingWindow {
            interactivePicture
                .overlay { pictureCover }
                // Exactly the Mac's shape, so a window that's a little off never shows black
                // bars (see `VisionSessionPicture`).
                .background(.black)
                .aspectRatio(visionPictureAspect, contentMode: .fit)
                .clipShape(.rect(cornerRadius: VisionSessionPicture.cornerRadius, style: .continuous))
        }
        #elseif os(macOS)
        if model.isConnected, !model.isChoosingWindow {
            macSessionSurface
                .overlay { pictureCover }
        }
        #endif
    }

    private var canBringWindowForward: Bool {
        #if os(macOS)
        guard !model.isViewOnly, !AppLock.shared.isLocked else { return false }
        #endif
        return session.activeConfig?.windowControl == true
    }

    @ViewBuilder private var sessionStatus: some View {
        // Until the first picture the connecting card says everything, a display asleep or a
        // screen that never started included; after it, the note over the frozen picture.
        if model.isChoosingWindow {
            RemoteWindowPicker(model: model)
                .transition(.opacity)
        } else if model.isConnected, session.windowPaused {
            Color.black.ignoresSafeArea()
            ContentUnavailableView {
                Label("Window Paused", systemImage: "rectangle.on.rectangle")
            } description: {
                Text("Stage Manager moved this window to the side on the Mac.")
            } actions: {
                if canBringWindowForward {
                    Button("Bring Forward", action: session.bringWindowForward)
                        .buttonStyle(.borderedProminent)
                }
                Button("Disconnect", action: model.disconnect)
            }
            .environment(\.colorScheme, .dark)
        } else if !model.isLive {
            connectionOverlay
                .transition(.opacity)
        } else if let screenNote = model.screenNote {
            MacScreenNote(kind: screenNote, host: host, isWaking: model.isWakeRequested, hasPicture: model.hasPicture,
                          onWake: model.wakeDisplay)
                .padding(.bottom, belowPicture)
                .transition(.opacity)
        }
    }

    /// What VoiceOver calls the picture of the host's screen.
    var screenLabel: String { model.isWindowSession ? model.windowTitle : "Screen of \(device.name)" }

    private var sessionContent: some View {
        ZStack {
            screenGeometry
            #if os(iOS)
            // Measure inside the full-screen proposal. Measuring outside ignoresSafeArea
            // made the keyboard shrink the lower half below TabletopLayout's minimum.
            Color.black
                .onGeometryChange(for: TabletopLayout?.self) { proxy in
                    if #available(iOS 27.1, *) { TabletopLayout(proxy) } else { nil }
                } action: { layout in
                    if (layout != nil) != (foldedLikeALaptop != nil) {
                        Log(.input).debug("Tabletop layout active: \(layout != nil, privacy: .public), keyboard: \(showKeyboard, privacy: .public)")
                    }
                    withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.4)) { foldedLikeALaptop = layout }
                }
                .onGeometryChange(for: Bool.self) { proxy in
                    if #available(iOS 27.1, *) {
                        return proxy.reservedRegions(kind: .occlusion).contains {
                            $0.isActive && $0.frame.midY > proxy.size.height / 2
                        }
                    }
                    return false
                } action: { cameraAtBottom = $0 }
                .ignoresSafeArea()
            #elseif !os(visionOS) // the window's glass frames the picture there
            Color.black.ignoresSafeArea()
            #endif

            sessionSurface
            sessionStatus

            VStack {
                VStack(spacing: 0) {
                    #if os(macOS)
                    if model.showsFullScreenExit && model.isConnected {
                        FullScreenExitPill(name: device.name,
                                           onExitFullScreen: {
                                               model.showsFullScreenExit = false
                                               windowShape.toggleFullScreen()
                                           },
                                           onDisconnect: { model.disconnect() })
                            .padding(.top, 12)
                            .transition(bannerTransition)
                    }
                    if let hint = model.fullScreenNotice.value {
                        SessionHintNotice(symbol: "arrow.down.right.and.arrow.up.left", message: hint)
                            .padding(.top, 12)
                            .transition(bannerTransition)
                            .allowsHitTesting(false)
                    }
                    if model.viewsThisMac && model.isLive {
                        ThisMacBanner(isViewOnly: model.isViewOnly)
                            .padding(.top, 12)
                            .transition(bannerTransition)
                    }
                    #endif
                    // A sleeping Mac also reports its lock screen; the asleep note says enough. Before the
                    // picture the connecting card has the lock and its Unlock.
                    if model.isLive, model.windowIsViewOnly {
                        SessionHintNotice(symbol: "eye", message: "View Only")
                            .padding(.top, 12)
                            .allowsHitTesting(false)
                    }
                    if model.liveMic.isActive, !showsLiveMicByStrip {
                        LiveMicPill(liveMic: model.liveMic, host: host)
                            .padding(.top, 12)
                            .transition(bannerTransition)
                    }
                    if model.isLive, let status = shownHostStatus, !model.isUnlockingAutomatically,
                       !model.promptLoupe.isActive, !model.promptLoupe.isSelectingManualArea {
                        HostStatusBanner(status: status, host: host, offer: model.unlockOffer,
                                         typingState: model.screenSharingTyping, onUnlock: { model.typePassword() },
                                         onEscape: model.canSendEscapeToHiddenWindow ? { model.sendEscapeToHiddenWindow() } : nil,
                                         onFocusPrompt: (model.promptLoupe.hasActivePrompt && status.isSecureInputActive && !status.isScreenLocked && externalScreen == nil) ? { model.focusActivePrompt() } : nil)
                            .padding(.top, 12)
                            .padding(.horizontal, 12)
                            .transition(bannerTransition)
                    }
                    #if os(iOS)
                    if model.isLive, model.promptLoupe.isSelectingManualArea {
                        ManualFocusBanner(onCancel: { model.cancelManualFocus() })
                            .padding(.top, 12)
                            .transition(bannerTransition)
                    } else if model.isLive, model.promptLoupe.hasActivePrompt,
                              !model.promptLoupe.isActive, shownHostStatus == nil {
                        PromptFocusPill(totalCount: model.promptLoupe.totalCount, onFocus: { model.focusActivePrompt() })
                            .padding(.top, 12)
                            .transition(bannerTransition)
                    }
                    #endif
                    if model.agents.isBannerShown && model.isConnected && !showsAgentBannerOnDeck {
                        AgentBanner(agents: model.agents, host: host)
                            .padding(.top, 8)
                            .padding(.horizontal, 16)
                            .transition(bannerTransition)
                            #if os(iOS)
                            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { agentBannerBottom = $0 }
                            .onDisappear { agentBannerBottom = nil }
                            #endif
                    }
                    // The status banner shows the typing itself when it's up. A lock the session is
                    // unlocking by itself gets only this, from before Face ID until the Mac answers;
                    // before the picture, the connecting card's Unlock step says it instead.
                    if !model.isLive {
                        EmptyView()
                    } else if model.isUnlockingAutomatically {
                        ScreenSharingTypingBadge(state: model.screenSharingTyping ?? .typing, isUnlocking: true)
                            .padding(.top, 12)
                            .transition(bannerTransition)
                    } else if let screenSharingTyping = model.screenSharingTyping, shownHostStatus == nil {
                        ScreenSharingTypingBadge(state: screenSharingTyping)
                            .padding(.top, 8)
                            .transition(bannerTransition)
                    }
                    if let appModeNotice = model.appModeNotice.value {
                        MacAudioNotice(message: appModeNotice, symbol: "app.dashed")
                            .padding(.top, 8)
                            .transition(bannerTransition)
                    }
                    if let macAudioNotice = model.macAudioNotice.value {
                        MacAudioNotice(message: macAudioNotice)
                            .padding(.top, 8)
                            .transition(bannerTransition)
                    }
                    if let clipboardNotice = model.clipboardNotice.value {
                        MacAudioNotice(message: clipboardNotice, symbol: "doc.on.clipboard")
                            .padding(.top, 8)
                            .transition(bannerTransition)
                    }
                    #if os(iOS)
                    if let note = model.pastePermissionNote.value {
                        PastePermissionNote(note: note, host: host, onPaste: { model.acceptSystemPaste($0, for: note) }) {
                            model.pastePermissionNote.clear()
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                        .padding(.top, 8)
                        .padding(.horizontal, 16)
                        .transition(bannerTransition)
                    }
                    #endif
                    if model.isDropTargeted && model.canSendFiles {
                        DropToSendHint(macName: device.name)
                            .padding(.top, 12)
                            .transition(noticeTransition)
                    }
                    if let receivedNotice = model.receivedNotice.value {
                        ReceivedFileNotice(transfer: receivedNotice)
                            .padding(.top, 8)
                            .padding(.horizontal, 16)
                            .transition(noticeTransition)
                    }
                    if capsuleOnTop {
                        transferCapsule
                            .padding(.top, 12)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { topBannerWidth = $0 }
                .padding(.top, topBannerClearance)
                .padding(bannerSideInset(atTop: true))
                .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0), value: topBannerClearance)
                Spacer()
                if !capsuleOnTop {
                    transferCapsule
                        .padding(.bottom, 16)
                        .padding(bannerSideInset(atTop: false))
                }
            }
            .padding(.bottom, belowPicture)
            #if os(visionOS)
            // The control strip is an ornament under the window; the dictation panel floats over
            // the bottom of the Mac, just above it.
            if model.isConnected {
                dictationPanel
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(24)
                    .animation(dictationAnimation, value: model.dictation.isActive)
            }
            #else
            #if os(iOS)
            if model.isLive, model.isAppMode,
               let state = model.appFocusSnapshot?.state,
               state == .noWindow || state == .notInstalled {
                AppModeStatusCard(
                    appName: model.activeAppDisplayName ?? "App",
                    deviceName: device.name,
                    state: state,
                    onReopen: { model.reopenActiveApp() },
                    onFullDesktop: { model.exitAppMode() }
                )
                .padding(24)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
            }
            if model.isLive, model.promptLoupe.isActive, !model.isSelectingText, externalScreen == nil {
                PromptLoupeBar(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, max(16, tabletop != nil ? 12 : screenInsets.bottom) + belowPicture)
                    .padding(.horizontal, 16)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
            if model.apps.isRailOpen { appsRailDismissLayer }
            if showsFloatingSessionPanel { sessionPanelDismissLayer }
            if model.isLive, !model.isChoosingWindow, let tabletop, !model.isInputOnly {
                tabletopDeck(tabletop)
            }
            #endif
            // Only once the picture is live: before that the connecting card is the whole screen,
            // with its own Cancel, and the strip at the top had sat over it.
            if showsFloatingControls {
                floatingControls
            }
            #endif
            #if !os(macOS)
            // Over everything of the session's but the strip, which gives way to its Done.
            if model.isSelectingText {
                SelectTextScreen(model: model, pictureArea: selectTextPictureArea,
                                 doneAlignment: selectTextDoneAlignment, doneInsets: selectTextDoneInsets)
                    .transition(.opacity)
            }
            #endif
            #if os(iOS)
            floatingViewportMinimap
            if railPresented {
                let covered = isStripVertical && showsFloatingSessionPanel
                appsRail.opacity(covered ? 0 : 1).allowsHitTesting(!covered).accessibilityHidden(covered)
            }
            floatingSessionPanel
            #endif

            #if !os(iOS) // on iPhone and iPad the session panel holds the connection's figures
            if model.isShowingConnection && model.isConnected && !model.isInputOnly {
                LiveConnectionCard(model: model, onClose: { model.isShowingConnection = false })
                    .padding(connectionInsets)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: connectionAlignment)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: connectionAnchor)))
            }
            #endif
        }
        #if os(iOS)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.38, bounce: 0.12), value: showsFloatingSessionPanel)
        #else
        // The Connection card's own coming and going. On iPhone and iPad the details fold inside
        // the session panel, which animates them itself: this over the whole screen moved the
        // panel's placement as well, and its contents flew up as the details closed.
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.35, bounce: 0.1), value: model.isShowingConnection)
        #endif
        .animation(.smooth(duration: 0.35), value: model.isLive)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.25), value: model.isSelectingText)
        .modifier(SessionOverlayAnimations(model: model, reduceMotion: reduceMotion))
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.3), value: model.logInOffer.offer)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.3), value: ScreenSharingLogIn.shared.progress(for: device.id))
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.35), value: model.screenNote)
        #if os(visionOS)
        // Keep the window bar: it's how the session window is moved and closed.
        .ornament(visibility: model.isLive && !model.isSelectingText ? .visible : .hidden,
                  attachmentAnchor: .scene(.bottom), contentAlignment: .top) {
            controlStrip
                .padding(.top, 20)
        }
        .background {
            WindowAspectMatcher(displaySize: session.activeConfig.map {
                CGSize(width: $0.display.pointWidth, height: $0.display.pointHeight)
            }, fitsViewport: model.isFittingDisplay)
        }
        // The window is plain; glass backs it only while there's no picture to show.
        .glassBackgroundEffect(in: .rect(cornerRadius: VisionSessionPicture.cornerRadius, style: .continuous),
                               displayMode: model.isLive ? .never : .always)
        #elseif os(macOS)
        .background {
            WindowAspectMatcher(displaySize: session.activeConfig.map {
                CGSize(width: $0.display.pointWidth, height: $0.display.pointHeight)
            }, fitsViewport: model.isFittingDisplay, shape: windowShape,
               isAppWindow: model.isWindowSession, showsRemoteChrome: showsRemoteChrome,
               onWindowResize: session.mayResizeWindow && !model.isViewOnly && !AppLock.shared.isLocked ? { size in
                   session.resizeWindow(to: Viewport(widthPoints: size.width, heightPoints: size.height, scale: displayScale))
               } : nil)
        }
        .ignoresSafeArea(.container, edges: showsRemoteChrome ? .top : [])
        .modifier(WindowSessionControls(model: model, visible: showsRemoteChrome, fullScreen: windowShape.isFullScreen))
        .navigationTitle(macTitle)
        .onChange(of: AppLock.shared.isLocked ? nil : session.windowIcon, initial: true) { _, icon in
            if model.isWindowSession { MacWindowLaunch.setIcon(icon) }
        }
        .navigationSubtitle(AppLock.shared.isLocked ? "" : windowSubtitle)
        .toolbar { macToolbar }
        // Hide the toolbar in full screen until hovered so the picture fills a 16:10 MacBook
        // display edge to edge instead of leaving a permanent top bar that also squeezes the
        // viewport toward 16:9.
        .windowToolbarFullScreenVisibility(.onHover)
        .focusedSceneValue(\.screenSession, model)
        .focusedSceneValue(\.sessionWindowShape, windowShape)
        .animation(.smooth(duration: 0.3), value: model.viewsThisMac && model.isConnected)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.3), value: model.showsFullScreenExit)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.3), value: model.fullScreenNotice.value)
        // The Mac client isn't suspended in the background (its windows stay on screen); it lets
        // go when the Mac sleeps and picks up again when it wakes.
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            model.suspend()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            model.resume()
        }
        #else
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        #endif
        #if os(iOS)
        .modifier(SessionOnExternalDisplay(model: model, isExternal: externalScreen != nil))
        #endif
    }

    var body: some View {
        sessionContent
        // A fold, rotation, display scale change, or resize: the model asks the host once it has settled.
        .onChange(of: measuredViewport) { _, viewport in
            if let viewport { model.viewportChanged(viewport) }
        }
        #if os(iOS)
        .onChange(of: effectivePanelNativeScale) { _, scale in
            model.panelNativeScaleChanged(scale)
        }
        #endif
        .onChange(of: model.appModeAutoCollapseRequest) { _, _ in
            guard model.isAppModeActive else { return }
            withAnimation(collapseAnimation()) {
                collapse.setAppMode(true)
            }
        }
        .onChange(of: model.isAppModeActive) { _, active in
            guard !active else { return }
            withAnimation(collapseAnimation()) {
                collapse.setAppMode(false)
            }
        }
        .onChange(of: model.liveMic.state) { _, state in
            if state == .live { autoCollapse() }
        }
        .onChange(of: toolbarDock) { _, value in UserDefaults.standard.set(value.rawValue, forKey: "vantage.toolbarDock") }
        .onChange(of: savedOrientation) { _, value in UserDefaults.standard.set(value?.rawValue, forKey: StripOrientation.defaultsKey) }
        .onChange(of: voiceOverEnabled, initial: true) { _, on in model.usesVoiceOver = on }
        .onChange(of: model.isEnded) { _, ended in
            if ended {
                dismiss()
                #if os(iOS)
                closeSessionCover()
                #endif
            }
        }
        .modifier(KeyboardAndRailFollowing(model: model, showKeyboard: showKeyboard, wantsKeyboard: $wantsKeyboard,
                                           railPresented: $railPresented))
        .onChange(of: scenePhase) { _, phase in
            #if os(iOS)
            if phase == .background {
                wantsKeyboard = false
                // Kept for a moment (Settings → Connection → Stay Connected After Leaving).
                model.leave(beginBackgroundTime: BackgroundTime.begin)
                return
            }
            #elseif os(visionOS)
            if phase == .background {
                wantsKeyboard = false
                model.suspend()
                return
            }
            #endif
            if phase == .active { model.resume() }
        }
        .overlay(alignment: .top) { hiddenKeyboardField }
        #if DEBUG
        .overlay(alignment: .bottomTrailing) { macAudioStatsProbe }
        #endif
        #if DEBUG && os(macOS)
        .overlay(alignment: .bottomLeading) { keyProbeElement }
        #endif
        .modifier(SessionHaptics(state: session.state, pairingError: session.pairingError, dock: toolbarDock,
                                 dictationPhase: model.dictation.phase, screenSharingTyping: model.screenSharingTyping,
                                 screenSharingError: model.screenSharingError))
        .animation(.smooth(duration: 0.3), value: model.screenSharingTyping)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .snappy(duration: 0.4), value: model.agents.isBannerShown)
        .animation(.smooth(duration: 0.3), value: model.macAudioNotice.value)
        .animation(.smooth(duration: 0.3), value: model.clipboardNotice.value)
        .animation(.smooth(duration: 0.3), value: model.pastePermissionNote.value)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.35, bounce: 0.1), value: model.clipboardOffer.value)
        // Hints and notices: in quickly with ease-out, out a little faster.
        .animation(.easeOut(duration: model.isDropTargeted ? 0.2 : 0.15), value: model.isDropTargeted && model.canSendFiles)
        .animation(.easeOut(duration: model.receivedNotice.value == nil ? 0.18 : 0.25), value: model.receivedNotice.value?.id)
        .onDrop(of: [.item], delegate: FileDropDelegate(isEnabled: model.canSendFiles && !AppLock.shared.isLocked, isTargeted: $model.isDropTargeted,
                                                        files: { session.files }))
        .fileImporter(isPresented: $model.isPickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { session.files.send(urls, securityScoped: true) }
        }
        #if os(iOS)
        .photoTransferPicker(isPresented: $model.isPickingPhotos) { session.files }
        #endif
        .sheet(isPresented: $model.isShowingTransfers) {
            TransfersSheet(files: session.files, macName: device.name, host: host, canSend: model.canSendFiles)
                .appLockCurtain()
        }
        .sheet(isPresented: $model.isShowingDictationHistory) {
            SheetStack("Dictation History") {
                DictationHistoryView(canSend: model.isConnected && session.hostStatus?.isSecureInputActive != true,
                                     computer: device.name,
                                     onSend: { model.resendDictation($0) }, onCopy: Self.copyToClipboard)
            }
            #if os(macOS)
            .frame(minWidth: 460, idealWidth: 520, minHeight: 360, idealHeight: 480)
            #endif
            .appLockCurtain()
        }
        .alert("Files are still transferring. Disconnect anyway?", isPresented: $model.isConfirmingDisconnect) {
            Button("Disconnect", role: .destructive) { model.end() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Transfers pause until you connect again. Update Casement Host on \(device.name) to keep them going after you leave.")
        }
        #if os(iOS)
        // On iPhone and iPad the session asks about files opened in Casement, naming its
        // computer (on visionOS and the Mac the device list asks).
        .modifier(SharedFileConfirmation(destination: device.name, isActive: true, onSend: {}))
        #endif
        .sheet(item: $model.passwordPrompt) { prompt in
            PasswordPromptSheet(prompt: prompt, host: host, onCancel: { model.passwordPrompt = nil }) { password, accountName in
                prompt == .logIn
                    ? model.savePasswordAndLogIn(password: password, accountName: accountName)
                    : model.savePasswordAndType(password: password, accountName: accountName)
            }
            .appLockCurtain()
        }
        .logInHomeAddressQuestion(fromSession: true)
        .sheet(isPresented: $model.isEditingControls) {
            SheetStack("Customize Control Strip", subtitle: device.name) {
                MacControlStripEditor(deviceID: device.id)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { model.isEditingControls = false }
                        }
                    }
            }
            #if os(macOS)
            .frame(minWidth: 460, idealWidth: 520, minHeight: 520, idealHeight: 640)
            #endif
            .environment(store)
            .appLockCurtain()
        }
        .modifier(AdminShortcutConfirmation(model: model))
        .sheet(item: $model.shortcutEditor) { request in
            ShortcutEditorSheet(request: request)
                .appLockCurtain()
        }
        #if os(iOS)
        // An iPhone held upright: the session panel comes up as a short sheet that leaves the
        // picture above it live and usable; pulled up, it shows everything.
        .sheet(isPresented: Binding(get: { model.isShowingSessionPanel && sessionPanelUsesSheet && model.isConnected },
                                    set: { if !$0 && Self.windowUsesPanelSheet { model.isShowingSessionPanel = false } })) {
            sessionPanel(floats: false)
                .preferredColorScheme(isOnDeck ? .dark : nil)
                .presentationDetents([sessionSheetDetent, .large])
                .presentationBackgroundInteraction(.enabled(upThrough: sessionSheetDetent))
                .presentationContentInteraction(.scrolls)
                .presentationDragIndicator(.visible)
        }
        #endif
        .alert("Couldn't Type the Password", isPresented: screenSharingErrorPresented) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.screenSharingError ?? "")
        }
        .task(id: screenSize != nil) {
            if let viewport = measuredViewport { model.start(viewport: viewport, panelNativeScale: effectivePanelNativeScale) }
        }
        .onDisappear {
            #if os(iOS)
            VisibleSessionCover.clearAppModeHandler(owner: ObjectIdentifier(model))
            #endif
            model.stop()
        }
    }

    /// The screen's size and safe area, read from a view that always takes exactly the space it's
    /// offered. The stack around it grows with anything wider than the screen inside it: the
    /// connecting card's backdrop once did, and the session then asked the computer for that width
    /// (a second request once it went) and laid the picture and its touches out for it, so the
    /// first touch of a new install's first session clicked well outside the picture. The picture
    /// fills the whole screen, under the safe area, so the viewport the host fits to is that size
    /// too (an iPhone Duo's side bar and camera make the insets uneven).
    private var screenSharingErrorPresented: Binding<Bool> {
        Binding(get: { model.screenSharingError != nil }, set: { if !$0 { model.screenSharingError = nil } })
    }

    private var screenGeometry: some View {
        Color.clear
            .onGeometryChange(for: EdgeInsets.self) { proxy in
                #if os(iOS)
                proxy.safeAreaInsets
                #else
                EdgeInsets()
                #endif
            } action: { screenInsets = $0 }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                if width > 0 { safeAreaWidth = width }
            }
            .onGeometryChange(for: CGSize.self) { proxy in
                #if os(iOS)
                let insets = proxy.safeAreaInsets
                return CGSize(width: proxy.size.width + insets.leading + insets.trailing,
                              height: proxy.size.height + insets.top + insets.bottom)
                #else
                return proxy.size
                #endif
            } action: { size in
                guard size.width > 0, size.height > 0 else { return }
                screenSize = size
            }
            #if os(iOS)
            .background { InterfaceOrientationReader { interfaceOrientation = $0 } }
            .background { PanelNativeScaleReader { panelNativeScale = $0 } }
            #endif
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    // MARK: Control strip

    private var controlStrip: some View {
        controlStrip(entries: model.stripEntries)
    }

    private var toolbarCollapsedBinding: Binding<Bool> {
        Binding(get: { toolbarCollapsed }, set: { value in
            collapse.choose(value)
            UserDefaults.standard.set(value, forKey: "vantage.toolbarCollapsed")
        })
    }

    private func controlStrip(entries: [StripEntry], showsCollapseButton: Bool = true) -> ControlStrip {
        ControlStrip(
            isCollapsed: toolbarCollapsedBinding,
            dock: $toolbarDock,
            stickyModifiers: $model.stickyModifiers,
            touchMode: $model.touchMode,
            onKey: { keyCode, modifiers in model.tapChord(keyCode: keyCode, modifiers: modifiers) },
            onShortcut: { model.sendShortcut($0) },
            onShowKeyboard: { wantsKeyboard.toggle() },
            onClipboard: { model.performClipboardCommand($0) },
            clipboardUnavailable: { model.clipboardUnavailableReason($0) },
            onSendPassword: { model.typePassword() },
            onHostCommand: { model.sendHostCommand($0) },
            onDisconnect: { model.disconnect() },
            isDictating: model.dictation.isListening,
            onDictation: { model.dictationPressed($0, source: .toolbar) },
            onShowDictationHistory: savesDictationHistory ? { model.showDictationHistory() } : nil,
            tapGuard: stripTapGuard,
            entries: entries,
            shortcuts: model.shortcutLibrary.shortcuts,
            appKeys: model.appKeysAction,
            onCustomize: { model.isEditingControls = true },
            macAudio: model.macAudioToggle,
            curtain: model.curtainToggle,
            fitDisplay: model.fitDisplayToggle,
            quality: model.qualityChoice,
            isShowingConnection: model.isShowingConnection,
            onToggleConnection: model.isInputOnly ? nil : { model.isShowingConnection.toggle() },
            files: model.sendFileAction,
            apps: appsAction,
            onOpenSiri: { model.openSiri() },
            onShowSessionPanel: sessionPanelOpener,
            isShowingSessionPanel: model.isShowingSessionPanel,
            onSelectText: selectTextAction,
            host: model.hostPlatform,
            isWindowSession: model.isWindowSession,
            showsCollapseButton: showsCollapseButton,
            isLiveMicActive: model.liveMic.isActive,
            onAutoCollapse: collapseAfterAction
        )
    }

    // MARK: Select Text

    /// The strip's item, visionOS's menu row and ⌃⌥⌘S; nil where there's no picture here to read
    /// or no Live Text (and on the Mac, where the person has their own Mac's tools).
    private var selectTextAction: (() -> Void)? {
        #if os(macOS)
        nil
        #else
        model.offersSelectText ? { model.toggleSelectText() } : nil
        #endif
    }

    /// Where the live picture was fitted, for the frozen one to open exactly over it.
    private var selectTextPictureArea: CGRect? {
        #if os(iOS)
        return pictureLayout.area ?? tabletop?.picture
        #else
        return nil
        #endif
    }

    /// Done takes the strip's place: its corner, or under the window on Vision Pro.
    private var selectTextDoneAlignment: Alignment {
        #if os(visionOS)
        .bottom
        #else
        toolbarAlignment
        #endif
    }

    private var selectTextDoneInsets: EdgeInsets {
        #if os(visionOS)
        EdgeInsets(top: 24, leading: 24, bottom: 24, trailing: 24)
        #else
        toolbarInsets
        #endif
    }

    /// iPhone and iPad open the session panel; the Mac and visionOS keep the system menu.
    private var sessionPanelOpener: (() -> Void)? {
        #if os(iOS)
        { model.isShowingSessionPanel.toggle() }
        #else
        nil
        #endif
    }

    private var appsAction: AppsAction {
        var action = model.appsAction
        action.onStackFrame = { frame in if appsStackFrame != frame { appsStackFrame = frame } }
        return action
    }

    #if !os(visionOS)
    /// The strip in its corner, draggable between corners, with the dictation panel and the other
    /// cards on its inner side (above or below a horizontal strip, beside a vertical one) so it
    /// stays in the corner the user chose and keeps the middle of the computer's screen visible.
    private var floatingControls: some View {
        GeometryReader { geometry in
            let showsStrip = !model.areControlsHidden && !stripStepsAsideForKeyboard
            let orientation = stripOrientation(in: geometry.size)
            // One layout for both orientations and every corner, so turning the phone or running
            // out of room never rebuilds the dictation panel under someone editing in it.
            StripAndCardsLayout(dock: toolbarDock, isBeside: orientation == .vertical,
                                gap: hasStripCards(orientation) ? SessionChromeLayout.cardGap : 0) {
                stripCards(orientation)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.toolbarSpace)) } action: { stripCardsFrame = $0 }
                if showsStrip {
                    dockedStrip(in: geometry.size, orientation: orientation)
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.toolbarSpace)) } action: { frame in
                if toolbarOffset == .zero { topControlsFrame = frame }
            }
            .animation(dictationAnimation, value: model.dictation.isActive)
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.1), value: showsFloatingAppKeys)
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0), value: stripStepsAsideForKeyboard)
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.1), value: showsLiveMicByStrip)
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.1), value: orientation)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: toolbarAlignment)
            .padding(toolbarInsets)
            // A drag the system cancels (a notification, a system gesture) never ends, so
            // settle from wherever the strip was left.
            .onChange(of: isDraggingToolbar) { _, dragging in
                if !dragging && toolbarOffset != .zero {
                    settleToolbar(translation: toolbarOffset, predicted: toolbarOffset, in: geometry.size)
                }
            }
        }
        #if os(iOS)
        // Ignore horizontal container safe areas so `toolbarInsets` can apply `CameraSide.insets`
        // directly (keeping the full Dynamic Island inset on the camera side while hugging the
        // open side at `CameraSide.openSideMargin`), while preserving vertical and keyboard safe areas.
        .ignoresSafeArea(.container, edges: .horizontal)
        #endif
        .coordinateSpace(.named(Self.toolbarSpace))
        .onGeometryChange(for: CGSize.self) { $0.size } action: { controlsSize = $0 }
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }

    /// The strip's cards, stacked away from its corner: App Keys nearest, then Live Mic, the
    /// dictation panel and the clipboard offer. Only visible ones contribute spacing; the
    /// dictation wrapper stays mounted.
    private func stripCards(_ orientation: StripOrientation) -> some View {
        let gap = SessionChromeLayout.cardGap
        let liveMic = showsLiveMicCard(orientation)
        // As with the portrait sheet, keep the draft out from behind the panel's glass.
        // Leave it mounted so closing the panel restores the same editor and selection.
        let covered = orientation == .vertical && model.isShowingSessionPanel
        let draft = dictationPanel.opacity(covered ? 0 : 1).allowsHitTesting(!covered).accessibilityHidden(covered)
        let away: Edge.Set = toolbarDock.isTop ? .top : .bottom
        let liveMicGap = liveMic && showsFloatingAppKeys ? gap : 0
        let panelGap = model.dictation.isActive && (liveMic || showsFloatingAppKeys) ? gap : 0
        let clipboardGap = showsClipboardOffer && (liveMic || showsFloatingAppKeys || model.dictation.isActive) ? gap : 0
        return VStack(alignment: toolbarAlignment.horizontal, spacing: 0) {
            if !toolbarDock.isTop {
                clipboardOffer.padding(away, clipboardGap)
                draft.padding(away, panelGap)
                if liveMic { liveMicByStrip.padding(away, liveMicGap) }
                appKeysRow
            } else {
                appKeysRow
                if liveMic { liveMicByStrip.padding(away, liveMicGap) }
                draft.padding(away, panelGap)
                clipboardOffer.padding(away, clipboardGap)
            }
        }
    }

    /// Live Mic is one of the cards, except by a collapsed horizontal strip, which has it in line.
    private func showsLiveMicCard(_ orientation: StripOrientation) -> Bool {
        showsLiveMicByStrip && (orientation == .vertical || !toolbarCollapsed)
    }

    private func hasStripCards(_ orientation: StripOrientation) -> Bool {
        showsLiveMicCard(orientation) || showsFloatingAppKeys || model.dictation.isActive || showsClipboardOffer
    }

    /// How the strip runs in this much room: as chosen, unless its cards wouldn't fit beside it.
    private func stripOrientation(in size: CGSize) -> StripOrientation {
        guard layoutChoice.wrappedValue == .vertical else { return .horizontal }
        guard hasStripCards(.vertical) else { return .vertical }
        let area = toolbarArea(in: size)
        guard area.height > 0 else { return .horizontal }
        return SessionChromeLayout.stripOrientation(
            chosen: .vertical, areaWidth: area.width,
            verticalStripWidth: strip(.vertical, height: area.height).verticalWidth,
            hasCards: true, isAccessibilitySize: dynamicTypeSize.isAccessibilitySize)
    }

    private func strip(_ orientation: StripOrientation, height: CGFloat) -> ControlStrip {
        var strip = controlStrip(entries: model.stripEntries)
        strip.orientation = orientation
        strip.availableHeight = height
        strip.layoutChoice = layoutChoice
        return strip
    }
    #endif

    /// The strip on screen now is vertical, for what's placed around it.
    private var isStripVertical: Bool {
        #if os(visionOS)
        false
        #else
        showsFloatingControls && !model.areControlsHidden && !stripStepsAsideForKeyboard
            && stripOrientation(in: controlsSize) == .vertical
        #endif
    }

    /// The layout in use, chosen or automatic; setting it saves the choice.
    private var layoutChoice: Binding<StripOrientation> {
        #if os(iOS)
        let isUprightPhone = isPhone && horizontalSizeClass == .compact && verticalSizeClass == .regular
        #else
        let isUprightPhone = false
        #endif
        return Binding(get: { savedOrientation ?? .automatic(isUprightPhone: isUprightPhone) },
                       set: { savedOrientation = $0 })
    }

    /// Live Mic's pill sits by the strip, in the corner the person chose: the top centre is where a
    /// Mac has its menu bar, and where the apps that listen hang their own panels. With no strip on
    /// screen it goes to the top, so a live microphone always shows.
    private var showsLiveMicByStrip: Bool {
        model.liveMic.isActive && showsFloatingControls && !model.areControlsHidden && !stripStepsAsideForKeyboard
    }

    #if !os(visionOS)
    @ViewBuilder private func dockedStrip(in size: CGSize, orientation: StripOrientation) -> some View {
        let showsInlineLiveMic = showsLiveMicByStrip && !showsLiveMicCard(orientation)
        let liveMicNeedsWide = model.liveMic.isMuted || model.liveMic.state != .live
        let prefersHorizontal = showsInlineLiveMic
            && !dynamicTypeSize.isAccessibilitySize
            && (host.isWindows || !model.liveMic.needsInputSelection)
            && toolbarArea(in: size).width >= (liveMicNeedsWide ? 560 : 420)
        let layout = prefersHorizontal
            ? AnyLayout(HStackLayout(alignment: .center, spacing: 12))
            : AnyLayout(VStackLayout(alignment: toolbarAlignment.horizontal, spacing: 12))
        let liveMicFirst = prefersHorizontal ? !toolbarDock.isLeading : !toolbarDock.isTop
        layout {
            if showsInlineLiveMic && liveMicFirst { liveMicByStrip }
            draggableStrip(in: size, orientation: orientation)
            if showsInlineLiveMic && !liveMicFirst { liveMicByStrip }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.toolbarSpace)) } action: { frame in
            if toolbarOffset == .zero { toolbarFrame = frame }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.1), value: prefersHorizontal)
    }

    private func draggableStrip(in size: CGSize, orientation: StripOrientation) -> some View {
        strip(orientation, height: toolbarArea(in: size).height)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                if toolbarOffset == .zero { stripScreenFrame = frame }
            }
            .offset(toolbarOffset)
            .simultaneousGesture(DragGesture(minimumDistance: 12, coordinateSpace: .named(Self.toolbarSpace))
                .updating($isDraggingToolbar) { _, dragging, _ in dragging = true }
                .onChanged { value in
                    stripTapGuard.dragMoved()
                    toolbarOffset = ToolbarPlacement(area: toolbarArea(in: size), frame: toolbarFrame)
                        .constrained(value.translation)
                }
                .onEnded { value in
                    settleToolbar(translation: value.translation,
                                  predicted: value.predictedEndTranslation, in: size)
                })
    }

    @ViewBuilder private var liveMicByStrip: some View {
        if showsLiveMicByStrip {
            LiveMicPill(liveMic: model.liveMic, host: host, isCompact: true)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { liveMicScreenFrame = $0 }
                .offset(toolbarOffset)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9, anchor: toolbarDock.anchor)))
        }
    }
    #endif

    nonisolated private static let toolbarSpace = "toolbarArea"
    #if os(macOS)
    private static let toolbarInsets = EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
    #else
    /// Default iPad/fallback insets; `toolbarInsets` computes the live per-orientation values.
    private static let toolbarInsets = EdgeInsets(top: 44, leading: 12, bottom: 12, trailing: 12)
    #endif

    /// Margins for the floating control strip: on iOS, horizontal margins are measured from the
    /// physical screen edges (because `floatingControls` ignores horizontal container safe areas),
    /// keeping the Dynamic Island inset only on the camera side (`phoneLandscapeInsets`) and
    /// hugging the open side tightly; iPhone uses 12 pt at the top in both orientations while iPad
    /// keeps 44 pt to stay below iPadOS window-management gestures.
    private var toolbarInsets: EdgeInsets {
        #if os(iOS)
        let horizontal = controlInsets(atTop: toolbarDock.isTop)
        let margins = SessionChromeLayout.toolbarMargins(isPhone: isPhone,
                                                         safeLeading: horizontal.leading,
                                                         safeTrailing: horizontal.trailing)
        return EdgeInsets(top: margins.top, leading: margins.leading, bottom: margins.bottom, trailing: margins.trailing)
        #else
        return Self.toolbarInsets
        #endif
    }

    private func toolbarArea(in size: CGSize) -> CGRect {
        #if os(iOS)
        let left = layoutDirection == .leftToRight ? toolbarInsets.leading : toolbarInsets.trailing
        let right = layoutDirection == .leftToRight ? toolbarInsets.trailing : toolbarInsets.leading
        #else
        let left = toolbarInsets.leading
        let right = toolbarInsets.trailing
        #endif
        return CGRect(x: left, y: toolbarInsets.top,
                      width: size.width - left - right,
                      height: size.height - toolbarInsets.top - toolbarInsets.bottom)
    }

    #if !os(visionOS)
    /// Picks the corner from where the throw would carry the strip, then glides there in one
    /// spring that starts from wherever the finger left it.
    private func settleToolbar(translation: CGSize, predicted: CGSize, in size: CGSize) {
        stripTapGuard.dragEnded()
        let placement = ToolbarPlacement(area: toolbarArea(in: size), frame: toolbarFrame)
        let corner = placement.corner(translation: translation, predicted: predicted,
                                      from: stripOrientation(in: size) == .vertical ? toolbarDock : nil)
        withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.45, bounce: 0.12)) {
            toolbarDock = corner
            toolbarOffset = .zero
        }
    }
    #endif

    /// Whether `floatingControls` (the strip and any dictation panel, App Keys or clipboard offer
    /// stacked beside it) is rendered on screen.
    private var showsFloatingControls: Bool {
        #if os(visionOS)
        false
        #else
        model.isLive && tabletop == nil && !model.isInputOnly && externalScreen == nil
            && (!model.areControlsHidden || model.dictation.isActive)
            && !showsSessionSheet && !model.isSelectingText
            && !model.promptLoupe.isActive && !model.promptLoupe.isSelectingManualArea
        #endif
    }

    /// Whether the top-docked controls stack currently has visible content that top banners must clear.
    private var hasVisibleTopControls: Bool {
        showsFloatingControls && ((!model.areControlsHidden && !stripStepsAsideForKeyboard)
            || model.dictation.isActive || showsFloatingAppKeys || model.clipboardOffer.value != nil)
    }

    /// Extra top padding for centered top banners when a visible top-docked control strip (or
    /// App Keys / dictation / clipboard offer stacked under it) would horizontally overlap them.
    /// Beside a vertical strip only its cards count: the banners step sideways for the strip itself
    /// (`bannerSideInset`).
    private var topBannerClearance: CGFloat {
        SessionChromeLayout.topBannerClearance(
            safeWidth: safeAreaWidth,
            bannerWidth: topBannerWidth,
            stripFrame: hasVisibleTopControls ? inSafeArea(isStripVertical ? stripCardsFrame : topControlsFrame) : nil,
            dockIsTop: toolbarDock.isTop
        )
    }

    /// Room for the banners at the top (or the capsule at the bottom) to leave beside a vertical
    /// strip that reaches them.
    private func bannerSideInset(atTop: Bool) -> EdgeInsets {
        guard isStripVertical else { return EdgeInsets() }
        let reaches = atTop ? toolbarFrame.minY < 200 : toolbarFrame.maxY > controlsSize.height - 100
        let inset = SessionChromeLayout.bannerSideInset(safeWidth: safeAreaWidth, stripFrame: reaches ? inSafeArea(toolbarFrame) : nil,
                                                        dockIsLeading: toolbarDock.isLeading)
        return EdgeInsets(top: 0, leading: toolbarDock.isLeading ? inset : 0, bottom: 0, trailing: toolbarDock.isLeading ? 0 : inset)
    }

    /// `floatingControls` ignores horizontal container safe areas, while the banners stay inside
    /// them; shifts a frame from the first into the second.
    private func inSafeArea(_ frame: CGRect) -> CGRect {
        #if os(iOS)
        frame.offsetBy(dx: -(layoutDirection == .leftToRight ? screenInsets.leading : screenInsets.trailing), dy: 0)
        #else
        frame
        #endif
    }

    private var toolbarAlignment: Alignment {
        switch toolbarDock {
        case .topLeft: .topLeading
        case .topRight: .topTrailing
        case .bottomLeft: .bottomLeading
        case .bottomRight: .bottomTrailing
        }
    }

    // MARK: Picture, app keys and the keyboard

    #if os(iOS)
    private var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    /// Where an iPhone's picture goes, held upright or sideways; nil elsewhere (the picture then
    /// fills the screen).
    private var phonePictureArea: CGRect? { uprightPictureArea ?? landscapePictureArea }

    /// An iPhone held upright: the picture gets the screen between the camera and the home
    /// indicator, and the strip floats over its corner as it does sideways. The area never depends
    /// on the keyboard or the strip, so the computer isn't asked to refit as the keyboard comes
    /// and goes or the strip changes corner.
    private var uprightPictureArea: CGRect? {
        guard isPhone, verticalSizeClass == .regular, horizontalSizeClass == .compact, tabletop == nil,
              externalScreen == nil, !model.isInputOnly, let screen = screenSize else { return nil }
        let homeIndicator = min(screenInsets.bottom, 34)
        let top = screenInsets.top
        let height = screen.height - top - homeIndicator
        guard height > 100 else { return nil }
        return CGRect(x: 0, y: top, width: screen.width, height: height)
    }

    /// The live window orientation while rotating to landscape, in case SwiftUI's compact height
    /// arrives one turn before `InterfaceOrientationReader`'s async KVO update (which would
    /// otherwise emit a narrower intermediate `measuredViewport` and waste a virtual display rebuild).
    private var effectiveInterfaceOrientation: UIInterfaceOrientation {
        if interfaceOrientation.isLandscape || verticalSizeClass != .compact { return interfaceOrientation }
        if let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) {
            let live = scene.effectiveGeometry.interfaceOrientation
            if live.isLandscape { return live }
        }
        return interfaceOrientation
    }

    /// An iPhone held sideways: the picture stops at the Dynamic Island on the camera's side and
    /// keeps every corner inside the screen's rounded ones (`CameraSide.pictureInsets`). A half
    /// turn moves it across without changing its size, so the computer isn't asked to refit.
    private var landscapePictureArea: CGRect? {
        guard isPhone, verticalSizeClass == .compact, tabletop == nil, externalScreen == nil, !model.isInputOnly,
              let screen = screenSize else { return nil }
        let insets = CameraSide.pictureInsets(screenInsets, camera: CameraSide(effectiveInterfaceOrientation, layoutDirection: layoutDirection))
        let left = layoutDirection == .leftToRight ? insets.leading : insets.trailing
        let width = screen.width - insets.leading - insets.trailing
        let height = screen.height - insets.top - insets.bottom
        guard width > 100, height > 100 else { return nil }
        return CGRect(x: left, y: insets.top, width: width, height: height)
    }

    /// Where the picture goes, and what the keyboard (and, upright, the strip above it) leaves in
    /// sight: the picture slides up to keep the pointer there if it can't all fit (`PicturePan`).
    /// On an iPhone it sits in the middle of its area, the way a video does, so the empty space (a
    /// computer's wide screen on a tall phone) is shared above and below rather than all piled
    /// under it; with the keyboard up it moves to the top of its area, under the camera when
    /// upright, where the keyboard and the row above it leave the most of it in sight (the strip
    /// steps aside meanwhile), and the same while the session panel's sheet is up.
    private var pictureLayout: PictureLayout {
        var layout = PictureLayout()
        if let lifted = liftedTabletop {
            layout.area = lifted.picture
            return layout
        }
        if var area = phonePictureArea {
            // The keyboard, the panel's sheet or the dictation panel covers the lower half: up
            // to the top of the area.
            let lowerHalfCovered = showKeyboard || showsSessionSheet || model.dictation.isActive
            layout.alignsTop = lowerHalfCovered
            // An agent's banner and approval card at the top: the picture moves (and shrinks if
            // it must) to just under them, so what the agent asks to touch stays in sight. Only
            // the drawing moves; the computer isn't asked to refit.
            if let bannerBottom = agentBannerBottom, model.agents.isBannerShown, bannerBottom + 8 > area.minY {
                let top = min(bannerBottom + 8, area.maxY - 120)
                area = CGRect(x: area.minX, y: top, width: area.width, height: area.maxY - top)
                layout.alignsTop = true
            }
            layout.area = area
        }
        if showKeyboard, let screen = screenSize, screenInsets.bottom > 60 {
            let top = layout.area?.minY ?? 0
            var bottom = screen.height - screenInsets.bottom
            if !toolbarDock.isTop, !model.areControlsHidden, !stripStepsAsideForKeyboard, !isStripVertical, let strip = stripScreenFrame {
                bottom = min(bottom, strip.minY - 8)
            }
            layout.visible = CGRect(x: 0, y: top, width: screen.width, height: max(0, bottom - top))
        }
        return layout
    }

    /// Compact screens (any iPhone orientation, or narrow iPad Split View / Slide Over) have no
    /// room for a floating strip above the software keyboard: the strip steps aside and the row
    /// above the keyboard carries esc, the modifiers, the app keys, the minimap and Hide Keyboard,
    /// which brings the strip back.
    private var usesCompactKeyboardBar: Bool {
        isPhone || horizontalSizeClass == .compact || verticalSizeClass == .compact
    }

    private var stripStepsAsideForKeyboard: Bool {
        tabletop == nil && ((usesCompactKeyboardBar && showKeyboard) || editingLandscapeTranscript)
    }

    /// The local transcript editor owns the keyboard, leaving no room for the remote controls.
    private var editingLandscapeTranscript: Bool {
        verticalSizeClass == .compact && transcriptFocused && model.dictation.phase == .review
    }

    /// The App Keys row by the strip; on a compact screen with the keyboard up the keyboard's row has them.
    private var showsFloatingAppKeys: Bool {
        model.isShowingAppKeys && model.isConnected && !(usesCompactKeyboardBar && showKeyboard) && !editingLandscapeTranscript
    }

    @ViewBuilder private var appKeysRow: some View {
        if showsFloatingAppKeys {
            AppKeysRow(model: model)
                .frame(maxWidth: 560)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9, anchor: toolbarDock.anchor)))
        }
    }

    /// Full-width iPad: the viewport minimap floats on glass at the trailing edge just above the
    /// keyboard, while the keyboard hides part of the picture, and steps up above the strip when
    /// the strip sits there, so it never covers it. Steps aside while dictation is active so it
    /// never overlaps the dictation panel. It takes no focus, so the keyboard stays up.
    /// Compact screens have it in the key row instead.
    private var floatingViewportMinimap: some View {
        let frame = usesCompactKeyboardBar || !showKeyboard || !model.isConnected || model.dictation.isActive || model.input.viewport.visibleRange == nil
            ? nil : floatingMinimapFrame
        return GeometryReader { proxy in
            if let frame {
                let origin = proxy.frame(in: .global).origin
                ViewportMinimap(model: model, maxWidth: Self.floatingMinimapSize.width, maxHeight: Self.floatingMinimapSize.height)
                    .padding(Self.floatingMinimapPadding)
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 14))
                    .frame(width: frame.width, height: frame.height, alignment: .bottomTrailing)
                    .offset(x: frame.minX - origin.x, y: frame.minY - origin.y)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.25), value: frame != nil)
    }

    private static let floatingMinimapSize = CGSize(width: 64, height: 48)
    private static let floatingMinimapPadding: CGFloat = 6

    /// The area the floating minimap sits in the bottom-trailing corner of (screen points): what's
    /// in sight, down to the keyboard's top unless the strip is in that corner.
    private var floatingMinimapFrame: CGRect? {
        guard let visible = pictureLayout.visible, let screen = screenSize else { return nil }
        var trailing = visible.maxX - max(16, screenInsets.trailing)
        // A vertical strip on that side has it alongside rather than above.
        if isStripVertical, !model.areControlsHidden, !toolbarDock.isLeading, let strip = stripScreenFrame {
            trailing = min(trailing, strip.minX - 12)
        }
        var bottom = screen.height - screenInsets.bottom - 12
        let size = ViewportMinimap.size(aspectRatio: model.input.viewport.aspectRatio, maxWidth: Self.floatingMinimapSize.width,
                                        maxHeight: Self.floatingMinimapSize.height)
        let pill = CGRect(x: trailing - size.width - 2 * Self.floatingMinimapPadding, y: bottom - size.height - 2 * Self.floatingMinimapPadding,
                          width: size.width + 2 * Self.floatingMinimapPadding, height: size.height + 2 * Self.floatingMinimapPadding)
        if !model.areControlsHidden, let strip = stripScreenFrame, strip.intersects(pill.insetBy(dx: -8, dy: -8)) {
            bottom = min(bottom, strip.minY - 12)
        }
        if let cards = verticalCards(relativeTo: .zero), cards.intersects(pill.insetBy(dx: -8, dy: -8)) {
            bottom = min(bottom, cards.minY - 12)
        } else if showsLiveMicByStrip, let liveMic = liveMicScreenFrame, liveMic.maxX > pill.minX - 8, liveMic.minY < bottom, liveMic.maxY > bottom - pill.height - 8 {
            bottom = min(bottom, liveMic.minY - 12)
        }
        return CGRect(x: visible.minX, y: visible.minY, width: max(0, trailing - visible.minX), height: max(0, bottom - visible.minY))
    }

    /// The row above a compact screen's software keyboard.
    private var keyboardRow: AnyView? {
        guard usesCompactKeyboardBar, model.isConnected else { return nil }
        return AnyView(AppKeysRow(model: model, style: .keyboard, onHideKeyboard: { wantsKeyboard = false }))
    }
    #else
    private var phonePictureArea: CGRect? { nil }
    private var stripStepsAsideForKeyboard: Bool { false }
    private var showsFloatingAppKeys: Bool { false }
    @ViewBuilder private var appKeysRow: some View { EmptyView() }
    private var keyboardRow: AnyView? { nil }
    #endif

    // MARK: Apps rail

    #if os(iOS)
    /// Convert the cards from toolbar space to the overlay's coordinates using the strip,
    /// which is measured in both spaces. A vertical strip has no inline Live Mic.
    private func verticalCards(relativeTo origin: CGPoint) -> CGRect? {
        guard isStripVertical, hasStripCards(.vertical), let strip = stripScreenFrame else { return nil }
        return stripCardsFrame.offsetBy(dx: strip.minX - toolbarFrame.minX - origin.x,
                                        dy: strip.minY - toolbarFrame.minY - origin.y)
    }

    /// The rail over the picture, where `AppsRailPlacement` puts it.
    private var appsRail: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            let placement = AppsRailPlacement.make(
                screen: proxy.size, insets: phoneLandscapeInsets,
                strip: stripScreenFrame.map { $0.offsetBy(dx: -origin.x, dy: -origin.y) },
                dockIsLeading: toolbarDock.isLeading, dockIsTop: toolbarDock.isTop, isStripVertical: isStripVertical,
                cards: verticalCards(relativeTo: origin), isPhoneLandscape: verticalSizeClass == .compact && tabletop == nil,
                pictureBottom: tabletop?.picture.maxY, count: model.apps.apps.count)
            let stack = appsStackFrame.map { CGPoint(x: $0.midX - origin.x - placement.frame.minX, y: $0.midY - origin.y - placement.frame.minY) }
            ZStack(alignment: .topLeading) {
                AppsRail(apps: model.apps, axis: placement.axis, markEdge: placement.markEdge(in: proxy.size), origin: stack, isOpen: model.apps.isRailOpen,
                         computerName: device.name,
                         onPick: { app in
                             Haptics.play(.bringForward)
                             model.bringForward(app)
                         },
                         onHide: { model.apps.hide($0) },
                         onQuit: { model.apps.quit($0) },
                         isPinned: { app in
                             guard let bundleID = app.bundleID else { return false }
                             return PinnedAppsStore.shared.isPinned(deviceID: device.id, bundleID: bundleID)
                         },
                         onPin: model.canPinApps ? { app in
                             guard let bundleID = app.bundleID else { return }
                             if model.pinApp(bundleID: bundleID, name: app.name, iconID: app.iconID) != nil {
                                 Haptics.play(.success)
                             }
                         } : nil,
                         onUnpin: model.canPinApps ? { app in
                             guard let bundleID = app.bundleID else { return }
                             model.unpinApp(bundleID: bundleID)
                         } : nil,
                         onDismiss: { model.apps.isRailOpen = false },
                         onClosed: { railPresented = false })
                    .frame(width: placement.frame.width, height: placement.frame.height)
                    .offset(x: placement.frame.minX, y: placement.frame.minY)
                    .animation(reduceMotion ? nil : .spring(duration: 0.4, bounce: 0.1), value: placement)
            }
        }
        // The whole screen; the measured insets (the keyboard's among them) say what to avoid.
        .ignoresSafeArea()
    }

    /// While the rail is open, a tap on the picture closes it rather than clicking the computer.
    /// It sits under the strip, which stays usable.
    private var appsRailDismissLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture { model.apps.isRailOpen = false }
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
    #endif

    #if os(iOS)
    // MARK: Session panel

    /// An iPhone held upright gets the panel as a short sheet; everything else glass by the strip.
    private var sessionPanelUsesSheet: Bool {
        horizontalSizeClass == .compact && verticalSizeClass == .regular && tabletop == nil
    }

    /// Keep Quality visible below the size shortcuts on an upright phone. The regular
    /// panel and Trackpad & Keyboard keep their shorter sheet.
    private var sessionSheetDetent: PresentationDetent {
        model.isDisplaySizeAvailable ? .height(564) : .fraction(0.56)
    }

    /// Whether the window is upright on an iPhone right now, from UIKit's live traits. The sheet's
    /// dismissal during a turn to sideways arrives before SwiftUI's size classes change, so the
    /// copy in the view still said "sheet" and closed the panel it should have kept as a column.
    private static var windowUsesPanelSheet: Bool {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow else { return true }
        let traits = window.traitCollection
        return traits.horizontalSizeClass == .compact && traits.verticalSizeClass == .regular
    }

    /// The panel's sheet on an upright iPhone covers the strip, whose icons showed through its
    /// glass as coloured blobs, so the strip steps out while the sheet is up.
    private var showsSessionSheet: Bool {
        model.isShowingSessionPanel && model.isConnected && sessionPanelUsesSheet
    }

    private var showsFloatingSessionPanel: Bool {
        model.isShowingSessionPanel && model.isConnected && !sessionPanelUsesSheet
    }

    private func sessionPanel(floats: Bool) -> some View {
        SessionPanel(model: model, floats: floats, dock: $toolbarDock, layoutChoice: layoutChoice, isKeyboardShown: wantsKeyboard,
                     isControlsCollapsed: toolbarCollapsed,
                     isOnDeck: isOnDeck,
                     openingDestination: $openingPanelDestination,
                     onToggleKeyboard: { wantsKeyboard.toggle() },
                     onToggleControlsCollapsed: {
                         withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0)) {
                             toolbarCollapsedBinding.wrappedValue.toggle()
                         }
                     })
    }

    /// The panel beside the strip (above it, or below a strip at the top; a full-height column on
    /// a phone held sideways), growing out of its own corner nearest the session button. The
    /// frame it sits in stays put and only the panel comes and goes: scaled as part of a
    /// full-screen layer round the button, the panel had opened 40–60 pt to the side and slid
    /// back into place.
    private var floatingSessionPanel: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            let strip = stripScreenFrame.map { $0.offsetBy(dx: -origin.x, dy: -origin.y) }
            let placement = SessionPanelPlacement.make(
                screen: proxy.size, insets: phoneLandscapeInsets, strip: model.areControlsHidden ? nil : strip,
                dockIsLeading: toolbarDock.isLeading, dockIsTop: toolbarDock.isTop, isStripVertical: isStripVertical,
                cards: showsLiveMicByStrip ? verticalCards(relativeTo: origin) : nil,
                isPhoneLandscape: verticalSizeClass == .compact, isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
                tabletopDeckTop: tabletop?.deck.minY)
            // Against the strip: down from a strip at the top (and from the top of a sideways
            // phone's column or tabletop's lower half), up from one at the bottom.
            let edge: Alignment = toolbarDock.isTop || verticalSizeClass == .compact || tabletop != nil ? .top : .bottom
            ZStack(alignment: edge) {
                if showsFloatingSessionPanel {
                    // The transition sits on the panel itself, so its corner is the panel's own.
                    sessionPanel(floats: true)
                        .environment(\.colorScheme, isOnDeck ? .dark : colorScheme)
                        .frame(width: placement.frame.width)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.92, anchor: placement.anchor)))
                }
            }
            .frame(width: placement.frame.width, height: placement.frame.height, alignment: edge)
            .offset(x: placement.frame.minX, y: placement.frame.minY)
        }
        .ignoresSafeArea()
    }

    /// The safe area the control strip, session panel and Apps rail keep to. On an iPhone held
    /// sideways the camera's side keeps its inset and the other side only clears the corner (`CameraSide`).
    private var phoneLandscapeInsets: EdgeInsets {
        guard isPhone, verticalSizeClass == .compact else { return screenInsets }
        return CameraSide.insets(screenInsets, camera: CameraSide(effectiveInterfaceOrientation, layoutDirection: layoutDirection))
    }

    /// Clear a corner camera only on its end of the display. Full-height panels
    /// still use the entire safe area, and regular phones keep their mirrored insets.
    private func controlInsets(atTop: Bool) -> EdgeInsets {
        let insets = phoneLandscapeInsets
        let cameraAtTop = !cameraAtBottom
        return isPhone && atTop != cameraAtTop ? CameraSide.panelInsets(insets) : insets
    }

    /// While the panel floats, a tap on the picture closes it rather than clicking the computer.
    /// It sits under the strip, which stays usable.
    private var sessionPanelDismissLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture { model.isShowingSessionPanel = false }
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }

    private var showsClipboardOffer: Bool {
        model.clipboardOffer.value != nil && !model.isShowingSessionPanel && !model.dictation.isActive
            && model.clipboardUnavailableReason(.pasteFromDevice) == nil
    }

    /// "Send Link to Mac", by the strip, when the app came back with something new copied.
    @ViewBuilder private var clipboardOffer: some View {
        if let kind = model.clipboardOffer.value, !model.isShowingSessionPanel, !model.dictation.isActive,
           model.clipboardUnavailableReason(.pasteFromDevice) == nil {
            ClipboardOfferPill(kind: kind, host: host,
                               onSend: {
                                   model.sendClipboard(onSent: { Haptics.play(.success) })
                               },
                               onPaste: {
                                   model.sendClipboard(paste: true)
                               })
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9, anchor: toolbarDock.anchor)))
        }
    }
    #else
    private var showsClipboardOffer: Bool { false }
    @ViewBuilder private var clipboardOffer: some View { EmptyView() }
    private var showsSessionSheet: Bool { false }
    #endif

    /// The corner across from the control strip, so the two never meet; the top right while the
    /// strip is hidden, on visionOS (where it's an ornament) and in tabletop (over the picture).
    private var connectionAlignment: Alignment {
        #if os(visionOS)
        return .topTrailing
        #else
        guard tabletop == nil, !model.areControlsHidden else { return .topTrailing }
        switch toolbarDock {
        case .topLeft: return .bottomTrailing
        case .topRight: return .bottomLeading
        case .bottomLeft: return .topTrailing
        case .bottomRight: return .topLeading
        }
        #endif
    }

    private var connectionAnchor: UnitPoint {
        switch connectionAlignment {
        case .topLeading: .topLeading
        case .bottomLeading: .bottomLeading
        case .bottomTrailing: .bottomTrailing
        default: .topTrailing
        }
    }

    private var connectionInsets: EdgeInsets {
        #if os(visionOS)
        EdgeInsets(top: 20, leading: 20, bottom: 20, trailing: 20)
        #else
        var insets = Self.toolbarInsets
        insets.bottom += belowPicture
        return insets
        #endif
    }

    // MARK: Files

    /// Files moving with the computer, shown by themselves (tap for Transfers).
    private var transferCapsule: some View {
        TransferCapsule(files: session.files, macName: device.name) { model.isShowingTransfers = true }
            .padding(.horizontal, 16)
    }

    /// The capsule sits on the edge away from the control strip, so they never meet.
    private var capsuleOnTop: Bool {
        #if os(visionOS)
        true // the strip is an ornament under the window
        #else
        !toolbarDock.isTop || model.areControlsHidden || tabletop != nil
        #endif
    }

    /// How far the bottom of the safe area sits below the picture: the deck's share in tabletop,
    /// so banners and notes stay on the half that stands up.
    private var belowPicture: CGFloat {
        guard let tabletop, let screenSize else { return 0 }
        return max(0, screenSize.height - screenInsets.bottom - tabletop.picture.maxY)
    }

    #if os(iOS)
    private var isOnDeck: Bool { tabletop != nil || model.isInputOnly || externalScreen != nil }
    private var isPortraitCompactDeck: Bool {
        horizontalSizeClass == .compact && verticalSizeClass == .regular
    }

    private static let deckKeyboardProvidedItems: Set<StripItem> = [
        .control, .option, .command, .shift, .escape, .tab,
    ]

    /// On Duo the system keyboard can take the entire lower panel. Its accessory
    /// sits above the fold, even when the keyboard safe area ends at the fold.
    /// Fit the picture locally beside Both's pad without changing the host viewport.
    private var liftedTabletop: TabletopLayout? {
        guard let tabletop, !model.isInputOnly, showKeyboard,
              tabletop.deck.height - screenInsets.bottom < 120 else { return nil }
        return tabletop.aboveKeyboard(bottomInset: screenInsets.bottom, accessoryHeight: KeyRowAccessory.height,
                                      besideTrackpad: tabletopMode == .both, direction: layoutDirection)
    }

    private func tabletopDeck(_ layout: TabletopLayout) -> some View {
        let lifted = liftedTabletop
        let deck = lifted?.deck ?? layout.deck
        // UIKit may still report the outgoing keyboard inset when Mac Keys first lays out.
        let bottom = showKeyboard ? screenInsets.bottom : min(screenInsets.bottom, 34)
        let height = lifted == nil ? max(0, deck.height - bottom) : deck.height
        return ZStack(alignment: .topLeading) {
            dictationPanel
                .frame(maxWidth: 520)
                .frame(width: layout.picture.width, height: layout.picture.height, alignment: .bottom)
                .padding(.bottom, 12)
                .animation(dictationAnimation, value: model.dictation.isActive)
            TabletopDeck(input: model.input, stickyModifiers: $model.stickyModifiers, host: model.hostPlatform,
                         besidePicture: lifted?.picture.width,
                         showSystemKeyboard: $wantsKeyboard,
                         onKey: { keyCode, modifiers in model.tapChord(keyCode: keyCode, modifiers: modifiers) },
                         strip: { keyboardShown in deckStrip(keyboardShown: keyboardShown) },
                         subheader: { deckSubheader })
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.1), value: model.isShowingAppKeys)
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.1), value: model.agents.isBannerShown)
            .environment(\.colorScheme, .dark)
            .padding(.horizontal, 16)
            .padding(.bottom, lifted == nil ? 12 : 0)
            .frame(width: deck.width, height: height)
            .offset(y: deck.minY)
        }
        // The fixed picture and deck must not increase the session's minimum size as
        // the keyboard rises. An oversized stack gets centered above the window.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .ignoresSafeArea()
        .transition(.opacity)
    }

    /// The strip on a deck. Always omits Keyboard (the deck has its own mode picker); while a
    /// keyboard that supplies its own modifiers and Escape/Tab is showing (`Mac/PC Keys`, or
    /// `System Keyboard` with iPhone's accessory bar), omits those duplicates from the strip too.
    /// An iPad's System Keyboard has no accessory bar, so there the strip leads with Escape and
    /// the modifiers, wherever (or whether) the person's own layout has them.
    @ViewBuilder
    private func deckStrip(keyboardShown: Bool) -> some View {
        let style = TabletopKeyboardStyle.resolve(stored: tabletopKeyboardStyle, isPortraitCompact: isPortraitCompactDeck)
        let keyboardProvidesModifiers = keyboardShown && (style == .macKeys || usesCompactKeyboardBar)
        let excluded: Set<StripItem> = keyboardProvidesModifiers
            ? Self.deckKeyboardProvidedItems.union([.keyboard])
            : [.keyboard]
        let leading: [StripItem] = keyboardShown && !keyboardProvidesModifiers && !model.windowIsViewOnly
            ? [.escape, .control, .option, .shift, .command] : []
        let entries = leading.map(StripEntry.item) + model.stripEntries.filter { entry in
            guard let item = entry.item else { return true }
            if model.isInputOnly && toolbarCollapsed && !keyboardShown && item == .dictate { return false }
            return !excluded.contains(item) && !leading.contains(item)
        }
        if !model.areControlsHidden {
            controlStrip(entries: entries, showsCollapseButton: !keyboardShown || toolbarCollapsed)
        }
    }

    /// Secondary rows that sit full-width below the deck's single-row header so toggling App Keys
    /// or showing an agent banner never shifts the mode picker.
    @ViewBuilder
    private var deckSubheader: some View {
        if model.isShowingAppKeys && model.isConnected && !(usesCompactKeyboardBar && showKeyboard) {
            AppKeysRow(model: model)
                .frame(maxWidth: .infinity, alignment: .leading)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9, anchor: .topLeading)))
        }
        // Under the strip, so the trackpad and keys make room for it: from the top of the
        // screen it covered the strip, and Session Panel couldn't be reached past an approval.
        if showsAgentBannerOnDeck && model.agents.isBannerShown && model.isConnected {
            AgentBanner(agents: model.agents, host: host)
                .transition(bannerTransition)
        }
    }

    private var deckInsets: EdgeInsets {
        isPhone ? CameraSide.panelInsets(phoneLandscapeInsets) : screenInsets
    }

    private var deckHeaderInsets: EdgeInsets {
        let top = controlInsets(atTop: true)
        return EdgeInsets(top: 0, leading: max(0, top.leading - deckInsets.leading),
                          bottom: 0, trailing: max(0, top.trailing - deckInsets.trailing))
    }

    /// Trackpad & Keyboard, or the picture on a connected display: the deck a folded iPhone Duo
    /// puts on the desk, filling the screen, with dictation's panel over it. A hardware keyboard
    /// types on the computer too.
    private var inputOnlyDeck: some View {
        VStack(spacing: model.dictation.isActive ? 12 : 0) {
            dictationPanel
                .frame(maxWidth: 520)
                .animation(dictationAnimation, value: model.dictation.isActive)
            TabletopDeck(input: model.input, stickyModifiers: $model.stickyModifiers, host: model.hostPlatform, takesHardwareKeyboard: true,
                         fillsScreen: true, floatsControls: model.isInputOnly && toolbarCollapsed,
                         headerInsets: deckHeaderInsets, modeKey: model.isInputOnly ? TabletopDeckMode.defaultsKey : ExternalDisplay.deckKey,
                         showSystemKeyboard: $wantsKeyboard,
                         onKey: { keyCode, modifiers in model.tapChord(keyCode: keyCode, modifiers: modifiers) },
                         strip: { keyboardShown in deckStrip(keyboardShown: keyboardShown) },
                         subheader: { deckSubheader })
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.1), value: model.isShowingAppKeys)
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.32, bounce: 0.1), value: model.agents.isBannerShown)
            .environment(\.colorScheme, .dark)
        }
        .padding(.leading, max(isPortraitCompactDeck ? 12 : 16, deckInsets.leading))
        .padding(.trailing, max(isPortraitCompactDeck ? 12 : 16, deckInsets.trailing))
        .ignoresSafeArea(.container, edges: .horizontal)
        .padding(.top, showKeyboard ? 8 : 16)
        .padding(.bottom, showKeyboard ? 20 : 16)
        .transition(.opacity)
    }
    #endif

    /// Banners slide down from the top, or just fade with Reduce Motion.
    private var bannerTransition: AnyTransition {
        reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity)
    }

    private var noticeTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: .top)).combined(with: .offset(y: -6))
    }

    #if DEBUG
    /// For UI tests launched with `-VantageMacAudio`: the player's numbers as an invisible
    /// accessibility element (`session.macAudioStats`), refreshed every second.
    @ViewBuilder private var macAudioStatsProbe: some View {
        if ClientOptions.macAudio != nil {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let stats = model.macAudio.stats
                Color.clear
                    .frame(width: 1, height: 1)
                    .accessibilityElement()
                    .accessibilityIdentifier("session.macAudioStats")
                    .accessibilityLabel("playing \(model.macAudio.status == .playing ? 1 : 0) pushed \(String(stats.framesPushed)) played \(String(stats.framesPlayed)) depth \(Int(stats.milliseconds(stats.depthFrames))) latency \(Int(stats.milliseconds(stats.smoothedDepthFrames))) target \(Int(stats.milliseconds(stats.targetFrames))) underruns \(stats.underruns) skips \(stats.skips) trims \(stats.startTrims)")
            }
            .allowsHitTesting(false)
        }
    }
    #endif

    // MARK: Connection overlay

    /// Black over the picture until its first frame, on the display as fitted, is in: a stream
    /// from before the fit, or a display changing shape, never shows.
    private var pictureCover: some View {
        Color.black.opacity(model.hasPicture ? 0 : 1)
            .allowsHitTesting(!model.hasPicture)
            .accessibilityHidden(true)
    }

    /// The host's status, when its banner is up (`HostStatusBanner.isShown`).
    private var shownHostStatus: HostStatus? {
        guard let status = session.hostStatus, !session.isDisplayAsleep, HostStatusBanner.isShown(for: status) else { return nil }
        return status
    }

    /// The connecting card over the computer's last screen (until signed in) or the black cover:
    /// connecting, unlocking, a screen that didn't start, a failure, or the screen gone to another
    /// device. A tap outside it does nothing: the session's own buttons are on the card.
    private var connectionOverlay: some View {
        ZStack {
            if !model.isConnected, !model.isWindowSession { ConnectingBackdrop(device: device).transition(.opacity) }
            else if model.isUnlockingAutomatically { Color.black.ignoresSafeArea() }
            ConnectingCard(model: model)
                .padding(.bottom, belowPicture)
                .padding(20)
        }
    }

    // MARK: Dictation

    private var dictationAnimation: Animation? {
        guard model.dictation.isActive else { return nil }
        return reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.4, bounce: 0.15)
    }

    private var dictationPanel: some View {
        // Keep the hit-test boundary alive even if SwiftUI retains the outgoing glass panel.
        ZStack {
            DictationPanelHost(isActive: model.dictation.isActive,
                               floating: showsFloatingControls,
                               frozen: model.isSelectingText) {
                DictationPanel(dictation: model.dictation,
                               isTypingBlocked: session.hostStatus?.isSecureInputActive == true,
                               undo: model.sentDictation, route: model.dictationRoute, host: host,
                               onCopy: { text in
                                   Self.copyToClipboard(text)
                                   model.dictationCopied(text)
                               },
                               onShowHistory: { model.showDictationHistory() },
                               onMicrophone: { model.dictationPressed(.toggle, source: .panel) },
                               onUndo: {
                                   Haptics.play(.tookBack)
                                   model.undoDictation()
                               },
                               onLanguageChanged: { model.dictation.languageChanged(route: model.dictationRoute) },
                               editorFocused: $transcriptFocused)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .scale(scale: 0.96, anchor: toolbarDock.isTop ? .top : .bottom)),
                        removal: .identity
                    ))
            }
        }
        .allowsHitTesting(model.dictation.isActive)
        .transaction { transaction in
            if !model.dictation.isActive {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
    }

    private static func copyToClipboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    // MARK: Keyboard and Pencil

    #if canImport(UIKit)
    private var usesSystemKeyboardAutocorrection: Bool {
        #if os(iOS)
        isOnDeck
            && TabletopKeyboardStyle.resolve(stored: tabletopKeyboardStyle, isPortraitCompact: isPortraitCompactDeck) == .system
        #else
        false
        #endif
    }
    #endif

    @ViewBuilder
    private var hiddenKeyboardField: some View {
        #if canImport(UIKit)
        RemoteKeyboardField(isPresented: Binding(get: { showKeyboard }, set: { wantsKeyboard = $0 }),
                            onText: { model.typeFromSoftwareKeyboard($0) },
                            onKey: { model.tapKeyWithStickyModifiers($0) }, accessory: showKeyboard ? keyboardRow : nil,
                            allowsAutocorrection: usesSystemKeyboardAutocorrection, darkAppearance: true)
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        #endif
    }

    private static let dictationPanelLog = Log(.dictation)

    /// Detects a presentation mismatch where `DictationPanel` remains mounted past the normal
    /// exit transition after `isActive` flips false. Observes `isActive` outside the conditional
    /// branch so a stuck mounted panel is caught reliably.
    private struct DictationPanelHost<Panel: View>: View {
        let isActive: Bool
        let floating: Bool
        let frozen: Bool
        @ViewBuilder let panel: () -> Panel

        @State private var mountedID: UUID?
        @State private var inactiveAt: ContinuousClock.Instant?
        @State private var checkTask: Task<Void, Never>?
        @State private var loggedMismatch = false

        var body: some View {
            Group {
                if isActive {
                    panel()
                        .onAppear {
                            let id = UUID()
                            mountedID = id
                            inactiveAt = nil
                            loggedMismatch = false
                            if !isActive { scheduleCheck(for: id) }
                        }
                        .onDisappear {
                            checkTask?.cancel()
                            checkTask = nil
                            if loggedMismatch, let inactiveAt {
                                RemoteSessionLayout.dictationPanelLog.info("dictation panel removed afterMs=\(Self.elapsedMs(since: inactiveAt), privacy: .public)")
                            }
                            mountedID = nil
                            inactiveAt = nil
                            loggedMismatch = false
                        }
                }
            }
            .onChange(of: isActive) { _, active in
                if active {
                    checkTask?.cancel()
                    checkTask = nil
                    inactiveAt = nil
                    loggedMismatch = false
                } else if let id = mountedID {
                    scheduleCheck(for: id)
                }
            }
        }

        private func scheduleCheck(for currentID: UUID) {
            checkTask?.cancel()
            let started = ContinuousClock.now
            inactiveAt = started
            let floating = self.floating
            let frozen = self.frozen
            checkTask = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard currentID == mountedID, !isActive else { return }
                loggedMismatch = true
                RemoteSessionLayout.dictationPanelLog.warning("dictation panel still mounted afterMs=\(Self.elapsedMs(since: started), privacy: .public) active=no floating=\(floating ? "yes" : "no", privacy: .public) frozen=\(frozen ? "yes" : "no", privacy: .public)")
            }
        }

        private static func elapsedMs(since start: ContinuousClock.Instant) -> Int64 {
            let d = ContinuousClock.now - start
            return d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000
        }
    }

    /// Runs the Pencil action that needs the session's own state rather than the pointer.
    private func performPencilAction(_ action: PencilAction) {
        let animation: Animation? = reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.4, bounce: 0.2)
        switch action {
        case .collapseControls:
            withAnimation(animation) {
                if model.areControlsHidden { model.areControlsHidden = false } else { toolbarCollapsedBinding.wrappedValue.toggle() }
            }
        case .hideControls:
            withAnimation(animation) { model.areControlsHidden.toggle() }
        case .showKeyboard:
            wantsKeyboard.toggle()
        case .none, .rightClick, .middleClick:
            break // handled where the pointer is
        }
    }
}

private struct SessionOverlayAnimations: ViewModifier {
    let model: ScreenSessionModel
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        content
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.25), value: model.promptLoupe.isActive)
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.22), value: model.promptLoupe.isSelectingManualArea)
            .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.25), value: model.appFocusSnapshot?.state)
    }
}

/// Isolated leaf view for the Connection card so 1 Hz `model.connectionDetails` updates only
/// re-evaluate the card rather than `RemoteSessionLayout` and its video layer.
#if !os(iOS)
private struct LiveConnectionCard: View {
    let model: ScreenSessionModel
    let onClose: () -> Void

    var body: some View {
        ConnectionCard(facts: ConnectionCard.Facts.make(from: model), onClose: onClose)
    }
}
#endif

extension ConnectionCard.Facts {
    @MainActor static func make(from model: ScreenSessionModel) -> ConnectionCard.Facts {
        let session = model.session
        return ConnectionCard.Facts(
            details: model.connectionDetails,
            stream: session.activeConfig,
            quality: model.quality,
            isLocal: session.isOffTailnet,
            address: ClientOptions.shownAddress(session.remoteAddress ?? (session.route == nil ? nil : model.device.host)),
            host: model.host
        )
    }
}

/// The keyboard follows text focus on the computer (and tells the session when it's up), and the
/// Apps rail comes on screen when the session opens it (it takes itself off once closed).
private struct KeyboardAndRailFollowing: ViewModifier {
    let model: ScreenSessionModel
    let showKeyboard: Bool
    @Binding var wantsKeyboard: Bool
    @Binding var railPresented: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: model.keyboardRequest) { _, request in if let request { wantsKeyboard = request.show } }
            .onChange(of: showKeyboard, initial: true) { _, shown in model.keyboardShownChanged(shown) }
            .onChange(of: model.apps.isRailOpen) { _, open in if open { railPresented = true } }
    }
}

#if canImport(UIKit)
import UIKit
#endif

#if os(iOS)
/// Reads `nativeScale` from this session view's own window scene so iPadOS More Space can be
/// detected without touching `measuredViewport` or other scenes/displays.
private struct PanelNativeScaleReader: UIViewRepresentable {
    let onChange: (CGFloat?) -> Void

    func makeUIView(context: Context) -> ReaderView {
        ReaderView(onChange: onChange)
    }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.onChange = onChange
    }

    final class ReaderView: UIView {
        var onChange: (CGFloat?) -> Void
        private var lastScale: CGFloat?

        init(onChange: @escaping (CGFloat?) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            backgroundColor = .clear
            registerForTraitChanges([UITraitDisplayScale.self, UITraitUserInterfaceIdiom.self]) { (self: ReaderView, _) in
                self.reportScale()
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            reportScale()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportScale()
        }

        private func reportScale() {
            let raw = window?.windowScene?.screen.nativeScale
            let scale = raw.flatMap { $0 > 0 ? $0 : nil }
            guard scale != lastScale else { return }
            lastScale = scale
            Task { @MainActor in self.onChange(scale) }
        }
    }
}
#endif

#if !os(visionOS)
/// The control strip in its corner and its cards on the inner side: stacked on a horizontal strip,
/// beside a vertical one at the same end. The strip is measured first and the cards get what's
/// left, so the two never overlap. Takes the cards, then the strip where there is one.
private struct StripAndCardsLayout: Layout {
    var dock: ToolbarDock
    var isBeside: Bool
    var gap: CGFloat

    private func sizes(_ proposal: ProposedViewSize, _ subviews: Subviews) -> (cards: CGSize, strip: CGSize, room: ProposedViewSize) {
        guard let cards = subviews.first else { return (.zero, .zero, proposal) }
        guard subviews.count > 1 else { return (cards.sizeThatFits(proposal), .zero, proposal) }
        let strip = subviews[1].sizeThatFits(proposal)
        let room = isBeside
            ? ProposedViewSize(width: proposal.width.map { max(0, $0 - strip.width - gap) }, height: proposal.height)
            : ProposedViewSize(width: proposal.width, height: proposal.height.map { max(0, $0 - strip.height - gap) })
        return (cards.sizeThatFits(room), strip, room)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (cards, strip, _) = sizes(proposal, subviews)
        let gap = subviews.count > 1 ? gap : 0
        return isBeside
            ? CGSize(width: cards.width + gap + strip.width, height: max(cards.height, strip.height))
            : CGSize(width: max(cards.width, strip.width), height: cards.height + gap + strip.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (cards, strip, room) = sizes(proposal, subviews)
        // Offsets from the docked corner, which both keep to.
        func place(_ subview: LayoutSubview, _ size: CGSize, _ proposal: ProposedViewSize, inward: CGSize) {
            let x = dock.isLeading ? bounds.minX + inward.width : bounds.maxX - inward.width - size.width
            let y = dock.isTop ? bounds.minY + inward.height : bounds.maxY - inward.height - size.height
            subview.place(at: CGPoint(x: x, y: y), proposal: proposal)
        }
        guard let first = subviews.first else { return }
        guard subviews.count > 1 else { return place(first, cards, room, inward: .zero) }
        place(first, cards, room, inward: isBeside ? CGSize(width: strip.width + gap, height: 0) : CGSize(width: 0, height: strip.height + gap))
        place(subviews[1], strip, proposal, inward: .zero)
    }
}
#endif
