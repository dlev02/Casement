#if canImport(UIKit)
import AVFoundation
#if os(iOS)
import GameController
#endif
import UIKit
import VantageCore

/// The core interaction surface: hosts the video layer and captures touch, trackpad/mouse pointer,
/// scroll, and hardware keyboard input, forwarding everything through `InputController`.
///
/// Without a display layer it's a trackpad of its own (the lower half of an iPhone Duo set up
/// like a laptop): the same finger gestures as Trackpad mode, always relative, and nothing about
/// the picture (its size, the local pointer, a mouse's absolute position) is taken from it.
final class RemoteInteractionView: UIView {
    private static let inputLog = Log(.input)

    private struct EffectiveInputConfig: Equatable {
        let mode: String
        let native: Bool
        let timestamps: Bool
        let edgeHoldMs: Int
        let windowButtons: Bool
        let frozen: Bool
        let fallback: String
    }

    private var lastEffectiveInputConfig: EffectiveInputConfig?

    let input: InputController
    private let displayLayer: AVSampleBufferDisplayLayer?
    private var isTrackpadSurface: Bool { displayLayer == nil }
    /// The host's pointer, drawn here when the host leaves it out of the video (a PC): it follows
    /// the pointer in the same frame, the way Remote Desktop's does.
    private let cursorLayer = CALayer()
    private var cursorImage: CGImage?
    /// The keyboard's modifiers as UIKit reported them (`KeyboardModifiers`).
    private var keyboardModifiers = KeyboardModifiers()
    private var stickyModifiers: KeyModifiers = []
    /// The keyboard's modifiers as the host should see them ("⌘ acts as Ctrl" on a PC,
    /// "⌥Tab sends ⌘Tab" on a Mac), plus the strip's, which are sent as labelled.
    private func sent(_ keyboard: KeyModifiers) -> KeyModifiers { input.keyboardModifiers(keyboard).union(stickyModifiers) }
    /// Releases any physical modifier still tracked as held when UIKit stops reporting its flag.
    private func reconcileStaleModifiers(against reported: KeyModifiers) {
        let stale = KeyboardModifiers.staleModifierUsages(in: heldKeyUsages, reportedFlags: reported)
        guard !stale.isEmpty else { return }
        for usage in stale {
            heldKeyUsages.remove(usage)
            input.key(hidUsage: usage, isDown: false, modifiers: sent(reported))
        }
    }
    /// What goes with a gesture's move, click or scroll.
    private func modifiers(of recognizer: UIGestureRecognizer) -> KeyModifiers {
        let reported = KeyboardModifiers.modifiers(uiKitFlags: recognizer.modifierFlags.rawValue)
        reconcileStaleModifiers(against: reported)
        return sent(keyboardModifiers.pointer(reported))
    }
    /// What goes with a touch or a mouse button.
    private func modifiers(of event: UIEvent?) -> KeyModifiers {
        guard let event else { return modifiersWithoutEvent }
        let reported = KeyboardModifiers.modifiers(uiKitFlags: event.modifierFlags.rawValue)
        reconcileStaleModifiers(against: reported)
        return sent(keyboardModifiers.pointer(reported))
    }
    /// What goes with something sent with no event of its own.
    private var modifiersWithoutEvent: KeyModifiers { sent(keyboardModifiers.withoutEvent) }
    /// The same, for a mouse read outside the view (`GameControllerMouse`).
    var currentModifiers: KeyModifiers { modifiersWithoutEvent }

    var onHardwareInput: (() -> Void)?

    private func pointerActivity() {
        #if os(iOS)
        if let onHardwareInput, ConnectedInputDevices.shared.hasKeyboard { onHardwareInput() }
        #endif
    }

    /// Runs the action the user assigned to an Apple Pencil squeeze or double-tap.
    var onPencilAction: ((PencilAction) -> Void)?
    var pencilSqueezeAction: PencilAction = .collapseControls
    var pencilDoubleTapAction: PencilAction = .rightClick
    var pencilHoverMovesPointer = true {
        didSet {
            guard pencilHoverMovesPointer != oldValue, !pencilHoverMovesPointer else { return }
            endPencilHoverImmediately()
        }
    }

    /// A press, multi-finger click, or tap to click on the dedicated trackpad.
    /// Taps on the picture, pointer motion and scrolling stay quiet.
    private lazy var haptics = ViewHaptics(view: self, trackpad: isTrackpadSurface)

    /// A Pencil points at what you mean, so it always positions the pointer absolutely no matter
    /// which touch mode fingers are using.
    private var isPencilTouch = false
    /// Recognizers that take the Pencil as well as fingers; with the canvas on they take fingers only.
    private var pencilRecognizers: [UIGestureRecognizer] = []
    /// A Pencil that can't hover leaves no word when it's lifted away, so the host is told it left
    /// a moment after the last stroke unless something else arrives first.
    private var stylusLeave: DispatchWorkItem?
    /// Ends the Pencil's hover a moment after it leaves (`handlePencilHover`).
    private var pencilHoverEnd: DispatchWorkItem?
    private var lastPencilHoverLocation: CGPoint?
    private var isPencilStylusHoverActive = false

    /// The Pencil canvas: the host takes Pencil samples with pressure and tilt
    /// (`HostCapabilities.stylus`), so strokes skip the tap, pan and long-press recognizers and go
    /// out one coalesced touch at a time, at the Pencil's own rate. Fingers are unchanged.
    var stylusEnabled = false {
        didSet {
            guard stylusEnabled != oldValue, !isTrackpadSurface else { return }
            input.stylusEnabled = stylusEnabled
            for recognizer in pencilRecognizers {
                recognizer.allowedTouchTypes = stylusEnabled ? Self.fingerTouchTypes : Self.directTouchTypes
            }
        }
    }
    private var pointsAbsolutely: Bool {
        #if os(visionOS)
        // Look and pinch lands where you looked, so a relative trackpad mapping would only fight
        // you. The touch mode setting is an iPad concept.
        true
        #elseif os(iOS)
        !isTrackpadSurface && (input.mode == .direct || isPencilTouch || fingersTouchBesidePointer)
        #else
        !isTrackpadSurface && (input.mode == .direct || isPencilTouch)
        #endif
    }

    #if os(iOS)
    /// Direct Touch with a Mouse or Trackpad (Settings → Controls, on by default): with a pointer
    /// device connected it does the pointing, so fingers touch the computer where they land.
    private var fingersTouchBesidePointer: Bool {
        input.preferences.directTouchWithPointer && ConnectedInputDevices.shared.hasPointer
    }

    /// Fingers on the picture that the Mac has (or is about to have) as touches.
    private var fingerTouches = FingerTouches()
    /// Sends fingers held back at the screen's edge once they've stayed long enough.
    private var heldFingerRelease: DispatchWorkItem?

    /// Enlarged traffic-lights bubble state and touch ownership (Direct Touch only).
    var windowButtonsSnapshot: WindowButtonsSnapshot?
    var activeDisplayID: UInt32? {
        didSet {
            if activeDisplayID != oldValue { cancelTrafficLights() }
        }
    }
    var windowButtonsActive = false {
        didSet {
            if !windowButtonsActive && oldValue { cancelTrafficLights() }
        }
    }
    var onTrafficLightsBubbleChange: ((TrafficLightsBubbleState?) -> Void)?
    var onWindowButtonAction: ((WindowButtonAction) -> Void)?
    private var trafficLights = TrafficLightsInteraction()
    private var claimedTrafficLightTouchID: ObjectIdentifier?
    private var claimedTrafficLightBegan: (key: FingerTouches.Key, point: CGPoint, atSystemEdge: Bool)?
    private var claimedTrafficLightSampleTimeMicros: UInt64?
    private var activeDirectTouches: Set<ObjectIdentifier> = []

    func syncTrafficLightsBubbleState(_ external: TrafficLightsBubbleState?) {
        trafficLights.sync(externalState: external)
    }
    #endif

    /// When non-nil, the next single tap is consumed locally to choose a manual focus point
    /// (in remote display coordinates) rather than clicking on the computer.
    var onManualFocusTap: ((CGPoint) -> Void)?

    /// Explicit local selection mode for Zoom to Area. Releases all held remote input on entry,
    /// suppresses every remote input event while active, and consumes the entire tap/click gesture
    /// across finger (including Native Touch), Pencil, and indirect pointer through release.
    var isSelectingManualFocus = false {
        didSet {
            guard isSelectingManualFocus != oldValue else { return }
            if isSelectingManualFocus {
                enterManualFocusSelection()
            } else {
                manualFocusTouchID = nil
            }
            updateGestureBusy()
        }
    }
    private var manualFocusTouchID: ObjectIdentifier?
    private var consumedManualFocusTouches: Set<ObjectIdentifier> = []

    /// Reports when an active remote gesture (drag, Native Touch fingers, Pencil stroke, scroll,
    /// or long press) is in progress so Prompt Loupe avoids auto-zooming underneath it.
    var onGestureActiveChange: ((Bool) -> Void)?
    private var lastReportedGestureBusy = false
    private var activeScrollGestures = 0
    private var activeLongPress = false
    private var activePencilStroke = false

    /// Deadline for the 260 ms focus zoom animation (nil when Reduce Motion is enabled).
    private var focusTransitionUntil: ContinuousClock.Instant?
    private var isInFocusTransition: Bool {
        guard let until = focusTransitionUntil else { return false }
        return ContinuousClock.now < until
    }

    private func updateGestureBusy() {
        var busy = !lastButtonMask.isEmpty || panAction == .directDrag || activeLongPress
            || activePencilStroke || activeScrollGestures > 0
        #if os(iOS)
        busy = busy || !activeDirectTouches.isEmpty || !fingerTouches.isEmpty
        #endif
        guard busy != lastReportedGestureBusy else { return }
        lastReportedGestureBusy = busy
        onGestureActiveChange?(busy)
    }

