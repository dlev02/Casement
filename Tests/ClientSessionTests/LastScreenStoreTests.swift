import CoreGraphics
import Foundation
import Testing
@testable import VantageClientLogic

/// Pictures of a computer's screen are private: turning Show Last Screen off must delete every
/// one, removing a computer must delete its own, and nothing may be written while it's off.
@MainActor @Suite struct LastScreenStoreTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "LastScreenStoreTests-\(UUID().uuidString)")
    let defaults = UserDefaults(suiteName: "LastScreenStoreTests-\(UUID().uuidString)")!
    let first = UUID()
    let second = UUID()

    private func picture() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 64, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.4, green: 0.2, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 40))
        let image = try #require(context.makeImage())
        return try #require(LastScreenEncoder.encode(image))
    }

    @Test func turningTheSettingOffDeletesEveryPictureAndKeepsNoNewOnes() throws {
        let store = LastScreenStore(directory: directory, defaults: defaults)
        #expect(store.isEnabled) // on unless turned off
        store.save(try picture(), for: first)
        store.save(try picture(), for: second)
        #expect(store.storedIDs() == [first, second])

        store.isEnabled = false
        #expect(store.storedIDs().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)))
        #expect(!store.hasPicture(first))

        store.save(try picture(), for: first) // a session ending while it's off
        #expect(store.storedIDs().isEmpty)
        // The choice is remembered.
        #expect(!LastScreenStore(directory: directory, defaults: defaults).isEnabled)
    }

    @Test func removingAComputerDeletesOnlyItsPicture() throws {
        let store = LastScreenStore(directory: directory, defaults: defaults)
        store.save(try picture(), for: first)
        store.save(try picture(), for: second)

        store.remove(first)
        #expect(store.storedIDs() == [second])
        #expect(!store.hasPicture(first))
        #expect(store.hasPicture(second))
        // A store opened later finds the same.
        #expect(LastScreenStore(directory: directory, defaults: defaults).stored == [second])
        try? FileManager.default.removeItem(at: directory)
    }
}
