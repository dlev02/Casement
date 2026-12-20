import CoreGraphics
import Testing
import VantageCore
@testable import VantageClientLogic

@Suite struct TrafficLightsHitTestTests {
    private let sampleButtons = [
        WindowButton(kind: .close, x: 0.02, y: 0.03, width: 0.01, height: 0.015, enabled: true),
        WindowButton(kind: .minimize, x: 0.035, y: 0.03, width: 0.01, height: 0.015, enabled: true),
        WindowButton(kind: .zoom, x: 0.05, y: 0.03, width: 0.01, height: 0.015, enabled: false, isFullScreen: false),
    ]

    @Test func mapsNormalizedButtonsThroughLetterboxAndPan() {
        // 1600×1000 display inside 1000×800 view → letterboxed vertically (video height 625, minY 87.5)
        let unpanned = PointerMapping(displaySize: CGSize(width: 1600, height: 1000),
                                      viewSize: CGSize(width: 1000, height: 800))
        let panned = PointerMapping(displaySize: CGSize(width: 1600, height: 1000),
                                    viewSize: CGSize(width: 1000, height: 800),
                                    panY: -40)
        let button = sampleButtons[0]
        let rect = TrafficLightsLayout.viewRect(for: button, mapping: unpanned)
        let pannedRect = TrafficLightsLayout.viewRect(for: button, mapping: panned)

        #expect(abs(rect.minX - 20) < 0.01)
        #expect(abs(rect.minY - (87.5 + 0.03 * 625)) < 0.01)
        #expect(abs(rect.width - 10) < 0.01)
        #expect(abs(rect.height - (0.015 * 625)) < 0.01)
        #expect(abs((rect.minY - pannedRect.minY) - 40) < 0.01)
    }

    @Test func hitTestsFrontToBackWithinMarginAndMatchesDisplayID() {
        let mapping = PointerMapping(displaySize: CGSize(width: 1000, height: 1000),
                                     viewSize: CGSize(width: 1000, height: 1000))
        let front = WindowButtonCluster(token: "front", buttons: [
            WindowButton(kind: .close, x: 0.1, y: 0.1, width: 0.012, height: 0.012, enabled: true),
        ])
        let back = WindowButtonCluster(token: "back", buttons: [
            WindowButton(kind: .close, x: 0.105, y: 0.105, width: 0.012, height: 0.012, enabled: true),
        ])
        let snapshot = WindowButtonsSnapshot(displayID: 7, revision: 2, windows: [front, back])

        // Within 14 pt margin of front cluster picks front first.
        let hit = TrafficLightsLayout.hitTest(viewPoint: CGPoint(x: 92, y: 106), snapshot: snapshot,
                                              activeDisplayID: 7, mapping: mapping)
        #expect(hit?.cluster.token == "front")

        // Mismatched displayID returns nil.
        let wrongDisplay = TrafficLightsLayout.hitTest(viewPoint: CGPoint(x: 105, y: 105), snapshot: snapshot,
                                                       activeDisplayID: 8, mapping: mapping)
        #expect(wrongDisplay == nil)

        // Outside margin returns nil.
        let miss = TrafficLightsLayout.hitTest(viewPoint: CGPoint(x: 140, y: 105), snapshot: snapshot,
                                               activeDisplayID: 7, mapping: mapping)
        #expect(miss == nil)
    }

