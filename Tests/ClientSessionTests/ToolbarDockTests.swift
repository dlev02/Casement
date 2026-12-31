import CoreGraphics
import Testing
@testable import VantageClientLogic

/// An 11-inch iPad in landscape with the strip expanded (700 × 52) in a corner.
@MainActor struct ToolbarDockTests {
    let area = CGRect(x: 12, y: 44, width: 1186, height: 778)

    func placement(_ dock: ToolbarDock) -> ToolbarPlacement {
        let size = CGSize(width: 700, height: 52)
        let x = dock.isLeading ? area.minX : area.maxX - size.width
        let y = dock.isTop ? area.minY : area.maxY - size.height
        return ToolbarPlacement(area: area, frame: CGRect(origin: CGPoint(x: x, y: y), size: size))
    }

    @Test func sidewaysFlickThatDriftsDownStaysOnTop() {
        let corner = placement(.topLeft).corner(translation: CGSize(width: 250, height: 60),
                                                predicted: CGSize(width: 900, height: 300))
        #expect(corner == .topRight)
    }

    @Test func smallNudgeStaysInItsCorner() {
        #expect(placement(.bottomLeft).corner(translation: CGSize(width: 10, height: -10),
                                              predicted: CGSize(width: 20, height: -20)) == .bottomLeft)
    }

    @Test func diagonalThrowCrossesBothAxes() {
        #expect(placement(.bottomRight).corner(translation: CGSize(width: -150, height: -120),
                                               predicted: CGSize(width: -700, height: -600)) == .topLeft)
    }

    @Test func slowDragPastTheMiddleLandsWhereItWasLeft() {
        let move = CGSize(width: 400, height: -500)
        #expect(placement(.bottomLeft).corner(translation: move, predicted: move) == .topRight)
    }

    @Test func verticalFlickOnlyMovesVertically() {
        #expect(placement(.bottomRight).corner(translation: CGSize(width: -30, height: -100),
                                               predicted: CGSize(width: -120, height: -800)) == .topRight)
    }

    @Test func stripFollowsTheFingerAcrossTheWholeScreen() {
        let bottomLeft = placement(.bottomLeft)
        // The old limit was half the screen; the strip now reaches the far side.
        #expect(bottomLeft.constrained(CGSize(width: 480, height: -700)) == CGSize(width: 480, height: -700))
        // Past the edge it resists instead of stopping dead.
        let past = bottomLeft.constrained(CGSize(width: 900, height: 0)).width
        #expect(past > 486 && past < 486 + 120)
        #expect(bottomLeft.constrained(CGSize(width: 0, height: 200)).height < 60)
    }

    @Test func topBannerClearsCollidingTopDockedStripOnlyWhenTheyOverlap() {
        // Upright iPhone: top-left collapsed strip overlaps the wide centered lock banner.
        let phoneStrip = CGRect(x: 12, y: 12, width: 140, height: 52)
        let phoneClearance = SessionChromeLayout.topBannerClearance(
            safeWidth: 393, bannerWidth: 369, stripFrame: phoneStrip, dockIsTop: true)
        #expect(phoneClearance == 64) // strip.maxY (64) + 8 - 8

        // Full-width iPad: collapsed top-left strip sits clear of the 560 pt centered banner.
        let iPadCollapsed = CGRect(x: 12, y: 44, width: 140, height: 52)
        #expect(SessionChromeLayout.topBannerClearance(
            safeWidth: 1024, bannerWidth: 560, stripFrame: iPadCollapsed, dockIsTop: true) == 0)

        // Full-width iPad with expanded strip reaching into the banner's span: clears cleanly.
        let iPadExpanded = CGRect(x: 12, y: 44, width: 420, height: 52)
        #expect(SessionChromeLayout.topBannerClearance(
            safeWidth: 1024, bannerWidth: 560, stripFrame: iPadExpanded, dockIsTop: true) == 96)

        // Bottom-docked or hidden strip: never shifts top banners.
        #expect(SessionChromeLayout.topBannerClearance(
            safeWidth: 393, bannerWidth: 369, stripFrame: phoneStrip, dockIsTop: false) == 0)
        #expect(SessionChromeLayout.topBannerClearance(
            safeWidth: 393, bannerWidth: 369, stripFrame: nil, dockIsTop: true) == 0)
    }

    @Test func oneShotStripItemsAutoCollapseWhileRepeatableControlsStayOpen() {
        #expect(StripItem.spotlight.collapsesStrip)
        #expect(StripItem.startMenu.collapsesStrip)
        #expect(StripItem.missionControl.collapsesStrip)
        #expect(StripItem.sendClipboard.collapsesStrip)
        #expect(StripItem.sendFile.collapsesStrip)
        #expect(!StripItem.command.collapsesStrip)
        #expect(!StripItem.leftArrow.collapsesStrip)
        #expect(!StripItem.escape.collapsesStrip)
        #expect(!StripItem.undo.collapsesStrip)
        #expect(!StripItem.keyboard.collapsesStrip)
    }

    /// A vertical strip nearly fills an upright iPhone, so its centre is always close to the middle.
    @Test func verticalStripStaysInItsCornerUnlessThrown() {
        let area = CGRect(x: 12, y: 12, width: 378, height: 754)
        let strip = ToolbarPlacement(area: area, frame: CGRect(x: 338, y: 122, width: 52, height: 644))
        let nudge = CGSize(width: -10, height: -90)
        #expect(strip.corner(translation: nudge, predicted: nudge, from: .bottomRight) == .bottomRight)
        #expect(strip.corner(translation: CGSize(width: -10, height: -150), predicted: CGSize(width: -40, height: -700),
                             from: .bottomRight) == .topRight)
        #expect(strip.corner(translation: CGSize(width: -150, height: -20), predicted: CGSize(width: -500, height: -40),
                             from: .bottomRight) == .bottomLeft)
    }

    @Test func bannersStepAsideForAVerticalStrip() {
        let strip = CGRect(x: 338, y: 12, width: 52, height: 644)
        #expect(SessionChromeLayout.bannerSideInset(safeWidth: 402, stripFrame: strip, dockIsLeading: false) == 68)
        #expect(SessionChromeLayout.bannerSideInset(safeWidth: 402, stripFrame: nil, dockIsLeading: false) == 0)
        // A wide iPad has room for the widest banner already.
        let iPad = CGRect(x: 12, y: 44, width: 52, height: 644)
        #expect(SessionChromeLayout.bannerSideInset(safeWidth: 1024, stripFrame: iPad, dockIsLeading: true) == 0)
    }

    @Test(arguments: ToolbarDock.allCases)
    func verticalOverlaysClearTheCardAtEveryCorner(dock: ToolbarDock) {
        let safe = CGRect(x: 12, y: 60, width: 378, height: 754)
        let rail = CGRect(x: dock.isLeading ? 74 : 266, y: safe.minY, width: 62, height: safe.height)
        for width: CGFloat in [150, 314] {
            let card = CGRect(x: dock.isLeading ? 76 : 326 - width, y: dock.isTop ? safe.minY : safe.maxY - 80,
                              width: width, height: 80)
            let frame = SessionChromeLayout.besideStrip(rail, avoiding: card, in: safe, leading: dock.isLeading,
                                                        top: dock.isTop, minimumHeight: 62)
            #expect(safe.contains(frame))
            #expect(!frame.intersects(card))
            #expect(frame.height == (width == 150 ? safe.height : safe.height - 92))
        }
    }
}
