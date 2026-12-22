#if os(iOS)
import AVFoundation
import Observation
import os
import SwiftUI
import UIKit
import VantageCore

/// A display connected to this iPhone or iPad by cable or AirPlay, and what Casement shows on it.
///
/// iOS hands an app such a display as a scene of its own with the non-interactive external display
/// role, but only if the app takes it (`ClientAppDelegate`); otherwise it mirrors. An iPad that
/// extends its desktop to the display (Stage Manager) gets no such scene: there the session is an
/// ordinary window someone can drag onto the display, sized like any window.
///
/// While a screen session runs and Settings → External Display → Show the Computer on a Connected
/// Display is on (`vantage.externalDisplay`), the session moves its picture here
/// (`RemoteSessionLayout`): the computer is asked to fit this display's own size and shape, and
/// the device's screen becomes the trackpad and keyboard. The picture is the session's one
/// `AVSampleBufferDisplayLayer`, moved between layers rather than copied, so the stream never
/// restarts; the refit's first frame is what shows.
@MainActor
@Observable
final class ExternalDisplay {
    static let shared = ExternalDisplay()

    /// The display's size in points and its scale, while one is connected.
    struct Screen: Equatable {
        var size: CGSize
        var scale: CGFloat
    }

    private(set) var screen: Screen?
    /// App Lock is up (or the app is away inside its delay): the display shows the lock glyph, never
    /// the computer.
    var isCovered = false {
        didSet { if isCovered != oldValue { controller?.update() } }
    }
    /// The session showing its picture here, if any.
    @ObservationIgnored private(set) var picture: ExternalPicture?

    static let enabledKey = "vantage.externalDisplay"
    /// Settings → External Display → Show the Computer on a Connected Display (on by default).
    static var isEnabledInSettings: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    /// What this device shows meanwhile (`TabletopDeckMode`).
    static let deckKey = "vantage.externalDisplayDeck"
    static let log = Log("display")

    @ObservationIgnored fileprivate weak var controller: ExternalPictureController?

    fileprivate func connect(_ controller: ExternalPictureController, screen: Screen) {
        self.controller = controller
        self.screen = screen
        Self.log.notice("External display connected: \(Int(screen.size.width), privacy: .public)×\(Int(screen.size.height), privacy: .public) pt @\(screen.scale, privacy: .public)x")
        controller.update()
        NotificationCenter.default.post(name: DisplayFrameRate.externalDisplayDidChangeNotification, object: nil)
    }

    fileprivate func resize(_ screen: Screen) {
        guard screen != self.screen else { return }
        self.screen = screen
        Self.log.notice("External display resized: \(Int(screen.size.width), privacy: .public)×\(Int(screen.size.height), privacy: .public) pt")
    }

    fileprivate func disconnect(_ controller: ExternalPictureController) {
        guard self.controller === controller else { return }
        self.controller = nil
        screen = nil
        Self.log.notice("External display disconnected")
        NotificationCenter.default.post(name: DisplayFrameRate.externalDisplayDidChangeNotification, object: nil)
    }

    /// A session puts its picture on the display, or takes it back (nil). Taking it back is
    /// ignored unless it's still that session's.
    func show(_ picture: ExternalPicture?, from owner: ObjectIdentifier) {
        if picture == nil, self.picture?.owner != owner { return }
        self.picture = picture
        controller?.update()
    }

    /// The picture's black cover lifts once its first fitted frame is in.
    func pictureReady(_ ready: Bool, from owner: ObjectIdentifier) {
        guard var picture, picture.owner == owner, picture.isReady != ready else { return }
        picture.isReady = ready
        self.picture = picture
        controller?.update()
    }
}

/// What a session lends the external display: its video controller (whose display layer moves here
/// and whose frame timestamps drive `StreamRefreshHint`), and the input controller whose pointer
/// the display draws for a PC (`LocalCursor`).
struct ExternalPicture {
    let owner: ObjectIdentifier
    let video: VideoStreamController
    let input: InputController
    var isReady: Bool

    var layer: AVSampleBufferDisplayLayer { video.displayLayer }
}

