import CoreGraphics
import Observation

/// What the viewport minimap (`ViewportMinimap`) draws: which part of the picture is in sight
/// while the keyboard covers some of a picture too tall to fit above it. `InputController` sets
/// it as the picture is placed, only when it changes, so nothing here moves per frame and a
/// hidden minimap costs nothing.
@Observable
final class ViewportPanState {
    /// The part of the picture in sight, from 0 (its top) to 1 (its bottom); nil while the whole
    /// picture fits in what's visible, or nothing covers it.
    private(set) var visibleRange: ClosedRange<CGFloat>?
    /// The picture's width over its height.
    private(set) var aspectRatio: CGFloat = 16.0 / 10.0

    func update(visibleRange: ClosedRange<CGFloat>?, aspectRatio: CGFloat) {
        if !Self.isSame(visibleRange, self.visibleRange) { self.visibleRange = visibleRange }
        if aspectRatio > 0, abs(aspectRatio - self.aspectRatio) > 0.001 { self.aspectRatio = aspectRatio }
    }

    /// Within a thousandth: the minimap is a few dozen points tall, so less can't be seen.
    private static func isSame(_ a: ClosedRange<CGFloat>?, _ b: ClosedRange<CGFloat>?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case let (a?, b?): abs(a.lowerBound - b.lowerBound) < 0.001 && abs(a.upperBound - b.upperBound) < 0.001
        default: false
        }
    }
}
