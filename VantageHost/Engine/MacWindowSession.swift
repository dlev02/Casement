import AppKit
import ScreenCaptureKit
import VantageCore

/// The Mac keeps all WindowServer identifiers to itself. An authenticated session sees
/// only one short-lived set of choices, and from then on has exactly one source.
@MainActor final class MacWindowSession: HostWindowSession {
    private struct Candidate {
        let app: NSRunningApplication
        let bundleID: String
        let number: CGWindowID

        var frame: CGRect? {
            guard !app.isTerminated, !app.isHidden, app.activationPolicy == .regular,
                  app.bundleIdentifier == bundleID, WindowInputTarget.unlocked,
                  !DisplayPower.isAsleep() else { return nil }
            return WindowInputTarget.liveFrame(id: number, pid: app.processIdentifier)
        }
    }

    private var choices: [UUID: Candidate] = [:]
    private var selected: UUID?
    private var sourceSize: CGSize?
    private var stopped = false
    private var monitor: Task<Void, Never>?
    private var control: WindowInputTarget?
    private var injector: InputInjector?
    private var clipboard: ClipboardBridge?

    private let browser: Bool

    nonisolated init(browser: Bool = false) { self.browser = browser }

    private static let privateApps = ["1password", "onepassword", "bitwarden", "keepass", "msecure", "enpass",
                                      "lastpass", "dashlane", "nordpass", "protonpass", "keepersecurity", "strongbox",
                                      "roboform", "passwordsafe", "passbolt", "keychainaccess"]

    private static func mayList(_ app: NSRunningApplication, owner: SCRunningApplication) -> Bool {
        let id = owner.bundleIdentifier
        guard !id.isEmpty, app.bundleIdentifier == id, app.processIdentifier != getpid(),
              !app.isTerminated, !app.isHidden, app.activationPolicy == .regular,
              id != AgentPolicy.systemSettingsBundleID,
              !AgentPolicy.isNever(AgentAppTarget(bundleID: id, name: owner.applicationName)) else { return false }
        let name = (id + " " + owner.applicationName).lowercased().filter { $0.isLetter || $0.isNumber }
        return !privateApps.contains { name.contains($0) }
    }

