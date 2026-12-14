import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Observation
import Synchronization
import UniformTypeIdentifiers
import os
import VantageCore

/// Each computer's last screen: a small picture of what it showed when this device last saw it,
/// for its card and row in the computer list (Settings → Privacy & Security → Show Last Screen).
///
/// The pictures never leave this device: one file per computer in
/// `Application Support/Vantage/previews/<device id>`, complete file protection on iOS, excluded
/// from backups, never synced and never in the widget catalog. Turning the setting off deletes
/// every picture at once; removing a computer deletes its own (`DeviceStore.remove`).
@MainActor @Observable
final class LastScreenStore {
    static let shared = LastScreenStore()
    /// Settings → Privacy & Security → Show Last Screen. On unless turned off.
    static let settingKey = "vantage.lastScreenPreviews"

    /// Whether pictures are kept and shown. Turning it off deletes them all.
    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.settingKey)
            writeState.withLock { state in
                state.isEnabled = isEnabled
                if !isEnabled { state.globalGeneration &+= 1 }
            }
            if !isEnabled { removeAll() }
        }
    }
    /// Bumped whenever a computer's picture is written or deleted, so its views read it again.
    private(set) var revisions: [UUID: Int] = [:]
    /// The computers with a picture on disk.
    private(set) var stored: Set<UUID> = []

    private struct WriteState: Sendable {
        var isEnabled: Bool
        var globalGeneration: UInt64 = 0
        var deviceGenerations: [UUID: UInt64] = [:]
    }

    private nonisolated final class WriteStateBox: Sendable {
        private let lock: Mutex<WriteState>
        init(_ initial: WriteState) { lock = Mutex(initial) }
        func withLock<R: Sendable>(_ body: (inout WriteState) -> R) -> R { lock.withLock { body(&$0) } }
    }

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "vantage.lastscreen.io", qos: .utility)
    @ObservationIgnored private let writeState: WriteStateBox
    /// Decoded pictures, one per computer in the list at most.
    @ObservationIgnored private var cache: [UUID: CGImage] = [:]
    @ObservationIgnored private var loading: Set<UUID> = []
    @ObservationIgnored private var missing: Set<UUID> = []
    private let log = Log(.lastScreen)

    init(directory: URL = LastScreenStore.defaultDirectory, defaults: UserDefaults = .standard) {
        self.directory = directory
        self.defaults = defaults
        let enabled = defaults.object(forKey: Self.settingKey) as? Bool ?? true
        isEnabled = enabled
        writeState = WriteStateBox(WriteState(isEnabled: enabled))
        stored = storedIDs()
    }

    /// Whether the list has a picture to show for this computer.
    func hasPicture(_ id: UUID) -> Bool { isEnabled && stored.contains(id) }

    nonisolated static var defaultDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appending(path: "Vantage/previews", directoryHint: .isDirectory)
    }

    func fileURL(for id: UUID) -> URL { directory.appending(path: id.uuidString, directoryHint: .notDirectory) }

    /// The computers that have a picture on disk.
    func storedIDs() -> Set<UUID> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return Set(names.compactMap(UUID.init(uuidString:)))
    }

    /// Keeps `data` (an encoded picture, `LastScreenEncoder`) as the computer's last screen.
    func save(_ data: Data, for id: UUID) {
        guard isEnabled else { return }
        let directory = self.directory
        let url = fileURL(for: id)
        writeState.withLock { state in
            state.deviceGenerations[id, default: 0] &+= 1
        }
        do {
            try ioQueue.sync {
                try Self.writeFile(data, to: url, directory: directory)
            }
            cache[id] = nil
            missing.remove(id)
            stored.insert(id)
            revisions[id, default: 0] += 1
        } catch {
            log.error("couldn't keep a last screen: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Writes `data` off `@MainActor` on the serial I/O queue, dropping stale writes if a newer
    /// save, removal, or disable happened before the write reached disk.
    func saveInBackground(_ data: Data, for id: UUID) {
        guard isEnabled else { return }
        let directory = self.directory
        let url = fileURL(for: id)
        let (globalGen, deviceGen): (UInt64, UInt64) = writeState.withLock { state in
            let next = state.deviceGenerations[id, default: 0] &+ 1
            state.deviceGenerations[id] = next
            return (state.globalGeneration, next)
        }
        let stateLock = writeState
        let log = self.log
        ioQueue.async { [weak self] in
            let stillCurrent = stateLock.withLock { state in
                state.isEnabled && state.globalGeneration == globalGen && state.deviceGenerations[id] == deviceGen
            }
            guard stillCurrent else { return }
            do {
                try Self.writeFile(data, to: url, directory: directory)
                Task { @MainActor [weak self] in
                    guard let self, self.isEnabled, LastScreenStore.isListed?(id) ?? true else { return }
                    let current = self.writeState.withLock { state in
                        state.isEnabled && state.globalGeneration == globalGen && state.deviceGenerations[id] == deviceGen
                    }
                    guard current else { return }
                    self.cache[id] = nil
                    self.missing.remove(id)
                    self.stored.insert(id)
                    self.revisions[id, default: 0] += 1
                }
            } catch {
                log.error("couldn't keep a last screen: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Deletes one computer's picture (the computer was removed).
    func remove(_ id: UUID) {
        let url = fileURL(for: id)
        writeState.withLock { state in
            state.deviceGenerations[id, default: 0] &+= 1
        }
        ioQueue.sync {
            try? FileManager.default.removeItem(at: url)
        }
        forget(id)
    }

    /// Deletes every picture (the setting was turned off).
    func removeAll() {
        let directory = self.directory
        writeState.withLock { state in
            state.globalGeneration &+= 1
            state.deviceGenerations.removeAll()
        }
        let ids: Set<UUID> = ioQueue.sync {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
            try? FileManager.default.removeItem(at: directory)
            return Set(names.compactMap(UUID.init(uuidString:)))
        }.union(cache.keys).union(stored)
        for id in ids { forget(id) }
        log.info("deleted every last screen")
    }

    /// The computer's picture if it's in memory; otherwise nil, and it's read in the background
    /// (its revision changes once it's there).
    func image(for id: UUID) -> CGImage? {
        guard isEnabled else { return nil }
        if let image = cache[id] { return image }
        guard !loading.contains(id), !missing.contains(id) else { return nil }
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
        guard isEnabled else { return }
        if let image {
            cache[id] = image
            revisions[id, default: 0] += 1
        } else {
            missing.insert(id)
        }
    }

    private func forget(_ id: UUID) {
        cache[id] = nil
        stored.remove(id)
        missing.insert(id)
        if revisions[id] != nil { revisions[id, default: 0] += 1 }
    }

    nonisolated private static func writeFile(_ data: Data, to url: URL, directory: URL) throws {
        if !FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var dirURL = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try dirURL.setResourceValues(values)
        }
        #if os(iOS) || os(visionOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    nonisolated private static func decode(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}

/// Turns the picture on screen into the small file `LastScreenStore` keeps: about 800 pixels on
/// the long side, HEIC (JPEG where HEIC can't be written), a few tens of KB.
nonisolated enum LastScreenEncoder {
    static let longSide: CGFloat = 800
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func encode(_ pixelBuffer: CVPixelBuffer) -> Data? {
        scaledImage(pixelBuffer, longSide: longSide).flatMap { encode($0) }
    }

    /// `pixelBuffer` scaled down (never up) to at most `longSide` pixels on its longer side.
    static func scaledImage(_ pixelBuffer: CVPixelBuffer, longSide: CGFloat) -> CGImage? {
        scaledImage(CIImage(cvPixelBuffer: pixelBuffer), longSide: longSide)
    }

    /// `image` scaled down (never up) to at most `longSide` pixels on its longer side.
    static func scaledImage(_ image: CGImage, longSide: CGFloat) -> CGImage? {
        if CGFloat(max(image.width, image.height)) <= longSide { return image }
        return scaledImage(CIImage(cgImage: image), longSide: longSide)
    }

    private static func scaledImage(_ image: CIImage, longSide: CGFloat) -> CGImage? {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0, longSide > 0 else { return nil }
        let scale = min(1, longSide / max(extent.width, extent.height))
        var scaled = image
        if scale < 1, let filter = CIFilter(name: "CILanczosScaleTransform") {
            filter.setValue(image, forKey: kCIInputImageKey)
            filter.setValue(scale, forKey: kCIInputScaleKey)
            filter.setValue(1.0, forKey: kCIInputAspectRatioKey)
            scaled = filter.outputImage ?? image
        }
        let rect = scaled.extent.integral
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let cgImage = context.createCGImage(scaled, from: rect, format: .RGBA8, colorSpace: space) else { return nil }
        return cgImage
    }

    static func encode(_ image: CGImage) -> Data? {
        write(image, as: .heic, quality: 0.55) ?? write(image, as: .jpeg, quality: 0.7)
    }

    private static func write(_ image: CGImage, as type: UTType, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
