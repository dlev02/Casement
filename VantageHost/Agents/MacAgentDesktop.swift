import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Synchronization
import VantageCore
import os

/// The real Mac as agents see and use it: ScreenCaptureKit stills (Casement Host's own windows
/// left out), the accessibility tree, the running apps (`RunningApps`), NSWorkspace for opening
/// and bringing apps forward, the pasteboard, and the same input path devices use
/// (`HostEnvironment.makeInputSink`, so agents get the virtual HID pointer and keyboard where the
/// build has them, CGEvents otherwise). A listen-only tap hears the person's own keyboard and
/// mouse while agents are busy, skipping Casement's own events.
nonisolated final class MacAgentDesktop: AgentDesktop, @unchecked Sendable {
    private let log = Log("agents")
    private let makeInputSink: (@Sendable (CGRect, Bool) -> any InputSink)?

    private struct State {
        var generation = 0
        /// Apps asked to expose their web content (Electron).
        var manualAccessibility: Set<pid_t> = []
        var inputs: [UInt32: SinkInput] = [:]
    }

    private let state = Mutex(State())
    private let elements = ElementCache()

    /// Elements from the latest reads, by ref (AX elements aren't Sendable, so a lock of their own).
    private final class ElementCache: @unchecked Sendable {
        private let lock = NSLock()
        private var elements: [String: AXUIElement] = [:]
        private var order: [String] = []

        func add(_ refs: [(String, AXUIElement)]) {
            lock.lock()
            defer { lock.unlock() }
            for (ref, element) in refs {
                elements[ref] = element
                order.append(ref)
            }
            if order.count > 4000 {
                for old in order.prefix(order.count - 4000) { elements[old] = nil }
                order.removeFirst(order.count - 4000)
            }
        }

        func element(_ ref: String) -> AXUIElement? {
            lock.lock()
            defer { lock.unlock() }
            return elements[ref]
        }
    }
    @MainActor private static let tap = PersonTap()

    init(makeInputSink: (@Sendable (CGRect, Bool) -> any InputSink)?) {
        self.makeInputSink = makeInputSink
    }

    // MARK: Displays and pictures

    func displays() async -> [AgentDisplay] {
        await MainActor.run {
            NSScreen.screens.compactMap { screen -> AgentDisplay? in
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
                let id = CGDirectDisplayID(number.uint32Value)
                return AgentDisplay(id: id, name: screen.localizedName, frame: CGDisplayBounds(id), isMain: CGDisplayIsMain(id) != 0)
            }
        }
    }

    func screenshot(display: AgentDisplay, region: CGRect?, pixelSize: CGSize, format: AgentImageFormat) async throws -> Data {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == display.id }) else {
            throw AgentDesktopError.failed("That display isn't available to capture.")
        }
        // Casement Host's own windows (the approval panel, the pointer border, the curtain) never.
        let own = content.windows.filter { $0.owningApplication?.processID == getpid() }
        let filter = SCContentFilter(display: scDisplay, excludingWindows: own)
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(pixelSize.width))
        configuration.height = max(1, Int(pixelSize.height))
        configuration.showsCursor = true
        configuration.capturesAudio = false
        if let region {
            configuration.sourceRect = CGRect(x: region.minX - display.frame.minX, y: region.minY - display.frame.minY,
                                              width: region.width, height: region.height)
        }
        let started = ContinuousClock.now
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        let data = try SyntheticAgentDesktop.encode(image, format: format)
        log.info("agent screenshot \(configuration.width)×\(configuration.height) \(format.rawValue, privacy: .public) \(data.count) bytes in \((ContinuousClock.now - started).components.attoseconds / 1_000_000_000_000_000) ms")
        return data
    }

    // MARK: Apps and windows

    private static func windowList() -> [[String: Any]] {
        (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
    }

    private static func bounds(_ window: [String: Any]) -> CGRect? {
        guard let dictionary = window[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: dictionary)
    }

    func apps() async -> [AgentApp] {
        let list = await RunningApps.shared.currentList()
        let windows = Self.windowList()
        let displays = await displays()
        return list.map { app in
            let own = windows.filter { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == app.pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
            return AgentApp(pid: app.pid, bundleID: app.bundleID, name: app.name, isFront: app.isFront, isHidden: app.isHidden,
                            windows: own.compactMap { window in
                                guard let frame = Self.bounds(window) else { return nil }
                                return AgentWindow(title: window[kCGWindowName as String] as? String ?? "", frame: frame,
                                                   displayID: displays.first { $0.frame.intersects(frame) }?.id)
                            })
        }
    }

    func app(at point: CGPoint) async -> (app: AgentApp?, windowTitle: String?) {
        // Front to back; any layer (the Dock and menu bar count), but not windows nobody can see.
        for window in Self.windowList() {
            guard let frame = Self.bounds(window), frame.contains(point),
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { continue }
            if pid == getpid(), AgentLeaseOverlay.windowNumbers.withLock({ $0 }).contains(window[kCGWindowNumber as String] as? Int ?? -1) { continue }
            let running = NSRunningApplication(processIdentifier: pid)
            let name = running?.localizedName ?? window[kCGWindowOwnerName as String] as? String ?? "an app"
            let app = AgentApp(pid: pid, bundleID: running?.bundleIdentifier, name: name, isFront: running?.isActive ?? false,
                               isHidden: running?.isHidden ?? false, windows: [])
            return (app, window[kCGWindowName as String] as? String)
        }
        return (nil, nil)
    }

    // MARK: The accessibility tree

    func readUI(pid: Int32, window choice: AgentWindowChoice, maxNodes: Int, maxDepth: Int) async throws -> AgentUITree {
        guard AXIsProcessTrusted() else { throw AgentDesktopError.failed("Casement Host doesn't have Accessibility, so it can't read apps.") }
        let started = ContinuousClock.now
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        var note: String?
        let first = state.withLock { $0.manualAccessibility.insert(pid).inserted }
        if first, AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
            note = "Asked the app to expose its web content; read again if it looks empty."
            log.info("set AXManualAccessibility on pid \(pid)")
        }
        let windows = (Self.copy(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        let window: AXUIElement?
        switch choice {
        case .front: window = (Self.copy(app, kAXFocusedWindowAttribute)).map { $0 as! AXUIElement } ?? windows.first
        case .index(let i): window = windows.indices.contains(i) ? windows[i] : nil
        case .title(let title): window = windows.first { (Self.copy($0, kAXTitleAttribute) as? String)?.localizedCaseInsensitiveContains(title) == true }
        }
        let running = NSRunningApplication(processIdentifier: pid)
        let agentApp = AgentApp(pid: pid, bundleID: running?.bundleIdentifier, name: running?.localizedName ?? "App",
                                isFront: running?.isActive ?? false, isHidden: running?.isHidden ?? false, windows: [])
        guard let window else { return AgentUITree(app: agentApp, windowTitle: nil, nodes: [], truncated: false, note: "No such window.") }
        let generation = state.withLock { state -> Int in
            state.generation += 1
            return state.generation
        }
        var nodes: [AgentUINode] = []
        var refs: [(String, AXUIElement)] = []
        var truncated = false
        func visit(_ element: AXUIElement, depth: Int) {
            guard nodes.count < maxNodes else { truncated = true; return }
            let role = Self.copy(element, kAXRoleAttribute) as? String ?? "AXUnknown"
            let subrole = Self.copy(element, kAXSubroleAttribute) as? String
            let frame = Self.frame(element)
            let label = [kAXTitleAttribute, kAXDescriptionAttribute, "AXLabel", kAXPlaceholderValueAttribute]
                .lazy.compactMap { Self.copy(element, $0) as? String }.first { !$0.isEmpty }
            let isSecure = role == kAXSecureTextFieldSubrole || subrole == kAXSecureTextFieldSubrole
            var value: String?
            if !isSecure {
                let raw = Self.copy(element, kAXValueAttribute)
                if let text = raw as? String { value = String(text.prefix(200)) } else if let number = raw as? NSNumber { value = number.stringValue }
            }
            var actionNames: CFArray?
            AXUIElementCopyActionNames(element, &actionNames)
            var actions: [AgentElementAction] = []
            for name in (actionNames as? [String]) ?? [] {
                switch name {
                case kAXPressAction: actions.append(.press)
                case kAXShowMenuAction: actions.append(.showMenu)
                case kAXConfirmAction: actions.append(.confirm)
                case kAXIncrementAction: actions.append(.increment)
                case kAXDecrementAction: actions.append(.decrement)
                case kAXRaiseAction: actions.append(.raise)
                case "AXScrollToVisible": actions.append(.scrollToVisible)
                default: break
                }
            }
            var settable: DarwinBoolean = false
            if !isSecure, AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue { actions.append(.setValue) }
            var focusable: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(element, kAXFocusedAttribute as CFString, &focusable) == .success, focusable.boolValue { actions.append(.focus) }
            let visible = frame.map { $0.width > 0 && $0.height > 0 } ?? false
            // Unlabelled containers that do nothing aren't worth a line; their children are.
            let worthALine = depth == 0 || (visible && (label != nil || value != nil || !actions.isEmpty || isSecure))
            var childDepth = depth
            if worthALine {
                let ref = "\(pid):\(generation):\(refs.count)"
                refs.append((ref, element))
                nodes.append(AgentUINode(ref: ref, depth: depth, role: Self.roleName(role, subrole: subrole), axRole: role, label: label, value: value,
                                         frame: frame, actions: isSecure ? [] : actions, isSecure: isSecure,
                                         isFocused: Self.copy(element, kAXFocusedAttribute) as? Bool ?? false,
                                         isEnabled: Self.copy(element, kAXEnabledAttribute) as? Bool ?? true))
                childDepth = depth + 1
            }
            guard childDepth <= maxDepth, !isSecure else { return }
            for child in (Self.copy(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                visit(child, depth: childDepth)
                if truncated { return }
            }
        }
        visit(window, depth: 0)
        elements.add(refs)
        let title = Self.copy(window, kAXTitleAttribute) as? String
        log.info("read_ui pid \(pid): \(nodes.count) nodes in \((ContinuousClock.now - started).components.attoseconds / 1_000_000_000_000_000) ms")
        return AgentUITree(app: agentApp, windowTitle: title, nodes: nodes, truncated: truncated, note: note)
    }

    func perform(_ action: AgentElementAction, on ref: String, value: String?) async throws {
        guard let element = elements.element(ref) else { throw AgentDesktopError.failed("That element is gone; call read_ui again.") }
        AXUIElementSetMessagingTimeout(element, 1.0)
        // Checked again at the moment of acting: a field can turn into a password field.
        let role = Self.copy(element, kAXRoleAttribute) as? String, subrole = Self.copy(element, kAXSubroleAttribute) as? String
        if role == kAXSecureTextFieldSubrole || subrole == kAXSecureTextFieldSubrole { throw AgentDesktopError.failed(AgentPolicy.secureText) }
        let error: AXError
        switch action {
        case .press: error = AXUIElementPerformAction(element, kAXPressAction as CFString)
        case .showMenu: error = AXUIElementPerformAction(element, kAXShowMenuAction as CFString)
        case .confirm: error = AXUIElementPerformAction(element, kAXConfirmAction as CFString)
        case .increment: error = AXUIElementPerformAction(element, kAXIncrementAction as CFString)
        case .decrement: error = AXUIElementPerformAction(element, kAXDecrementAction as CFString)
        case .raise: error = AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        case .scrollToVisible: error = AXUIElementPerformAction(element, "AXScrollToVisible" as CFString)
        case .setValue: error = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, (value ?? "") as CFString)
        case .focus: error = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        log.info("agent \(action.rawValue, privacy: .public) on \(role ?? "?", privacy: .public): AXError \(error.rawValue)")
        guard error == .success else { throw AgentDesktopError.failed("The app didn't take that (accessibility error \(error.rawValue)).") }
    }

    private static func copy(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = copy(element, kAXPositionAttribute), let size = copy(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        AXValueGetValue(position as! AXValue, .cgPoint, &origin)
        AXValueGetValue(size as! AXValue, .cgSize, &extent)
        return CGRect(origin: origin, size: extent)
    }

    /// "AXPopUpButton" → "pop-up button".
    static func roleName(_ role: String, subrole: String?) -> String {
        switch role {
        case "AXButton": return subrole == "AXCloseButton" ? "close button" : "button"
        case "AXTextField": return subrole == kAXSecureTextFieldSubrole ? "secure text field" : "text field"
        case "AXSecureTextField": return "secure text field"
        case "AXStaticText": return "static text"
        case "AXTextArea": return "text area"
        case "AXCheckBox": return "checkbox"
        case "AXRadioButton": return "radio button"
        case "AXPopUpButton": return "pop-up button"
        case "AXMenuButton": return "menu button"
        case "AXComboBox": return "combo box"
        case "AXWebArea": return "web area"
        case "AXScrollArea": return "scroll area"
        case "AXTabGroup": return "tab group"
        case "AXDisclosureTriangle": return "disclosure triangle"
        default:
            var name = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
            name = name.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
            return name.lowercased()
        }
    }

    // MARK: Opening and focus

    func pointerLocation() async -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private static func applicationURL(named name: String) -> URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return url }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                       home.appending(path: "Applications").path(percentEncoded: false)]
        let file = name.hasSuffix(".app") ? name : "\(name).app"
        for folder in folders {
            let url = URL(fileURLWithPath: folder).appending(path: file)
            if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) { return url }
        }
        return nil
    }

    func handler(for target: AgentOpenTarget) async -> (bundleID: String?, name: String)? {
        let url: URL?
        switch target {
        case .app(let name): url = Self.applicationURL(named: name)
        case .url(let address): url = NSWorkspace.shared.urlForApplication(toOpen: address)
        case .file(let file): url = NSWorkspace.shared.urlForApplication(toOpen: file)
        }
        guard let url else { return nil }
        let bundle = Bundle(url: url)
        return (bundle?.bundleIdentifier, FileManager.default.displayName(atPath: url.path(percentEncoded: false)).replacingOccurrences(of: ".app", with: ""))
    }

    func open(_ target: AgentOpenTarget, activate: Bool) async throws -> String {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activate
        configuration.addsToRecentItems = false
        do {
            switch target {
            case .app(let name):
                guard let url = Self.applicationURL(named: name) else { throw AgentDesktopError.failed("There's no app called \(name) on this Mac.") }
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                return "Opened \(name)\(activate ? "" : " behind the app in front")."
            case .url(let url):
                _ = try await NSWorkspace.shared.open(url, configuration: configuration)
                return "Opened \(url.absoluteString)."
            case .file(let file):
                guard let app = NSWorkspace.shared.urlForApplication(toOpen: file) else { throw AgentDesktopError.failed("Nothing on this Mac opens that file.") }
                _ = try await NSWorkspace.shared.open([file], withApplicationAt: app, configuration: configuration)
                return "Opened \(file.lastPathComponent)."
            }
        } catch let error as AgentDesktopError {
            throw error
        } catch {
            throw AgentDesktopError.failed("macOS couldn't open that: \(error.localizedDescription)")
        }
    }

    func activate(pid: Int32) async throws {
        guard NSRunningApplication(processIdentifier: pid) != nil else { throw AgentDesktopError.failed("That app quit.") }
        await RunningApps.shared.perform(.activate, pid: pid, bundleID: nil)
    }

    // MARK: The clipboard and the Mac's state

    private static let concealedTypes = [NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
                                         NSPasteboard.PasteboardType("org.nspasteboard.TransientType")]

    func readClipboard() async -> AgentClipboardText {
        await MainActor.run {
            let board = NSPasteboard.general
            let concealed = board.types?.contains { Self.concealedTypes.contains($0) } ?? false
            return AgentClipboardText(text: concealed ? nil : board.string(forType: .string), isConcealed: concealed)
        }
    }

    func writeClipboard(_ text: String) async {
        await MainActor.run {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    /// Prompts no agent may act around: when one is on screen, acting waits for the person.
    private static let promptOwners: Set<String> = ["SecurityAgent", "UserNotificationCenter", "coreautha", "LocalAuthenticationRemoteService",
                                                     "universalAccessAuthWarn", "loginwindow"]

    func macState() async -> AgentMacState {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let locked = session?["CGSSessionScreenIsLocked"] as? Bool == true
        let saver = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.ScreenSaver.Engine").contains { !$0.isTerminated }
        var prompt: String?
        for window in Self.windowList() {
            if let owner = window[kCGWindowOwnerName as String] as? String, Self.promptOwners.contains(owner),
               (window[kCGWindowLayer as String] as? Int ?? 0) >= 0, (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
               let frame = Self.bounds(window), frame.width > 40 {
                prompt = "A security prompt (\(owner))"
                break
            }
        }
        let ownKeyWindow = await MainActor.run { NSApp.isActive || AgentApprovalPanel.isShowing }
        if prompt == nil, ownKeyWindow { prompt = "Casement Host's own window" }
        return AgentMacState(isLocked: locked, isScreenSaverRunning: saver, isDisplayAsleep: DisplayPower.isAsleep(),
                             isSecureInputOn: IsSecureEventInputEnabled(), blockingPrompt: prompt,
                             frontBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }

    // MARK: Input

    func input(for display: AgentDisplay) -> any AgentInput {
        state.withLock { state in
            if let existing = state.inputs[display.id] { existing.sink.updateDisplayFrame(display.frame); return existing }
            let sink: any InputSink = makeInputSink?(display.frame, false) ?? NoInput()
            let input = SinkInput(sink: sink)
            state.inputs[display.id] = input
            return input
        }
    }

    /// Lets go of the input paths (Agents turned off).
    func releaseInputs() {
        let inputs = state.withLock { state -> [SinkInput] in
            defer { state.inputs.removeAll() }
            return Array(state.inputs.values)
        }
        for input in inputs { input.releaseAll() }
    }

    final class SinkInput: AgentInput, @unchecked Sendable {
        let sink: any InputSink
        init(sink: any InputSink) { self.sink = sink }
        func pointer(_ event: PointerEvent) { sink.handle(event) }
        func scroll(_ event: ScrollEvent) { sink.handle(event) }
        func key(_ event: KeyEvent) { sink.handle(event) }
        func type(_ text: String) { sink.typeText(text) }
        func releaseAll() { sink.releaseAll() }
    }

    private final class NoInput: InputSink, @unchecked Sendable {
        func updateDisplayFrame(_ frame: CGRect) {}
        func updateDisplay(id: UInt32, frame: CGRect) {}
        func followPointer() {}
        func setGlideRate(_ stepsPerSecond: Double) {}
        func handle(_ event: PointerEvent) {}
        func handle(_ event: StylusEvent) {}
        func handle(_ event: TouchEvent) {}
        func handle(_ event: ScrollEvent) {}
        func handle(_ event: KeyEvent) {}
        func typeText(_ text: String) {}
        func pressPaste() {}
        func releaseAll() {}
    }

    func watchPerson(_ onInput: (@Sendable () -> Void)?) async {
        await MainActor.run { Self.tap.set(onInput) }
    }

    func showLease(agentName: String?, color: Int) async {
        await MainActor.run { AgentLeaseOverlay.shared.show(agentName: agentName, color: color) }
    }
}

/// A listen-only event tap on the session for the person's own keyboard, mouse and trackpad,
/// skipping what Casement posted (the injected-event marker, or one of its virtual HID devices).
@MainActor
private final class PersonTap {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    fileprivate var onInput: (@Sendable () -> Void)?

    func set(_ onInput: (@Sendable () -> Void)?) {
        self.onInput = onInput
        if onInput == nil { stop() } else { start() }
    }

    private func start() {
        guard port == nil else { return }
        let types: [CGEventType] = [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .mouseMoved,
                                    .leftMouseDragged, .rightMouseDragged, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask,
                                           callback: personTapCallback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            Log("agents").error("couldn't listen for the person's input; device input still pauses agents")
            return
        }
        self.port = port
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        self.source = source
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private func stop() {
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        port = nil
        source = nil
    }

    fileprivate func reenable() {
        if let port { CGEvent.tapEnable(tap: port, enable: true) }
    }
}

nonisolated private func personTapCallback(_: CGEventTapProxy, type: CGEventType, event: CGEvent, info: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let info else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<PersonTap>.fromOpaque(info).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated { tap.reenable() }
        return Unmanaged.passUnretained(event)
    }
    let ours = event.getIntegerValueField(.eventSourceUserData) == VantageProtocol.injectedEventMarker
        || VirtualHIDInput.isCasementDevice(senderID: UInt64(bitPattern: event.getIntegerValueField(VirtualHIDInput.senderField)))
    if !ours { MainActor.assumeIsolated { tap.onInput }?() }
    return Unmanaged.passUnretained(event)
}
