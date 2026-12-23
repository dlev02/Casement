import AppKit

/// These preferences are owned by other processes. Observe the suites only while filling
/// windows, and sample them again when switching apps, Spaces or displays.
nonisolated final class StageManagerPreferences: NSObject {
    private let manager = UserDefaults(suiteName: "com.apple.WindowManager")
    private let dock = UserDefaults(suiteName: "com.apple.dock")
    private let changed: @MainActor @Sendable () -> Void

    init(changed: @escaping @MainActor @Sendable () -> Void) {
        self.changed = changed
        super.init()
        manager?.addObserver(self, forKeyPath: "GloballyEnabled", options: [], context: nil)
        manager?.addObserver(self, forKeyPath: "AutoHide", options: [], context: nil)
        dock?.addObserver(self, forKeyPath: "orientation", options: [], context: nil)
    }

    deinit {
        manager?.removeObserver(self, forKeyPath: "GloballyEnabled")
        manager?.removeObserver(self, forKeyPath: "AutoHide")
        dock?.removeObserver(self, forKeyPath: "orientation")
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        DispatchQueue.main.async(execute: changed)
    }

    var state: StageManagerState {
        StageManagerState(isEnabled: manager?.bool(forKey: "GloballyEnabled") == true,
                          autoHide: manager?.bool(forKey: "AutoHide") == true,
                          dockOnLeft: dock?.string(forKey: "orientation") == "left")
    }

    static func tiles() -> [CGRect] {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.compactMap { info in
            guard info[kCGWindowLayer as String] as? Int == 0,
                  info[kCGWindowOwnerName as String] as? String == "WindowManager",
                  (info[kCGWindowAlpha as String] as? Double ?? 0) > 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any] else { return nil }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary)
        }
    }
}
