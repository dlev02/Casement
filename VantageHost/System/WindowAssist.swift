import AppKit
import ApplicationServices
import Synchronization
import VantageCore
import os

/// Fill Windows and text-field focus for the sessions that asked, through Accessibility (the
/// grant the host already has for input). One per Mac: it watches the front app with an
/// `AXObserver` (focused and main window, focused element), re-attached when another app comes
/// forward. Prompt and traffic-light reconciliation run only for subscribed sessions.
///
/// Fill Windows moves and sizes each ordinary window that comes forward to the visible frame of
/// its screen (clear of the Dock, menu bar and persistent Stage Manager strip), or of Casement's virtual display while there is one (it's what the device sees),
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
        var ignoreStageManager = false
        var request: HostFocusRequest?
        var selection = HostAppSelection()
        var focusGeneration: UInt64 = 0
        var prompts = PromptWatch()
        var lastApp: AppFocusSnapshot?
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

    private nonisolated struct ScreenLayoutSnapshot: Sendable, Equatable {
        let ids: [CGDirectDisplayID]
        let frames: [CGRect]
        let preferred: Int?
        let screenFrames: [CGRect]

        func display(for target: CGRect) -> CGRect {
            guard let index = frames.firstIndex(of: target) else { return target }
            return screenFrames[index]
        }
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
        let pendingVerify: [(key: WindowKey, target: CGRect)]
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
    private var workspaceChanges: [any NSObjectProtocol] = []
    private var stagePreferences: StageManagerPreferences?
    private var stageState: StageManagerState?
    private var reserves = StageManagerReserves()
    private var lastRefitLayout: ScreenLayoutSnapshot?

    /// Teardown records moves on the AX queue before a reconnect's first fill runs.
    private nonisolated final class PlacementCache: Sendable {
        let state = Mutex(ManualPlacements<WindowKey>())
    }
    private let placements = PlacementCache()
    private var preMinimizeFrames: [WindowKey: MinimizedWindow] = [:]
    private var minimizeReads: [WindowKey: Task<Void, Never>] = [:]
    private var settledFrames: [WindowKey: CGRect] = [:]
    private var restorations: [WindowKey: Task<Void, Never>] = [:]
    private var settleWindow: Task<Void, Never>?
    private var lastSettled: WindowKey?
    private var checkMinimized: Task<Void, Never>?
    private var promptTask: Task<Void, Never>?
    private var promptPoll: Task<Void, Never>?
    private var needsPromptRescan = false
    private var appFocusTask: Task<Void, Never>?
    private var needsAppRescan = false
    private let pendingWrites = DispatchGroup()
    /// Screen changes come in bursts while a display is remade, and macOS moves windows after
    /// each, so filling again waits briefly for them to settle. A virtual display switch notifies
    /// us directly (`virtualDisplayReady`) as soon as it settles instead of waiting here.
    private var refitSettle: Task<Void, Never>?
    /// One-shot follow-up check after a refit in case WindowServer or an async app (Electron)
    /// clamped or snapped a window back right after the display changed.
    private var refitVerify: Task<Void, Never>?
    private var fillTask: Task<Void, Never>?
    private var refitTask: Task<Void, Never>?
    private var refitStarted: ContinuousClock.Instant?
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
    private var observedNames: [String] = []
    private var registration: Task<Void, Never>?
    private var observedIsTerminal = false
    private var observeGeneration: UInt64 = 0
    private var ledger = WindowFillLedger<WindowKey>()
    private var textFocus: Bool?
    private var lastPointerDown: ContinuousClock.Instant?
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

    private var wantsApp: Bool { sessions.values.contains { $0.request?.bundleID != nil } }
    private var wantsPrompts: Bool { sessions.values.contains { $0.request?.reportPrompts == true } }
    private var wantsFill: Bool { wantsApp || sessions.values.contains { $0.fill } }
    private var wantsIgnoreStageManager: Bool {
        sessions.values.contains { $0.ignoreStageManager || $0.selection.bundleID != nil }
    }
    private var wantsFocus: Bool { sessions.values.contains { $0.focus } }
    private var wantsButtons: Bool { sessions.values.contains { $0.buttons && $0.buttonDisplay != nil } }

    func set(_ options: WindowOptions, for holder: ObjectIdentifier, onTextFocus: @escaping @Sendable (Bool) -> Void) {
        let hadFill = wantsFill
        let hadButtons = wantsButtons
        var wants = sessions[holder] ?? Wants(onTextFocus: onTextFocus)
        wants.onTextFocus = onTextFocus
        if let fill = options.fillWindows { wants.fill = fill }
        wants.selection.select(options.focusedAppBundleID)
        if wants.request?.bundleID != wants.selection.bundleID {
            wants.request = nil
            wants.lastApp = nil
            wants.focusGeneration &+= 1
        }
        let ignoredStrip = wantsIgnoreStageManager
        if let ignore = options.ignoreStageManager { wants.ignoreStageManager = ignore }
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
        if ignoredStrip != wantsIgnoreStageManager { screensChanged() }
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

    func sessionEnded(_ holder: ObjectIdentifier) async {
        let hadFill = wantsFill
        let hadButtons = wantsButtons
        let ignoredStrip = wantsIgnoreStageManager
        if var removed = sessions.removeValue(forKey: holder) {
            revokeButtonActions(&removed)
            update(hadFill: hadFill, hadButtons: hadButtons)
            if ignoredStrip != wantsIgnoreStageManager { screensChanged() }
            refreshPrompts()
            refreshAppFocus()
        }
        // A fill may still be returning from Accessibility and need its own rollback.
        // Include it even when another teardown already removed this holder.
        guard !wantsFill else { return }
        let restored = await withCheckedContinuation { continuation in
            let finished = Atomic(false)
            let finish: @Sendable (Bool) -> Void = { success in
                if !finished.exchange(true, ordering: .acquiringAndReleasing) { continuation.resume(returning: success) }
            }
            pendingWrites.notify(queue: .main) { finish(true) }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(600)) { finish(false) }
        }
        if !restored { log.error("putting back filled windows exceeded 600 ms before display release") }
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
        updateStageManager()
        watchScreens(wantsFill || wantsButtons || wantsPrompts)
        updateButtonsReconciliation(hadButtons: hadButtons)
        let needed = wantsFill || wantsFocus || wantsButtons || wantsPrompts
        if needed && activation == nil {
            activation = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                MainActor.assumeIsolated {
                    if let pid { self?.observe(pid) }
                    self?.screensChanged()
                }
            }
            if let front = NSWorkspace.shared.frontmostApplication { observe(front.processIdentifier) }
            workspaceChanges = [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didTerminateApplicationNotification,
                                NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didHideApplicationNotification,
                                NSWorkspace.didUnhideApplicationNotification].map { name in
                NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        if name == NSWorkspace.activeSpaceDidChangeNotification { self?.screensChanged() }
                        else { self?.refreshAppFocus() }
                    }
                }
            }
            log.info("watching the front app (fill \(self.wantsFill), text focus \(self.wantsFocus), window buttons \(self.wantsButtons))")
        } else if !needed, let activation {
            NSWorkspace.shared.notificationCenter.removeObserver(activation)
            self.activation = nil
            for token in workspaceChanges { NSWorkspace.shared.notificationCenter.removeObserver(token) }
            workspaceChanges.removeAll()
            detach()
            focusSettle?.cancel()
            textFocus = nil
            lastClick = nil
            log.info("stopped watching the front app")
        } else if needed, let front = NSWorkspace.shared.frontmostApplication {
            observe(front.processIdentifier)
            if !hadFill, wantsFill { fillFocusedWindow() }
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
        refreshPrompts()
        refreshAppFocus()
        if let stagePreferences {
            stageState = stagePreferences.state
            if observedPID != 0, notifications != observedNames { observe(observedPID) }
        }
        refitSettle?.cancel()
        if wantsButtons {
            scheduleWindowButtonsScan(after: Self.buttonsDebounceDelay)
        }
        guard wantsFill else { return }
        let delay = VirtualDisplayManager.isTransitioning ? Self.transitionFallbackDelay : Self.refitDelay
        refitSettle = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.measureStrips()
            guard !Task.isCancelled else { return }
            self?.refitFilledWindows()
        }
    }

    /// Called by `VirtualDisplayManager` once a virtual display is online, in its 2× mode, main,
    /// and any replaced display is offline. Refits immediately (retrying briefly if AppKit's
    /// `NSScreen.screens` hasn't caught up to CoreGraphics yet) instead of waiting behind
    /// `didChangeScreenParametersNotification`'s settle debounce.
    /// Returns whether windows may be resizing now, so the picture should wait for them.
    func virtualDisplayReady() -> Bool {
        refreshPrompts()
        refreshAppFocus()
        if wantsButtons {
            scheduleWindowButtonsScan(after: .milliseconds(100))
        }
        guard wantsFill else { return false }
        refitSettle?.cancel()
        refitSettle = nil
        if screenLayout() != nil {
            // A screen-change notification may have got here just before and started the same refit.
            return refitFilledWindows() || refitStarted.map { $0.duration(to: .now) < VirtualDisplayManager.postRefitSettle } == true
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
        return true
    }

    /// Fills again the windows whose screen changed (`WindowFillLedger.refits`), putting the
    /// frontmost window first so background apps never hold it up, pruning closed windows from the
    /// ledger, and scheduling one short follow-up check if a window didn't reach its target yet.
    /// Returns whether any window may be resized for it.
    @discardableResult
    private func refitFilledWindows() -> Bool {
        guard wantsFill, !VirtualDisplayManager.isTransitioning, let layout = screenLayout(),
              lastRefitLayout != layout else { return false }
        lastRefitLayout = layout
        let placements = self.placements
        axQueue.async { placements.state.withLock { $0.configure(layout.screenFrames) } }
        log.info("window layout changed: \(layout.frames.count) displays, ignoring Stage Manager \(wantsIgnoreStageManager)")
        refitVerify?.cancel()
        refitVerify = nil
        refitTask?.cancel()
        if observedApp != nil {
            fillFocusedWindow()
        }
        let appBox = observedApp.map(AXElementBox.init)
        let ledgerSnapshot = LedgerSnapshot(ledger: ledger)
        let clickStamp = lastPointerDown
        let mayResize = observedApp != nil || !ledger.entries.isEmpty
        if mayResize { refitStarted = .now }
        pendingWrites.enter()
        refitTask = Task { [weak self, pendingWrites] in
            defer { pendingWrites.leave() }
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
                }, screens: layout.frames, displayFrames: layout.screenFrames, preferring: layout.preferred, prioritizing: focusedKey)
                var moved = 0
                var refilled: [(key: WindowKey, filled: CGRect, target: CGRect)] = []
                var resizedOriginals: [(key: WindowKey, original: CGRect, filled: CGRect)] = []
                var pendingVerify: [(key: WindowKey, target: CGRect)] = []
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
                    // Remember even a clamped result immediately. A disconnect may beat verification.
                    refilled.append((refit.key, actual, refit.target))
                    if !reached || refit.key == focusedKey { pendingVerify.append((refit.key, refit.target)) }
                    moved += 1
                }
                let elapsed = ContinuousClock.now - started
                let millis = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
                return RefitOutcome(deadKeys: deadKeys, refilled: refilled, resizedOriginals: resizedOriginals,
                                    pendingVerify: pendingVerify, moved: moved, elapsedMillis: millis)
            }
            if self.wantsFill {
                for dead in outcome.deadKeys { self.ledger.forget(dead) }
                for item in outcome.refilled { self.ledger.refilled(item.key, filled: item.filled, target: item.target, displayFrame: layout.display(for: item.target)) }
                guard !Task.isCancelled else { return }
                if outcome.moved > 0 || !outcome.deadKeys.isEmpty {
                    self.log.info("screens changed: filled \(outcome.moved) window(s) in \(outcome.elapsedMillis) ms (pruned \(outcome.deadKeys.count), verifying \(outcome.pendingVerify.count))")
                }
                if !outcome.pendingVerify.isEmpty {
                    self.refitVerify = Task { [weak self] in
                        do { try await Task.sleep(for: Self.refitVerifyDelay) } catch { return }
                        self?.verifyRefittedWindows(outcome.pendingVerify, layout: layout, clickStamp: clickStamp)
                    }
                }
            } else if !outcome.resizedOriginals.isEmpty {
                self.restoreUncommitted(outcome.resizedOriginals)
            }
        }
        return mayResize
    }

    /// One-shot verification after `refitFilledWindows`: retries any window that stopped short or
    /// got snapped back before the user touched it, then commits the target so windows with a
    /// genuine maximum size or cell snapping never loop.
    private func verifyRefittedWindows(_ pending: [(key: WindowKey, target: CGRect)],
                                       layout: ScreenLayoutSnapshot, clickStamp: ContinuousClock.Instant?) {
        refitVerify = nil
        guard wantsFill, !VirtualDisplayManager.isTransitioning else { return }
        let userClicked = lastPointerDown != clickStamp
        let ledgerSnapshot = LedgerSnapshot(ledger: ledger)
        pendingWrites.enter()
        refitVerify = Task { [weak self, pendingWrites] in
            defer { pendingWrites.leave() }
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
                    guard !userClicked,
                          CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDragged) > 0.35,
                          WindowFillRule.isEligible(Self.traits(of: item.key.element)) else { continue }
                    if WindowFillRule.isSame(now, item.target) {
                        refilled.append((item.key, now, item.target))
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
                for item in outcome.refilled { self.ledger.refilled(item.key, filled: item.filled, target: item.target, displayFrame: layout.display(for: item.target)) }
                guard !Task.isCancelled else { return }
                self.refitVerify = nil
                if outcome.retried > 0 { self.log.info("refit follow-up resized \(outcome.retried) window(s)") }
            } else if !outcome.resizedOriginals.isEmpty {
                self.restoreUncommitted(outcome.resizedOriginals)
            }
        }
    }

    private static func displayID(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// Every screen's visible frame in Accessibility's coordinates, and which is Casement's
    /// virtual display, if one is up. Returns nil while an owned virtual display hasn't appeared
    /// in `NSScreen.screens` yet so windows are never mistakenly refitted onto the built-in display.
    private func screenLayout() -> ScreenLayoutSnapshot? {
        let screens = NSScreen.screens
        guard let mainHeight = screens.first?.frame.height else { return nil }
        let ids = screens.compactMap { Self.displayID($0) }
        guard ids.count == screens.count else { return nil }
        let screenFrames = screens.map { WindowFillRule.accessibilityFrame(ofVisibleFrame: $0.frame, mainDisplayHeight: mainHeight) }
        let virtualID = VirtualDisplayManager.ownedDisplayID
        let preferred = virtualID.flatMap { ids.firstIndex(of: $0) }
        if virtualID != nil, preferred == nil { return nil }
        reserves.configure(stageState, displays: Dictionary(uniqueKeysWithValues: zip(ids, screenFrames)))
        let frames = screens.enumerated().map { index, screen in
            var stage = stageState
            stage?.measuredStripWidth = reserves.widths[ids[index]]
            let target = WindowFillRule.usableFrame(visibleFrame: screen.visibleFrame, screenFrame: screen.frame,
                                                    stageManager: stage, ignoreStageManager: wantsIgnoreStageManager)
            return WindowFillRule.accessibilityFrame(ofVisibleFrame: target, mainDisplayHeight: mainHeight)
        }
        return ScreenLayoutSnapshot(ids: ids, frames: frames, preferred: preferred, screenFrames: screenFrames)
    }

    // MARK: Stage Manager

    private func updateStageManager() {
        guard wantsFill else {
            stagePreferences = nil
            lastRefitLayout = nil
            settledFrames.removeAll()
            lastSettled = nil
            checkMinimized?.cancel()
            preMinimizeFrames.removeAll()
            settleWindow?.cancel()
            for read in minimizeReads.values { read.cancel() }
            minimizeReads.removeAll()
            for task in restorations.values { task.cancel() }
            restorations.removeAll()
            return
        }
        if stagePreferences == nil {
            stagePreferences = StageManagerPreferences { [weak self] in self?.screensChanged() }
            screensChanged()
        }
    }

    private func measureStrips() async {
        guard let state = stageState, let strip = StageManagerLayout(state), !wantsIgnoreStageManager else { return }
        let tiles = await runAX { cancelled in cancelled() ? [] : StageManagerPreferences.tiles() }
        guard !Task.isCancelled, let layout = screenLayout() else { return }
        for (id, screen) in zip(layout.ids, layout.screenFrames) {
            let width = StageManagerLayout.measureStripWidth(from: tiles, in: screen, stripOnRight: strip.side == .right)
            let previous = reserves.widths[id]
            reserves.grow(id, measured: width ?? StageManagerLayout.baseline)
            if previous != reserves.widths[id] {
                log.info("Stage Manager display \(id) strip \(reserves.widths[id] ?? strip.width) pt, measured \(width ?? 0) pt")
            }
        }
    }

    private func rememberSettledWindow() {
        guard wantsFill, StageManagerLayout(stageState) != nil, !wantsIgnoreStageManager, let observedApp else { return }
        let app = AXElementBox(element: observedApp)
        settleWindow?.cancel()
        settleWindow = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard let self else { return }
            let result = await self.runAX { cancelled -> (WindowKey, CGRect)? in
                guard !cancelled(), let window = Self.focusedWindow(of: app.element),
                      WindowFillRule.isEligible(Self.traits(of: window)), let frame = Self.frame(of: window) else { return nil }
                return (WindowKey(window), frame)
            }
            guard !Task.isCancelled, let (key, frame) = result else { return }
            if self.preMinimizeFrames[key] != nil || self.minimizeReads[key] != nil {
                self.restoreAfterMinimize(key)
            } else {
                self.recordSettled(key, frame: frame)
            }
        }
    }

    private func recordSettled(_ key: WindowKey, frame: CGRect) {
        if settledFrames.count >= 128, let first = settledFrames.keys.first { settledFrames[first] = nil }
        settledFrames[key] = frame
        lastSettled = key
    }

    /// A minimize can activate another app before the old observer delivers its notification.
    private func checkLastWindowOnDeactivation() {
        guard let key = lastSettled, settledFrames[key] != nil else { return }
        lastSettled = nil
        checkMinimized?.cancel()
        checkMinimized = Task { [weak self] in
            guard let self else { return }
            let minimized = await self.runAX { cancelled in
                !cancelled() && Self.copyBool(key.element, kAXMinimizedAttribute)
            }
            if !Task.isCancelled, minimized { self.minimized(key) }
        }
    }

    private func minimized(_ key: WindowKey) {
        guard wantsFill, !wantsIgnoreStageManager, let strip = StageManagerLayout(stageState),
              let layout = screenLayout(), minimizeReads[key] == nil else { return }
        restorations.removeValue(forKey: key)?.cancel()
        let settled = settledFrames.removeValue(forKey: key)
        // A drag immediately followed by minimize can beat the settle timer. Never infer
        // position from the ledger: it describes the last fill, not the user's placement.
        minimizeReads[key] = Task { [weak self] in
            guard let self else { return }
            let live = await self.runAX { cancelled in
                cancelled() ? nil : Self.frame(of: key.element)
            }
            guard !Task.isCancelled else { return }
            self.minimizeReads[key] = nil
            guard self.preMinimizeFrames[key] == nil, let frame = live ?? settled,
                  let i = WindowFillRule.screen(for: frame, among: layout.screenFrames) else { return }
            if self.preMinimizeFrames.count >= 128, let first = self.preMinimizeFrames.keys.first {
                self.preMinimizeFrames[first] = nil
            }
            self.preMinimizeFrames[key] = MinimizedWindow(frame: frame, usable: layout.frames[i], displayID: layout.ids[i],
                                                          screen: layout.screenFrames[i], stripOnRight: strip.side == .right)
        }
    }

    private nonisolated enum RestoreResult: Sendable {
        case closed, retry, settled(CGRect)
    }

    private func restoreAfterMinimize(_ key: WindowKey) {
        guard wantsFill, !wantsIgnoreStageManager, restorations[key] == nil,
              preMinimizeFrames[key] != nil || minimizeReads[key] != nil else { return }
        let click = lastPointerDown
        restorations[key] = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.restorations[key] = nil } }
            await self.minimizeReads[key]?.value
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            guard self.wantsFill, !self.wantsIgnoreStageManager, !VirtualDisplayManager.isTransitioning,
                  let saved = self.preMinimizeFrames[key], let strip = StageManagerLayout(self.stageState),
                  let layout = self.screenLayout(), let i = layout.ids.firstIndex(of: saved.displayID) else { return }
            let untouched = click == self.lastPointerDown && saved.stripOnRight == (strip.side == .right)
            let log = self.log
            let result = await self.runAX { cancelled -> RestoreResult in
                guard !cancelled() else { return .retry }
                var minimized: CFTypeRef?
                let status = AXUIElementCopyAttributeValue(key.element, kAXMinimizedAttribute as CFString, &minimized)
                if status == .invalidUIElement { return .closed }
                guard status == .success, minimized as? Bool == false,
                      WindowFillRule.isEligible(Self.traits(of: key.element)),
                      let current = Self.frame(of: key.element) else { return .retry }
                guard untouched, !CGEventSource.buttonState(.combinedSessionState, button: .left),
                      CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDragged) > 0.35,
                      var origin = saved.restoreOrigin(current: current, displayID: layout.ids[i],
                                                       screen: layout.screenFrames[i], usable: layout.frames[i]),
                      let position = AXValueCreate(.cgPoint, &origin) else { return .settled(current) }
                guard !cancelled() else { return .retry }
                let write = AXUIElementSetAttributeValue(key.element, kAXPositionAttribute as CFString, position)
                log.info("Stage Manager restore after minimize: AXPosition status \(write.rawValue)")
                guard write == .success, let final = Self.frame(of: key.element) else { return .retry }
                return .settled(final)
            }
            guard !Task.isCancelled, self.preMinimizeFrames[key] == saved else { return }
            switch result {
            case .retry: return
            case .closed: self.ledger.forget(key)
            case .settled(let frame): self.recordSettled(key, frame: frame)
            }
            self.preMinimizeFrames[key] = nil
        }
    }

    // MARK: Desktop focus subscriptions

    func setFocus(_ request: HostFocusRequest?, for holder: ObjectIdentifier) {
        guard var wants = sessions[holder] else { return }
        let hadFill = wantsFill
        let old = wants.request
        guard request == nil || request?.bundleID == wants.selection.bundleID else { return }
        wants.request = request
        wants.focusGeneration &+= 1
        if request?.reportPrompts != true || request?.forcePromptSnapshot == true {
            wants.prompts.invalidate(clearTokens: request?.reportPrompts != true)
        }
        if old?.bundleID != request?.bundleID || old?.display != request?.display || request?.forceAppSnapshot == true {
            wants.lastApp = nil
        }
        sessions[holder] = wants
        update(hadFill: hadFill, hadButtons: wantsButtons)
        if let request, let id = request.bundleID, let deadline = wants.selection.launchDeadline, deadline > .now {
            sendApp(AppFocusSnapshot(displayID: request.display.id, bundleID: id, state: .launching), to: holder)
        }
        refreshPrompts()
        refreshAppFocus()
    }

    func appOpened(_ id: String, state: AppFocusState, for holder: ObjectIdentifier) {
        guard sessions[holder]?.selection.bundleID == id else { return }
        sessions[holder]?.selection.opened(state)
        sessions[holder]?.focusGeneration &+= 1
        guard let request = sessions[holder]?.request, request.bundleID == id else { return }
        sendApp(AppFocusSnapshot(displayID: request.display.id, bundleID: id, state: state), to: holder)
        if state != .notInstalled { refreshAppFocus() }
    }

    private func refreshPrompts() {
        guard wantsPrompts else {
            promptPoll?.cancel()
            promptPoll = nil
            promptTask?.cancel()
            needsPromptRescan = false
            return
        }
        if promptPoll == nil {
            promptPoll = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                    self?.refreshPrompts()
                }
            }
        }
        if promptTask != nil {
            needsPromptRescan = true
            return
        }
        needsPromptRescan = false
        promptTask = Task { [weak self] in
            guard let self else { return }
            await self.scanPrompts()
            self.promptTask = nil
            if self.needsPromptRescan { self.refreshPrompts() }
        }
    }

    private func scanPrompts() async {
        let front = NSWorkspace.shared.frontmostApplication
        let settings = front?.bundleIdentifier == AgentPolicy.systemSettingsBundleID ? front?.processIdentifier : nil
        for holder in Array(sessions.keys) {
            guard let wants = sessions[holder], let request = wants.request, request.reportPrompts else { continue }
            let bounds = Self.globalBounds(of: request.display)
            let candidates = await runAX { cancelled in
                cancelled() ? [] : PromptWatch.scan(display: bounds, secureInput: request.secureInput, settingsPID: settings)
            }
            guard !Task.isCancelled else { return }
            guard sessions[holder]?.focusGeneration == wants.focusGeneration else { continue }
            if let snapshot = sessions[holder]?.prompts.snapshot(candidates, displayID: request.display.id) {
                request.onPrompts(snapshot)
            }
        }
    }

    private func sendApp(_ snapshot: AppFocusSnapshot, to holder: ObjectIdentifier) {
        guard let request = sessions[holder]?.request, request.bundleID == snapshot.bundleID,
              request.display.id == snapshot.displayID, sessions[holder]?.lastApp != snapshot else { return }
        log.info("App Mode display \(snapshot.displayID): \(snapshot.state.rawValue, privacy: .public)")
        sessions[holder]?.lastApp = snapshot
        request.onApp(snapshot)
    }

    private func refreshAppFocus() {
        guard wantsApp else {
            needsAppRescan = false
            appFocusTask?.cancel()
            return
        }
        if appFocusTask != nil {
            needsAppRescan = true
            return
        }
        needsAppRescan = false
        pendingWrites.enter()
        appFocusTask = Task { [weak self, pendingWrites] in
            defer { pendingWrites.leave() }
            guard let self else { return }
            defer {
                self.appFocusTask = nil
                if self.needsAppRescan { self.refreshAppFocus() }
            }
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            while !Task.isCancelled {
                self.needsAppRescan = false
                for holder in Array(self.sessions.keys) {
                    guard !Task.isCancelled, let wants = self.sessions[holder],
                          let request = wants.request, let id = request.bundleID else { continue }
                    await self.scanApp(id, request: request, holder: holder, generation: wants.focusGeneration)
                }
                guard !self.needsAppRescan, let deadline = self.sessions.values.compactMap({
                    $0.request?.bundleID == nil ? nil : $0.selection.launchDeadline
                }).min() else { return }
                do { try await Task.sleep(until: min(deadline, .now + .milliseconds(400))) } catch { return }
            }
        }
    }

    private func launchPending(_ holder: ObjectIdentifier) -> Bool {
        guard let deadline = sessions[holder]?.selection.launchDeadline else { return false }
        if .now < deadline { return true }
        log.notice("App Mode launch deadline expired before a window appeared")
        sessions[holder]?.selection.launchDeadline = nil
        return false
    }

    private func scanApp(_ id: String, request: HostFocusRequest, holder: ObjectIdentifier, generation: UInt64) async {
        func checkLaunchDuringTransition() {
            if sessions[holder]?.selection.launchDeadline != nil, !launchPending(holder) {
                sendApp(AppFocusSnapshot(displayID: request.display.id, bundleID: id, state: .noWindow), to: holder)
            }
        }

        let display = Self.globalBounds(of: request.display)
        guard !VirtualDisplayManager.isTransitioning, let layout = screenLayout(),
              let index = layout.ids.firstIndex(of: request.display.id), WindowFillRule.isSame(display, layout.screenFrames[index]),
              let screen = NSScreen.screens.first(where: { Self.displayID($0) == request.display.id }) else {
            checkLaunchDuringTransition()
            return
        }
        let started = ContinuousClock.now
        let target = layout.frames[index]
        let menu = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        let pid = RunningApps.running(id)?.processIdentifier
        let known = Set(ledger.entries.keys)
        let log = self.log
        let placements = self.placements
        let result = await runAX { cancelled -> (AppFocusState, CGRect?, FillOutcome?) in
            guard let pid else { return (RunningApps.installedURL(id) == nil ? .notInstalled : .noWindow, nil, nil) }
            guard AXIsProcessTrusted() else {
                log.error("App Mode cannot fill or track windows without Accessibility permission")
                return (.noWindow, nil, nil)
            }
            guard !cancelled(), NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == id else {
                return (.noWindow, nil, nil)
            }
            let owner = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(owner, 0.25)
            guard let windows = Self.copyAttribute(owner, kAXWindowsAttribute) as? [AXUIElement] else {
                log.error("App Mode scan failed: AXWindows unavailable after \((ContinuousClock.now - started).formatted(.units(allowed: [.milliseconds])), privacy: .public)")
                return (.noWindow, nil, nil)
            }
            guard let visible = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else {
                log.error("App Mode scan failed: window list unavailable after \((ContinuousClock.now - started).formatted(.units(allowed: [.milliseconds])), privacy: .public)")
                return (.noWindow, nil, nil)
            }
            var candidates: [CGRect] = []
            for info in visible {
                guard !cancelled(), !VirtualDisplayManager.isTransitioning else { return (.noWindow, nil, nil) }
                guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                      info[kCGWindowLayer as String] as? Int == 0, (info[kCGWindowAlpha as String] as? Double ?? 0) > 0,
                      let bounds = info[kCGWindowBounds as String] as? [String: Any],
                      let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }
                candidates.append(frame)
            }
            // Prefer a window already on the captured display; otherwise bring the frontmost
            // eligible window from another display onto it.
            let ordered = candidates.filter { $0.intersects(display) } + candidates.filter { !$0.intersects(display) }
            for frame in ordered {
                guard !cancelled(), !VirtualDisplayManager.isTransitioning else { return (.noWindow, nil, nil) }
                let onDisplay = frame.intersects(display)
                let window: AXUIElement
                switch Self.matchAXWindow(in: windows, to: frame, owner: owner) {
                case .none: continue
                case .ambiguous:
                    if onDisplay { return (.ready, frame, nil) }
                    continue
                case .matched(let match): window = match
                }
                let traits = Self.traits(of: window)
                guard traits.role == kAXWindowRole, traits.subrole == kAXStandardWindowSubrole,
                      !traits.isModal, !traits.isMinimized else { continue }
                let key = WindowKey(window)
                if onDisplay {
                    guard !known.contains(key), !placements.state.withLock({ $0.contains(key, screens: layout.screenFrames) }),
                          WindowFillRule.isEligible(traits), !cancelled(), !VirtualDisplayManager.isTransitioning else {
                        return (.ready, frame, nil)
                    }
                } else {
                    guard WindowFillRule.isEligible(traits), !cancelled(), !VirtualDisplayManager.isTransitioning else {
                        continue
                    }
                }
                let actual = WindowFillRule.isSame(frame, target) ? frame : Self.setFrame(target, of: window) ?? frame
                guard actual.intersects(display) else { continue }
                if !onDisplay { AXUIElementPerformAction(window, kAXRaiseAction as CFString) }
                return (.ready, actual, FillOutcome(key: key, original: frame, filled: actual, target: target))
            }
            return (.noWindow, nil, nil)
        }
        log.debug("App Mode scan took \((ContinuousClock.now - started).formatted(.units(allowed: [.milliseconds])), privacy: .public)")
        if let fill = result.2 {
            if sessions[holder]?.request?.bundleID == id, sessions[holder]?.request?.display == request.display {
                if ledger.shouldFill(fill.key) {
                    ledger.recordFill(fill.key, original: fill.original, filled: fill.filled, target: target, displayFrame: display)
                }
            } else {
                restoreUncommitted([(fill.key, fill.original, fill.filled)])
            }
        }
        guard !Task.isCancelled, sessions[holder]?.focusGeneration == generation else { return }
        if VirtualDisplayManager.isTransitioning {
            checkLaunchDuringTransition()
            return
        }
        let rect = result.1.flatMap { PromptRule.normalized($0, in: display) }
        if result.0 != .ready, launchPending(holder) { return }
        sessions[holder]?.selection.launchDeadline = nil
        sendApp(AppFocusSnapshot(displayID: request.display.id, bundleID: id, state: result.0,
                                 x: rect.map { Double($0.minX) }, y: rect.map { Double($0.minY) },
                                 width: rect.map { Double($0.width) }, height: rect.map { Double($0.height) },
                                 menuBarHeight: menu), to: holder)
    }

    // MARK: Observing the front app

    private nonisolated struct Observation: @unchecked Sendable {
        let observer: AXObserver
        let app: AXUIElement
    }

    private var notifications: [String] {
        var names: [String] = []
        if wantsFocus { names.append(kAXFocusedUIElementChangedNotification) }
        if wantsFill || wantsButtons || wantsPrompts {
            names += [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification]
        }
        if wantsApp || wantsPrompts { names.append(kAXWindowCreatedNotification) }
        if wantsPrompts { names.append(kAXSheetCreatedNotification) }
        if wantsApp || (wantsFill && !wantsIgnoreStageManager && StageManagerLayout(stageState) != nil) {
            names += [kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
                      kAXWindowMovedNotification, kAXWindowResizedNotification]
        }
        return names
    }

    private func observe(_ pid: pid_t) {
        let names = notifications
        guard pid != observedPID || names != observedNames else { return }
        detach()
        guard pid != ProcessInfo.processInfo.processIdentifier, !names.isEmpty else { return }
        observedPID = pid
        observedNames = names
        let generation = observeGeneration
        let log = self.log
        registration = Task { [weak self] in
            guard let self else { return }
            let result = await self.runAX { cancelled -> Observation? in
                guard !cancelled() else { return nil }
                var created: AXObserver?
                let callback: AXObserverCallback = { _, element, notification, _ in
                    let name = notification as String
                    let box = AXElementBox(element: element)
                    MainActor.assumeIsolated { WindowAssist.shared.notified(name, element: box.element) }
                }
                let status = AXObserverCreate(pid, callback, &created)
                guard status == .success, let created else {
                    log.error("couldn't watch pid \(pid): AXObserverCreate status \(status.rawValue)")
                    return nil
                }
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.25)
                for name in names {
                    guard !cancelled() else { return nil }
                    let status = AXObserverAddNotification(created, app, name as CFString, nil)
                    if status != .success {
                        log.debug("AX registration \(name, privacy: .public) for pid \(pid) returned \(status.rawValue)")
                    }
                }
                return Observation(observer: created, app: app)
            }
            guard !Task.isCancelled, self.observeGeneration == generation else { return }
            self.registration = nil
            guard let result else { self.observedPID = 0; return }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(result.observer), .defaultMode)
            self.observer = result.observer
            self.observedApp = result.app
            self.observedIsTerminal = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier.map(TextFocusRule.terminals.contains) ?? false
            self.fillFocusedWindow()
            self.checkFocus(after: .zero)
            if self.wantsButtons { self.scheduleWindowButtonsScan(after: Self.buttonsDebounceDelay) }
        }
    }

    private func detach() {
        registration?.cancel()
        registration = nil
        observedNames = []
        checkLastWindowOnDeactivation()
        settleWindow?.cancel()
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
        if name != kAXFocusedUIElementChangedNotification {
            refreshAppFocus()
            if name != kAXWindowMovedNotification && name != kAXWindowResizedNotification { refreshPrompts() }
        }
        switch name {
        case kAXWindowMiniaturizedNotification: minimized(WindowKey(element))
        case kAXWindowDeminiaturizedNotification: restoreAfterMinimize(WindowKey(element))
        case kAXWindowMovedNotification, kAXWindowResizedNotification: rememberSettledWindow()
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
        lastPointerDown = instant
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
        rememberSettledWindow()
        // App Mode owns its chosen window and only that window.
        guard sessions.values.contains(where: { $0.fill && $0.selection.bundleID == nil }),
              let running = NSRunningApplication(processIdentifier: observedPID),
              !PromptRule.systemOwners.contains(running.executableURL?.lastPathComponent ?? ""),
              running.bundleIdentifier != "at.obdev.littlesnitch.agent" else { return }
        guard wantsFill, !VirtualDisplayManager.isTransitioning, let app = observedApp, let layout = screenLayout() else { return }
        fillTask?.cancel()
        let appBox = AXElementBox(element: app)
        let pid = observedPID
        let knownKeys = Set(ledger.entries.keys)
        let placements = self.placements
        pendingWrites.enter()
        fillTask = Task { [weak self, pendingWrites] in
            defer { pendingWrites.leave() }
            guard let self else { return }
            let outcome = await self.runAX { isCancelled -> FillOutcome? in
                guard !isCancelled(), let window = Self.focusedWindow(of: appBox.element) else { return nil }
                let key = WindowKey(window)
                guard !knownKeys.contains(key), !placements.state.withLock({ $0.contains(key, screens: layout.screenFrames) }) else { return nil }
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
                    self.ledger.recordFill(outcome.key, original: outcome.original, filled: outcome.filled, target: outcome.target,
                                           displayFrame: layout.display(for: outcome.target))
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
        axQueue.async(group: pendingWrites) {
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
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let screens = screenLayout()?.screenFrames
        let placements = self.placements
        ledger = WindowFillLedger<WindowKey>()
        let log = self.log
        axQueue.async(group: pendingWrites) {
            var count = 0
            let first = frontPID.flatMap { pid -> WindowKey? in
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 0.1)
                return Self.focusedWindow(of: app).map(WindowKey.init)
            }
            for key in snapshot.ledger.keys(prioritizing: first) {
                AXUIElementSetMessagingTimeout(key.element, 0.25)
                guard let current = Self.frame(of: key.element) else { continue }
                if let screens, let entry = snapshot.ledger.entries[key], screens.contains(entry.displayFrame),
                   !WindowFillRule.isSame(current, entry.filled) {
                    placements.state.withLock { $0.remember(key, screens: screens) }
                    continue
                }
                guard let original = snapshot.ledger.restoration(for: key, current: current) else { continue }
                if Self.setFrame(original, of: key.element) != nil { count += 1 }
            }
            if count > 0 { log.info("put back \(count) filled windows") }
        }
    }

    private nonisolated static func traits(of window: AXUIElement) -> WindowTraits {
        WindowTraits(role: copyString(window, kAXRoleAttribute), subrole: copyString(window, kAXSubroleAttribute),
                     isFullScreen: copyBool(window, "AXFullScreen"), isMinimized: copyBool(window, kAXMinimizedAttribute),
                     isModal: copyBool(window, kAXModalAttribute),
                     canMove: isSettable(window, kAXPositionAttribute), canResize: isSettable(window, kAXSizeAttribute))
    }

    nonisolated static func frame(of element: AXUIElement) -> CGRect? {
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

                guard case .matched(let windowElement) = matchAXWindow(in: axWindows, to: cgBounds) else { continue }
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

    private nonisolated static func matchAXWindow(in windows: [AXUIElement], to cgBounds: CGRect,
                                                  owner: AXUIElement? = nil) -> WindowMatch<AXUIElement> {
        WindowMatch.resolve(windows, bounds: cgBounds, frame: { window in
            AXUIElementSetMessagingTimeout(window, 0.25)
            return frame(of: window)
        }, focused: { owner.flatMap { copyElement($0, kAXFocusedWindowAttribute) } },
           main: { owner.flatMap { copyElement($0, kAXMainWindowAttribute) } })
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

    nonisolated static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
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

    nonisolated static func copyElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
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
    func setFocus(_ request: HostFocusRequest?, for holder: ObjectIdentifier) async {
        await WindowAssist.shared.setFocus(request, for: holder)
    }

    func appOpened(_ bundleID: String, state: AppFocusState, for holder: ObjectIdentifier) async {
        await WindowAssist.shared.appOpened(bundleID, state: state, for: holder)
    }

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
