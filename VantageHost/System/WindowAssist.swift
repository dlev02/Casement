import AppKit
import ApplicationServices
import VantageCore
import os

/// Fill Windows and text-field focus for the sessions that asked, through Accessibility (the
/// grant the host already has for input). One per Mac: it watches the front app with an
/// `AXObserver` (focused and main window, focused element), re-attached when another app comes
/// forward, and only while some session wants either; there is no polling.
///
/// Fill Windows moves and sizes each ordinary window that comes forward to the visible frame of
/// its screen (below the menu bar, clear of the Dock; with Stage Manager on, that's the intended
/// result too), or of Casement's virtual display while there is one (it's what the device sees),
/// once per window (`WindowFillLedger`), and puts back the ones still where it put them when the
/// last session wanting it turns it off or ends. When the screens change shape (a device rotated,
/// a new Display Size), the windows it filled are filled again to their screen's new frame.
///
/// Chromium and Electron apps (Chrome, Slack, VS Code…) keep their accessibility tree switched off
/// unless an assistive app asks for it, so their text fields aren't reported. Turning that on
/// (`AXManualAccessibility`/`AXEnhancedUserInterface`) makes those apps slower and changes how some
/// animate, so the host doesn't.
@MainActor final class WindowAssist {
    static let shared = WindowAssist()

    private struct Wants {
        var fill = false
        var focus = false
        var onTextFocus: @Sendable (Bool) -> Void
    }

    private let log = Log(.windows)
    private var sessions: [ObjectIdentifier: Wants] = [:]
    private var activation: (any NSObjectProtocol)?
    private var screenChanges: (any NSObjectProtocol)?
    /// Screen changes come in bursts while a display is remade, and macOS moves windows after
    /// each, so filling again waits briefly for them to settle. A virtual display switch notifies
    /// us directly (`virtualDisplayReady`) as soon as it settles instead of waiting here.
    private var refitSettle: Task<Void, Never>?
    /// One-shot follow-up check after a refit in case WindowServer or an async app (Electron)
    /// clamped or snapped a window back right after the display changed.
    private var refitVerify: Task<Void, Never>?
    static let refitDelay: Duration = .milliseconds(200)
    static let refitVerifyDelay: Duration = .milliseconds(250)
    /// Fallback delay when a screen-parameter burst arrives while a virtual display transition is
    /// still in flight (`virtualDisplayReady` cancels and replaces this once the display settles).
    static let transitionFallbackDelay: Duration = .milliseconds(1500)
    private var observer: AXObserver?
    private var observedApp: AXUIElement?
    private var observedPID: pid_t = 0
    private var observedIsTerminal = false
    private var ledger = WindowFillLedger<WindowKey>()
    private var textFocus: Bool?
    /// Focus settles before it's reported: moving between fields passes through an element with
    /// no role for a moment, which would close and reopen the device's keyboard.
    private var focusSettle: Task<Void, Never>?
    /// The last click from a device, in Accessibility's coordinates. Focus that lands in a text
    /// field right after it counts only if the click landed on that field: a Copy or toolbar
    /// button that hands focus back to a chat's composer mustn't bring up the keyboard.
    private var lastClick: (point: CGPoint, at: ContinuousClock.Instant, answered: Bool)?

    private var wantsFill: Bool { sessions.values.contains { $0.fill } }
    private var wantsFocus: Bool { sessions.values.contains { $0.focus } }

    func set(_ options: WindowOptions, for holder: ObjectIdentifier, onTextFocus: @escaping @Sendable (Bool) -> Void) {
        let hadFill = wantsFill
        var wants = sessions[holder] ?? Wants(onTextFocus: onTextFocus)
        wants.onTextFocus = onTextFocus
        if let fill = options.fillWindows { wants.fill = fill }
        let startsFocus = options.reportTextFocus == true && !wants.focus
        if let focus = options.reportTextFocus { wants.focus = focus }
        sessions[holder] = wants
        update(hadFill: hadFill)
        if startsFocus, let textFocus { onTextFocus(textFocus) }
    }

    func sessionEnded(_ holder: ObjectIdentifier) {
        let hadFill = wantsFill
        guard sessions.removeValue(forKey: holder) != nil else { return }
        update(hadFill: hadFill)
    }