    private func enterManualFocusSelection() {
        manualFocusTouchID = nil
        consumedManualFocusTouches.removeAll()
        pendingEdgePress = nil
        panAction = .relativeMove
        activeLongPress = false
        activePencilStroke = false
        activeScrollGestures = 0
        releaseHeldKeys()
        if !lastButtonMask.isEmpty {
            input.release(modifiers: [])
            lastButtonMask = []
        }
        endPencilHoverImmediately()
        stylusLeave?.cancel()
        stylusLeave = nil
        isPencilTouch = false
        #if os(iOS)
        cancelFingerTouches()
        cancelTrafficLights()
        #endif
        updateGestureBusy()
    }

    /// Logs one compact initial snapshot of the effective input configuration and subsequent
    /// transitions only. Does zero string formatting on unchanged SwiftUI updates.
    func logEffectiveInputConfigIfChanged() {
        #if os(iOS)
        let native = takesFingersAsTouches
        let edgeHoldMs = Int(FingerTouches.edgeHold.components.seconds * 1000) + Int(FingerTouches.edgeHold.components.attoseconds / 1_000_000_000_000_000)
        let buttons = windowButtonsActive
        let fallback: String
        if isFrozen {
            fallback = "frozen"
        } else if isTrackpadSurface {
            fallback = "trackpadSurface"
        } else if !hostTakesTouch {
            fallback = "hostUnsupported"
        } else if !input.preferences.macTouch {
            fallback = "settingOff"
        } else if input.relativeOnly {
            fallback = "relativeOnly"
        } else if input.mode != .direct && !fingersTouchBesidePointer {
            fallback = "trackpadMode"
        } else {
            fallback = "none"
        }
        #else
        let native = false
        let edgeHoldMs = 0
        let buttons = false
        let fallback = isFrozen ? "frozen" : "platformUnsupported"
        #endif
        let mode = input.mode == .direct ? "direct" : "trackpad"
        let config = EffectiveInputConfig(
            mode: mode,
            native: native,
            timestamps: input.sendTouchTimestamps,
            edgeHoldMs: edgeHoldMs,
            windowButtons: buttons,
            frozen: isFrozen,
            fallback: fallback
        )
        guard config != lastEffectiveInputConfig else { return }
        let isInitial = lastEffectiveInputConfig == nil
        lastEffectiveInputConfig = config
        Self.inputLog.info("input config (\(isInitial ? "initial" : "change", privacy: .public)): mode=\(config.mode, privacy: .public) native=\(config.native ? "yes" : "no", privacy: .public) timestamps=\(config.timestamps ? "yes" : "no", privacy: .public) edgeHoldMs=\(config.edgeHoldMs, privacy: .public) windowButtons=\(config.windowButtons ? "yes" : "no", privacy: .public) frozen=\(config.frozen ? "yes" : "no", privacy: .public) fallback=\(config.fallback, privacy: .public)")
    }

    /// ⌃⌥⌘S from a hardware keyboard: Select Text (`ScreenSessionModel.toggleSelectText`). It never
    /// reaches the computer; nil sends it like any other chord.
    var onSelectTextShortcut: (() -> Void)?

    /// The picture is frozen for Select Text, which sits over this view: it takes no touches, gives
    /// up the keyboard, and forgets what it held (the session let go of it all on the computer
    /// before freezing, and sends nothing more until it's live again).
    var isFrozen = false {
        didSet {
            guard isFrozen != oldValue else { return }
            isUserInteractionEnabled = !isFrozen
            if isFrozen {
                if isFirstResponder { _ = resignFirstResponder() }
                releaseHeldKeys()
                #if os(iOS)
                cancelFingerTouches()
                cancelTrafficLights()
                #endif
            } else if window != nil {
                _ = becomeFirstResponder()
            }
        }
    }

    /// The host takes fingers as real touches (`HostCapabilities.touch`: a Mac on macOS 27).
    var hostTakesTouch = false {
        didSet {
            #if os(iOS)
            if !hostTakesTouch { cancelFingerTouches() }
            #endif
        }
    }

    /// Mac Touchscreen (Settings → Controls, on by default): where fingers touch the computer
    /// directly and the host takes real touches, they skip the tap, pan and hold recognizers and go
    /// out as touches, so the Mac's own touch handling applies (title bar drags, edge resizing,
    /// touch scrolling, pinch). The Pencil, a mouse and a trackpad keep their own paths, and the
    /// lower half of an iPhone Duo stays a trackpad.
    private var takesFingersAsTouches: Bool {
        #if os(iOS)
        hostTakesTouch && input.preferences.macTouch && !isTrackpadSurface && !input.relativeOnly
            && (input.mode == .direct || fingersTouchBesidePointer)
        #else
        false
        #endif
    }

    init(input: InputController, displayLayer: AVSampleBufferDisplayLayer?) {
        self.input = input
        self.displayLayer = displayLayer
        super.init(frame: .zero)
        #if os(iOS)
        isMultipleTouchEnabled = true // every finger reaches touchesBegan when they go to a Mac as touches
        #endif
        setupGestures()
        // One element for VoiceOver, touched directly: gestures on the picture go to the Mac
        // rather than being read out.
        isAccessibilityElement = true
        accessibilityTraits = .allowsDirectInteraction
        guard let displayLayer else {
            accessibilityLabel = "Trackpad"
            return
        }
        backgroundColor = .black
        clipsToBounds = true
        layer.addSublayer(displayLayer)
        cursorLayer.isHidden = true
        cursorLayer.contentsGravity = .resize
        layer.addSublayer(cursorLayer)
        setUpPanIndicator()
        input.onLocalCursorChange = { [weak self] in self?.updateLocalCursor() }
        input.onPointerMoved = { [weak self] in self?.updatePan(animated: true, pointerMoved: true) }
        input.onPictureScrubbed = { [weak self] in self?.applyScrub() }
        input.onDisplaySizeChange = { [weak self] in self?.setNeedsLayout() }
        input.onFocusRectChange = { [weak self] in self?.animateFocusRectChange() }
        setupPointer()
        #if !os(visionOS)
        addInteraction(UIPencilInteraction(delegate: self))
        #endif
        #if DEBUG
        if ClientOptions.pointerProbe {
            accessibilityIdentifier = "session.pointerProbe"
        }
        #endif
    }

    #if DEBUG
    /// `-VantagePointerProbe 1`: where the Mac's pointer was last sent, for UI tests.
    override var accessibilityValue: String? {
        get {
            guard ClientOptions.pointerProbe else { return super.accessibilityValue }
            let point = input.cursorPoint, size = input.displayPointSize
            return String(format: "%.1f %.1f of %.0f %.0f", point.x, point.y, size.width, size.height)
        }
        set { super.accessibilityValue = newValue }
    }
    #endif

    required init?(coder: NSCoder) { fatalError() }

    /// Only while a hardware keyboard is connected, the one thing it takes first responder for.
    /// Holding it with no keyboard attached made every system menu in the session (a context
    /// menu, a menu-style picker in a sheet over it) leave iOS's type-to-select key input on this
    /// view, which raised the software keyboard and kept it up (iOS 27; design audit #2).
    override var canBecomeFirstResponder: Bool {
        #if os(iOS)
        GCKeyboard.coalesced != nil && !ClientOptions.ignoresHardwareKeyboard
        #else
        true
        #endif
    }

    /// Never while a sheet, cover or alert is in front of the session (`SessionKeyboardGate`).
    override func becomeFirstResponder() -> Bool {
        guard SessionKeyboardGate.isInFront(self), !isFrozen else { return false }
        return super.becomeFirstResponder()
    }

