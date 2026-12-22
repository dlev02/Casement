import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Synchronization
import VantageCore

/// A WindowServer window and its particular Accessibility object. A process can own many
/// windows. Keep the object we matched, and check it against the live WindowServer bounds
/// again before raising, resizing or delivering input. Never look up a substitute by title.
nonisolated final class WindowInputTarget: @unchecked Sendable {
    /// Pre-validated window geometry carried from `preparePointer` into `post` so one pointer
    /// event performs at most one WindowServer query instead of three.
    struct PreparedPointer: Sendable {
        let frame: CGRect
        let mainDisplayHeight: CGFloat
        /// False only when a passive move/drag hit the short-TTL cache and passed a live
        /// WindowServer frame + occlusion check; always true on clicks, releases, and cache refreshes.
        let requiresLiveHitTest: Bool
    }

    private struct PassiveCache: Sendable {
        var frame: CGRect
        var mainDisplayHeight: CGFloat
        var verifiedAtNanos: UInt64
    }

    private enum WindowServerCheck {
        case clear(CGRect)
        case occluded
        case unavailable
    }

    /// Short TTL for passive `.move` / `.drag` / `.scroll` AX focus cache (still combined with a
    /// live WindowServer frame + occlusion check on every event). Clicks, keys, paste, and guest
    /// button presses never use this cache and always perform full live AX verification.
    private static let passiveCacheTTL: UInt64 = 80_000_000

    private let pid: pid_t
    private let id: CGWindowID
    private let app: AXUIElement
    private let window: AXUIElement
    private let active = Mutex(true)
    private let passiveCache = Mutex<PassiveCache?>(nil)
    let canResize: Bool

    private init(pid: pid_t, id: CGWindowID, app: AXUIElement, window: AXUIElement) {
        self.pid = pid
        self.id = id
        self.app = app
        self.window = window
        var settable = DarwinBoolean(false)
        canResize = AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &settable) == .success && settable.boolValue
    }

    /// Public AX APIs don't provide a WindowServer number. Decline ambiguous matches, even
    /// when one of two overlapping windows is currently focused.
    @concurrent static func match(pid: pid_t, id: CGWindowID, title: String?) async -> WindowInputTarget? {
        guard AXIsProcessTrusted(), let frame = liveFrame(id: id, pid: pid) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        guard let windows = value(app, kAXWindowsAttribute) as? [AXUIElement], windows.count <= 256 else { return nil }
        var matches = windows.filter {
            AXUIElementSetMessagingTimeout($0, 0.15)
            return value($0, kAXMinimizedAttribute) as? Bool != true && sameFrame($0, frame)
        }
        if matches.count > 1, let title, !title.isEmpty {
            matches = matches.filter { value($0, kAXTitleAttribute) as? String == title }
        }
        guard matches.count == 1, let window = matches.first,
              value(window, kAXRoleAttribute) as? String == kAXWindowRole else { return nil }
        if let title, !title.isEmpty, let actual = value(window, kAXTitleAttribute) as? String,
           !actual.isEmpty, actual != title { return nil }
        return WindowInputTarget(pid: pid, id: id, app: app, window: window)
    }

    func invalidate() {
        active.withLock { $0 = false }
        passiveCache.withLock { $0 = nil }
    }

    static var unlocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool != true && session[kCGSessionOnConsoleKey] as? Bool == true
    }

    static func mayBeTile(_ frame: CGRect) -> Bool {
        guard frame.width <= 260, frame.height <= 260 else { return false }
        return StageManagerPreferences.tiles().contains { WindowFillRule.isSame($0, frame) }
    }

    /// A background menu-bar app can't reliably activate another app through NSWorkspace.
    /// Only reveal a still-visible Stage Manager tile, never unhide or reopen an app.
    @concurrent static func revealTile(id: CGWindowID, pid: pid_t) async {
        guard AXIsProcessTrusted(), unlocked, let frame = liveFrame(id: id, pid: pid), mayBeTile(frame) else { return }
        let owner = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(owner, 0.25)
        AXUIElementSetAttributeValue(owner, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }

    static func eligibleFrame(_ description: [String: Any], pid: pid_t) -> CGRect? {
        guard description[kCGWindowOwnerPID as String] as? pid_t == pid,
              description[kCGWindowLayer as String] as? Int == 0,
              description[kCGWindowIsOnscreen as String] as? Bool == true,
              let alpha = description[kCGWindowAlpha as String] as? CGFloat, alpha > 0,
              let sharing = description[kCGWindowSharingState as String] as? UInt32, sharing != CGWindowSharingType.none.rawValue,
              let bounds = description[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              rect.minX.isFinite, rect.minY.isFinite, (48...32_768).contains(rect.width),
              (48...32_768).contains(rect.height) else { return nil }
        return rect
    }

    static func liveFrame(id: CGWindowID, pid: pid_t) -> CGRect? {
        guard let records = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              let info = records.first, info[kCGWindowNumber as String] as? CGWindowID == id else { return nil }
        return eligibleFrame(info, pid: pid)
    }

    /// Mouse coordinates come from a zero-origin picture. An app can move while the picture
    /// stays unchanged, so convert to global points at the time of the actual event.
    var frame: CGRect? {
        guard active.withLock({ $0 }), Self.unlocked else { return nil }
        return Self.liveFrame(id: id, pid: pid)
    }

    @concurrent func resize(to size: CGSize) async -> Bool {
        guard canResize else { return false }
        // A remote drag can finish midway through a Stage Manager transition. AX still
        // knows the window's real size. Wait for its own WindowServer bounds, and only
        // bring the app forward if the user actually asked to resize a visible tile.
        var revealed = false
        for _ in 0..<24 {
            guard !Task.isCancelled, let frame, Self.value(window, kAXMinimizedAttribute) as? Bool == false else { return false }
            if Self.sameFrame(window, frame) { break }
            if !revealed, Self.mayBeTile(frame) {
                revealed = true
                await Self.revealTile(id: id, pid: pid)
            }
            do { try await Task.sleep(for: .milliseconds(35)) } catch { return false }
        }
        guard let frame, Self.sameFrame(window, frame), active.withLock({ $0 }) else { return false }
        var wanted = size
        guard let value = AXValueCreate(.cgSize, &wanted) else { return false }
        return AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) == .success
    }

    private var focused: Bool {
        guard Self.value(app, kAXFrontmostAttribute) as? Bool == true,
              let front = Self.value(app, kAXFocusedWindowAttribute) else { return false }
        return CFEqual(front, window)
    }

    /// Never activate another app on a passive move or a delayed release. Returns the verified
    /// live WindowServer frame on success so callers do not repeat the CoreGraphics query.
    private func focus(raise: Bool) -> CGRect? {
        guard let initial = frame, Self.value(window, kAXMinimizedAttribute) as? Bool == false else {
            passiveCache.withLock { $0 = nil }
            return nil
        }
        let inFront = focused
        if inFront, Self.sameFrame(window, initial) {
            recordPassiveCache(frame: initial)
            return initial
        }
        guard raise, active.withLock({ $0 }) else {
            passiveCache.withLock { $0 = nil }
            return nil
        }
        if !inFront {
            guard Self.sameFrame(window, initial) || Self.mayBeTile(initial) else {
                passiveCache.withLock { $0 = nil }
                return nil
            }
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        // Run on the injector's private serial queue. App activation (especially a Stage
        // Manager transition) completes after the AX call. Recheck before the first press.
        for _ in 0..<24 {
            guard let frame else {
                passiveCache.withLock { $0 = nil }
                return nil
            }
            if focused, Self.sameFrame(window, frame) {
                recordPassiveCache(frame: frame)
                return frame
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        passiveCache.withLock { $0 = nil }
        return nil
    }

    private func recordPassiveCache(frame: CGRect) {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let entry = PassiveCache(frame: frame, mainDisplayHeight: mainHeight, verifiedAtNanos: MonotonicClock.nanos())
        passiveCache.withLock { $0 = entry }
    }

    private func freshPassiveCache() -> PassiveCache? {
        let now = MonotonicClock.nanos()
        return passiveCache.withLock { cached in
            guard let cached, now &- cached.verifiedAtNanos <= Self.passiveCacheTTL else { return nil }
            return cached
        }
    }

    /// Single WindowServer query that validates this window's live eligibility + bounds AND checks
    /// that no visible window above it in Z-order (menu, sheet, alert, overlay, or another app)
    /// occludes the target point.
    private func checkWindowServer(pointForFrame: (CGRect) -> CGPoint) -> WindowServerCheck {
        guard let records = CGWindowListCopyWindowInfo(
            [.optionOnScreenAboveWindow, .optionIncludingWindow, .excludeDesktopElements], id
        ) as? [[String: Any]] else { return .unavailable }
        var targetFrame: CGRect?
        var aboveBounds: [CGRect] = []
        for record in records {
            guard let windowNumber = record[kCGWindowNumber as String] as? CGWindowID else { continue }
            if windowNumber == id {
                targetFrame = Self.eligibleFrame(record, pid: pid)
                break
            }
            guard let alpha = record[kCGWindowAlpha as String] as? CGFloat, alpha > 0.01,
                  let bounds = record[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width > 0, rect.height > 0 else { continue }
            aboveBounds.append(rect)
        }
        guard let live = targetFrame else { return .unavailable }
        let point = pointForFrame(live)
        guard live.contains(point) else { return .occluded }
        if aboveBounds.contains(where: { $0.contains(point) }) { return .occluded }
        return .clear(live)
    }

    private static func framesMatch(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1
            && abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
    }

    /// Validates a pointer event and returns its live window geometry once so `post` does not
    /// repeat CoreGraphics queries. Clicks (`.down` / `.up`) always perform full live AX focus,
    /// frame, and element hit-testing verification. Passive `.move` / `.drag` uses the short-TTL
    /// AX focus cache paired with a live WindowServer frame + occlusion check.
    func preparePointer(action: PointerAction, localPoint: CGPoint) -> PreparedPointer? {
        guard active.withLock({ $0 }) else { return nil }
        let isPassive = action == .move
        if isPassive, let cached = freshPassiveCache() {
            guard Self.unlocked else {
                passiveCache.withLock { $0 = nil }
                return nil
            }
            switch checkWindowServer(pointForFrame: { live in
                CGPoint(x: (localPoint.x + live.minX).clamped(live.minX, live.maxX - 1),
                        y: (localPoint.y + live.minY).clamped(live.minY, live.maxY - 1))
            }) {
            case .clear(let live) where Self.framesMatch(live, cached.frame):
                return PreparedPointer(frame: live, mainDisplayHeight: cached.mainDisplayHeight, requiresLiveHitTest: false)
            case .occluded:
                return nil
            case .unavailable:
                passiveCache.withLock { $0 = nil }
                return nil
            case .clear:
                // Window moved or resized: invalidate cache and re-verify live via AX.
                passiveCache.withLock { $0 = nil }
            }
        }
        guard let live = focus(raise: action == .down) else { return nil }
        let mainHeight = passiveCache.withLock { $0?.mainDisplayHeight } ?? CGDisplayBounds(CGMainDisplayID()).height
        return PreparedPointer(frame: live, mainDisplayHeight: mainHeight, requiresLiveHitTest: true)
    }

    func frameForPointer(press: Bool) -> CGRect? {
        if press { return focus(raise: true) }
        return frame
    }

    /// A deliberate paste may bring this window forward, just as its ⌘V would.
    /// Polls and last-moment checks never raise it.
    @concurrent func preparePaste() async -> Bool {
        !DisplayPower.isAsleep() && !IsSecureEventInputEnabled() && focus(raise: true) != nil
    }

    func canAccessClipboard() -> Bool {
        !DisplayPower.isAsleep() && !IsSecureEventInputEnabled() && focus(raise: false) != nil
    }

    func post(_ event: CGEvent, lastPointer: CGPoint, releasing: Bool, clipboard: ClipboardBridge?, prepared: PreparedPointer? = nil) {
        let type = event.type
        let press = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
        let key = type == .keyDown || type == .keyUp || type == .flagsChanged
        if releasing {
            // Teardown revokes the target before the injector's serial queue drains. Only
            // let its final releaseAll reach the same, still-focused window after revocation.
            guard type == .keyUp || type == .flagsChanged || type == .leftMouseUp || type == .rightMouseUp || type == .otherMouseUp,
                  Self.unlocked, let live = Self.liveFrame(id: id, pid: pid), focused, Self.sameFrame(window, live) else { return }
            if key {
                event.postToPid(pid)
                return
            }
            guard live.contains(event.location), hit(at: event.location) != nil,
                  let addressed = pointerEvent(event, frame: live, mainDisplayHeight: CGDisplayBounds(CGMainDisplayID()).height) else { return }
            addressed.postToPid(pid)
            return
        }

        if key {
            guard focus(raise: type == .keyDown) != nil else { return }
            if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
               event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]) == .maskCommand,
               [kVK_ANSI_C, kVK_ANSI_X].contains(Int(event.getIntegerValueField(.keyboardEventKeycode))) {
                clipboard?.expectWindowCopy()
            }
            guard active.withLock({ $0 }) else { return }
            event.postToPid(pid)
            return
        }

        if type == .scrollWheel {
            guard active.withLock({ $0 }) else { return }
            if let cached = freshPassiveCache() {
                guard Self.unlocked else {
                    passiveCache.withLock { $0 = nil }
                    return
                }
                switch checkWindowServer(pointForFrame: { live in
                    live.contains(lastPointer) ? lastPointer : CGPoint(x: live.midX, y: live.midY)
                }) {
                case .clear(let live) where Self.framesMatch(live, cached.frame):
                    event.location = live.contains(lastPointer) ? lastPointer : CGPoint(x: live.midX, y: live.midY)
                    guard let addressed = pointerEvent(event, frame: live, mainDisplayHeight: cached.mainDisplayHeight),
                          active.withLock({ $0 }) else { return }
                    addressed.postToPid(pid)
                    return
                case .occluded:
                    return
                case .unavailable:
                    passiveCache.withLock { $0 = nil }
                    return
                case .clear:
                    passiveCache.withLock { $0 = nil }
                }
            }
            guard let live = focus(raise: true) else { return }
            event.location = live.contains(lastPointer) ? lastPointer : CGPoint(x: live.midX, y: live.midY)
            let mainHeight = passiveCache.withLock { $0?.mainDisplayHeight } ?? CGDisplayBounds(CGMainDisplayID()).height
            guard live.contains(event.location), hit(at: event.location) != nil,
                  let addressed = pointerEvent(event, frame: live, mainDisplayHeight: mainHeight),
                  active.withLock({ $0 }) else { return }
            addressed.postToPid(pid)
            return
        }

        let live: CGRect
        let mainHeight: CGFloat
        let requiresLiveHitTest: Bool
        if let prepared {
            live = prepared.frame
            mainHeight = prepared.mainDisplayHeight
            requiresLiveHitTest = prepared.requiresLiveHitTest || press
        } else {
            guard let verified = focus(raise: press) else { return }
            live = verified
            mainHeight = passiveCache.withLock { $0?.mainDisplayHeight } ?? CGDisplayBounds(CGMainDisplayID()).height
            requiresLiveHitTest = true
        }
        guard live.contains(event.location) else { return }
        if requiresLiveHitTest {
            guard hit(at: event.location) != nil else { return }
        }
        guard let addressed = pointerEvent(event, frame: live, mainDisplayHeight: mainHeight),
              active.withLock({ $0 }) else { return }
        addressed.postToPid(pid)
    }

    /// Posting a plain CG mouse event to a process skips WindowServer's routing pass.
    /// AppKit needs both the window number and a local position. NSEvent's CG bridge
    /// flips Y around the primary display before the recipient flips it in its window.
    /// Setting CGEvent.location afterwards would discard that local position.
    private func pointerEvent(_ original: CGEvent, frame: CGRect, mainDisplayHeight: CGFloat) -> CGEvent? {
        let type: NSEvent.EventType
        switch original.type {
        case .leftMouseDown: type = .leftMouseDown
        case .leftMouseUp: type = .leftMouseUp
        case .rightMouseDown: type = .rightMouseDown
        case .rightMouseUp: type = .rightMouseUp
        case .otherMouseDown: type = .otherMouseDown
        case .otherMouseUp: type = .otherMouseUp
        case .leftMouseDragged: type = .leftMouseDragged
        case .rightMouseDragged: type = .rightMouseDragged
        case .otherMouseDragged: type = .otherMouseDragged
        case .mouseMoved, .scrollWheel: type = .mouseMoved
        default: return nil
        }
        let point = CGPoint(x: original.location.x - frame.minX,
                            y: mainDisplayHeight - (original.location.y - frame.minY))
        let clicks = original.getIntegerValueField(.mouseEventClickState)
        guard let addressed = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(id),
                                                  context: nil, eventNumber: 0, clickCount: Int(clicks), pressure: 0)?.cgEvent else { return nil }
        addressed.type = original.type
        addressed.flags = original.flags
        addressed.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(id))
        addressed.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(id))
        addressed.setIntegerValueField(.eventSourceUserData, value: original.getIntegerValueField(.eventSourceUserData))
        if original.type == .scrollWheel {
            for field: CGEventField in [.scrollWheelEventIsContinuous, .scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2,
                                        .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2,
                                        .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2,
                                        .scrollWheelEventScrollPhase, .scrollWheelEventMomentumPhase] {
                addressed.setIntegerValueField(field, value: original.getIntegerValueField(field))
            }
        } else {
            addressed.setIntegerValueField(.mouseEventButtonNumber, value: original.getIntegerValueField(.mouseEventButtonNumber))
        }
        return addressed
    }

    /// Browser guests never inject system events. Pressing the precise button that was
    /// hit-tested keeps a subsequent window swap from redirecting an approved click.
    @concurrent func pressButton(at unit: CGPoint, size: CGSize, approved: @Sendable () -> Bool) async -> Bool {
        guard approved(), (0...1).contains(unit.x), (0...1).contains(unit.y),
              !IsSecureEventInputEnabled(), let frame = focus(raise: false), frame.size == size else { return false }
        let point = CGPoint(x: frame.minX + unit.x * size.width, y: frame.minY + unit.y * size.height)
        guard frame.contains(point), let button = hit(at: point),
              let role = Self.value(button, kAXRoleAttribute) as? String,
              [kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, "AXLink"].contains(role),
              Self.hasNoSubrole(button),
              Self.value(button, kAXEnabledAttribute) as? Bool == true,
              self.frame == frame, focused, approved() else { return false }
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }

    /// A timeout or inaccessible element tells us nothing about a button's subrole.
    /// Only a definite absence rules out title-bar buttons and other special controls.
    private static func hasNoSubrole(_ element: AXUIElement) -> Bool {
        var result: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &result)
        return status == .noValue || status == .attributeUnsupported
    }

    /// Hit test the frontmost element as well as the window. A sheet, menu, alert or overlay
    /// at the same coordinates doesn't belong to the selected window.
    private func hit(at point: CGPoint) -> AXUIElement? {
        var element: AXUIElement?
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.15)
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &element) == .success,
              let element, AXUIElementSetMessagingTimeout(element, 0.15) == .success else { return nil }
        if CFEqual(element, window) { return element }
        guard let parent = Self.value(element, kAXWindowAttribute), CFEqual(parent, window) else { return nil }
        return element
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result
    }

    private static func sameFrame(_ window: AXUIElement, _ frame: CGRect) -> Bool {
        guard let position = value(window, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = value(window, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return false }
        var actual = CGRect.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &actual.origin),
              AXValueGetValue(size as! AXValue, .cgSize, &actual.size) else { return false }
        return abs(actual.minX - frame.minX) <= 1 && abs(actual.minY - frame.minY) <= 1 &&
            abs(actual.width - frame.width) <= 1 && abs(actual.height - frame.height) <= 1
    }
}
