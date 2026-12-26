import AppKit
import Carbon.HIToolbox
import Foundation
import VantageCore

/// Tracks whether the Mac's screen is locked, whether Secure Event Input is active (a password
/// field is focused), and whether the display is asleep, so the host can tell the client when
/// the lock screen will drop typing, a password is being asked for, or there's no picture to
/// show. Secure Event Input in an ordinary app doesn't stop what the host types (Virtual HID in
/// `input.md`), so its message never says typing is blocked.
nonisolated final class LockMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "vantage.lockmonitor")
    private var timer: DispatchSourceTimer?
    private var tokens: [any NSObjectProtocol] = []
    private var workspaceTokens: [any NSObjectProtocol] = []
    private var locked = false
    private var lastSecure = false
    private var lastAsleep = false
    var onChange: (@Sendable (HostStatus) -> Void)?

    func start() {
        queue.sync {
            // A session can start while the Mac is already locked, when no notification is coming.
            locked = Self.screenIsLocked()
            lastSecure = IsSecureEventInputEnabled()
            lastAsleep = DisplayPower.isAsleep()
        }
        let center = DistributedNotificationCenter.default()
        tokens.append(center.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: nil) { [weak self] _ in
            self?.set(locked: true)
        })
        tokens.append(center.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: nil) { [weak self] _ in
            self?.set(locked: false)
        })
        // Display sleep has notifications; the poll below also catches a change they miss.
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            workspaceTokens.append(workspace.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { self?.emit() }
            })
        }
        // A password field can open or close between the once-a-second display checks.
        // Sample only the lightweight Secure Input flag more often while a session is up.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200), leeway: .milliseconds(25))
        timer.setEventHandler { [weak self] in self?.poll() }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
        let center = DistributedNotificationCenter.default()
        tokens.forEach { center.removeObserver($0) }
        tokens.removeAll()
        workspaceTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceTokens.removeAll()
    }

    func currentStatus() -> HostStatus {
        queue.sync {
            locked = Self.screenIsLocked()
            return status(secure: IsSecureEventInputEnabled(), asleep: DisplayPower.isAsleep())
        }
    }

    /// Checks again now (after a sleep or wake command) instead of waiting for the next tick.
    func refresh() {
        queue.async { self.emit() }
    }

    private func status(secure: Bool, asleep: Bool) -> HostStatus {
        var message: String?
        if locked { message = "The Mac is locked" }
        else if secure { message = "A password field is focused" }
        return HostStatus(isScreenLocked: locked, isSecureInputActive: secure, inputPath: .native, message: message,
                          isDisplayAsleep: asleep)
    }

    /// Whether the login session says its screen is locked. The key is only there while it is.
    private static func screenIsLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool == true
    }

    private var ticks = 0 // queue only

    private func poll() {
        ticks = (ticks + 1) % 5
        if ticks == 0 || IsSecureEventInputEnabled() != lastSecure { emit() }
    }

    private func emit() {
        let secure = IsSecureEventInputEnabled()
        let asleep = DisplayPower.isAsleep()
        let isLocked = Self.screenIsLocked()
        guard secure != lastSecure || asleep != lastAsleep || isLocked != locked else { return }
        locked = isLocked
        lastSecure = secure
        lastAsleep = asleep
        onChange?(status(secure: secure, asleep: asleep))
    }

    private func set(locked: Bool) {
        queue.async {
            guard self.locked != locked else { return }
            self.locked = locked
            self.lastSecure = IsSecureEventInputEnabled()
            self.lastAsleep = DisplayPower.isAsleep()
            self.onChange?(self.status(secure: self.lastSecure, asleep: self.lastAsleep))
        }
    }
}
