import AppIntents
import Foundation
#if os(iOS)
import UIKit
#endif
import Observation
import SwiftUI
import VantageCore
import WidgetKit

/// Persists saved devices and user preferences for the client.
@MainActor
@Observable
final class DeviceStore {
    #if os(visionOS) || os(macOS)
    /// visionOS and Mac sessions live in their own windows and share the list's store.
    static let shared = DeviceStore()
    #endif

    private let defaultsKey = "vantage.savedDevices"
    private let defaults = UserDefaults.standard

    var devices: [SavedDevice] = [] {
        // The log file writes these names as <name> whatever a line says (`LogFile.keepOut`).
        didSet {
            if devices.map(\.name) != oldValue.map(\.name) { LogFile.shared.keepOut(devices.map(\.name), from: "computers") }
            SavedIdentities.shared.update(devices)
        }
    }
    var sort: DeviceSort = .lastConnected {
        didSet { defaults.set(sort.rawValue, forKey: "vantage.sort") }
    }
    var isGridLayout: Bool {
        didSet { defaults.set(isGridLayout, forKey: "vantage.grid") }
    }
    var searchText: String = ""

    private static var gridByDefault: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad && !ProcessInfo.processInfo.isiOSAppOnMac
        #else
        false
        #endif
    }
    /// Macs removed here, so a copy syncing back from iCloud doesn't resurrect them.
    private var tombstones: [UUID: Date] = [:]
    private let tombstonesKey = "vantage.deletedDevices"
    /// False if decoding the persisted device list failed, so we never prune pinned apps from an
    /// incomplete or unreadable catalog.
    private var didLoadAuthoritatively = true
    let cloud = CloudSync.shared

    init() {
        // An iPad starts on the grid, which uses its width; a phone on the list. Either way the
        // person's own choice, once made, wins.
        isGridLayout = defaults.object(forKey: "vantage.grid") as? Bool ?? Self.gridByDefault
        if let raw = defaults.string(forKey: "vantage.sort"), let sort = DeviceSort(rawValue: raw) {
            self.sort = sort
        }
        load()
        #if os(macOS)
        // The primary app alone publishes the catalog and merges iCloud changes. A second
        // window's snapshot must never replace a newer edit, pairing or removal in that app.
        if MacWindowLaunch.isWindowProcess { return }
        #endif
        pruneCoverPhotos()
        applyLaunchOptions()
        publishCatalog()
        // Secrets saved by earlier builds under the entry's id alone get the computer's other names,
        // once, after the first frame.
        Task { [weak self] in
            guard let self else { return }
            DeviceSecrets.fillInOnce(devices)
        }
        // A picture finished after its computer was removed isn't kept.
        LastScreenStore.isListed = { [weak self] id in self?.devices.contains { $0.id == id } ?? false }
        cloud.onRemoteDevices = { [weak self] devices, tombstones in self?.merge(remote: devices, tombstones: tombstones) }
        if cloud.shouldTurnOnByDefault {
            setCloudSync(true)
        } else {
            cloud.pullNow()
        }
    }

    // MARK: iCloud

    func setCloudSync(_ enabled: Bool) {
        cloud.setEnabled(enabled, devices: devices)
        // What iCloud had is merged in by now; hand back the combined list. A device with
        // nothing to add (a new iPhone before its first sync) leaves iCloud's list alone.
        if enabled, !devices.isEmpty || !tombstones.isEmpty {
            cloud.push(devices: devices, tombstones: tombstones)
        }
    }

    /// Folds in the list from another device: newer copy of each Mac wins, removals win over
    /// anything older than the removal, and Macs only known here are kept. The same computer saved
    /// separately on two devices (two ids, one address or host key) becomes one entry under the
    /// lower id on both, so later edits and secrets line up (`DeviceMerge`).
    private func merge(remote: [SavedDevice], tombstones remoteTombstones: [UUID: Date]) {
        var changed = false
        for (id, date) in remoteTombstones where (tombstones[id] ?? .distantPast) < date {
            tombstones[id] = date
            if let index = devices.firstIndex(where: { $0.id == id }),
               (devices[index].updatedAt ?? .distantPast) < date {
                DeviceSecrets.removeAll(for: devices.remove(at: index))
                forgetOnThisDevice(id)
                changed = true
            }
        }
        let live = remote.filter { device in
            guard let deleted = tombstones[device.id] else { return true }
            return (device.updatedAt ?? .distantPast) >= deleted
        }
        let result = DeviceMerge.merge(local: devices, remote: live)
        for replacement in result.replaced {
            // Secrets this device kept under the old entry's id move to the one both now share.
            DeviceSecrets.fillIn(replacement.new, from: replacement.old)
            ComputerCoverStore.shared.move(from: replacement.old.id, to: replacement.new.id)
            PinnedAppsStore.shared.migrateDevice(from: replacement.old.id, to: replacement.new.id, deviceName: replacement.new.name)
        }
        if result.devices != devices {
            devices = result.devices
            changed = true
        }
        // A Mac added, renamed, or removed on another device has to reach Siri, Spotlight, and
        // the widgets too, not just local storage.
        if changed {
            persist()
            publishCatalog()
            pruneCoverPhotos()
        }
        // iCloud holds a second entry for a computer this device keeps under the lower id: the
        // list from here tells the other device which to keep.
        if result.remoteNeedsUpdate { cloud.push(devices: devices, tombstones: tombstones) }
    }

    private func applyLaunchOptions() {
        if let text = ClientOptions.seedHost ?? ClientOptions.autoConnectHost, let seed = ClientOptions.seedDevice(text),
           ClientOptions.savedDevice(text, in: devices) == nil {
            devices.append(seed)
            save()
        }
        if ClientOptions.seedSampleDevices, devices.count < 3 {
            devices.append(contentsOf: [
                SavedDevice(name: "My Mac", host: "studio-mac.example.ts.net", lastConnected: Date().addingTimeInterval(-300), connectionCount: 42,
                            model: "Mac Studio (2023)"),
                SavedDevice(name: "Office Mac", host: "office-mac.example.ts.net", os: "macOS", lastConnected: Date().addingTimeInterval(-86_400 * 3), connectionCount: 7,
                            model: "iMac (24-inch, 2024)"),
                SavedDevice(name: "MacBook Air", host: "macbook-air.example.ts.net", lastConnected: nil, connectionCount: 0),
                SavedDevice(name: "Desk PC", host: "desk-pc.example.ts.net", os: "Windows", lastConnected: Date().addingTimeInterval(-3_600), connectionCount: 3),
            ])
        }
    }

    var sortedDevices: [SavedDevice] {
        let filtered = searchText.isEmpty ? devices : devices.filter {
            $0.name.localizedCaseInsensitiveContains(searchText) || $0.host.localizedCaseInsensitiveContains(searchText)
                || $0.kindName.localizedCaseInsensitiveContains(searchText)
        }
        switch sort {
        case .name: return filtered.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        case .lastConnected: return filtered.sorted { ($0.lastConnected ?? .distantPast) > ($1.lastConnected ?? .distantPast) }
        case .connectionCount: return filtered.sorted { $0.connectionCount > $1.connectionCount }
        }
    }

    /// Returns the device as stored — adding a Mac that's already saved updates the existing entry
    /// rather than duplicating it, so the caller gets back the id that secrets belong under.
    @discardableResult
    func add(_ device: SavedDevice) -> SavedDevice {
        if let index = devices.firstIndex(where: { DeviceMerge.hasSameAddress($0, device) }) {
            devices[index].name = device.name
            devices[index].updatedAt = Date()
            save()
            return devices[index]
        }
        var device = device
        device.updatedAt = Date()
        tombstones[device.id] = nil
        devices.append(device)
        save()
        return device
    }

    func remove(_ device: SavedDevice) {
        devices.removeAll { $0.id == device.id }
        tombstones[device.id] = Date()
        DeviceSecrets.removeAll(for: device, sharedNames: !cloud.isEnabled || cloud.deviceListAvailability == .available)
        forgetOnThisDevice(device.id)
        save()
    }

    /// A photo is kept only while it's its computer's cover: another device choosing a different
    /// cover (through iCloud) deletes this device's copy, as does the computer being gone.
    private func pruneCoverPhotos() {
        let covers = ComputerCoverStore.shared
        let photoCovers = Set(devices.filter { $0.cover == .customPhoto }.map(\.id))
        for id in covers.stored where !photoCovers.contains(id) {
            covers.remove(id)
        }
    }

    /// What only this device kept about a computer that's gone: its last screen, its cover photo,
    /// its connection history, and Connect When Casement Opens.
    private func forgetOnThisDevice(_ id: UUID) {
        LastScreenStore.shared.remove(id)
        ComputerCoverStore.shared.remove(id)
        PinnedAppsStore.shared.removePins(for: id)
        ConnectionHistory.remove(id)
        #if canImport(UIKit)
        ClipboardHistory(id).clear()
        #endif
        ConnectAtLaunch.set(false, for: id)
    }

    func markConnected(_ device: SavedDevice) {
        guard let index = devices.firstIndex(where: { $0.id == device.id }) else { return }
        devices[index].lastConnected = Date()
        devices[index].connectionCount += 1
        devices[index].updatedAt = Date()
        save()
    }

    /// A session ended: Last Connected becomes now. Not stamped as an edit, so it doesn't sync a
    /// change to other devices by itself.
    func markLeft(_ id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        devices[index].lastConnected = Date()
        save()
    }

    func update(_ device: SavedDevice) {
        guard let index = devices.firstIndex(where: { $0.id == device.id }) else { return }
        let old = devices[index]
        devices[index] = device
        devices[index].updatedAt = Date()
        if old.host != device.host || old.port != device.port || old.hostPublicKey != device.hostPublicKey {
            DeviceSecrets.moved(from: old, to: devices[index])
        }
        save()
    }

    /// Gives one Mac its own session controls (nil goes back to the default). Stamped like any
    /// other edit, so the layout follows the Mac to other devices through iCloud.
    func setControlStrip(_ layout: ControlStripLayout?, for id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }), devices[index].controlStrip != layout else { return }
        devices[index].controlStrip = layout
        devices[index].updatedAt = Date()
        save()
    }

    /// The person turned this computer's sound on or off: from now on it's their choice, not the
    /// default (`SavedDevice.playsAudio`). Stamped like any other edit, so it follows the computer
    /// to other devices through iCloud.
    func setPlayMacAudio(_ on: Bool, for id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }),
              devices[index].playMacAudio != on || devices[index].playMacAudioChosen != true else { return }
        devices[index].playMacAudio = on
        devices[index].playMacAudioChosen = true
        devices[index].updatedAt = Date()
        save()
    }

    /// The computer's cover (`ComputerCover`); the last screen is saved as nil, as entries from
    /// before covers read. Stamped like any other edit, so the choice follows the computer through
    /// iCloud (its photo stays here).
    func setCover(_ cover: ComputerCover, for id: UUID) {
        let saved: ComputerCover? = cover == .lastScreen ? nil : cover
        guard let index = devices.firstIndex(where: { $0.id == id }), devices[index].cover != saved else { return }
        devices[index].cover = saved
        devices[index].updatedAt = Date()
        save()
    }

    func setCurtain(_ on: Bool, for id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }), (devices[index].curtain ?? false) != on else { return }
        devices[index].curtain = on
        devices[index].updatedAt = Date()
        save()
    }

    func setFillWindows(_ on: Bool, for id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }), (devices[index].fillWindows ?? false) != on else { return }
        devices[index].fillWindows = on ? true : nil
        devices[index].updatedAt = Date()
        save()
    }

    func setDisplaySize(_ position: Double, for id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }), devices[index].displaySizePosition != position else { return }
        devices[index].displaySizePosition = position
        devices[index].updatedAt = Date()
        save()
    }

    func setQuality(_ preset: QualityPreset, for id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }), (devices[index].quality ?? .auto) != preset else { return }
        devices[index].quality = preset == .auto ? nil : preset
        devices[index].updatedAt = Date()
        save()
    }

    /// The person flipped Fit Display / Virtual Display: from now on it's their choice, not the
    /// platform's default (`SavedDevice.fitsDisplay`).
    func setUseVirtualDisplay(_ on: Bool, for id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }),
              devices[index].useVirtualDisplay != on || devices[index].fitDisplayChosen != true else { return }
        devices[index].useVirtualDisplay = on
        devices[index].fitDisplayChosen = true
        devices[index].updatedAt = Date()
        save()
    }

    /// Records what a device's host said it runs (its session, or the list's availability
    /// check), so a PC is shown and controlled as a PC before the next connection. Stamped like
    /// any other edit so other devices learn it too; nothing happens while it's unchanged.
    func recordPlatform(_ platform: HostPlatform, for id: UUID) {
        let os = platform.savedOS
        guard let index = devices.firstIndex(where: { $0.id == id }),
              devices[index].platform != platform, devices[index].os != os else { return }
        devices[index].os = os
        devices[index].updatedAt = Date()
        save()
    }

    /// Remembers what the computer said it is. Stamped like an edit so it syncs, which happens
    /// once per computer: nothing is written while it matches.
    func recordModel(_ model: String, for id: UUID) {
        let model = String(model.prefix(80))
        guard !model.isEmpty, let index = devices.firstIndex(where: { $0.id == id }), devices[index].model != model else { return }
        devices[index].model = model
        devices[index].updatedAt = Date()
        save()
    }

    func recordModels(_ models: [UUID: String]) {
        for (id, model) in models { recordModel(model, for: id) }
    }

    /// Remembers the host's verified key from a device's first connection. A different key is
    /// never written over a remembered one here: the session that saw it refused to sign in, and
    /// only the person can decide to forget the old one (`forgetHostKey`).
    func recordHostKey(_ key: Data, for id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }), devices[index].hostPublicKey == nil else { return }
        devices[index].hostPublicKey = key
        devices[index].updatedAt = Date()
        DeviceSecrets.fillIn(devices[index]) // the secrets also go under the key, which other devices share
        save()
    }

    /// Writes a new identity over the saved one: the person chose to replace a changed identity
    /// with a pairing link's, and a connection proved the computer holds the link's key and saw
    /// its secret (`ClientSession.replacedHostKey`). Nothing else calls it.
    func replaceHostKey(_ key: Data, for id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }), devices[index].hostPublicKey != key else { return }
        let old = devices[index]
        devices[index].hostPublicKey = key
        devices[index].updatedAt = Date()
        DeviceSecrets.moved(from: old, to: devices[index])
        save()
    }

    /// Copies the computer's own Natural Scrolling setting into its saved one, until the person
    /// sets it in Edit Computer. Stamped like any other edit; nothing happens while it matches.
    func adoptHostNaturalScroll(_ natural: Bool, for id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }), devices[index].naturalScrollChosen != true,
              devices[index].naturalScroll != natural else { return }
        devices[index].naturalScroll = natural
        devices[index].updatedAt = Date()
        save()
    }

    /// Forgets the host's key, so the next connection trusts whatever key it meets (after
    /// Casement Host was reinstalled there, say).
    func forgetHostKey(for id: UUID) {
        guard let index = devices.firstIndex(where: { $0.id == id }), devices[index].hostPublicKey != nil else { return }
        let old = devices[index]
        devices[index].hostPublicKey = nil
        devices[index].updatedAt = Date()
        DeviceSecrets.moved(from: old, to: devices[index])
        save()
    }

    /// `recordPlatform` for every device an availability check heard from.
    func recordPlatforms(_ platforms: [UUID: HostPlatform]) {
        for (id, platform) in platforms { recordPlatform(platform, for: id) }
    }

    private func load() {
        if let raw = defaults.dictionary(forKey: tombstonesKey) as? [String: Double] {
            tombstones = raw.reduce(into: [:]) { result, entry in
                if let id = UUID(uuidString: entry.key) { result[id] = Date(timeIntervalSince1970: entry.value) }
            }
        }
        guard let data = defaults.data(forKey: defaultsKey) else {
            _ = ControlStripLayout.upgradeSavedLayouts(defaults: defaults, perMac: [])
            return
        }
        guard var decoded = try? JSONDecoder().decode([SavedDevice].self, from: data) else {
            didLoadAuthoritatively = false
            _ = ControlStripLayout.upgradeSavedLayouts(defaults: defaults, perMac: [])
            return
        }
        // A strip saved as an older standard layout picks up controls added since.
        let layouts = ControlStripLayout.upgradeSavedLayouts(defaults: defaults, perMac: decoded.map(\.controlStrip))
        for index in decoded.indices where decoded[index].controlStrip != layouts[index] {
            decoded[index].controlStrip = layouts[index]
        }
        devices = decoded
    }

    /// Saves locally, hands the list to iCloud when sync is on, and refreshes what Siri and the
    /// widgets know about.
    private func save() {
        #if os(macOS)
        if MacWindowLaunch.isWindowProcess { return }
        #endif
        #if DEBUG
        if ClientOptions.readOnlyDevices { return }
        #endif
        persist()
        cloud.push(devices: devices, tombstones: tombstones)
        publishCatalog()
    }

    /// Siri phrases, Spotlight, widgets, and the Control Center control read a small catalog
    /// rather than the full device list.
    private func publishCatalog() {
        let previous = Set(DeviceCatalog.load().map(\.id))
        let macs = catalogMacs
        DeviceCatalog.save(macs)
        let validIDs = Set(macs.map(\.id))
        var canPrunePins = didLoadAuthoritatively
        #if DEBUG
        if ClientOptions.readOnlyDevices { canPrunePins = false }
        #endif
        if canPrunePins {
            PinnedAppsStore.shared.prune(validDeviceIDs: validIDs)
        }
        PinnedAppsStore.shared.updateDeviceNames(Dictionary(uniqueKeysWithValues: macs.map { ($0.id, $0.name) }))
        WidgetCenter.shared.reloadTimelines(ofKind: DeviceCatalog.widgetKind)
        #if !os(visionOS) // no Control Center controls on visionOS
        ControlCenter.shared.reloadControls(ofKind: DeviceCatalog.controlKind)
        #endif
        VantageShortcuts.updateAppShortcutParameters()
        #if os(iOS)
        WatchBridge.shared.syncComputers(devices)
        #endif
        let removed = Array(previous.subtracting(macs.map(\.id)))
        Task { await MacSpotlight.sync(macs, removed: removed) }
    }

    private var catalogMacs: [DeviceCatalog.Mac] {
        devices.map { DeviceCatalog.Mac(id: $0.id, name: $0.name, host: $0.host, lastConnected: $0.lastConnected) }
    }

    /// Re-applies the Spotlight policy after the app lock is switched on or off: locked means no
    /// Macs in Spotlight at all.
    func refreshSpotlight() {
        let macs = catalogMacs
        Task { await MacSpotlight.sync(macs, removed: [], replacingAll: true) }
    }

    private func persist() {
        defaults.set(try? JSONEncoder().encode(devices), forKey: defaultsKey)
        let stamps = tombstones.reduce(into: [String: Double]()) { $0[$1.key.uuidString] = $1.value.timeIntervalSince1970 }
        defaults.set(stamps, forKey: tombstonesKey)
    }
}

extension DeviceStore: ScreenSessionStore {
    func savedDevice(_ id: UUID) -> SavedDevice? { devices.first { $0.id == id } }
}
