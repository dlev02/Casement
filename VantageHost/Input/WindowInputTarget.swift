import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Synchronization

/// A WindowServer window and its particular Accessibility object. A process can own many
/// windows. Keep the object we matched, and check it against the live WindowServer bounds
/// again before raising, resizing or delivering input. Never look up a substitute by title.
nonisolated final class WindowInputTarget: @unchecked Sendable {
    private let pid: pid_t
    private let id: CGWindowID
    private let app: AXUIElement
    private let window: AXUIElement
    private let active = Mutex(true)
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

    func invalidate() { active.withLock { $0 = false } }

    static var unlocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool != true && session[kCGSessionOnConsoleKey] as? Bool == true
    }

    static func mayBeTile(_ size: CGSize) -> Bool { size.width <= 160 && size.height <= 160 }

    /// A background menu-bar app can't reliably activate another app through NSWorkspace.
    /// Only reveal a still-visible Stage Manager tile, never unhide or reopen an app.
    @concurrent static func revealTile(id: CGWindowID, pid: pid_t) async {
        guard AXIsProcessTrusted(), unlocked, let frame = liveFrame(id: id, pid: pid), mayBeTile(frame.size) else { return }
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
            if !revealed, Self.mayBeTile(frame.size) {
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

    /// Never activate another app on a passive move or a delayed release.
    private func focus(raise: Bool) -> Bool {
        guard let initial = frame, Self.value(window, kAXMinimizedAttribute) as? Bool == false else { return false }
        let inFront = focused
        if inFront, Self.sameFrame(window, initial) { return true }
        guard raise, active.withLock({ $0 }) else { return false }
        if !inFront {
            guard Self.sameFrame(window, initial) || Self.mayBeTile(initial.size) else { return false }
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        // Run on the injector's private serial queue. App activation (especially a Stage
        // Manager transition) completes after the AX call. Recheck before the first press.
        for _ in 0..<24 {
            guard let frame else { return false }
            if focused, Self.sameFrame(window, frame) { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    func frameForPointer(press: Bool) -> CGRect? {
        if press, !focus(raise: true) { return nil }
        return frame
    }

    /// A deliberate paste may bring this window forward, just as its ⌘V would.
    /// Polls and last-moment checks never raise it.
    @concurrent func preparePaste() async -> Bool {
        !DisplayPower.isAsleep() && !IsSecureEventInputEnabled() && focus(raise: true)
    }

    func canAccessClipboard() -> Bool {
        !DisplayPower.isAsleep() && !IsSecureEventInputEnabled() && focus(raise: false)
    }

    func post(_ event: CGEvent, lastPointer: CGPoint, releasing: Bool, clipboard: ClipboardBridge?) {
        let type = event.type
        let press = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
        let key = type == .keyDown || type == .keyUp || type == .flagsChanged
        let frame: CGRect
        if releasing {
            // Teardown revokes the target before the injector's serial queue drains. Only
            // let its final releaseAll reach the same, still-focused window after revocation.
            guard type == .keyUp || type == .flagsChanged || type == .leftMouseUp || type == .rightMouseUp || type == .otherMouseUp,
                  Self.unlocked, let live = Self.liveFrame(id: id, pid: pid), focused, Self.sameFrame(window, live) else { return }
            frame = live
        } else {
            guard focus(raise: press || type == .keyDown || type == .scrollWheel), let live = self.frame else { return }
            frame = live
        }
        if key {
            if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
               event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]) == .maskCommand,
               [kVK_ANSI_C, kVK_ANSI_X].contains(Int(event.getIntegerValueField(.keyboardEventKeycode))) {
                clipboard?.expectWindowCopy()
            }
        } else {
            if type == .scrollWheel {
                event.location = frame.contains(lastPointer) ? lastPointer : CGPoint(x: frame.midX, y: frame.midY)
            }
            guard frame.contains(event.location), hit(at: event.location) != nil,
                  let addressed = pointerEvent(event, frame: frame), releasing || active.withLock({ $0 }) else { return }
            addressed.postToPid(pid)
            return
        }
        guard releasing || active.withLock({ $0 }) else { return }
        event.postToPid(pid)
    }

    /// Posting a plain CG mouse event to a process skips WindowServer's routing pass.
    /// AppKit needs both the window number and a local position. NSEvent's CG bridge
    /// flips Y around the primary display before the recipient flips it in its window.
    /// Setting CGEvent.location afterwards would discard that local position.
    private func pointerEvent(_ original: CGEvent, frame: CGRect) -> CGEvent? {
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
                            y: CGDisplayBounds(CGMainDisplayID()).height - (original.location.y - frame.minY))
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
              !IsSecureEventInputEnabled(), focus(raise: false), let frame, frame.size == size else { return false }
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