    private func update(hadFill: Bool) {
        if hadFill && !wantsFill { restoreFilledWindows() }
        watchScreens(wantsFill)
        let needed = wantsFill || wantsFocus
        if needed && activation == nil {
            activation = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                MainActor.assumeIsolated { if let pid { self?.observe(pid) } }
            }
            if let front = NSWorkspace.shared.frontmostApplication { observe(front.processIdentifier) }
            log.info("watching the front app (fill \(self.wantsFill), text focus \(self.wantsFocus))")
        } else if !needed, let activation {
            NSWorkspace.shared.notificationCenter.removeObserver(activation)
            self.activation = nil
            detach()
            focusSettle?.cancel()
            textFocus = nil
            lastClick = nil
            log.info("stopped watching the front app")
        } else if needed, !hadFill, wantsFill {
            fillFocusedWindow() // turned on: the window in front now fills straight away
        }
    }

    // MARK: Screen changes

    private func watchScreens(_ on: Bool) {
        if on, screenChanges == nil {
            screenChanges = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.screensChanged() }
            }
        } else if !on, let screenChanges {
            NotificationCenter.default.removeObserver(screenChanges)
            self.screenChanges = nil
            refitSettle?.cancel()
            refitSettle = nil
            refitVerify?.cancel()
            refitVerify = nil
        }
    }

    private func screensChanged() {
        refitSettle?.cancel()
        refitVerify?.cancel()
        refitVerify = nil
        let delay = VirtualDisplayManager.isTransitioning ? Self.transitionFallbackDelay : Self.refitDelay
        refitSettle = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.refitFilledWindows()
        }
    }

    /// Called by `VirtualDisplayManager` once a virtual display is online, in its 2× mode, main,
    /// and any replaced display is offline. Refits immediately (retrying briefly if AppKit's
    /// `NSScreen.screens` hasn't caught up to CoreGraphics yet) instead of waiting behind
    /// `didChangeScreenParametersNotification`'s settle debounce.
    func virtualDisplayReady() {
        guard wantsFill else { return }
        refitSettle?.cancel()
        refitSettle = nil
        refitVerify?.cancel()
        refitVerify = nil
        if screenLayout() != nil {
            refitFilledWindows()
            return
        }
        refitSettle = Task { [weak self] in
            for _ in 0..<10 {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, self.wantsFill else { return }
                if self.screenLayout() != nil {
                    self.refitFilledWindows()
                    return
                }
            }
            self?.refitFilledWindows()
        }
    }

    /// Fills again the windows whose screen changed (`WindowFillLedger.refits`), putting the
    /// frontmost window first so background apps never hold it up, pruning closed windows from the
    /// ledger, and scheduling one short follow-up check if a window didn't reach its target yet.
    private func refitFilledWindows() {
        refitVerify?.cancel()
        refitVerify = nil
        guard wantsFill, !VirtualDisplayManager.isTransitioning, let layout = screenLayout() else { return }
        let started = ContinuousClock.now
        let focused = focusedWindow()
        let focusedKey = focused.map(WindowKey.init)
        if let focusedKey, ledger.shouldFill(focusedKey) {
            fillFocusedWindow()
        }
        var deadKeys: [WindowKey] = []
        let refits = ledger.refits(currentFrame: { key in
            AXUIElementSetMessagingTimeout(key.element, 0.25)
            let rect = self.frame(of: key.element)
            if rect == nil { deadKeys.append(key) }
            return rect
        }, screens: layout.frames, preferring: layout.preferred, prioritizing: focusedKey)
        for dead in deadKeys { ledger.forget(dead) }
        var moved = 0
        var pendingVerify: [(key: WindowKey, target: CGRect, committed: Bool)] = []
        for refit in refits where WindowFillRule.isEligible(traits(of: refit.key.element)) {
            let actual: CGRect
            if WindowFillRule.isSame(refit.frame, refit.target) {
                actual = refit.frame
            } else {
                actual = setFrame(refit.target, of: refit.key.element) ?? refit.target
            }
            let reached = WindowFillRule.isSame(actual, refit.target)
            if reached {
                ledger.refilled(refit.key, filled: actual, target: refit.target)
                // Also verify the frontmost window once in case WindowServer or Electron snaps it
                // back asynchronously right after a display reconfiguration.
                if refit.key == focusedKey { pendingVerify.append((refit.key, refit.target, true)) }
            } else {
                // Leave `entry.target` uncommitted until the follow-up pass so another screen
                // notification or the follow-up pass will retry instead of giving up permanently.
                pendingVerify.append((refit.key, refit.target, false))
            }
            moved += 1
        }
        if moved > 0 || !deadKeys.isEmpty {
            let elapsed = ContinuousClock.now - started
            let millis = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
            log.info("screens changed: filled \(moved) window(s) in \(millis) ms (pruned \(deadKeys.count), verifying \(pendingVerify.count))")
        }
        if !pendingVerify.isEmpty {
            let clickStamp = lastClick?.at
            refitVerify = Task { [weak self] in
                do { try await Task.sleep(for: Self.refitVerifyDelay) } catch { return }
                self?.verifyRefittedWindows(pendingVerify, clickStamp: clickStamp)
            }
        }
    }

    /// One-shot verification after `refitFilledWindows`: retries any window that stopped short or
    /// got snapped back before the user touched it, then commits the target so windows with a
    /// genuine maximum size or cell snapping never loop.
    private func verifyRefittedWindows(_ pending: [(key: WindowKey, target: CGRect, committed: Bool)],
                                       clickStamp: ContinuousClock.Instant?) {
        refitVerify = nil
        guard wantsFill, !VirtualDisplayManager.isTransitioning else { return }
        let userClicked = lastClick?.at != clickStamp
        var retried = 0
        for item in pending {
            AXUIElementSetMessagingTimeout(item.key.element, 0.25)
            guard let now = frame(of: item.key.element) else {
                ledger.forget(item.key)
                continue
            }
            if userClicked || WindowFillRule.isSame(now, item.target) {
                if !item.committed { ledger.refilled(item.key, filled: now, target: item.target) }
                continue
            }
            guard WindowFillRule.isEligible(traits(of: item.key.element)) else {
                if !item.committed { ledger.refilled(item.key, filled: now, target: item.target) }
                continue
            }
            let final = setFrame(item.target, of: item.key.element) ?? item.target
            ledger.refilled(item.key, filled: final, target: item.target)
            retried += 1
        }
        if retried > 0 { log.info("refit follow-up resized \(retried) window(s)") }
    }

    /// Every screen's visible frame in Accessibility's coordinates, and which is Casement's
    /// virtual display, if one is up. Returns nil while an owned virtual display hasn't appeared
    /// in `NSScreen.screens` yet so windows are never mistakenly refitted onto the built-in display.
    private func screenLayout() -> (frames: [CGRect], preferred: Int?)? {
        let screens = NSScreen.screens
        guard let mainHeight = screens.first?.frame.height else { return nil }
        let frames = screens.map { WindowFillRule.accessibilityFrame(ofVisibleFrame: $0.visibleFrame, mainDisplayHeight: mainHeight) }
        if let virtualID = VirtualDisplayManager.ownedDisplayID {
            guard let preferred = screens.firstIndex(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == virtualID
            }) else { return nil }
            return (frames, preferred)
        }
        return (frames, nil)
    }

    // MARK: Observing the front app

    private func observe(_ pid: pid_t) {
        guard pid != observedPID else { return }
        detach()
        guard pid != ProcessInfo.processInfo.processIdentifier else { return }
        var created: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            let assist = Unmanaged<WindowAssist>.fromOpaque(refcon).takeUnretainedValue()
            let name = notification as String
            MainActor.assumeIsolated { assist.notified(name, element: element) }
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let created else {
            log.error("couldn't watch pid \(pid) (Accessibility not allowed?)")
            return
        }
        let app = AXUIElementCreateApplication(pid)
        // Answers within a quarter second or not at all: a hung app mustn't hold the host.
        AXUIElementSetMessagingTimeout(app, 0.25)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXFocusedUIElementChangedNotification] {
            AXObserverAddNotification(created, app, name as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
        observer = created
        observedApp = app
        observedPID = pid
        observedIsTerminal = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier.map(TextFocusRule.terminals.contains) ?? false
        fillFocusedWindow()
        reportFocus(of: copyElement(app, kAXFocusedUIElementAttribute))
    }

    private func detach() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observer = nil
        observedApp = nil
        observedPID = 0
        observedIsTerminal = false
    }

    private func notified(_ name: String, element: AXUIElement) {
        switch name {
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification:
            fillFocusedWindow()
        case kAXFocusedUIElementChangedNotification:
            checkFocus(after: .milliseconds(80))
        default:
            break
        }
    }

    // MARK: Text focus

    /// A device clicked at `point` (Accessibility's coordinates). Clicking into the field that
    /// already has focus moves no focus and sends no notification, so focus is looked at again
    /// once the app has handled the click.
    func clicked(at point: CGPoint, when instant: ContinuousClock.Instant) {
        guard wantsFocus else { return }
        lastClick = (point, instant, false)
        checkFocus(after: .milliseconds(150))
    }

    /// A device pressed a key that may move focus (a modified chord, Escape or Return). Clears
    /// any earlier click's hit-rect filter so a shortcut right after a click isn't rejected for
    /// landing outside the new field, and re-reads focus once the app handles the key without
    /// re-sending unchanged focus (so ⌘S, ⌘Z or Mission Control never reopen a closed keyboard).
    func keyPressed(when instant: ContinuousClock.Instant, shouldCheckFocus: Bool) {
        guard wantsFocus else { return }
        lastClick = nil
        if shouldCheckFocus { checkFocus(after: .milliseconds(150)) }
    }

    private func checkFocus(after delay: Duration) {
        focusSettle?.cancel()
        focusSettle = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, let app = observedApp else { return }
            reportFocus(of: copyElement(app, kAXFocusedUIElementAttribute))
        }
    }

    /// Says whether focus is in a text field the person can type into. Within
    /// `TextFocusRule.clickWindow` of a click, only a field the click landed on counts, and the
    /// first such answer is sent even when nothing changed, so tapping a field whose keyboard the
    /// person closed brings it back.
    private func reportFocus(of element: AXUIElement?) {
        guard wantsFocus else { return }
        let field = element.flatMap(textInput)
        var isText = field != nil
        var click = lastClick.flatMap { ContinuousClock.now - $0.at <= TextFocusRule.clickWindow ? $0 : nil }
        if let field, let point = click?.point {
            let fieldFrame = frame(of: field)
            let match = TextFocusRule.match(click: point, fieldFrame: fieldFrame)
            isText = match == .inside || (match == .unknown && clickHits(field, at: point))
            if !isText, textFocus != false {
                log.info("text field focused after a click outside it (\(String(describing: match), privacy: .public)): not offered for typing")
            }
        }
        let answersClick = isText && click?.answered == false
        if answersClick { click?.answered = true; lastClick = click }
        guard isText != textFocus || answersClick else { return }
        textFocus = isText
        for wants in sessions.values where wants.focus { wants.onTextFocus(isText) }
    }

    /// The element that takes typing for a focused element (itself, or a web page's editable area
    /// for a group inside it), or nil when it doesn't take typing.
    private func textInput(_ element: AXUIElement) -> AXUIElement? {
        let role = copyString(element, kAXRoleAttribute)
        let editableArea = role == "AXGroup" ? copyElement(element, "AXEditableAncestor") : nil
        let isEditable = editableArea.map { isSettable($0, kAXValueAttribute) || copyString($0, kAXRoleAttribute) == "AXWebArea" } ?? false
        let isEnabled = (copyAttribute(element, kAXEnabledAttribute) as? Bool) ?? true
        let takesTyping = TextFocusRule.isTextInput(role: role, subrole: copyString(element, kAXSubroleAttribute), isEditable: isEditable,
                                                    isValueSettable: isSettable(element, kAXValueAttribute), isEnabled: isEnabled,
                                                    isTerminal: observedIsTerminal)
        guard takesTyping else { return nil }
        return isEditable ? editableArea : element
    }

    /// For a field with no frame: the element under the click is the field or inside it.
    private func clickHits(_ field: AXUIElement, at point: CGPoint) -> Bool {
        var hit: AXUIElement?
        guard let app = observedApp, AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
              var current = hit else { return false }
        for _ in 0..<8 {
            if CFEqual(current, field) { return true }
            guard let parent = copyElement(current, kAXParentAttribute) else { return false }
            current = parent
        }
        return false
    }

    // MARK: Fill Windows

    private func focusedWindow() -> AXUIElement? {
        guard let app = observedApp else { return nil }
        return copyElement(app, kAXFocusedWindowAttribute) ?? copyElement(app, kAXMainWindowAttribute)
    }

    private func fillFocusedWindow() {
        guard wantsFill, !VirtualDisplayManager.isTransitioning, let window = focusedWindow() else { return }
        let key = WindowKey(window)
        guard ledger.shouldFill(key) else { return }
        guard WindowFillRule.isEligible(traits(of: window)), let frame = frame(of: window), let layout = screenLayout() else { return }
        let screenFrames = NSScreen.screens.first.map { main in
            NSScreen.screens.map { WindowFillRule.accessibilityFrame(ofVisibleFrame: $0.frame, mainDisplayHeight: main.frame.height) }
        } ?? []
        guard let index = WindowFillRule.screen(for: frame, among: screenFrames, preferring: layout.preferred),
              layout.frames.indices.contains(index) else { return }
        let target = layout.frames[index]
        let filled = WindowFillRule.isSame(frame, target) ? frame : (setFrame(target, of: window) ?? target)
        ledger.recordFill(key, original: frame, filled: filled, target: target)
        log.info("filled a window of pid \(self.observedPID) to \(Int(target.width))×\(Int(target.height))")
    }

    private func restoreFilledWindows() {
        let restorations = ledger.takeRestorations { key in self.frame(of: key.element) }
        for (key, frame) in restorations { _ = setFrame(frame, of: key.element) }
        if !restorations.isEmpty { log.info("put back \(restorations.count) filled windows") }
    }

    private func traits(of window: AXUIElement) -> WindowTraits {
        WindowTraits(role: copyString(window, kAXRoleAttribute), subrole: copyString(window, kAXSubroleAttribute),
                     isFullScreen: copyBool(window, "AXFullScreen"), isMinimized: copyBool(window, kAXMinimizedAttribute),
                     isModal: copyBool(window, kAXModalAttribute),
                     canMove: isSettable(window, kAXPositionAttribute), canResize: isSettable(window, kAXSizeAttribute))
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        guard let positionValue = copyValue(element, kAXPositionAttribute), let sizeValue = copyValue(element, kAXSizeAttribute) else { return nil }
        var position = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &position), AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    /// Position, size, then position again: a window can't grow past the screen's edge from where
    /// it was, so the first move lets the size fit and the second settles it. When a window crosses
    /// displays or flips aspect ratio (portrait ↔ landscape), the first size can be clamped before
    /// the second position lands, so if the read-back frame still misses the target we send size
    /// and position once more.
    @discardableResult
    private func setFrame(_ frame: CGRect, of window: AXUIElement) -> CGRect? {
        var origin = frame.origin, size = frame.size
        if let position = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position) }
        if let extent = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, extent) }
        if let position = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position) }
        let actual = self.frame(of: window)
        if let actual, !WindowFillRule.isSame(actual, frame) {
            if let extent = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, extent) }
            if let position = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position) }
            return self.frame(of: window)
        }
        return actual
    }

    // MARK: Accessibility reads

    private func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    private func copyString(_ element: AXUIElement, _ attribute: String) -> String? {
        copyAttribute(element, attribute) as? String
    }

    private func copyBool(_ element: AXUIElement, _ attribute: String) -> Bool {
        (copyAttribute(element, attribute) as? Bool) ?? false
    }

    private func copyElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = copyAttribute(element, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement) // swiftlint:disable:this force_cast (type checked above)
    }

    private func copyValue(_ element: AXUIElement, _ attribute: String) -> AXValue? {
        guard let value = copyAttribute(element, attribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue) // swiftlint:disable:this force_cast (type checked above)
    }

    private func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success && settable.boolValue
    }
}

