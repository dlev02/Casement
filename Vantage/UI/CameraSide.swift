#if os(iOS)
import SwiftUI
import UIKit

/// The side of an iPhone held sideways that its camera is on (the Dynamic Island, or the notch).
/// iOS gives both long sides the camera's inset although only one has the camera, so what sits
/// against the other side (the session panel, the Apps rail) was held about 60 pt in for nothing.
enum CameraSide: Equatable {
    case leading, trailing

    /// What the side away from the camera keeps: clear of the screen's rounded corner.
    static let openSideMargin: CGFloat = 14

    /// The window's orientation says where the camera is: `landscapeRight` has the home
    /// indicator's end of the phone on the right, so the camera on the left, and `landscapeLeft`
    /// the other way round. Nil when the window is upright or the orientation isn't known.
    init?(_ orientation: UIInterfaceOrientation, layoutDirection: LayoutDirection) {
        let cameraOnLeft: Bool
        switch orientation {
        case .landscapeRight: cameraOnLeft = true
        case .landscapeLeft: cameraOnLeft = false
        default: return nil
        }
        self = cameraOnLeft == (layoutDirection == .leftToRight) ? .leading : .trailing
    }

    /// `insets` with the side away from `camera` brought in to `openSideMargin`. Only when both
    /// sides have the same inset, the camera's copied across; uneven insets (an iPhone Duo's side
    /// bar) are real and stay. Nil (no camera side known) keeps them all.
    static func insets(_ insets: EdgeInsets, camera: CameraSide?) -> EdgeInsets {
        guard let camera, insets.leading == insets.trailing, insets.leading > openSideMargin else { return insets }
        var trimmed = insets
        switch camera {
        case .leading: trimmed.trailing = openSideMargin
        case .trailing: trimmed.leading = openSideMargin
        }
        return trimmed
    }

    /// What the picture keeps from the side away from the camera: more than the controls'
    /// `openSideMargin`, since a corner of the picture reaches further into the screen's rounded
    /// corner than a control's rounded glass does.
    static let pictureOpenSideMargin: CGFloat = 24

    /// The picture's margins on an iPhone held sideways, so none of it runs under the camera or
    /// into the screen's rounded corners: the camera's side keeps its inset (the picture stops at
    /// the Dynamic Island) and the open side `pictureOpenSideMargin`, under the same rule as
    /// `insets(_:camera:)` (uneven insets stay, an unknown camera keeps both); at least 10 pt at
    /// the top, and the home indicator's inset at the bottom, between 12 and 21 pt.
    static func pictureInsets(_ insets: EdgeInsets, camera: CameraSide?) -> EdgeInsets {
        var picture = insets
        if let camera, insets.leading == insets.trailing, insets.leading > pictureOpenSideMargin {
            switch camera {
            case .leading: picture.trailing = pictureOpenSideMargin
            case .trailing: picture.leading = pictureOpenSideMargin
            }
        }
        picture.top = max(insets.top, 10)
        picture.bottom = max(min(insets.bottom, 21), 12)
        return picture
    }
}

/// Reports the window's interface orientation now and whenever it changes. A half turn from one
/// side to the other changes neither the size classes nor the safe area, so nothing in SwiftUI
/// would notice the camera moving across; the scene's geometry does.
struct InterfaceOrientationReader: UIViewRepresentable {
    let onChange: (UIInterfaceOrientation) -> Void

    func makeUIView(context: Context) -> ReaderView {
        ReaderView(onChange: onChange)
    }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.onChange = onChange
    }

    final class ReaderView: UIView {
        var onChange: (UIInterfaceOrientation) -> Void
        private var observation: NSKeyValueObservation?

        init(onChange: @escaping (UIInterfaceOrientation) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            observation = window?.windowScene?.observe(\.effectiveGeometry, options: [.initial, .new]) { [weak self] scene, _ in
                let orientation = scene.effectiveGeometry.interfaceOrientation
                // Out of the view update that moved this view into its window.
                Task { @MainActor in self?.onChange(orientation) }
            }
        }
    }
}
#endif
