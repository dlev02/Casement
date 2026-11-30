import AppKit
import ApplicationServices
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import VantageCore
import os

/// The Mac's ordinary apps (those with a Dock icon) for the Apps rail: the front app first, then
/// the most recently used. One list for the whole Mac, kept only while a session is subscribed,
/// and kept current from `NSWorkspace`'s launch, quit, activate, hide and unhide notifications,
/// never by polling. Icons are drawn at 120 px only when a device asks for one it lacks.
@MainActor final class RunningApps {
    static let shared = RunningApps()

    private let log = Log(.apps)
    private var subscribers: [ObjectIdentifier: @Sendable ([RunningApp]) -> Void] = [:]
    private var observers: [any NSObjectProtocol] = []
    /// Most recently activated first; seeded from the window order when watching starts.
    private var recent: [pid_t] = []
    private var lastSent: [RunningApp]?
    private var publish: Task<Void, Never>?
    /// Icon ids for the apps the list has named, so an icon request finds its app.
    private var iconOwners: [String: URL] = [:]
    /// Drawn icons, at most `iconCacheLimit`, oldest dropped first.
    private var icons: [String: Data] = [:]
    private var iconOrder: [String] = []
    private static let iconCacheLimit = 48
    static let iconPixels = 120

    func subscribe(_ holder: ObjectIdentifier, onChange: @escaping @Sendable ([RunningApp]) -> Void) {
        let first = subscribers.isEmpty
        subscribers[holder] = onChange
        if first { startWatching() }
        onChange(lastSent ?? currentList())
    }

    func unsubscribe(_ holder: ObjectIdentifier) {
        guard subscribers.removeValue(forKey: holder) != nil, subscribers.isEmpty else { return }
        stopWatching()
    }

    // MARK: Watching

