import SwiftUI

/// A computer's picture in the 16:10 frame most Macs and PCs fill: its cover when one is chosen
/// (`ComputerCover`: a drawn cover or a photo from this device), otherwise its last screen
/// (`LastScreenStore`), cropped rather than stretched, or its platform's glyph while there's
/// neither. Pictures (a last screen or a photo) are hidden whenever the scene isn't active, so the
/// app switcher's snapshot never shows one even with App Lock off.
struct LastScreenThumbnail<Badges: View>: View {
    let device: SavedDevice
    var cornerRadius: CGFloat
    var glyphSize: CGFloat
    /// Shown instead of the saved cover (the cover picker's preview).
    var coverOverride: ComputerCover?
    /// A photo not saved yet, shown for `.customPhoto` (the cover picker's preview).
    var photoOverride: CGImage?
    /// Drawn over the frame; told whether a picture is showing (white over a dim) or the glyph.
    @ViewBuilder var badges: (_ showsPicture: Bool) -> Badges
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    private let previews = LastScreenStore.shared
    private let covers = ComputerCoverStore.shared

    init(device: SavedDevice, cornerRadius: CGFloat, glyphSize: CGFloat, coverOverride: ComputerCover? = nil,
         photoOverride: CGImage? = nil, @ViewBuilder badges: @escaping (_ showsPicture: Bool) -> Badges) {
        self.device = device
        self.cornerRadius = cornerRadius
        self.glyphSize = glyphSize
        self.coverOverride = coverOverride
        self.photoOverride = photoOverride
        self.badges = badges
    }

    static var aspectRatio: CGFloat { 16.0 / 10.0 }

    private enum Shown: Equatable {
        case screen(CGImage)
        case photo(CGImage)
        case artwork(CoverPreset, tinted: Bool)
        case glyph

        var isPicture: Bool { self != .glyph }
        var kind: Int {
            switch self {
            case .screen: 0
            case .photo: 1
            case .artwork: 2
            case .glyph: 3
            }
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let shown = self.shown
        // No picture yet: a quiet frame with the platform's glyph, so the card describes the
        // computer rather than looking unfinished (a tinted frame read as an empty placeholder).
        Rectangle().fill(.fill.tertiary)
            .aspectRatio(Self.aspectRatio, contentMode: .fit)
            .overlay {
                switch shown {
                case .screen(let image):
                    screenView(image).transition(.opacity)
                case .photo(let image):
                    Color.clear
                        .overlay { Image(decorative: image, scale: 1).resizable().scaledToFill() }
                        .transition(.opacity)
                case .artwork(let preset, let tinted):
                    CoverArtwork(preset: preset, tinted: tinted)
                        .overlay {
                            // The platform's glyph on a drawn cover, so it still says what the computer is.
                            glyph.foregroundStyle(CoverArtwork.wantsDarkGlyph(preset, tinted: tinted, scheme: colorScheme)
                                                  ? AnyShapeStyle(.black.opacity(0.45)) : AnyShapeStyle(.white.opacity(0.85)))
                                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                        }
                        .transition(.opacity)
                case .glyph:
                    glyph.foregroundStyle(.secondary).transition(.opacity)
                }
            }
            .overlay { badges(shown.isPicture) }
            .clipShape(shape)
            .overlay { shape.strokeBorder(.primary.opacity(shown.isPicture ? 0.08 : 0), lineWidth: 0.5) }
            .animation(.easeOut(duration: 0.25), value: shown.kind)
            .accessibilityHidden(true)
    }

    private var glyph: some View {
        Image(systemName: osSymbol(device.os))
            .font(.system(size: glyphSize, weight: .medium))
    }

    /// A screen near the frame's shape fills it; one well off it (a display fitted to an upright
    /// phone) shows whole, over a soft blur of itself, rather than as a sliver.
    @ViewBuilder private func screenView(_ image: CGImage) -> some View {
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

    /// The chosen cover, else the last screen, else the glyph.
    private var shown: Shown {
        let cover = coverOverride ?? device.cover ?? .lastScreen
        let active = scenePhase == .active
        switch cover {
        case .preset:
            if let preset = cover.preset { return .artwork(preset, tinted: cover.usesAccentTint) }
        case .customPhoto:
            if let photoOverride { return active ? .photo(photoOverride) : .glyph }
            if covers.hasPhoto(device.id) {
                _ = covers.revisions[device.id]
                guard active, let image = covers.image(for: device.id) else { return .glyph }
                return .photo(image)
            }
        case .lastScreen:
            break
        }
        _ = previews.revisions[device.id]
        guard active, previews.hasPicture(device.id), let image = previews.image(for: device.id) else { return .glyph }
        return .screen(image)
    }
}

extension LastScreenThumbnail where Badges == EmptyView {
    init(device: SavedDevice, cornerRadius: CGFloat, glyphSize: CGFloat, coverOverride: ComputerCover? = nil,
         photoOverride: CGImage? = nil) {
        self.init(device: device, cornerRadius: cornerRadius, glyphSize: glyphSize, coverOverride: coverOverride,
                  photoOverride: photoOverride) { _ in EmptyView() }
    }
}

/// Whether a computer's picture spot shows something besides its glyph: a drawn cover, a photo
/// kept on this device, or its last screen. Once any computer's does, the list makes room for a
/// picture on every card and row.
@MainActor
enum DevicePicture {
    static func isShown(for device: SavedDevice) -> Bool {
        switch device.cover {
        case .preset?:
            if device.cover?.preset != nil { return true }
        case .customPhoto?:
            if ComputerCoverStore.shared.hasPhoto(device.id) { return true }
        case .lastScreen?, nil:
            break
        }
        return LastScreenStore.shared.hasPicture(device.id)
    }
}