    private static func label(_ value: String) -> String {
        String(value.unicodeScalars.prefix(192).filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0)
        }).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func visibleWindows() async throws -> [SCWindow] {
        guard !stopped, WindowInputTarget.unlocked, !DisplayPower.isAsleep(),
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              !stopped, WindowInputTarget.unlocked else { throw WindowSessionError.unavailable }
        return content.windows
    }

    @MainActor func list() async throws -> WindowList {
        let visible = try await visibleWindows()
        guard selected == nil,
              let metadata = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { throw WindowSessionError.unavailable }
        var numbers: [CGWindowID: pid_t] = [:]
        for record in metadata {
            guard let id = record[kCGWindowNumber as String] as? CGWindowID,
                  let pid = record[kCGWindowOwnerPID as String] as? pid_t,
                  WindowInputTarget.eligibleFrame(record, pid: pid) != nil else { continue }
            numbers[id] = pid
        }
        var items = [SharedWindow]()
        var icons = [String: Data]()
        var iconIDs: [String: String] = [:]
        var iconBytes = 0
        choices.removeAll()
        for source in visible where source.isOnScreen && source.windowLayer == 0 {
            guard let owner = source.owningApplication, numbers[source.windowID] == owner.processID,
                  let app = NSRunningApplication(processIdentifier: owner.processID), Self.mayList(app, owner: owner) else { continue }
            let appName = Self.label(owner.applicationName)
            guard !appName.isEmpty else { continue }
            let bundleID = owner.bundleIdentifier
            let iconID = iconIDs[bundleID] ?? UUID().uuidString
            if iconIDs[bundleID] == nil {
                iconIDs[bundleID] = iconID
                if iconBytes < 700_000, let image = app.icon, let data = RunningApps.png(of: image, pixels: 96) {
                    icons[iconID] = data
                    iconBytes += data.count
                }
            }
            let window = SharedWindow(id: UUID(), app: appName, title: Self.label(source.title ?? ""), iconID: iconID)
            choices[window.id] = Candidate(app: app, bundleID: bundleID, number: source.windowID)
            items.append(window)
            if items.count == 128 { break }
        }
        return WindowList(windows: items, icons: icons)
    }

    private func source(for candidate: Candidate) async throws -> SCWindow {
        let windows = try await visibleWindows()
        guard let window = windows.first(where: { $0.windowID == candidate.number }),
              window.isOnScreen, window.windowLayer == 0, let owner = window.owningApplication,
              owner.processID == candidate.app.processIdentifier, Self.mayList(candidate.app, owner: owner),
              candidate.frame != nil else { throw WindowSessionError.unavailable }
        return window
    }

    @MainActor func resolve(_ id: UUID, resize: Viewport?, changed: @escaping @Sendable (WindowChange) -> Void) async throws -> WindowTarget {
        guard !stopped, selected == nil || selected == id, let candidate = choices[id] else { throw WindowSessionError.unavailable }
        let first = selected == nil
        selected = id
        choices = [id: candidate]
        monitor?.cancel()
        var source = try await source(for: candidate)
        let pid = candidate.app.processIdentifier
        if first {
            // Stage Manager reports a tile's tiny on-screen bounds to both CG and SCK.
            // Only an explicit selection may bring its app forward. Wait for the same
            // numbered window to settle before matching AX or starting the encoder.
            if WindowInputTarget.mayBeTile(source.frame.size), !candidate.app.isActive {
                guard candidate.frame != nil else { throw WindowSessionError.unavailable }
                await WindowInputTarget.revealTile(id: candidate.number, pid: pid)
                var last: CGSize?
                for _ in 0..<12 {
                    try await Task.sleep(for: .milliseconds(80))
                    guard !stopped, let frame = candidate.frame else { throw WindowSessionError.unavailable }
                    if frame.size == last, !WindowInputTarget.mayBeTile(frame.size) { break }
                    last = frame.size
                }
                source = try await self.source(for: candidate)
                guard candidate.app.isActive || !WindowInputTarget.mayBeTile(source.frame.size) else {
                    throw WindowSessionError.unavailable
                }
            }
            let match = await WindowInputTarget.match(pid: pid, id: candidate.number, title: source.title)
            guard !stopped, let frame = candidate.frame else { throw WindowSessionError.unavailable }
            if let match {
                control = match
                if !browser {
                    clipboard = ClipboardBridge(windowHasFocus: { match.canAccessClipboard() },
                                                prepareWindowPaste: { await match.preparePaste() })
                    injector = InputInjector(displayFrame: frame, allowsVirtualHID: false, windowTarget: match, windowClipboard: clipboard)
                }
            }
        }
        if let resize, let control, control.canResize {
            let size = try WindowGeometry.requestedSize(resize)
            if await control.resize(to: size) {
                // Other apps may constrain the request to their own minimum or an aspect ratio.
                // Report what actually happened, never the dimensions sent over the wire.
                var previous: CGSize?
                for _ in 0..<10 {
                    try await Task.sleep(for: .milliseconds(55))
                    guard !stopped, let current = candidate.frame?.size else { throw WindowSessionError.unavailable }
                    if current == size || current == previous { break }
                    previous = current
                }
                source = try await self.source(for: candidate)
            }
        }
        guard !stopped, let frame = candidate.frame else { throw WindowSessionError.unavailable }
        let filter = SCContentFilter(desktopIndependentWindow: source)
        let scale = Double(filter.pointPixelScale)
        // Reconfiguring quality or restarting capture while the app is on Stage
        // Manager's strip must keep the real picture and hit-test dimensions.
        let tiled = WindowInputTarget.mayBeTile(frame.size) && !candidate.app.isActive
        let size = tiled ? sourceSize ?? frame.size : frame.size
        guard !tiled || sourceSize != nil else { throw WindowSessionError.unavailable }
        sourceSize = size
        let geometry = try WindowGeometry.stream(size: size, scale: scale, refresh: 120)
        watch(candidate, size: size, changed: changed)
        let capture = WindowSource(window: source)
        let owner = (pid: pid, bundleID: candidate.bundleID)
        var target = WindowTarget(geometry: geometry, input: injector, canControl: control != nil, canResize: control?.canResize == true,
                                  makeCapture: { fps in
            ScreenCapture(displayID: 0, pixelWidth: geometry.pixelWidth, pixelHeight: geometry.pixelHeight,
                          fps: fps, window: capture.window)
        }, makeAudio: { AudioCapture(application: owner) }, clipboard: clipboard)
        target.stillVisible = { [weak self] in self?.stopped == false && candidate.frame != nil }
        if browser, let control {
            target.pressButton = { point, approved in
                await control.pressButton(at: point, size: size, approved: approved)
            }
        }
        return target
    }

    /// A single-window stream can keep delivering its last contents after Hide or Minimize.
    /// Watch just its metadata even if the app is idle, paused or doesn't support AX.
    private func watch(_ candidate: Candidate, size: CGSize, changed: @escaping @Sendable (WindowChange) -> Void) {
        monitor = Task { [weak self] in
            var pending: CGSize?
            var paused: Bool?
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                guard let self, !self.stopped, !Task.isCancelled else { return }
                guard let current = candidate.frame else {
                    self.stop()
                    changed(.unavailable)
                    return
                }
                // Keep the real stream dimensions while Stage Manager draws a thumbnail.
                // Ignore intermediate animation sizes and coalesce a local drag.
                let tiled = WindowInputTarget.mayBeTile(current.size) && !candidate.app.isActive
                if paused != tiled, tiled || current.size == size {
                    paused = tiled
                    changed(.paused(tiled))
                }
                if current.size == size || tiled {
                    pending = nil
                } else if current.size == pending {
                    changed(.resized)
                    return
                } else {
                    pending = current.size
                }
            }
        }
    }

    @MainActor func bringForward() async {
        guard !stopped, let selected, let candidate = choices[selected], let frame = candidate.frame,
              WindowInputTarget.mayBeTile(frame.size), !candidate.app.isActive else { return }
        await WindowInputTarget.revealTile(id: candidate.number, pid: candidate.app.processIdentifier)
    }

    @MainActor func stop() {
        stopped = true
        monitor?.cancel()
        monitor = nil
        control?.invalidate()
        injector?.releaseAll()
        control = nil
        injector = nil
        clipboard?.stop()
        clipboard = nil
        choices.removeAll()
    }
}

/// SCWindow's values are a snapshot. Only the capture factory reads this reference off-main.
private nonisolated struct WindowSource: @unchecked Sendable {
    let window: SCWindow
}
