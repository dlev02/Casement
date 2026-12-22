import CoreGraphics
import Foundation
import ImageIO
import os

/// A Mac app pinned to Casement's Home screen, Widgets, Quick Actions, and Shortcuts.
/// Stored separately from `DeviceCatalog.Mac` so older catalog readers stay untouched.
public nonisolated struct PinnedMacApp: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var deviceID: UUID
    public var deviceName: String
    public var bundleID: String
    public var appName: String
    public var pinnedAt: Date

    public init(id: UUID = UUID(), deviceID: UUID, deviceName: String, bundleID: String, appName: String, pinnedAt: Date = Date()) {
        self.id = id
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.bundleID = bundleID
        self.appName = appName
        self.pinnedAt = pinnedAt
    }
}

public nonisolated extension Collection where Element == PinnedMacApp {
    /// The pins are on more than one computer, so each one says which.
    var spanSeveralComputers: Bool { Set(map(\.deviceID)).count > 1 }
}

/// Shared persistence for pinned Mac apps and their PNG icons across the app and widget extension.
/// Mirrors `DeviceCatalog`: App Group container first (when entitled and not macOS), falling back
/// to the process's own Application Support directory.
public nonisolated enum PinnedAppsCatalog {
    public static let widgetKind = "com.benjaminlevinson.vantage.pinned-apps"
    public static let quickActionType = "me.drewlevinson.casement.open-pinned-app"
    public static let quickActionPinIDKey = "pinID"
    public static let maxCatalogBytes = 1_048_576
    public static let maxPinCount = 64
    public static let maxIconBytes = 2_097_152
    public static let minIconDimension = 16
    public static let maxIconDimension = 1024
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let log = Logger(subsystem: "com.benjaminlevinson.vantage", category: "pinnedApps")

    // MARK: Validation

    /// Strictly validates an icon payload as a real, bounded PNG whose thumbnail decodes cleanly.
    public static func validatedIconImage(from data: Data) -> CGImage? {
        guard data.count >= pngSignature.count, data.count <= maxIconBytes else { return nil }
        guard data.prefix(pngSignature.count).elementsEqual(pngSignature) else { return nil }
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
              let type = CGImageSourceGetType(source) as String?,
              type == "public.png",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              (minIconDimension...maxIconDimension).contains(width),
              (minIconDimension...maxIconDimension).contains(height) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxIconDimension,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
    }

    public static func isValidIconPNG(_ data: Data) -> Bool {
        validatedIconImage(from: data) != nil
    }

    // MARK: Deep links (strict pinned UUID only — never accepts arbitrary bundle IDs)

    public static func appURL(for pinID: UUID) -> URL {
        URL(string: "vantage://app/\(pinID.uuidString)")!
    }

    public static func pinID(from url: URL) -> UUID? {
        guard url.scheme == "vantage", url.host() == "app" else { return nil }
        let components = url.pathComponents.filter { $0 != "/" }
        guard components.count == 1 else { return nil }
        return UUID(uuidString: components[0])
    }

    // MARK: Reading

    public static func load(baseURLs: [URL]? = nil) -> [PinnedMacApp] {
        for base in baseURLs ?? candidateDirectories {
            let fileURL = base.appending(path: "pinned-apps.json")
            if let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > maxCatalogBytes {
                log.error("ignoring oversized pinned apps catalog at \(fileURL.path, privacy: .public) (\(size, privacy: .public) bytes)")
                continue
            }
            guard let data = try? Data(contentsOf: fileURL), data.count <= maxCatalogBytes else { continue }
            if let pins = try? decoder.decode([PinnedMacApp].self, from: data) {
                return Array(pins.prefix(maxPinCount))
            }
        }
        return []
    }

    public static func pin(withID id: UUID, baseURLs: [URL]? = nil) -> PinnedMacApp? {
        load(baseURLs: baseURLs).first { $0.id == id }
    }

    public static func loadIconPNG(for pinID: UUID, baseURLs: [URL]? = nil) -> Data? {
        for base in baseURLs ?? candidateDirectories {
            let url = iconURL(for: pinID, in: base)
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > maxIconBytes {
                continue
            }
            if let data = try? Data(contentsOf: url), isValidIconPNG(data) { return data }
        }
        return nil
    }

    // MARK: Writing (app only)

    public static func save(_ pins: [PinnedMacApp], baseURLs: [URL]? = nil) {
        let bounded = Array(pins.prefix(maxPinCount))
        guard let data = try? encoder.encode(bounded), data.count <= maxCatalogBytes else {
            log.error("refusing to write pinned apps catalog: encoded payload exceeded \(maxCatalogBytes, privacy: .public) bytes")
            return
        }
        for base in baseURLs ?? candidateDirectories {
            let fileURL = base.appending(path: "pinned-apps.json")
            do {
                try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
                try data.write(to: fileURL, options: .atomic)
            } catch {
                log.error("could not write pinned apps to \(fileURL.path, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
    }

    @discardableResult
    public static func saveIconPNG(_ data: Data, for pinID: UUID, baseURLs: [URL]? = nil) -> Bool {
        guard isValidIconPNG(data) else {
            log.notice("refusing to save invalid icon PNG for \(pinID.uuidString, privacy: .public) (\(data.count, privacy: .public) bytes)")
            return false
        }
        var wrote = false
        for base in baseURLs ?? candidateDirectories {
            let url = iconURL(for: pinID, in: base)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                wrote = true
            } catch {
                log.error("could not write pinned icon to \(url.path, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        return wrote
    }

    public static func deleteIconPNG(for pinID: UUID, baseURLs: [URL]? = nil) {
        for base in baseURLs ?? candidateDirectories {
            let url = iconURL(for: pinID, in: base)
            try? FileManager.default.removeItem(at: url)
        }
    }

    public static func iconURL(for pinID: UUID, in baseDirectory: URL) -> URL {
        baseDirectory.appending(path: "pinned-icons/\(pinID.uuidString).png")
    }

    // MARK: Locations

    public static var candidateDirectories: [URL] {
        var urls: [URL] = []
        #if !os(macOS)
        if let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: DeviceCatalog.appGroup) {
            urls.append(group.appending(path: "Library/Application Support/Vantage"))
        }
        #endif
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            urls.append(support.appending(path: "Vantage"))
        }
        return urls
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