    @Test func clampsBubbleInsideViewportSafeAreaAndOffsetsAwayFromFinger() {
        let cluster = WindowButtonCluster(token: "c1", buttons: sampleButtons)
        let viewport = CGRect(x: 0, y: 0, width: 390, height: 844)
        let insets = TrafficLightsInsets(top: 59, leading: 10, bottom: 34, trailing: 10)

        // Near top-left corner: should offset below fingertip and clamp leading edge inside safe area.
        let topLeft = TrafficLightsLayout.placeBubble(cluster: cluster, anchor: CGPoint(x: 24, y: 70),
                                                      touchPoint: CGPoint(x: 24, y: 70),
                                                      viewport: viewport, safeInsets: insets)
        #expect(topLeft.origin.x >= viewport.minX + insets.leading + TrafficLightsLayout.viewportPadding)
        #expect(topLeft.origin.y >= 70 + TrafficLightsLayout.fingerOffset)
        #expect(topLeft.buttonFrames.values.allSatisfy { $0.width >= 44 && $0.height >= 44 })

        // Near bottom-right corner: should flip above fingertip and clamp trailing edge inside safe area.
        let bottomRight = TrafficLightsLayout.placeBubble(cluster: cluster, anchor: CGPoint(x: 375, y: 790),
                                                          touchPoint: CGPoint(x: 375, y: 790),
                                                          viewport: viewport, safeInsets: insets)
        #expect(bottomRight.origin.x + bottomRight.size.width <= viewport.maxX - insets.trailing - TrafficLightsLayout.viewportPadding)
        #expect(bottomRight.origin.y + bottomRight.size.height <= 790 - TrafficLightsLayout.fingerOffset + 0.01)
    }

    @Test func tapOpensSlideSelectsAndOutsideDismisses() {
        let mapping = PointerMapping(displaySize: CGSize(width: 1000, height: 800),
                                     viewSize: CGSize(width: 1000, height: 800))
        let viewport = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let cluster = WindowButtonCluster(token: "win1", buttons: sampleButtons)
        let snapshot = WindowButtonsSnapshot(displayID: 3, revision: 9, windows: [cluster])
        var machine = TrafficLightsInteraction()

        // 1. Stationary tap opens and leaves bubble open for second tap.
        let start = CGPoint(x: 35, y: 30)
        guard case .opened(let opened) = machine.begin(at: start, snapshot: snapshot, activeDisplayID: 3,
                                                        mapping: mapping, viewport: viewport, safeInsets: .zero) else {
            Issue.record("expected opened")
            return
        }
        guard case .leftOpen(let leftOpen) = machine.end(at: CGPoint(x: 37, y: 31)) else {
            Issue.record("expected leftOpen")
            return
        }
        #expect(!leftOpen.isTrackingSlide)
        #expect(opened.cluster.token == "win1")

        // 2. Tapping outside dismisses cleanly.
        guard case .dismissed = machine.begin(at: CGPoint(x: 600, y: 600), snapshot: snapshot, activeDisplayID: 3,
                                              mapping: mapping, viewport: viewport, safeInsets: .zero) else {
            Issue.record("expected dismissed")
            return
        }

        // 3. Slide onto enabled Minimize button and release fires action once.
        guard case .opened(let slideBubble) = machine.begin(at: start, snapshot: snapshot, activeDisplayID: 3,
                                                             mapping: mapping, viewport: viewport, safeInsets: .zero),
              let minimizeFrame = slideBubble.buttonFrames[.minimize],
              let zoomFrame = slideBubble.buttonFrames[.zoom] else {
            Issue.record("expected opened slide bubble with button frames")
            return
        }
        let minimizeCenter = CGPoint(x: minimizeFrame.midX, y: minimizeFrame.midY)
        guard case .updated(let highlighted, let changed) = machine.move(to: minimizeCenter) else {
            Issue.record("expected updated")
            return
        }
        #expect(changed)
        #expect(highlighted.highlightedButton == .minimize)

        guard case .perform(let action) = machine.end(at: minimizeCenter) else {
            Issue.record("expected perform")
            return
        }
        #expect(action == WindowButtonAction(token: "win1", revision: 9, displayID: 3, button: .minimize))
        #expect(machine.state == nil)

        // 4. Sliding onto disabled Zoom button highlights nothing and dismisses on release.
        guard case .opened = machine.begin(at: start, snapshot: snapshot, activeDisplayID: 3,
                                           mapping: mapping, viewport: viewport, safeInsets: .zero) else {
            Issue.record("expected opened")
            return
        }
        let zoomCenter = CGPoint(x: zoomFrame.midX, y: zoomFrame.midY)
        guard case .updated(let disabledMove, _) = machine.move(to: zoomCenter) else {
            Issue.record("expected updated")
            return
        }
        #expect(disabledMove.highlightedButton == nil)
        guard case .dismissed = machine.end(at: zoomCenter) else {
            Issue.record("expected dismissed on disabled release")
            return
        }
    }
}
