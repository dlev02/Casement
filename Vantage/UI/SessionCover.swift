#if os(iOS)
import os
import SwiftUI
import UIKit
import VantageCore

/// The screen session's full-screen cover on iPhone and iPad, presented from UIKit rather than
/// with SwiftUI's `fullScreenCover`.
///
/// Pointer lock is decided by the topmost full-screen view controller, and SwiftUI's own cover
/// never asks its content (`childViewControllerForPointerLock` is nil), so no view inside it could
/// lock the pointer. Presenting the session in `SessionHostingController` makes the session's own
/// controller the one iPadOS asks. It asks for the lock only while this device's screen is a
/// trackpad and keyboard with nothing to point at (`PointerLockRequest`): the picture on a
/// connected display, or Trackpad & Keyboard. Everything else is as SwiftUI's cover was: sheets,
/// alerts and menus inside the session present from this controller and `dismiss` closes it. The
/// session's `scenePhase` comes from its own window scene through UIKit (`CoverScenePhase`): the
/// list underneath is out of the window and SwiftUI stops updating it, so a phase passed down from
/// it went stale (a session opened at launch never heard the app leave).
extension View {
    /// `offersExternalDisplay`: the session can show the computer on a connected display (a screen
    /// session, not Trackpad & Keyboard).
    func sessionCover<Item: Identifiable, Content: View>(item: Binding<Item?>, offersExternalDisplay: Bool = true,
                                                         sessionKind: VisibleSessionCover.SessionKind = .screen,
                                                         @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        background(SessionCoverPresenter(item: item, offersExternalDisplay: offersExternalDisplay, sessionKind: sessionKind, content: content))
    }
}

/// Whether the session wants iPadOS to lock the pointer to it. One session is on screen at a
/// time on iPhone and iPad, so this is shared.
@MainActor
final class PointerLockRequest {
    static let shared = PointerLockRequest()
    private(set) var isWanted = false
    fileprivate weak var controller: UIViewController?

    func set(_ wanted: Bool) {
        guard wanted != isWanted else { return }
        isWanted = wanted
        controller?.setNeedsUpdateOfPrefersPointerLocked()
        let scene = controller?.view.window?.windowScene
        Log(.input)
            .notice("Pointer lock \(wanted ? "requested" : "released", privacy: .public); locked: \(scene?.pointerLockState?.isLocked == true, privacy: .public)")
    }
}

/// The session's scene phase, read from its window scene's UIKit notifications.
@MainActor
@Observable
final class CoverScenePhase {
    var value: ScenePhase = .active
}

final class SessionHostingController<Content: View>: UIHostingController<Content> {
    var onDismissed: (() -> Void)?
    /// Where this controller reports its scene's phase to the session.
    var scenePhase: CoverScenePhase?
    private var sceneObservers: [any NSObjectProtocol] = []
    /// Asks iOS 27 for a connected display's scene (`ExternalDisplay`) while this session is up.
    var offersExternalDisplay = false
    private var displayRegistration: AnyObject?
    private var defaultsObserver: (any NSObjectProtocol)?

    override var prefersPointerLocked: Bool { PointerLockRequest.shared.isWanted }

