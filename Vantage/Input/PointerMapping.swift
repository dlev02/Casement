import CoreGraphics
import VantageCore

/// Where a point in the session view lands on the Mac, for everything that points absolutely: a
/// mouse or trackpad pointer, the Pencil, and fingers in Direct Touch.
///
/// The Mac's picture is aspect-fit in the view, so it may be letterboxed. Anything past the
/// picture's edge lands on the Mac's edge, and so does anything within `edgeSnap` of it: the
/// iPad's pointer stops a point short of the screen's edge, and macOS only reveals a hidden Dock
/// or menu bar, or fires a hot corner, on the outermost row or column. Without the snap the
/// scaled position stopped a row or two short.
nonisolated struct PointerMapping: Equatable, Sendable {
    /// The Mac display, in points.
    var displaySize: CGSize
    /// The session view the picture is fitted into, in points.
    var viewSize: CGSize
    /// The part of the view the picture is fitted into (`PictureLayout.area`); nil is all of it.
    var area: CGRect?
    /// The picture sits at the top of `area` rather than in its middle (an iPhone held upright).
    var alignsTop = false
    /// How far the picture is moved up to keep the pointer in view above the keyboard (≤ 0).
    var panY: CGFloat = 0

    init(displaySize: CGSize, viewSize: CGSize, area: CGRect? = nil, alignsTop: Bool = false, panY: CGFloat = 0) {
        self.displaySize = displaySize
        self.viewSize = viewSize
        self.area = area
        self.alignsTop = alignsTop
        self.panY = panY
    }

    /// View points from the picture's edge within which a position counts as on the edge.
    static let edgeSnap: CGFloat = 2
    /// Along an edge, view points from a corner within which a position counts as in the corner.
    /// A hot corner is a single point, and iPadOS takes the pointer when it's pushed along the
    /// top or bottom edge, so a slide along the edge often stops just short of the corner.
    static let cornerSnap: CGFloat = 16

    /// How far outside the picture a finger may land and still touch it: about a fingertip, so the
    /// screen's very edge stays easy to hit beside thin letterbox bars.
    static let touchMargin: CGFloat = 22

    /// Whether a finger (or the Pencil) that lands at `viewPoint` touches the computer, for
    /// everything that points where it lands (Direct Touch). A touch that begins in the empty
    /// area around the picture does nothing: on an iPhone held upright that area can be a third
    /// of the screen, and a stray touch there clicked the computer's bottom edge, where the Dock
    /// is. A drag that began on the picture still follows the finger past its edge
    /// (`displayPoint`). A mouse, a trackpad pointer and Trackpad mode use the whole view.
    func takesTouch(at viewPoint: CGPoint) -> Bool {
        let rect = videoRect
        guard rect.width > 0, rect.height > 0 else { return false }
        return rect.insetBy(dx: -Self.touchMargin, dy: -Self.touchMargin).contains(viewPoint)
    }

    /// Where the picture is drawn in the view.
    var videoRect: CGRect {
        guard let area, area.width > 0, area.height > 0 else {
            return Geometry.aspectFit(displaySize, in: viewSize).offsetBy(dx: 0, dy: panY)
        }
        var rect = Geometry.aspectFit(displaySize, in: area.size)
        rect.origin.x += area.minX
        rect.origin.y = (alignsTop ? area.minY : area.minY + rect.minY) + panY
        return rect
    }

    /// The Mac display point for `viewPoint`, or nil before the view has a size.
    func displayPoint(forViewPoint viewPoint: CGPoint) -> CGPoint? {
        let rect = videoRect
        guard rect.width > 0, rect.height > 0, displaySize.width > 0, displaySize.height > 0 else { return nil }
        let dx = viewPoint.x - rect.minX, dy = viewPoint.y - rect.minY
        let onSide = dx <= Self.edgeSnap || dx >= rect.width - Self.edgeSnap
        let onTopOrBottom = dy <= Self.edgeSnap || dy >= rect.height - Self.edgeSnap
        return CGPoint(x: Self.map(dx, across: rect.width, onto: displaySize.width,
                                   snap: onTopOrBottom ? Self.cornerSnap : Self.edgeSnap),
                       y: Self.map(dy, across: rect.height, onto: displaySize.height,
                                   snap: onSide ? Self.cornerSnap : Self.edgeSnap))
    }

    /// View points per display point: how much the picture is scaled to fit the view.
    var pictureScale: CGFloat {
        guard displaySize.width > 0 else { return 1 }
        return videoRect.width / displaySize.width
    }

    /// Where a display point is drawn in the view (the inverse of `displayPoint`, without the
    /// edge snapping), for the pointer this device draws itself.
    func viewPoint(forDisplayPoint point: CGPoint) -> CGPoint {
        let rect = videoRect, scale = pictureScale
        return CGPoint(x: rect.minX + point.x * scale, y: rect.minY + point.y * scale)
    }

    /// One axis: `offset` into a picture `length` view points long, onto a display `extent`
    /// points long whose last row or column starts at `extent - 1`.
    private static func map(_ offset: CGFloat, across length: CGFloat, onto extent: CGFloat, snap: CGFloat) -> CGFloat {
        let last = max(0, extent - 1)
        if offset <= snap { return 0 }
        if offset >= length - snap { return last }
        return min(max(offset / length * extent, 0), last)
    }
}

