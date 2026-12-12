#if os(visionOS)
import OSLog
import SwiftUI
import UIKit
import VantageCore

/// The Mac's picture in a visionOS session window. The session window is a plain window (no
/// system glass): a glass window's large corner radius cut off the Mac's own corners (the Apple
/// menu, the clock), and insetting the picture left a glass border. The picture fills the window
/// with small corners instead, as Mac Virtual Display does; glass shows only while there's no
/// picture.
enum VisionSessionPicture {
    static let cornerRadius: CGFloat = 16
}

/// Shapes the session window like the host's display so the stream fills it edge to edge, then
/// keeps that shape while the user resizes it. While the host is fitting its display to the window
/// (`fitsViewport`), resizing stays freeform so the user can pick any shape. Place it in the
/// session view's background.
struct WindowAspectMatcher: UIViewRepresentable {
    /// The host display's size in points, once the host has said which display it's streaming.
    let displaySize: CGSize?
    /// True while the host is fitting its display to this window (Fit Display / Virtual Display).
    let fitsViewport: Bool

    func makeUIView(context: Context) -> AspectMatchingView {
        AspectMatchingView()
    }

    func updateUIView(_ view: AspectMatchingView, context: Context) {
        view.fitsViewport = fitsViewport
        view.displaySize = displaySize
    }

    final class AspectMatchingView: UIView {
        private static let log = Log(.window)
        private var appliedSize: CGSize?
        private var appliedFreeform = false

        var displaySize: CGSize? {
            didSet { matchWindow() }
        }

        var fitsViewport = false {
            didSet {
                guard fitsViewport != oldValue else { return }
                if !fitsViewport { appliedSize = nil }
                matchWindow()
            }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            matchWindow()
        }

