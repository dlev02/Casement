import CoreGraphics
import Foundation
import ScreenCaptureKit
import VantageCore

/// Enumerates capturable displays and converts them to the shared `DisplayInfo` model. Real
/// displays only (needs the Screen Recording grant); a synthetic host's display lives in
/// `SyntheticHostEnvironment`.
nonisolated enum DisplayEnumerator {
    static func shareableDisplays() async throws -> [(display: SCDisplay, info: DisplayInfo)] {
        try await shareableSnapshot().displays
    }

    static func shareableSnapshot() async throws -> (content: SCShareableContent, displays: [(display: SCDisplay, info: DisplayInfo)]) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let mainID = CGMainDisplayID()
        let displays = content.displays.map { display in
            (display, info(for: display, mainID: mainID))
        }
        return (content, displays)
    }

    static func info(for display: SCDisplay, mainID: CGDirectDisplayID) -> DisplayInfo {
        let id = display.displayID
        let mode = CGDisplayCopyDisplayMode(id)
        let pixelWidth = mode.map { $0.pixelWidth } ?? Int(display.frame.width)
        let pixelHeight = mode.map { $0.pixelHeight } ?? Int(display.frame.height)
        let pointWidth = mode.map { $0.width } ?? Int(display.frame.width)
        let pointHeight = mode.map { $0.height } ?? Int(display.frame.height)
        let scale = pointWidth > 0 ? Double(pixelWidth) / Double(pointWidth) : 2.0
        return DisplayInfo(
            id: id,
            name: displayName(id) ?? "Display \(id)",
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            pointWidth: pointWidth,
            pointHeight: pointHeight,
            scale: scale,
            originX: Double(display.frame.minX),
            originY: Double(display.frame.minY),
            isMain: id == mainID,
            isBuiltIn: CGDisplayIsBuiltin(id) != 0,
            isVirtual: isVirtual(id),
            refreshRate: refreshRate(of: mode)
        )
    }

    static func refreshRate(of id: CGDirectDisplayID) -> Double { refreshRate(of: CGDisplayCopyDisplayMode(id)) }

    /// A built-in panel can report 0.
    private static func refreshRate(of mode: CGDisplayMode?) -> Double {
        guard let mode, mode.refreshRate > 0 else { return 60 }
        return mode.refreshRate
    }

    /// Casement's own virtual display, or one with no serial and no vendor (almost certainly
    /// another app's synthesized display).
    static func isVirtual(_ id: CGDirectDisplayID) -> Bool {
        VirtualDisplayManager.owns(id)
            || (CGDisplayIsBuiltin(id) == 0 && CGDisplaySerialNumber(id) == 0 && CGDisplayVendorNumber(id) == 0xFFFFFFFF)
    }

    static func displayName(_ id: CGDirectDisplayID) -> String? {
        // CoreDisplay/IODisplay localized names are private; fall back to a stable descriptive name.
        if CGDisplayIsBuiltin(id) != 0 { return "Built-in Display" }
        if VirtualDisplayManager.owns(id) { return NativeVirtualDisplay.displayName }
        return nil
    }
}