    /// Whatever is held on the computer goes up with the keyboard: a key or modifier held as a
    /// sheet arrives would otherwise stay down there.
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { releaseHeldKeys() }
        return resigned
    }

    #if os(iOS)
    /// Takes the keyboard when one connects, and lets go when the last one goes.
    private var keyboardObservers: [any NSObjectProtocol] = []

    /// Watches while the view is in a window; stops when it leaves.
    private func watchHardwareKeyboard() {
        let center = NotificationCenter.default
        guard window != nil else {
            keyboardObservers.forEach(center.removeObserver)
            keyboardObservers = []
            return
        }
        guard keyboardObservers.isEmpty else { return }
        keyboardObservers = [
            center.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self, self.window != nil { self.becomeFirstResponder() } }
            },
            center.addObserver(forName: .GCKeyboardDidDisconnect, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self, GCKeyboard.coalesced == nil, self.isFirstResponder { self.resignFirstResponder() } }
            },
            center.addObserver(forName: SessionKeyboardGate.somethingCameInFront, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.releaseHeldKeys()
                    self?.cancelFingerTouches()
                    self?.cancelTrafficLights()
                }
            },
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.releaseHeldKeys()
                }
            },
        ]
    }
    #endif

    #if !os(visionOS)
    /// Suppress the iPadOS hardware-keyboard shortcut bar; Vantage provides its own control strip.
    override var inputAssistantItem: UITextInputAssistantItem {
        let item = super.inputAssistantItem
        item.leadingBarButtonGroups = []
        item.trailingBarButtonGroups = []
        return item
    }

    /// iPadOS's own three-finger gestures (swipe to undo and redo, pinch to copy) would take the
    /// fingers meant for the computer's Spaces and Mission Control.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    #endif

    override func layoutSubviews() {
        super.layoutSubviews()
        guard displayLayer != nil else { return }
        input.viewSize = bounds.size
        input.pictureArea = pictureLayout.area
        input.pictureAlignsTop = pictureLayout.alignsTop
        input.pictureVisible = pictureLayout.visible
        updatePan(animated: false)
        placePicture()
    }

    // MARK: Where the picture goes

    /// Set by the layout: where the picture is fitted, and what the keyboard leaves in sight.
    var pictureLayout = PictureLayout() {
        didSet {
            guard pictureLayout != oldValue, displayLayer != nil else { return }
            input.pictureArea = pictureLayout.area
            input.pictureAlignsTop = pictureLayout.alignsTop
            input.pictureVisible = pictureLayout.visible
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.3)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            updatePan(animated: false)
            placePicture()
            CATransaction.commit()
        }
    }

    /// Puts the picture where the mapping says (so a touch lands where it's drawn) and redraws
    /// the pointer, the minimap and the pan indicator to match.
    private func placePicture() {
        guard let displayLayer else { return }
        let rect = input.pointerMapping.videoRect
        if displayLayer.frame != rect { displayLayer.frame = rect }
        updateLocalCursor()
        input.updateViewport()
        updatePanIndicator(picture: rect)
    }

    private func animateFocusRectChange() {
        guard displayLayer != nil else { return }
        let duration: CFTimeInterval = UIAccessibility.isReduceMotionEnabled ? 0 : 0.26
        focusTransitionUntil = duration > 0 ? ContinuousClock.now + .milliseconds(260) : nil
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        updatePan(animated: false)
        placePicture()
        CATransaction.commit()
    }

    /// Slides the picture to keep the pointer in sight above the keyboard, or holds it where the
    /// minimap put it (`PicturePan.resolve`).
    private func updatePan(animated: Bool, pointerMoved: Bool = false) {
        guard displayLayer != nil else { return }
        var unpanned = input.pointerMapping
        unpanned.panY = 0
        let picture = unpanned.videoRect
        let pointerY = unpanned.viewPoint(forDisplayPoint: input.cursorPoint).y
        let resolved = PicturePan.resolve(picture: picture, pointerY: pointerY, visible: pictureLayout.visible,
                                          current: input.picturePanY, manual: input.manualPanY, pointerMoved: pointerMoved)
        input.manualPanY = resolved.manual
        let pan = resolved.pan
        guard abs(pan - input.picturePanY) > 0.5 else { return }
        input.picturePanY = pan
        guard animated else { return }
        CATransaction.begin()
        CATransaction.setAnimationDuration(UIAccessibility.isReduceMotionEnabled ? 0 : 0.22)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        placePicture()
        CATransaction.commit()
    }

    /// The minimap moved the picture: it follows the finger exactly, so no implicit animation, and
    /// one still running from the pointer's last pan is dropped rather than finished.
    private func applyScrub() {
        guard let displayLayer, let manual = input.manualPanY, abs(manual - input.picturePanY) > 0.01 else { return }
        input.picturePanY = manual
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.removeAnimation(forKey: "position")
        displayLayer.removeAnimation(forKey: "bounds")
        placePicture()
        CATransaction.commit()
    }

    /// While the picture is moved up, a small outline of the whole screen in the corner of what's
    /// visible, with the part in sight filled, so it's clear the rest is below. Hidden while the
    /// minimap shows the same (`InputController.viewport`), on a picture too tall to fit.
    private let panIndicator = CALayer()
    private let panIndicatorShown = CALayer()

    private func setUpPanIndicator() {
        panIndicator.opacity = 0
        panIndicator.borderColor = UIColor.white.withAlphaComponent(0.85).cgColor
        panIndicator.borderWidth = 1
        panIndicator.cornerRadius = 3
        panIndicator.backgroundColor = UIColor.black.withAlphaComponent(0.35).cgColor
        panIndicator.shadowOpacity = 0.4
        panIndicator.shadowRadius = 3
        panIndicator.shadowOffset = .zero
        panIndicatorShown.backgroundColor = UIColor.white.withAlphaComponent(0.55).cgColor
        panIndicatorShown.cornerRadius = 2
        panIndicator.addSublayer(panIndicatorShown)
        layer.addSublayer(panIndicator)
    }

    private func updatePanIndicator(picture: CGRect) {
        guard input.viewport.visibleRange == nil, let visible = pictureLayout.visible, picture.height > 0,
              picture.maxY > visible.maxY + 0.5 || picture.minY < visible.minY - 0.5 else {
            panIndicator.opacity = 0
            return
        }
        let width: CGFloat = 44
        let height = width * picture.height / max(picture.width, 1)
        let frame = CGRect(x: min(visible.maxX, picture.maxX) - width - 10, y: max(visible.minY, picture.minY) + 10,
                           width: width, height: min(height, 80))
        let shownTop = (max(visible.minY, picture.minY) - picture.minY) / picture.height
        let shownBottom = (min(visible.maxY, picture.maxY) - picture.minY) / picture.height
        panIndicator.frame = frame
        let inner = panIndicator.bounds.insetBy(dx: 2, dy: 2)
        let top = max(0, shownTop), bottom = min(1, max(shownTop, shownBottom))
        panIndicatorShown.frame = CGRect(x: inner.minX, y: inner.minY + inner.height * top,
                                         width: inner.width, height: max(2, inner.height * (bottom - top)))
        panIndicator.opacity = 1
    }

    /// Puts the host's pointer where this device last sent it, at the picture's scale.
    private func updateLocalCursor() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let cursor = input.localCursor, input.localCursorVisible, !input.hidesLocalCursor || input.isPencilHovering else {
            cursorLayer.isHidden = true
            return
        }
        let mapping = input.pointerMapping
        let scale = LocalCursor.drawScale(pictureScale: mapping.pictureScale)
        if cursorImage !== cursor.image {
            cursorImage = cursor.image
            cursorLayer.contents = cursor.image
        }
        cursorLayer.bounds = CGRect(x: 0, y: 0, width: cursor.size.width * scale, height: cursor.size.height * scale)
        cursorLayer.anchorPoint = CGPoint(x: cursor.hotspot.x / cursor.size.width, y: cursor.hotspot.y / cursor.size.height)
        cursorLayer.position = mapping.viewPoint(forDisplayPoint: input.cursorPoint)
        cursorLayer.isHidden = false
    }

    // MARK: Gestures

    /// Finger and Pencil gestures only. Trackpad and mouse input is handled in `touchesBegan` and
    /// friends so that button state can be diffed off `UIEvent.buttonMask` — a gesture recognizer
    /// can't tell a right-button drag from a left-button one.
    private func setupGestures() {
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        singleTap.allowedTouchTypes = Self.directTouchTypes
        addGestureRecognizer(singleTap)
        pencilRecognizers.append(singleTap)

        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap))
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.allowedTouchTypes = Self.fingerTouchTypes
        addGestureRecognizer(twoFingerTap)

        let threeFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerTap))
        threeFingerTap.numberOfTouchesRequired = 3
        threeFingerTap.allowedTouchTypes = Self.fingerTouchTypes
        addGestureRecognizer(threeFingerTap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        pan.allowedTouchTypes = Self.directTouchTypes
        addGestureRecognizer(pan)
        pencilRecognizers.append(pan)

        let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleScroll))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.allowedTouchTypes = Self.fingerTouchTypes
        addGestureRecognizer(twoFingerPan)

        #if !os(visionOS) // look and pinch has no three-finger anything
        // Three fingers swiping, as on a Mac's trackpad: Spaces, Mission Control, the app's
        // windows. Only where fingers drive the pointer like a trackpad (`gestureRecognizerShouldBegin`).
        let threeFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleThreeFingerPan))
        threeFingerPan.minimumNumberOfTouches = 3
        threeFingerPan.maximumNumberOfTouches = 3
        threeFingerPan.allowedTouchTypes = Self.fingerTouchTypes
        threeFingerPan.delegate = self
        addGestureRecognizer(threeFingerPan)
        threeFingerSwipeRecognizer = threeFingerPan
        #endif

        // Trackpad and wheel scrolling arrive as scroll events rather than touches, and there is no
        // way to ask an update which kind produced it — so one recognizer per scroll type.
        for mask in [UIScrollTypeMask.continuous, .discrete] {
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(handleIndirectScroll))
            scroll.allowedScrollTypesMask = mask
            scroll.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
            scroll.maximumNumberOfTouches = 0
            addGestureRecognizer(scroll)
            indirectScrollRecognizers.append(scroll)
            if mask == .discrete { discreteScrollRecognizer = scroll }
        }

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress))
        #if os(visionOS)
        longPress.minimumPressDuration = 0.5 // a pinch held still for a beat, not a drag that starts slowly
        #else
        longPress.minimumPressDuration = 0.35
        #endif
        longPress.allowedTouchTypes = Self.directTouchTypes
        addGestureRecognizer(longPress)
        pencilRecognizers.append(longPress)

        // Fingers and the Pencil that land away from the picture do nothing in Direct Touch
        // (`gestureRecognizer(_:shouldReceive:)`).
        for recognizer in [singleTap, twoFingerTap, threeFingerTap, pan, twoFingerPan, longPress] as [UIGestureRecognizer] {
            recognizer.delegate = self
            pictureTouchRecognizers.append(recognizer)
        }
        fingerRecognizers = pictureTouchRecognizers + [threeFingerSwipeRecognizer].compactMap { $0 }
    }

    /// Every recognizer that takes fingers; none of them do while fingers go to a Mac as touches.
    private var fingerRecognizers: [UIGestureRecognizer] = []

    /// The finger and Pencil recognizers that only take touches beginning on the picture while
    /// fingers point where they land.
    private var pictureTouchRecognizers: [UIGestureRecognizer] = []

    /// Direct Touch (or a Pencil, or fingers beside a connected mouse): a touch that begins in the
    /// empty area around the picture, past a fingertip's margin, does nothing. On an iPhone held
    /// upright that area is a big band under the picture, and taps there clicked the computer's
    /// bottom edge. Trackpad mode keeps the whole view, and a drag that began on the picture
    /// still follows the finger to the edge.
    fileprivate func touchStartsAwayFromPicture(_ touch: UITouch) -> Bool {
        guard !isTrackpadSurface, touch.type == .direct || touch.type == .pencil else { return false }
        #if os(iOS)
        let pointsWhereItLands = input.mode == .direct || touch.type == .pencil || fingersTouchBesidePointer
        #else
        let pointsWhereItLands = true // visionOS: look and pinch lands where you looked
        #endif
        return pointsWhereItLands && !input.pointerMapping.takesTouch(at: touch.location(in: self))
    }

    private func isDirectPointAwayFromPicture(_ point: CGPoint) -> Bool {
        guard !isTrackpadSurface else { return false }
        #if os(iOS)
        let pointsWhereItLands = input.mode == .direct || fingersTouchBesidePointer
        #else
        let pointsWhereItLands = true
        #endif
        return pointsWhereItLands && !input.pointerMapping.takesTouch(at: point)
    }

    private static let fingerTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
    private static let directTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue),
                                           NSNumber(value: UITouch.TouchType.pencil.rawValue)]

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard !isSelectingManualFocus, !isInFocusTransition else { return }
        let location = recognizer.location(in: self)
        let held = modifiers(of: recognizer)
        if pointsAbsolutely {
            input.moveAbsolute(viewPoint: location, action: .move, modifiers: held)
        }
        input.click(button: .left, clickCount: 1, modifiers: held)
        if isTrackpadSurface && !isPencilTouch { haptics.play(.trackpadClick, at: location) }
    }

    @objc private func handleTwoFingerTap(_ recognizer: UITapGestureRecognizer) {
        guard !isSelectingManualFocus, !isInFocusTransition else { return }
        let held = modifiers(of: recognizer)
        let location = recognizer.location(in: self)
        if pointsAbsolutely {
            guard input.moveAbsolute(viewPoint: location, action: .move, modifiers: held) else { return }
        }
        input.click(button: .right, modifiers: held)
        haptics.play(.secondaryClick, at: location)
    }

    @objc private func handleThreeFingerTap(_ recognizer: UITapGestureRecognizer) {
        guard !isSelectingManualFocus, !isInFocusTransition else { return }
        input.click(button: .middle, modifiers: modifiers(of: recognizer))
        haptics.play(.secondaryClick, at: recognizer.location(in: self))
    }

    private var threeFingerSwipeRecognizer: UIPanGestureRecognizer?
    private var swipeTracker = TrackpadSwipeTracker()

    /// Three-finger swipes belong to the trackpad: in Direct Touch the fingers are on the
    /// picture itself, and with the setting off three fingers do what they always did.
    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        if isSelectingManualFocus { return false }
        guard recognizer === threeFingerSwipeRecognizer else { return super.gestureRecognizerShouldBegin(recognizer) }
        return input.threeFingerSwipes && !pointsAbsolutely
    }

    /// One swipe per drag, once it has gone far enough in one direction (`TrackpadSwipeTracker`).
    /// A three-finger tap never gets here: the pan only begins once the fingers have moved, which
    /// is also what fails the tap.
    @objc private func handleThreeFingerPan(_ recognizer: UIPanGestureRecognizer) {
        guard !isSelectingManualFocus else { return }
        switch recognizer.state {
        case .began:
            swipeTracker = TrackpadSwipeTracker()
            fallthrough
        case .changed:
            let translation = recognizer.translation(in: self)
            if let swipe = swipeTracker.swipe(for: CGSize(width: translation.x, height: translation.y)) {
                input.swipe(swipe)
            }
        default:
            break
        }
    }

    private enum PanAction {
        case relativeMove, directDrag, directScroll, suppressed
    }

    private var panAction: PanAction = .relativeMove
    private var lastPanPoint: CGPoint = .zero

    /// In Direct Touch (or fingers beside a connected pointer), a one-finger swipe scrolls what's
    /// under the finger instead of dragging. Apple Pencil and visionOS look-and-pinch always drag.
    private var scrollsWithOneFinger: Bool {
        #if os(iOS)
        pointsAbsolutely && !isPencilTouch && input.preferences.directTouchOneFingerScroll
        #else
        false
        #endif
    }

    /// A drag that started at the screen's top or bottom edge and hasn't pressed the button yet.
    /// Swiping up for Home or the app switcher, or down for Control Center, starts as an ordinary
    /// touch that iOS cancels once it claims it; pressing at once and letting go on the cancel sent
    /// the computer a click where the swipe began (the integration test's text field). So the press
    /// waits `edgePressDelay`: a swipe the system takes sends nothing.
    private var pendingEdgePress: (point: CGPoint, at: ContinuousClock.Instant)?
    private static let edgePressDelay: Duration = .milliseconds(250)

    /// Within the strip at the top or bottom of the screen where iOS's own swipes start.
    private func startsAtSystemEdge(_ location: CGPoint) -> Bool {
        guard let window else { return false }
        let y = convert(location, to: window).y
        let insets = window.safeAreaInsets
        let zone: CGFloat = 12
        return y <= max(insets.top, 20) + zone || y >= window.bounds.height - max(insets.bottom, 20) - zone
    }

    /// Presses where a held-back edge drag began, once it has lasted long enough to be the person's.
    private func pressPendingEdgeDrag(force: Bool, modifiers held: KeyModifiers) -> Bool {
        guard let pending = pendingEdgePress else { return true }
        guard force || ContinuousClock.now - pending.at >= Self.edgePressDelay else { return false }
        pendingEdgePress = nil
        input.moveAbsolute(viewPoint: pending.point, action: .down, modifiers: held)
        return true
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard !isSelectingManualFocus else { return }
        let held = modifiers(of: recognizer)
        let location = recognizer.location(in: self)
        switch recognizer.state {
        case .began:
            if isInFocusTransition {
                panAction = .suppressed
                return
            }
            lastPanPoint = location
            pendingEdgePress = nil
            if scrollsWithOneFinger {
                panAction = .directScroll
                let translation = recognizer.translation(in: self)
                input.moveAbsolute(viewPoint: location, action: .move, modifiers: held)
                input.touchScroll(translation: CGSize(width: translation.x, height: translation.y),
                                  phase: .began, directManipulation: true, modifiers: held)
            } else if pointsAbsolutely {
                panAction = .directDrag
                if startsAtSystemEdge(location) {
                    pendingEdgePress = (location, .now)
                } else {
                    input.moveAbsolute(viewPoint: location, action: .down, modifiers: held)
                }
            } else {
                panAction = .relativeMove
            }
            updateGestureBusy()
        case .changed:
            switch panAction {
            case .directScroll:
                let translation = CGSize(width: location.x - lastPanPoint.x, height: location.y - lastPanPoint.y)
                lastPanPoint = location
                guard translation != .zero else { return }
                input.touchScroll(translation: translation, phase: .changed, directManipulation: true, modifiers: held)
            case .directDrag:
                guard pressPendingEdgeDrag(force: false, modifiers: held) else { return }
                input.moveAbsolute(viewPoint: location, action: .move, modifiers: held)
            case .relativeMove:
                let translation = CGSize(width: location.x - lastPanPoint.x, height: location.y - lastPanPoint.y)
                input.moveRelative(translation: translation, action: .move, modifiers: held)
                lastPanPoint = location
            case .suppressed:
                break
            }
        case .ended:
            switch panAction {
            case .directScroll:
                let velocity = recognizer.velocity(in: self)
                input.touchScroll(translation: .zero, velocity: CGSize(width: velocity.x, height: velocity.y),
                                  phase: .ended, momentum: .began, directManipulation: true, modifiers: held)
            case .directDrag:
                _ = pressPendingEdgeDrag(force: true, modifiers: held) // a quick drag from the edge that iOS left alone
                input.moveAbsolute(viewPoint: location, action: .up, modifiers: held)
            case .relativeMove, .suppressed:
                break
            }
            panAction = .relativeMove
            updateGestureBusy()
        case .cancelled:
            switch panAction {
            case .directScroll:
                input.touchScroll(translation: .zero, phase: .cancelled, directManipulation: true, modifiers: held)
            case .directDrag:
                // A system gesture took the touch. Nothing pressed yet: nothing to send, so no click.
                // Otherwise let go where the pointer is rather than trusting a touch that's gone.
                if pendingEdgePress != nil {
                    pendingEdgePress = nil
                    panAction = .relativeMove
                    updateGestureBusy()
                    return
                }
                input.release(modifiers: held)
            case .relativeMove, .suppressed:
                break
            }
            panAction = .relativeMove
            updateGestureBusy()
        default:
            break
        }
    }

    /// Trackpad and wheel scrolling. Continuous scrolls carry pixel deltas and gesture phases like
    /// a finger scroll; wheel notches are discrete, so they go over as line deltas with no phase.
    @objc private func handleIndirectScroll(_ recognizer: UIPanGestureRecognizer) {
        guard !isSelectingManualFocus else { return }
        if recognizer.state == .began || recognizer.state == .changed { pointerActivity() }
        guard recognizer !== discreteScrollRecognizer else {
            let translation = recognizer.translation(in: self)
            guard recognizer.state == .changed || recognizer.state == .began else { return }
            recognizer.setTranslation(.zero, in: self)
            let sign: Double = input.naturalScroll ? 1 : -1
            let lines = (x: (translation.x / Self.pointsPerScrollLine) * sign,
                         y: (translation.y / Self.pointsPerScrollLine) * sign)
            guard lines.x != 0 || lines.y != 0 else { return }
            input.scroll(deltaX: lines.x, deltaY: lines.y, phase: .none, continuous: false, modifiers: modifiers(of: recognizer))
            return
        }
        handleScroll(recognizer)
    }

    /// One wheel notch on a Logitech mouse arrives as roughly this much translation.
    private static let pointsPerScrollLine: Double = 10

    @objc private func handleScroll(_ recognizer: UIPanGestureRecognizer) {
        guard !isSelectingManualFocus else { return }
        let held = modifiers(of: recognizer)
        let translation = recognizer.translation(in: self)
        let velocity = recognizer.velocity(in: self)
        switch recognizer.state {
        case .began:
            activeScrollGestures += 1
            updateGestureBusy()
            // Two fingers on the picture in Direct Touch scroll what's under them, as one finger
            // does: the computer scrolls whatever is under its pointer, so it goes there first.
            // Otherwise a tap on a sidebar left the pointer there and the page beside it never
            // scrolled. A trackpad's scroll (no touches here) stays where its pointer is.
            if recognizer.numberOfTouches >= 2, pointsAbsolutely {
                input.moveAbsolute(viewPoint: recognizer.location(in: self), action: .move, modifiers: held)
            }
            input.touchScroll(translation: CGSize(width: translation.x, height: translation.y), phase: .began, modifiers: held)
            recognizer.setTranslation(.zero, in: self)
        case .changed:
            input.touchScroll(translation: CGSize(width: translation.x, height: translation.y), phase: .changed, modifiers: held)
            recognizer.setTranslation(.zero, in: self)
        case .ended:
            activeScrollGestures = max(0, activeScrollGestures - 1)
            updateGestureBusy()
            input.touchScroll(translation: .zero, velocity: CGSize(width: velocity.x, height: velocity.y),
                              phase: .ended, momentum: .began, modifiers: held)
        case .cancelled:
            activeScrollGestures = max(0, activeScrollGestures - 1)
            updateGestureBusy()
            input.touchScroll(translation: .zero, phase: .cancelled, modifiers: held)
        default:
            break
        }
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard !isSelectingManualFocus else { return }
        let held = modifiers(of: recognizer)
        let location = recognizer.location(in: self)
        #if os(visionOS)
        // A held pinch is visionOS's secondary action, and there's no two-finger tap, so it's the
        // right-click. Pinch and drag still drags, through the pan recognizer.
        if recognizer.state == .began {
            guard !isInFocusTransition else { return }
            input.moveAbsolute(viewPoint: location, action: .move, modifiers: held)
            input.click(button: .right, modifiers: held)
        }
        #else
        // Settings → Controls → Touch and Hold. Secondary Click clicks once and ignores the rest
        // of the hold; Drag holds the button down until the finger lifts, so a hold that never
        // moves is still a click.
        if input.preferences.touchAndHold == .secondaryClick {
            guard recognizer.state == .began, !isInFocusTransition else { return }
            if pointsAbsolutely { input.moveAbsolute(viewPoint: location, action: .move, modifiers: held) }
            input.click(button: .right, modifiers: held)
            haptics.play(.secondaryClick, at: location)
            return
        }
        switch recognizer.state {
        case .began:
            guard !isInFocusTransition else { return }
            activeLongPress = true
            updateGestureBusy()
            lastHoldPoint = location
            if pointsAbsolutely {
                input.moveAbsolute(viewPoint: location, action: .down, modifiers: held)
            } else {
                input.press(button: .left, modifiers: held) // picked up where the pointer is
            }
            haptics.play(.press, at: location) // the hold was recognized: grabbed
        case .changed:
            guard activeLongPress else { return }
            if pointsAbsolutely {
                input.moveAbsolute(viewPoint: location, action: .move, modifiers: held)
            } else {
                input.moveRelative(translation: CGSize(width: location.x - lastHoldPoint.x, height: location.y - lastHoldPoint.y),
                                   modifiers: held)
                lastHoldPoint = location
            }
        case .ended:
            guard activeLongPress else { return }
            activeLongPress = false
            updateGestureBusy()
            if pointsAbsolutely {
                input.moveAbsolute(viewPoint: location, action: .up, modifiers: held)
            } else {
                input.release(modifiers: held)
            }
        case .cancelled:
            guard activeLongPress else { return }
            activeLongPress = false
            updateGestureBusy()
            input.release(modifiers: held)
        default:
            break
        }
        #endif
    }

    /// Where the finger was at the last step of a Touch and Hold drag (trackpad fingers).
    private var lastHoldPoint: CGPoint = .zero

    // MARK: Pointer (Magic Keyboard trackpad / Bluetooth mouse)

    private var discreteScrollRecognizer: UIPanGestureRecognizer?
    private var indirectScrollRecognizers: [UIPanGestureRecognizer] = []

    /// A mouse read through GameController owns the wheel (`GameControllerMouse`), so the view's
    /// own wheel scrolling stands aside and nothing scrolls twice.
    var mouseReadElsewhere = false {
        didSet { indirectScrollRecognizers.forEach { $0.isEnabled = !mouseReadElsewhere } }
    }
    /// Told when the view joins or leaves a window (the deck's mouse reader follows the scene's
    /// pointer lock).
    var onWindowChange: ((UIWindow?) -> Void)?
    private var lastButtonMask: UIEvent.ButtonMask = []

    /// Buttons UIKit actually delivers to third-party apps. Side buttons (4 and 5) never arrive
    /// through `buttonMask`, so they aren't listed.
    private static let pointerButtons: [(PointerButton, UIEvent.ButtonMask)] = [
        (.left, .primary), (.right, .secondary), (.middle, .button(3)),
    ]

    private func setupPointer() {
        let interaction = UIPointerInteraction(delegate: self)
        addInteraction(interaction)
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover))
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        addGestureRecognizer(hover)

        // Apple Pencil Pro hovers too, and following it means the Mac's pointer is already where
        // you're about to tap.
        let pencilHover = UIHoverGestureRecognizer(target: self, action: #selector(handlePencilHover))
        pencilHover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        addGestureRecognizer(pencilHover)
    }

    private func endPencilHoverImmediately() {
        pencilHoverEnd?.cancel()
        pencilHoverEnd = nil
        input.isPencilHovering = false
        if stylusEnabled, isPencilStylusHoverActive {
            isPencilStylusHoverActive = false
            stylusLeave?.cancel()
            stylusLeave = nil
            let point = lastPencilHoverLocation ?? input.cursorPoint
            input.stylus(viewPoint: point, phase: .leave, pressure: 0, altitude: .pi / 2, azimuth: 0, modifiers: modifiersWithoutEvent)
        }
        lastPencilHoverLocation = nil
    }

    @objc private func handlePencilHover(_ recognizer: UIHoverGestureRecognizer) {
        guard !isSelectingManualFocus else { return }
        let held = modifiers(of: recognizer)
        guard pencilHoverMovesPointer else { return }
        // The pointer shows while the Pencil hovers, and for a moment after, so it doesn't blink
        // out at every stroke's touch-down.
        let location = recognizer.location(in: self)
        switch recognizer.state {
        case .began, .changed:
            pencilHoverEnd?.cancel()
            lastPencilHoverLocation = location
            input.isPencilHovering = true
        case .ended, .cancelled, .failed:
            pencilHoverEnd?.cancel()
            lastPencilHoverLocation = nil
            let end = DispatchWorkItem { [weak self] in self?.input.isPencilHovering = false }
            pencilHoverEnd = end
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: end)
        default:
            break
        }
        if stylusEnabled {
            switch recognizer.state {
            case .began, .changed:
                stylusLeave?.cancel()
                isPencilStylusHoverActive = true
                input.stylus(viewPoint: location, phase: .hover, pressure: 0, altitude: recognizer.altitudeAngle,
                             azimuth: recognizer.azimuthAngle(in: self), modifiers: held)
            case .ended, .cancelled:
                // Out of range, or about to touch down (a touch follows at once and cancels this).
                isPencilStylusHoverActive = false
                scheduleStylusLeave(at: location)
            default:
                break
            }
            return
        }
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        input.moveAbsolute(viewPoint: location, action: .move, modifiers: held)
    }

    /// Sends every coalesced Pencil sample on pen-down motion so drawing strokes keep Apple
    /// Pencil's full 240 Hz fidelity.
    private func sendStylus(_ touch: UITouch, phase: StylusPhase, event: UIEvent?) {
        let held = modifiers(of: event)
        stylusLeave?.cancel()
        if phase == .down { isPencilStylusHoverActive = false }
        let samples = phase == .move ? (event?.coalescedTouches(for: touch) ?? [touch]) : [touch]
        for sample in samples {
            let pressure = sample.maximumPossibleForce > 0 ? Double(sample.force / sample.maximumPossibleForce) : (phase == .up ? 0 : 0.5)
            input.stylus(viewPoint: sample.location(in: self), phase: phase, pressure: min(max(pressure, 0), 1), altitude: sample.altitudeAngle,
                         azimuth: sample.azimuthAngle(in: self), clickCount: touch.tapCount, modifiers: held)
        }
    }

    private func scheduleStylusLeave(at location: CGPoint) {
        stylusLeave?.cancel()
        let leave = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.input.stylus(viewPoint: location, phase: .leave, pressure: 0, altitude: .pi / 2, azimuth: 0, modifiers: self.modifiersWithoutEvent)
        }
        stylusLeave = leave
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: leave)
    }

    /// A trackpad or mouse always positions the Mac's pointer absolutely — you can see where the
    /// iPad's pointer is, so a relative mapping would only fight you. The touch mode setting is
    /// about fingers.
    ///
    /// Only `began` and `changed` carry a position. iPadOS ends the hover as soon as the pointer
    /// leaves the view, and it takes the pointer at a screen edge (the Dock, the menu bar) the
    /// moment you push against it; the end reports (0, 0). Following it threw the Mac's pointer
    /// to its top-left corner, so pushing to the bottom never showed the Mac's Dock. The Mac's
    /// pointer stays where the iPad's pointer left, which at an edge is on that edge.
    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        guard !isSelectingManualFocus else { return }
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        guard lastButtonMask.isEmpty else { return } // a drag is in progress; touchesMoved owns it
        pointerActivity()
        input.moveAbsolute(viewPoint: recognizer.location(in: self), action: .move, modifiers: modifiers(of: recognizer))
    }

    private func isEligibleManualFocusTouch(_ touch: UITouch) -> Bool {
        touch.type == .direct || touch.type == .pencil || touch.type == .indirectPointer
    }

    private func consumeManualFocusTouchesBegan(_ touches: Set<UITouch>) -> Set<UITouch> {
        guard isSelectingManualFocus else { return touches }
        for touch in touches {
            let key = ObjectIdentifier(touch)
            consumedManualFocusTouches.insert(key)
            if manualFocusTouchID == nil, isEligibleManualFocusTouch(touch) {
                manualFocusTouchID = key
            }
        }
        return []
    }

    private func consumeManualFocusTouchesMoved(_ touches: Set<UITouch>) -> Set<UITouch> {
        if isSelectingManualFocus {
            for touch in touches { consumedManualFocusTouches.insert(ObjectIdentifier(touch)) }
            return []
        }
        return touches.filter { !consumedManualFocusTouches.contains(ObjectIdentifier($0)) }
    }

    private func consumeManualFocusTouchesEnded(_ touches: Set<UITouch>) -> Set<UITouch> {
        var remaining: Set<UITouch> = []
        for touch in touches {
            let key = ObjectIdentifier(touch)
            let wasConsumed = consumedManualFocusTouches.remove(key) != nil
            if isSelectingManualFocus || wasConsumed {
                if manualFocusTouchID == key {
                    manualFocusTouchID = nil
                    let location = touch.location(in: self)
                    if let displayPoint = input.pointerMapping.displayPoint(forViewPoint: location) {
                        onManualFocusTap?(displayPoint)
                    }
                    // Even when coordinate conversion fails, stay consumed and never fall through to a remote click.
                }
                continue
            }
            remaining.insert(touch)
        }
        return remaining
    }

    private func consumeManualFocusTouchesCancelled(_ touches: Set<UITouch>) -> Set<UITouch> {
        var remaining: Set<UITouch> = []
        for touch in touches {
            let key = ObjectIdentifier(touch)
            let wasConsumed = consumedManualFocusTouches.remove(key) != nil
            if manualFocusTouchID == key { manualFocusTouchID = nil }
            if isSelectingManualFocus || wasConsumed { continue }
            remaining.insert(touch)
        }
        return remaining
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if isSelectingManualFocus {
            _ = consumeManualFocusTouchesBegan(touches)
            return
        }
        let held = modifiers(of: event)
        #if os(iOS)
        let afterTrafficLights = handleTrafficLightsBegan(touches)
        guard !afterTrafficLights.isEmpty else { updateGestureBusy(); return }
        let touches = fingersBegan(afterTrafficLights)
        guard !touches.isEmpty else { updateGestureBusy(); return }
        #endif
        if stylusEnabled, let pencil = touches.first(where: { $0.type == .pencil }) {
            if !isInFocusTransition {
                activePencilStroke = true
                updateGestureBusy()
                sendStylus(pencil, phase: .down, event: event)
            }
            if touches.count == 1 { return }
        }
        guard let touch = touches.first(where: { $0.type == .indirectPointer }), let event else {
            if touches.contains(where: { $0.type == .pencil }) { isPencilTouch = true }
            haptics.prepare() // it may become a long press or a multi-finger tap
            super.touchesBegan(touches, with: event)
            updateGestureBusy()
            return
        }
        pointerActivity()
        updateButtons(mask: event.buttonMask, touch: touch, modifiers: held)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        var touches = consumeManualFocusTouchesMoved(touches)
        guard !touches.isEmpty else { return }
        let held = modifiers(of: event)
        #if os(iOS)
        let afterTrafficLights = handleTrafficLightsMoved(touches)
        guard !afterTrafficLights.isEmpty else { return }
        touches = fingersMoved(afterTrafficLights)
        guard !touches.isEmpty else { return }
        #endif
        if stylusEnabled, let pencil = touches.first(where: { $0.type == .pencil }) {
            if activePencilStroke {
                sendStylus(pencil, phase: .move, event: event)
            }
            if touches.count == 1 { return }
        }
        guard let touch = touches.first(where: { $0.type == .indirectPointer }), let event else {
            super.touchesMoved(touches, with: event)
            return
        }
        pointerActivity()
        updateButtons(mask: event.buttonMask, touch: touch, modifiers: held)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        var touches = consumeManualFocusTouchesEnded(touches)
        guard !touches.isEmpty else { updateGestureBusy(); return }
        let held = modifiers(of: event)
        #if os(iOS)
        let afterTrafficLights = handleTrafficLightsEnded(touches)
        guard !afterTrafficLights.isEmpty else { updateGestureBusy(); return }
        touches = fingersEnded(afterTrafficLights)
        guard !touches.isEmpty else { updateGestureBusy(); return }
        #endif
        if stylusEnabled, let pencil = touches.first(where: { $0.type == .pencil }) {
            if activePencilStroke {
                activePencilStroke = false
                sendStylus(pencil, phase: .up, event: event)
                scheduleStylusLeave(at: pencil.location(in: self))
                updateGestureBusy()
            }
            if touches.count == 1 { return }
        }
        guard let touch = touches.first(where: { $0.type == .indirectPointer }) else {
            // Cleared after the gesture recognizers have run, so the whole stroke stays absolute.
            if touches.contains(where: { $0.type == .pencil }) {
                DispatchQueue.main.async { self.isPencilTouch = false }
            }
            super.touchesEnded(touches, with: event)
            updateGestureBusy()
            return
        }

        // An indirect-pointer touch runs from the first button press to the last release, and iOS
        // still reports the released button in the mask here — so treat the end as "nothing held".
        updateButtons(mask: [], touch: touch, modifiers: held)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        var touches = consumeManualFocusTouchesCancelled(touches)
        guard !touches.isEmpty else { updateGestureBusy(); return }
        let held = modifiers(of: event)
        #if os(iOS)
        let afterTrafficLights = handleTrafficLightsCancelled(touches)
        guard !afterTrafficLights.isEmpty else { updateGestureBusy(); return }
        touches = fingersCancelled(afterTrafficLights)
        guard !touches.isEmpty else { updateGestureBusy(); return }
        #endif
        if stylusEnabled, let pencil = touches.first(where: { $0.type == .pencil }) {
            if activePencilStroke {
                activePencilStroke = false
                // A system gesture took the stroke: lift where it was, then leave.
                sendStylus(pencil, phase: .up, event: event)
                input.stylus(viewPoint: pencil.location(in: self), phase: .leave, pressure: 0, altitude: .pi / 2, azimuth: 0, modifiers: held)
                updateGestureBusy()
            }
            if touches.count == 1 { return }
        }
        guard let touch = touches.first(where: { $0.type == .indirectPointer }) else {
            if touches.contains(where: { $0.type == .pencil }) {
                DispatchQueue.main.async { self.isPencilTouch = false }
            }
            super.touchesCancelled(touches, with: event)
            updateGestureBusy()
            return
        }

        updateButtons(mask: [], touch: touch, modifiers: held)
    }

    /// Moves the pointer, then emits a down or up for every button whose state changed. Motion with
    /// a button held only arrives here, which is what makes right- and middle-button drags work.
    private func updateButtons(mask: UIEvent.ButtonMask, touch: UITouch, modifiers held: KeyModifiers) {
        guard !isTrackpadSurface else { return } // a mouse points at the picture, not at the pad
        let location = touch.location(in: self)
        let clickCount = max(1, touch.tapCount)
        let transitioningDown = !mask.subtracting(lastButtonMask).isEmpty
        if isInFocusTransition && transitioningDown {
            // Suppress new button presses mid-transition while still honoring releases.
            let filtered = lastButtonMask.intersection(mask)
            for (button, flag) in Self.pointerButtons {
                let wasDown = lastButtonMask.contains(flag)
                let isDown = filtered.contains(flag)
                guard wasDown != isDown else { continue }
                if input.sendsShortcut(for: button, isDown: isDown) { continue }
                input.moveAbsolute(viewPoint: location, action: .up, button: button, clickCount: clickCount, modifiers: held)
            }
            lastButtonMask = filtered
            updateGestureBusy()
            return
        }
        input.moveAbsolute(viewPoint: location, action: .move, button: .left, clickCount: 1, modifiers: held)
        for (button, flag) in Self.pointerButtons {
            let isDown = mask.contains(flag)
            let wasDown = lastButtonMask.contains(flag)
            guard isDown != wasDown else { continue }
            // A middle button Settings gave a shortcut taps it once and sends no click.
            if input.sendsShortcut(for: button, isDown: isDown) { continue }
            input.moveAbsolute(viewPoint: location, action: isDown ? .down : .up,
                               button: button, clickCount: clickCount, modifiers: held)
        }
        lastButtonMask = mask
        updateGestureBusy()
    }

    #if os(iOS)
    /// A mouse's side buttons: iPadOS never puts them in `buttonMask`, but GameController reports
    /// them as the mouse's auxiliary buttons (the first is back, the second forward, on the mice
    /// checked so far). They press where the pointer already is, or send what Settings gave them.
    private var sideButtons: MouseSideButtons?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?(window)
        watchHardwareKeyboard()
        if window == nil {
            cancelFingerTouches()
            cancelTrafficLights()
        }
        guard !isTrackpadSurface else { return }
        if window == nil {
            sideButtons = nil
        } else if sideButtons == nil {
            sideButtons = MouseSideButtons { [weak self] button, isDown in self?.sideButton(button, isDown: isDown) }
        }
    }

    private func sideButton(_ button: PointerButton, isDown: Bool) {
        guard !isSelectingManualFocus else { return }
        if isDown && isInFocusTransition { return }
        if isDown { pointerActivity() }
        if input.sendsShortcut(for: button, isDown: isDown) { return }
        if isDown { input.press(button: button, modifiers: modifiersWithoutEvent) } else { input.release(button: button, modifiers: modifiersWithoutEvent) }
    }

    // MARK: Enlarged traffic-lights bubble (Direct Touch)

    private var currentTrafficLightsInsets: TrafficLightsInsets {
        TrafficLightsInsets(top: safeAreaInsets.top, leading: safeAreaInsets.left,
                            bottom: safeAreaInsets.bottom, trailing: safeAreaInsets.right)
    }

    private func claimTrafficLightIfNeeded(_ touch: UITouch) -> Bool {
        guard !isTrackpadSurface, !isFrozen, !isSelectingManualFocus, !isInFocusTransition, touch.type == .direct else { return false }
        let key = ObjectIdentifier(touch)
        if claimedTrafficLightTouchID == key { return true }
        guard claimedTrafficLightTouchID == nil else { return false }
        guard windowButtonsActive || (trafficLights.state != nil && trafficLights.state?.isTrackingSlide == false) else {
            return false
        }
        // Only intercept single-finger starts outside system-edge swipe zones.
        let otherActive = activeDirectTouches.contains { $0 != key }
        guard !otherActive, fingerTouches.isEmpty else { return false }
        let point = touch.location(in: self)
        guard !startsAtSystemEdge(point) else { return false }
        let decision = trafficLights.begin(
            at: point,
            snapshot: windowButtonsActive ? windowButtonsSnapshot : nil,
            activeDisplayID: activeDisplayID,
            mapping: input.pointerMapping,
            viewport: bounds,
            safeInsets: currentTrafficLightsInsets
        )
        switch decision {
        case .none:
            return false
        case .opened(let bubble):
            claimedTrafficLightTouchID = key
            claimedTrafficLightBegan = (
                key: key,
                point: point,
                atSystemEdge: startsAtSystemEdge(point)
            )
            claimedTrafficLightSampleTimeMicros = Self.sampleTimeMicros(for: [touch])
            Self.inputLog.info("traffic lights claimed (opened)")
            haptics.prepare()
            onTrafficLightsBubbleChange?(bubble)
            return true
        case .updated(let bubble, _):
            claimedTrafficLightTouchID = key
            onTrafficLightsBubbleChange?(bubble)
            return true
        case .perform(let action):
            claimedTrafficLightTouchID = key
            Self.inputLog.info("traffic lights action performed")
            onTrafficLightsBubbleChange?(nil)
            onWindowButtonAction?(action)
            return true
        case .dismissed:
            claimedTrafficLightTouchID = key
            Self.inputLog.info("traffic lights dismissed")
            onTrafficLightsBubbleChange?(nil)
            return true
        case .leftOpen(let bubble):
            claimedTrafficLightTouchID = key
            onTrafficLightsBubbleChange?(bubble)
            return true
        }
    }

    private func handleTrafficLightsBegan(_ touches: Set<UITouch>) -> Set<UITouch> {
        let direct = touches.filter { $0.type == .direct }
        guard !direct.isEmpty else { return touches }
        var remaining = touches
        let hadActiveDirect = !activeDirectTouches.isEmpty

        if let claimed = claimedTrafficLightTouchID {
            let newOther = direct.filter { ObjectIdentifier($0) != claimed }
            if !newOther.isEmpty {
                // A second finger landed: cancel the active traffic-lights tracking/bubble immediately.
                // If the first finger was only tentatively claimed (no deliberate slide/release yet),
                // forward BOTH touches (preserving original contact IDs and positions) directly to
                // `FingerTouches` instead of swallowing them.
                let wasTentative = trafficLights.state?.isTrackingSlide == true && !trafficLights.hasSlidDeliberately
                let firstFinger = claimedTrafficLightBegan
                let firstSampleTime = claimedTrafficLightSampleTimeMicros
                cancelTrafficLights()
                if takesFingersAsTouches, wasTentative {
                    var replayBegan: [(key: FingerTouches.Key, point: CGPoint, atSystemEdge: Bool)] = []
                    if let firstFinger,
                       !direct.contains(where: { ObjectIdentifier($0) == firstFinger.key }),
                       !isDirectPointAwayFromPicture(firstFinger.point) {
                        replayBegan.append(firstFinger)
                        activeDirectTouches.insert(firstFinger.key)
                    }
                    for touch in direct {
                        let key = ObjectIdentifier(touch)
                        activeDirectTouches.insert(key)
                        guard !touchStartsAwayFromPicture(touch) else { continue }
                        let point = touch.location(in: self)
                        replayBegan.append((
                            key: key,
                            point: point,
                            atSystemEdge: startsAtSystemEdge(point)
                        ))
                    }
                    if !replayBegan.isEmpty {
                        Self.inputLog.info("traffic lights tentative claim replayed as \(replayBegan.count, privacy: .public) touch(es)")
                        let sampleTime = Self.sampleTimeMicros(for: direct) ?? firstSampleTime
                        sendFingers(fingerTouches.update(began: replayBegan), sampleTimeMicros: sampleTime)
                        if fingerTouches.hasHeldFingers { scheduleHeldFingerRelease() }
                    }
                    return touches.subtracting(direct)
                }
                for touch in direct { activeDirectTouches.insert(ObjectIdentifier(touch)) }
                return touches
            }
            for touch in direct where ObjectIdentifier(touch) == claimed {
                remaining.remove(touch)
                activeDirectTouches.insert(claimed)
            }
            return remaining
        }

        if !hadActiveDirect, direct.count == 1, let single = direct.first, claimTrafficLightIfNeeded(single) {
            activeDirectTouches.insert(ObjectIdentifier(single))
            remaining.remove(single)
            return remaining
        }

        if trafficLights.state != nil {
            cancelTrafficLights()
        }
        for touch in direct { activeDirectTouches.insert(ObjectIdentifier(touch)) }
        return remaining
    }

    private func handleTrafficLightsMoved(_ touches: Set<UITouch>) -> Set<UITouch> {
        guard let claimed = claimedTrafficLightTouchID,
              let touch = touches.first(where: { ObjectIdentifier($0) == claimed }) else {
            return touches
        }
        let point = touch.location(in: self)
        switch trafficLights.move(to: point) {
        case .updated(let bubble, let highlightedChanged):
            if highlightedChanged, bubble.highlightedButton != nil {
                haptics.play(.changeApplied, at: point)
            }
            onTrafficLightsBubbleChange?(bubble)
        default:
            break
        }
        return touches.subtracting([touch])
    }

    private func handleTrafficLightsEnded(_ touches: Set<UITouch>) -> Set<UITouch> {
        for touch in touches where touch.type == .direct {
            activeDirectTouches.remove(ObjectIdentifier(touch))
        }
        guard let claimed = claimedTrafficLightTouchID,
              let touch = touches.first(where: { ObjectIdentifier($0) == claimed }) else {
            return touches
        }
        claimedTrafficLightTouchID = nil
        claimedTrafficLightBegan = nil
        claimedTrafficLightSampleTimeMicros = nil
        let point = touch.location(in: self)
        switch trafficLights.end(at: point) {
        case .perform(let action):
            onTrafficLightsBubbleChange?(nil)
            onWindowButtonAction?(action)
        case .leftOpen(let bubble):
            onTrafficLightsBubbleChange?(bubble)
        case .dismissed:
            onTrafficLightsBubbleChange?(nil)
        default:
            break
        }
        return touches.subtracting([touch])
    }

    private func handleTrafficLightsCancelled(_ touches: Set<UITouch>) -> Set<UITouch> {
        for touch in touches where touch.type == .direct {
            activeDirectTouches.remove(ObjectIdentifier(touch))
        }
        guard let claimed = claimedTrafficLightTouchID,
              let touch = touches.first(where: { ObjectIdentifier($0) == claimed }) else {
            return touches
        }
        claimedTrafficLightTouchID = nil
        claimedTrafficLightBegan = nil
        claimedTrafficLightSampleTimeMicros = nil
        _ = trafficLights.cancel()
        Self.inputLog.info("traffic lights cancelled by system")
        onTrafficLightsBubbleChange?(nil)
        return touches.subtracting([touch])
    }

    private func cancelTrafficLights() {
        claimedTrafficLightTouchID = nil
        claimedTrafficLightBegan = nil
        claimedTrafficLightSampleTimeMicros = nil
        activeDirectTouches.removeAll()
        if trafficLights.state != nil {
            _ = trafficLights.cancel()
            Self.inputLog.info("traffic lights cancelled")
            onTrafficLightsBubbleChange?(nil)
        }
    }

    // MARK: Fingers as touches (Mac Touchscreen)

    private static func sampleTimeMicros(for touches: Set<UITouch>) -> UInt64? {
        guard let latest = touches.map(\.timestamp).max(), latest > 0 else { return nil }
        return UInt64((latest * 1_000_000).rounded())
    }

    /// Fingers landing while they go to the computer as real touches; returns the touches left for
    /// the usual paths. A finger that lands away from the picture does nothing, as in Direct Touch.
    private func fingersBegan(_ touches: Set<UITouch>) -> Set<UITouch> {
        guard takesFingersAsTouches, !isSelectingManualFocus else { return touches }
        let fingers = touches.filter { $0.type == .direct }
        guard !fingers.isEmpty else { return touches }
        if isInFocusTransition && fingerTouches.isEmpty {
            return touches.subtracting(fingers)
        }
        let filtered = fingers.filter { !touchStartsAwayFromPicture($0) }
        let began = filtered.map { touch -> (key: FingerTouches.Key, point: CGPoint, atSystemEdge: Bool) in
            let point = touch.location(in: self)
            return (ObjectIdentifier(touch), point, startsAtSystemEdge(point))
        }
        guard !began.isEmpty else { return touches.subtracting(fingers) }
        let sampleTime = Self.sampleTimeMicros(for: filtered)
        sendFingers(fingerTouches.update(began: began), sampleTimeMicros: sampleTime)
        if fingerTouches.hasHeldFingers { scheduleHeldFingerRelease() }
        return touches.subtracting(fingers)
    }

    private func fingersMoved(_ touches: Set<UITouch>) -> Set<UITouch> {
        let fingers = touches.filter { fingerTouches.tracks(ObjectIdentifier($0)) }
        guard !fingers.isEmpty else { return touches }
        let sampleTime = Self.sampleTimeMicros(for: fingers)
        let moved = fingers.map { (key: ObjectIdentifier($0), point: $0.location(in: self)) }
        sendFingers(fingerTouches.update(moved: moved), sampleTimeMicros: sampleTime)
        return touches.subtracting(fingers)
    }

    private func fingersEnded(_ touches: Set<UITouch>) -> Set<UITouch> {
        let fingers = touches.filter { fingerTouches.tracks(ObjectIdentifier($0)) }
        guard !fingers.isEmpty else { return touches }
        let sampleTime = Self.sampleTimeMicros(for: fingers)
        let ended = fingers.map { (key: ObjectIdentifier($0), point: $0.location(in: self)) }
        sendFingers(fingerTouches.update(ended: ended), sampleTimeMicros: sampleTime)
        return touches.subtracting(fingers)
    }

    /// A system gesture took them: the host lets go without a tap.
    private func fingersCancelled(_ touches: Set<UITouch>) -> Set<UITouch> {
        let fingers = touches.filter { fingerTouches.tracks(ObjectIdentifier($0)) }
        guard !fingers.isEmpty else { return touches }
        let hadHeld = fingerTouches.hasHeldFingers
        let sampleTime = Self.sampleTimeMicros(for: fingers)
        let cancelled = fingers.map { ObjectIdentifier($0) }
        let events = fingerTouches.update(cancelled: cancelled)
        if hadHeld && !fingerTouches.hasHeldFingers {
            Self.inputLog.info("edge-hold finger cancelled before release (count=\(fingers.count, privacy: .public))")
        }
        sendFingers(events, sampleTimeMicros: sampleTime)
        return touches.subtracting(fingers)
    }

    /// Every finger the host still has, cancelled: the view left the screen, something came in
    /// front of the session, or the host stopped taking touches.
    private func cancelFingerTouches() {
        let hadHeld = fingerTouches.hasHeldFingers
        heldFingerRelease?.cancel()
        let events = fingerTouches.cancelAll()
        if hadHeld {
            Self.inputLog.info("edge-hold fingers cancelled on teardown")
        }
        sendFingers(events)
    }

    private func scheduleHeldFingerRelease() {
        heldFingerRelease?.cancel()
        let release = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let events = self.fingerTouches.releaseHeld()
            if !events.isEmpty {
                Self.inputLog.info("edge-hold finger released to host")
            }
            self.sendFingers(events)
        }
        heldFingerRelease = release
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26, execute: release)
    }

    private func sendFingers(_ events: [[FingerTouches.Contact]], sampleTimeMicros: UInt64? = nil) {
        for contacts in events where !contacts.isEmpty {
            input.touch(contacts, modifiers: modifiersWithoutEvent, sampleTimeMicros: sampleTimeMicros)
        }
    }
    #endif

    // MARK: Hardware keyboard

    #if os(iOS)
    /// The shortcuts that never reach `pressesBegan` in a SwiftUI app on an iPad, though a plain UIKit
    /// app there gets them. Found by pressing every chord on an iPad with iPadOS 27: the Find and Format
    /// shortcuts, ⌘, for Settings, and the ones for tabs. Of these, only ⌘, is in the menus an app can
    /// read (`buildMenu(with:)`). They name a US layout's keys. With a German
    /// one, where + has its own key, UIKit moves ⇧⌘= to ⌘+ on iPadOS 27 but not on 26 (simulators).
    private static let keptShortcuts: [(input: String, modifiers: UIKeyModifierFlags)] = [
        ("b", .command), ("i", .command), ("u", .command), ("-", .command), ("=", [.command, .shift]),
        ("f", .command), ("f", [.command, .alternate]), ("g", .command), ("g", [.command, .shift]), ("e", .command),
        (",", .command), ("[", [.command, .shift]), ("]", [.command, .shift]), ("\\", [.command, .shift]),
    ]

    /// Claims those keys. That alone sends them to `pressesBegan`, down and up, like any other key; the
    /// command itself doesn't fire, since UIKit runs it only for a press this view passes on, so no key
    /// goes out twice. UIKit asks only the
    /// responders a key would go to, and that is this view too while nothing is first responder.
    override var keyCommands: [UIKeyCommand]? {
        guard SessionKeyboardGate.isInFront(self), !MacHostedIPadApp.isRunning else { return super.keyCommands }
        return Self.keptShortcuts.map { shortcut in
            let command = UIKeyCommand(input: shortcut.input, modifierFlags: shortcut.modifiers, action: #selector(keptShortcutClaimed))
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
    }

    @objc private func keptShortcutClaimed() {}
    #endif

    /// Keys sent down to the computer and not yet up, by HID usage.
    private var heldKeyUsages: Set<UInt16> = []
    /// Keys Casement kept for itself (⌃⌥⌘S): their release isn't sent either.
    private var keptKeyUsages: Set<UInt16> = []

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard !isSelectingManualFocus else { return }
        // Something in front of the session that didn't take the keyboard: keys are for it.
        guard SessionKeyboardGate.isInFront(self) else {
            _ = resignFirstResponder()
            return
        }
        var handled = false
        for press in Self.sortedPresses(presses, modifiersFirst: true) {
            guard let key = press.key else { continue }
            let held = modifiers(of: key)
            let usage = UInt16(key.keyCode.rawValue)
            if let onSelectTextShortcut, Self.isSelectTextChord(key) {
                keptKeyUsages.insert(usage)
                onSelectTextShortcut()
                handled = true
                continue
            }
            heldKeyUsages.insert(usage)
            input.key(hidUsage: usage, isDown: true, modifiers: held)
            // Modifier downs can still turn into a local chord such as Select Text.
            if let onHardwareInput, !KeyboardModifiers.isModifierUsage(usage), HIDKeyMap.virtualKey(forHIDUsage: usage) != nil {
                onHardwareInput()
            }
            handled = true
        }
        if !handled { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard !isSelectingManualFocus else { return }
        var handled = false
        for press in Self.sortedPresses(presses, modifiersFirst: false) {
            guard let key = press.key else { continue }
            let held = modifiers(of: key)
            let usage = UInt16(key.keyCode.rawValue)
            if keptKeyUsages.remove(usage) != nil {
                handled = true
                continue
            }
            // A key that went down while something else was in front never reached the computer.
            guard heldKeyUsages.remove(usage) != nil || SessionKeyboardGate.isInFront(self) else { continue }
            input.key(hidUsage: usage, isDown: false, modifiers: held)
            handled = true
        }
        if !handled { super.pressesEnded(presses, with: event) }
    }

    private static func sortedPresses(_ presses: Set<UIPress>, modifiersFirst: Bool) -> [UIPress] {
        presses.sorted { lhs, rhs in
            let lhsIsMod = lhs.key.map { KeyboardModifiers.isModifierUsage(UInt16($0.keyCode.rawValue)) } ?? false
            let rhsIsMod = rhs.key.map { KeyboardModifiers.isModifierUsage(UInt16($0.keyCode.rawValue)) } ?? false
            if lhsIsMod != rhsIsMod { return modifiersFirst ? lhsIsMod : !lhsIsMod }
            return (lhs.key?.keyCode.rawValue ?? 0) < (rhs.key?.keyCode.rawValue ?? 0)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        releaseHeldKeys()
        super.pressesCancelled(presses, with: event)
    }

    /// ⌃⌥⌘S, Select Text: Casement's own session shortcuts all hold ⌃⌥⌘ (the Mac client's menu bar),
    /// and S is free there.
    static func isSelectTextChord(_ key: UIKey) -> Bool {
        key.keyCode == .keyboardS && key.modifierFlags.intersection([.control, .alternate, .command, .shift]) == [.control, .alternate, .command]
    }

    /// Lets go on the computer of every key this view sent down, modifiers included.
    private func releaseHeldKeys() {
        for usage in heldKeyUsages.sorted() { input.key(hidUsage: usage, isDown: false, modifiers: []) }
        heldKeyUsages.removeAll()
        keyboardModifiers.reset()
        input.releaseRemappedKeys()
    }

    override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses {
            if let key = press.key { _ = modifiers(of: key) }
        }
    }

    /// Sets modifiers held by the on-screen modifier strip; combined with hardware modifiers.
    func setStickyModifiers(_ modifiers: KeyModifiers) {
        stickyModifiers = modifiers
    }

    /// What goes with a key: the modifiers UIKit reported on it.
    private func modifiers(of key: UIKey) -> KeyModifiers {
        sent(keyboardModifiers.key(KeyboardModifiers.modifiers(uiKitFlags: key.modifierFlags.rawValue)))
    }
}

extension RemoteInteractionView: UIGestureRecognizerDelegate {
    private func isMultiTouchRecognizer(_ recognizer: UIGestureRecognizer) -> Bool {
        if let tap = recognizer as? UITapGestureRecognizer { return tap.numberOfTouchesRequired > 1 }
        if let pan = recognizer as? UIPanGestureRecognizer { return pan.minimumNumberOfTouches > 1 }
        return false
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if isSelectingManualFocus { return false }
        if touch.type == .direct, takesFingersAsTouches, fingerRecognizers.contains(where: { $0 === recognizer }) { return false }
        if pictureTouchRecognizers.contains(where: { $0 === recognizer }), touchStartsAwayFromPicture(touch) { return false }
        #if os(iOS)
        if touch.type == .direct {
            if let claimed = claimedTrafficLightTouchID, ObjectIdentifier(touch) != claimed {
                cancelTrafficLights()
                return true
            }
            if !isMultiTouchRecognizer(recognizer), claimTrafficLightIfNeeded(touch) {
                return false
            }
        }
        #endif
        return true
    }
}

extension RemoteInteractionView: UIPointerInteractionDelegate {
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        .hidden()
    }
}

