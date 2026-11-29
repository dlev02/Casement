#if os(iOS)
import Observation
import SwiftUI
import UIKit
import VantageCore

/// The one place on iPhone and iPad that hears the app leave, come back and lock, whatever is on
/// screen: the list, a session opened from it, at launch, from a widget or a link, Trackpad &
/// Keyboard, the setup flow, or a session showing on a connected display.
///
/// It listens to UIKit's scene notifications rather than to a view's `scenePhase`. The session is
/// a UIKit full-screen presentation (`SessionCover`), which takes the list out of the window, and
/// SwiftUI holds back a view's `onChange` actions while its view is out of the window: the list's
/// scene-phase handler, which used to lock the app, ran only once the session closed. So nothing
/// that must happen when the app leaves may hang off a view.
///
/// What it owns:
/// - App Lock's clock (`AppLock.appDidEnterBackground`, `appWillReturn`, `authenticate`).
/// - The curtain: a window above everything in each of the app's window scenes (`LockCurtain`),
///   up while the app is locked, and with only the lock glyph while its scene is away with App
///   Lock on, so the app switcher's snapshot never shows a computer. A connected display shows the
///   glyph too (`ExternalDisplay.isCovered`).
/// - Files moving in the background (`TransferBackgroundActivity`).
/// - Requests that wait for Face ID: a computer to open (widget, Siri, link, Connect When Casement
///   Opens) and a pairing link to show as Add Computer.
@MainActor
final class AppPresence {
    static let shared = AppPresence()

    let lock = AppLock.shared
    private let log = Log(.window)
    private var started = false
    private var observers: [any NSObjectProtocol] = []
    private var curtains: [ObjectIdentifier: LockCurtain] = [:]
    /// Window scenes in the background (or never yet in front) while App Lock is on.
    private var awayScenes: Set<ObjectIdentifier> = []
    /// Every window scene of the app is in the background.
    private var appIsAway = false
    /// Came back from the background and hasn't asked for Face ID yet.
    private var returning = false

    /// Opens a computer chosen from outside the list once the app is unlocked (`ContentView`).
    var openRequested: (() -> Void)?
    /// Shows a pairing link that arrived from outside as Add Computer, over whatever is on screen.
    var pairingSheet: ((PairingLink) -> AnyView)?
    private var pairingController: UIViewController?

    private init() {}

