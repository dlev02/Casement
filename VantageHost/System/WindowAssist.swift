import AppKit
import ApplicationServices
import Synchronization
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

    private nonisolated final class HolderRevocation: Sendable {
        let generation = Atomic<UInt64>(0)
    }

    private struct Wants {
        var fill = false
        var focus = false
        var buttons = false
        var buttonDisplay: DisplayInfo?
        var buttonRevision: UInt64 = 0
        var lastButtonClusters: [WindowButtonCluster]?
        var buttonTokensByWindow: [CGWindowID: String] = [:]
        var buttonTargets: [String: WindowButtonTarget] = [:]
        let revocation = HolderRevocation()
        var buttonActionTasks: [UUID: Task<Void, Never>] = [:]
        var onTextFocus: @Sendable (Bool) -> Void
        var onWindowButtons: (@Sendable (WindowButtonsSnapshot) -> Void)?
    }

    private nonisolated struct WindowButtonTarget: @unchecked Sendable {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let displayID: UInt32
        let displayBounds: CGRect
        let windowElement: AXUIElement
        let buttonRects: [WindowButtonKind: CGRect]
    }

    private nonisolated struct ScannedButtonWindow: @unchecked Sendable {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let windowElement: AXUIElement
        let buttons: [WindowButton]
        let buttonRects: [WindowButtonKind: CGRect]
    }

    private nonisolated struct DisplayButtonScan: Sendable {
        let displayID: UInt32
        let displayBounds: CGRect
        let windows: [ScannedButtonWindow]
    }

    private nonisolated enum ButtonActionOutcome: Sendable {
        case pressed
        case rejected(String)
    }

    private nonisolated struct AXElementBox: @unchecked Sendable {
        let element: AXUIElement
    }

    private nonisolated struct LedgerSnapshot: @unchecked Sendable {
        var ledger: WindowFillLedger<WindowKey>
    }

    private nonisolated struct ScreenLayoutSnapshot: Sendable {
        let frames: [CGRect]
        let preferred: Int?
        let screenFrames: [CGRect]
    }

    private nonisolated struct FillOutcome: Sendable {
        let key: WindowKey
        let original: CGRect
        let filled: CGRect
        let target: CGRect
    }

    private nonisolated struct RefitOutcome: Sendable {
        let deadKeys: [WindowKey]
        let refilled: [(key: WindowKey, filled: CGRect, target: CGRect)]
        let resizedOriginals: [(key: WindowKey, original: CGRect, filled: CGRect)]
        let pendingVerify: [(key: WindowKey, target: CGRect, committed: Bool)]
        let moved: Int
        let elapsedMillis: Int64
    }

    private nonisolated struct VerifyOutcome: Sendable {
        let deadKeys: [WindowKey]
        let refilled: [(key: WindowKey, filled: CGRect, target: CGRect)]
        let resizedOriginals: [(key: WindowKey, original: CGRect, filled: CGRect)]
        let retried: Int
    }

    private nonisolated struct FocusCheckResult: Sendable {
        let isText: Bool
        let matchedClickOutside: TextFocusRule.ClickMatch?
    }

    private let log = Log(.windows)
    /// Dedicated serial background queue for all blocking Accessibility IPC calls so slow or hung
    /// apps (up to 250 ms AX timeout per call) never stall `@MainActor`.
    private nonisolated let axQueue = DispatchQueue(label: "vantage.window-assist.ax", qos: .userInitiated)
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
    private var fillTask: Task<Void, Never>?
    private var refitTask: Task<Void, Never>?
    /// Coalesced scan task for visible window traffic-light buttons.
    private var buttonsScanTimer: Task<Void, Never>?
    private var buttonsScanTask: Task<Void, Never>?
    private var buttonsScanGeneration: UInt64 = 0
    private var needsButtonRescan = false
    /// Periodic reconciliation task (~750 ms) running ONLY while at least one session subscribes
    /// to `reportWindowButtons`.
    private var buttonsReconcileTask: Task<Void, Never>?
    static let refitDelay: Duration = .milliseconds(200)
    static let refitVerifyDelay: Duration = .milliseconds(250)
    static let buttonsDebounceDelay: Duration = .milliseconds(90)
    static let buttonsReconcileInterval: Duration = .milliseconds(750)
    nonisolated static let maxScannedButtonWindows = 12
    /// Fallback delay when a screen-parameter burst arrives while a virtual display transition is
    /// still in flight (`virtualDisplayReady` cancels and replaces this once the display settles).
    static let transitionFallbackDelay: Duration = .milliseconds(1500)
    private var observer: AXObserver?
    private var observedApp: AXUIElement?
    private var observedPID: pid_t = 0
    private var observedIsTerminal = false
    private var observeGeneration: UInt64 = 0
    private var ledger = WindowFillLedger<WindowKey>()
    private var textFocus: Bool?
    /// Focus settles before it's reported: moving between fields passes through an element with
    /// no role for a moment, which would close and reopen the device's keyboard.
    private var focusSettle: Task<Void, Never>?
    /// The last click from a device, in Accessibility's coordinates. Focus that lands in a text
    /// field right after it counts only if the click landed on that field: a Copy or toolbar
    /// button that hands focus back to a chat's composer mustn't bring up the keyboard.
    private var lastClick: (point: CGPoint, at: ContinuousClock.Instant, answered: Bool)?

    private nonisolated func runAX<T: Sendable>(_ work: @escaping @Sendable (_ isCancelled: @Sendable () -> Bool) -> T) async -> T {
        let cancelled = Atomic(Task.isCancelled)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                axQueue.async {
                    continuation.resume(returning: work { cancelled.load(ordering: .acquiring) })
                }
            }
        } onCancel: {
            cancelled.store(true, ordering: .releasing)
        }
    }

    private var wantsFill: Bool { sessions.values.contains { $0.fill } }
    private var wantsFocus: Bool { sessions.values.contains { $0.focus } }
    private var wantsButtons: Bool { sessions.values.contains { $0.buttons && $0.buttonDisplay != nil } }

    func set(_ options: WindowOptions, for holder: ObjectIdentifier, onTextFocus: @escaping @Sendable (Bool) -> Void) {
        let hadFill = wantsFill
        let hadButtons = wantsButtons
        var wants = sessions[holder] ?? Wants(onTextFocus: onTextFocus)
        wants.onTextFocus = onTextFocus
        if let fill = options.fillWindows { wants.fill = fill }
        let startsFocus = options.reportTextFocus == true && !wants.focus
        if let focus = options.reportTextFocus { wants.focus = focus }
        if let reportButtons = options.reportWindowButtons {
            wants.buttons = reportButtons
            if !reportButtons {
                revokeButtonActions(&wants)
                wants.lastButtonClusters = nil
                wants.buttonTokensByWindow.removeAll()
                wants.buttonTargets.removeAll()
                wants.onWindowButtons = nil
            }
        }
        sessions[holder] = wants
        update(hadFill: hadFill, hadButtons: hadButtons)
        if startsFocus, let textFocus { onTextFocus(textFocus) }
    }

    func setWindowButtons(display: DisplayInfo?, enabled: Bool, for holder: ObjectIdentifier,
                          onSnapshot: @escaping @Sendable (WindowButtonsSnapshot) -> Void) {
        let hadFill = wantsFill
        let hadButtons = wantsButtons
        var wants = sessions[holder] ?? Wants(onTextFocus: { _ in })
        let displayChanged = wants.buttonDisplay?.id != display?.id
            || wants.buttonDisplay?.originX != display?.originX
            || wants.buttonDisplay?.originY != display?.originY
            || wants.buttonDisplay?.pointWidth != display?.pointWidth
            || wants.buttonDisplay?.pointHeight != display?.pointHeight
        wants.buttons = enabled
        wants.buttonDisplay = enabled ? display : nil
        wants.onWindowButtons = enabled ? onSnapshot : nil
        if !enabled || displayChanged {
            revokeButtonActions(&wants)
            wants.lastButtonClusters = nil
            wants.buttonTokensByWindow.removeAll()
            wants.buttonTargets.removeAll()
            if displayChanged {
                cancelInFlightButtonScans()
            }
        }
        sessions[holder] = wants
        update(hadFill: hadFill, hadButtons: hadButtons)
        if enabled, display != nil {
            scheduleWindowButtonsScan(after: .zero)
        }
    }

    func performWindowButtonAction(_ action: WindowButtonAction, for holder: ObjectIdentifier) {
        guard var wants = sessions[holder], wants.buttons,
              let display = wants.buttonDisplay, display.id == action.displayID,
              action.revision <= wants.buttonRevision else {
            log.info("window button action ignored: no active subscription or invalid revision for display \(action.displayID)")
            return
        }
        guard let target = wants.buttonTargets[action.token],
              target.displayID == action.displayID,
              let expectedRect = target.buttonRects[action.button] else {
            log.info("window button action rejected: stale or unknown token for \(action.button.rawValue, privacy: .public)")
            scheduleWindowButtonsScan(after: .zero)
            return
        }
        let displayBounds = Self.globalBounds(of: display)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let log = self.log
        let kind = action.button
        let revocation = wants.revocation
        let expectedGen = revocation.generation.load(ordering: .acquiring)
        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.runAX { isCancelled -> ButtonActionOutcome in
                guard !isCancelled(), revocation.generation.load(ordering: .acquiring) == expectedGen else {
                    return .rejected("cancelled")
                }
                return Self.pressWindowButton(target: target, kind: kind, expectedRect: expectedRect,
                                              displayBounds: displayBounds, ownPID: ownPID,
                                              isRevoked: { isCancelled() || revocation.generation.load(ordering: .acquiring) != expectedGen })
            }
            self.sessions[holder]?.buttonActionTasks.removeValue(forKey: taskID)
            guard revocation.generation.load(ordering: .acquiring) == expectedGen else { return }
            switch outcome {
            case .pressed:
                log.info("window button AXPress succeeded: \(kind.rawValue, privacy: .public) on display \(action.displayID)")
                self.scheduleWindowButtonsScan(after: .milliseconds(150))
            case .rejected(let reason):
                log.info("window button AXPress rejected (\(kind.rawValue, privacy: .public)): \(reason, privacy: .public)")
                self.scheduleWindowButtonsScan(after: .zero)
            }
        }
        wants.buttonActionTasks[taskID] = task
        sessions[holder] = wants
    }

    func sessionEnded(_ holder: ObjectIdentifier) {
        let hadFill = wantsFill
        let hadButtons = wantsButtons
        guard var removed = sessions.removeValue(forKey: holder) else { return }
        revokeButtonActions(&removed)
        update(hadFill: hadFill, hadButtons: hadButtons)
    }

    private func revokeButtonActions(_ wants: inout Wants) {
        _ = wants.revocation.generation.wrappingAdd(1, ordering: .releasing)
        for task in wants.buttonActionTasks.values {
            task.cancel()
        }
        wants.buttonActionTasks.removeAll()
    }

    private func update(hadFill: Bool, hadButtons: Bool) {
        if hadFill && !wantsFill { restoreFilledWindows() }
        watchScreens(wantsFill || wantsButtons)
        updateButtonsReconciliation(hadButtons: hadButtons)
        let needed = wantsFill || wantsFocus || wantsButtons
        if needed && activation == nil {
            activation = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                MainActor.assumeIsolated { if let pid { self?.observe(pid) } }
            }
            if let front = NSWorkspace.shared.frontmostApplication { observe(front.processIdentifier) }
            log.info("watching the front app (fill \(self.wantsFill), text focus \(self.wantsFocus), window buttons \(self.wantsButtons))")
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
            refitTask?.cancel()
            refitTask = nil
            fillTask?.cancel()
            fillTask = nil
        }
    }

    private func screensChanged() {
        refitSettle?.cancel()
        refitVerify?.cancel()
        refitVerify = nil
        if wantsButtons {
            scheduleWindowButtonsScan(after: Self.buttonsDebounceDelay)
        }
        guard wantsFill else { return }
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
        if wantsButtons {
            scheduleWindowButtonsScan(after: .milliseconds(100))
        }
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
        refitTask?.cancel()
        guard wantsFill, !VirtualDisplayManager.isTransitioning, let layout = screenLayout() else { return }
        if observedApp != nil {
            fillFocusedWindow()
        }
        let appBox = observedApp.map(AXElementBox.init)
        let ledgerSnapshot = LedgerSnapshot(ledger: ledger)
        let clickStamp = lastClick?.at
        refitTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.runAX { isCancelled -> RefitOutcome in
                let started = ContinuousClock.now
                guard !isCancelled() else {
                    return RefitOutcome(deadKeys: [], refilled: [], resizedOriginals: [], pendingVerify: [], moved: 0, elapsedMillis: 0)
                }
                let focusedKey = appBox.flatMap { Self.focusedWindow(of: $0.element) }.map(WindowKey.init)
                var deadKeys: [WindowKey] = []
                let refits = ledgerSnapshot.ledger.refits(currentFrame: { key in
                    if isCancelled() { return nil }
                    AXUIElementSetMessagingTimeout(key.element, 0.25)
                    let rect = Self.frame(of: key.element)
                    if rect == nil { deadKeys.append(key) }
                    return rect
                }, screens: layout.frames, preferring: layout.preferred, prioritizing: focusedKey)
                var moved = 0
                var refilled: [(key: WindowKey, filled: CGRect, target: CGRect)] = []
                var resizedOriginals: [(key: WindowKey, original: CGRect, filled: CGRect)] = []
                var pendingVerify: [(key: WindowKey, target: CGRect, committed: Bool)] = []
                for refit in refits where WindowFillRule.isEligible(Self.traits(of: refit.key.element)) {
                    if isCancelled() { break }
                    let actual: CGRect
                    if WindowFillRule.isSame(refit.frame, refit.target) {
                        actual = refit.frame
                    } else {
                        actual = Self.setFrame(refit.target, of: refit.key.element) ?? refit.target
                        if let original = ledgerSnapshot.ledger.entries[refit.key]?.original {
                            resizedOriginals.append((refit.key, original, actual))
                        }
                    }
                    let reached = WindowFillRule.isSame(actual, refit.target)
                    if reached {
                        refilled.append((refit.key, actual, refit.target))
                        if refit.key == focusedKey { pendingVerify.append((refit.key, refit.target, true)) }
                    } else {
                        pendingVerify.append((refit.key, refit.target, false))
                    }
                    moved += 1
                }
                let elapsed = ContinuousClock.now - started
                let millis = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
                return RefitOutcome(deadKeys: deadKeys, refilled: refilled, resizedOriginals: resizedOriginals,
                                    pendingVerify: pendingVerify, moved: moved, elapsedMillis: millis)
            }
            if self.wantsFill {
                for dead in outcome.deadKeys { self.ledger.forget(dead) }
                for item in outcome.refilled { self.ledger.refilled(item.key, filled: item.filled, target: item.target) }
                guard !Task.isCancelled else { return }
                if outcome.moved > 0 || !outcome.deadKeys.isEmpty {
                    self.log.info("screens changed: filled \(outcome.moved) window(s) in \(outcome.elapsedMillis) ms (pruned \(outcome.deadKeys.count), verifying \(outcome.pendingVerify.count))")
                }
                if !outcome.pendingVerify.isEmpty {
                    self.refitVerify = Task { [weak self] in
                        do { try await Task.sleep(for: Self.refitVerifyDelay) } catch { return }
                        self?.verifyRefittedWindows(outcome.pendingVerify, clickStamp: clickStamp)
                    }
                }
            } else if !outcome.resizedOriginals.isEmpty {
                self.restoreUncommitted(outcome.resizedOriginals)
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
        let ledgerSnapshot = LedgerSnapshot(ledger: ledger)
        refitVerify = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.runAX { isCancelled -> VerifyOutcome in
                var deadKeys: [WindowKey] = []
                var refilled: [(key: WindowKey, filled: CGRect, target: CGRect)] = []
                var resizedOriginals: [(key: WindowKey, original: CGRect, filled: CGRect)] = []
                var retried = 0
                for item in pending {
                    if isCancelled() { break }
                    AXUIElementSetMessagingTimeout(item.key.element, 0.25)
                    guard let now = Self.frame(of: item.key.element) else {
                        deadKeys.append(item.key)
                        continue
                    }
                    if userClicked || WindowFillRule.isSame(now, item.target) {
                        if !item.committed { refilled.append((item.key, now, item.target)) }
                        continue
                    }
                    guard WindowFillRule.isEligible(Self.traits(of: item.key.element)) else {
                        if !item.committed { refilled.append((item.key, now, item.target)) }
                        continue
                    }
                    if isCancelled() { break }
                    let final = Self.setFrame(item.target, of: item.key.element) ?? item.target
                    refilled.append((item.key, final, item.target))
                    if let original = ledgerSnapshot.ledger.entries[item.key]?.original {
                        resizedOriginals.append((item.key, original, final))
                    }
                    retried += 1
                }
                return VerifyOutcome(deadKeys: deadKeys, refilled: refilled, resizedOriginals: resizedOriginals, retried: retried)
            }
            if self.wantsFill {
                for dead in outcome.deadKeys { self.ledger.forget(dead) }
                for item in outcome.refilled { self.ledger.refilled(item.key, filled: item.filled, target: item.target) }
                guard !Task.isCancelled else { return }
                self.refitVerify = nil
                if outcome.retried > 0 { self.log.info("refit follow-up resized \(outcome.retried) window(s)") }
            } else if !outcome.resizedOriginals.isEmpty {
                self.restoreUncommitted(outcome.resizedOriginals)
            }
        }
    }

    /// Every screen's visible frame in Accessibility's coordinates, and which is Casement's
    /// virtual display, if one is up. Returns nil while an owned virtual display hasn't appeared
    /// in `NSScreen.screens` yet so windows are never mistakenly refitted onto the built-in display.
    private func screenLayout() -> ScreenLayoutSnapshot? {
        let screens = NSScreen.screens
        guard let mainHeight = screens.first?.frame.height else { return nil }
        let frames = screens.map { WindowFillRule.accessibilityFrame(ofVisibleFrame: $0.visibleFrame, mainDisplayHeight: mainHeight) }
        let screenFrames = screens.map { WindowFillRule.accessibilityFrame(ofVisibleFrame: $0.frame, mainDisplayHeight: mainHeight) }
        if let virtualID = VirtualDisplayManager.ownedDisplayID {
            guard let preferred = screens.firstIndex(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == virtualID
            }) else { return nil }
            return ScreenLayoutSnapshot(frames: frames, preferred: preferred, screenFrames: screenFrames)
        }
        return ScreenLayoutSnapshot(frames: frames, preferred: nil, screenFrames: screenFrames)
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
        observeGeneration &+= 1
        fillFocusedWindow()
        checkFocus(after: .zero)
        if wantsButtons { scheduleWindowButtonsScan(after: Self.buttonsDebounceDelay) }
    }

    private func detach() {
        observeGeneration &+= 1
        fillTask?.cancel()
        fillTask = nil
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
            if wantsButtons { scheduleWindowButtonsScan(after: Self.buttonsDebounceDelay) }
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

    /// The press turned into a drag, scroll or multi-touch gesture: drop the pending click so a
    /// swipe over an already-focused text field never re-emits `textFocus(true)`.
    func cancelClick() {
        lastClick = nil
        focusSettle?.cancel()
        focusSettle = nil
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
        guard wantsFocus else { return }
        focusSettle = Task { [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard let self, self.wantsFocus, let app = self.observedApp else { return }
            let appBox = AXElementBox(element: app)
            let isTerminal = self.observedIsTerminal
            let generation = self.observeGeneration
            let clickPoint: CGPoint? = self.lastClick.flatMap { ContinuousClock.now - $0.at <= TextFocusRule.clickWindow ? $0.point : nil }
            let result = await self.runAX { isCancelled -> FocusCheckResult in
                guard !isCancelled() else { return FocusCheckResult(isText: false, matchedClickOutside: nil) }
                let element = Self.copyElement(appBox.element, kAXFocusedUIElementAttribute)
                let field = element.flatMap { Self.textInput($0, isTerminal: isTerminal) }
                var isText = field != nil
                var outsideMatch: TextFocusRule.ClickMatch?
                if let field, let point = clickPoint {
                    let fieldFrame = Self.frame(of: field)
                    let match = TextFocusRule.match(click: point, fieldFrame: fieldFrame)
                    isText = match == .inside || (match == .unknown && Self.clickHits(field, in: appBox.element, at: point))
                    if !isText { outsideMatch = match }
                }
                return FocusCheckResult(isText: isText, matchedClickOutside: outsideMatch)
            }
            guard !Task.isCancelled, self.wantsFocus, generation == self.observeGeneration else { return }
            self.applyFocusResult(result)
        }
    }

    /// Applies the off-main AX focus check result on `@MainActor`. Within
    /// `TextFocusRule.clickWindow` of a click, only a field the click landed on counts, and the
    /// first such answer is sent even when nothing changed, so tapping a field whose keyboard the
    /// person closed brings it back.
    private func applyFocusResult(_ result: FocusCheckResult) {
        let isText = result.isText
        if let match = result.matchedClickOutside, textFocus != false {
            log.info("text field focused after a click outside it (\(String(describing: match), privacy: .public)): not offered for typing")
        }
        var click = lastClick.flatMap { ContinuousClock.now - $0.at <= TextFocusRule.clickWindow ? $0 : nil }
        let answersClick = isText && click?.answered == false
        if answersClick { click?.answered = true; lastClick = click }
        guard isText != textFocus || answersClick else { return }
        textFocus = isText
        for wants in sessions.values where wants.focus { wants.onTextFocus(isText) }
    }

    /// The element that takes typing for a focused element (itself, or a web page's editable area
    /// for a group inside it), or nil when it doesn't take typing.
    private nonisolated static func textInput(_ element: AXUIElement, isTerminal: Bool) -> AXUIElement? {
        let role = copyString(element, kAXRoleAttribute)
        let editableArea = role == "AXGroup" ? copyElement(element, "AXEditableAncestor") : nil
        let isEditable = editableArea.map { isSettable($0, kAXValueAttribute) || copyString($0, kAXRoleAttribute) == "AXWebArea" } ?? false
        let isEnabled = (copyAttribute(element, kAXEnabledAttribute) as? Bool) ?? true
        let takesTyping = TextFocusRule.isTextInput(role: role, subrole: copyString(element, kAXSubroleAttribute), isEditable: isEditable,
                                                    isValueSettable: isSettable(element, kAXValueAttribute), isEnabled: isEnabled,
                                                    isTerminal: isTerminal)
        guard takesTyping else { return nil }
        return isEditable ? editableArea : element
    }

    /// For a field with no frame: the element under the click is the field or inside it.
    private nonisolated static func clickHits(_ field: AXUIElement, in app: AXUIElement, at point: CGPoint) -> Bool {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
              var current = hit else { return false }
        for _ in 0..<8 {
            if CFEqual(current, field) { return true }
            guard let parent = copyElement(current, kAXParentAttribute) else { return false }
            current = parent
        }
        return false
    }

    // MARK: Fill Windows

    private nonisolated static func focusedWindow(of app: AXUIElement) -> AXUIElement? {
        copyElement(app, kAXFocusedWindowAttribute) ?? copyElement(app, kAXMainWindowAttribute)
    }

    private func fillFocusedWindow() {
        guard wantsFill, !VirtualDisplayManager.isTransitioning, let app = observedApp, let layout = screenLayout() else { return }
        fillTask?.cancel()
        let appBox = AXElementBox(element: app)
        let pid = observedPID
        let knownKeys = Set(ledger.entries.keys)
        fillTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.runAX { isCancelled -> FillOutcome? in
                guard !isCancelled(), let window = Self.focusedWindow(of: appBox.element) else { return nil }
                let key = WindowKey(window)
                guard !knownKeys.contains(key) else { return nil }
                guard WindowFillRule.isEligible(Self.traits(of: window)), let frame = Self.frame(of: window) else { return nil }
                guard let index = WindowFillRule.screen(for: frame, among: layout.screenFrames, preferring: layout.preferred),
                      layout.frames.indices.contains(index) else { return nil }
                let target = layout.frames[index]
                let alreadySame = WindowFillRule.isSame(frame, target)
                guard !isCancelled() else { return nil }
                let filled = alreadySame ? frame : (Self.setFrame(target, of: window) ?? target)
                return FillOutcome(key: key, original: frame, filled: filled, target: target)
            }
            guard let outcome else { return }
            if self.wantsFill {
                if self.ledger.shouldFill(outcome.key) {
                    self.ledger.recordFill(outcome.key, original: outcome.original, filled: outcome.filled, target: outcome.target)
                    self.log.info("filled a window of pid \(pid) to \(Int(outcome.target.width))×\(Int(outcome.target.height))")
                }
            } else if !WindowFillRule.isSame(outcome.original, outcome.filled) {
                self.restoreUncommitted([(outcome.key, outcome.original, outcome.filled)])
            }
        }
    }

    /// Restores windows resized just as Fill Windows turned off, only if they are still where
    /// Casement put them so a subsequent user move/resize is never overwritten.
    private func restoreUncommitted(_ entries: [(key: WindowKey, original: CGRect, filled: CGRect)]) {
        axQueue.async {
            for (key, original, filled) in entries {
                AXUIElementSetMessagingTimeout(key.element, 0.25)
                if let current = Self.frame(of: key.element), WindowFillRule.isSame(current, filled) {
                    _ = Self.setFrame(original, of: key.element)
                }
            }
        }
    }

    private func restoreFilledWindows() {
        fillTask?.cancel()
        fillTask = nil
        refitTask?.cancel()
        refitTask = nil
        refitVerify?.cancel()
        refitVerify = nil
        guard !ledger.entries.isEmpty else { return }
        let snapshot = LedgerSnapshot(ledger: ledger)
        ledger = WindowFillLedger<WindowKey>()
        let log = self.log
        axQueue.async {
            var copy = snapshot.ledger
            let restorations = copy.takeRestorations { key in Self.frame(of: key.element) }
            for (key, frame) in restorations { _ = Self.setFrame(frame, of: key.element) }
            if !restorations.isEmpty { log.info("put back \(restorations.count) filled windows") }
        }
    }

    private nonisolated static func traits(of window: AXUIElement) -> WindowTraits {
        WindowTraits(role: copyString(window, kAXRoleAttribute), subrole: copyString(window, kAXSubroleAttribute),
                     isFullScreen: copyBool(window, "AXFullScreen"), isMinimized: copyBool(window, kAXMinimizedAttribute),
                     isModal: copyBool(window, kAXModalAttribute),
                     canMove: isSettable(window, kAXPositionAttribute), canResize: isSettable(window, kAXSizeAttribute))
    }

    private nonisolated static func frame(of element: AXUIElement) -> CGRect? {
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
    private nonisolated static func setFrame(_ frame: CGRect, of window: AXUIElement) -> CGRect? {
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

    // MARK: Visible window traffic-light buttons

    private func updateButtonsReconciliation(hadButtons: Bool) {
        let active = wantsButtons
        if active && !hadButtons {
            buttonsReconcileTask?.cancel()
            buttonsReconcileTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: Self.buttonsReconcileInterval) } catch { return }
                    guard let self, self.wantsButtons else { return }
                    self.runWindowButtonsScan()
                }
            }
            scheduleWindowButtonsScan(after: .zero)
        } else if !active && hadButtons {
            buttonsReconcileTask?.cancel()
            buttonsReconcileTask = nil
            cancelInFlightButtonScans()
        }
    }

    private func cancelInFlightButtonScans() {
        buttonsScanGeneration &+= 1
        needsButtonRescan = false
        buttonsScanTimer?.cancel()
        buttonsScanTimer = nil
        buttonsScanTask?.cancel()
        buttonsScanTask = nil
    }

    private func scheduleWindowButtonsScan(after delay: Duration) {
        guard wantsButtons else { return }
        buttonsScanTimer?.cancel()
        buttonsScanTimer = Task { [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            self?.runWindowButtonsScan()
        }
    }

    private func runWindowButtonsScan() {
        guard wantsButtons else { return }
        if buttonsScanTask != nil {
            needsButtonRescan = true
            return
        }
        var displaysByID: [UInt32: DisplayInfo] = [:]
        for wants in sessions.values where wants.buttons {
            if let display = wants.buttonDisplay {
                displaysByID[display.id] = display
            }
        }
        guard !displaysByID.isEmpty else { return }
        let displays = Array(displaysByID.values)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        needsButtonRescan = false
        buttonsScanGeneration &+= 1
        let generation = buttonsScanGeneration
        buttonsScanTask = Task { [weak self] in
            guard let self else { return }
            let scans = await self.runAX { isCancelled -> [UInt32: DisplayButtonScan] in
                guard !isCancelled() else { return [:] }
                return Self.scanDisplays(displays, ownPID: ownPID, isCancelled: isCancelled)
            }
            guard self.buttonsScanGeneration == generation else { return }
            self.buttonsScanTask = nil
            guard !Task.isCancelled, self.wantsButtons else {
                self.needsButtonRescan = false
                return
            }
            self.applyButtonScans(scans)
            if self.needsButtonRescan {
                self.needsButtonRescan = false
                self.runWindowButtonsScan()
            }
        }
    }

    private func applyButtonScans(_ scans: [UInt32: DisplayButtonScan]) {
        for holder in Array(sessions.keys) {
            guard var wants = sessions[holder], wants.buttons,
                  let display = wants.buttonDisplay,
                  let scan = scans[display.id] else { continue }

            var nextTokensByWindow: [CGWindowID: String] = [:]
            var nextTargets: [String: WindowButtonTarget] = [:]
            var clusters: [WindowButtonCluster] = []
            clusters.reserveCapacity(scan.windows.count)

            for entry in scan.windows {
                let token = wants.buttonTokensByWindow[entry.windowID] ?? Self.makeOpaqueToken()
                nextTokensByWindow[entry.windowID] = token
                nextTargets[token] = WindowButtonTarget(
                    windowID: entry.windowID,
                    ownerPID: entry.ownerPID,
                    displayID: scan.displayID,
                    displayBounds: scan.displayBounds,
                    windowElement: entry.windowElement,
                    buttonRects: entry.buttonRects
                )
                clusters.append(WindowButtonCluster(token: token, buttons: entry.buttons))
            }

            wants.buttonTokensByWindow = nextTokensByWindow
            wants.buttonTargets = nextTargets

            if !Self.clustersEquivalent(wants.lastButtonClusters, clusters) {
                wants.buttonRevision &+= 1
                wants.lastButtonClusters = clusters
                let snapshot = WindowButtonsSnapshot(displayID: scan.displayID, revision: wants.buttonRevision, windows: clusters)
                wants.onWindowButtons?(snapshot)
            }
            sessions[holder] = wants
        }
    }

    private nonisolated static func globalBounds(of display: DisplayInfo) -> CGRect {
        CGRect(x: display.originX, y: display.originY,
               width: max(0, Double(display.pointWidth)),
               height: max(0, Double(display.pointHeight)))
    }

    private nonisolated static func makeOpaqueToken() -> String {
        var rng = SystemRandomNumberGenerator()
        let hi = rng.next()
        let lo = rng.next()
        return String(format: "%016llx%016llx", hi, lo)
    }

    private nonisolated static func clustersEquivalent(_ lhs: [WindowButtonCluster]?, _ rhs: [WindowButtonCluster]) -> Bool {
        guard let lhs, lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            if a.token != b.token || a.buttons.count != b.buttons.count { return false }
            for (ba, bb) in zip(a.buttons, b.buttons) {
                if ba.kind != bb.kind || ba.enabled != bb.enabled || ba.isFullScreen != bb.isFullScreen { return false }
                if abs(ba.x - bb.x) > 0.0005 || abs(ba.y - bb.y) > 0.0005
                    || abs(ba.width - bb.width) > 0.0005 || abs(ba.height - bb.height) > 0.0005 {
                    return false
                }
            }
        }
        return true
    }

    private nonisolated static func scanDisplays(_ displays: [DisplayInfo], ownPID: pid_t,
                                                 isCancelled: @Sendable () -> Bool) -> [UInt32: DisplayButtonScan] {
        guard AXIsProcessTrusted() else {
            return Dictionary(uniqueKeysWithValues: displays.map {
                ($0.id, DisplayButtonScan(displayID: $0.id, displayBounds: globalBounds(of: $0), windows: []))
            })
        }
        guard let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }
        let curtainIDs = Set(CurtainWindows.current)
        var appWindowsCache: [pid_t: [AXUIElement]] = [:]
        var results: [UInt32: DisplayButtonScan] = [:]

        for display in displays {
            if isCancelled() { break }
            let displayBounds = globalBounds(of: display)
            guard displayBounds.width > 0, displayBounds.height > 0 else {
                results[display.id] = DisplayButtonScan(displayID: display.id, displayBounds: displayBounds, windows: [])
                continue
            }

            var occluders: [CGRect] = []
            var scanned: [ScannedButtonWindow] = []

            for info in rawList {
                if isCancelled() { break }
                guard let layer = info[kCGWindowLayer as String] as? Int, layer >= 0,
                      let onscreen = info[kCGWindowIsOnscreen as String] as? Bool, onscreen,
                      let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha > 0,
                      let windowID = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                      !curtainIDs.contains(windowID),
                      let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                      let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                      let cgBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                      cgBounds.width >= 8, cgBounds.height >= 8,
                      cgBounds.intersects(displayBounds) else {
                    continue
                }

                // Occluder eligibility: ANY higher-stacked on-screen non-curtain window (>= 8 pt,
                // alpha > 0), including floating panels/popovers/menus at nonzero layers.
                defer { occluders.append(cgBounds) }

                // Target eligibility: standard layer-0 windows (>= 48 pt) belonging to other apps.
                guard layer == 0, cgBounds.width >= 48, cgBounds.height >= 48,
                      ownerPID != ownPID, scanned.count < maxScannedButtonWindows else { continue }
                let axWindows: [AXUIElement]
                if let cached = appWindowsCache[ownerPID] {
                    axWindows = cached
                } else {
                    let app = AXUIElementCreateApplication(ownerPID)
                    AXUIElementSetMessagingTimeout(app, 0.25)
                    let fetched = (copyAttribute(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
                    let capped = Array(fetched.prefix(64))
                    appWindowsCache[ownerPID] = capped
                    axWindows = capped
                }

                guard let windowElement = matchAXWindow(in: axWindows, to: cgBounds) else { continue }
                if copyBool(windowElement, kAXMinimizedAttribute) { continue }
                let isFullScreen = copyBool(windowElement, "AXFullScreen")

                let buttonSpecs: [(WindowButtonKind, [String])] = [
                    (.close, [kAXCloseButtonAttribute]),
                    (.minimize, [kAXMinimizeButtonAttribute]),
                    (.zoom, [kAXFullScreenButtonAttribute, kAXZoomButtonAttribute]),
                ]

                var buttons: [WindowButton] = []
                var buttonRects: [WindowButtonKind: CGRect] = [:]
                for (kind, attributes) in buttonSpecs {
                    guard let element = attributes.lazy.compactMap({ copyElement(windowElement, $0) }).first else { continue }
                    AXUIElementSetMessagingTimeout(element, 0.25)
                    guard let rect = frame(of: element), rect.width > 0, rect.height > 0 else { continue }
                    let center = CGPoint(x: rect.midX, y: rect.midY)
                    guard displayBounds.contains(center) else { continue }
                    // Omit any button covered by a higher-stacked window on this display.
                    if occluders.contains(where: { $0.contains(center) }) { continue }
                    let enabled = (copyAttribute(element, kAXEnabledAttribute) as? Bool) ?? true
                    let nx = (rect.minX - displayBounds.minX) / displayBounds.width
                    let ny = (rect.minY - displayBounds.minY) / displayBounds.height
                    let nw = rect.width / displayBounds.width
                    let nh = rect.height / displayBounds.height
                    let button = WindowButton(
                        kind: kind,
                        x: nx,
                        y: ny,
                        width: nw,
                        height: nh,
                        enabled: enabled,
                        isFullScreen: kind == .zoom ? isFullScreen : nil
                    )
                    buttons.append(button)
                    buttonRects[kind] = rect
                }

                guard !buttons.isEmpty else { continue }
                scanned.append(ScannedButtonWindow(
                    windowID: windowID,
                    ownerPID: ownerPID,
                    windowElement: windowElement,
                    buttons: buttons,
                    buttonRects: buttonRects
                ))
            }

            results[display.id] = DisplayButtonScan(displayID: display.id, displayBounds: displayBounds, windows: scanned)
        }
        return results
    }

    private nonisolated static func matchAXWindow(in windows: [AXUIElement], to cgBounds: CGRect) -> AXUIElement? {
        var match: AXUIElement?
        for win in windows {
            AXUIElementSetMessagingTimeout(win, 0.25)
            guard let axFrame = frame(of: win) else { continue }
            if WindowFillRule.isSame(axFrame, cgBounds, tolerance: 3) {
                if match != nil { return nil } // ambiguous overlapping windows with identical frame
                match = win
            }
        }
        return match
    }

    private nonisolated static func pressWindowButton(target: WindowButtonTarget, kind: WindowButtonKind,
                                                      expectedRect: CGRect, displayBounds: CGRect,
                                                      ownPID: pid_t,
                                                      isRevoked: () -> Bool) -> ButtonActionOutcome {
        guard !isRevoked() else { return .rejected("revoked") }
        guard AXIsProcessTrusted() else { return .rejected("accessibility not granted") }
        guard let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return .rejected("window list unavailable")
        }
        let curtainIDs = Set(CurtainWindows.current)
        let center = CGPoint(x: expectedRect.midX, y: expectedRect.midY)
        guard displayBounds.contains(center) else { return .rejected("button outside captured display") }

        var foundWindow = false
        var liveWindowBounds: CGRect?
        for info in rawList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer >= 0,
                  let onscreen = info[kCGWindowIsOnscreen as String] as? Bool, onscreen,
                  let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha > 0,
                  let windowID = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  !curtainIDs.contains(windowID),
                  let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let cgBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  cgBounds.width >= 8, cgBounds.height >= 8,
                  cgBounds.intersects(displayBounds) else {
                continue
            }
            if windowID == target.windowID {
                guard layer == 0, cgBounds.width >= 48, cgBounds.height >= 48 else {
                    return .rejected("window no longer eligible")
                }
                guard ownerPID == target.ownerPID else { return .rejected("window owner changed") }
                foundWindow = true
                liveWindowBounds = cgBounds
                break
            }
            if cgBounds.contains(center) {
                return .rejected("button occluded by higher window")
            }
        }
        guard foundWindow, let liveWindowBounds else { return .rejected("window no longer visible") }
        guard !isRevoked() else { return .rejected("revoked") }

        AXUIElementSetMessagingTimeout(target.windowElement, 0.25)
        guard let liveAXFrame = frame(of: target.windowElement),
              WindowFillRule.isSame(liveAXFrame, liveWindowBounds, tolerance: 3) else {
            return .rejected("window frame changed")
        }

        let attrs: [String] = switch kind {
        case .close: [kAXCloseButtonAttribute]
        case .minimize: [kAXMinimizeButtonAttribute]
        case .zoom: [kAXFullScreenButtonAttribute, kAXZoomButtonAttribute]
        }
        guard let buttonElement = attrs.lazy.compactMap({ copyElement(target.windowElement, $0) }).first else {
            return .rejected("button element missing")
        }
        AXUIElementSetMessagingTimeout(buttonElement, 0.25)
        guard let liveButtonRect = frame(of: buttonElement),
              WindowFillRule.isSame(liveButtonRect, expectedRect, tolerance: 6),
              displayBounds.contains(CGPoint(x: liveButtonRect.midX, y: liveButtonRect.midY)) else {
            return .rejected("button rect moved")
        }
        let enabled = (copyAttribute(buttonElement, kAXEnabledAttribute) as? Bool) ?? true
        guard enabled else { return .rejected("button disabled") }

        guard !isRevoked() else { return .rejected("revoked") }
        let err = AXUIElementPerformAction(buttonElement, kAXPressAction as CFString)
        guard err == .success else { return .rejected("AXPress error \(err.rawValue)") }
        return .pressed
    }

    // MARK: Accessibility reads

    private nonisolated static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    private nonisolated static func copyString(_ element: AXUIElement, _ attribute: String) -> String? {
        copyAttribute(element, attribute) as? String
    }

    private nonisolated static func copyBool(_ element: AXUIElement, _ attribute: String) -> Bool {
        (copyAttribute(element, attribute) as? Bool) ?? false
    }

    private nonisolated static func copyElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = copyAttribute(element, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement) // swiftlint:disable:this force_cast (type checked above)
    }

    private nonisolated static func copyValue(_ element: AXUIElement, _ attribute: String) -> AXValue? {
        guard let value = copyAttribute(element, attribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return (value as! AXValue) // swiftlint:disable:this force_cast (type checked above)
    }

    private nonisolated static func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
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

    func setWindowButtons(display: DisplayInfo?, enabled: Bool, for holder: ObjectIdentifier,
                          onSnapshot: @escaping @Sendable (WindowButtonsSnapshot) -> Void) async {
        await WindowAssist.shared.setWindowButtons(display: display, enabled: enabled, for: holder, onSnapshot: onSnapshot)
    }

    func performWindowButtonAction(_ action: WindowButtonAction, for holder: ObjectIdentifier) async {
        await WindowAssist.shared.performWindowButtonAction(action, for: holder)
    }

    func clicked(_ holder: ObjectIdentifier, at point: CGPoint?) {
        guard let point else { return }
        let instant = ContinuousClock.now
        Task { @MainActor in WindowAssist.shared.clicked(at: point, when: instant) }
    }

    func cancelClick(_ holder: ObjectIdentifier) {
        Task { @MainActor in WindowAssist.shared.cancelClick() }
    }

    func keyPressed(_ holder: ObjectIdentifier, checkFocus: Bool) {
        let instant = ContinuousClock.now
        Task { @MainActor in WindowAssist.shared.keyPressed(when: instant, shouldCheckFocus: checkFocus) }
    }

    func sessionEnded(_ holder: ObjectIdentifier) async {
        await WindowAssist.shared.sessionEnded(holder)
    }
}
