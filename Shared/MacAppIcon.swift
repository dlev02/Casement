import SwiftUI
import WidgetKit

/// A Mac app's icon at the size asked for: a standard tile fills it, rounded like the icons round
/// it; a free-form older icon keeps its own outline. Without artwork, a plain stand-in.
struct MacAppIcon: View {
    let artwork: MacAppIconArtwork?
    let size: CGFloat
    /// Shown by its first letter until the icon arrives, where no name stands beside it.
    var name: String?

    var body: some View {
        Group {
            if let artwork {
                if artwork.isTile {
                    picture(artwork.image).clipShape(shape)
                } else {
                    picture(artwork.image)
                }
            } else {
                shape
                    .fill(Color.accentColor.opacity(0.18))
                    .overlay {
                        Group {
                            if let letter = name?.first {
                                Text(String(letter).uppercased())
                                    .font(.system(size: size * 0.46, weight: .semibold, design: .rounded))
                            } else {
                                Image(systemName: "app.fill")
                                    .font(.system(size: size * 0.48))
                            }
                        }
                        .foregroundStyle(Color.accentColor)
                    }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: size * MacAppIconArtwork.cornerRatio, style: .continuous)
    }

    private func picture(_ image: CGImage) -> some View {
        let picture = Image(decorative: image, scale: 1).resizable().interpolation(.high)
        #if os(iOS)
        // A tinted Home Screen would otherwise flatten the icon to a plain square.
        return picture.widgetAccentedRenderingMode(.fullColor).scaledToFit()
        #else
        return picture.scaledToFit()
        #endif
    }
}
