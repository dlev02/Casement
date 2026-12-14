import Foundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// How many frames a second this device's screen can show the remote picture at, which every
/// stream request asks the host for: 120 on a ProMotion iPhone, iPad or MacBook Pro, 90 on Vision
/// Pro, 60 elsewhere. Low Power Mode and a hot device ask for 60, since the screen is held to 60
/// then anyway and the extra frames would only cost battery. The host lowers it further to its
/// own display's refresh rate.
enum DisplayFrameRate {
    /// Posted when a connected external display changes the set of available refresh rates.
    nonisolated static let externalDisplayDidChangeNotification = Notification.Name("vantage.externalDisplayDidChange")

    /// True while Low Power Mode or high thermal pressure caps the screen to 60 Hz.
    static var isThrottled: Bool {
        let info = ProcessInfo.processInfo
        return info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical
    }

    static func current(screenMaximum maximum: Int? = nil) -> Int {
        let info = ProcessInfo.processInfo
        return targetFPS(screenMaximum: maximum ?? screenMaximum(),
                         isLowPowerMode: info.isLowPowerModeEnabled,
                         thermalState: info.thermalState)
    }

    nonisolated static func targetFPS(screenMaximum: Int, isLowPowerMode: Bool,
                                      thermalState: ProcessInfo.ThermalState) -> Int {
        if isLowPowerMode || thermalState == .serious || thermalState == .critical { return 60 }
        return max(60, screenMaximum)
    }

    /// Posted when `current()` may have changed.
    static var changeNotifications: [Notification.Name] {
        var names: [Notification.Name] = [
            ProcessInfo.thermalStateDidChangeNotification,
            .NSProcessInfoPowerStateDidChange,
            externalDisplayDidChangeNotification,
        ]
        #if os(macOS)
        names.append(NSApplication.didChangeScreenParametersNotification)
        #endif
        return names
    }

    /// The highest hardware refresh rate across this device's connected screens, ignoring
    /// temporary Low Power Mode or thermal caps so refresh hints can recover once they clear.
    static func screenMaximum() -> Int {
        #if os(visionOS)
        return 90
        #elseif canImport(UIKit)
        let screens = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }
        return screens.map(\.maximumFramesPerSecond).max() ?? 60
        #elseif canImport(AppKit)
        return NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60
        #else
        return 60
        #endif
    }
}