    /// Starts listening (once; every window's list calls it).
    func start() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ handle: @escaping @MainActor @Sendable (AppPresence, UIWindowScene) -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                // Posted on the main queue, so the scene can be handed straight over.
                nonisolated(unsafe) let object = note.object
                MainActor.assumeIsolated {
                    guard let scene = object as? UIWindowScene, scene.session.role == .windowApplication else { return }
                    handle(AppPresence.shared, scene)
                }
            })
        }
        observe(UIScene.willDeactivateNotification) { $0.sceneWillDeactivate($1) }
        observe(UIScene.didEnterBackgroundNotification) { $0.sceneDidEnterBackground($1) }
        observe(UIScene.willEnterForegroundNotification) { $0.sceneWillEnterForeground($1) }
        observe(UIScene.didActivateNotification) { $0.sceneDidActivate($1) }
        observe(UIScene.didDisconnectNotification) { presence, scene in
            presence.curtains[ObjectIdentifier(scene)] = nil
            presence.awayScenes.remove(ObjectIdentifier(scene))
        }
        lock.watchProtectedData()
        TransferBackgroundActivity.shared.start()
        followLock()
        followPairingLinks()
        followConnectionRequests()
        refreshCurtains()
        // A launch asks for Face ID as soon as the app is in front.
        if UIApplication.shared.applicationState == .active { lock.authenticate() } else { returning = true }
    }

    // MARK: Leaving and coming back

    /// On iPhone an inactive app is covered too: the app switcher opened from inside Casement shows
    /// its card live, before anything reaches the background. Not while Casement itself asked for
    /// Face ID or a permission (`OwnSystemPrompt`) or its own lock is asking, and not on iPad, where
    /// a window can stand inactive beside another app's.
    private func sceneWillDeactivate(_ scene: UIWindowScene) {
        guard lock.isEnabled, !lock.isLocked, OwnSystemPrompt.showing == 0, !MacHostedIPadApp.isRunning,
              UIDevice.current.userInterfaceIdiom == .phone else { return }
        awayScenes.insert(ObjectIdentifier(scene))
        refreshCurtains()
    }

    private func sceneDidEnterBackground(_ scene: UIWindowScene) {
        if lock.isEnabled, !MacHostedIPadApp.isRunning {
            // Before the snapshot: the app switcher shows only the glyph.
            awayScenes.insert(ObjectIdentifier(scene))
        }
        let everyScene = UIApplication.shared.connectedScenes
            .filter { $0.session.role == .windowApplication }
            .allSatisfy { $0.activationState == .background || $0 === scene }
        if everyScene, !appIsAway {
            appIsAway = true
            returning = false
            log.info("app left; App Lock \(self.lock.isEnabled ? "on" : "off", privacy: .public)")
            lock.appDidEnterBackground()
            TransferBackgroundActivity.shared.appDidEnterBackground()
        }
        refreshCurtains()
    }

    private func sceneWillEnterForeground(_ scene: UIWindowScene) {
        if appIsAway {
            appIsAway = false
            returning = true
            // Decides whether the delay has passed before the curtain lifts, so a locked app never
            // shows a frame of the session on its way back.
            lock.appWillReturn()
            log.info("app back; locked \(self.lock.isLocked)")
        }
        awayScenes.remove(ObjectIdentifier(scene))
        refreshCurtains()
    }

    private func sceneDidActivate(_ scene: UIWindowScene) {
        awayScenes.remove(ObjectIdentifier(scene))
        refreshCurtains()
        guard returning else { return }
        returning = false
        lock.authenticate()
        // Files cut off while the app was away pick up where they stopped.
        TransferBackgroundActivity.shared.appDidBecomeActive()
    }

    // MARK: The curtain

    /// Follows the lock through Observation: Face ID answering, a setting changing.
    private func followLock() {
        _ = withObservationTracking {
            (lock.isLocked, lock.errorMessage)
        } onChange: {
            Task { @MainActor in
                AppPresence.shared.refreshCurtains()
                AppPresence.shared.followLock()
                if !AppPresence.shared.lock.isLocked {
                    AppPresence.shared.openRequested?()
                    AppPresence.shared.presentPairingLink()
                }
            }
        }
    }

    func refreshCurtains() {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        let appearance = UserDefaults.standard.string(forKey: "vantage.appearance").flatMap(AppAppearance.init) ?? .automatic
        for scene in scenes {
            let id = ObjectIdentifier(scene)
            let curtain = curtains[id] ?? LockCurtain(scene: scene, lock: lock)
            curtains[id] = curtain
            curtain.update(covered: lock.isLocked || awayScenes.contains(id), appearance: appearance)
        }
        // A connected display shows the lock glyph too, never the computer. Covered as the app
        // starts to leave (`awayScenes`), while it can still draw: a display scene that has gone to
        // the background keeps whatever it last showed.
        ExternalDisplay.shared.isCovered = lock.isLocked || !awayScenes.isEmpty
    }

    // MARK: Computers chosen from outside the list

    /// A widget, Siri, a shortcut or Pair in a pairing link's sheet chose a computer
    /// (`PendingConnection`). The list's own `onChange` for it is held while a session covers the
    /// list, so it would only run once that session closed: a Pair mid-session did nothing, then
    /// Disconnect opened the new computer. Acted on here at once, unless the app is locked (then
    /// on unlock, `followLock`).
    private func followConnectionRequests() {
        _ = withObservationTracking {
            PendingConnection.shared.requestedMacID
        } onChange: {
            Task { @MainActor in
                AppPresence.shared.followConnectionRequests()
                AppPresence.shared.openRequestedComputer()
            }
        }
    }

    /// Once the pairing link's sheet has gone (Pair dismisses it), so the session under it isn't
    /// closed mid-animation.
    private func openRequestedComputer() {
        guard PendingConnection.shared.requestedMacID != nil, !lock.isLocked else { return }
        if pairingController != nil {
            opensAfterPairingSheet = true
            return
        }
        openRequested?()
    }
    private var opensAfterPairingSheet = false

    // MARK: Pairing links

    private func followPairingLinks() {
        _ = withObservationTracking {
            PairingLinkInbox.shared.opened
        } onChange: {
            Task { @MainActor in
                AppPresence.shared.followPairingLinks()
                AppPresence.shared.pairingLinkRetries = 0 // each link gets its own wait
                AppPresence.shared.presentPairingLink()
            }
        }
        presentPairingLink()
    }

    /// Add Computer, filled in from the link, over whatever is in front: the list, the greeting or
    /// setup, a sheet, a session. Waits while the app is locked.
    func presentPairingLink() {
        guard let link = PairingLinkInbox.shared.opened, !lock.isLocked, let pairingSheet else { return }
        if let pairingController, pairingController.presentingViewController != nil { return } // one at a time
        guard let presenter = UIViewController.topPresenter() else { return }
        // Something is still being presented or closed (the first-run flow at launch, a session
        // closing): UIKit would refuse this one, so it waits for that to finish.
        if presenter.isBeingPresented || presenter.transitionCoordinator != nil {
            retryPairingLinkSoon()
            return
        }
        let controller = DismissReportingHostingController(rootView: pairingSheet(link))
        controller.onDismissed = { [weak self] in
            self?.pairingController = nil
            if PairingLinkInbox.shared.opened == link { PairingLinkInbox.shared.opened = nil }
            if self?.opensAfterPairingSheet == true {
                self?.opensAfterPairingSheet = false
                self?.openRequestedComputer()
            }
        }
        controller.presentationController?.delegate = controller
        pairingController = controller
        let over = String(describing: type(of: presenter)).prefix { $0 != "<" }
        log.info("pairing link: showing Add Computer over \(String(over), privacy: .public)")
        presenter.present(controller, animated: true)
        if controller.presentingViewController == nil {
            // Refused: nothing is up, so nothing may think it is.
            controller.onDismissed = nil
            pairingController = nil
            retryPairingLinkSoon()
        } else {
            pairingLinkRetries = 0
        }
    }

    private var pairingLinkRetries = 0
    private var pairingLinkRetryScheduled = false

    /// Tries the link's sheet again shortly, for up to 3 s.
    private func retryPairingLinkSoon() {
        guard !pairingLinkRetryScheduled, pairingLinkRetries < 30 else { return }
        pairingLinkRetryScheduled = true
        pairingLinkRetries += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            MainActor.assumeIsolated {
                AppPresence.shared.pairingLinkRetryScheduled = false
                AppPresence.shared.presentPairingLink()
            }
        }
    }
}

