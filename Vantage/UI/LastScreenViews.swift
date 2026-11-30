import SwiftUI

/// A computer's last screen (`LastScreenStore`) in the 16:10 frame most Macs and PCs fill,
/// cropped rather than stretched, or its platform's glyph while there's none. Hidden whenever
/// the scene isn't active, so the app switcher's snapshot never shows a computer's screen even
/// with App Lock off.
struct LastScreenThumbnail<Badges: View>: View {
    let device: SavedDevice
    var cornerRadius: CGFloat
    var glyphSize: CGFloat
    /// Drawn over the frame; told whether a picture is showing (white over a dim) or the glyph.
    @ViewBuilder var badges: (_ showsPicture: Bool) -> Badges
    @Environment(\.scenePhase) private var scenePhase
    private let previews = LastScreenStore.shared

    static var aspectRatio: CGFloat { 16.0 / 10.0 }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let image = picture
        // No picture yet: a quiet frame with the platform's glyph, so the card describes the
        // computer rather than looking unfinished (a tinted frame read as an empty placeholder).
        Rectangle().fill(.fill.tertiary)
            .aspectRatio(Self.aspectRatio, contentMode: .fit)
            .overlay {
                if let image {
                    pictureView(image).transition(.opacity)
                } else {
                    Image(systemName: osSymbol(device.os))
                        .font(.system(size: glyphSize, weight: .medium))
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                }
            }
            .overlay { badges(image != nil) }
            .clipShape(shape)
            .overlay { shape.strokeBorder(.primary.opacity(image == nil ? 0 : 0.08), lineWidth: 0.5) }
            .animation(.easeOut(duration: 0.25), value: image != nil)
            .accessibilityHidden(true)
    }

    /// A screen near the frame's shape fills it; one well off it (a display fitted to an upright
    /// phone) shows whole, over a soft blur of itself, rather than as a sliver.
    @ViewBuilder private func pictureView(_ image: CGImage) -> some View {
        let aspect = CGFloat(image.width) / CGFloat(max(image.height, 1))
        if abs(aspect - Self.aspectRatio) / Self.aspectRatio < 0.2 {
            Image(decorative: image, scale: 1).resizable().scaledToFill()
        } else {
            // Sized by the frame, not by the filling copy, so the whole picture fits inside it.
            Color.clear
                .overlay {
                    // An even wash of the picture's colours: blurred at its own size, a window near
                    // one edge (a white document) left a light band down that side only.
                    Image(decorative: image, scale: 1).resizable().interpolation(.low).scaledToFill()
                        .scaleEffect(2.5)
                        .blur(radius: 36, opaque: true)
                        .overlay(.black.opacity(0.5))
                }
                .overlay { Image(decorative: image, scale: 1).resizable().scaledToFit() }
        }
    }

    private var picture: CGImage? {
        _ = previews.revisions[device.id]
        guard scenePhase == .active, previews.hasPicture(device.id) else { return nil }
        return previews.image(for: device.id)
    }
}

extension LastScreenThumbnail where Badges == EmptyView {
    init(device: SavedDevice, cornerRadius: CGFloat, glyphSize: CGFloat) {
        self.init(device: device, cornerRadius: cornerRadius, glyphSize: glyphSize) { _ in EmptyView() }
    }
}