#if !os(visionOS)
extension RemoteInteractionView: UIPencilInteractionDelegate {
    /// Both gestures report several phases; act once, on the end, so a squeeze doesn't fire twice.
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard squeeze.phase == .ended else { return }
        perform(pencilSqueezeAction, at: squeeze.hoverPose?.location)
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        perform(pencilDoubleTapAction, at: tap.hoverPose?.location)
    }

    /// Clicks land wherever the Pencil is hovering when the iPad can see it, and otherwise at the
    /// pointer's last position — the same place the Pencil last touched.
    private func perform(_ action: PencilAction, at location: CGPoint?) {
        switch action {
        case .none:
            return
        case .rightClick, .middleClick:
            let button: PointerButton = action == .rightClick ? .right : .middle
            if let location {
                input.moveAbsolute(viewPoint: location, action: .move, modifiers: modifiersWithoutEvent)
            }
            input.click(button: button, modifiers: modifiersWithoutEvent)
        case .collapseControls, .hideControls, .showKeyboard:
            onPencilAction?(action)
        }
    }
}
#endif
#endif

#if os(iOS)
/// Watches every connected mouse's auxiliary buttons (`GCMouse`) for as long as it lives.
@MainActor
private final class MouseSideButtons {
    private let onButton: (PointerButton, Bool) -> Void
    private var observer: (any NSObjectProtocol)?

    init(onButton: @escaping (PointerButton, Bool) -> Void) {
        self.onButton = onButton
        watchAll()
        observer = NotificationCenter.default.addObserver(forName: .GCMouseDidConnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchAll() }
        }
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        // The handlers go with this session; the next one sets its own.
        for mouse in GCMouse.mice() {
            mouse.mouseInput?.auxiliaryButtons?.forEach { $0.pressedChangedHandler = nil }
        }
    }

    /// Setting a handler again replaces it, so every connect just covers every mouse.
    private func watchAll() {
        GCMouse.mice().forEach(watch)
    }

    private func watch(_ mouse: GCMouse) {
        let buttons = mouse.mouseInput?.auxiliaryButtons ?? []
        for (index, input) in buttons.prefix(2).enumerated() {
            let button: PointerButton = index == 0 ? .back : .forward
            input.pressedChangedHandler = { [weak self] _, _, pressed in
                MainActor.assumeIsolated { self?.onButton(button, pressed) }
            }
        }
    }
}
#endif
