#if canImport(UIKit)
import SwiftUI
import os
import UIKit
import VantageCore

/// Hosts the `RemoteInteractionView` in a view controller so it can own first-responder status
/// for the hardware keyboard and manage the home-indicator/edge behaviors during a session.
struct RemoteSessionRepresentable: UIViewControllerRepresentable {
    let input: InputController
    let video: VideoStreamController
    let stickyModifiers: KeyModifiers
    /// What VoiceOver calls the picture: "Screen of Studio".
    var screenLabel = ""
    var pencilSqueeze: PencilAction = .collapseControls
    var pencilDoubleTap: PencilAction = .rightClick
    var pencilHoverMovesPointer = true
    var onHardwareInput: (() -> Void)?
    var onPencilAction: (PencilAction) -> Void = { _ in }
    /// The host takes Pencil pressure and tilt (`HostCapabilities.stylus`).
    var stylus = false
    /// The host takes fingers as real touches (`HostCapabilities.touch`).
    var touch = false
    /// The host accepts trailing sample timestamps on `touchEvent` (`HostCapabilities.touchTimestamps`).
    var touchTimestamps = false
    #if os(iOS)
    /// Visible window traffic-light buttons in Direct Touch.
    var windowButtonsSnapshot: WindowButtonsSnapshot?
    var activeDisplayID: UInt32?
    var windowButtonsActive = false
    var trafficLightsBubble: TrafficLightsBubbleState?
    var onTrafficLightsBubbleChange: ((TrafficLightsBubbleState?) -> Void)?
    var onWindowButtonAction: ((WindowButtonAction) -> Void)?
    #endif
    /// Where the picture goes and what the keyboard leaves in sight.
    var pictureLayout = PictureLayout()
    /// Normalized `[0, 1] × [0, 1]` region to focus on (Prompt Loupe, manual zoom, or App Mode).
    var pictureFocusRect: CGRect? = nil
    /// Explicit local selection mode for Zoom to Area; consumes all input locally.
    var isSelectingManualFocus = false
    /// Non-nil while choosing a manual focus spot; receives the tapped display coordinate.
    var onManualFocusTap: ((CGPoint) -> Void)?
    /// Reports active gesture state so Prompt Loupe avoids auto-zooming under an active touch/drag.
    var onGestureActiveChange: ((Bool) -> Void)?
    /// Frozen for Select Text, which sits over it.
    var isFrozen = false
    /// ⌃⌥⌘S from a hardware keyboard; nil sends it to the computer.
    var onSelectTextShortcut: (() -> Void)?

    func makeUIViewController(context: Context) -> RemoteSessionViewController {
        RemoteSessionViewController(input: input, video: video)
    }

    func updateUIViewController(_ controller: RemoteSessionViewController, context: Context) {
        let view = controller.interactionView
        view.setStickyModifiers(stickyModifiers)
        view.accessibilityLabel = screenLabel
        view.pencilSqueezeAction = pencilSqueeze
        view.pencilDoubleTapAction = pencilDoubleTap
        view.pencilHoverMovesPointer = pencilHoverMovesPointer
        view.onHardwareInput = onHardwareInput
        view.onPencilAction = onPencilAction
        view.stylusEnabled = stylus
        view.hostTakesTouch = touch
        view.input.sendTouchTimestamps = touchTimestamps
        #if os(iOS)
        view.windowButtonsSnapshot = windowButtonsSnapshot
        view.activeDisplayID = activeDisplayID
        view.windowButtonsActive = windowButtonsActive
        view.onTrafficLightsBubbleChange = onTrafficLightsBubbleChange
        view.onWindowButtonAction = onWindowButtonAction
        view.syncTrafficLightsBubbleState(trafficLightsBubble)
        #endif
        view.pictureLayout = pictureLayout
        view.input.pictureFocusRect = pictureFocusRect
        view.onManualFocusTap = onManualFocusTap
        view.isSelectingManualFocus = isSelectingManualFocus
        view.onGestureActiveChange = onGestureActiveChange
        view.onSelectTextShortcut = onSelectTextShortcut
        view.isFrozen = isFrozen
        view.logEffectiveInputConfigIfChanged()
    }
}