/// Where the session's picture goes in its view, decided by the layout: the area it's fitted into
/// (an upright iPhone keeps it under the camera, clear of the controls below), and what stays in
/// sight while the keyboard is up (`visible`). When the picture is taller than that, it slides up
/// just enough to keep the pointer in view (`PicturePan`); the host is never asked to refit.
nonisolated struct PictureLayout: Equatable, Sendable {
    var area: CGRect?
    var alignsTop = false
    /// The part of the view the keyboard and the controls leave uncovered; nil while nothing covers it.
    var visible: CGRect?
}

/// Keeps the pointer in sight when the keyboard covers part of the picture: the picture moves up
/// only as far as it must, never past its own bottom edge, and comes back down once there's room.
nonisolated enum PicturePan {
    /// The pan for a picture drawn at `picture` (unpanned) with the pointer at `pointerY` (view
    /// points, unpanned), given what's `visible` and the pan now (so small moves don't jiggle it).
    static func offset(picture: CGRect, pointerY: CGFloat, visible: CGRect?, current: CGFloat) -> CGFloat {
        guard let visible, picture.height > 0, picture.maxY > visible.maxY + 0.5 else { return 0 }
        let lowest = min(0, visible.maxY - picture.maxY)
        let margin = min(64, visible.height / 3)
        var pan = min(0, max(lowest, current))
        let y = pointerY + pan
        if y > visible.maxY - margin { pan = visible.maxY - margin - pointerY }
        if y < visible.minY + margin { pan = visible.minY + margin - pointerY }
        return min(0, max(lowest, pan))
    }

    /// Whether the picture is taller than what's `visible`, so some of it is always out of sight
    /// and the minimap can move it (`ViewportMinimap`). A shorter picture that's only partly
    /// covered slides up whole with the pointer instead.
    static func isPannable(picture: CGRect, visible: CGRect?) -> Bool {
        guard let visible, picture.height > 0 else { return false }
        return picture.height > visible.height + 0.5 && picture.maxY > visible.maxY + 0.5
    }

    /// How far the picture can move: from its own place (0) up to its bottom edge meeting the
    /// bottom of what's visible.
    static func panRange(picture: CGRect, visible: CGRect) -> ClosedRange<CGFloat> {
        min(0, visible.maxY - picture.maxY)...0
    }

    /// The part of the picture in sight with it moved by `panY`, from 0 (its top) to 1 (its bottom).
    static func visibleFractionRange(picture: CGRect, visible: CGRect, panY: CGFloat) -> ClosedRange<CGFloat> {
        guard picture.height > 0 else { return 0...1 }
        let top = picture.minY + panY
        let shownTop = ((max(visible.minY, top) - top) / picture.height).clamped(0, 1)
        let shownBottom = ((min(visible.maxY, top + picture.height) - top) / picture.height).clamped(shownTop, 1)
        return shownTop...shownBottom
    }

    /// The pan that puts `fraction` of the picture's height (0 its top, 1 its bottom) in the
    /// middle of what's visible, kept within `panRange` so no empty space opens past either edge.
    static func panY(forCenterFraction fraction: CGFloat, picture: CGRect, visible: CGRect) -> CGFloat {
        let range = panRange(picture: picture, visible: visible)
        let pan = visible.midY - picture.minY - fraction.clamped(0, 1) * picture.height
        return pan.clamped(range.lowerBound, range.upperBound)
    }

    /// The pan with the person's own choice from the minimap (`manual`) taken into account: it
    /// holds while the pointer is in sight, through layouts and moves alike, and a pointer move
    /// that leaves the pointer out of sight goes back to following it from where the picture is.
    /// Returns the pan and the manual pan to keep (nil once following again, and whenever the
    /// keyboard is down or the whole picture fits).
    static func resolve(picture: CGRect, pointerY: CGFloat, visible: CGRect?, current: CGFloat,
                        manual: CGFloat?, pointerMoved: Bool) -> (pan: CGFloat, manual: CGFloat?) {
        guard let visible, let manual, isPannable(picture: picture, visible: visible) else {
            return (offset(picture: picture, pointerY: pointerY, visible: visible, current: current), nil)
        }
        let range = panRange(picture: picture, visible: visible)
        let held = manual.clamped(range.lowerBound, range.upperBound)
        let pointerInSight = (visible.minY...visible.maxY).contains(pointerY + held)
        if !pointerMoved || pointerInSight { return (held, held) }
        return (offset(picture: picture, pointerY: pointerY, visible: visible, current: held), nil)
    }
}
