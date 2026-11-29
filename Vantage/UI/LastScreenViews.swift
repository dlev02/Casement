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
        Color.accentColor.opacity(0.14)
            .aspectRatio(Self.aspectRatio, contentMode: .fit)
            .overlay {
                if let image {
                    pictureView(image).transition(.opacity)
                } else {
                    Image(systemName: osSymbol(device.os))
                        .font(.system(size: glyphSize, weight: .medium))
                        .foregroundStyle(Color.accentColor)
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
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                        .blur(radius: 18, opaque: true)
                        .overlay(.black.opacity(0.28))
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

/// The badges over a card's picture: the platform and when it was last used, white over a soft
/// dim at the top so they read on any screen, light or dark. Over the glyph only the time shows,
/// as it did before pictures.
struct LastScreenCardBadges: View {
    let device: SavedDevice
    let showsPicture: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center) {
                if showsPicture {
                    Image(systemName: osSymbol(device.os))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(.black.opacity(0.32), in: .circle)
                }
                Spacer(minLength: 8)
                if let last = device.lastConnected {
                    Text(lastConnectedText(last))
                        .font(.caption.weight(showsPicture ? .semibold : .regular))
                        .foregroundStyle(showsPicture ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                        .shadow(color: .black.opacity(showsPicture ? 0.35 : 0), radius: 2, y: 1)
                }
            }
            .padding(10)
            .background {
                if showsPicture {
                    LinearGradient(colors: [.black.opacity(0.42), .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                        .padding(.bottom, -18)
                }
            }
            Spacer(minLength: 0)
        }
    }
}
