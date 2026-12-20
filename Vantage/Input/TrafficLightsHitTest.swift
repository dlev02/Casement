import CoreGraphics
import Foundation
import VantageCore

/// Safe-area insets in view points, UIKit-free so layout and tests run on every platform.
nonisolated struct TrafficLightsInsets: Equatable, Sendable {
    var top: CGFloat = 0
    var leading: CGFloat = 0
    var bottom: CGFloat = 0
    var trailing: CGFloat = 0

    static let zero = TrafficLightsInsets()
}

/// Active state for the enlarged Liquid Glass traffic-lights bubble in Direct Touch.
nonisolated struct TrafficLightsBubbleState: Equatable, Sendable {
    var displayID: UInt32
    var revision: UInt64
    var cluster: WindowButtonCluster
    /// Center of the macOS traffic-light cluster in view coordinates.
    var anchorPoint: CGPoint
    /// Top-left of the bubble capsule in view coordinates (clamped inside the viewport safe area).
    var origin: CGPoint
    /// Bubble capsule dimensions in view points.
    var size: CGSize
    /// Hit-target frames for each button in view coordinates (each at least 44×44 pt).
    var buttonFrames: [WindowButtonKind: CGRect]
    /// Button currently under a sliding finger.
    var highlightedButton: WindowButtonKind?
    /// True while the opening finger is still down (allows slide-to-select and release).
    var isTrackingSlide: Bool

    var frame: CGRect { CGRect(origin: origin, size: size) }

    /// Standard macOS ordering for the buttons present in this cluster.
    var orderedButtons: [WindowButton] {
        TrafficLightsLayout.buttonOrder.compactMap { kind in
            cluster.buttons.first { $0.kind == kind }
        }
    }

    func isEnabled(_ kind: WindowButtonKind) -> Bool {
        cluster.buttons.first { $0.kind == kind }?.enabled == true
    }

    func action(for kind: WindowButtonKind) -> WindowButtonAction {
        WindowButtonAction(token: cluster.token, revision: revision, displayID: displayID, button: kind)
    }
}

