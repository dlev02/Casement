import CoreGraphics
import Foundation
import ImageIO
import VantageCore

/// The host's pointer as this device draws it: a PC sends its look (`cursorShape`) and leaves it
/// out of the video, so the pointer moves the moment the mouse does, the way Remote Desktop's
/// does, rather than a capture, encode, network trip and decode later.
nonisolated struct LocalCursor: @unchecked Sendable {
    let image: CGImage
    /// In host display points.
    let size: CGSize
    let hotspot: CGPoint

    init?(_ shape: CursorShape) {
        guard shape.widthPoints > 0, shape.heightPoints > 0,
              let source = CGImageSourceCreateWithData(shape.pngData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        self.image = image
        size = CGSize(width: shape.widthPoints, height: shape.heightPoints)
        hotspot = CGPoint(x: shape.hotspotX, y: shape.hotspotY)
    }

    /// How big to draw it for a picture scaled by `pictureScale`: with the picture, but never so
    /// small it's hard to find nor larger than the host's own size by much.
    static func drawScale(pictureScale: CGFloat) -> CGFloat { min(max(pictureScale, 0.75), 1.25) }
}

/// Translates client-side gestures/keys into wire input events, tracking the pointer position
/// for both touch (absolute) and trackpad (relative) modes and normalizing to the streamed
/// display's point space.
@MainActor
final class InputController {
    enum TouchMode: String, CaseIterable, Identifiable, Sendable {
        case direct   // tap = click at point
        case trackpad // relative cursor movement
        var id: String { rawValue }
        var label: String { self == .direct ? "Direct Touch" : "Trackpad" }
        var symbol: String { self == .direct ? "hand.point.up.left" : "rectangle.and.hand.point.up.left" }
    }

    var mode: TouchMode = .trackpad
    /// Settings → Controls → Trackpad Speed starts here.
    nonisolated static let defaultTrackpadSensitivity = 1.8
    var trackpadSensitivity: Double = InputController.defaultTrackpadSensitivity
    var naturalScroll = true
    /// An input-only session: there's no picture, so this device can't know where the computer's
    /// pointer is. Moves go as `moveBy` deltas (with acceleration, so a phone-sized pad still
    /// crosses a big display) and the host clicks wherever its pointer is.
    var relativeOnly = false
    /// "⌘ acts as Ctrl" for a PC, "⌥Tab sends ⌘Tab" for a Mac. Applies to the hardware keyboard
    /// only: callers pass modifiers already remapped (`keyboardModifiers`) with the strip's
    /// sticky ones added as they are.
    var keyRemap = KeyRemap.none {
        didSet { if !keyRemap.optionTabSendsCommand { releaseRemappedKeys() } }
    }
    /// ⌥Tab and ⌥Space as ⌘Tab and ⌘Space, while `keyRemap` says so.
    private var optionTab = OptionTabCommand()
    /// Three-finger swipes on the trackpad send the host's Spaces and Mission Control shortcuts
    /// (Settings → Controls).
    var threeFingerSwipes = true
    /// Which platform's shortcuts a swipe or a remapped mouse button stands for.
    var hostPlatform = HostPlatform.macOS
    /// What the mouse's middle, back and forward buttons do (Settings → Controls → Mouse); a
    /// button missing here keeps its own click.
    var mouseButtonActions: [PointerButton: MouseButtonAction] = [:]
    /// Buttons whose press went out as a shortcut, so their release sends nothing.
    private var buttonsSentAsShortcuts: Set<PointerButton> = []
    /// Touch and Hold, Direct Touch with a Mouse or Trackpad, One-Finger Scroll in Direct Touch,
    /// and Scrolling Speed (Settings → Controls).
    var preferences = PointerPreferences()
    /// What `ScrollSpeed.scaled` carries to the next scroll, per axis.
    private var scrollRemainder = (x: 0.0, y: 0.0)

    /// Point size of the streamed display (set from StreamConfig).
    var displayPointSize: CGSize = CGSize(width: 1210, height: 834) {
        didSet { if displayPointSize != oldValue { onDisplaySizeChange?() } }
    }
    /// The streamed display changed shape: the view fits the picture to it again (it's drawn in
    /// the frame the mapping gives, not the whole view).
    var onDisplaySizeChange: (() -> Void)?
    /// Size of the session view the video is aspect-fit into (set on every layout).
    var viewSize: CGSize = .zero
    /// Worked out from both sizes on every use: the display size usually arrives after the
    /// view's first layout, and a rect stored at layout time kept the default display's shape.
    var pointerMapping: PointerMapping {
        PointerMapping(displaySize: displayPointSize, viewSize: viewSize, area: pictureArea,
                       alignsTop: pictureAlignsTop, panY: picturePanY, focusRect: pictureFocusRect)
    }
    /// Where the layout puts the picture (`PictureLayout`), and how far it's moved up to keep the
    /// pointer above the keyboard; the view sets these as it lays the picture out.
    var pictureArea: CGRect?
    var pictureAlignsTop = false
    var picturePanY: CGFloat = 0
    /// Optional normalized `[0, 1] × [0, 1]` focus rect (Prompt Loupe, manual zoom, or App Mode).
    var pictureFocusRect: CGRect? {
        didSet { if pictureFocusRect != oldValue { onFocusRectChange?() } }
    }
    var onFocusRectChange: (() -> Void)?
    /// What the keyboard and the controls leave in sight (`PictureLayout.visible`), set with the area.
    var pictureVisible: CGRect?
    /// Where the person put the picture with the minimap; nil while it follows the pointer
    /// (`PicturePan.resolve` decides when that ends).
    var manualPanY: CGFloat?
    /// After every pointer position this controller sends, so the view can keep it in sight.
    var onPointerMoved: (() -> Void)?
    /// The minimap moved the picture (`manualPanY`): the view puts it there at once, unanimated.
    var onPictureScrubbed: (() -> Void)?
    /// What the minimap shows; `updateViewport()` keeps it current.
    let viewport = ViewportPanState()

    /// Where the picture is drawn before any pan.
    var unpannedPictureRect: CGRect {
        var mapping = pointerMapping
        mapping.panY = 0
        return mapping.videoRect
    }

    /// Moves the picture so `fraction` of its height (0 its top, 1 its bottom) is in the middle
    /// of what's in sight, for the minimap. It stays there until the keyboard goes down or a
    /// pointer move leaves the pointer out of sight.
    func scrubPicture(toCenterFraction fraction: CGFloat) {
        let picture = unpannedPictureRect
        guard let visible = pictureVisible, PicturePan.isPannable(picture: picture, visible: visible) else { return }
        manualPanY = PicturePan.panY(forCenterFraction: fraction, picture: picture, visible: visible)
        onPictureScrubbed?()
    }

    /// VoiceOver's swipe up or down on the minimap: most of a screenful at a time.
    func stepPicture(down: Bool) {
        guard let range = viewport.visibleRange else { return }
        let span = range.upperBound - range.lowerBound
        let middle = (range.lowerBound + range.upperBound) / 2
        scrubPicture(toCenterFraction: middle + (down ? 1 : -1) * span * 0.75)
    }

    /// Works out what the minimap shows from the picture as it's placed now.
    func updateViewport() {
        let picture = unpannedPictureRect
        var range: ClosedRange<CGFloat>?
        if let visible = pictureVisible, PicturePan.isPannable(picture: picture, visible: visible) {
            range = PicturePan.visibleFractionRange(picture: picture, visible: visible, panY: picturePanY)
        }
        let aspect = displayPointSize.height > 0 ? displayPointSize.width / displayPointSize.height : 0
        viewport.update(visibleRange: range, aspectRatio: aspect)
    }

    /// Current cursor position in display points (trackpad mode maintains this).
    private(set) var cursorPoint: CGPoint = CGPoint(x: 605, y: 417)

    var send: ((Message) -> Void)?

    /// Minimum interval between consecutive move-only pointer or stylus-hover wire messages.
    /// `.zero` sends every move immediately (the default for unit tests); live sessions set this
    /// (~8 ms / 125 Hz) so 500–1000 Hz `GCMouse`, Apple Pencil hover, and macOS pointer streams
    /// don't flood the channel while pen-down Apple Pencil strokes keep full coalesced fidelity.
    /// Clicks, scrolls, touches, and keys always flush pending moves first so wire ordering stays strict.
    var moveCoalescingInterval: Duration = .zero

    private enum PendingMove {
        case absolute(x: Float, y: Float, button: PointerButton, modifiers: KeyModifiers)
        case relative(dx: Double, dy: Double, button: PointerButton, modifiers: KeyModifiers)
    }

    private var pendingMove: PendingMove?
    private var pendingStylus: StylusEvent?
    private var moveFlushWork: DispatchWorkItem?
    private var lastMoveSentNanos: UInt64 = 0
    private var lastStylusSentNanos: UInt64 = 0
    private var lastSentAbsoluteMove: (x: Float, y: Float, modifiers: KeyModifiers)?

    private var coalescingIntervalNanos: UInt64 {
        let components = moveCoalescingInterval.components
        guard components.seconds > 0 || components.attoseconds > 0 else { return 0 }
        let secs = UInt64(max(0, components.seconds))
        let nanos = UInt64(max(0, components.attoseconds / 1_000_000_000))
        return secs &* 1_000_000_000 &+ nanos
    }

    /// Sends any coalesced pointer or stylus move immediately, preserving strict ordering before
    /// clicks, scrolls, touches, and keys.
    func flushPendingMoves() {
        moveFlushWork?.cancel()
        moveFlushWork = nil
        let now = DispatchTime.now().uptimeNanoseconds
        if let move = pendingMove {
            pendingMove = nil
            lastMoveSentNanos = now
            switch move {
            case .absolute(let x, let y, let button, let modifiers):
                lastSentAbsoluteMove = (x, y, modifiers)
                send?(.pointerEvent(PointerEvent(action: .move, button: button, x: x, y: y, clickCount: 1, modifiers: modifiers)))
            case .relative(let dx, let dy, let button, let modifiers):
                lastSentAbsoluteMove = nil
                if dx != 0 || dy != 0 {
                    send?(.pointerEvent(PointerEvent(action: .moveBy, button: button, x: Float(dx), y: Float(dy), modifiers: modifiers)))
                }
            }
        }
        if let stylus = pendingStylus {
            pendingStylus = nil
            lastStylusSentNanos = now
            send?(.stylusEvent(stylus))
        }
    }

    /// Drops any deferred moves without sending (session teardown, backgrounding, or View Only).
    func cancelPendingMoves() {
        moveFlushWork?.cancel()
        moveFlushWork = nil
        pendingMove = nil
        pendingStylus = nil
        lastSentAbsoluteMove = nil
    }

    private func scheduleMoveFlush(now: UInt64, lastSent: UInt64, intervalNanos: UInt64) {
        guard moveFlushWork == nil else { return }
        let elapsed = now &- lastSent
        let remainingNanos = elapsed < intervalNanos ? (intervalNanos - elapsed) : 0
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.flushPendingMoves()
            }
        }
        moveFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(min(remainingNanos, UInt64(Int.max)))), execute: work)
    }

    /// The host's pointer when this device draws it (nil: it's in the video).
    private(set) var localCursor: LocalCursor?
    /// The host hides its pointer (a game, typing): don't draw ours either.
    private(set) var localCursorVisible = true
    /// The session view redraws the pointer: after every move this controller sends, and when the
    /// shape or visibility changes.
    var onLocalCursorChange: (() -> Void)?
    /// Direct Touch on a screen with no mouse or trackpad: the finger is the pointer, so the one
    /// this device draws stays hidden (an Apple Pencil hovering still shows it).
    var hidesLocalCursor = false {
        didSet { if hidesLocalCursor != oldValue { onLocalCursorChange?() } }
    }
    /// An Apple Pencil is hovering over the picture, so the pointer shows where it will land even
    /// while `hidesLocalCursor` is on. The session model passes it on to a Mac's capture.
    var isPencilHovering = false {
        didSet {
            guard isPencilHovering != oldValue else { return }
            onLocalCursorChange?()
            onPencilHoverChange?()
        }
    }
    var onPencilHoverChange: (() -> Void)?

    func setCursorShape(_ shape: CursorShape?) {
        localCursor = shape.flatMap(LocalCursor.init)
        if shape == nil { localCursorVisible = true }
        onLocalCursorChange?()
    }

    func setCursorVisible(_ visible: Bool) {
        guard visible != localCursorVisible else { return }
        localCursorVisible = visible
        onLocalCursorChange?()
    }

    // MARK: Pointer

    /// Absolute move to a point in the client view (pointer, Pencil, direct-touch tap/drag). Points
    /// past or at the edge of the picture land on the Mac's edge (see `PointerMapping`).
    /// Returns `false` when the view point cannot map onto the picture.
    @discardableResult
    func moveAbsolute(viewPoint: CGPoint, action: PointerAction, button: PointerButton = .left, clickCount: Int = 1, modifiers: KeyModifiers = []) -> Bool {
        guard let point = pointerMapping.displayPoint(forViewPoint: viewPoint) else { return false }
        cursorPoint = point
        emitPointer(action: action, button: button, clickCount: clickCount, modifiers: modifiers)
        return true
    }

    /// Relative move (trackpad mode).
    func moveRelative(translation: CGSize, action: PointerAction = .move, button: PointerButton = .left, modifiers: KeyModifiers = []) {
        if relativeOnly, action == .move {
            let gain = Self.acceleratedGain(sensitivity: trackpadSensitivity, step: hypot(translation.width, translation.height))
            emitRelativeMove(dx: translation.width * gain, dy: translation.height * gain, button: button, modifiers: modifiers)
            return
        }
        let scale = Self.trackpadGain(sensitivity: trackpadSensitivity, step: hypot(translation.width, translation.height))
        cursorPoint.x = (cursorPoint.x + translation.width * scale).clamped(0, displayPointSize.width - 1)
        cursorPoint.y = (cursorPoint.y + translation.height * scale).clamped(0, displayPointSize.height - 1)
        emitPointer(action: action, button: button, clickCount: 1, modifiers: modifiers)
    }

    /// The on-screen trackpad's gain for one step of a finger (points since the last update): the
    /// sensitivity itself for slow, pixel-careful moves of up to 2 points, rising smoothly to
    /// 2.6 times it for a quick swipe, so a flick crosses a wide display without the slow end
    /// getting jumpy. Gentler than `acceleratedGain`, which has no picture to aim at.
    nonisolated static func trackpadGain(sensitivity: Double, step: Double) -> Double {
        sensitivity * min(1 + 0.08 * max(step - 2, 0), 2.6)
    }

    /// The pointer's gain for one step of a finger (points since the last update): the sensitivity
    /// for slow, careful moves, rising to four times it for a flick across the pad.
    nonisolated static func acceleratedGain(sensitivity: Double, step: Double) -> Double {
        sensitivity * min(1 + 0.15 * max(step - 1, 0), 4)
    }

    /// Lets go of `button` where the pointer already is.
    func release(button: PointerButton = .left, modifiers: KeyModifiers = []) {
        emitPointer(action: .up, button: button, clickCount: 1, modifiers: modifiers)
    }

    /// Presses `button` where the pointer already is.
    func press(button: PointerButton, modifiers: KeyModifiers = []) {
        emitPointer(action: .down, button: button, clickCount: 1, modifiers: modifiers)
    }

    /// A mouse button Settings gave a shortcut: the press taps it once and the release is
    /// swallowed. True when the button was handled here, so the caller sends no down or up.
    func sendsShortcut(for button: PointerButton, isDown: Bool) -> Bool {
        guard isDown else { return buttonsSentAsShortcuts.remove(button) != nil }
        let action = mouseButtonActions[button] ?? .click
        guard case .shortcut(let shortcut) = MouseButtonMapping.press(button, action: action, on: hostPlatform) else { return false }
        buttonsSentAsShortcuts.insert(button)
        tapChord(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers)
        return true
    }

    func click(button: PointerButton, clickCount: Int = 1, modifiers: KeyModifiers = []) {
        emitPointer(action: .down, button: button, clickCount: clickCount, modifiers: modifiers)
        emitPointer(action: .up, button: button, clickCount: clickCount, modifiers: modifiers)
    }

    private func emitRelativeMove(dx: Double, dy: Double, button: PointerButton, modifiers: KeyModifiers) {
        guard dx != 0 || dy != 0 else { return }
        let interval = coalescingIntervalNanos
        guard interval > 0 else {
            send?(.pointerEvent(PointerEvent(action: .moveBy, button: button, x: Float(dx), y: Float(dy), modifiers: modifiers)))
            return
        }
        let now = DispatchTime.now().uptimeNanoseconds
        if pendingMove == nil, now &- lastMoveSentNanos >= interval {
            lastMoveSentNanos = now
            lastSentAbsoluteMove = nil
            send?(.pointerEvent(PointerEvent(action: .moveBy, button: button, x: Float(dx), y: Float(dy), modifiers: modifiers)))
            return
        }
        switch pendingMove {
        case .relative(let prevX, let prevY, _, _):
            pendingMove = .relative(dx: prevX + dx, dy: prevY + dy, button: button, modifiers: modifiers)
        case .absolute:
            flushPendingMoves()
            lastMoveSentNanos = now
            send?(.pointerEvent(PointerEvent(action: .moveBy, button: button, x: Float(dx), y: Float(dy), modifiers: modifiers)))
            return
        case nil:
            pendingMove = .relative(dx: dx, dy: dy, button: button, modifiers: modifiers)
        }
        scheduleMoveFlush(now: now, lastSent: lastMoveSentNanos, intervalNanos: interval)
    }

    private func emitPointer(action: PointerAction, button: PointerButton, clickCount: Int, modifiers: KeyModifiers) {
        let x = Float(cursorPoint.x), y = Float(cursorPoint.y)
        let interval = coalescingIntervalNanos
        if action == .move, interval > 0 {
            if let last = lastSentAbsoluteMove, pendingMove == nil,
               last.x == x, last.y == y, last.modifiers == modifiers {
                return
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if pendingMove == nil, now &- lastMoveSentNanos >= interval {
                lastMoveSentNanos = now
                lastSentAbsoluteMove = (x, y, modifiers)
                send?(.pointerEvent(PointerEvent(action: .move, button: button, x: x, y: y, clickCount: UInt8(max(1, clickCount)), modifiers: modifiers)))
            } else {
                if case .relative = pendingMove { flushPendingMoves() }
                pendingMove = .absolute(x: x, y: y, button: button, modifiers: modifiers)
                scheduleMoveFlush(now: now, lastSent: lastMoveSentNanos, intervalNanos: interval)
            }
            if localCursor != nil { onLocalCursorChange?() }
            onPointerMoved?()
            return
        }
        if action != .move {
            // Non-move pointer actions carry the current absolute coordinates; flush any relative
            // delta first and drop any superseded absolute move so clicks stay strictly ordered.
            if case .relative = pendingMove {
                flushPendingMoves()
            } else {
                pendingMove = nil
                if pendingStylus == nil {
                    moveFlushWork?.cancel()
                    moveFlushWork = nil
                }
            }
            lastSentAbsoluteMove = nil
        }
        send?(.pointerEvent(PointerEvent(action: action, button: button, x: x, y: y, clickCount: UInt8(max(1, clickCount)), modifiers: modifiers)))
        if localCursor != nil { onLocalCursorChange?() }
        onPointerMoved?()
    }

    // MARK: Apple Pencil

    /// The host takes the Pencil as a pen tablet (`HostCapabilities.stylus`): pressure and tilt
    /// go with every sample instead of plain clicks and drags.
    var stylusEnabled = false

    /// One Pencil sample at a point in the client view, mapped like every absolute position.
    func stylus(viewPoint: CGPoint, phase: StylusPhase, pressure: Double, altitude: Double, azimuth: Double, clickCount: Int = 1,
                modifiers: KeyModifiers = []) {
        guard let point = pointerMapping.displayPoint(forViewPoint: viewPoint) else { return }
        cursorPoint = point
        let event = StylusEvent(phase: phase, x: Float(point.x), y: Float(point.y), pressure: Float(pressure), altitude: Float(altitude),
                                azimuth: Float(azimuth), clickCount: UInt8(clamping: max(1, clickCount)), modifiers: modifiers)
        let interval = coalescingIntervalNanos
        if interval > 0, phase == .hover {
            let now = DispatchTime.now().uptimeNanoseconds
            if pendingStylus == nil, now &- lastStylusSentNanos >= interval {
                lastStylusSentNanos = now
                send?(.stylusEvent(event))
            } else {
                pendingStylus = event
                scheduleMoveFlush(now: now, lastSent: lastStylusSentNanos, intervalNanos: interval)
            }
            return
        }
        flushPendingMoves()
        send?(.stylusEvent(event))
    }

    // MARK: Touches

    /// True when the connected host advertises `HostCapabilities.touchTimestamps`. When false,
    /// `TouchEvent.timing` is always omitted so older hosts receive the exact untimed layout.
    var sendTouchTimestamps = false

    /// Maximum sample age encoded into `TouchTiming.sampleAgeMicros` (500 ms).
    nonisolated static let maxTouchSampleAgeMicros: UInt64 = 500_000

    /// Fingers as real touches on a Mac (`HostCapabilities.touch`), each mapped like every
    /// absolute position. A finger landing puts the pointer's place there too, so the picture
    /// keeps what was touched in sight above the keyboard.
    func touch(_ fingers: [FingerTouches.Contact], modifiers: KeyModifiers = [], sampleTimeMicros: UInt64? = nil,
               nowUptimeMicros: UInt64? = nil) {
        var landed: CGPoint?
        let contacts = fingers.compactMap { finger -> TouchContact? in
            guard let point = pointerMapping.displayPoint(forViewPoint: finger.point) else { return nil }
            if finger.phase == .down { landed = point }
            return TouchContact(id: finger.id, phase: finger.phase, x: Float(point.x), y: Float(point.y))
        }
        guard !contacts.isEmpty else { return }
        let timing: TouchTiming?
        if sendTouchTimestamps, let sampleTimeMicros {
            let nowMicros = nowUptimeMicros ?? UInt64((ProcessInfo.processInfo.systemUptime * 1_000_000).rounded())
            let rawAge = nowMicros >= sampleTimeMicros ? (nowMicros - sampleTimeMicros) : 0
            timing = TouchTiming(sampleTimeMicros: sampleTimeMicros,
                                 sampleAgeMicros: UInt32(min(rawAge, Self.maxTouchSampleAgeMicros)))
        } else {
            timing = nil
        }
        flushPendingMoves()
        if let landed { cursorPoint = landed }
        send?(.touchEvent(TouchEvent(contacts: contacts, modifiers: modifiers, timing: timing)))
        if landed != nil { onPointerMoved?() }
    }

    // MARK: Scroll

    /// Sign turning a UIKit pan's screen-space translation or velocity (+y down) into a continuous
    /// wire scroll delta. Both hosts negate continuous deltas (`InputInjector.postScroll`,
    /// `WindowsInputTranslator.Scroll`), so positive wire `deltaY` reveals what's below (content
    /// moves up) and negative reveals what's above: with Natural Scrolling on, swiping up
    /// (`translation.y < 0`) multiplies by `-1` to send positive `deltaY`.
    /// `directManipulation` is a finger on the picture itself (One-Finger Scroll in Direct
    /// Touch): the content follows the finger whatever Natural Scrolling says, as it does
    /// everywhere else on a touchscreen. Natural Scrolling is for trackpads and wheels.
    nonisolated static func continuousTouchScrollSign(naturalScroll: Bool, directManipulation: Bool = false) -> Double {
        directManipulation || naturalScroll ? -1 : 1
    }

    /// Sends one step of a continuous touch scroll (one-finger Direct Touch swipe or two-finger
    /// scroll) from UIKit screen-space translation and velocity. A two-finger scroll applies
    /// `naturalScroll`; a one-finger Direct Touch swipe (`directManipulation`) always follows the finger.
    func touchScroll(translation: CGSize, velocity: CGSize = .zero, phase: ScrollPhase,
                     momentum: MomentumPhase = .none, directManipulation: Bool = false, modifiers: KeyModifiers = []) {
        let sign = Self.continuousTouchScrollSign(naturalScroll: naturalScroll, directManipulation: directManipulation)
        scroll(deltaX: Double(translation.width) * sign, deltaY: Double(translation.height) * sign,
               phase: phase, momentum: momentum, continuous: true,
               velocity: CGSize(width: velocity.width * sign, height: velocity.height * sign),
               modifiers: modifiers)
    }

    /// Every client's scrolls end here, so Scrolling Speed applies to all of them: deltas and the
    /// flick's velocity are multiplied by it (`ScrollSpeed`).
    func scroll(deltaX: Double, deltaY: Double, phase: ScrollPhase, momentum: MomentumPhase = .none, continuous: Bool,
                velocity: CGSize = .zero, modifiers: KeyModifiers = []) {
        let speed = preferences.scrollSpeed
        if phase == .began { scrollRemainder = (0, 0) }
        let dx = ScrollSpeed.scaled(deltaX, speed: speed, remainder: &scrollRemainder.x)
        let dy = ScrollSpeed.scaled(deltaY, speed: speed, remainder: &scrollRemainder.y)
        // A gesture's begin, end and momentum events carry no distance and always go out.
        if dx == 0, dy == 0, phase == .none || phase == .changed, momentum == .none, deltaX != 0 || deltaY != 0 { return }
        flushPendingMoves()
        send?(.scrollEvent(ScrollEvent(
            phase: phase, momentum: momentum, isContinuous: continuous,
            deltaX: Float(dx), deltaY: Float(dy),
            x: Float(cursorPoint.x), y: Float(cursorPoint.y),
            velocityX: Float(velocity.width * speed), velocityY: Float(velocity.height * speed), modifiers: modifiers)))
    }

    // MARK: A mouse read through GameController

    // With the picture on another display (or no picture at all), this device's screen is only a
    // trackpad and keyboard, so a mouse connected to it should move the computer's pointer, not
    // this device's. Pointer lock hands its raw motion and buttons to the app through `GCMouse`
    // (`GameControllerMouse` in `RemoteInteractionView.swift` reads it); these turn them into
    // messages and are pure enough to check without a mouse (`MouseInputTests`).

    /// GameController reports up as positive y; the screen (and the wire) counts down.
    nonisolated static func screenDelta(gameControllerX x: Float, y: Float) -> CGSize {
        CGSize(width: Double(x), height: -Double(y))
    }

    /// The mouse moved by `delta` points (screen orientation). Accelerated like a flick on the
    /// trackpad, so a desk's worth of mouse crosses a big display. Without a picture the host moves
    /// its own pointer by the delta (`moveBy`); with one, the pointer this device tracks moves
    /// across the streamed display and clicks land where the picture shows it.
    func mouseMoved(by delta: CGSize, modifiers: KeyModifiers = []) {
        guard delta != .zero else { return }
        let gain = Self.acceleratedGain(sensitivity: trackpadSensitivity, step: hypot(delta.width, delta.height))
        if relativeOnly {
            emitRelativeMove(dx: delta.width * gain, dy: delta.height * gain, button: .left, modifiers: modifiers)
            return
        }
        cursorPoint.x = (cursorPoint.x + delta.width * gain).clamped(0, displayPointSize.width - 1)
        cursorPoint.y = (cursorPoint.y + delta.height * gain).clamped(0, displayPointSize.height - 1)
        emitPointer(action: .move, button: .left, clickCount: 1, modifiers: modifiers)
    }

    /// A mouse button went down or up: Settings' shortcut for it, or the button itself where the
    /// pointer is (`MouseButtonMapping`, the same table the picture's mouse uses).
    func mouseButton(_ button: PointerButton, isDown: Bool, clickCount: Int = 1, modifiers: KeyModifiers = []) {
        if sendsShortcut(for: button, isDown: isDown) { return }
        emitPointer(action: isDown ? .down : .up, button: button, clickCount: clickCount, modifiers: modifiers)
    }

    /// The wheel turned (GameController's scroll, in notches): line scrolls, turned around for
    /// Natural Scrolling the way the picture's wheel is.
    func mouseScrolled(by delta: CGSize, modifiers: KeyModifiers = []) {
        let sign: Double = naturalScroll ? 1 : -1
        guard delta != .zero else { return }
        scroll(deltaX: delta.width * sign, deltaY: delta.height * sign, phase: .none, continuous: false, modifiers: modifiers)
    }

    // MARK: Keyboard

    /// A hardware keyboard key. Its key code goes through `keyRemap` (⌘ ↔ ⌃ on a PC);
    /// `modifiers` are sent as given.
    func key(hidUsage: UInt16, isDown: Bool, modifiers: KeyModifiers, isRepeat: Bool = false) {
        guard let keyCode = HIDKeyMap.virtualKey(forHIDUsage: hidUsage) else { return }
        flushPendingMoves()
        let event = KeyEvent(keyCode: keyRemap.keyCode(keyCode), isDown: isDown, modifiers: modifiers, isRepeat: isRepeat)
        for event in keyRemap.optionTabSendsCommand ? optionTab.events(for: event) : [event] {
            send?(.keyEvent(event))
        }
    }

    /// A key by macOS virtual key code, the wire's own format (the Mac client's `NSEvent.keyCode`).
    func keyCode(_ keyCode: UInt16, isDown: Bool, modifiers: KeyModifiers, isRepeat: Bool = false) {
        flushPendingMoves()
        send?(.keyEvent(KeyEvent(keyCode: keyCode, isDown: isDown, modifiers: modifiers, isRepeat: isRepeat)))
    }

    /// The keyboard's modifiers as the computer should see them (`keyRemap`).
    func keyboardModifiers(_ modifiers: KeyModifiers) -> KeyModifiers {
        optionTab.modifiers(keyRemap.modifiers(modifiers))
    }

    /// Lets go on the computer of any key the remap holds down of its own (⌘ held for ⌥Tab).
    func releaseRemappedKeys() {
        for event in optionTab.release() { send?(.keyEvent(event)) }
    }

    /// Sends a modifier key as a discrete press+release (for the on-screen modifier strip acting
    /// as a sticky modifier is handled in the view; this is for one-shot chords).
    func tapChord(keyCode: UInt16, modifiers: KeyModifiers) {
        flushPendingMoves()
        send?(.keyEvent(KeyEvent(keyCode: keyCode, isDown: true, modifiers: modifiers)))
        send?(.keyEvent(KeyEvent(keyCode: keyCode, isDown: false, modifiers: modifiers)))
    }

    /// A three-finger swipe on the trackpad: the shortcut the host's own trackpad would send.
    func swipe(_ swipe: TrackpadSwipe) {
        let shortcut = HostShortcut.forSwipe(swipe, on: hostPlatform)
        tapChord(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers)
    }

    func typeText(_ text: String, isDictation: Bool = false) {
        flushPendingMoves()
        send?(.textInput(TextInput(text: text, isDictation: isDictation ? true : nil)))
    }

    /// Types `text` as real key presses (US layout). Characters with no key mapping fall back to
    /// Unicode text so nothing is dropped. `modifiers` (sticky ⌘/⌥/⌃) apply to every stroke.
    func typeCharacters(_ text: String, modifiers: KeyModifiers = []) {
        var pendingText = ""
        func flushText() {
            guard !pendingText.isEmpty else { return }
            typeText(pendingText)
            pendingText = ""
        }
        for character in text {
            if let stroke = CharacterKeyMap.stroke(for: character) {
                flushText()
                tapChord(keyCode: stroke.keyCode, modifiers: stroke.modifiers.union(modifiers))
            } else {
                pendingText.append(character)
            }
        }
        flushText()
    }
}