    private func startWatching() {
        seedRecentFromWindowOrder()
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
        ]
        observers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                MainActor.assumeIsolated { self?.workspaceChanged(name, pid: pid) }
            }
        }
        lastSent = currentList()
        log.info("watching running apps for the Apps rail (\(self.lastSent?.count ?? 0) apps)")
    }

    private func stopWatching() {
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers = []
        publish?.cancel()
        publish = nil
        lastSent = nil
        recent = []
        log.info("stopped watching running apps")
    }

    private func workspaceChanged(_ name: Notification.Name, pid: pid_t?) {
        if let pid {
            if name == NSWorkspace.didActivateApplicationNotification {
                recent.removeAll { $0 == pid }
                recent.insert(pid, at: 0)
            } else if name == NSWorkspace.didTerminateApplicationNotification {
                recent.removeAll { $0 == pid }
            }
        }
        // A launch brings an activation right behind it: one list for both.
        publish?.cancel()
        publish = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            self?.sendIfChanged()
        }
    }

    private func sendIfChanged() {
        let list = currentList()
        guard list != lastSent else { return }
        lastSent = list
        for send in subscribers.values { send(list) }
    }

    /// The order windows are stacked in is the best guess at recent use when watching starts
    /// (owner pids need no Screen Recording grant; window titles would).
    private func seedRecentFromWindowOrder() {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var order: [pid_t] = []
        for window in windows {
            guard (window[kCGWindowLayer as String] as? Int) == 0,
                  let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, !order.contains(pid) else { continue }
            order.append(pid)
        }
        recent = order
    }

    // MARK: The list

    func currentList() -> [RunningApp] {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let own = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != own
        }
        // Front first, then by recent use, then the rest in launch order.
        let rank = Dictionary(recent.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let sorted = apps.enumerated().sorted { a, b in
            let (ia, appA) = a, (ib, appB) = b
            if appA.processIdentifier == front { return true }
            if appB.processIdentifier == front { return false }
            let ra = rank[appA.processIdentifier] ?? Int.max, rb = rank[appB.processIdentifier] ?? Int.max
            return ra != rb ? ra < rb : ia < ib
        }.map(\.element)
        return sorted.map { app in
            let iconID = Self.iconID(for: app)
            if let url = app.bundleURL { iconOwners[iconID] = url }
            return RunningApp(pid: app.processIdentifier, bundleID: app.bundleIdentifier,
                              name: app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? "App",
                              isFront: app.processIdentifier == front, isHidden: app.isHidden, iconID: iconID)
        }
    }

    /// Changes when the app's bundle does (an update can bring a new icon), without drawing it.
    private static func iconID(for app: NSRunningApplication) -> String {
        guard let url = app.bundleURL else { return "pid-\(app.processIdentifier)" }
        let info = url.appending(path: "Contents/Info.plist")
        let modified = (try? info.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        let seed = "\(url.path(percentEncoded: false))|\(modified?.timeIntervalSince1970 ?? 0)"
        return SHA256.hash(data: Data(seed.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Icons

    func icon(_ iconID: String) -> Data? {
        if let cached = icons[iconID] { return cached }
        let image: NSImage
        if let url = iconOwners[iconID] {
            image = NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false))
        } else if iconID.hasPrefix("pid-"), let pid = pid_t(iconID.dropFirst(4)),
                  let app = NSRunningApplication(processIdentifier: pid), let appIcon = app.icon {
            image = appIcon
        } else {
            return nil
        }
        guard let png = Self.png(of: image, pixels: Self.iconPixels) else { return nil }
        icons[iconID] = png
        iconOrder.append(iconID)
        if iconOrder.count > Self.iconCacheLimit { icons[iconOrder.removeFirst()] = nil }
        return png
    }

    /// The icon drawn into an sRGB square of that many pixels, as PNG. At 120 px real icons came
    /// to 13–17 KB each (128 px reached 19 KB).
    static func png(of image: NSImage, pixels: Int) -> Data? {
        var rect = CGRect(x: 0, y: 0, width: pixels, height: pixels)
        guard let source = image.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        guard let drawn = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, drawn, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    // MARK: Commands

    func perform(_ action: AppAction, pid: pid_t, bundleID: String?) {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              bundleID == nil || app.bundleIdentifier == bundleID else {
            log.error("app \(action.rawValue, privacy: .public): pid \(pid) is no longer \(bundleID ?? "that app", privacy: .public)")
            return
        }
        switch action {
        case .activate: activate(app)
        case .hide: app.hide()
        case .quit: app.terminate() // as Quit in its menu: it may ask to save first
        default: break
        }
    }

    /// What a Dock click does: unhide, bring every window forward, and if it has none, ask it to
    /// open one. Since macOS 14 an app in the background (as this one always is) can't make
    /// another app active with `activate`, which is cooperative and silently ignored; Launch
    /// Services opening the running app is allowed, activates it and sends it the reopen event
    /// that makes it show a window (`kAEReopenApplication`, the same as a Dock click). Some apps
    /// (browsers among them) come forward with every window still minimized, or behind another
    /// app's, so the host then also asks for every window and, through Accessibility, brings a
    /// minimized window back and raises the main one (`raiseWindow`).
    private func activate(_ app: NSRunningApplication) {
        if app.isHidden { app.unhide() }
        let name = app.localizedName ?? "app"
        guard let url = app.bundleURL else {
            app.activate(options: [.activateAllWindows])
            raiseWindow(of: app, name: name)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        let started = Date()
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self, log] opened, error in
            let millis = Int(Date().timeIntervalSince(started) * 1000)
            if let error {
                log.error("activating \(name, privacy: .public) failed after \(millis) ms: \(error.localizedDescription, privacy: .public); trying activate")
            } else {
                log.info("activated \(name, privacy: .public) (pid \(opened?.processIdentifier ?? 0)) in \(millis) ms")
            }
            Task { @MainActor [weak self] in
                app.activate(options: [.activateAllWindows])
                self?.raiseWindow(of: app, name: name)
            }
        }
    }

    /// Brings the app's window to the front through Accessibility (the grant the host has for
    /// input; without it this does nothing): when every window is minimized the first comes
    /// back, then the main window (else the first one showing) is raised and the app made
    /// frontmost. Answers within a quarter second or not at all, so a hung app can't hold the host.
    private func raiseWindow(of app: NSRunningApplication, name: String) {
        guard AXIsProcessTrusted(), !app.isTerminated else { return }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement], !windows.isEmpty else { return }
        func isMinimized(_ window: AXUIElement) -> Bool {
            var minimized: CFTypeRef?
            AXUIElementSetMessagingTimeout(window, 0.25)
            return AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized) == .success
                && (minimized as? Bool) == true
        }
        var target: AXUIElement?
        if windows.allSatisfy(isMinimized) {
            target = windows[0]
            let result = AXUIElementSetAttributeValue(windows[0], kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            log.info("\(name, privacy: .public) had only minimized windows; brought one back (\(result.rawValue))")
        } else {
            var main: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXMainWindowAttribute as CFString, &main) == .success, let main,
               CFGetTypeID(main) == AXUIElementGetTypeID() {
                target = (main as! AXUIElement) // swiftlint:disable:this force_cast (type checked above)
            } else {
                target = windows.first { !isMinimized($0) }
            }
        }
        if let target { AXUIElementPerformAction(target, kAXRaiseAction as CFString) }
        AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }
}

/// `RunningApps` as a session sees it.
nonisolated struct MacApps: HostApps {
    func subscribe(_ holder: ObjectIdentifier, onChange: @escaping @Sendable ([RunningApp]) -> Void) async {
        await RunningApps.shared.subscribe(holder, onChange: onChange)
    }

    func unsubscribe(_ holder: ObjectIdentifier) async {
        await RunningApps.shared.unsubscribe(holder)
    }

    func icon(_ iconID: String) async -> Data? {
        await RunningApps.shared.icon(iconID)
    }

    func perform(_ action: AppAction, pid: Int32, bundleID: String?) async {
        await RunningApps.shared.perform(action, pid: pid, bundleID: bundleID)
    }
}