/// A SwiftUI sheet presented from UIKit that says when it has gone, however it went: a swipe, or
/// the view's own `dismiss`.
final class DismissReportingHostingController<Content: View>: UIHostingController<Content>, UIAdaptivePresentationControllerDelegate {
    var onDismissed: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        onDismissed?()
        onDismissed = nil
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        onDismissed?()
        onDismissed = nil
    }
}

extension UIViewController {
    /// The controller on top of the app's frontmost window scene, to present from.
    static func topPresenter() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first { $0.windowLevel == .normal && !$0.isHidden }
        guard var top = window?.rootViewController else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}

/// Covers one window scene, sheets and full-screen presentations included, while the app is
/// locked or away.
///
/// Swapping the root view for the lock screen would dismiss every presented sheet, end the session
/// and discard what was typed, so instead the views stay put and a window above them all hides
/// them. The system keyboard sits above every app window, so locking also ends editing.
@MainActor
private final class LockCurtain {
    private let window: UIWindow
    private var isCovered = false

    init(scene: UIWindowScene, lock: AppLock) {
        window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: LockCurtainContent(lock: lock))
        window.isHidden = true
    }

    func update(covered: Bool, appearance: AppAppearance) {
        window.overrideUserInterfaceStyle = switch appearance {
        case .automatic: .unspecified
        case .light: .light
        case .dark: .dark
        }
        let others = (window.windowScene?.windows ?? []).filter { $0 !== window && $0.windowLevel < window.windowLevel }
        // VoiceOver stays on the lock: the session and the list live on underneath it.
        for other in others { other.accessibilityElementsHidden = covered }
        guard covered != isCovered || covered == window.isHidden else { return }
        isCovered = covered
        if covered {
            // The keyboard would otherwise float over the lock screen. Typed text stays in its
            // field; only the focus goes.
            for other in others { other.endEditing(true) }
            window.makeKeyAndVisible()
        } else {
            window.isHidden = true
            others.first { !$0.isHidden && $0.windowLevel == .normal }?.makeKey()
        }
    }
}

private struct LockCurtainContent: View {
    let lock: AppLock
    var body: some View {
        if lock.isLocked {
            LockOverlay(errorMessage: lock.errorMessage) { lock.authenticate() }
        } else {
            // Away within the delay: nothing to unlock, only a screen to keep out of the app switcher.
            ZStack {
                Rectangle().fill(.background).ignoresSafeArea()
                LockGlyph()
            }
        }
    }
}
#endif
