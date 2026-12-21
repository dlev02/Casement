import Testing
import VantageCore
@testable import VantageClientLogic

/// Display Size on a phone: its own points sit under a Mac's 560-point 2× floor, where scaling
/// them by a factor left all three sizes on the floor and the choice did nothing.
struct DisplaySizeTests {
    @Test func phonesGetThreeDistinctSizesInTheirOwnShape() {
        // An iPhone's picture area upright and sideways, at 3×.
        for phone in [Viewport(widthPoints: 402, heightPoints: 778, scale: 3), Viewport(widthPoints: 788, heightPoints: 371, scale: 3)] {
            var shorts: [Double] = []
            for size in DisplaySize.allCases {
                let asked = size.applied(to: phone, on: .macOS)
                let short = min(asked.widthPoints, asked.heightPoints), long = max(asked.widthPoints, asked.heightPoints)
                shorts.append(short)
                // Even points at or above the floor and under the 2560-point cap: what the Mac's
                // virtual display takes unchanged.
                #expect(asked.widthPoints.truncatingRemainder(dividingBy: 2) == 0 && asked.heightPoints.truncatingRemainder(dividingBy: 2) == 0)
                #expect(short >= 560 && long <= 2560)
                // The phone's shape (no bars) and its pixels.
                let shape = phone.widthPoints / phone.heightPoints
                #expect(abs(asked.widthPoints / asked.heightPoints - shape) / shape < 0.004, "\(size) → \(asked)")
                #expect(abs(asked.widthPoints * asked.scale - phone.widthPoints * phone.scale) < 3)
            }
            #expect(shorts == [560, 640, 780])
        }
    }

    @Test func largerScreensKeepTheirFactors() {
        let iPad = Viewport(widthPoints: 1210, heightPoints: 834, scale: 2)
        #expect(DisplaySize.standard.applied(to: iPad, on: .macOS) == iPad)
        let larger = DisplaySize.larger.applied(to: iPad, on: .macOS), more = DisplaySize.moreSpace.applied(to: iPad, on: .macOS)
        #expect(larger.widthPoints == 968 && larger.heightPoints == 667 && abs(larger.scale - 2.5) < 1e-9)
        #expect(more.widthPoints == 1513 && more.heightPoints == 1043 && abs(more.scale - 1.6) < 1e-9)
    }

    /// An iPad Pro 13-inch in iPadOS More Space (1600 × 1200 points for a 2752 × 2064 panel):
    /// Default asks a Mac for the panel's pixels at 2×, not 3200 × 2400; a PC keeps the points.
    @Test func defaultAsksAMacForTheDevicesOwnPixels() {
        let iPad = Viewport(widthPoints: 1600, heightPoints: 1200, scale: 1.72)
        let asked = DisplaySize.standard.applied(to: iPad, on: .macOS)
        #expect(asked == Viewport(widthPoints: 1376, heightPoints: 1032, scale: 2))
        #expect(asked.pixelWidth == iPad.pixelWidth && asked.pixelHeight == iPad.pixelHeight)
        #expect(DisplaySize.standard.applied(to: iPad, on: .windows) == iPad)
    }
}
