import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Synchronization
import VantageCore
import os

/// Injects pointer, scroll, and keyboard events onto the host.
///
/// Two paths. **Virtual HID** (`VirtualHIDInput`, when the build carries the entitlement):
/// mouse buttons and keys go out through a virtual mouse and keyboard, which macOS and every app
/// take for hardware, so Little Snitch's alerts, Raycast's ⌘Space and secure text fields answer
/// them; the pointer is still placed with a CGEvent move first, exact on any display. **CGEvent**
/// for everything else, and for everything when the devices can't be made or the client runs on
/// this same Mac: events posted to `.cgSessionEventTap`, each stamped with
/// `VantageProtocol.injectedEventMarker` so a client on this Mac can tell them from the user's
/// own input and never sends them back (a virtual device's events can't carry the stamp).
/// Scrolling (its phases and momentum), the Pencil (pressure, tilt, proximity) and Unicode text
/// stay on CGEvents always: a HID mouse has no scroll phases, a HID pen loses pressure, and a
/// keyboard has no key for an emoji. The injector tracks held buttons, modifier flags, and pressed
/// keys so it can release everything on disconnect (no stuck ⌘). CGEvents need the Post Event /
/// Accessibility permission; the app must be unsandboxed.
nonisolated final class InputInjector: @unchecked Sendable {
    private struct MoveCoalescerState: Sendable {
        var pending: PointerEvent?
        var generation: UInt64 = 0
    }

    private let log = Log(.input)
    private let queue = DispatchQueue(label: "vantage.input", qos: .userInteractive)
    private let coalescer = Mutex(MoveCoalescerState())
    private let source = CGEventSource(stateID: .combinedSessionState)
    private let tap: CGEventTapLocation = .cgSessionEventTap
    private let windowTarget: WindowInputTarget?
    private let windowClipboard: ClipboardBridge?
    private var releasing = false

    /// Global frame (points) of the display being controlled.
    private var displayFrame: CGRect
    private var heldButtons: Set<PointerButton> = []
    /// Keys and modifiers held, and how each key goes out.
    private var keyboard = KeyboardSequencer()
    /// The keyboard's modifiers, which pointer and scroll events carry too.
    private var currentFlags: CGEventFlags = []
    private var lastPointer: CGPoint = .zero
    private var naturalScroll: Bool
    private var pointerEventCount = 0
    /// The glide after an iPad flick, one frame per tick of `momentumTimer` (see `ScrollMomentum`).
    private var momentum: ScrollMomentum?
    private var momentumTimer: DispatchSourceTimer?
    private var momentumFlags: CGEventFlags = []
    /// Steps a second for the next glide (`setGlideRate`).
    private var glideRate = 60.0
    /// An input-only session: there's no picture to aim at, so clicks land wherever the pointer
    /// is and only `moveBy` moves it (`followPointer`).
    private var followsPointer = false
    /// When this injector last posted a pointer event. A relative move after a pause starts from
    /// where the pointer really is (a mouse on the Mac may have moved it); within a gesture it
    /// follows its own count, since the system's position lags the events just posted.
    private var lastPointerPost: UInt64 = 0
    /// The active displays' frames, refreshed at the start of each relative gesture.
    private var screens: [CGRect] = []
    /// The Pencil is in range (a proximity event went out) and touching.
    private var stylusInRange = false
    private var stylusDown = false

    /// The virtual mouse and keyboard, once made (a moment after `init`); nil means CGEvents.
    private var hid: VirtualHIDInput?
    /// What the virtual keyboard holds, in step with `keyboard`.
    private var hidKeys = HIDKeyboardReport()
    /// Modifiers pressed on the virtual keyboard for a click that carried them (a sticky ⌘ from
    /// the control strip), let go after its button comes up.
    private var hidClickModifiers: UInt8 = 0
    /// Log the path each event takes (DEBUG `--log-input-events`).
    private let logsPaths: Bool

    /// Fingers as real touches (`VirtualTouchscreen`), when this session may have them.
    private let allowsTouch: Bool
    /// The touchscreen for the streamed display, once made; nil before then and when there's none.
    private var touchscreen: VirtualTouchscreen?
    /// The display the touchscreen is (being) made for, and which making is current: a display
    /// change while one is still being made drops the late one.
    private var touchDisplayID: CGDirectDisplayID?
    private var touchGeneration = 0
    /// Modifiers held on the virtual keyboard while fingers carry them (a sticky ⌘ from the strip).
    private var touchModifiers: UInt8 = 0
    private var touchesDropped = 0

    /// `allowsVirtualHID` false keeps everything on CGEvents (a client on this same Mac: its
    /// echo guard needs the stamp only CGEvents carry).
    /// `allowsTouch` lets the session make a touchscreen for the display it streams
    /// (`updateDisplay(id:frame:)`).
    init(displayFrame: CGRect, naturalScroll: Bool = false, allowsVirtualHID: Bool = true, allowsTouch: Bool = false,
         windowTarget: WindowInputTarget? = nil, windowClipboard: ClipboardBridge? = nil) {
        self.displayFrame = displayFrame
        self.windowTarget = windowTarget
        self.windowClipboard = windowClipboard
        self.naturalScroll = naturalScroll
        self.allowsTouch = allowsTouch && windowTarget == nil
        // Real (and virtual HID) input keeps working in the moment after each posted event.
        source?.setLocalEventsFilterDuringSuppressionState([.permitLocalMouseEvents, .permitLocalKeyboardEvents], state: .eventSuppressionStateSuppressionInterval)
        let choice = InputPathChoice.current
        #if DEBUG
        logsPaths = HostOptions.shared.logInputEvents
        #else
        logsPaths = false
        #endif
        guard windowTarget == nil else { return }
        guard choice != .cgEvent else {
            log.info("input path: CGEvent (asked for)")
            return
        }
        guard allowsVirtualHID else {
            log.info("input path: CGEvent (the client is on this Mac)")
            return
        }
        Task { [weak self] in
            guard let input = await VirtualHIDInput.make() else {
                if choice == .hid { self?.log.error("input path: virtual HID was asked for but macOS refused the devices") }
                return
            }
            guard let self else { return }
            self.queue.async { [weak self] in self?.adopt(input) }
        }
    }

    private func adopt(_ input: VirtualHIDInput) {
        // Whatever the old path holds stays with it; new presses take the new one.
        hid = input
        log.info("input path: virtual HID for buttons and keys, CGEvent for moves, scrolls, the Pencil and text")
    }

    deinit {
        momentumTimer?.cancel() // an active dispatch source outlives its last reference
    }

    static func hasPermission() -> Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    static func requestPermission() -> Bool {
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let options = [promptKey: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    func updateDisplayFrame(_ frame: CGRect) {
        let preceding = flushCoalescedMoveBarrier()
        queue.async {
            if let preceding { self.injectPointer(preceding) }
            self.displayFrame = frame
        }
    }

    /// The streamed display, by id: its touchscreen is made again only when the display itself
    /// changes (its `displayUUID` is fixed), not for a new size or mode of the same one.
    func updateDisplay(id: UInt32, frame: CGRect) {
        let preceding = flushCoalescedMoveBarrier()
        queue.async { [weak self] in
            guard let self else { return }
            if let preceding { self.injectPointer(preceding) }
            self.displayFrame = frame
            guard self.allowsTouch, id != self.touchDisplayID else { return }
            self.touchscreen?.liftAll(size: frame.size)
            self.touchscreen = nil
            self.touchDisplayID = id
            self.touchGeneration += 1
            let generation = self.touchGeneration
            Task { [weak self] in
                let made = await VirtualTouchscreen.make(displayID: id)
                guard let self else { return }
                self.queue.async { [weak self] in
                    guard let self, generation == self.touchGeneration else { return } // another display since
                    if let made {
                        self.touchscreen = made
                    } else {
                        self.touchDisplayID = nil
                        self.log.error("touchscreen creation failed for display \(id); cleared display ID to allow retry")
                    }
                }
            }
        }
    }

    func setNaturalScroll(_ enabled: Bool) {
        queue.async { self.naturalScroll = enabled }
    }

    func setGlideRate(_ stepsPerSecond: Double) {
        queue.async { self.glideRate = stepsPerSecond }
    }

    /// From now on clicks, drags and scrolls happen where the pointer already is, and `moveBy`
    /// moves it across every display: the device is a trackpad with no picture.
    func followPointer() {
        let preceding = flushCoalescedMoveBarrier()
        queue.async {
            if let preceding { self.injectPointer(preceding) }
            self.followsPointer = true
        }
    }

    // MARK: Pointer

    /// Atomically takes any buffered coalesced move and advances the generation barrier so earlier
    /// scheduled flushes become no-ops and the buffered move executes strictly ahead of the barrier event.
    private func flushCoalescedMoveBarrier() -> PointerEvent? {
        coalescer.withLock { state in
            let pending = state.pending
            state.pending = nil
            state.generation &+= 1
            return pending
        }
    }

    private func flushPendingMove(expectedGeneration: UInt64) {
        let event = coalescer.withLock { state -> PointerEvent? in
            guard state.generation == expectedGeneration else { return nil }
            let pending = state.pending
            state.pending = nil
            return pending
        }
        if let event { injectPointer(event) }
    }

    func handle(_ event: PointerEvent) {
        guard event.x.isFinite, event.y.isFinite else { return }
        if event.action == .move || event.action == .moveBy {
            let outcome: (flushed: PointerEvent?, scheduleGeneration: UInt64?) = coalescer.withLock { state in
                guard let current = state.pending else {
                    state.generation &+= 1
                    state.pending = event
                    return (nil, state.generation)
                }
                if current.action == event.action, current.modifiers == event.modifiers, current.button == event.button {
                    if event.action == .moveBy {
                        state.pending = PointerEvent(action: .moveBy, button: event.button,
                                                     x: current.x + event.x, y: current.y + event.y,
                                                     clickCount: event.clickCount, modifiers: event.modifiers)
                    } else {
                        state.pending = event
                    }
                    return (nil, nil)
                }
                state.generation &+= 1
                state.pending = event
                return (current, state.generation)
            }
            if let flushed = outcome.flushed, let gen = outcome.scheduleGeneration {
                queue.async {
                    self.injectPointer(flushed)
                    self.flushPendingMove(expectedGeneration: gen)
                }
            } else if let gen = outcome.scheduleGeneration {
                queue.async { self.flushPendingMove(expectedGeneration: gen) }
            }
            return
        }
        let preceding = flushCoalescedMoveBarrier()
        queue.async {
            if let preceding { self.injectPointer(preceding) }
            self.injectPointer(event)
        }
    }

    private func injectPointer(_ event: PointerEvent) {
        guard event.x.isFinite, event.y.isFinite else { return }
        var preparedWindow: WindowInputTarget.PreparedPointer?
        if let windowTarget {
            guard event.action != .moveBy,
                  let prepared = windowTarget.preparePointer(action: event.action,
                                                             localPoint: CGPoint(x: Double(event.x), y: Double(event.y))) else {
                if event.action == .up { heldButtons.remove(event.button) }
                return
            }
            displayFrame = prepared.frame
            preparedWindow = prepared
        }
        let point: CGPoint
        if event.action == .moveBy {
            let from = currentPointer()
            point = clampToScreens(CGPoint(x: from.x + Double(event.x), y: from.y + Double(event.y)), from: from)
        } else if followsPointer {
            point = currentPointer()
        } else {
            point = clampToDisplay(CGPoint(x: Double(event.x) + displayFrame.minX, y: Double(event.y) + displayFrame.minY))
        }
        lastPointer = point
        lastPointerPost = MonotonicClock.nanos()
        let flags = combinedFlags(with: event.modifiers)

        let type: CGEventType
        // A move while a button is held is a drag, and the drag has to name the button that is
        // actually down — the client sends moves without one.
        var effectiveButton = event.button
        switch event.action {
        case .move, .moveBy:
            if let held = heldButtons.first {
                effectiveButton = held
                type = dragType(for: held)
            } else {
                type = .mouseMoved
            }
        case .down:
            stopMomentum() // a click stops a glide, as touching the trackpad does
            heldButtons.insert(event.button)
            type = downType(for: event.button)
        case .up:
            heldButtons.remove(event.button)
            type = upType(for: event.button)
        }
        let button = cgButton(effectiveButton)

        if let hid, event.action == .down || event.action == .up {
            pressWithHID(hid, event: event, at: point, flags: flags)
            return
        }

        guard let cgEvent = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
            log.error("could not create pointer event")
            return
        }
        cgEvent.flags = flags
        if event.action == .down || event.action == .up {
            cgEvent.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, event.clickCount)))
        }
        if effectiveButton.rawValue >= 2 {
            cgEvent.setIntegerValueField(.mouseEventButtonNumber, value: Int64(effectiveButton.rawValue))
        }

        post(cgEvent, prepared: preparedWindow)
        pointerEventCount += 1
        if windowTarget == nil {
            if pointerEventCount == 1 {
                log.info("pointer \(String(describing: event.action), privacy: .public) \(String(describing: event.button), privacy: .public) trusted=\(AXIsProcessTrusted()) path cgevent")
            } else if logsPaths, event.action == .down || event.action == .up {
                log.debug("pointer \(String(describing: event.action), privacy: .public) \(String(describing: event.button), privacy: .public) at \(Int(point.x)),\(Int(point.y)) clicks=\(event.clickCount) path cgevent")
            }
        }
    }

    /// A press or release on the virtual mouse, where the picture says: the pointer goes there
    /// first with a CGEvent (if it isn't there already) and the button changes once macOS has
    /// moved it, since the two travel different roads and the click could otherwise land where
    /// the pointer was.
    private func pressWithHID(_ hid: VirtualHIDInput, event: PointerEvent, at point: CGPoint, flags: CGEventFlags) {
        let moveType: CGEventType = heldButtons.subtracting([event.button]).first.map(dragType(for:)) ?? .mouseMoved
        if !followsPointer {
            let now = CGEvent(source: nil)?.location ?? point
            if abs(now.x - point.x) >= 0.5 || abs(now.y - point.y) >= 0.5 {
                if let move = CGEvent(mouseEventSource: source, mouseType: moveType, mouseCursorPosition: point, mouseButton: .left) {
                    move.flags = flags
                    post(move)
                }
                if let current = CGEvent(source: nil)?.location,
                   abs(current.x - point.x) < 1, abs(current.y - point.y) < 1 {
                    applyHIDButton(hid, event: event, at: point, settledAfterMillis: 0)
                    return
                }
                // Suspend the serial input queue while waiting for WindowServer to settle the cursor
                // (at most 50 ms) without blocking a thread in a busy-poll `usleep` loop, keeping
                // subsequent `.up` / drag events strictly ordered behind this press.
                waitForPointerAndApplyHID(hid, event: event, at: point)
                return
            }
        }
        applyHIDButton(hid, event: event, at: point, settledAfterMillis: 0)
    }

    private func waitForPointerAndApplyHID(_ hid: VirtualHIDInput, event: PointerEvent, at point: CGPoint) {
        queue.suspend()
        let startedNanos = MonotonicClock.nanos()
        let deadlineNanos = startedNanos &+ 50_000_000
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        timer.schedule(deadline: .now() + .milliseconds(2), repeating: .milliseconds(2), leeway: .milliseconds(1))
        let completed = Mutex(false)
        timer.setEventHandler { [self] in
            let nowNanos = MonotonicClock.nanos()
            let arrived: Bool
            if let current = CGEvent(source: nil)?.location,
               abs(current.x - point.x) < 1, abs(current.y - point.y) < 1 {
                arrived = true
            } else {
                arrived = false
            }
            guard arrived || nowNanos >= deadlineNanos else { return }
            let first = completed.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            guard first else { return }
            timer.cancel()
            let elapsedMs = max(1, Int((nowNanos &- startedNanos) / 1_000_000))
            if !arrived {
                self.log.error("pointer didn't reach \(Int(point.x)),\(Int(point.y)) within 50 ms; pressing anyway")
            }
            self.applyHIDButton(hid, event: event, at: point, settledAfterMillis: elapsedMs)
            self.queue.resume()
        }
        timer.resume()
    }

    private func applyHIDButton(_ hid: VirtualHIDInput, event: PointerEvent, at point: CGPoint, settledAfterMillis: Int) {
        let bit = Self.hidButtonBit(event.button)
        if event.action == .down {
            let wanted = HIDKeyboardReport.modifierBits(for: event.modifiers) & ~hidKeys.modifiers & ~hidClickModifiers
            if wanted != 0 {
                hidClickModifiers |= wanted
                hid.setKeyboard(modifiers: hidKeys.modifiers | hidClickModifiers | touchModifiers, keys: hidKeys.keys)
            }
            hid.setButtons(hid.buttons | bit)
        } else {
            hid.setButtons(hid.buttons & ~bit)
            if hid.buttons == 0, hidClickModifiers != 0 {
                hidClickModifiers = 0
                hid.setKeyboard(modifiers: hidKeys.modifiers | touchModifiers, keys: hidKeys.keys)
            }
        }
        pointerEventCount += 1
        if pointerEventCount == 1 {
            log.info("pointer \(String(describing: event.action), privacy: .public) \(String(describing: event.button), privacy: .public) path hid\(settledAfterMillis > 0 ? " (pointer there after \(settledAfterMillis) ms)" : "", privacy: .public)")
        } else if logsPaths {
            log.debug("pointer \(String(describing: event.action), privacy: .public) \(String(describing: event.button), privacy: .public) at \(Int(point.x)),\(Int(point.y)) clicks=\(event.clickCount) path hid\(settledAfterMillis > 0 ? " (pointer there after \(settledAfterMillis) ms)" : "", privacy: .public)")
        }
    }

    private static func hidButtonBit(_ button: PointerButton) -> UInt8 {
        switch button {
        case .left: 1 << 0
        case .right: 1 << 1
        case .middle: 1 << 2
        case .back: 1 << 3
        case .forward: 1 << 4
        }
    }

    // MARK: Scroll

    func handle(_ event: ScrollEvent) {
        let preceding = flushCoalescedMoveBarrier()
        queue.async {
            if let preceding { self.injectPointer(preceding) }
            self.injectScroll(event)
        }
    }

    /// Continuous deltas are posted negated and line deltas as they come; clients send them
    /// accordingly (the iPad its own way, the Mac client so the posted event equals its own).
    /// Any scroll stops a glide still running.
    private func injectScroll(_ event: ScrollEvent) {
        guard abs(event.deltaX) <= 1_000_000, abs(event.deltaY) <= 1_000_000,
              abs(event.velocityX) <= 1_000_000, abs(event.velocityY) <= 1_000_000 else { return }
        stopMomentum()
        let flags = combinedFlags(with: event.modifiers)
        if event.isContinuous, event.phase == .ended, event.momentum == .began {
            // An iPad flick: end the gesture, then glide from the finger's velocity. A momentum
            // phase on the `ended` event itself would break the one-phase-at-a-time rule.
            postScroll(deltaX: Double(event.deltaX), deltaY: Double(event.deltaY), isContinuous: true,
                       phase: .ended, momentum: .none, flags: flags)
            startMomentum(ScrollMomentum(velocityX: Double(event.velocityX), velocityY: Double(event.velocityY),
                                         frameRate: glideRate), flags: flags)
            return
        }
        postScroll(deltaX: Double(event.deltaX), deltaY: Double(event.deltaY), isContinuous: event.isContinuous,
                   phase: event.phase, momentum: event.momentum, flags: flags)
    }

    private func postScroll(deltaX: Double, deltaY: Double, isContinuous: Bool, phase: ScrollPhase, momentum: MomentumPhase, flags: CGEventFlags) {
        let sign: Double = naturalScroll ? 1 : -1
        let dyPixels = Int32((deltaY * sign).rounded())
        let dxPixels = Int32((deltaX * sign).rounded())
        let unit: CGScrollEventUnit = isContinuous ? .pixel : .line
        guard let cgEvent = CGEvent(scrollWheelEvent2Source: source, units: unit, wheelCount: 2,
                                    wheel1: isContinuous ? dyPixels : Int32(deltaY.rounded()),
                                    wheel2: isContinuous ? dxPixels : Int32(deltaX.rounded()),
                                    wheel3: 0) else { return }
        if isContinuous {
            cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cgEvent.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dyPixels))
            cgEvent.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dxPixels))
            cgEvent.setIntegerValueField(CGEventField(rawValue: 99)!, value: Int64(cgScrollPhase(phase)))
            cgEvent.setIntegerValueField(CGEventField(rawValue: 123)!, value: Int64(cgMomentumPhase(momentum)))
        }
        cgEvent.flags = flags
        post(cgEvent)
    }

    private func startMomentum(_ glide: ScrollMomentum?, flags: CGEventFlags) {
        guard let glide else { return }
        momentum = glide
        momentumFlags = flags
        // Strict, or macOS moves steps by up to half a refresh to save power, and the page stutters.
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now() + glide.frameInterval, repeating: glide.frameInterval)
        timer.setEventHandler { [weak self] in self?.stepMomentum() }
        timer.resume()
        momentumTimer = timer
    }

    private func stepMomentum() {
        guard var glide = momentum else { return stopMomentum() }
        let frame = glide.next()
        momentum = glide
        if let frame { postMomentum(frame) }
        if glide.isFinished { stopMomentum() }
    }

    /// Ends a glide still running (with its `end` frame) and stops the timer.
    private func stopMomentum() {
        if var glide = momentum, let frame = glide.cancel() { postMomentum(frame) }
        momentum = nil
        momentumTimer?.cancel()
        momentumTimer = nil
    }

    private func postMomentum(_ frame: ScrollMomentum.Frame) {
        postScroll(deltaX: frame.deltaX, deltaY: frame.deltaY, isContinuous: true, phase: .none, momentum: frame.phase, flags: momentumFlags)
    }

    private func cgScrollPhase(_ phase: ScrollPhase) -> UInt32 {
        switch phase {
        case .none: 0
        case .began: 1
        case .changed: 2
        case .ended: 4
        case .cancelled: 8
        }
    }

    private func cgMomentumPhase(_ phase: MomentumPhase) -> UInt32 {
        switch phase {
        case .none: 0
        case .began: 1
        case .changed: 2
        case .ended: 3
        }
    }

    // MARK: Keyboard

    func handle(_ event: KeyEvent) {
        let preceding = flushCoalescedMoveBarrier()
        queue.async {
            if let preceding { self.injectPointer(preceding) }
            self.injectKey(event)
        }
    }

    /// Keys go out the way a Mac keyboard sends them (`KeyboardSequencer`): modifiers as their own
    /// flagsChanged presses, Fn on arrows and function keys. ⌘Space opens (or closes) Raycast
    /// directly when Raycast has taken it over, since Raycast ignores anything but a physical keyboard.
    private func injectKey(_ event: KeyEvent, isPaste: Bool = false) {
        if windowTarget == nil, SearchShortcut.isCommandSpace(event, heldFlags: keyboard.modifierFlags), let url = SearchShortcut.launcherURL() {
            keyboard.consume(event)
            log.info("⌘Space: \(url.absoluteString, privacy: .public)")
            DispatchQueue.main.async { RaycastToggle.press(opening: url) }
            return
        }
        let strokes = keyboard.strokes(for: event)
        if let hid {
            pressWithHID(hid, strokes)
        } else {
            post(strokes, isPaste: isPaste)
            if logsPaths, !strokes.isEmpty { log.debug("key 0x\(String(event.keyCode, radix: 16), privacy: .public) \(event.isDown ? "down" : "up", privacy: .public) path cgevent") }
        }
    }

    /// The strokes on the virtual keyboard, one report per change; a key with no HID usage (Fn)
    /// goes as a CGEvent.
    private func pressWithHID(_ hid: VirtualHIDInput, _ strokes: [KeyboardSequencer.Stroke]) {
        for stroke in strokes {
            switch hidKeys.apply(stroke) {
            case .changed:
                hid.setKeyboard(modifiers: hidKeys.modifiers | hidClickModifiers | touchModifiers, keys: hidKeys.keys)
                if logsPaths { log.debug("key \(stroke.description, privacy: .public) path hid") }
            case .unchanged:
                break
            case .unmapped:
                post([stroke])
                if logsPaths { log.debug("key \(stroke.description, privacy: .public) path cgevent (no HID usage)") }
            }
        }
        currentFlags = keyboard.modifierFlags
    }

    private func post(_ strokes: [KeyboardSequencer.Stroke], isPaste: Bool = false) {
        for stroke in strokes {
            guard let cgEvent = CGEvent(keyboardEventSource: source, virtualKey: stroke.keyCode, keyDown: stroke.kind == .keyDown) else { continue }
            if stroke.kind == .flagsChanged { cgEvent.type = .flagsChanged }
            cgEvent.flags = stroke.flags
            if stroke.isRepeat { cgEvent.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
            post(cgEvent, isPaste: isPaste)
        }
        currentFlags = keyboard.modifierFlags
    }

    /// ⌘V, pressed the way a Mac keyboard does (`KeyboardSequencer`).
    @MainActor func pressPaste() {
        let v = PasteKey.current
        let preceding = flushCoalescedMoveBarrier()
        queue.async {
            if let preceding { self.injectPointer(preceding) }
            self.injectKey(KeyEvent(keyCode: v, isDown: true, modifiers: .command), isPaste: true)
            self.injectKey(KeyEvent(keyCode: v, isDown: false, modifiers: .command), isPaste: true)
        }
    }

    /// Types a Unicode string (software keyboard / dictation / emoji path), chunked to 16 units.
    func typeText(_ text: String) {
        let preceding = flushCoalescedMoveBarrier()
        queue.async {
            if let preceding { self.injectPointer(preceding) }
            let units = Array(text.utf16)
            var index = 0
            while index < units.count {
                let chunk = Array(units[index ..< min(index + 16, units.count)])
                guard let down = CGEvent(keyboardEventSource: self.source, virtualKey: 0, keyDown: true) else { break }
                down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                self.post(down)
                if let up = CGEvent(keyboardEventSource: self.source, virtualKey: 0, keyDown: false) {
                    up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                    self.post(up)
                }
                index += 16
            }
        }
    }

    // MARK: Touch

    func handle(_ event: TouchEvent) {
        let preceding = flushCoalescedMoveBarrier()
        queue.async {
            if let preceding { self.injectPointer(preceding) }
            self.injectTouch(event)
        }
    }

    /// Fingers on the touchscreen, with the event's modifiers held on the virtual keyboard while
    /// any finger is down.
    private func injectTouch(_ event: TouchEvent) {
        guard let touchscreen else {
            touchesDropped += 1
            if touchesDropped == 1 { log.error("touch arrived before the touchscreen was ready; dropped") }
            return
        }
        if touchesDropped > 0 {
            log.info("touchscreen ready again after dropping \(touchesDropped, privacy: .public) touch event(s)")
            touchesDropped = 0
        }
        stopMomentum()
        let wanted = HIDKeyboardReport.modifierBits(for: event.modifiers)
        let landing = event.contacts.contains { $0.phase == .down || $0.phase == .move }
        if let hid, landing, wanted & ~touchModifiers & ~hidKeys.modifiers != 0 {
            touchModifiers |= wanted & ~hidKeys.modifiers
            hid.setKeyboard(modifiers: hidKeys.modifiers | hidClickModifiers | touchModifiers, keys: hidKeys.keys)
        }
        touchscreen.apply(event, size: displayFrame.size)
        if !touchscreen.hasContacts, touchModifiers != 0 {
            touchModifiers = 0
            hid?.setKeyboard(modifiers: hidKeys.modifiers | hidClickModifiers, keys: hidKeys.keys)
        }
        // Only for DEBUG `--log-input-events` (debug level is never written to LogFile).
        if logsPaths {
            let summary = event.contacts.map { "\($0.id):\($0.phase)@\(Int($0.x)),\(Int($0.y))" }.joined(separator: " ")
            log.debug("touch \(summary, privacy: .public) path touchscreen")
        }
    }

    // MARK: Cleanup

    /// Releases every held key and button and clears modifier state. Call on disconnect/focus loss.
    func releaseAll() {
        _ = flushCoalescedMoveBarrier()
        queue.async {
            self.releasing = true
            defer { self.releasing = false }
            self.stopMomentum()
            self.touchscreen?.liftAll(size: self.displayFrame.size)
            self.touchModifiers = 0
            var keyStrokes = self.keyboard.releaseAll()
            if let hid = self.hid {
                // The virtual devices let go of everything at once; what CGEvents hold follows
                // (the Pencil's button, a key with no HID usage).
                let buttons: [PointerButton] = [.left, .right, .middle, .back, .forward]
                self.heldButtons.subtract(buttons.filter { hid.buttons & Self.hidButtonBit($0) != 0 })
                hid.releaseAll()
                self.hidKeys.reset()
                self.hidClickModifiers = 0
                keyStrokes = keyStrokes.filter { HIDKeyboardReport.usage(forVirtualKey: $0.keyCode) == nil && HIDKeyboardReport.modifierBit(forVirtualKey: $0.keyCode) == nil }
            }
            for button in self.heldButtons {
                if let cgEvent = CGEvent(mouseEventSource: self.source, mouseType: self.upType(for: button), mouseCursorPosition: self.lastPointer, mouseButton: self.cgButton(button)) {
                    self.post(cgEvent)
                }
            }
            self.heldButtons.removeAll()
            self.stylusDown = false
            if self.stylusInRange { self.postProximity(entering: false) }
            // Keys first, then each held modifier comes up as its own key.
            self.post(keyStrokes)
            if !self.currentFlags.isEmpty {
                self.currentFlags = []
                if let cgEvent = CGEvent(keyboardEventSource: self.source, virtualKey: 0, keyDown: false) {
                    cgEvent.type = .flagsChanged
                    cgEvent.flags = []
                    self.post(cgEvent)
                }
            }
        }
    }

    // MARK: Relative pointer

    /// Where a relative move starts: this injector's own position within a gesture, the
    /// system's after a pause.
    private func currentPointer() -> CGPoint {
        let pausedFor = MonotonicClock.nanos() &- lastPointerPost
        guard lastPointerPost == 0 || pausedFor > 100_000_000 else { return lastPointer }
        screens = Self.activeScreens()
        return CGEvent(source: nil)?.location ?? lastPointer
    }

    /// Keeps the pointer on a display: a point between or beyond them stays at the edge of the
    /// display it came from, as a real trackpad's pointer does.
    private func clampToScreens(_ point: CGPoint, from: CGPoint) -> CGPoint {
        if screens.isEmpty { screens = Self.activeScreens() }
        if screens.contains(where: { $0.contains(point) }) { return point }
        let home = screens.first { $0.contains(from) } ?? screens.first ?? displayFrame
        return CGPoint(x: point.x.clamped(home.minX, home.maxX - 1), y: point.y.clamped(home.minY, home.maxY - 1))
    }

    private static func activeScreens() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    // MARK: Apple Pencil

    func handle(_ event: StylusEvent) {
        let preceding = flushCoalescedMoveBarrier()
        queue.async {
            if let preceding { self.injectPointer(preceding) }
            self.injectStylus(event)
        }
    }

    /// The Pencil as a pen tablet: a proximity event when it comes into range, then mouse events
    /// tagged as tablet points with pressure and tilt (what drawing apps read), and a proximity
    /// event when it leaves. Touching is the left button, so everything else still sees clicks
    /// and drags.
    private func injectStylus(_ event: StylusEvent) {
        let point = clampToDisplay(CGPoint(x: Double(event.x) + displayFrame.minX, y: Double(event.y) + displayFrame.minY))
        lastPointer = point
        lastPointerPost = DispatchTime.now().uptimeNanoseconds
        let flags = combinedFlags(with: event.modifiers)
        if event.phase != .leave, !stylusInRange { postProximity(entering: true) }
        let type: CGEventType
        switch event.phase {
        case .hover:
            type = .mouseMoved
        case .down:
            stopMomentum()
            stylusDown = true
            heldButtons.insert(.left)
            type = .leftMouseDown
        case .move:
            type = stylusDown ? .leftMouseDragged : .mouseMoved
        case .up:
            stylusDown = false
            heldButtons.remove(.left)
            type = .leftMouseUp
        case .leave:
            if stylusDown {
                stylusDown = false
                heldButtons.remove(.left)
                postTablet(.leftMouseUp, at: point, event: event, flags: flags)
            }
            if stylusInRange { postProximity(entering: false) }
            return
        }
        postTablet(type, at: point, event: event, flags: flags)
    }

    private static let stylusDeviceID: Int64 = 0x5641 // "VA": one pen, the same in every event
    private static let tabletPointSubtype: Int64 = 1 // kCGEventMouseSubtypeTabletPoint
    private static let tabletProximitySubtype: Int64 = 2 // kCGEventMouseSubtypeTabletProximity

    private func postTablet(_ type: CGEventType, at point: CGPoint, event: StylusEvent, flags: CGEventFlags) {
        guard let cgEvent = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { return }
        let touching = type == .leftMouseDown || type == .leftMouseDragged
        let pressure = touching ? Double(max(event.pressure, 0.01)) : 0
        let tilt = event.tilt
        cgEvent.flags = flags
        cgEvent.setIntegerValueField(.mouseEventSubtype, value: Self.tabletPointSubtype)
        cgEvent.setDoubleValueField(.mouseEventPressure, value: pressure)
        cgEvent.setDoubleValueField(.tabletEventPointPressure, value: pressure)
        cgEvent.setDoubleValueField(.tabletEventTiltX, value: tilt.x)
        cgEvent.setDoubleValueField(.tabletEventTiltY, value: tilt.y)
        cgEvent.setIntegerValueField(.tabletEventPointButtons, value: touching ? 1 : 0)
        cgEvent.setIntegerValueField(.tabletEventDeviceID, value: Self.stylusDeviceID)
        if type == .leftMouseDown || type == .leftMouseUp {
            cgEvent.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, event.clickCount)))
        }
        post(cgEvent)
    }

    private func postProximity(entering: Bool) {
        stylusInRange = entering
        guard let cgEvent = CGEvent(source: source) else { return }
        cgEvent.type = .tabletProximity
        cgEvent.location = lastPointer
        cgEvent.setIntegerValueField(.mouseEventSubtype, value: Self.tabletProximitySubtype)
        cgEvent.setIntegerValueField(.tabletProximityEventEnterProximity, value: entering ? 1 : 0)
        cgEvent.setIntegerValueField(.tabletProximityEventPointerType, value: 1) // pen
        cgEvent.setIntegerValueField(.tabletProximityEventDeviceID, value: Self.stylusDeviceID)
        cgEvent.setIntegerValueField(.tabletProximityEventSystemTabletID, value: 1)
        cgEvent.setIntegerValueField(.tabletProximityEventPointerID, value: 1)
        // Device ID, absolute x and y, buttons, tilt x and y, pressure (NX_TABLET_CAPABILITY_*).
        cgEvent.setIntegerValueField(.tabletProximityEventCapabilityMask, value: 0x0001 | 0x0002 | 0x0004 | 0x0040 | 0x0080 | 0x0100 | 0x0400)
        post(cgEvent)
    }

    // MARK: Helpers

    /// Posts `event` stamped as Vantage's own (see `VantageProtocol.injectedEventMarker`).
    private func post(_ event: CGEvent, prepared: WindowInputTarget.PreparedPointer? = nil, isPaste: Bool = false) {
        event.setIntegerValueField(.eventSourceUserData, value: VantageProtocol.injectedEventMarker)
        if let windowTarget {
            // On Turkish F, Paste is physical Command-C. Never arm the window copy
            // watcher for a paste generated by the host.
            windowTarget.post(event, lastPointer: lastPointer, releasing: releasing,
                              clipboard: isPaste ? nil : windowClipboard, prepared: prepared)
            return
        }
        event.post(tap: tap)
    }

    private func clampToDisplay(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x.clamped(displayFrame.minX, displayFrame.maxX - 1),
                y: point.y.clamped(displayFrame.minY, displayFrame.maxY - 1))
    }

    private func combinedFlags(with modifiers: KeyModifiers) -> CGEventFlags {
        var flags = currentFlags
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.capsLock) { flags.insert(.maskAlphaShift) }
        if modifiers.contains(.function) { flags.insert(.maskSecondaryFn) }
        return flags
    }

    private func cgButton(_ button: PointerButton) -> CGMouseButton {
        switch button {
        case .left: .left
        case .right: .right
        case .middle: .center
        case .back: CGMouseButton(rawValue: 3) ?? .center
        case .forward: CGMouseButton(rawValue: 4) ?? .center
        }
    }

    private func downType(for button: PointerButton) -> CGEventType {
        switch button {
        case .left: .leftMouseDown
        case .right: .rightMouseDown
        default: .otherMouseDown
        }
    }

    private func upType(for button: PointerButton) -> CGEventType {
        switch button {
        case .left: .leftMouseUp
        case .right: .rightMouseUp
        default: .otherMouseUp
        }
    }

    private func dragType(for button: PointerButton) -> CGEventType {
        switch button {
        case .left: .leftMouseDragged
        case .right: .rightMouseDragged
        default: .otherMouseDragged
        }
    }
}
