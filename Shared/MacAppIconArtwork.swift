import CoreGraphics
import Foundation
import ImageIO

/// A Mac app's icon readied for an iPhone or iPad. A macOS icon is a rounded tile with a clear
/// margin of about 10% on each side, so drawn as it comes it looks a fifth too small, and saved as
/// it comes it makes a Home Screen icon with a border round it.
public nonisolated struct MacAppIconArtwork: Sendable {
    /// The tile alone, its margin and shadow cropped off, or the whole icon when it isn't a tile.
    public let image: CGImage
    /// A standard rounded tile, to be clipped at `cornerRatio`; false for a free-form older icon.
    public let isTile: Bool

    /// The macOS tile's corner radius as a share of its side.
    public static let cornerRatio: CGFloat = 0.225
    public static let exportSide = 1024
    /// Narrower stored icons are the Apps rail's small ones, soft at Home Screen size.
    public static let sharpWidth = 256

    public init(_ source: CGImage) {
        guard let pixels = IconPixels(source, width: source.width, height: source.height),
              let tile = Self.tile(in: pixels), let cropped = source.cropping(to: tile) else {
            image = source
            isTile = false
            return
        }
        image = cropped
        isTile = true
    }

    // MARK: Finding the tile

    /// The bounds of a standard tile, or nil: square, centred, most of the canvas, and filled out to
    /// its rounded corners (a tile fills about 96% of its bounds, a circle 79%).
    static func tile(in pixels: IconPixels) -> CGRect? {
        guard pixels.width == pixels.height, let solid = pixels.solidBounds() else { return nil }
        let canvas = CGFloat(pixels.width)
        let bounds = solid.rect
        guard abs(bounds.width - bounds.height) <= canvas * 0.03,
              abs(bounds.midX - canvas / 2) <= canvas * 0.04, abs(bounds.midY - canvas / 2) <= canvas * 0.04,
              bounds.width >= canvas * 0.7,
              CGFloat(solid.count) >= bounds.width * bounds.height * 0.92 else { return nil }
        return bounds
    }

    // MARK: Home Screen export

    /// The icon as an opaque square PNG with square corners, which iOS rounds itself. A tile fills
    /// it, its corners continued from the colours beside them; any other icon sits on a plain ground.
    public static func homeScreenPNG(from png: Data) -> Data? {
        guard let source = PinnedAppsCatalog.validatedIconImage(from: png),
              let pixels = IconPixels(source, width: source.width, height: source.height) else { return nil }
        let square: CGImage?
        if let tile = tile(in: pixels) {
            // A hair inside the edge, past its antialiasing and highlight.
            let inset = max(1, (tile.width * 0.01).rounded())
            square = source.cropping(to: tile.insetBy(dx: inset, dy: inset)).flatMap(filledSquare)
        } else {
            square = pixels.solidBounds().flatMap { framedSquare(source, artwork: $0.rect, isLight: pixels.isMostlyLight) }
        }
        return square.flatMap(pngData)
    }

    /// The tile at full size, each row's clear ends filled with the colour just inside them, so an
    /// icon red at the top and white at the bottom keeps both in its corners.
    private static func filledSquare(_ tile: CGImage) -> CGImage? {
        let side = exportSide
        guard var pixels = IconPixels(tile, width: side, height: side) else { return nil }
        // Sampled past the rounded edge's own highlight, which would otherwise smear outwards.
        let reach = side / 64
        let rim = side / 170
        for y in 0..<side {
            guard let first = (0..<side).first(where: { pixels.alpha($0, y) >= IconPixels.solidAlpha }),
                  let last = (0..<side).last(where: { pixels.alpha($0, y) >= IconPixels.solidAlpha }) else { continue }
            let middle = (first + last) / 2
            let left = pixels.color(min(first + reach, middle), y)
            let right = pixels.color(max(last - reach, middle), y)
            for x in 0..<side {
                if first > 0, x < first + rim {
                    pixels.set(x, y, to: left)
                } else if last < side - 1, x > last - rim {
                    pixels.set(x, y, to: right)
                } else {
                    pixels.flatten(x, y, onto: x <= middle ? left : right)
                }
            }
        }
        return pixels.opaqueImage()
    }

    /// Free-form artwork centred at 80% on near-white, or on near-black when it's light itself.
    private static func framedSquare(_ source: CGImage, artwork: CGRect, isLight: Bool) -> CGImage? {
        let side = CGFloat(exportSide)
        guard let context = opaqueContext(side: exportSide) else { return nil }
        context.setFillColor(CGColor(srgbRed: isLight ? 0.13 : 0.96, green: isLight ? 0.13 : 0.96, blue: isLight ? 0.14 : 0.97, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let scale = side * 0.8 / max(artwork.width, artwork.height)
        // Core Graphics measures up from the bottom, the artwork's bounds down from the top.
        let centre = CGPoint(x: artwork.midX, y: CGFloat(source.height) - artwork.midY)
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: side / 2 - centre.x * scale, y: side / 2 - centre.y * scale,
                                        width: CGFloat(source.width) * scale, height: CGFloat(source.height) * scale))
        return context.makeImage()
    }

    fileprivate static func opaqueContext(side: Int, data: UnsafeMutableRawPointer? = nil) -> CGContext? {
        CGColorSpace(name: CGColorSpace.sRGB).flatMap {
            CGContext(data: data, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: $0,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        }
    }

    private static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// "⟨app⟩.png", safe as a file name whatever the Mac called the app.
    public static func fileName(for appName: String) -> String {
        let unsafe = CharacterSet(charactersIn: "/\\:").union(.controlCharacters).union(.newlines)
        let name = appName.components(separatedBy: unsafe).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".")))
        return (name.isEmpty ? "Mac App" : String(name.prefix(60))) + ".png"
    }
}

