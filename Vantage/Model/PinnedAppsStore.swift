import CoreGraphics
import Foundation
import ImageIO
import Observation
#if os(iOS)
import AppIntents
import UIKit
#endif
#if canImport(VantageShared)
import VantageShared
#endif
import WidgetKit

/// Manages pinned Mac apps for the Home screen shelf, widgets, Shortcuts, and iOS Quick Actions.
@MainActor
@Observable
final class PinnedAppsStore {
    static let shared = PinnedAppsStore()

    private(set) var pins: [PinnedMacApp] = []
    /// Bumped whenever an icon is saved/removed so views redraw the updated icon.
    private(set) var iconRevision = 0
    @ObservationIgnored private var decodedIcons: [UUID: CGImage] = [:]
    @ObservationIgnored private var artworks: [UUID: MacAppIconArtwork] = [:]
    @ObservationIgnored private var cachedIconPNGs: [UUID: Data] = [:]
    @ObservationIgnored private let baseURLs: [URL]?
    /// Serial off-main-actor queue so file writes never block UI rendering.
    @ObservationIgnored private let writeQueue = DispatchQueue(label: "com.benjaminlevinson.vantage.pinnedApps.write", qos: .utility)

    init(baseURLs: [URL]? = nil) {
        self.baseURLs = baseURLs
        pins = PinnedAppsCatalog.load(baseURLs: baseURLs)
        publishQuickActions()
    }

    func pin(withID id: UUID) -> PinnedMacApp? {
        pins.first { $0.id == id }
    }

    func pin(deviceID: UUID, bundleID: String) -> PinnedMacApp? {
        pins.first { $0.deviceID == deviceID && $0.bundleID == bundleID }
    }

    func isPinned(deviceID: UUID, bundleID: String) -> Bool {
        pin(deviceID: deviceID, bundleID: bundleID) != nil
    }

    func pins(for deviceID: UUID) -> [PinnedMacApp] {
        pins.filter { $0.deviceID == deviceID }
    }

    @discardableResult
    func pin(deviceID: UUID, deviceName: String, bundleID: String, appName: String, iconPNG: Data? = nil) -> PinnedMacApp? {
        if let index = pins.firstIndex(where: { $0.deviceID == deviceID && $0.bundleID == bundleID }) {
            pins[index].deviceName = deviceName
            pins[index].appName = appName
            let existing = pins[index]
            if let iconPNG, !iconPNG.isEmpty {
                _ = saveIcon(iconPNG, for: existing.id)
            }
            persistAndPublish()
            return existing
        }
        guard pins.count < PinnedAppsCatalog.maxPinCount else { return nil }
        let created = PinnedMacApp(deviceID: deviceID, deviceName: deviceName, bundleID: bundleID, appName: appName)
        pins.append(created)
        if let iconPNG, !iconPNG.isEmpty {
            _ = saveIcon(iconPNG, for: created.id)
        }
        persistAndPublish()
        return created
    }

    func unpin(_ id: UUID) {
        guard let index = pins.firstIndex(where: { $0.id == id }) else { return }
        pins.remove(at: index)
        decodedIcons[id] = nil
        artworks[id] = nil
        cachedIconPNGs[id] = nil
        let dirs = baseURLs
        writeQueue.async {
            PinnedAppsCatalog.deleteIconPNG(for: id, baseURLs: dirs)
        }
        iconRevision &+= 1
        persistAndPublish()
    }

    func unpin(deviceID: UUID, bundleID: String) {
        guard let match = pin(deviceID: deviceID, bundleID: bundleID) else { return }
        unpin(match.id)
    }

    @discardableResult
    func updateIcon(_ png: Data, for pinID: UUID) -> Bool {
        guard pins.contains(where: { $0.id == pinID }), !png.isEmpty else { return false }
        guard saveIcon(png, for: pinID) else { return false }
        reloadWidgetsAfterWrites()
        return true
    }

    @discardableResult
    func updateIcon(_ png: Data, deviceID: UUID, bundleID: String) -> Bool {
        guard let match = pin(deviceID: deviceID, bundleID: bundleID) else { return false }
        return updateIcon(png, for: match.id)
    }

    func updateDeviceNames(_ devices: [UUID: String]) {
        var changed = false
        for index in pins.indices {
            if let name = devices[pins[index].deviceID], pins[index].deviceName != name {
                pins[index].deviceName = name
                changed = true
            }
        }
        if changed { persistAndPublish() }
    }

    /// Migrates pins from a duplicate device UUID to the canonical UUID after an iCloud merge,
    /// preserving each pin's own `id` UUID so widgets, Shortcuts, and deep links keep working.
    func migrateDevice(from oldDeviceID: UUID, to newDeviceID: UUID, deviceName: String) {
        guard oldDeviceID != newDeviceID else { return }
        var changed = false
        for index in pins.indices where pins[index].deviceID == oldDeviceID {
            pins[index].deviceID = newDeviceID
            pins[index].deviceName = deviceName
            changed = true
        }
        if changed { persistAndPublish() }
    }