/// Takes the external display's scene (`UIWindowSceneSessionRoleExternalDisplayNonInteractive`).
final class ExternalDisplaySceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let controller = ExternalPictureController()
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.backgroundColor = .black
        self.window = window
        controller.window = window
        ExternalDisplay.shared.connect(controller, screen: Self.screen(of: scene))
    }

    func windowScene(_ windowScene: UIWindowScene, didUpdateEffectiveGeometry previousEffectiveGeometry: UIWindowScene.Geometry) {
        ExternalDisplay.shared.resize(Self.screen(of: windowScene))
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        if let controller = window?.rootViewController as? ExternalPictureController {
            controller.releasePicture()
            ExternalDisplay.shared.disconnect(controller)
        }
        window = nil
    }

    private static func screen(of scene: UIWindowScene) -> ExternalDisplay.Screen {
        ExternalDisplay.Screen(size: scene.effectiveGeometry.coordinateSpace.bounds.size,
                               scale: max(scene.traitCollection.displayScale, 1))
    }
}

/// The external display's window: black while nothing is shown, the computer's picture while a
/// session lends it, and the lock glyph while App Lock is up.
final class ExternalPictureController: UIViewController {
    weak var window: UIWindow?
    private let pictureView = ExternalPictureView()
    private lazy var cover: UIHostingController<ExternalLockCover> = {
        let cover = UIHostingController(rootView: ExternalLockCover())
        cover.view.backgroundColor = .black
        return cover
    }()

    override func loadView() {
        view = pictureView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(cover)
        cover.view.frame = view.bounds
        cover.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(cover.view)
        cover.didMove(toParent: self)
        cover.view.isHidden = true
    }

    /// Follows `ExternalDisplay`: shows the window only while there's something to show, so a
    /// display with no session on it stays as iOS leaves it.
    func update() {
        loadViewIfNeeded()
        let display = ExternalDisplay.shared
        pictureView.show(display.picture)
        cover.view.isHidden = !display.isCovered
        let showing = display.picture != nil
        if showing, window?.isHidden != false { window?.isHidden = false }
        if !showing, window?.isHidden == false { window?.isHidden = true }
    }

    func releasePicture() { pictureView.show(nil) }
}

/// Holds the session's display layer on the external display, and draws a PC's pointer over it
/// the way the session view does on the device (`RemoteInteractionView.updateLocalCursor`).
private final class ExternalPictureView: UIView {
    private var picture: ExternalPicture?
    private var refreshHint: StreamRefreshHint?
    private weak var refreshVideo: VideoStreamController?
    private let blackout = CALayer()
    private let cursorLayer = CALayer()
    private var cursorImage: CGImage?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        blackout.backgroundColor = UIColor.black.cgColor
        cursorLayer.contentsGravity = .resize
        cursorLayer.isHidden = true
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ next: ExternalPicture?) {
        if let current = picture?.layer, current !== next?.layer, current.superlayer === layer {
            current.removeFromSuperlayer()
        }
        picture = next
        guard let next else {
            stopRefreshHint()
            blackout.removeFromSuperlayer()
            cursorLayer.removeFromSuperlayer()
            return
        }
        if next.layer.superlayer !== layer { layer.insertSublayer(next.layer, at: 0) }
        if blackout.superlayer !== layer { layer.addSublayer(blackout) }
        if cursorLayer.superlayer !== layer { layer.addSublayer(cursorLayer) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        blackout.isHidden = next.isReady
        CATransaction.commit()
        next.input.onLocalCursorChange = { [weak self] in self?.updateCursor() }
        updateRefreshHint()
        setNeedsLayout()
        updateCursor()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateRefreshHint()
    }

    private func updateRefreshHint() {
        guard let picture, window != nil else {
            stopRefreshHint()
            return
        }
        guard refreshVideo !== picture.video || refreshHint == nil else { return }
        stopRefreshHint()
        let hint = StreamRefreshHint(video: picture.video) { [weak self] in
            self?.window?.windowScene?.screen.maximumFramesPerSecond ?? DisplayFrameRate.screenMaximum()
        }
        hint.start { [weak self] target, selector in
            self?.window?.windowScene?.screen.displayLink(withTarget: target, selector: selector)
        }
        refreshHint = hint
        refreshVideo = picture.video
    }

    private func stopRefreshHint() {
        refreshHint?.stop()
        refreshHint = nil
        refreshVideo = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let picture else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.layer.frame = bounds
        blackout.frame = bounds
        CATransaction.commit()
        picture.input.viewSize = bounds.size
        updateCursor()
    }

    private func updateCursor() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let input = picture?.input, let cursor = input.localCursor, input.localCursorVisible else {
            cursorLayer.isHidden = true
            return
        }
        let mapping = input.pointerMapping
        let scale = LocalCursor.drawScale(pictureScale: mapping.pictureScale)
        if cursorImage !== cursor.image {
            cursorImage = cursor.image
            cursorLayer.contents = cursor.image
        }
        cursorLayer.bounds = CGRect(x: 0, y: 0, width: cursor.size.width * scale, height: cursor.size.height * scale)
        cursorLayer.anchorPoint = CGPoint(x: cursor.hotspot.x / cursor.size.width, y: cursor.hotspot.y / cursor.size.height)
        cursorLayer.position = mapping.viewPoint(forDisplayPoint: input.cursorPoint)
        cursorLayer.isHidden = false
    }
}

