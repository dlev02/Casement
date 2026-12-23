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
/// never by polling. Icons are drawn at the requested size only when a device asks for one it lacks.
@MainActor final class RunningApps {
    static let shared = RunningApps()

    private nonisolated struct AppSnapshot: Sendable {
        let pid: pid_t
        let bundleID: String?
        let bundleURL: URL?
        let name: String
        let isHidden: Bool
    }

    private let log = Log(.apps)
    private var subscribers: [ObjectIdentifier: @Sendable ([RunningApp]) -> Void] = [:]
    private var observers: [any NSObjectProtocol] = []
    /// Most recently activated first; seeded from the window order when watching starts.
    private var recent: [pid_t] = []
    private var lastSent: [RunningApp]?
    private var publish: Task<Void, Never>?
    private var publishGeneration: UInt64 = 0
    /// Icon ids for the apps the list has named, so an icon request finds its app.
    private var iconOwners: [String: URL] = [:]
    /// Drawn icons, at most `iconCacheLimit`, oldest dropped first.
    private var icons: [String: Data] = [:]
    private var iconOrder: [String] = []
    private var sizedIcons: [String: Data] = [:]
    private var sizedOrder: [String] = []
    private static let iconCacheLimit = 48
    nonisolated static let iconPixels = 120

    func subscribe(_ holder: ObjectIdentifier, onChange: @escaping @Sendable ([RunningApp]) -> Void) async {
        let first = subscribers.isEmpty
        subscribers[holder] = onChange
        if first {
            await startWatching()
        }
        guard subscribers[holder] != nil else { return }
        if let lastSent {
            onChange(lastSent)
        } else {
            let list = await currentList()
            guard subscribers[holder] != nil else { return }
            lastSent = list
            onChange(list)
        }
    }

    func unsubscribe(_ holder: ObjectIdentifier) {
        guard subscribers.removeValue(forKey: holder) != nil, subscribers.isEmpty else { return }
        stopWatching()
    }

    // MARK: Watching

    private func startWatching() async {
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
        let order = await Self.windowOrder()
        guard !subscribers.isEmpty else { return }
        if recent.isEmpty {
            recent = order
        } else {
            for pid in order where !recent.contains(pid) { recent.append(pid) }
        }
        let list = await currentList()
        guard !subscribers.isEmpty else { return }
        lastSent = list
        log.info("watching running apps for the Apps rail (\(list.count) apps)")
    }