/// A window as a dictionary key: the same window read twice gives two elements that are
/// `CFEqual`, not the same object.
nonisolated struct WindowKey: Hashable, @unchecked Sendable {
    let element: AXUIElement
    init(_ element: AXUIElement) { self.element = element }
    static func == (a: WindowKey, b: WindowKey) -> Bool { CFEqual(a.element, b.element) }
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
}

/// `WindowAssist` as a session sees it.
nonisolated struct MacWindowAssist: HostWindowAssist {
    func set(_ options: WindowOptions, for holder: ObjectIdentifier, onTextFocus: @escaping @Sendable (Bool) -> Void) async {
        await WindowAssist.shared.set(options, for: holder, onTextFocus: onTextFocus)
    }

    func clicked(_ holder: ObjectIdentifier, at point: CGPoint?) {
        guard let point else { return }
        let instant = ContinuousClock.now
        Task { @MainActor in WindowAssist.shared.clicked(at: point, when: instant) }
    }

    func keyPressed(_ holder: ObjectIdentifier, checkFocus: Bool) {
        let instant = ContinuousClock.now
        Task { @MainActor in WindowAssist.shared.keyPressed(when: instant, shouldCheckFocus: checkFocus) }
    }

    func sessionEnded(_ holder: ObjectIdentifier) async {
        await WindowAssist.shared.sessionEnded(holder)
    }
}