/// Pure coordinate mapping, occlusion-ordered hit-testing, and viewport clamping for the
/// enlarged Direct Touch traffic-lights bubble.
nonisolated enum TrafficLightsLayout {
    static let buttonOrder: [WindowButtonKind] = [.close, .minimize, .zoom]
    static let buttonDiameter: CGFloat = 44
    static let buttonSpacing: CGFloat = 10
    static let horizontalPadding: CGFloat = 10
    static let verticalPadding: CGFloat = 8
    /// Tight margin around a cluster's normalized traffic-light bounds (~14 pt each side).
    static let hitMarginX: CGFloat = 14
    static let hitMarginY: CGFloat = 14
    /// Minimum clearance from the initial fingertip so the finger never covers the enlarged targets.
    static let fingerOffset: CGFloat = 52
    /// Padding kept between the bubble capsule and the viewport safe-area edge.
    static let viewportPadding: CGFloat = 8

    static func bubbleSize(buttonCount: Int) -> CGSize {
        let count = max(1, buttonCount)
        let width = horizontalPadding * 2
            + CGFloat(count) * buttonDiameter
            + CGFloat(count - 1) * buttonSpacing
        let height = verticalPadding * 2 + buttonDiameter
        return CGSize(width: width, height: height)
    }

    /// Maps a normalized `[0, 1]` button rect relative to the captured display's global bounds
    /// into session view coordinates using `mapping` (handles aspect-fit, letterboxing, top
    /// alignment, and keyboard `panY`).
    static func viewRect(for button: WindowButton, mapping: PointerMapping) -> CGRect {
        guard mapping.displaySize.width > 0, mapping.displaySize.height > 0 else { return .zero }
        let topLeft = CGPoint(x: button.x * mapping.displaySize.width,
                              y: button.y * mapping.displaySize.height)
        let bottomRight = CGPoint(x: (button.x + button.width) * mapping.displaySize.width,
                                  y: (button.y + button.height) * mapping.displaySize.height)
        let viewTL = mapping.viewPoint(forDisplayPoint: topLeft)
        let viewBR = mapping.viewPoint(forDisplayPoint: bottomRight)
        return CGRect(x: min(viewTL.x, viewBR.x),
                      y: min(viewTL.y, viewBR.y),
                      width: abs(viewBR.x - viewTL.x),
                      height: abs(viewBR.y - viewTL.y))
    }

    /// Combined view-space bounding box of all buttons in a cluster.
    static func clusterBounds(for cluster: WindowButtonCluster, mapping: PointerMapping) -> CGRect? {
        var union = CGRect.null
        for button in cluster.buttons {
            let rect = viewRect(for: button, mapping: mapping)
            guard rect.width > 0, rect.height > 0 else { continue }
            union = union.isNull ? rect : union.union(rect)
        }
        return union.isNull ? nil : union
    }

    /// Front-to-back hit test against visible traffic-light clusters in `snapshot`.
    static func hitTest(viewPoint: CGPoint, snapshot: WindowButtonsSnapshot, activeDisplayID: UInt32?,
                        mapping: PointerMapping, marginX: CGFloat = hitMarginX,
                        marginY: CGFloat = hitMarginY) -> (cluster: WindowButtonCluster, bounds: CGRect)? {
        if let activeDisplayID, snapshot.displayID != activeDisplayID { return nil }
        let video = mapping.videoRect
        guard video.width > 0, video.height > 0 else { return nil }
        for cluster in snapshot.windows {
            guard let bounds = clusterBounds(for: cluster, mapping: mapping) else { continue }
            let hitRect = bounds.insetBy(dx: -marginX, dy: -marginY)
            if hitRect.contains(viewPoint) {
                return (cluster, bounds)
            }
        }
        return nil
    }

    /// Computes a clamped bubble origin and each button's ≥ 44×44 pt frame in view coordinates,
    /// offset cleanly away from the initial fingertip so it never obscures the targets.
    static func placeBubble(cluster: WindowButtonCluster, anchor: CGPoint, touchPoint: CGPoint,
                            viewport: CGRect, safeInsets: TrafficLightsInsets = .zero)
        -> (origin: CGPoint, size: CGSize, buttonFrames: [WindowButtonKind: CGRect]) {
        let ordered = buttonOrder.compactMap { kind in cluster.buttons.first { $0.kind == kind } }
        let size = bubbleSize(buttonCount: ordered.count)

        let safeMinX = viewport.minX + safeInsets.leading + viewportPadding
        let safeMaxX = viewport.maxX - safeInsets.trailing - viewportPadding
        let safeMinY = viewport.minY + safeInsets.top + viewportPadding
        let safeMaxY = viewport.maxY - safeInsets.bottom - viewportPadding

        let x: CGFloat
        if safeMaxX - safeMinX <= size.width {
            x = safeMinX + (safeMaxX - safeMinX - size.width) / 2
        } else {
            x = min(max(anchor.x - size.width / 2, safeMinX), safeMaxX - size.width)
        }

        // Prefer below the initial fingertip (traffic lights sit near window tops); flip above if
        // there isn't enough room below, then clamp inside the safe area.
        let preferredBelow = max(anchor.y, touchPoint.y) + fingerOffset
        let preferredAbove = min(anchor.y, touchPoint.y) - fingerOffset - size.height
        let y: CGFloat
        if safeMaxY - safeMinY <= size.height {
            y = safeMinY + (safeMaxY - safeMinY - size.height) / 2
        } else if preferredBelow + size.height <= safeMaxY {
            y = max(preferredBelow, safeMinY)
        } else if preferredAbove >= safeMinY {
            y = min(preferredAbove, safeMaxY - size.height)
        } else {
            y = min(max(preferredBelow, safeMinY), safeMaxY - size.height)
        }

        let origin = CGPoint(x: x, y: y)
        var frames: [WindowButtonKind: CGRect] = [:]
        var cursorX = origin.x + horizontalPadding
        let buttonY = origin.y + verticalPadding
        for button in ordered {
            frames[button.kind] = CGRect(x: cursorX, y: buttonY, width: buttonDiameter, height: buttonDiameter)
            cursorX += buttonDiameter + buttonSpacing
        }
        return (origin, size, frames)
    }

    static func button(at viewPoint: CGPoint, in state: TrafficLightsBubbleState) -> WindowButtonKind? {
        for kind in buttonOrder {
            guard let frame = state.buttonFrames[kind], frame.contains(viewPoint), state.isEnabled(kind) else { continue }
            return kind
        }
        return nil
    }
}

