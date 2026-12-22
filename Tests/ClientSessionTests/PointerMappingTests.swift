import CoreGraphics
import Testing
import VantageCore
@testable import VantageClientLogic

/// Absolute pointing (mouse, trackpad pointer, Pencil, Direct Touch): every edge of the Mac must be
/// reachable, because macOS only reveals a hidden Dock or menu bar, or fires a hot corner, on the
/// outermost row or column; everywhere else the mapping stays exact.
struct PointerMappingTests {
    /// Drew's setup: an 11-inch iPad Pro in landscape showing a Mac display of the same size.
    let sameSize = PointerMapping(displaySize: CGSize(width: 1210, height: 834), viewSize: CGSize(width: 1210, height: 834))

    @Test func sameSizeKeepsEveryInteriorPointExact() throws {
        for point in [CGPoint(x: 605, y: 417), CGPoint(x: 100.25, y: 200.5), CGPoint(x: 1205, y: 829)] {
            #expect(try #require(sameSize.displayPoint(forViewPoint: point)) == point)
        }
    }

    /// The iPad's pointer stops at the last point of the screen (and a Pencil short of it), which
    /// used to land a row or column inside the Mac's edge.
    @Test(arguments: [
        (CGPoint(x: 605, y: 833), CGPoint(x: 605, y: 833)),       // pointer at the bottom
        (CGPoint(x: 605, y: 832.2), CGPoint(x: 605, y: 833)),     // Pencil a little short
        (CGPoint(x: 605, y: 0.5), CGPoint(x: 605, y: 0)),         // menu bar
        (CGPoint(x: 1.5, y: 417), CGPoint(x: 0, y: 417)),         // Dock on the left
        (CGPoint(x: 1209, y: 417), CGPoint(x: 1209, y: 417)),     // Dock on the right
        (CGPoint(x: 1209, y: 833), CGPoint(x: 1209, y: 833)),     // bottom-right hot corner
        (CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 0)),               // top-left hot corner
        (CGPoint(x: 605, y: 900), CGPoint(x: 605, y: 833)),       // past the view (a drag)
        (CGPoint(x: -40, y: -40), CGPoint(x: 0, y: 0)),
    ])
    func sameSizeReachesEveryEdge(view: CGPoint, mac: CGPoint) throws {
        #expect(try #require(sameSize.displayPoint(forViewPoint: view)) == mac)
    }

    /// iPadOS takes the pointer while it's pushed along the top or bottom edge, so a slide
    /// toward a hot corner often ends a little short; near a corner, an edge position finishes
    /// the trip. Off the edge, corners are ordinary.
    @Test(arguments: [
        (CGPoint(x: 1195, y: 833), CGPoint(x: 1209, y: 833)),     // bottom edge, 15 short of the corner
        (CGPoint(x: 10, y: 0.5), CGPoint(x: 0, y: 0)),            // top edge near the Apple menu corner
        (CGPoint(x: 1209, y: 12), CGPoint(x: 1209, y: 0)),        // right edge near the top
        (CGPoint(x: 1190, y: 833), CGPoint(x: 1190, y: 833)),     // 20 short: stays put
        (CGPoint(x: 1200, y: 820), CGPoint(x: 1200, y: 820)),     // near the corner but off the edges
    ])
    func edgePositionsNearACornerLandInIt(view: CGPoint, mac: CGPoint) throws {
        #expect(try #require(sameSize.displayPoint(forViewPoint: view)) == mac)
    }

    /// A 16:10 Mac on a 4:3-ish iPad: black bars above and below, and more Mac points than iPad
    /// points across, so the iPad's last column used to map to 1918.4 of 1920.
    @Test func widerMacLetterboxedTopAndBottom() throws {
        let mapping = PointerMapping(displaySize: CGSize(width: 1920, height: 1200), viewSize: CGSize(width: 1210, height: 834))
        let rect = mapping.videoRect
        #expect(rect.minX == 0 && rect.width == 1210)
        #expect(abs(rect.minY - 38.875) < 0.001)

        #expect(try #require(mapping.displayPoint(forViewPoint: CGPoint(x: 1209, y: 417))).x == 1919)
        #expect(try #require(mapping.displayPoint(forViewPoint: CGPoint(x: 605, y: 833))).y == 1199)  // in the bottom bar
        #expect(try #require(mapping.displayPoint(forViewPoint: CGPoint(x: 605, y: 20))).y == 0)      // in the top bar
        #expect(try #require(mapping.displayPoint(forViewPoint: CGPoint(x: 605, y: rect.maxY - 1))).y == 1199)
        let centre = try #require(mapping.displayPoint(forViewPoint: CGPoint(x: 605, y: 417)))
        #expect(abs(centre.x - 960) < 0.001 && abs(centre.y - 600) < 0.001)
    }

    /// Turning the iPad to portrait moves the bars; every edge still lands on the Mac's edge and
    /// the middle stays the middle.
    @Test(arguments: [CGSize(width: 1376, height: 1032), CGSize(width: 1032, height: 1376)])
    func rotationKeepsEdgesAndCentre(viewSize: CGSize) throws {
        let mapping = PointerMapping(displaySize: CGSize(width: 1512, height: 982), viewSize: viewSize)
        let rect = mapping.videoRect
        let corners = [(CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: 0, y: 0)),
                       (CGPoint(x: rect.maxX - 1, y: rect.minY + 1), CGPoint(x: 1511, y: 0)),
                       (CGPoint(x: rect.minX + 1, y: rect.maxY - 1), CGPoint(x: 0, y: 981)),
                       (CGPoint(x: viewSize.width - 1, y: viewSize.height - 1), CGPoint(x: 1511, y: 981))]
        for (view, mac) in corners {
            #expect(try #require(mapping.displayPoint(forViewPoint: view)) == mac)
        }
        let centre = try #require(mapping.displayPoint(forViewPoint: CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)))
        #expect(abs(centre.x - 756) < 0.001 && abs(centre.y - 491) < 0.001)
    }

    /// A Mac display smaller than the iPad is scaled up: the edge snap is in iPad points, and
    /// nothing maps past the last row or column.
    @Test func smallerMacScaledUp() throws {
        let mapping = PointerMapping(displaySize: CGSize(width: 800, height: 600), viewSize: CGSize(width: 1376, height: 1032))
        #expect(mapping.videoRect == CGRect(x: 0, y: 0, width: 1376, height: 1032))
        #expect(try #require(mapping.displayPoint(forViewPoint: CGPoint(x: 1375, y: 1031))) == CGPoint(x: 799, y: 599))
        // 1372 is 4 iPad points in, outside the snap: 1372 / 1376 × 800 = 797.67, still inside.
        let near = try #require(mapping.displayPoint(forViewPoint: CGPoint(x: 1372, y: 516)))
        #expect(abs(near.x - 797.674) < 0.01)
    }

    /// The snap only covers the outermost `edgeSnap` points; just past it the mapping is linear.
    @Test func snapStopsAtItsMargin() throws {
        let snap = PointerMapping.edgeSnap
        #expect(try #require(sameSize.displayPoint(forViewPoint: CGPoint(x: snap, y: 417))).x == 0)
        #expect(try #require(sameSize.displayPoint(forViewPoint: CGPoint(x: snap + 0.5, y: 417))).x == snap + 0.5)
        #expect(try #require(sameSize.displayPoint(forViewPoint: CGPoint(x: 1210 - snap - 0.5, y: 417))).x == 1210 - snap - 0.5)
    }

    @Test func nothingBeforeTheViewHasASize() {
        #expect(PointerMapping(displaySize: CGSize(width: 1210, height: 834), viewSize: .zero)
            .displayPoint(forViewPoint: CGPoint(x: 10, y: 10)) == nil)
    }

    /// Direct Touch on an iPhone held upright: a short picture under the camera with a tall empty
    /// area below it. A touch that begins in that area must do nothing, or a stray touch clicks the
    /// computer's bottom edge, where the Dock is; within a fingertip of the picture still counts,
    /// so its very edge stays easy to hit.
    @Test(arguments: [
        (CGPoint(x: 200, y: 300), true),     // on the picture
        (CGPoint(x: 200, y: 483 + 20), true), // just under its bottom edge
        (CGPoint(x: 200, y: 600), false),     // the empty area below
        (CGPoint(x: 200, y: 62 - 30), false), // above it, under the camera
        (CGPoint(x: 200, y: 760), false),     // by the strip
    ])
    func uprightPhoneIgnoresTouchesAwayFromThePicture(point: CGPoint, takes: Bool) {
        let mapping = PointerMapping(displaySize: CGSize(width: 640, height: 670), viewSize: CGSize(width: 402, height: 874),
                                     area: CGRect(x: 0, y: 62, width: 402, height: 703), alignsTop: true)
        #expect(mapping.takesTouch(at: point) == takes)
    }

    /// Letterbox bars beside a picture: a finger at the screen's edge, within a fingertip of the
    /// picture, still reaches the computer's edge; one deep in a wide bar doesn't.
    @Test func letterboxBarsKeepAFingertipOfEdge() throws {
        let mapping = PointerMapping(displaySize: CGSize(width: 1440, height: 900), viewSize: CGSize(width: 1376, height: 1032))
        let picture = mapping.videoRect
        #expect(mapping.takesTouch(at: CGPoint(x: 600, y: picture.maxY + 10)))
        #expect(try #require(mapping.displayPoint(forViewPoint: CGPoint(x: 600, y: picture.maxY + 10))).y == 899)
        #expect(!mapping.takesTouch(at: CGPoint(x: 600, y: picture.maxY + 60)))
    }

    /// The display size arrives after the view's first layout. The picture's rect used to be
    /// stored at layout time, so the mapping kept the default display's shape until the iPad rotated.
    @Test @MainActor func displaySizeArrivingAfterLayoutIsUsed() throws {
        let input = InputController()
        var sent: [PointerEvent] = []
        input.send = { if case .pointerEvent(let event) = $0 { sent.append(event) } }
        input.viewSize = CGSize(width: 1032, height: 1376)             // layout first (portrait)
        input.displayPointSize = CGSize(width: 1032, height: 1324)     // then the stream's display
        input.moveAbsolute(viewPoint: CGPoint(x: 516, y: 1375), action: .move)
        input.moveAbsolute(viewPoint: CGPoint(x: 516, y: 688), action: .move)
        #expect(sent.map(\.y) == [1323, 662])
    }

    // MARK: The viewport minimap

    /// An iPhone held sideways with the keyboard up: a 16:10 Mac fills the height (402 pt) and
    /// only the top 180 pt are in sight above the keyboard and its key row.
    let picture = CGRect(x: 79, y: 0, width: 643.2, height: 402)
    let visible = CGRect(x: 0, y: 0, width: 874, height: 180)

    @Test func onlyAPictureTallerThanWhatsInSightIsPannable() {
        #expect(PicturePan.isPannable(picture: picture, visible: visible))
        #expect(!PicturePan.isPannable(picture: picture, visible: nil))  // keyboard down
        // Shorter than what's in sight but partly covered: it slides up whole with the pointer.
        #expect(!PicturePan.isPannable(picture: CGRect(x: 0, y: 300, width: 800, height: 400),
                                       visible: CGRect(x: 0, y: 0, width: 800, height: 600)))
    }

    /// The outline the minimap draws, and the pan for a finger on it: the picture never moves
    /// below its own place nor above its bottom edge meeting the keyboard, wherever the finger is.
    @Test func minimapFractionsAndPansStayWithinThePicture() {
        let top = PicturePan.visibleFractionRange(picture: picture, visible: visible, panY: 0)
        #expect(top.lowerBound == 0 && abs(top.upperBound - 180 / 402) < 0.0001)
        let lowest = PicturePan.panRange(picture: picture, visible: visible).lowerBound
        #expect(lowest == -222)
        let bottom = PicturePan.visibleFractionRange(picture: picture, visible: visible, panY: lowest)
        #expect(abs(bottom.lowerBound - 222 / 402) < 0.0001 && bottom.upperBound == 1)

        #expect(PicturePan.panY(forCenterFraction: 0, picture: picture, visible: visible) == 0)
        #expect(PicturePan.panY(forCenterFraction: 1, picture: picture, visible: visible) == lowest)
        #expect(PicturePan.panY(forCenterFraction: -3, picture: picture, visible: visible) == 0)
        // The middle of the picture in the middle of what's in sight: 90 - 201.
        #expect(abs(PicturePan.panY(forCenterFraction: 0.5, picture: picture, visible: visible) + 111) < 0.0001)
    }

    /// Where the minimap put the picture holds through layouts and pointer moves that stay in
    /// sight; a move that leaves the pointer out of sight follows it again from there, and the
    /// keyboard going down forgets it.
    @Test func aManualPanHoldsUntilThePointerLeavesTheView() {
        func resolve(pointerY: CGFloat, manual: CGFloat?, moved: Bool) -> (pan: CGFloat, manual: CGFloat?) {
            PicturePan.resolve(picture: picture, pointerY: pointerY, visible: visible, current: -150,
                               manual: manual, pointerMoved: moved)
        }
        // Scrubbed to the bottom with the pointer near the top, out of sight: a layout keeps it.
        #expect(resolve(pointerY: 20, manual: -222, moved: false) == (-222, -222))
        // The pointer moves within what's in sight (Direct Touch on the picture): still held.
        #expect(resolve(pointerY: 300, manual: -222, moved: true) == (-222, -222))
        // A move with the pointer out of sight: following again, just far enough to show it.
        let following = resolve(pointerY: 20, manual: -222, moved: true)
        #expect(following.manual == nil && following.pan > -222 && 20 + following.pan >= 0)
        // Keyboard down.
        #expect(PicturePan.resolve(picture: picture, pointerY: 20, visible: nil, current: -222, manual: -222, pointerMoved: false) == (0, nil))
    }

    // MARK: PictureFocus (`focusRect`)

    @Test func focusRectZoomsAndRoundTripsCoordinates() throws {
        let display = CGSize(width: 1200, height: 800)
        let view = CGSize(width: 1200, height: 800)
        let focus = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let mapping = PointerMapping(displaySize: display, viewSize: view, focusRect: focus)

        #expect(abs(mapping.pictureScale - 2.0) < 0.001)
        #expect(abs(mapping.videoRect.minX - (-600)) < 0.001)
        #expect(abs(mapping.videoRect.minY - (-400)) < 0.001)
        #expect(abs(mapping.videoRect.width - 2400) < 0.001)
        #expect(abs(mapping.videoRect.height - 1600) < 0.001)

        // Center of view maps to center of display.
        let centerDisplay = try #require(mapping.displayPoint(forViewPoint: CGPoint(x: 600, y: 400)))
        #expect(abs(centerDisplay.x - 600) < 0.001 && abs(centerDisplay.y - 400) < 0.001)

        // Inverse matches.
        let roundTrip = mapping.viewPoint(forDisplayPoint: CGPoint(x: 420, y: 310))
        let back = try #require(mapping.displayPoint(forViewPoint: roundTrip))
        #expect(abs(back.x - 420) < 0.001 && abs(back.y - 310) < 0.001)
    }

    @Test func focusRectDisablesEdgeSnapOnCroppedInteriorEdges() throws {
        let display = CGSize(width: 1200, height: 800)
        let view = CGSize(width: 1200, height: 800)
        let focus = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let mapping = PointerMapping(displaySize: display, viewSize: view, focusRect: focus)

        // Top-left of the zoomed view is display (300, 200), NOT snapped to (0, 0).
        let topLeft = try #require(mapping.displayPoint(forViewPoint: CGPoint(x: 0.5, y: 0.5)))
        #expect(topLeft.x > 290 && topLeft.y > 190)

        // Bottom-right of the zoomed view is display (900, 600), NOT snapped to (1199, 799).
        let bottomRight = try #require(mapping.displayPoint(forViewPoint: CGPoint(x: 1199.5, y: 799.5)))
        #expect(bottomRight.x < 910 && bottomRight.y < 610)
    }

    @Test func normalizedFocusRectClampsAndRespectsScaleBounds() {
        let display = CGSize(width: 1440, height: 900)
        let viewport = CGSize(width: 1210, height: 834)
        let baseline = Geometry.aspectFit(display, in: viewport).width / display.width

        // Tiny prompt near top-left edge gets clamped and stays <= maxScale.
        let tiny = PointerMapping.normalizedFocusRect(
            around: CGRect(x: 0.01, y: 0.01, width: 0.06, height: 0.08),
            displaySize: display,
            viewportSize: viewport,
            marginRatio: 0.22,
            minScale: 1.4,
            maxScale: 2.4
        )
        #expect(tiny.minX >= 0 && tiny.minY >= 0 && tiny.maxX <= 1 && tiny.maxY <= 1)
        let tinyMapping = PointerMapping(displaySize: display, viewSize: viewport, focusRect: tiny)
        let tinyFactor = tinyMapping.pictureScale / baseline
        #expect(tinyFactor <= 2.41 && tinyFactor >= 1.39)

        // Medium prompt near bottom-right stays clamped inside [0, 1] × [0, 1].
        let corner = PointerMapping.normalizedFocusRect(
            around: CGRect(x: 0.85, y: 0.85, width: 0.14, height: 0.14),
            displaySize: display,
            viewportSize: viewport
        )
        #expect(corner.minX >= 0 && corner.minY >= 0 && corner.maxX <= 1.0001 && corner.maxY <= 1.0001)
    }
}
