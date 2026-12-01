import AppKit

extension SearchShortcut {
    /// Where ⌘Space should go instead of being typed: Raycast's URL when Spotlight has given the
    /// shortcut up and Raycast is running; nil to send the keystroke (Spotlight, Alfred, and other
    /// system or Carbon hot keys answer it).
    nonisolated static func launcherURL() -> URL? {
        let hotKeys = UserDefaults(suiteName: "com.apple.symbolichotkeys")?.dictionary(forKey: "AppleSymbolicHotKeys")
        guard !spotlightOwnsCommandSpace(hotKeys),
              !NSRunningApplication.runningApplications(withBundleIdentifier: raycastBundleID).isEmpty else { return nil }
        return URL(string: raycastURL)
    }
}

/// ⌘Space for Raycast, opened by its URL: a second press closes it again, as it does from a real
/// keyboard. Opening the URL only ever shows Raycast, so while Raycast is the front app the host
/// makes the app that was in front before it active again, which closes Raycast's window the
/// same way clicking elsewhere does.
@MainActor
enum RaycastToggle {
    /// The app in front when Casement last opened Raycast.
    private static var previous: NSRunningApplication?

    static func press(opening url: URL) {
        let workspace = NSWorkspace.shared
        if let front = workspace.frontmostApplication, front.bundleIdentifier == SearchShortcut.raycastBundleID {
            let back = previous.flatMap { $0.isTerminated ? nil : $0 }
                ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
            previous = nil
            back?.activate()
            return
        }
        previous = workspace.frontmostApplication
        workspace.open(url)
    }
}