    /// Removes pins belonging to a confirmed-deleted computer.
    func removePins(for deviceID: UUID) {
        let removed = pins.filter { $0.deviceID == deviceID }
        guard !removed.isEmpty else { return }
        let dirs = baseURLs
        for item in removed {
            decodedIcons[item.id] = nil
            artworks[item.id] = nil
            cachedIconPNGs[item.id] = nil
        }
        let removedIDs = removed.map(\.id)
        writeQueue.async {
            for id in removedIDs { PinnedAppsCatalog.deleteIconPNG(for: id, baseURLs: dirs) }
        }
        pins.removeAll { $0.deviceID == deviceID }
        iconRevision &+= 1
        persistAndPublish()
    }

    func prune(validDeviceIDs: Set<UUID>) {
        let removed = pins.filter { !validDeviceIDs.contains($0.deviceID) }
        guard !removed.isEmpty else { return }
        let dirs = baseURLs
        for item in removed {
            decodedIcons[item.id] = nil
            artworks[item.id] = nil
            cachedIconPNGs[item.id] = nil
        }
        let removedIDs = removed.map(\.id)
        writeQueue.async {
            for id in removedIDs { PinnedAppsCatalog.deleteIconPNG(for: id, baseURLs: dirs) }
        }
        pins.removeAll { !validDeviceIDs.contains($0.deviceID) }
        iconRevision &+= 1
        persistAndPublish()
    }

    func iconImage(for pinID: UUID) -> CGImage? {
        if let cached = decodedIcons[pinID] { return cached }
        guard let data = iconPNG(for: pinID),
              let image = PinnedAppsCatalog.validatedIconImage(from: data) else { return nil }
        decodedIcons[pinID] = image
        return image
    }

    /// The icon ready to draw (`MacAppIcon`), its tile found once. Redraws when the icon changes.
    func artwork(for pinID: UUID) -> MacAppIconArtwork? {
        _ = iconRevision
        if let cached = artworks[pinID] { return cached }
        guard let image = iconImage(for: pinID) else { return nil }
        let artwork = MacAppIconArtwork(image)
        artworks[pinID] = artwork
        return artwork
    }

    /// Whether the stored icon is missing or only the Apps rail's small one.
    func needsSharpIcon(for pinID: UUID) -> Bool {
        _ = iconRevision
        return (iconImage(for: pinID)?.width ?? 0) < MacAppIconArtwork.sharpWidth
    }

    func iconPNG(for pinID: UUID) -> Data? {
        if let cached = cachedIconPNGs[pinID] { return cached }
        guard let data = PinnedAppsCatalog.loadIconPNG(for: pinID, baseURLs: baseURLs) else { return nil }
        cachedIconPNGs[pinID] = data
        return data
    }

    @discardableResult
    private func saveIcon(_ png: Data, for pinID: UUID) -> Bool {
        // Validate BEFORE updating in-memory cache or disk so a corrupt 512 px upgrade preserves
        // the last valid icon.
        guard let image = PinnedAppsCatalog.validatedIconImage(from: png) else {
            return false
        }
        decodedIcons[pinID] = image
        artworks[pinID] = nil
        cachedIconPNGs[pinID] = png
        let dirs = baseURLs
        writeQueue.async {
            PinnedAppsCatalog.saveIconPNG(png, for: pinID, baseURLs: dirs)
        }
        iconRevision &+= 1
        return true
    }

    private func persistAndPublish() {
        let snapshot = pins
        let dirs = baseURLs
        writeQueue.async {
            PinnedAppsCatalog.save(snapshot, baseURLs: dirs)
        }
        reloadWidgetsAfterWrites()
        publishQuickActions()
        #if os(iOS) && canImport(AppIntents)
        if baseURLs == nil {
            VantageShortcuts.updateAppShortcutParameters()
        }
        #endif
    }

    /// Reloads the Pinned Apps widget only after preceding serial `writeQueue` writes complete,
    /// so the extension never reads a stale `pinned-apps.json` or missing icon PNG.
    private func reloadWidgetsAfterWrites() {
        guard baseURLs == nil else { return }
        writeQueue.async {
            Task { @MainActor in
                WidgetCenter.shared.reloadTimelines(ofKind: PinnedAppsCatalog.widgetKind)
            }
        }
    }

    private func publishQuickActions() {
        guard baseURLs == nil else { return }
        #if os(iOS)
        let items = pins.prefix(4).map { pin in
            UIApplicationShortcutItem(
                type: PinnedAppsCatalog.quickActionType,
                localizedTitle: pin.appName,
                localizedSubtitle: pin.deviceName,
                icon: UIApplicationShortcutIcon(systemImageName: "app.fill"),
                userInfo: [PinnedAppsCatalog.quickActionPinIDKey: pin.id.uuidString as NSString]
            )
        }
        UIApplication.shared.shortcutItems = items
        #endif
    }
}
