import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VantageCore
import os

/// A synthetic host's running apps: a fixed set of apps with icons drawn here, so a
/// simulator can exercise the whole Apps rail. Activating one brings it to the front (and logs
/// it), Hide hides it, Quit removes it until it is opened again. `cycleEvery` (DEBUG
/// `--synthetic-app-cycle <seconds>`) brings the next app forward on its own every so often, as
/// if someone at the Mac were switching, while a device is subscribed.
actor SyntheticApps: HostApps {
    private struct App {
        let pid: Int32
        let bundleID: String
        let name: String
        /// Two colours for the icon's gradient and the glyph drawn on it.
        let colors: (UInt32, UInt32)
        let glyph: String
        var isHidden = false
    }

    private let log = Log(.apps)
    private var apps: [App]
    private let installed: [App]
    /// Pids, most recently used first; the first is the front app.
    private var order: [Int32]
    private var subscribers: [ObjectIdentifier: @Sendable ([RunningApp]) -> Void] = [:]
    private var icons: [String: Data] = [:]
    private let cycleEvery: Duration?
    private var cycler: Task<Void, Never>?

    init(cycleEvery: Duration? = nil) {
        self.cycleEvery = cycleEvery
        apps = [
            App(pid: 501, bundleID: "com.apple.finder", name: "Finder", colors: (0x5AC8FA, 0x0A84FF), glyph: "☺"),
            App(pid: 502, bundleID: "com.apple.Safari", name: "Safari", colors: (0x64D2FF, 0x0040DD), glyph: "◎"),
            App(pid: 503, bundleID: "com.apple.mail", name: "Mail", colors: (0x70D7FF, 0x007AFF), glyph: "✉"),
            App(pid: 504, bundleID: "com.apple.MobileSMS", name: "Messages", colors: (0x86F08A, 0x28C840), glyph: "☁"),
            App(pid: 505, bundleID: "com.apple.Notes", name: "Notes", colors: (0xFFE27A, 0xFFB800), glyph: "✎"),
            App(pid: 506, bundleID: "com.apple.iCal", name: "Calendar", colors: (0xFFFFFF, 0xE9E9EE), glyph: "28"),
            App(pid: 507, bundleID: "com.apple.Music", name: "Music", colors: (0xFF6B81, 0xFA2D48), glyph: "♫"),
            App(pid: 508, bundleID: "com.apple.dt.Xcode", name: "Xcode", colors: (0x5E9CFF, 0x1C3F94), glyph: "⚒"),
            App(pid: 509, bundleID: "com.apple.Terminal", name: "Terminal", colors: (0x3A3A3C, 0x111111), glyph: ">_"),
            App(pid: 510, bundleID: "com.apple.Preview", name: "Preview", colors: (0xA1E3FF, 0x3A9BDC), glyph: "◐"),
            App(pid: 511, bundleID: "com.apple.iWork.Pages", name: "Pages", colors: (0xFFB15C, 0xFF8A00), glyph: "¶"),
            App(pid: 512, bundleID: "com.apple.systempreferences", name: "System Settings", colors: (0xAEAEB2, 0x636366), glyph: "⚙"),
            App(pid: 513, bundleID: "at.studio.AsideBrowser", name: "Aside Browser", colors: (0x8E82FF, 0x4C36AE), glyph: "A"),
        ]
        installed = apps
        order = [502, 509, 508, 505, 503, 501, 504, 506, 507, 510, 511, 512, 513]
    }

    func subscribe(_ holder: ObjectIdentifier, onChange: @escaping @Sendable ([RunningApp]) -> Void) {
        subscribers[holder] = onChange
        onChange(list())
        if let cycleEvery, cycler == nil {
            cycler = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: cycleEvery) } catch { return }
                    await self?.bringNextForward()
                }
            }
        }
    }

    func unsubscribe(_ holder: ObjectIdentifier) {
        subscribers[holder] = nil
        if subscribers.isEmpty {
            cycler?.cancel()
            cycler = nil
        }
    }

    func focusState(_ bundleID: String) -> AppFocusState {
        guard installed.contains(where: { $0.bundleID == bundleID }) else { return .notInstalled }
        return apps.contains(where: { $0.bundleID == bundleID && !$0.isHidden }) ? .ready : .noWindow
    }

    func open(bundleID: String) -> AppFocusState {
        guard let app = installed.first(where: { $0.bundleID == bundleID }) else { return .notInstalled }
        let running = apps.contains { $0.pid == app.pid }
        if !running { apps.append(app) }
        perform(.activate, pid: app.pid, bundleID: bundleID)
        return running ? .ready : .launching
    }

    func icon(_ iconID: String, pixels: Int?) -> Data? {
        let size = min(512, max(64, pixels ?? 120))
        guard let app = installed.first(where: { Self.iconID($0) == iconID || $0.bundleID == iconID }) else { return nil }
        let key = Self.iconID(app)
        if size == 120, let cached = icons[key] { return cached }
        guard let png = Self.drawIcon(app, side: size) else { return nil }
        if size == 120 { icons[key] = png }
        return png
    }

    func perform(_ action: AppAction, pid: Int32, bundleID: String?) {
        guard let index = apps.firstIndex(where: { $0.pid == pid && (bundleID == nil || $0.bundleID == bundleID) }) else { return }
        log.info("synthetic app \(action.rawValue, privacy: .public): \(self.apps[index].name, privacy: .public)")
        switch action {
        case .activate:
            apps[index].isHidden = false
            order.removeAll { $0 == pid }
            order.insert(pid, at: 0)
        case .hide:
            apps[index].isHidden = true
            if order.first == pid, order.count > 1 { order.append(order.removeFirst()) }
        case .quit:
            apps.remove(at: index)
            order.removeAll { $0 == pid }
        default:
            return
        }
        publish()
    }

    /// `--synthetic-app-cycle`: the app third in line comes forward, so the front changes and the
    /// order shuffles the way switching apps does.
    private func bringNextForward() {
        guard order.count > 2 else { return }
        let pid = order.remove(at: 2)
        order.insert(pid, at: 0)
        if let index = apps.firstIndex(where: { $0.pid == pid }) { apps[index].isHidden = false }
        publish()
    }

    private func publish() {
        let current = list()
        for send in subscribers.values { send(current) }
    }

    private func list() -> [RunningApp] {
        order.compactMap { pid in apps.first { $0.pid == pid } }.enumerated().map { index, app in
            RunningApp(pid: app.pid, bundleID: app.bundleID, name: app.name, isFront: index == 0 && !app.isHidden,
                       isHidden: app.isHidden, iconID: Self.iconID(app))
        }
    }

    private static func iconID(_ app: App) -> String { "synthetic-\(app.pid)-1" }

    /// A macOS-shaped icon: a rounded square with a gradient, a glyph on it, and the clear margin
    /// real icons have, 120 px like a real host's.
    private static func drawIcon(_ app: App, side: Int) -> Data? {
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.scaleBy(x: CGFloat(side) / 120, y: CGFloat(side) / 120)
        let inset: CGFloat = 11
        let rect = CGRect(x: inset, y: inset, width: 120 - inset * 2, height: 120 - inset * 2)
        let shape = CGPath(roundedRect: rect, cornerWidth: 22, cornerHeight: 22, transform: nil)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -2), blur: 4, color: CGColor(gray: 0, alpha: 0.3))
        context.addPath(shape)
        context.setFillColor(color(app.colors.1))
        context.fillPath()
        context.restoreGState()
        context.saveGState()
        context.addPath(shape)
        context.clip()
        if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [color(app.colors.0), color(app.colors.1)] as CFArray,
                                     locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: rect.maxY), end: CGPoint(x: 0, y: rect.minY), options: [])
        }
        context.restoreGState()
        let light = app.colors.0 == 0xFFFFFF
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica-Bold" as CFString, app.glyph.count > 1 ? 40 : 54, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): light ? color(0xFF3B30) : CGColor(gray: 1, alpha: 0.95),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: app.glyph, attributes: attributes))
        let bounds = CTLineGetImageBounds(line, context)
        context.textPosition = CGPoint(x: rect.midX - bounds.midX, y: rect.midY - bounds.midY)
        CTLineDraw(line, context)
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    private static func color(_ hex: UInt32) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// A synthetic host's window choices: Fill Windows is accepted and logged (there are no windows),
/// and `textFocusOnClick` (DEBUG `--synthetic-text-focus`) reports a text field focused a moment
/// after one click and not after the next, so the simulator can show the keyboard opening and
/// closing.
actor SyntheticWindowAssist: HostWindowAssist {
    private let log = Log(.windows)
    private let textFocusOnClick: Bool
    private var listeners: [ObjectIdentifier: @Sendable (Bool) -> Void] = [:]
    private var focused = false
    private var pending: Task<Void, Never>?

    private let apps: SyntheticApps
    private let prompt: Bool?
    private var selections: [ObjectIdentifier: HostAppSelection] = [:]
    private var requests: [ObjectIdentifier: HostFocusRequest] = [:]
    private var lastApps: [ObjectIdentifier: AppFocusSnapshot] = [:]
    private var revisions: [ObjectIdentifier: UInt64] = [:]
    private var promptIDs: [ObjectIdentifier: String] = [:]

    init(apps: SyntheticApps = SyntheticApps(), textFocusOnClick: Bool = false, prompt: Bool? = nil) {
        self.apps = apps
        self.prompt = prompt
        self.textFocusOnClick = textFocusOnClick
    }

    func setFocus(_ request: HostFocusRequest?, for holder: ObjectIdentifier) async {
        let old = requests[holder]
        requests[holder] = request
        requests[holder]?.forcePromptSnapshot = false
        requests[holder]?.forceAppSnapshot = false
        if request?.reportPrompts != true { promptIDs[holder] = nil }
        guard let request else { lastApps[holder] = nil; return }
        if request.forceAppSnapshot { lastApps[holder] = nil }
        let display = request.display
        if request.reportPrompts, request.forcePromptSnapshot || old?.reportPrompts != true || old?.display != display {
            revisions[holder, default: 0] += 1
            let token = promptIDs[holder] ?? UUID().uuidString
            promptIDs[holder] = token
            let width = min(0.85, 440 / Double(max(1, display.pointWidth)))
            let height = min(0.7, 220 / Double(max(1, display.pointHeight)))
            let target = PromptTarget(id: token, x: (1 - width) / 2, y: (1 - height) / 2,
                                      width: width, height: height, acceptsPassword: prompt == true && request.secureInput)
            request.onPrompts(PromptFocusSnapshot(displayID: display.id, revision: revisions[holder] ?? 1,
                                                  prompts: prompt == nil ? [] : [target]))
        }
        guard let id = request.bundleID else { lastApps[holder] = nil; return }
        if let deadline = selections[holder]?.launchDeadline, .now < deadline {
            sendApp(id, state: .launching, for: holder)
        }
        let state = await apps.focusState(id)
        guard requests[holder]?.display == display else { return }
        guard selections[holder]?.bundleID == id else { return }
        if state == .noWindow, let deadline = selections[holder]?.launchDeadline, .now < deadline { return }
        selections[holder]?.launchDeadline = nil
        sendApp(id, state: state, for: holder)
    }

    func appOpened(_ bundleID: String, state: AppFocusState, for holder: ObjectIdentifier) async {
        guard selections[holder]?.bundleID == bundleID else { return }
        selections[holder]?.opened(state)
        guard let request = requests[holder], request.bundleID == bundleID else { return }
        if state == .launching {
            await setFocus(request, for: holder)
        } else {
            sendApp(bundleID, state: state, for: holder)
        }
    }

    private func sendApp(_ bundleID: String, state: AppFocusState, for holder: ObjectIdentifier) {
        guard let request = requests[holder], request.bundleID == bundleID else { return }
        let display = request.display
        var snapshot = AppFocusSnapshot(displayID: display.id, bundleID: bundleID, state: state, menuBarHeight: 25)
        if state == .ready {
            let top = min(1, 25 / Double(max(1, display.pointHeight)))
            snapshot.x = 0
            snapshot.y = top
            snapshot.width = 1
            snapshot.height = 1 - top
        }
        if snapshot != lastApps[holder] {
            lastApps[holder] = snapshot
            request.onApp(snapshot)
        }
    }

    func set(_ options: WindowOptions, for holder: ObjectIdentifier, onTextFocus: @escaping @Sendable (Bool) -> Void) {
        log.info("window options: fill \(options.fillWindows.map { $0 ? "on" : "off" } ?? "unchanged", privacy: .public), text focus \(options.reportTextFocus.map { $0 ? "on" : "off" } ?? "unchanged", privacy: .public)")
        selections[holder, default: HostAppSelection()].select(options.focusedAppBundleID)
        switch options.reportTextFocus {
        case true?: listeners[holder] = onTextFocus
        case false?: listeners[holder] = nil
        case nil: break
        }
    }

    nonisolated func clicked(_ holder: ObjectIdentifier, at point: CGPoint?) {
        Task { await self.toggleFocusSoon() }
    }

    func sessionEnded(_ holder: ObjectIdentifier) {
        requests[holder] = nil
        selections[holder] = nil
        lastApps[holder] = nil
        revisions[holder] = nil
        promptIDs[holder] = nil
        listeners[holder] = nil
    }

    private func toggleFocusSoon() {
        guard textFocusOnClick, !listeners.isEmpty else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await self?.toggleFocus()
        }
    }

    private func toggleFocus() {
        focused.toggle()
        log.info("synthetic text focus: \(self.focused)")
        for send in listeners.values { send(focused) }
    }
}
