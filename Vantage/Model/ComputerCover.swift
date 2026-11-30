import CoreGraphics
import Foundation
import ImageIO
import Observation
import VantageCore

/// What a computer's card, row and Info page show in the picture's place: its last screen (the
/// default), one of Casement's drawn covers, or a photo chosen on this device.
///
/// Saved on `SavedDevice.cover`, so the choice follows the computer to other devices through
/// iCloud. A photo itself never leaves this device (`ComputerCoverStore`); another device that
/// hears `.customPhoto` without having the file shows the last screen instead.
nonisolated enum ComputerCover: Codable, Equatable, Hashable, Sendable {
    case lastScreen
    /// One of `CoverPreset.all`, in its own colours or in the app's accent colour.
    case preset(id: String, useAccentTint: Bool)
    case customPhoto

    private enum CodingKeys: String, CodingKey { case kind, id, tint }

    /// Decoding never fails: an entry from a later build with a kind this one doesn't know shows
    /// the last screen rather than losing the whole device list.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try? container.decode(String.self, forKey: .kind) {
        case "preset":
            let id = (try? container.decode(String.self, forKey: .id)) ?? CoverPreset.all[0].id
            self = .preset(id: id, useAccentTint: (try? container.decode(Bool.self, forKey: .tint)) ?? false)
        case "photo":
            self = .customPhoto
        default:
            self = .lastScreen
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .lastScreen:
            try container.encode("lastScreen", forKey: .kind)
        case .preset(let id, let tint):
            try container.encode("preset", forKey: .kind)
            try container.encode(id, forKey: .id)
            if tint { try container.encode(true, forKey: .tint) }
        case .customPhoto:
            try container.encode("photo", forKey: .kind)
        }
    }

    /// The preset this cover draws, nil for the last screen, a photo, or a preset this build doesn't have.
    var preset: CoverPreset? {
        guard case .preset(let id, _) = self else { return nil }
        return CoverPreset.named(id)
    }

    var usesAccentTint: Bool {
        if case .preset(_, let tint) = self { return tint }
        return false
    }

    /// What Edit Computer's Cover row says.
    var label: String {
        switch self {
        case .lastScreen: String(localized: "Last Screen")
        case .customPhoto: String(localized: "Photo")
        case .preset: preset?.name ?? String(localized: "Last Screen")
        }
    }
}

/// One of Casement's covers. Each is drawn in code (`CoverArtwork`), so there's nothing to download
/// or ship as an image; the drawing for each id lives with the views.
nonisolated struct CoverPreset: Identifiable, Hashable, Sendable {
    let id: String
    let name: String

    static let all: [CoverPreset] = [
        CoverPreset(id: "aurora", name: String(localized: "Aurora")),
        CoverPreset(id: "dusk", name: String(localized: "Dusk")),
        CoverPreset(id: "atelier", name: String(localized: "Atelier")),
        CoverPreset(id: "rings", name: String(localized: "Contours")),
        CoverPreset(id: "prism", name: String(localized: "Prism")),
        CoverPreset(id: "slate", name: String(localized: "Minimal")),
    ]

    static func named(_ id: String) -> CoverPreset? { all.first { $0.id == id } }
}

/// The photos people choose as covers. Like the last screen (`LastScreenStore`), they stay on this
/// device: one file per computer in `Application Support/Vantage/covers/<device id>`, about 800
/// pixels on the long side, re-encoded without the original's metadata (no location), complete file
/// protection on iOS and visionOS, excluded from backups, never synced. Removing a computer deletes
/// its photo (`DeviceStore.remove`).
@MainActor @Observable
final class ComputerCoverStore {
    static let shared = ComputerCoverStore()

    /// Bumped whenever a computer's photo is written or deleted, so its views read it again.
    private(set) var revisions: [UUID: Int] = [:]
    /// The computers with a photo on disk.
    private(set) var stored: Set<UUID> = []

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var cache: [UUID: CGImage] = [:]
    @ObservationIgnored private var loading: Set<UUID> = []
    @ObservationIgnored private var missing: Set<UUID> = []
    private let log = Log(.covers)

    init(directory: URL = ComputerCoverStore.defaultDirectory) {
        self.directory = directory
        stored = storedIDs()
    }

    nonisolated static var defaultDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appending(path: "Vantage/covers", directoryHint: .isDirectory)
    }

    func hasPhoto(_ id: UUID) -> Bool { stored.contains(id) }

    func fileURL(for id: UUID) -> URL { directory.appending(path: id.uuidString, directoryHint: .notDirectory) }

    func storedIDs() -> Set<UUID> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return Set(names.compactMap(UUID.init(uuidString:)))
    }

    /// Keeps `data` (already made small by `prepare`) as the computer's cover photo.
    @discardableResult
    func save(_ data: Data, for id: UUID) -> Bool {
        do {
            try prepareDirectory()
            #if os(iOS) || os(visionOS)
            try data.write(to: fileURL(for: id), options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: fileURL(for: id), options: .atomic)
            #endif
            cache[id] = nil
            missing.remove(id)
            stored.insert(id)
            revisions[id, default: 0] += 1
            log.info("kept a cover photo (\(data.count, privacy: .public) bytes)")
            return true
        } catch {
            log.error("couldn't keep a cover photo: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Deletes one computer's photo (the computer was removed, or the person removed the photo).
    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: fileURL(for: id))
        cache[id] = nil
        stored.remove(id)
        missing.insert(id)
        revisions[id, default: 0] += 1
    }

    /// The photo follows its computer when the entry takes another id (`DeviceMerge`).
    func move(from old: UUID, to new: UUID) {
        guard old != new, stored.contains(old), !stored.contains(new) else { return }
        do {
            try FileManager.default.moveItem(at: fileURL(for: old), to: fileURL(for: new))
        } catch {
            log.error("couldn't move a cover photo: \(error.localizedDescription, privacy: .public)")
            return
        }
        cache[new] = cache.removeValue(forKey: old)
        stored.remove(old)
        stored.insert(new)
        missing.remove(new)
        revisions[old, default: 0] += 1
        revisions[new, default: 0] += 1
    }

    /// The computer's photo if it's in memory; otherwise nil, and it's read in the background (its
    /// revision changes once it's there).
    func image(for id: UUID) -> CGImage? {
        if let image = cache[id] { return image }
        guard stored.contains(id), !loading.contains(id), !missing.contains(id) else { return nil }
        loading.insert(id)
        let url = fileURL(for: id)
        Task.detached(priority: .userInitiated) {
            let image = Self.decode(url)
            await MainActor.run { self.loaded(image, for: id) }
        }
        return nil
    }

    private func loaded(_ image: CGImage?, for id: UUID) {
        loading.remove(id)
        if let image {
            cache[id] = image
            revisions[id, default: 0] += 1
        } else {
            missing.insert(id)
        }
    }

    private func prepareDirectory() throws {
        guard !FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    nonisolated private static func decode(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// A chosen picture (any size or format ImageIO reads), turned the right way up, scaled to
    /// about 800 pixels on the long side and re-encoded as `LastScreenEncoder` does. Nil when it
    /// isn't a picture. Off the main actor: a 48-megapixel photo takes a moment.
    nonisolated static func prepare(_ source: CGImageSource) -> (data: Data, image: CGImage)? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: LastScreenEncoder.longSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let data = LastScreenEncoder.encode(image) else { return nil }
        return (data, image)
    }

    @concurrent nonisolated static func prepare(data: Data) async -> (data: Data, image: CGImage)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return prepare(source)
    }

    @concurrent nonisolated static func prepare(url: URL) async -> (data: Data, image: CGImage)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return prepare(source)
    }
}