        /// Keeps the window's current width and fits the height to the host, with uniform resizing
        /// so dragging a corner scales the whole window instead of letterboxing the video; or
        /// unlocks freeform resizing while the host fits its display to the window.
        private func matchWindow() {
            guard let window, let scene = window.windowScene, window.bounds.width > 0 else { return }
            if fitsViewport {
                guard !appliedFreeform else { return }
                appliedFreeform = true
                appliedSize = nil
                scene.requestGeometryUpdate(.Vision(resizingRestrictions: .freeform)) { error in
                    Self.log.error("Couldn't unlock freeform resizing: \(error.localizedDescription, privacy: .public)")
                }
                return
            }
            appliedFreeform = false
            guard let displaySize, displaySize.width > 0, displaySize.height > 0, displaySize != appliedSize else { return }
            appliedSize = displaySize
            let width = window.bounds.width
            let size = CGSize(width: width, height: (width * displaySize.height / displaySize.width).rounded())
            scene.requestGeometryUpdate(.Vision(size: size, resizingRestrictions: .uniform)) { error in
                Self.log.error("Couldn't fit the window to the host: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
#endif

#if os(macOS)
import AppKit
import SwiftUI

/// Lets the session's menus and toolbar resize its window (Actual Size, Full Screen).
@MainActor @Observable
final class SessionWindowShape {
    @ObservationIgnored fileprivate weak var matcher: WindowAspectMatcher.AspectMatchingView?
    /// The window is in full screen (View › Enter/Exit Full Screen says which).
    fileprivate(set) var isFullScreen = false

    /// Sizes the window so the Mac's screen shows point for point, or as large as this screen
    /// allows.
    func actualSize() { matcher?.fitWindow(animate: true) }

    func toggleFullScreen() { matcher?.window?.toggleFullScreen(nil) }
}

/// Shapes the Mac client's session window like the host's display, so the picture fills it with
/// no black bars, and keeps that shape while the window is resized. The first time a display is
/// known the window is sized to show it point for point, or as large as the screen allows.
/// While `fitsViewport` is true (Fit Display / Virtual Display), the host fits its display to the
/// window instead, so the window stays free to resize to any shape and isn't reshaped behind the
/// user's back. Full screen is left alone (its toolbar hides until hovered via
/// `.windowToolbarFullScreenVisibility(.onHover)` so the picture fills the display edge to edge).
///
/// `contentAspectRatio` covers the whole content view, which runs under the title bar and
/// toolbar while the picture sits below them, so the ratio is worked out again for the current
/// width on every resize, with the toolbar's height added.
struct WindowAspectMatcher: NSViewRepresentable {
    /// The host display's size in points, once the host has said which display it's streaming.
    let displaySize: CGSize?
    /// True while the host is fitting its display to this window (Fit Display / Virtual Display).
    let fitsViewport: Bool
    let shape: SessionWindowShape
    var isAppWindow = false
    var showsRemoteChrome = false
    var onWindowResize: ((CGSize) -> Void)? = nil

    func makeNSView(context: Context) -> AspectMatchingView {
        let view = AspectMatchingView()
        shape.matcher = view
        view.shape = shape
        view.isAppWindow = isAppWindow
        return view
    }

    func updateNSView(_ view: AspectMatchingView, context: Context) {
        shape.matcher = view
        view.shape = shape
        view.showsRemoteChrome = showsRemoteChrome
        view.onWindowResize = onWindowResize
        view.fitsViewport = fitsViewport
        view.displaySize = displaySize
    }

    static func dismantleNSView(_ view: AspectMatchingView, coordinator: ()) {
        view.stopObserving()
    }

    final class AspectMatchingView: NSView {
        private var hasFitted = false
        private var observers: [NSObjectProtocol] = []
        weak var shape: SessionWindowShape?
        var isAppWindow = false
        var showsRemoteChrome = false {
            didSet {
                guard showsRemoteChrome != oldValue else { return }
                updateWindowButtons()
                // The format can arrive before the first picture. Once the toolbar
                // is gone, remove its old height without resizing the remote app.
                guard showsRemoteChrome else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.showsRemoteChrome, !self.isFullScreen,
                          let window = self.window, !window.inLiveResize else { return }
                    self.resize(toPictureWidth: window.frame.width, animate: false)
                }
            }
        }

        // A captured title bar can also contain tabs and document controls. Keep its
        // geometry intact and let the picture fill the entire window.
        private func updateWindowButtons() {
            guard isAppWindow, let window else { return }
            window.titleVisibility = showsRemoteChrome ? .hidden : .visible
            window.titlebarAppearsTransparent = showsRemoteChrome
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(kind)?.isHidden = showsRemoteChrome
            }
        }

        var onWindowResize: ((CGSize) -> Void)?

        var displaySize: CGSize? {
            didSet {
                guard displaySize != oldValue else { return }
                matchWindow(refit: true)
            }
        }

        var fitsViewport = false {
            didSet {
                guard fitsViewport != oldValue else { return }
                matchWindow(refit: !fitsViewport)
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopObserving()
            guard let window else { return }
            let center = NotificationCenter.default
            // Keep the local controls compact above the app's own title bar and buttons.
            if isAppWindow {
                window.toolbarStyle = .unifiedCompact
                updateWindowButtons()
            }
            // A user dragging the corner changes the real window once the drag settles. Never
            // send back a resize caused by a new stream config, Actual Size or full screen.
            observers.append(center.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isFullScreen, let window = self.window else { return }
                    let size = self.showsRemoteChrome ? window.contentView?.bounds.size : window.contentLayoutRect.size
                    guard let size, size.width > 0, size.height > 0 else { return }
                    self.onWindowResize?(size)
                }
            })
            for name in [NSWindow.didResizeNotification, NSWindow.didExitFullScreenNotification] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.matchWindow(refit: false) }
                })
            }
            for (name, entering) in [(NSWindow.willEnterFullScreenNotification, true), (NSWindow.didExitFullScreenNotification, false)] {
                observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.shape?.isFullScreen = entering
                        self?.updateWindowButtons()
                    }
                })
            }
            shape?.isFullScreen = isFullScreen
            matchWindow(refit: true)
        }

        func stopObserving() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
        }

        private var isFullScreen: Bool { window?.styleMask.contains(.fullScreen) == true }

        /// Height of the title bar and toolbar the picture sits under.
        private func chromeHeight(of window: NSWindow) -> CGFloat {
            guard !showsRemoteChrome, let content = window.contentView else { return 0 }
            return max(0, content.bounds.height - window.contentLayoutRect.height)
        }

        /// Sets the ratio for the current width. `refit`: a new display (or Fit Display turned
        /// off), so fit the window to it the first time, or square its height up to the new shape
        /// after that.
        private func matchWindow(refit: Bool) {
            guard let window, !isFullScreen else { return }
            if onWindowResize != nil {
                window.resizeIncrements = NSSize(width: 1, height: 1)
                if refit && !window.inLiveResize && displaySize != nil { fitWindow(animate: hasFitted) }
                hasFitted = displaySize != nil
                return
            }
            if fitsViewport {
                // `resizeIncrements` clears `contentAspectRatio` in AppKit so the user can drag to
                // any shape and let the host refit to it.
                window.resizeIncrements = NSSize(width: 1, height: 1)
                if displaySize != nil { hasFitted = true }
                return
            }
            guard let displaySize, displaySize.width > 0, displaySize.height > 0 else { return }
            let width = window.contentLayoutRect.width
            guard width > 0 else { return }
            window.contentAspectRatio = NSSize(width: width, height: width * displaySize.height / displaySize.width + chromeHeight(of: window))
            guard refit else { return }
            if !hasFitted {
                hasFitted = true
                fitWindow(animate: false)
            } else {
                resize(toPictureWidth: width, animate: true)
            }
        }

        /// Point for point, or the largest that fits the screen's visible area.
        func fitWindow(animate: Bool) {
            guard let displaySize, displaySize.width > 0, displaySize.height > 0,
                  let window, !isFullScreen, let screen = window.screen ?? NSScreen.main else { return }
            let titleBar = window.frame.height - window.contentRect(forFrameRect: window.frame).height
            let available = screen.visibleFrame
            let aspect = displaySize.width / displaySize.height
            let width = min(displaySize.width, available.width, (available.height - titleBar - chromeHeight(of: window)) * aspect)
            resize(toPictureWidth: width.rounded(.down), animate: animate)
        }

        /// Resizes the window around a picture `width` points wide, keeping its top centre where
        /// it was and the whole window on screen.
        private func resize(toPictureWidth width: CGFloat, animate: Bool) {
            guard let displaySize, let window else { return }
            let height = (width * displaySize.height / displaySize.width).rounded() + chromeHeight(of: window)
            var frame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: height))
            let old = window.frame
            frame.origin = NSPoint(x: old.midX - frame.width / 2, y: old.maxY - frame.height)
            if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
                frame.origin.x = min(max(frame.origin.x, visible.minX), max(visible.minX, visible.maxX - frame.width))
                frame.origin.y = min(max(frame.origin.y, visible.minY), max(visible.minY, visible.maxY - frame.height))
            }
            window.setFrame(frame, display: true, animate: animate)
        }
    }
}
#endif