    /// iOS 27 gives an app a connected display only through a scene accessory registered by a view
    /// controller on screen; without one the display mirrors. Registered here, so the display
    /// mirrors as usual outside a session and shows the computer during one. (iOS 26 asks the
    /// scene manifest in `Info.plist` instead.)
    override func viewDidLoad() {
        super.viewDidLoad()
        guard offersExternalDisplay else { return }
        updateDisplayRegistration()
        // Settings → External Display can change while the session is up (from Settings in the
        // session menu): turning it off hands the display back to mirroring.
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                                  queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateDisplayRegistration() }
        }
    }

    /// Registered only while the setting is on, never merely disabled: while any accessory is
    /// registered, XCTest's synthesized taps stop reaching the session (real touches still do), so
    /// UI tests that tap the strip launch with `-vantage.externalDisplay NO`.
    private func updateDisplayRegistration() {
        guard #available(iOS 27.0, *) else { return }
        let wanted = ExternalDisplay.isEnabledInSettings
        if wanted, displayRegistration == nil {
            let configuration = UISceneConfiguration(name: "External Display", sessionRole: .windowExternalDisplayNonInteractive)
            configuration.delegateClass = ExternalDisplaySceneDelegate.self
            let registration = registerSceneAccessory(.externalNonInteractive(sceneConfiguration: configuration))
            registration.isEnabled = true
            displayRegistration = registration
            ExternalDisplay.log.notice("Display accessory registered; available: \(registration.isAvailable, privacy: .public)")
        } else if !wanted, let registration = displayRegistration as? UISceneAccessoryRegistration {
            unregisterSceneAccessory(registration)
            displayRegistration = nil
            ExternalDisplay.log.notice("Display accessory unregistered")
        }
    }

    isolated deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        for observer in sceneObservers { NotificationCenter.default.removeObserver(observer) }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        followScene()
    }

    /// A sheet, alert or a pairing link's Add Computer over the session (SwiftUI's and
    /// `AppPresence`'s presentations both come through here): the session lets go of the keyboard.
    override func present(_ viewControllerToPresent: UIViewController, animated flag: Bool, completion: (() -> Void)? = nil) {
        NotificationCenter.default.post(name: SessionKeyboardGate.somethingCameInFront, object: self)
        super.present(viewControllerToPresent, animated: flag, completion: completion)
    }

    /// Follows the window scene this session is presented in, from the moment it's presented: a
    /// session presented while the app is still launching (inactive) hears it become active.
    private func followScene() {
        guard sceneObservers.isEmpty, let scenePhase,
              let scene = presentingViewController?.view.window?.windowScene ?? view.window?.windowScene else { return }
        scenePhase.value = switch scene.activationState {
        case .foregroundActive: .active
        case .background: .background
        default: .inactive
        }
        let center = NotificationCenter.default
        let phases: [(Notification.Name, ScenePhase)] = [
            (UIScene.willDeactivateNotification, .inactive), (UIScene.didEnterBackgroundNotification, .background),
            (UIScene.willEnterForegroundNotification, .inactive), (UIScene.didActivateNotification, .active),
        ]
        sceneObservers = phases.map { name, phase in
            center.addObserver(forName: name, object: scene, queue: .main) { [weak scenePhase] _ in
                MainActor.assumeIsolated { scenePhase?.value = phase }
            }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        PointerLockRequest.shared.controller = self
        setNeedsUpdateOfPrefersPointerLocked()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        onDismissed?()
        onDismissed = nil
    }
}

/// The session's content with what SwiftUI's own cover would have passed down.
struct SessionCoverRoot<Content: View>: View {
    let content: Content
    let scenePhase: CoverScenePhase
    var close: SessionCoverClose = SessionCoverClose()

    var body: some View {
        content
            .environment(\.scenePhase, scenePhase.value)
            .environment(\.closeSessionCover, close)
    }
}

/// The session cover on screen, closed from outside when a request (a widget, Siri, a link) chooses
/// another computer. The list under the cover is out of the window and SwiftUI doesn't update it
/// there, so changing its selection alone never reached the cover; once this one has gone the list
/// is back and presents the new choice.
@MainActor
enum VisibleSessionCover {
    enum SessionKind: Equatable, Sendable {
        case screen
        case window
        case trackpad
    }

    fileprivate static var close: (() -> Void)?
    fileprivate static var reopen: (() -> Void)?
    fileprivate static weak var owner: UIViewController?
    /// The computer whose session is on screen (nil when none is): a pairing link's sheet says
    /// whether pairing ends it.
    fileprivate(set) static var deviceID: UUID?
    /// Kind of session currently presented by this cover.
    fileprivate(set) static var sessionKind: SessionKind?
    /// In-place App Mode switcher owned by the active desktop `ScreenSessionModel`.
    /// Returns `true` if accepted, `false` if incompatible (caller should replace the cover).
    private(set) static var switchAppMode: ((_ bundleID: String?, _ appName: String?) -> Bool)?
    private static var appModeHandlerOwner: ObjectIdentifier?
    /// Called when an App Mode handler is installed so any retained `PendingConnection` can be delivered.
    static var onAppModeHandlerInstalled: (() -> Void)?

    static var isShowing: Bool { owner != nil }

    static func setAppModeHandler(owner: ObjectIdentifier, _ handler: @escaping (_ bundleID: String?, _ appName: String?) -> Bool) {
        appModeHandlerOwner = owner
        switchAppMode = handler
        onAppModeHandlerInstalled?()
    }

    static func clearAppModeHandler(owner: ObjectIdentifier) {
        guard appModeHandlerOwner == owner else { return }
        appModeHandlerOwner = nil
        switchAppMode = nil
    }

    static func closeForAnotherChoice() {
        close?()
    }

    /// Starts the session on screen over, as a new one (a changed identity was just replaced).
    static func reopenForANewStart() {
        reopen?()
    }

    fileprivate static func clear(_ controller: UIViewController) {
        guard owner === controller else { return }
        close = nil
        reopen = nil
        owner = nil
        deviceID = nil
        sessionKind = nil
        appModeHandlerOwner = nil
        switchAppMode = nil
    }
}