/// An image's pixels as premultiplied sRGB, the first row at the top.
nonisolated struct IconPixels {
    static let solidAlpha: UInt8 = 128

    let width: Int
    let height: Int
    private var bytes: [UInt8]

    init?(_ image: CGImage, width: Int, height: Int) {
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        self.width = width
        self.height = height
        bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
    }

    func alpha(_ x: Int, _ y: Int) -> UInt8 { bytes[(y * width + x) * 4 + 3] }

    /// The pixel's own colour, its transparency divided out.
    func color(_ x: Int, _ y: Int) -> [UInt8] {
        let index = (y * width + x) * 4
        let alpha = max(1, Int(bytes[index + 3]))
        return (0..<3).map { UInt8(min(255, (Int(bytes[index + $0]) * 255 + alpha / 2) / alpha)) }
    }

    mutating func set(_ x: Int, _ y: Int, to color: [UInt8]) {
        let index = (y * width + x) * 4
        for channel in 0..<3 { bytes[index + channel] = color[channel] }
        bytes[index + 3] = 255
    }

    mutating func flatten(_ x: Int, _ y: Int, onto color: [UInt8]) {
        let index = (y * width + x) * 4
        let clear = 255 - Int(bytes[index + 3])
        guard clear > 0 else { return }
        for channel in 0..<3 {
            bytes[index + channel] = UInt8(min(255, Int(bytes[index + channel]) + (Int(color[channel]) * clear + 127) / 255))
        }
        bytes[index + 3] = 255
    }

    /// The box round the pixels at least half opaque, which leaves the shadow out, and how many there are.
    func solidBounds() -> (rect: CGRect, count: Int)? {
        var minX = width, maxX = -1, minY = height, maxY = -1, count = 0
        bytes.withUnsafeBufferPointer { bytes in
            var index = 3
            for y in 0..<height {
                for x in 0..<width {
                    if bytes[index] >= Self.solidAlpha {
                        count += 1
                        minX = min(minX, x); maxX = max(maxX, x)
                        minY = min(minY, y); maxY = max(maxY, y)
                    }
                    index += 4
                }
            }
        }
        guard maxX >= 0 else { return nil }
        return (CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1), count)
    }

    /// Artwork that would vanish on a white ground.
    var isMostlyLight: Bool {
        var total = 0, count = 0
        for index in stride(from: 0, to: bytes.count, by: 4) where bytes[index + 3] >= Self.solidAlpha {
            total += (Int(bytes[index]) * 54 + Int(bytes[index + 1]) * 183 + Int(bytes[index + 2]) * 19) / Int(bytes[index + 3])
            count += 1
        }
        return count > 0 && total > count * 217 // 85% of 256
    }

    /// The pixels as an image with no transparency at all.
    mutating func opaqueImage() -> CGImage? {
        let side = width
        guard width == height else { return nil }
        return bytes.withUnsafeMutableBytes { MacAppIconArtwork.opaqueContext(side: side, data: $0.baseAddress)?.makeImage() }
    }
}
