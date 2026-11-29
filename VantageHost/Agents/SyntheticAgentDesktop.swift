import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers
import VantageCore
import os

/// A synthetic host's desktop for agents: one pretend display with a few pretend apps and real
/// controls (a Casement Test window with Name and Password fields, a checkbox and OK/Cancel; a
/// note; System Settings on Privacy & Security; 1Password), drawn fresh for every screenshot.
/// Presses, values, clicks, typing and keys change it the way they would a real app (a click on
/// a field focuses it; a focused password field turns on pretend Secure Input), and every action
/// is logged and, with `eventLog`, appended to a JSONL file, so a test reads what happened.
/// Nothing here touches the real Mac's screen, pointer, keyboard or apps.
nonisolated final class SyntheticAgentDesktop: AgentDesktop, @unchecked Sendable {
    private let log = Logger(subsystem: "com.benjaminlevinson.vantage.host", category: "agents")
    private let eventLog: URL?

    struct Node {
        var role: String
        var axRole: String
        var label: String?
        var value: String?
        var frame: CGRect
        var actions: [AgentElementAction]
        var isSecure = false
        var depth = 1
        var isEnabled = true
    }

    struct Window {
        var title: String
        var frame: CGRect
        var nodes: [Node]
    }

    struct App {
        var pid: Int32
        var bundleID: String
        var name: String
        var color: (Double, Double, Double)
        var windows: [Window]
        var isHidden = false
    }

    private struct State {
        /// Front first.
        var apps: [App]
        var pointer = CGPoint(x: 720, y: 450)
        /// pid and node index of the focused field.
        var focus: (pid: Int32, window: Int, node: Int)?
        var pressed: (pid: Int32, window: Int, node: Int)?
        var clipboard = AgentClipboardText(text: "Pretend clipboard", isConcealed: false)
        var held: KeyModifiers = []
        var locked = false
        var personWatcher: (@Sendable () -> Void)?
        var leaseAgent: String?
    }

    private let state: Mutex<State>
    static let display = AgentDisplay(id: 1, name: "Pretend Display", frame: CGRect(x: 0, y: 0, width: 1440, height: 900), isMain: true)
    /// Apps that aren't running until an agent opens one.
    private static let installable: [(bundleID: String, name: String, color: (Double, Double, Double))] = [
        ("com.apple.Terminal", "Terminal", (0.2, 0.2, 0.22)), ("com.apple.Safari", "Safari", (0.1, 0.45, 0.9)),
        ("com.apple.TextEdit", "TextEdit", (0.55, 0.55, 0.6)), ("com.apple.mail", "Mail", (0.2, 0.55, 1)),
        ("me.drewlevinson.casement.host", "Casement Host", (0.35, 0.4, 0.5)),
    ]

    init(eventLog: URL? = nil) {
        self.eventLog = eventLog
        let test = App(pid: 9001, bundleID: "com.example.casementtest", name: "Casement Test", color: (0.42, 0.28, 0.75), windows: [
            Window(title: "Casement Test", frame: CGRect(x: 220, y: 130, width: 720, height: 480), nodes: [
                Node(role: "static text", axRole: "AXStaticText", label: "Status", value: "Ready", frame: CGRect(x: 250, y: 190, width: 400, height: 22), actions: []),
                Node(role: "text field", axRole: "AXTextField", label: "Name", value: "", frame: CGRect(x: 360, y: 250, width: 420, height: 28),
                     actions: [.setValue, .focus, .press]),
                Node(role: "secure text field", axRole: "AXSecureTextField", label: "Password", value: "", frame: CGRect(x: 360, y: 300, width: 420, height: 28),
                     actions: [.setValue, .focus, .press], isSecure: true),
                Node(role: "checkbox", axRole: "AXCheckBox", label: "Remember me", value: "0", frame: CGRect(x: 360, y: 350, width: 160, height: 22), actions: [.press]),
                Node(role: "list", axRole: "AXList", label: "Items", value: nil, frame: CGRect(x: 250, y: 395, width: 660, height: 110), actions: [.scrollToVisible]),
                Node(role: "row", axRole: "AXRow", label: "First item", value: nil, frame: CGRect(x: 260, y: 402, width: 640, height: 30), actions: [.press], depth: 2),
                Node(role: "row", axRole: "AXRow", label: "Second item", value: nil, frame: CGRect(x: 260, y: 436, width: 640, height: 30), actions: [.press], depth: 2),
                Node(role: "row", axRole: "AXRow", label: "Third item", value: nil, frame: CGRect(x: 260, y: 470, width: 640, height: 30), actions: [.press], depth: 2),
                Node(role: "button", axRole: "AXButton", label: "Cancel", value: nil, frame: CGRect(x: 680, y: 545, width: 110, height: 34), actions: [.press]),
                Node(role: "button", axRole: "AXButton", label: "OK", value: nil, frame: CGRect(x: 800, y: 545, width: 110, height: 34), actions: [.press]),
            ]),
        ])
        let notes = App(pid: 9002, bundleID: "com.example.notes", name: "Notes", color: (1, 0.78, 0.2), windows: [
            Window(title: "Shopping", frame: CGRect(x: 990, y: 170, width: 400, height: 430), nodes: [
                Node(role: "text area", axRole: "AXTextArea", label: "Note", value: "Milk\nCoffee", frame: CGRect(x: 1005, y: 215, width: 370, height: 370),
                     actions: [.setValue, .focus]),
            ]),
        ])
        let settings = App(pid: 9003, bundleID: "com.apple.systempreferences", name: "System Settings", color: (0.5, 0.5, 0.55), windows: [
            Window(title: "Privacy & Security", frame: CGRect(x: 60, y: 640, width: 520, height: 230), nodes: [
                Node(role: "button", axRole: "AXButton", label: "Accessibility", value: nil, frame: CGRect(x: 90, y: 700, width: 200, height: 28), actions: [.press]),
            ]),
        ])
        let passwords = App(pid: 9004, bundleID: "com.1password.1password", name: "1Password", color: (0.1, 0.35, 0.85), windows: [
            Window(title: "1Password", frame: CGRect(x: 640, y: 650, width: 420, height: 220), nodes: [
                Node(role: "text field", axRole: "AXTextField", label: "Search", value: "", frame: CGRect(x: 660, y: 700, width: 380, height: 28), actions: [.setValue]),
            ]),
        ])
        state = Mutex(State(apps: [test, notes, settings, passwords]))
    }

    // MARK: What happened

    private func record(_ event: String, _ fields: [String: JSONValue] = [:]) {
        var line = fields
        line["event"] = .string(event)
        line["time"] = .string(Date.now.formatted(.iso8601))
        log.info("pretend desktop: \(event, privacy: .public) \(JSONValue.object(fields).compactText, privacy: .public)")
        guard let eventLog else { return }
        var data = JSONValue.object(line).encoded()
        data.append(0x0A)
        if let handle = try? FileHandle(forWritingTo: eventLog) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: eventLog.path(percentEncoded: false), contents: data)
        }
    }

    /// For tests: lock or unlock the pretend Mac.
    func setLocked(_ locked: Bool) {
        state.withLock { $0.locked = locked }
    }

    /// The person moved the pretend Mac's own mouse (tests).
    func personTouched() {
        state.withLock { $0.personWatcher }?()
    }

    // MARK: AgentDesktop

    func displays() async -> [AgentDisplay] { [Self.display] }

    func apps() async -> [AgentApp] {
        state.withLock { state in
            state.apps.enumerated().map { index, app in
                AgentApp(pid: app.pid, bundleID: app.bundleID, name: app.name, isFront: index == 0, isHidden: app.isHidden,
                         windows: app.isHidden ? [] : app.windows.map { AgentWindow(title: $0.title, frame: $0.frame, displayID: Self.display.id) })
            }
        }
    }

    func app(at point: CGPoint) async -> (app: AgentApp?, windowTitle: String?) {
        let all = await apps()
        for app in all {
            if let window = app.windows.first(where: { $0.frame.contains(point) }) { return (app, window.title) }
        }
        return (nil, nil)
    }

    func readUI(pid: Int32, window choice: AgentWindowChoice, maxNodes: Int, maxDepth: Int) async throws -> AgentUITree {
        try state.withLock { state in
            guard let appIndex = state.apps.firstIndex(where: { $0.pid == pid }) else { throw AgentDesktopError.failed("That app quit.") }
            let app = state.apps[appIndex]
            let windowIndex: Int?
            switch choice {
            case .front: windowIndex = app.windows.isEmpty ? nil : 0
            case .index(let i): windowIndex = app.windows.indices.contains(i) ? i : nil
            case .title(let title): windowIndex = app.windows.firstIndex { $0.title.localizedCaseInsensitiveContains(title) }
            }
            let agentApp = AgentApp(pid: app.pid, bundleID: app.bundleID, name: app.name, isFront: appIndex == 0, isHidden: app.isHidden,
                                    windows: app.windows.map { AgentWindow(title: $0.title, frame: $0.frame, displayID: Self.display.id) })
            guard let windowIndex else {
                return AgentUITree(app: agentApp, windowTitle: nil, nodes: [], truncated: false, note: "\(app.name) has no such window.")
            }
            let window = app.windows[windowIndex]
            var nodes = [AgentUINode(ref: "\(pid):\(windowIndex):w", depth: 0, role: "window", axRole: "AXWindow", label: window.title, value: nil,
                                     frame: window.frame, actions: [.raise], isSecure: false, isFocused: false, isEnabled: true)]
            for (index, node) in window.nodes.enumerated() where node.depth <= maxDepth {
                let focused = state.focus.map { $0 == (pid, windowIndex, index) } ?? false
                nodes.append(AgentUINode(ref: "\(pid):\(windowIndex):\(index)", depth: node.depth, role: node.role, axRole: node.axRole,
                                         label: node.label, value: node.isSecure ? nil : node.value, frame: node.frame,
                                         actions: node.isSecure ? [] : node.actions, isSecure: node.isSecure, isFocused: focused, isEnabled: node.isEnabled))
            }
            let truncated = nodes.count > maxNodes
            return AgentUITree(app: agentApp, windowTitle: window.title, nodes: Array(nodes.prefix(maxNodes)), truncated: truncated, note: nil)
        }
    }

    func perform(_ action: AgentElementAction, on ref: String, value: String?) async throws {
        let parts = ref.split(separator: ":").map(String.init)
        guard parts.count == 3, let pid = Int32(parts[0]), let window = Int(parts[1]) else { throw AgentDesktopError.failed("That element is gone.") }
        if parts[2] == "w" {
            if action == .raise { bringForward(pid) }
            return
        }
        guard let index = Int(parts[2]) else { throw AgentDesktopError.failed("That element is gone.") }
        try state.withLock { state in
            guard let a = state.apps.firstIndex(where: { $0.pid == pid }), state.apps[a].windows.indices.contains(window),
                  state.apps[a].windows[window].nodes.indices.contains(index) else { throw AgentDesktopError.failed("That element is gone.") }
            switch action {
            case .setValue:
                state.apps[a].windows[window].nodes[index].value = value ?? ""
            case .focus:
                state.focus = (pid, window, index)
            case .press:
                Self.press(&state, a, window, index)
            default:
                break
            }
        }
        let node = state.withLock { $0.apps.first { $0.pid == pid }?.windows[window].nodes[index] }
        var fields: [String: JSONValue] = ["element": .string(node?.label ?? ref), "role": .string(node?.role ?? "")]
        if action == .setValue, node?.isSecure == false { fields["value"] = .string(value ?? "") }
        record(action.rawValue, fields)
    }

    /// A button's press: OK and Cancel say so in the status line; a checkbox toggles; a field
    /// takes the focus.
    private static func press(_ state: inout State, _ a: Int, _ w: Int, _ index: Int) {
        let node = state.apps[a].windows[w].nodes[index]
        switch node.axRole {
        case "AXButton":
            if let status = state.apps[a].windows[w].nodes.firstIndex(where: { $0.label == "Status" }) {
                state.apps[a].windows[w].nodes[status].value = "\(node.label ?? "Button") pressed"
            }
        case "AXCheckBox":
            state.apps[a].windows[w].nodes[index].value = node.value == "1" ? "0" : "1"
        case "AXTextField", "AXSecureTextField", "AXTextArea":
            state.focus = (state.apps[a].pid, w, index)
        case "AXRow":
            if let status = state.apps[a].windows[w].nodes.firstIndex(where: { $0.label == "Status" }) {
                state.apps[a].windows[w].nodes[status].value = "\(node.label ?? "Row") selected"
            }
        default:
            break
        }
    }

    func pointerLocation() async -> CGPoint { state.withLock { $0.pointer } }

    func handler(for target: AgentOpenTarget) async -> (bundleID: String?, name: String)? {
        switch target {
        case .app(let name):
            let running = state.withLock { $0.apps.map { ($0.bundleID, $0.name) } }
            if let match = (running + Self.installable.map { ($0.bundleID, $0.name) }).first(where: {
                $0.0.caseInsensitiveCompare(name) == .orderedSame || $0.1.caseInsensitiveCompare(name) == .orderedSame
            }) { return (match.0, match.1) }
            return nil
        case .url(let url):
            return url.scheme == "mailto" ? ("com.apple.mail", "Mail") : ("com.apple.Safari", "Safari")
        case .file:
            return ("com.apple.TextEdit", "TextEdit")
        }
    }

    func open(_ target: AgentOpenTarget, activate: Bool) async throws -> String {
        guard let handler = await handler(for: target), let bundleID = handler.bundleID else { throw AgentDesktopError.failed("Nothing opens that.") }
        let title: String = switch target {
        case .app(let name): name
        case .url(let url): url.host() ?? url.absoluteString
        case .file(let url): url.lastPathComponent
        }
        let pid: Int32 = state.withLock { state in
            if let existing = state.apps.first(where: { $0.bundleID == bundleID }) { return existing.pid }
            let info = Self.installable.first { $0.bundleID == bundleID }
            let pid = 9100 + Int32(state.apps.count)
            let window = Window(title: title, frame: CGRect(x: 300 + Double(state.apps.count) * 24, y: 160 + Double(state.apps.count) * 24, width: 640, height: 420),
                                nodes: [Node(role: "text area", axRole: "AXTextArea", label: "Content", value: "", frame: CGRect(x: 320, y: 220, width: 600, height: 340),
                                             actions: [.setValue, .focus])])
            state.apps.append(App(pid: pid, bundleID: bundleID, name: handler.name, color: info?.color ?? (0.4, 0.4, 0.45), windows: [window]))
            return pid
        }
        if activate { bringForward(pid) }
        record("open", ["what": .string(title), "app": .string(handler.name), "front": .bool(activate)])
        return activate ? "Opened \(title) in \(handler.name), in front." : "Opened \(title) in \(handler.name), behind the app in front."
    }

    func activate(pid: Int32) async throws {
        guard state.withLock({ $0.apps.contains { $0.pid == pid } }) else { throw AgentDesktopError.failed("That app quit.") }
        bringForward(pid)
    }

    private func bringForward(_ pid: Int32) {
        let name: String? = state.withLock { state in
            guard let index = state.apps.firstIndex(where: { $0.pid == pid }) else { return nil }
            var app = state.apps.remove(at: index)
            app.isHidden = false
            state.apps.insert(app, at: 0)
            return app.name
        }
        if let name { record("activate", ["app": .string(name)]) }
    }

    func readClipboard() async -> AgentClipboardText { state.withLock { $0.clipboard } }

    func writeClipboard(_ text: String) async {
        state.withLock { $0.clipboard = AgentClipboardText(text: text, isConcealed: false) }
        record("clipboard", ["characters": .number(Double(text.count))])
    }

    func macState() async -> AgentMacState {
        state.withLock { state in
            let secure = state.focus.map { focus in
                state.apps.first { $0.pid == focus.pid }?.windows[focus.window].nodes[focus.node].isSecure ?? false
            } ?? false
            return AgentMacState(isLocked: state.locked, isSecureInputOn: secure, blockingPrompt: nil, frontBundleID: state.apps.first?.bundleID)
        }
    }

    func input(for display: AgentDisplay) -> any AgentInput {
        Input(desktop: self, origin: display.frame.origin)
    }

    func watchPerson(_ onInput: (@Sendable () -> Void)?) async {
        state.withLock { $0.personWatcher = onInput }
    }

    func showLease(agentName: String?, color: Int) async {
        state.withLock { $0.leaseAgent = agentName }
        if let agentName { record("pointerBorrowed", ["agent": .string(agentName)]) }
    }

    // MARK: Input

    private final class Input: AgentInput, @unchecked Sendable {
        let desktop: SyntheticAgentDesktop
        let origin: CGPoint
        init(desktop: SyntheticAgentDesktop, origin: CGPoint) {
            self.desktop = desktop
            self.origin = origin
        }

        func pointer(_ event: PointerEvent) { desktop.pointer(event, at: CGPoint(x: origin.x + Double(event.x), y: origin.y + Double(event.y))) }
        func scroll(_ event: ScrollEvent) { desktop.record("scroll", ["dx": .number(Double(event.deltaX)), "dy": .number(Double(event.deltaY))]) }
        func key(_ event: KeyEvent) { desktop.key(event) }
        func type(_ text: String) { desktop.type(text) }
        func releaseAll() { desktop.state.withLock { $0.held = [] } }
    }

    private func pointer(_ event: PointerEvent, at point: CGPoint) {
        var note: (String, [String: JSONValue])?
        state.withLock { state in
            state.pointer = point
            guard event.action == .down || event.action == .up else { return }
            // The topmost window under the point, then the control in it.
            for (a, app) in state.apps.enumerated() where !app.isHidden {
                guard let w = app.windows.firstIndex(where: { $0.frame.contains(point) }) else { continue }
                let hit = app.windows[w].nodes.lastIndex { $0.frame.contains(point) && $0.axRole != "AXList" && $0.axRole != "AXStaticText" }
                if event.action == .down {
                    if a != 0 {
                        // A click on a window behind brings its app forward, as on a Mac.
                        let raised = state.apps.remove(at: a)
                        state.apps.insert(raised, at: 0)
                    }
                    state.pressed = hit.map { (state.apps[0].pid, w, $0) }
                    note = ("pointerDown", ["x": .number(point.x.rounded()), "y": .number(point.y.rounded()), "app": .string(app.name),
                                            "element": hit.map { .string(app.windows[w].nodes[$0].label ?? "") } ?? .null])
                } else if let pressed = state.pressed, let hit, pressed == (state.apps[0].pid, w, hit) {
                    Self.press(&state, 0, w, hit)
                    note = ("click", ["element": .string(state.apps[0].windows[w].nodes[hit].label ?? ""), "app": .string(state.apps[0].name)])
                    state.pressed = nil
                }
                return
            }
            if event.action == .down { note = ("pointerDown", ["x": .number(point.x.rounded()), "y": .number(point.y.rounded()), "app": "desktop"]) }
        }
        if let note { record(note.0, note.1) }
    }

    private func key(_ event: KeyEvent) {
        guard event.isDown else { return }
        let name = AgentChord.keyCodes.first { $0.value == event.keyCode }?.key ?? "\(event.keyCode)"
        var modifiers: [String] = []
        if event.modifiers.contains(.control) { modifiers.append("ctrl") }
        if event.modifiers.contains(.option) { modifiers.append("opt") }
        if event.modifiers.contains(.shift) { modifiers.append("shift") }
        if event.modifiers.contains(.command) { modifiers.append("cmd") }
        let chord = (modifiers + [name]).joined(separator: "+")
        if chord == "cmd+v", let text = state.withLock({ $0.clipboard.text }) {
            type(text)
            return
        }
        state.withLock { state in
            if name == "delete", let focus = state.focus {
                let a = state.apps.firstIndex { $0.pid == focus.pid }!
                var value = state.apps[a].windows[focus.window].nodes[focus.node].value ?? ""
                if !value.isEmpty { value.removeLast() }
                state.apps[a].windows[focus.window].nodes[focus.node].value = value
            }
        }
        record("key", ["chord": .string(chord), "app": .string(state.withLock { $0.apps.first?.name ?? "" })])
    }

    private func type(_ text: String) {
        let target: (String, Bool)? = state.withLock { state in
            guard let focus = state.focus, let a = state.apps.firstIndex(where: { $0.pid == focus.pid }), a == 0 else { return nil }
            state.apps[a].windows[focus.window].nodes[focus.node].value = (state.apps[a].windows[focus.window].nodes[focus.node].value ?? "") + text
            let node = state.apps[a].windows[focus.window].nodes[focus.node]
            return (node.label ?? "field", node.isSecure)
        }
        if let target {
            record("type", ["element": .string(target.0), "text": .string(target.1 ? "(hidden)" : text)])
        } else {
            record("type", ["element": .null, "text": .string(text), "note": "no field had the focus"])
        }
    }

    // MARK: Drawing

    func screenshot(display: AgentDisplay, region: CGRect?, pixelSize: CGSize, format: AgentImageFormat) async throws -> Data {
        guard let image = render(region: region ?? display.frame, pixelSize: pixelSize) else { throw AgentDesktopError.failed("Couldn't draw the screen.") }
        return try Self.encode(image, format: format)
    }

    /// The whole pretend display at 2x, for a synthetic host's stream.
    func picture() -> CGImage? {
        render(region: Self.display.frame, pixelSize: CGSize(width: Self.display.frame.width * 2, height: Self.display.frame.height * 2))
    }

    private func render(region: CGRect, pixelSize: CGSize) -> CGImage? {
        let width = max(1, Int(pixelSize.width)), height = max(1, Int(pixelSize.height))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Draw in global points, top left origin.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: CGFloat(width) / region.width, y: -CGFloat(height) / region.height)
        context.translateBy(x: -region.minX, y: -region.minY)
        let snapshot = state.withLock { ($0.apps, $0.pointer, $0.focus) }
        let (apps, pointer, focus) = snapshot
        // Desktop.
        let colors = [CGColor(srgbRed: 0.33, green: 0.24, blue: 0.55, alpha: 1), CGColor(srgbRed: 0.85, green: 0.6, blue: 0.75, alpha: 1)] as CFArray
        if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 1440, y: 900), options: [])
        }
        // Menu bar.
        context.setFillColor(CGColor(gray: 1, alpha: 0.75))
        context.fill(CGRect(x: 0, y: 0, width: 1440, height: 26))
        Self.text(context, "  \(apps.first?.name ?? "")", at: CGPoint(x: 10, y: 6), size: 13, bold: true)
        // Windows, back to front.
        for app in apps.reversed() where !app.isHidden {
            for window in app.windows.reversed() {
                Self.drawWindow(context, window, app: app, isFront: app.pid == apps.first?.pid, focus: focus)
            }
        }
        // The pointer.
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.setStrokeColor(CGColor(gray: 1, alpha: 1))
        context.setLineWidth(1.2)
        context.beginPath()
        context.move(to: pointer)
        context.addLine(to: CGPoint(x: pointer.x, y: pointer.y + 18))
        context.addLine(to: CGPoint(x: pointer.x + 5, y: pointer.y + 13))
        context.addLine(to: CGPoint(x: pointer.x + 12, y: pointer.y + 13))
        context.closePath()
        context.drawPath(using: .fillStroke)
        return context.makeImage()
    }

    private static func drawWindow(_ context: CGContext, _ window: Window, app: App, isFront: Bool, focus: (pid: Int32, window: Int, node: Int)?) {
        let frame = window.frame
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: 8), blur: isFront ? 30 : 14, color: CGColor(gray: 0, alpha: 0.35))
        context.setFillColor(CGColor(gray: 0.97, alpha: 1))
        context.addPath(CGPath(roundedRect: frame, cornerWidth: 12, cornerHeight: 12, transform: nil))
        context.fillPath()
        context.restoreGState()
        // Title bar with traffic lights.
        for (index, color) in [(1.0, 0.37, 0.34), (1.0, 0.74, 0.18), (0.16, 0.79, 0.25)].enumerated() {
            context.setFillColor(isFront ? CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1) : CGColor(gray: 0.8, alpha: 1))
            context.fillEllipse(in: CGRect(x: frame.minX + 16 + Double(index) * 20, y: frame.minY + 14, width: 12, height: 12))
        }
        text(context, window.title, at: CGPoint(x: frame.midX - Double(window.title.count) * 3.6, y: frame.minY + 12), size: 13, bold: true)
        context.setFillColor(CGColor(srgbRed: app.color.0, green: app.color.1, blue: app.color.2, alpha: 1))
        context.fill(CGRect(x: frame.minX, y: frame.minY + 40, width: frame.width, height: 2))
        let windowIndex = app.windows.firstIndex { $0.title == window.title } ?? 0
        for (index, node) in window.nodes.enumerated() {
            let r = node.frame
            let focused = focus.map { $0 == (app.pid, windowIndex, index) } ?? false
            switch node.axRole {
            case "AXButton":
                let isDefault = node.label == "OK"
                context.setFillColor(isDefault ? CGColor(srgbRed: 0.42, green: 0.28, blue: 0.75, alpha: 1) : CGColor(gray: 1, alpha: 1))
                context.addPath(CGPath(roundedRect: r, cornerWidth: 8, cornerHeight: 8, transform: nil))
                context.fillPath()
                context.setStrokeColor(CGColor(gray: 0.75, alpha: 1))
                context.addPath(CGPath(roundedRect: r, cornerWidth: 8, cornerHeight: 8, transform: nil))
                context.strokePath()
                text(context, node.label ?? "", at: CGPoint(x: r.midX - Double((node.label ?? "").count) * 4, y: r.minY + 9), size: 14,
                     bold: isDefault, color: isDefault ? CGColor(gray: 1, alpha: 1) : CGColor(gray: 0.1, alpha: 1))
            case "AXTextField", "AXSecureTextField", "AXTextArea":
                text(context, node.label ?? "", at: CGPoint(x: r.minX - 100, y: r.minY + 6), size: 14)
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(r)
                context.setStrokeColor(focused ? CGColor(srgbRed: 0.42, green: 0.28, blue: 0.75, alpha: 1) : CGColor(gray: 0.7, alpha: 1))
                context.setLineWidth(focused ? 3 : 1)
                context.stroke(r)
                context.setLineWidth(1)
                let shown = node.isSecure ? String(repeating: "•", count: node.value?.count ?? 0) : (node.value ?? "")
                for (line, part) in shown.split(separator: "\n", omittingEmptySubsequences: false).prefix(14).enumerated() {
                    text(context, String(part), at: CGPoint(x: r.minX + 8, y: r.minY + 6 + Double(line) * 22), size: 15)
                }
            case "AXCheckBox":
                context.setStrokeColor(CGColor(gray: 0.5, alpha: 1))
                context.stroke(CGRect(x: r.minX, y: r.minY + 2, width: 18, height: 18))
                if node.value == "1" { text(context, "✓", at: CGPoint(x: r.minX + 3, y: r.minY + 2), size: 15, bold: true) }
                text(context, node.label ?? "", at: CGPoint(x: r.minX + 28, y: r.minY + 3), size: 14)
            case "AXStaticText":
                text(context, "\(node.label ?? ""): \(node.value ?? "")", at: CGPoint(x: r.minX, y: r.minY + 3), size: 15, bold: true)
            case "AXList":
                context.setStrokeColor(CGColor(gray: 0.82, alpha: 1))
                context.stroke(r)
            case "AXRow":
                text(context, node.label ?? "", at: CGPoint(x: r.minX + 10, y: r.minY + 7), size: 14)
            default:
                text(context, node.label ?? "", at: CGPoint(x: r.minX, y: r.minY + 6), size: 14)
            }
        }
    }

    private static func text(_ context: CGContext, _ string: String, at point: CGPoint, size: CGFloat, bold: Bool = false,
                             color: CGColor = CGColor(gray: 0.1, alpha: 1)) {
        guard !string.isEmpty else { return }
        let font = CTFontCreateWithName((bold ? "HelveticaNeue-Bold" : "HelveticaNeue") as CFString, size, nil)
        let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: color] as CFDictionary
        guard let attributed = CFAttributedStringCreate(nil, string as CFString, attributes) else { return }
        let line = CTLineCreateWithAttributedString(attributed)
        context.saveGState()
        // Text draws upright in a flipped context: flip it back around its baseline.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: point.x, y: point.y + size)
        CTLineDraw(line, context)
        context.restoreGState()
    }

    static func encode(_ image: CGImage, format: AgentImageFormat) throws -> Data {
        let data = NSMutableData()
        let type = format == .png ? UTType.png : UTType.jpeg
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw AgentDesktopError.failed("Couldn't encode the screenshot.")
        }
        CGImageDestinationAddImage(destination, image, format == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary : nil)
        guard CGImageDestinationFinalize(destination) else { throw AgentDesktopError.failed("Couldn't encode the screenshot.") }
        return data as Data
    }
}
