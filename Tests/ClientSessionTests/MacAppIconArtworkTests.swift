import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import VantageShared

/// The icon a person saves for Shortcuts: a mistake shows only on their Home Screen, as a border or
/// black corners.
struct MacAppIconArtworkTests {
    private let red = CGColor(srgbRed: 1, green: 0.2, blue: 0.25, alpha: 1)
    private let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)

    private func png(side: Int = 512, _ draw: (CGContext) -> Void) throws -> Data {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        draw(context)
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// A macOS tile with its shadow, red over white like Calendar's.
    private func splitTile() throws -> Data {
        try png { context in
            let tile = CGRect(x: 50, y: 50, width: 412, height: 412)
            let shape = CGPath(roundedRect: tile, cornerWidth: 92, cornerHeight: 92, transform: nil)
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -5), blur: 10, color: CGColor(gray: 0, alpha: 0.3))
            context.setFillColor(white)
            context.addPath(shape)
            context.fillPath()
            context.restoreGState()
            context.addPath(shape)
            context.clip()
            context.setFillColor(red)
            context.fill(CGRect(x: 50, y: 330, width: 412, height: 132))
        }
    }

    private func decode(_ png: Data) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func isClose(_ color: [UInt8], _ expected: [Int]) -> Bool {
        zip(color, expected).allSatisfy { abs(Int($0) - $1) <= 6 }
    }

    @Test func standardTileIsFoundAndCroppedWhileFreeFormIconsAreLeftAlone() throws {
        let tile = MacAppIconArtwork(try decode(try splitTile()))
        #expect(tile.isTile)
        #expect((410...414).contains(tile.image.width) && (410...414).contains(tile.image.height))

        let circle = MacAppIconArtwork(try decode(try png { context in
            context.setFillColor(red)
            context.fillEllipse(in: CGRect(x: 50, y: 50, width: 412, height: 412))
        }))
        #expect(!circle.isTile)
        #expect(circle.image.width == 512)
    }

    @Test func tileExportFillsTheSquareAndKeepsEachCornersColour() throws {
        let image = try decode(try #require(MacAppIconArtwork.homeScreenPNG(from: try splitTile())))
        #expect(image.width == 1024 && image.height == 1024)
        #expect([.none, .noneSkipLast, .noneSkipFirst].contains(image.alphaInfo))
        let pixels = try #require(IconPixels(image, width: 1024, height: 1024))
        #expect(try #require(pixels.solidBounds()).count == 1024 * 1024)
        for x in [0, 40, 983, 1023] {
            for y in [0, 40] { #expect(isClose(pixels.color(x, y), [255, 51, 64]), "top corner at \(x), \(y)") }
            for y in [983, 1023] { #expect(isClose(pixels.color(x, y), [255, 255, 255]), "bottom corner at \(x), \(y)") }
        }
    }

    @Test func freeFormExportSitsOnAPlainOpaqueGround() throws {
        let image = try decode(try #require(MacAppIconArtwork.homeScreenPNG(from: try png { context in
            context.setFillColor(red)
            context.fillEllipse(in: CGRect(x: 20, y: 120, width: 300, height: 300)) // off centre
        })))
        #expect(image.width == 1024 && image.height == 1024)
        #expect([.none, .noneSkipLast, .noneSkipFirst].contains(image.alphaInfo))
        let pixels = try #require(IconPixels(image, width: 1024, height: 1024))
        for (x, y) in [(0, 0), (1023, 0), (0, 1023), (1023, 1023), (512, 90), (90, 512)] {
            #expect(isClose(pixels.color(x, y), [245, 245, 247]), "ground at \(x), \(y)")
        }
        for (x, y) in [(512, 512), (512, 115), (512, 908), (115, 512), (908, 512)] {
            #expect(isClose(pixels.color(x, y), [255, 51, 64]), "artwork at \(x), \(y)")
        }
    }

    @Test func fileNamesAreSafe() {
        #expect(MacAppIconArtwork.fileName(for: "Aside Browser") == "Aside Browser.png")
        #expect(MacAppIconArtwork.fileName(for: "../a/b:c") == "a b c.png")
        #expect(MacAppIconArtwork.fileName(for: " . ") == "Mac App.png")
    }
}