final class RemoteSessionViewController: UIViewController {
    let interactionView: RemoteInteractionView
    #if !os(visionOS)
    private let refreshHint: StreamRefreshHint
    #endif

    init(input: InputController, video: VideoStreamController) {
        self.interactionView = RemoteInteractionView(input: input, displayLayer: video.displayLayer)
        #if !os(visionOS)
        self.refreshHint = StreamRefreshHint(video: video)
        #endif
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = interactionView
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        interactionView.becomeFirstResponder()
        #if !os(visionOS)
        refreshHint.start { CADisplayLink(target: $0, selector: $1) }
        #endif
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        #if !os(visionOS)
        refreshHint.stop()
        #endif
    }

    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    // No `prefersPointerLocked`: pointer lock is deliberately off (see "Input routing" in
    // docs/guide/input.md). The `true` that used to be here never took effect — the session's SwiftUI
    // presentation controller doesn't ask its children (`childViewControllerForPointerLock` is
    // nil) — and if SwiftUI ever started asking, every mouse would stop moving the Mac's pointer.
}
#endif

#if os(iOS)
/// A trackpad of its own beside the picture (an iPhone Duo set up like a laptop), or the whole of
/// this device's screen while the picture is elsewhere: Trackpad mode's gestures, always relative,
/// whatever the touch mode says about the picture.
struct TrackpadSurface: UIViewRepresentable {
    let input: InputController
    let stickyModifiers: KeyModifiers
    /// Keys from a hardware keyboard go to the computer through this pad (Trackpad & Keyboard).
    var takesHardwareKeyboard = false
    /// A connected mouse moves the computer's pointer from here (`DeckMouse`): only where this
    /// device's screen shows no picture to point at.
    var readsMouse = false

    func makeUIView(context: Context) -> RemoteInteractionView {
        let view = RemoteInteractionView(input: input, displayLayer: nil)
        if takesHardwareKeyboard { DispatchQueue.main.async { view.becomeFirstResponder() } }
        if readsMouse {
            let mouse = context.coordinator
            view.onWindowChange = { [weak view] window in
                guard let view else { return }
                mouse.follow(view, in: window)
            }
        }
        return view
    }

    func updateUIView(_ view: RemoteInteractionView, context: Context) {
        view.setStickyModifiers(stickyModifiers)
    }

    static func dismantleUIView(_ view: RemoteInteractionView, coordinator: DeckMouse) {
        coordinator.follow(view, in: nil)
    }

    func makeCoordinator() -> DeckMouse { DeckMouse() }
}

/// Reads a connected mouse for the trackpad surface while it's the only thing on this device's
/// screen. iPad: only while iPadOS has locked the pointer to the scene (`SessionHostingController`
/// asks for it), because until then the mouse is iPadOS's own pointer, working this device's
/// controls. iPhone has no pointer lock; there it reads whenever the surface is on screen.
@MainActor
final class DeckMouse {
    private static let log = Log(.input)
    private var reader: GameControllerMouse?
    private var lockObserver: (any NSObjectProtocol)?
    private weak var view: RemoteInteractionView?

    func follow(_ view: RemoteInteractionView, in window: UIWindow?) {
        self.view = view
        if let lockObserver { NotificationCenter.default.removeObserver(lockObserver) }
        lockObserver = nil
        guard let scene = window?.windowScene else {
            setReading(false)
            return
        }
        if UIDevice.current.userInterfaceIdiom == .phone {
            setReading(true)
            return
        }
        lockObserver = NotificationCenter.default.addObserver(forName: UIPointerLockState.didChangeNotification, object: scene,
                                                              queue: .main) { [weak self, weak scene] _ in
            MainActor.assumeIsolated { self?.setReading(scene?.pointerLockState?.isLocked == true) }
        }
        setReading(scene.pointerLockState?.isLocked == true)
    }

    private func setReading(_ reading: Bool) {
        guard reading != (reader != nil), let view else {
            if !reading { reader?.stop(); reader = nil }
            return
        }
        if reading {
            reader = GameControllerMouse(input: view.input) { [weak view] in view?.currentModifiers ?? [] }
        } else {
            reader?.stop()
            reader = nil
        }
        view.mouseReadElsewhere = reading
        Self.log.notice("Deck mouse \(reading ? "reading" : "stopped", privacy: .public)")
    }
}
#endif
