import CoreGraphics
import Foundation
import Testing
@testable import VantageHostDisplays

/// The virtual display keeps the device's exact shape (no bars) and always gets a 2× mode, whose
/// short side macOS refuses under 526 points.
@Suite struct VirtualDisplayGeometryTests {
    typealias Size = VirtualDisplayGeometry.Size

    @Test func iPadShapesPassThroughExactly() {
        #expect(VirtualDisplayGeometry.normalized(pointWidth: 1210, pointHeight: 834) == Size(width: 1210, height: 834))
        #expect(VirtualDisplayGeometry.normalized(pointWidth: 834, pointHeight: 1210) == Size(width: 834, height: 1210))
        #expect(VirtualDisplayGeometry.normalized(pointWidth: 1376, pointHeight: 1032) == Size(width: 1376, height: 1032))
    }

    @Test func phonesGrowToTheFloorKeepingTheirShape() {
        for (width, height) in [(402.0, 874.0), (874.0, 402.0), (375.0, 667.0), (322.0, 699.0), (402.0, 700.0)] {
            let size = VirtualDisplayGeometry.normalized(pointWidth: width, pointHeight: height)
            #expect(min(size.width, size.height) >= VirtualDisplayGeometry.shortSideFloor, "\(width)×\(height) → \(size)")
            #expect(size.width % 2 == 0 && size.height % 2 == 0)
            // The shape stays within a pixel's rounding of the device's, so no bar shows.
            let asked = width / height, made = Double(size.width) / Double(size.height)
            #expect(abs(made - asked) / asked < 0.004, "\(width)×\(height) → \(size)")
        }
        #expect(VirtualDisplayGeometry.normalized(pointWidth: 402, pointHeight: 874) == Size(width: 560, height: 1218))
    }

    @Test func displaySizeStaysAboveTheFloorAndUnderTheCap() {
        // An iPad 11-inch at Larger Text (× 0.8) and More Space (× 1.25), and a 4K display at 1×.
        #expect(VirtualDisplayGeometry.normalized(pointWidth: 968, pointHeight: 667.2) == Size(width: 968, height: 668))
        #expect(VirtualDisplayGeometry.normalized(pointWidth: 1512.5, pointHeight: 1042.5) == Size(width: 1512, height: 1042))
        #expect(VirtualDisplayGeometry.normalized(pointWidth: 3840, pointHeight: 2160) == Size(width: 2560, height: 1440))
        // An iPhone at Larger Text lands on the same floor as Default.
        #expect(VirtualDisplayGeometry.normalized(pointWidth: 321.6, pointHeight: 699.2).width == 560)
        // Nonsense from a device still gives a display.
        #expect(VirtualDisplayGeometry.normalized(pointWidth: 0, pointHeight: .nan) == Size(width: 560, height: 560))
    }

    @Test func modesPutTheRequestFirstAndLargest() {
        let modes = VirtualDisplayGeometry.pixelModes(for: Size(width: 1210, height: 834))
        #expect(modes.first == Size(width: 2420, height: 1668))
        #expect(modes.dropFirst().allSatisfy { $0.width < 2420 && $0.height < 1668 })
        #expect(modes.contains(Size(width: 1936, height: 1334))) // Larger Text switches in place
        #expect(Set(modes).count == modes.count)
        #expect(VirtualDisplayGeometry.sizeInMillimeters(pixels: Size(width: 2420, height: 1668)) == CGSize(width: 242, height: 166.8))
    }

    @Test func productIDChangesWithShape() {
        let a = VirtualDisplayGeometry.productID(pixels: Size(width: 2420, height: 1668), refreshHz: 60)
        #expect(a == VirtualDisplayGeometry.productID(pixels: Size(width: 2420, height: 1668), refreshHz: 60))
        #expect(a != VirtualDisplayGeometry.productID(pixels: Size(width: 1668, height: 2420), refreshHz: 60))
        #expect(a != VirtualDisplayGeometry.productID(pixels: Size(width: 2420, height: 1668), refreshHz: 120))
        #expect(a > 0 && a <= 0xFFFF)
        #expect(VirtualDisplayGeometry.aspect(of: Size(width: 1210, height: 834)) == Size(width: 605, height: 417))
    }

    @Test func betterDisplayIdentifiersParseUnwrappedObjects() {
        let raw = """
        {
          "deviceType" : "Display",
          "displayID" : "1",
          "name" : "Built-in Display",
          "tagID" : "2"
        },{
          "deviceType" : "VirtualScreen",
          "displayID" : "30",
          "name" : "Casement Virtual",
          "tagID" : "153"
        }
        """
        let devices = BetterDisplayIdentifiers.parse(Data(raw.utf8))
        #expect(devices.count == 2)
        #expect(devices[1].deviceType == "VirtualScreen")
        #expect(devices[1].tagID == "153")
        #expect(devices[1].directDisplayID == 30)
        #expect(BetterDisplayIdentifiers.parse(Data("Failed.".utf8)).isEmpty)
        #expect(BetterDisplayIdentifiers.parse(Data()).isEmpty)
    }
}
