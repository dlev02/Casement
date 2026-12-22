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
        #expect(DisplaySize.standard.applied(to: iPad, on: .macOS, panelNativeScale: 2) == iPad)
        let larger = DisplaySize.larger.applied(to: iPad, on: .macOS), more = DisplaySize.moreSpace.applied(to: iPad, on: .macOS)
        #expect(larger.widthPoints == 968 && larger.heightPoints == 667 && abs(larger.scale - 2.5) < 1e-9)
        #expect(more.widthPoints == 1513 && more.heightPoints == 1043 && abs(more.scale - 1.6) < 1e-9)
    }

    /// An iPad Pro 13-inch in iPadOS More Space (1600 × 1200 points at 2× displayScale over a
    /// 2752 × 2064 panel at 1.72× nativeScale): Default asks a Mac for the panel's pixels at 2×;
    /// a PC keeps the points.
    @Test func defaultAsksAMacForPixelExactMoreSpaceIPadOnly() {
        let iPad = Viewport(widthPoints: 1600, heightPoints: 1200, scale: 2)
        let asked = DisplaySize.standard.applied(to: iPad, on: .macOS, panelNativeScale: 1.72)
        #expect(asked == Viewport(widthPoints: 1376, heightPoints: 1032, scale: 2))
        #expect(asked.pixelWidth == 2752 && asked.pixelHeight == 2064)
        #expect(DisplaySize.standard.applied(to: iPad, on: .windows, panelNativeScale: 1.72) == iPad)
        #expect(DisplaySize.standard.applied(to: iPad, on: nil, panelNativeScale: 1.72) == iPad)
    }

    /// A 1× non-Retina monitor stays 1920 × 1080 at Default so it remains larger than Larger Text.
    @Test func nonRetinaMonitorIsUnchangedAtDefault() {
        let monitor = Viewport(widthPoints: 1920, heightPoints: 1080, scale: 1)
        let defaultNil = DisplaySize.standard.applied(to: monitor, on: .macOS, panelNativeScale: nil)
        let defaultOne = DisplaySize.standard.applied(to: monitor, on: .macOS, panelNativeScale: 1)
        let larger = DisplaySize.larger.applied(to: monitor, on: .macOS, panelNativeScale: 1)
        #expect(defaultNil == monitor)
        #expect(defaultOne == monitor)
        #expect(larger.widthPoints == 1536 && larger.heightPoints == 864)
        #expect(defaultOne.widthPoints > larger.widthPoints)
    }
}