    private func stopWatching() {
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers = []
        publishGeneration &+= 1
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
        publishGeneration &+= 1
        let generation = publishGeneration
        publish?.cancel()
        publish = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            await self.sendIfChanged(generation: generation)
        }
    }

    private func sendIfChanged(generation: UInt64) async {
        let list = await currentList()
        guard !Task.isCancelled, generation == publishGeneration, !subscribers.isEmpty, list != lastSent else { return }
        lastSent = list
        for send in subscribers.values { send(list) }
    }

    /// The order windows are stacked in is the best guess at recent use when watching starts
    /// (owner pids need no Screen Recording grant; window titles would). Runs off `@MainActor`.
    @concurrent
    private nonisolated static func windowOrder() async -> [pid_t] {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var order: [pid_t] = []
        for window in windows {
            guard (window[kCGWindowLayer as String] as? Int) == 0,
                  let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, !order.contains(pid) else { continue }
            order.append(pid)
        }
        return order
    }

    // MARK: The list

    func currentList() async -> [RunningApp] {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let own = ProcessInfo.processInfo.processIdentifier
        let snapshots: [AppSnapshot] = NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, !app.isTerminated, app.processIdentifier != own else { return nil }
            let url = app.bundleURL
            let name = app.localizedName ?? url?.deletingPathExtension().lastPathComponent ?? "App"
            return AppSnapshot(pid: app.processIdentifier, bundleID: app.bundleIdentifier,
                               bundleURL: url, name: name, isHidden: app.isHidden)
        }
        let recentSnapshot = recent
        let (list, owners) = await Self.buildList(from: snapshots, front: front, recent: recentSnapshot)
        for (iconID, url) in owners { iconOwners[iconID] = url }
        return list
    }

    @concurrent
    private nonisolated static func buildList(from snapshots: [AppSnapshot], front: pid_t?, recent: [pid_t]) async -> ([RunningApp], [String: URL]) {
        // Front first, then by recent use, then the rest in launch order.
        let rank = Dictionary(recent.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let sorted = snapshots.enumerated().sorted { a, b in
            let (ia, appA) = a, (ib, appB) = b
            if appA.pid == front { return true }
            if appB.pid == front { return false }
            let ra = rank[appA.pid] ?? Int.max, rb = rank[appB.pid] ?? Int.max
            return ra != rb ? ra < rb : ia < ib
        }.map(\.element)
        var owners: [String: URL] = [:]
        let list = sorted.map { app in
            let iconID = iconID(for: app)
            if let url = app.bundleURL { owners[iconID] = url }
            return RunningApp(pid: app.pid, bundleID: app.bundleID, name: app.name,
                              isFront: app.pid == front, isHidden: app.isHidden, iconID: iconID)
        }
        return (list, owners)
    }

    /// Changes when the app's bundle does (an update can bring a new icon), without drawing it.
    private nonisolated static func iconID(for app: AppSnapshot) -> String {
        guard let url = app.bundleURL else { return "pid-\(app.pid)" }
        let info = url.appending(path: "Contents/Info.plist")
        let modified = (try? info.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        let seed = "\(url.path(percentEncoded: false))|\(modified?.timeIntervalSince1970 ?? 0)"
        return SHA256.hash(data: Data(seed.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Icons

    func icon(_ iconID: String, pixels: Int?) async -> Data? {
        let size = min(512, max(64, pixels ?? Self.iconPixels))
        var url = iconOwners[iconID]
        var version = iconID
        if url == nil, !iconID.hasPrefix("pid-") {
            guard let (bundle, modified) = await Self.iconBundle(iconID) else { return nil }
            url = bundle
            version += ":\(modified)"
        }
        let key = "\(size):\(version)"
        if let cached = size == Self.iconPixels ? icons[version] : sizedIcons[key] { return cached }
        guard !Task.isCancelled, let png = await Self.renderIcon(url: url, iconID: iconID, pixels: size) else { return nil }
        if size != Self.iconPixels {
            if sizedIcons.updateValue(png, forKey: key) == nil { sizedOrder.append(key) }
            if sizedOrder.count > 16 { sizedIcons[sizedOrder.removeFirst()] = nil }
        } else if icons.updateValue(png, forKey: version) == nil {
            iconOrder.append(version)
            if iconOrder.count > Self.iconCacheLimit { icons[iconOrder.removeFirst()] = nil }
        }
        return png
    }

    @concurrent
    private nonisolated static func iconBundle(_ id: String) async -> (URL, TimeInterval)? {
        guard let url = installedURL(id) else { return nil }
        let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return (url, date?.timeIntervalSince1970 ?? 0)
    }

    @concurrent
    private nonisolated static func renderIcon(url: URL?, iconID: String, pixels: Int) async -> Data? {
        autoreleasepool {
            let image: NSImage?
            if let url {
                image = NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false))
            } else if iconID.hasPrefix("pid-"), let pid = pid_t(iconID.dropFirst(4)) {
                image = NSRunningApplication(processIdentifier: pid)?.icon
            } else {
                image = nil
            }
            guard let image else { return nil }
            return png(of: image, pixels: pixels)
        }
    }

    /// The icon drawn into an sRGB square of that many pixels, as PNG. At 120 px real icons came
    /// to 13–17 KB each (128 px reached 19 KB).
    nonisolated static func png(of image: NSImage, pixels: Int) -> Data? {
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

    private nonisolated static let privateApps = ["1password", "onepassword", "bitwarden", "keepass", "msecure", "enpass",
                                      "lastpass", "dashlane", "nordpass", "protonpass", "keepersecurity", "strongbox",
                                      "roboform", "passwordsafe", "passbolt", "keychainaccess"]

    /// Desktop admission already grants access to the Apps rail, including password managers.
    nonisolated static func permitsFocus(_ id: String, name: String) -> Bool {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, id != Bundle.main.bundleIdentifier,
              !PromptRule.systemOwners.contains(name) else { return false }
        let excluded = ["me.drewlevinson.casement", "me.drewlevinson.casement.host",
                        "com.benjaminlevinson.vantage", "com.benjaminlevinson.vantage.host",
                        "at.obdev.littlesnitch.agent", "com.apple.SecurityAgent", "com.apple.UserNotificationCenter",
                        "com.apple.LocalAuthentication.UIAgent", "com.apple.coreautha", "com.apple.loginwindow",
                        "com.apple.ScreenSaver.Engine", "com.apple.ScreenSharing"]
        return !excluded.contains(id) && !["casement", "casement host", "securityagent", "screen sharing", "loginwindow"].contains(name.lowercased())
    }

    nonisolated static func permitsWindowSharing(_ id: String, name: String) -> Bool {
        guard permitsFocus(id, name: name),
              !AgentPolicy.isNever(AgentAppTarget(bundleID: id, name: name)) else { return false }
        let normalized = (id + " " + name).lowercased().filter { $0.isLetter || $0.isNumber }
        return !privateApps.contains { normalized.contains($0) }
    }

    nonisolated static func installedURL(_ id: String) -> URL? {
        guard permitsFocus(id, name: ""),
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id),
              let bundle = Bundle(url: url), bundle.bundleIdentifier == id,
              permitsFocus(id, name: url.deletingPathExtension().lastPathComponent),
              permitsFocus(id, name: bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? ""),
              permitsFocus(id, name: bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "") else { return nil }
        return url
    }

    static func running(_ id: String) -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
            !$0.isTerminated && $0.processIdentifier != getpid() && $0.bundleIdentifier == id
                && permitsFocus(id, name: $0.localizedName ?? "")
        }
    }

    @concurrent
    private nonisolated static func resolve(_ id: String) async -> URL? { installedURL(id) }

    func open(bundleID: String) async -> AppFocusState {
        guard Self.permitsFocus(bundleID, name: "") else { return .notInstalled }
        if let running = Self.running(bundleID) {
            activate(running)
            return .launching
        }
        guard let url = await Self.resolve(bundleID), !Task.isCancelled else { return .notInstalled }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        let started = Date()
        let log = self.log
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
            let millis = Int(Date().timeIntervalSince(started) * 1000)
            if let error {
                log.error("opening app failed after \(millis) ms, code \((error as NSError).code)")
            } else {
                log.info("opened app in \(millis) ms")
            }
        }
        return .launching
    }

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
        let pid = app.processIdentifier
        let name = app.localizedName ?? "app"
        let log = self.log
        guard let url = app.bundleURL else {
            app.activate(options: [.activateAllWindows])
            Task { await Self.raiseWindow(pid: pid, name: name, log: log) }
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        let started = Date()
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { opened, error in
            let millis = Int(Date().timeIntervalSince(started) * 1000)
            if let error {
                log.error("activating \(name, privacy: .public) failed after \(millis) ms: \(error.localizedDescription, privacy: .public); trying activate")
            } else {
                log.info("activated \(name, privacy: .public) (pid \(opened?.processIdentifier ?? 0)) in \(millis) ms")
            }
            Task { @MainActor in
                app.activate(options: [.activateAllWindows])
                Task { await Self.raiseWindow(pid: pid, name: name, log: log) }
            }
        }
    }

    /// Brings the app's window to the front through Accessibility off `@MainActor` (the grant the
    /// host has for input; without it this does nothing): when every window is minimized the first
    /// comes back, then the main window (else the first one showing) is raised and the app made
    /// frontmost. Answers within a quarter second or not at all, so a hung app can't hold the host.
    @concurrent
    private nonisolated static func raiseWindow(pid: pid_t, name: String, log: Log) async {
        guard AXIsProcessTrusted(), let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return }
        let element = AXUIElementCreateApplication(pid)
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

    func open(bundleID: String) async -> AppFocusState {
        await RunningApps.shared.open(bundleID: bundleID)
    }

    func icon(_ iconID: String, pixels: Int?) async -> Data? {
        await RunningApps.shared.icon(iconID, pixels: pixels)
    }

    func perform(_ action: AppAction, pid: Int32, bundleID: String?) async {
        await RunningApps.shared.perform(action, pid: pid, bundleID: bundleID)
    }
}
