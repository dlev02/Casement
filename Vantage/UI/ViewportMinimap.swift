#if os(iOS)
import SwiftUI

/// A small picture of the whole screen while the keyboard covers part of a picture too tall to
/// fit above it, with the part in sight outlined. Touch or drag anywhere on it to move the
/// picture up and down without putting the keyboard away (`InputController.scrubPicture`); the
/// picture follows the finger exactly. The thumbnail comes from the picture on screen
/// (`VideoStreamController.captureDisplayedThumbnail`), every 0.75 s while the minimap is shown
/// and never otherwise. Scrubbing is like scrolling, so it plays no haptics.
///
/// In the key row above an iPhone's keyboard (`AppKeysRow`), and floating on glass above an
/// iPad's (`RemoteSessionScreen`). The caller shows it only while
/// `InputController.viewport.visibleRange` isn't nil.
struct ViewportMinimap: View {
    let model: ScreenSessionModel
    /// The widest and tallest it may be; the computer's screen shape decides which one it meets.
    var maxWidth: CGFloat = 60
    var maxHeight: CGFloat = 40

    @Environment(\.displayScale) private var displayScale
    @State private var thumbnail: CGImage?
    /// How far from the outline's middle the drag took hold, so grabbing the outline doesn't make
    /// it jump; a touch outside it centres it on the finger. Nil between drags.
    @State private var grab: CGFloat?

    private var viewport: ViewportPanState { model.input.viewport }
    private static let refresh = Duration.milliseconds(750)
    private static let cornerRadius: CGFloat = 5

    var body: some View {
        let size = Self.size(aspectRatio: viewport.aspectRatio, maxWidth: maxWidth, maxHeight: maxHeight)
        let range = viewport.visibleRange ?? 0...1
        ZStack {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1)
                    .resizable()
                    .interpolation(.medium)
            } else {
                // Before the first thumbnail: a dark surface the shape of the computer's screen.
                Color(white: 0.16)
            }
            // White and black over the computer's own picture, as the pan indicator before it:
            // the outline has to read on any screen, light or dark.
            Canvas { context, canvas in
                let top = canvas.height * range.lowerBound
                let bottom = canvas.height * range.upperBound
                let dim = GraphicsContext.Shading.color(.black.opacity(0.45))
                context.fill(Path(CGRect(x: 0, y: 0, width: canvas.width, height: top)), with: dim)
                context.fill(Path(CGRect(x: 0, y: bottom, width: canvas.width, height: canvas.height - bottom)), with: dim)
                let window = CGRect(x: 0, y: top, width: canvas.width, height: max(4, bottom - top)).insetBy(dx: 0.75, dy: 0.75)
                context.stroke(Path(roundedRect: window, cornerRadius: 3), with: .color(.white), lineWidth: 1.5)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(.rect(cornerRadius: Self.cornerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius).strokeBorder(.white.opacity(0.25), lineWidth: 0.5)
        }
        .contentShape(.rect)
        .gesture(scrub(height: size.height))
        .task(id: size) { await keepThumbnailFresh(longSide: max(size.width, size.height) * displayScale) }
        .accessibilityElement()
        .accessibilityLabel("Screen position")
        .accessibilityValue(Self.spokenPosition(range))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: model.input.stepPicture(down: true)
            case .decrement: model.input.stepPicture(down: false)
            @unknown default: break
            }
        }
        .accessibilityIdentifier("session.viewportMinimap")
    }

    /// Touching or dragging anywhere moves the picture; the outline's middle goes under the
    /// finger, or keeps its distance from it when the drag began on the outline.
    private func scrub(height: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard height > 0 else { return }
                if grab == nil {
                    let start = value.startLocation.y / height
                    let range = viewport.visibleRange ?? 0...1
                    grab = range.contains(start) ? start - (range.lowerBound + range.upperBound) / 2 : 0
                }
                model.input.scrubPicture(toCenterFraction: value.location.y / height - (grab ?? 0))
            }
            .onEnded { _ in grab = nil }
    }

    /// The thumbnail, refreshed for as long as the minimap is on screen (the task ends with it).
    private func keepThumbnailFresh(longSide: CGFloat) async {
        while !Task.isCancelled {
            if let image = await capture(longSide: longSide) { thumbnail = image }
            try? await Task.sleep(for: Self.refresh)
        }
    }

    private func capture(longSide: CGFloat) async -> CGImage? {
        await withCheckedContinuation { continuation in
            model.video.captureDisplayedThumbnail(longSide: longSide) { image in
                nonisolated(unsafe) let image = image
                continuation.resume(returning: image)
            }
        }
    }

    /// The computer's screen shape within `maxWidth` × `maxHeight`.
    static func size(aspectRatio: CGFloat, maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        let aspect = aspectRatio > 0 ? aspectRatio : 16.0 / 10.0
        let height = min(maxHeight, maxWidth / aspect)
        return CGSize(width: (height * aspect).rounded(), height: height.rounded())
    }

    /// "Top", "Bottom", or how far down the picture is moved.
    private static func spokenPosition(_ range: ClosedRange<CGFloat>) -> String {
        let travel = 1 - (range.upperBound - range.lowerBound)
        if range.lowerBound < 0.005 { return String(localized: "Top") }
        if range.upperBound > 0.995 || travel <= 0 { return String(localized: "Bottom") }
        return Double(range.lowerBound / travel).formatted(.percent.precision(.fractionLength(0)))
    }
}
#endif
