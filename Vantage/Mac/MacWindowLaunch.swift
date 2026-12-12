#if os(macOS)
import AppKit
import SwiftUI

/// A Dock tile belongs to a running app. Launch another instance of this same signed, sandboxed
/// app for each window on a paired Mac. It uses the same Keychain identity, its own connection
/// and a read-only copy of the saved computers. It never receives a credential or a window id.
@MainActor enum MacWindowLaunch {
    private static let directory = FileManager.default.temporaryDirectory.appending(path: "CasementWindowLaunch", directoryHint: .isDirectory)

    /// NSWorkspace drops launch arguments and environment from sandboxed senders. The returning
    /// pid identifies the only instance allowed to claim this request. The host's picker always
    /// follows authentication, and no document, URL scheme or external notification can pick.
    private struct Ticket: Codable {
        let device: UUID
        let parent: pid_t
        let expires: Date
    }

    private static func destination(_ pid: pid_t) -> URL { directory.appending(path: "for-\(pid)") }

    static let isWindowProcess: Bool = {
        guard let ownID = Bundle.main.bundleIdentifier,
              NSRunningApplication.runningApplications(withBundleIdentifier: ownID).contains(where: {
                  $0.processIdentifier != getpid() && $0.bundleURL == Bundle.main.bundleURL
              }) else { return false }
        let now = Date()
        return (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]))?
            .contains { url in
                guard url.lastPathComponent.hasPrefix("waiting-") || url == destination(getpid()),
                      let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return false }
                return (0...30).contains(now.timeIntervalSince(date))
            } ?? false
    }()

    static func launch(for device: SavedDevice, fallback: @escaping @MainActor () -> Void) {
        guard device.hostPublicKey != nil, !AppLock.shared.isLocked else { fallback(); return }
        let waiting = directory.appending(path: "waiting-" + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data().write(to: waiting, options: .withoutOverwriting)
        } catch {
            fallback()
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.addsToRecentItems = false
        Task {
            defer { try? FileManager.default.removeItem(at: waiting) }
            do {
                let app = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
                guard app.processIdentifier != getpid(), app.bundleURL == Bundle.main.bundleURL else { fallback(); return }
                let path = destination(app.processIdentifier)
                let request = Ticket(device: device.id, parent: getpid(), expires: Date().addingTimeInterval(15))
                try JSONEncoder().encode(request).write(to: path, options: .atomic)
                // Keep the marker until the new app claims its request, including a slow launch.
                for _ in 0..<150 {
                    try await Task.sleep(for: .milliseconds(100))
                    if !FileManager.default.fileExists(atPath: path.path) { return }
                    if app.isTerminated { break }
                }
                try? FileManager.default.removeItem(at: path)
                fallback()
            } catch {
                fallback()
            }
        }
    }

    static func takeDevice() async -> UUID? {
        let url = destination(getpid())
        for _ in 0..<150 {
            if let data = try? Data(contentsOf: url), let ticket = try? JSONDecoder().decode(Ticket.self, from: data),
               (0...15).contains(ticket.expires.timeIntervalSinceNow),
               let parent = NSRunningApplication(processIdentifier: ticket.parent), parent.bundleURL == Bundle.main.bundleURL {
                try? FileManager.default.removeItem(at: url)
                return ticket.device
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return nil }
        }
        return nil
    }

    static func setIcon(_ data: Data?) {
        guard isWindowProcess else { return }
        guard let data, let remote = NSImage(data: data) else { NSApp.applicationIconImage = nil; return }
        let badge = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        let size = NSSize(width: 128, height: 128)
        NSApp.applicationIconImage = NSImage(size: size, flipped: false) { rect in
            remote.draw(in: rect)
            badge.draw(in: CGRect(x: 79, y: 0, width: 49, height: 49))
            return true
        }
    }
}

/// Launched with its own Dock and ⌘Tab entry. Closing the last window quits this instance.
struct MacSingleWindow: View {
    @State private var deviceID: UUID?
    @State private var failed = false
    @State private var unlockedOnce = false
    private let lock = AppLock.shared

    var body: some View {
        Group {
            // Require the first unlock before connecting. After that the session has its
            // own lock curtain and must stay mounted through display sleep and fast switching.
            if let deviceID, unlockedOnce {
                SessionWindow(deviceID: deviceID, window: true)
            } else if failed {
                ContentUnavailableView("Couldn’t Open the Window", systemImage: "macwindow",
                                       description: Text("Close this window and try again from Casement."))
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .appLockCurtain()
            }
        }
        .frame(minWidth: 480, minHeight: 300)
        .task {
            guard deviceID == nil else { return }
            deviceID = await MacWindowLaunch.takeDevice()
            failed = deviceID == nil
            if !failed {
                unlockedOnce = !lock.isLocked
                lock.authenticate()
            }
        }
        .onChange(of: lock.isLocked) { _, locked in
            if !locked { unlockedOnce = true }
        }
    }
}
#endif