/// Closes the session's cover. SwiftUI's `dismiss` doesn't reliably reach a controller UIKit
/// presented (a Disconnect from the strip ended the session and left the cover up), so the
/// session calls this as well; outside a `sessionCover` it does nothing.
struct SessionCoverClose {
    fileprivate var action: (() -> Void)?
    func callAsFunction() { action?() }
}

extension EnvironmentValues {
    @Entry var closeSessionCover = SessionCoverClose()
}

private struct SessionCoverPresenter<Item: Identifiable, Content: View>: UIViewControllerRepresentable {
    @Binding var item: Item?
    let offersExternalDisplay: Bool
    let sessionKind: VisibleSessionCover.SessionKind
    let content: (Item) -> Content

    func makeUIViewController(context: Context) -> CoverAnchor {
        let anchor = CoverAnchor()
        anchor.view.isHidden = true
        anchor.view.isUserInteractionEnabled = false
        anchor.onAppear = { [weak coordinator = context.coordinator, weak anchor] in
            guard let coordinator, let anchor else { return }
            coordinator.presentPending(from: anchor)
        }
        return anchor
    }

    func updateUIViewController(_ anchor: CoverAnchor, context: Context) {
        let coordinator = context.coordinator
        coordinator.clearItem = { [binding = $item] id in
            if binding.wrappedValue?.id as AnyHashable? == id { binding.wrappedValue = nil }
        }
        let close = SessionCoverClose { [weak coordinator] in coordinator?.closeFromInside() }
        let root = item.map { SessionCoverRoot(content: content($0), scenePhase: coordinator.scenePhase, close: close) }
        coordinator.offersExternalDisplay = offersExternalDisplay
        coordinator.sessionKind = sessionKind
        coordinator.show(root, id: item.map { AnyHashable($0.id) }, from: anchor)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor final class Coordinator {
        var clearItem: ((AnyHashable) -> Void)?
        var offersExternalDisplay = false
        var sessionKind: VisibleSessionCover.SessionKind = .screen
        /// The presented session's scene phase (one session at a time per cover).
        let scenePhase = CoverScenePhase()
        private var presented: (id: AnyHashable, controller: SessionHostingController<SessionCoverRoot<Content>>)?
        /// Chosen before the list was on screen (a launch that connects at once): presented when it is.
        private var pending: (root: SessionCoverRoot<Content>, id: AnyHashable)?

        /// The session ended itself (Disconnect): close the cover; `onDismissed` clears the item.
        func closeFromInside() {
            guard let (id, controller) = presented else { return }
            VisibleSessionCover.clear(controller)
            presented = nil
            pending = nil
            clearItem?(id)
            if !controller.isBeingDismissed, controller.presentingViewController != nil { controller.dismiss(animated: true) }
        }

        /// Closes the session on screen and presents it again from the start.
        func reopen() {
            guard let (id, controller) = presented else { return }
            let root = controller.rootView
            presented = nil
            controller.onDismissed = nil
            VisibleSessionCover.clear(controller)
            controller.dismiss(animated: true) { [weak self] in
                guard let self, let anchor = self.lastAnchor else { return }
                self.present(root, id: id, from: anchor)
            }
        }
        private weak var lastAnchor: UIViewController?

        func presentPending(from anchor: UIViewController) {
            guard let pending, presented == nil else { return }
            self.pending = nil
            present(pending.root, id: pending.id, from: anchor)
        }

        func show(_ root: SessionCoverRoot<Content>?, id: AnyHashable?, from anchor: UIViewController) {
            if let presented, presented.id == id, let root {
                presented.controller.rootView = root
                return
            }
            if let presented {
                // Another computer was chosen, or the cover was closed from outside.
                self.presented = nil
                presented.controller.onDismissed = nil
                VisibleSessionCover.clear(presented.controller)
                presented.controller.dismiss(animated: root == nil) { [weak self, weak anchor] in
                    guard let self, let anchor, let root, let id else { return }
                    self.present(root, id: id, from: anchor)
                }
                return
            }
            guard let root, let id else {
                pending = nil
                return
            }
            // On the next turn of the run loop, not inside this SwiftUI update: the same update may
            // be about to close what's on screen (the first-run flow finishing as a link's computer
            // opens), and a cover presented on top of that would go with it.
            lastAnchor = anchor
            pending = (root, id)
            waitThenPresentPending(after: nil, soon: true)
        }

        private func present(_ root: SessionCoverRoot<Content>, id: AnyHashable, from anchor: UIViewController) {
            lastAnchor = anchor
            guard anchor.viewIfLoaded?.window != nil else {
                pending = (root, id)
                // Another session (Trackpad & Keyboard, or this list's own) is on screen and the
                // list is under it: close that one now, and this shows as soon as the list is back.
                // Never left waiting for a later Disconnect, which would open it by surprise.
                if VisibleSessionCover.isShowing { VisibleSessionCover.closeForAnotherChoice() }
                return
            }
            // Something above the list is still coming or going (the welcome closing as a pairing
            // link's computer is saved, a sheet on its way out): UIKit refuses a presentation then,
            // or takes it and leaves the closing one's transition view in the window, invisible and
            // taking every touch. So the cover waits for the window to settle, then shows.
            if !forcing, let busy = Self.controllerInTransition(from: anchor) {
                pending = (root, id)
                waitThenPresentPending(after: busy)
                return
            }
            pending = nil
            let controller = SessionHostingController(rootView: root)
            controller.modalPresentationStyle = .fullScreen
            controller.offersExternalDisplay = offersExternalDisplay
            controller.scenePhase = scenePhase
            controller.onDismissed = { [weak self, weak controller] in
                if let controller { VisibleSessionCover.clear(controller) }
                guard let self, let controller, self.presented?.controller === controller else { return }
                self.presented = nil
                self.clearItem?(id)
            }
            // From the top of whatever is already presented (a sheet left open in the list, say).
            var presenter = anchor.view.window?.rootViewController ?? anchor
            while let next = presenter.presentedViewController { presenter = next }
            presenter.present(controller, animated: true)
            // UIKit names the presenter at once when it takes a presentation. When it doesn't, the
            // cover isn't up, so nothing may believe it is: it waits and tries again.
            guard controller.presentingViewController != nil else {
                controller.onDismissed = nil
                if waits > 120 {
                    // Never leave a choice that can't show waiting to open by surprise later.
                    log.error("session cover: the presentation was refused \(self.waits) times; giving up")
                    waits = 0
                    pending = nil
                    clearItem?(id)
                    return
                }
                log.error("session cover: the presentation was refused; trying again")
                pending = (root, id)
                waitThenPresentPending(after: nil)
                return
            }
            presented = (id, controller)
            VisibleSessionCover.owner = controller
            VisibleSessionCover.deviceID = id.base as? UUID
            VisibleSessionCover.sessionKind = sessionKind
            VisibleSessionCover.close = { [weak self] in self?.closeFromInside() }
            VisibleSessionCover.reopen = { [weak self] in self?.reopen() }
        }

        private let log = Log(.window)
        private var waiting = false
        private var waits = 0

        /// Presents what's pending once `busy`'s transition has finished (or on the next turn of the
        /// run loop when there's no coordinator to wait on). A transition that never seems to end
        /// gets 3 s of retries before the cover presents anyway.
        private func waitThenPresentPending(after busy: UIViewController?, soon: Bool = false) {
            guard !waiting else { return }
            waiting = true
            if !soon { waits += 1 }
            if waits == 1, !soon { log.info("session cover: waiting for another presentation to finish") }
            let retry: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                self.waiting = false
                guard let anchor = self.lastAnchor, let pending = self.pending, self.presented == nil else {
                    self.waits = 0
                    return
                }
                if self.waits > 60 {
                    self.log.error("session cover: still waiting after \(self.waits) tries; presenting anyway")
                    self.waits = 0
                    self.forcePresent(pending.root, id: pending.id, from: anchor)
                    return
                }
                self.present(pending.root, id: pending.id, from: anchor)
                if self.presented != nil { self.waits = 0 }
            }
            if let coordinator = busy?.transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { _ in
                    // After UIKit has finished its own completion work.
                    DispatchQueue.main.async { MainActor.assumeIsolated { retry() } }
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + (soon ? 0 : 0.05)) { MainActor.assumeIsolated { retry() } }
            }
        }

        private var forcing = false
        private func forcePresent(_ root: SessionCoverRoot<Content>, id: AnyHashable, from anchor: UIViewController) {
            forcing = true
            defer { forcing = false }
            present(root, id: id, from: anchor)
        }

        /// The first controller from the window's root up whose presentation is still under way.
        private static func controllerInTransition(from anchor: UIViewController) -> UIViewController? {
            var controller: UIViewController? = anchor.view.window?.rootViewController ?? anchor
            while let current = controller {
                if current.isBeingPresented || current.isBeingDismissed || current.transitionCoordinator != nil { return current }
                controller = current.presentedViewController
            }
            return nil
        }
    }
}
/// Where the cover presents from; says when it's on screen, since a session chosen at launch can
/// arrive before it is.
final class CoverAnchor: UIViewController {
    var onAppear: (() -> Void)?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        onAppear?()
    }
}
#endif
