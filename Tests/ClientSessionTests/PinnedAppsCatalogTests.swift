import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import VantageClientLogic
import VantageShared

@MainActor
struct PinnedAppsCatalogTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "vantage-pins-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makePNG(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw CocoaError(.fileWriteUnknown)
        }
        context.setFillColor(red: 0.4, green: 0.2, blue: 0.7, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else {
            throw CocoaError(.fileWriteUnknown)
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data as Data
    }

    @Test func deepLinkAcceptsOnlyValidPinnedUUID() {
        let id = UUID()
        let url = PinnedAppsCatalog.appURL(for: id)
        #expect(PinnedAppsCatalog.pinID(from: url) == id)

        // Reject arbitrary bundle IDs, wrong scheme, wrong host, and extra path segments.
        #expect(PinnedAppsCatalog.pinID(from: URL(string: "vantage://app/com.apple.Safari")!) == nil)
        #expect(PinnedAppsCatalog.pinID(from: URL(string: "https://app/\(id.uuidString)")!) == nil)
        #expect(PinnedAppsCatalog.pinID(from: URL(string: "vantage://connect/\(id.uuidString)")!) == nil)
        #expect(PinnedAppsCatalog.pinID(from: URL(string: "vantage://app/\(id.uuidString)/extra")!) == nil)
    }

    @Test func catalogRoundTripsPinsAndValidIconsAndRejectsBadPayloads() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let macID = UUID()
        let pin = PinnedMacApp(deviceID: macID, deviceName: "Studio Mac", bundleID: "com.apple.Safari", appName: "Safari")
        PinnedAppsCatalog.save([pin], baseURLs: [dir])
        let loaded = PinnedAppsCatalog.load(baseURLs: [dir])
        #expect(loaded.count == 1)
        #expect(loaded.first?.id == pin.id)
        #expect(loaded.first?.bundleID == "com.apple.Safari")

        // 8-byte PNG signature alone, corrupt bytes, oversized bytes, and out-of-range dimensions must be rejected.
        let signatureOnly = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        #expect(!PinnedAppsCatalog.saveIconPNG(signatureOnly, for: pin.id, baseURLs: [dir]))
        #expect(PinnedAppsCatalog.loadIconPNG(for: pin.id, baseURLs: [dir]) == nil)

        let corrupt = signatureOnly + Data(repeating: 0xFF, count: 64)
        #expect(!PinnedAppsCatalog.saveIconPNG(corrupt, for: pin.id, baseURLs: [dir]))

        let oversized = Data(repeating: 0x00, count: PinnedAppsCatalog.maxIconBytes + 1)
        #expect(!PinnedAppsCatalog.saveIconPNG(oversized, for: pin.id, baseURLs: [dir]))

        let tooSmallPNG = try makePNG(width: 8, height: 8)
        #expect(!PinnedAppsCatalog.saveIconPNG(tooSmallPNG, for: pin.id, baseURLs: [dir]))

        // Valid PNG saves and round-trips cleanly.
        let validPNG = try makePNG(width: 64, height: 64)
        #expect(PinnedAppsCatalog.saveIconPNG(validPNG, for: pin.id, baseURLs: [dir]))
        #expect(PinnedAppsCatalog.loadIconPNG(for: pin.id, baseURLs: [dir]) == validPNG)

        // Failed upgrade attempts preserve the previously saved valid icon.
        #expect(!PinnedAppsCatalog.saveIconPNG(signatureOnly, for: pin.id, baseURLs: [dir]))
        #expect(!PinnedAppsCatalog.saveIconPNG(corrupt, for: pin.id, baseURLs: [dir]))
        #expect(!PinnedAppsCatalog.saveIconPNG(oversized, for: pin.id, baseURLs: [dir]))
        #expect(PinnedAppsCatalog.loadIconPNG(for: pin.id, baseURLs: [dir]) == validPNG)

        PinnedAppsCatalog.deleteIconPNG(for: pin.id, baseURLs: [dir])
        #expect(PinnedAppsCatalog.loadIconPNG(for: pin.id, baseURLs: [dir]) == nil)
    }

    @Test func catalogCapsPinCountAndRejectsOversizedJSON() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let macID = UUID()
        let many = (0..<(PinnedAppsCatalog.maxPinCount + 10)).map {
            PinnedMacApp(deviceID: macID, deviceName: "Mac", bundleID: "com.example.app\($0)", appName: "App \($0)")
        }
        PinnedAppsCatalog.save(many, baseURLs: [dir])
        #expect(PinnedAppsCatalog.load(baseURLs: [dir]).count == PinnedAppsCatalog.maxPinCount)

        let oversizedJSON = Data(repeating: 0x20, count: PinnedAppsCatalog.maxCatalogBytes + 1)
        try oversizedJSON.write(to: dir.appending(path: "pinned-apps.json"), options: .atomic)
        #expect(PinnedAppsCatalog.load(baseURLs: [dir]).isEmpty)
    }

    @Test func storePinsUnpinsMigratesPreservingIDsAndPrunes() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let macA = UUID()
        let macB = UUID()
        let canonical = UUID()
        let store = PinnedAppsStore(baseURLs: [dir])

        let safari = try #require(store.pin(deviceID: macA, deviceName: "Mac A", bundleID: "com.apple.Safari", appName: "Safari"))
        _ = store.pin(deviceID: macB, deviceName: "Mac B", bundleID: "com.apple.Notes", appName: "Notes")
        #expect(store.pins.count == 2)
        #expect(store.isPinned(deviceID: macA, bundleID: "com.apple.Safari"))

        // Migrating deviceID preserves the pin's own UUID.
        store.migrateDevice(from: macA, to: canonical, deviceName: "Studio Mac")
        #expect(store.pin(withID: safari.id)?.deviceID == canonical)
        #expect(store.pin(withID: safari.id)?.deviceName == "Studio Mac")

        // Rejecting invalid icon upgrade preserves the valid icon already cached in the store.
        let validPNG = try makePNG(width: 64, height: 64)
        #expect(store.updateIcon(validPNG, for: safari.id))
        #expect(!store.updateIcon(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), for: safari.id))
        #expect(store.iconPNG(for: safari.id) == validPNG)

        store.prune(validDeviceIDs: [canonical])
        #expect(store.pins.count == 1)
        #expect(store.pins.first?.bundleID == "com.apple.Safari")

        store.unpin(safari.id)
        #expect(store.pins.isEmpty)
    }
}
