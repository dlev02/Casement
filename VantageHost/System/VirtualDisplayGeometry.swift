import CoreGraphics
import Foundation

/// The shape Casement Host gives its virtual display for a device's viewport, kept apart from
/// CoreGraphics so it can be checked alone (`HostDisplayTests`). The rules come from
/// `docs/research/virtual-display.md` §2.3.
nonisolated enum VirtualDisplayGeometry {
    /// A size in points (or pixels, where a name says so).
    struct Size: Equatable, Hashable, Sendable, CustomStringConvertible {
        var width: Int
        var height: Int
        var description: String { "\(width)×\(height)" }
    }

    /// macOS refuses a 2× (HiDPI) mode whose short side is under 526 points (rule 4); the floor
    /// keeps a margin above that, and leaves a phone's picture wide enough for Mac apps.
    static let shortSideFloor = 560
    /// The largest side in pixels the display is given (2560 points at 2×).
    static let maxPixelSide = 5120
    /// Below this the picture would be unusable whatever the device asked for.
    static let minimumPointSide = 320

    /// The point size to give the display for a viewport: the viewport's exact shape (so the
    /// device shows no bars), scaled up until the short side reaches `shortSideFloor` (a phone, or
    /// Display Size's Larger Text) and down until the long side fits `maxPixelSide` at 2×, in even
    /// points. Where both can't hold (a shape longer than about 4.5 : 1) the cap wins.
    static func normalized(pointWidth: Double, pointHeight: Double) -> Size {
        let width = pointWidth.isFinite && pointWidth > 0 ? pointWidth : Double(shortSideFloor)
        let height = pointHeight.isFinite && pointHeight > 0 ? pointHeight : Double(shortSideFloor)
        let short = min(width, height), long = max(width, height)
        var scale = 1.0
        if short < Double(shortSideFloor) { scale = Double(shortSideFloor) / short }
        let maxPoints = Double(maxPixelSide / 2)
        if long * scale > maxPoints { scale = maxPoints / long }
        func even(_ value: Double) -> Int { max(minimumPointSide, Int((value / 2).rounded()) * 2) }
        return Size(width: min(even(width * scale), maxPixelSide / 2), height: min(even(height * scale), maxPixelSide / 2))
    }

    /// Smaller sizes of the same shape offered beside the one asked for: a rich list is what
    /// makes macOS synthesize the 2× twins (rule 3), and Display Size's Larger Text (0.8) can
    /// switch to one in place.
    static let modeFactors: [Double] = [1, 0.8, 0.75, 0.625, 0.5]

    /// The display's modes in pixels, the one asked for (at 2×) first and largest, so it's the
    /// preferred mode and matches `maxPixelsWide`/`maxPixelsHigh` (rules 1–3).
    static func pixelModes(for points: Size) -> [Size] {
        var modes: [Size] = []
        for factor in modeFactors {
            let width = Int((Double(points.width * 2) * factor / 2).rounded()) * 2
            let height = Int((Double(points.height * 2) * factor / 2).rounded()) * 2
            let mode = Size(width: width, height: height)
            if width >= 2, height >= 2, !modes.contains(mode) { modes.append(mode) }
        }
        return modes
    }

    /// A physical size that makes macOS's own density guess pick 2× (rule 5): 254 pixels an inch
    /// is a tenth of a millimetre a pixel, between a MacBook's and an iPad's panel.
    static func sizeInMillimeters(pixels: Size) -> CGSize {
        CGSize(width: Double(pixels.width) / 10, height: Double(pixels.height) / 10)
    }

    /// A product number per shape and rate (rule 6): macOS remembers modes per display identity,
    /// so one reused across shapes would bring back a stale mode. FNV-1a, folded to 16 bits as in
    /// an EDID, never zero.
    static func productID(pixels: Size, refreshHz: Int) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for value in [pixels.width, pixels.height, refreshHz] {
            for byte in withUnsafeBytes(of: UInt32(truncatingIfNeeded: value).littleEndian, Array.init) {
                hash = (hash ^ UInt32(byte)) &* 16_777_619
            }
        }
        let folded = (hash >> 16) ^ (hash & 0xFFFF)
        return folded == 0 ? 1 : folded
    }

    /// The smallest whole-number ratio of a size (BetterDisplay's `aspectWidth`/`aspectHeight`).
    static func aspect(of size: Size) -> Size {
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? max(a, 1) : gcd(b, a % b) }
        let divisor = gcd(size.width, size.height)
        return Size(width: size.width / divisor, height: size.height / divisor)
    }

    /// The refresh rate to declare: 120 Hz for a device that streams faster than 60, else 60.
    static func refreshHz(forTargetFPS fps: Int) -> Int { fps > 60 ? 120 : 60 }
}

/// Parses `betterdisplaycli get … -identifiers` output, which is comma-separated JSON objects
/// without an enclosing array (`docs/research/virtual-display.md` §1.1).
nonisolated enum BetterDisplayIdentifiers {
    struct Device: Equatable, Decodable, Sendable {
        var tagID: String?
        var displayID: String?
        var deviceType: String?
        var name: String?

        var directDisplayID: CGDirectDisplayID? {
            displayID.flatMap(CGDirectDisplayID.init).flatMap { $0 == 0 ? nil : $0 }
        }
    }

    static func parse(_ data: Data) -> [Device] {
        guard let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw.hasPrefix("{") else { return [] }
        let wrapped = "[\(raw)]"
        return (try? JSONDecoder().decode([Device].self, from: Data(wrapped.utf8))) ?? []
    }
}
