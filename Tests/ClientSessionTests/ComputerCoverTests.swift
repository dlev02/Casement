import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import VantageClientLogic

/// A cover rides inside every saved computer, so a bad one must never cost the device list: entries
/// from before covers, and kinds from a later build, still decode. And a photo kept as a cover must
/// be small and carry nothing from the original file, such as where it was taken.
@MainActor @Suite struct ComputerCoverTests {
    @Test func savedComputersDecodeWithAndWithoutCovers() throws {
        let old = #"[{"id":"6F1C2B9A-4F0E-4B8E-9C11-2D3E4F5A6B7C","name":"Studio","host":"studio.tail1234.ts.net","port":47820,"os":"macOS","connectionCount":3,"naturalScroll":true}]"#
        let decoded = try JSONDecoder().decode([SavedDevice].self, from: Data(old.utf8))
        #expect(decoded.first?.cover == nil)

        var device = decoded[0]
        for cover in [ComputerCover.preset(id: "dusk", useAccentTint: true), .preset(id: "slate", useAccentTint: false), .customPhoto, .lastScreen] {
            device.cover = cover
            let again = try JSONDecoder().decode(SavedDevice.self, from: JSONEncoder().encode(device))
            #expect(again.cover == cover)
        }

        // A kind added by a later build reads as the last screen, and the rest of the list survives.
        let future = old.replacingOccurrences(of: #""naturalScroll":true}"#, with: #""naturalScroll":true,"cover":{"kind":"video","id":"x"}}"#)
        let list = try JSONDecoder().decode([SavedDevice].self, from: Data(future.utf8))
        #expect(list.count == 1)
        #expect(list[0].cover == .lastScreen)
        // A preset this build doesn't have draws nothing new: the card falls back to the last screen.
        #expect(ComputerCover.preset(id: "someday", useAccentTint: false).preset == nil)
    }

    @Test func aPhotoIsShrunkStrippedAndRemovable() async throws {
        // A 4000 × 3000 JPEG with a GPS position in its metadata.
        let context = try #require(CGContext(data: nil, width: 4000, height: 3000, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 4000, height: 3000))
        let original = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(original, UTType.jpeg.identifier as CFString, 1, nil))
        let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 48.8584, kCGImagePropertyGPSLatitudeRef: "N",
                                    kCGImagePropertyGPSLongitude: 2.2945, kCGImagePropertyGPSLongitudeRef: "E"]
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), [kCGImagePropertyGPSDictionary: gps] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let originalSource = try #require(CGImageSourceCreateWithData(original, nil))
        #expect((CGImageSourceCopyPropertiesAtIndex(originalSource, 0, nil) as? [CFString: Any])?[kCGImagePropertyGPSDictionary] != nil)

        let prepared = try #require(await ComputerCoverStore.prepare(data: original as Data))
        #expect(max(prepared.image.width, prepared.image.height) <= 800)
        let source = try #require(CGImageSourceCreateWithData(prepared.data as CFData, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        #expect(properties?[kCGImagePropertyGPSDictionary] == nil)

        let directory = FileManager.default.temporaryDirectory.appending(path: "ComputerCoverTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ComputerCoverStore(directory: directory)
        let id = UUID()
        #expect(store.save(prepared.data, for: id))
        #expect(ComputerCoverStore(directory: directory).hasPhoto(id))
        store.remove(id)
        #expect(!store.hasPhoto(id))
        #expect(store.storedIDs().isEmpty)
    }
}