/// What the display shows while App Lock is up: the glyph, never the computer.
private struct ExternalLockCover: View {
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            LockGlyph()
        }
        .environment(\.colorScheme, .dark)
    }
}

/// Takes the external display's scene and Home Screen Quick Actions for Casement; every other scene
/// keeps SwiftUI's own lifecycle while warm Quick Actions route through `MainWindowSceneDelegate`.
final class MainWindowSceneDelegate: UIResponder, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(ClientAppDelegate.handle(shortcutItem: shortcutItem))
    }
}

final class ClientAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let shortcut = options.shortcutItem {
            Self.handle(shortcutItem: shortcut)
        }
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        if connectingSceneSession.role == .windowExternalDisplayNonInteractive {
            ExternalDisplay.log.notice("Taking the connected display's scene")
            configuration.delegateClass = ExternalDisplaySceneDelegate.self
        } else if connectingSceneSession.role == .windowApplication {
            configuration.delegateClass = MainWindowSceneDelegate.self
        }
        return configuration
    }

    func application(_ application: UIApplication, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(Self.handle(shortcutItem: shortcutItem))
    }

    @discardableResult
    static func handle(shortcutItem: UIApplicationShortcutItem) -> Bool {
        guard shortcutItem.type == PinnedAppsCatalog.quickActionType,
              let raw = shortcutItem.userInfo?[PinnedAppsCatalog.quickActionPinIDKey] as? String,
              let pinID = UUID(uuidString: raw) else { return false }
        PendingConnection.shared.destination = .pinnedApp(pinID)
        return true
    }
}
#endif

#if os(iOS)
/// The session's side of a connected display: lends it the picture while the layout shows the deck
/// instead (`isExternal`), lifts its black cover once the fitted picture is in, and asks for pointer
/// lock while this device's screen is only a trackpad and keyboard (here, or Trackpad & Keyboard).
struct SessionOnExternalDisplay: ViewModifier {
    let model: ScreenSessionModel
    let isExternal: Bool

    private var owner: ObjectIdentifier { ObjectIdentifier(model) }
    private var lends: Bool { isExternal && model.isConnected }
    private var wantsPointerLock: Bool { model.isConnected && (model.isInputOnly || isExternal) }

    func body(content: Content) -> some View {
        content
            .onChange(of: lends, initial: true) { _, lends in
                model.isPictureOnExternalDisplay = lends
                if lends {
                    ExternalDisplay.log.notice("Showing the picture on the connected display")
                    ExternalDisplay.shared.show(ExternalPicture(owner: owner, video: model.video, input: model.input,
                                                                isReady: model.hasPicture), from: owner)
                } else {
                    ExternalDisplay.shared.show(nil, from: owner)
                }
            }
            .onChange(of: model.hasPicture) { _, ready in ExternalDisplay.shared.pictureReady(ready, from: owner) }
            .onChange(of: wantsPointerLock, initial: true) { _, wants in PointerLockRequest.shared.set(wants) }
            .onDisappear {
                ExternalDisplay.shared.show(nil, from: owner)
                PointerLockRequest.shared.set(false)
            }
    }
}
#endif