/// Pure state machine for the Direct Touch enlarged traffic-lights bubble:
/// - Stationary tap on a cluster opens the bubble (`leftOpen`) for an easy second tap.
/// - Sliding deliberately onto an enlarged target and releasing performs that action and dismisses.
/// - Releasing after sliding outside all enabled targets dismisses cleanly.
/// - Tapping outside an open bubble dismisses it (or opens another cluster if tapped on one).
nonisolated struct TrafficLightsInteraction {
    enum Decision: Equatable, Sendable {
        case none
        case opened(TrafficLightsBubbleState)
        case updated(TrafficLightsBubbleState, highlightedChanged: Bool)
        case perform(WindowButtonAction)
        case leftOpen(TrafficLightsBubbleState)
        case dismissed
    }

    /// Distance a finger must travel from its landing point to count as a deliberate slide.
    static let slideThreshold: CGFloat = 12

    private(set) var state: TrafficLightsBubbleState?
    private var initialTouchPoint: CGPoint?
    private(set) var hasSlidDeliberately = false

    mutating func sync(externalState: TrafficLightsBubbleState?) {
        if externalState == nil {
            state = nil
            initialTouchPoint = nil
            hasSlidDeliberately = false
        } else if state?.isTrackingSlide != true {
            state = externalState
        }
    }

    /// Evaluates a single-finger touch down at `point`. Returns `.none` when the view should handle
    /// the touch normally.
    mutating func begin(at point: CGPoint, snapshot: WindowButtonsSnapshot?, activeDisplayID: UInt32?,
                        mapping: PointerMapping, viewport: CGRect, safeInsets: TrafficLightsInsets) -> Decision {
        if let current = state, !current.isTrackingSlide {
            if let hitKind = TrafficLightsLayout.button(at: point, in: current) {
                let action = current.action(for: hitKind)
                reset()
                return .perform(action)
            }
            if current.frame.contains(point) {
                // Inside capsule padding or on a disabled button: consume without dismissing.
                return .updated(current, highlightedChanged: false)
            }
            if let snapshot,
               let hit = TrafficLightsLayout.hitTest(viewPoint: point, snapshot: snapshot,
                                                     activeDisplayID: activeDisplayID, mapping: mapping) {
                return open(cluster: hit.cluster, bounds: hit.bounds, snapshot: snapshot,
                            touchPoint: point, viewport: viewport, safeInsets: safeInsets)
            }
            reset()
            return .dismissed
        }

        guard let snapshot,
              let hit = TrafficLightsLayout.hitTest(viewPoint: point, snapshot: snapshot,
                                                    activeDisplayID: activeDisplayID, mapping: mapping) else {
            return .none
        }
        return open(cluster: hit.cluster, bounds: hit.bounds, snapshot: snapshot,
                    touchPoint: point, viewport: viewport, safeInsets: safeInsets)
    }

    mutating func move(to point: CGPoint) -> Decision {
        guard var current = state, current.isTrackingSlide else { return .none }
        if let initial = initialTouchPoint, hypot(point.x - initial.x, point.y - initial.y) >= Self.slideThreshold {
            hasSlidDeliberately = true
        }
        let nextHighlight = hasSlidDeliberately ? TrafficLightsLayout.button(at: point, in: current) : nil
        let changed = nextHighlight != current.highlightedButton
        current.highlightedButton = nextHighlight
        state = current
        return .updated(current, highlightedChanged: changed)
    }

    mutating func end(at point: CGPoint) -> Decision {
        guard var current = state, current.isTrackingSlide else { return .none }
        if let initial = initialTouchPoint, hypot(point.x - initial.x, point.y - initial.y) >= Self.slideThreshold {
            hasSlidDeliberately = true
        }
        if hasSlidDeliberately {
            if let hitKind = TrafficLightsLayout.button(at: point, in: current) {
                let action = current.action(for: hitKind)
                reset()
                return .perform(action)
            }
            reset()
            return .dismissed
        }
        current.isTrackingSlide = false
        current.highlightedButton = nil
        state = current
        initialTouchPoint = nil
        return .leftOpen(current)
    }

    mutating func cancel() -> Decision {
        guard state != nil else { return .none }
        reset()
        return .dismissed
    }

    mutating func reset() {
        state = nil
        initialTouchPoint = nil
        hasSlidDeliberately = false
    }

    private mutating func open(cluster: WindowButtonCluster, bounds: CGRect, snapshot: WindowButtonsSnapshot,
                               touchPoint: CGPoint, viewport: CGRect, safeInsets: TrafficLightsInsets) -> Decision {
        let anchor = CGPoint(x: bounds.midX, y: bounds.midY)
        let placed = TrafficLightsLayout.placeBubble(cluster: cluster, anchor: anchor, touchPoint: touchPoint,
                                                     viewport: viewport, safeInsets: safeInsets)
        let bubble = TrafficLightsBubbleState(
            displayID: snapshot.displayID,
            revision: snapshot.revision,
            cluster: cluster,
            anchorPoint: anchor,
            origin: placed.origin,
            size: placed.size,
            buttonFrames: placed.buttonFrames,
            highlightedButton: nil,
            isTrackingSlide: true
        )
        state = bubble
        initialTouchPoint = touchPoint
        hasSlidDeliberately = false
        return .opened(bubble)
    }
}
