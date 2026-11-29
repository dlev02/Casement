#if os(iOS)
import GameController
import Observation
import UIKit
import VantageCore

/// Whether a mouse, trackpad or hardware keyboard is connected to this device, from
/// GameController's connect and disconnect notifications (no polling). Drives Direct Touch with a
/// Mouse or Trackpad, and keeps the on-screen keys away while a keyboard is there.
@MainActor
@Observable
final class ConnectedInputDevices {
    static let shared = ConnectedInputDevices()

    /// A Bluetooth or USB mouse, or a Magic Keyboard's trackpad (GameController reports both as
    /// `GCMouse`).
    private(set) var hasPointer = false
    private(set) var hasKeyboard = false
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    private init() {
        refresh()
        let center = NotificationCenter.default
        for name in [Notification.Name.GCMouseDidConnect, .GCMouseDidDisconnect, .GCKeyboardDidConnect, .GCKeyboardDidDisconnect] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
    }

    private func refresh() {
        let pointer = !GCMouse.mice().isEmpty
        // A simulator always reports the Mac's keyboard; `-VantageIgnoreHardwareKeyboard 1` hides it here too.
        let keyboard = GCKeyboard.coalesced != nil && !ClientOptions.ignoresHardwareKeyboard
        if pointer != hasPointer { hasPointer = pointer }
        if keyboard != hasKeyboard { hasKeyboard = keyboard }
    }
}

/// A mouse read through GameController while this device's screen is only a trackpad and keyboard
/// (the picture on another display, or Trackpad & Keyboard): its raw motion, buttons and wheel
/// go to the computer through `InputController`'s mouse methods.
///
/// On iPad this runs only while the scene's pointer is locked (`SessionHostingController`), when
/// iPadOS hides its own pointer and stops delivering the mouse to views, so nothing is sent twice.
/// iPhone has no pointer lock: a mouse pairs through AssistiveTouch, and with its Perform Touch
/// Gestures off the clicks stop turning into taps, which leaves them to this reader (Settings →
/// Controls → Mouse → Set Up a Mouse on iPhone walks through it). What an iPhone app really
/// receives still needs a check with a real mouse.
@MainActor
final class GameControllerMouse {
    private let input: InputController
    private let modifiers: () -> KeyModifiers
    private var observer: (any NSObjectProtocol)?

    init(input: InputController, modifiers: @escaping () -> KeyModifiers) {
        self.input = input
        self.modifiers = modifiers
        GCMouse.mice().forEach(watch)
        // Setting a handler again replaces it, so a connect just covers every mouse.
        observer = NotificationCenter.default.addObserver(forName: .GCMouseDidConnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { GCMouse.mice().forEach { self?.watch($0) } }
        }
    }

    /// Lets go of every handler (and any button still down), so the next session or view sets its own.
    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        for mouse in GCMouse.mice() {
            guard let profile = mouse.mouseInput else { continue }
            profile.mouseMovedHandler = nil
            profile.scroll.valueChangedHandler = nil
            for button in buttons(of: profile) { button.input.pressedChangedHandler = nil }
        }
        for button in held { input.mouseButton(button, isDown: false, modifiers: modifiers()) }
        held.removeAll()
    }

    private var held: Set<PointerButton> = []

    private func buttons(of profile: GCMouseInput) -> [(input: GCControllerButtonInput, button: PointerButton)] {
        var list: [(GCControllerButtonInput, PointerButton)] = [(profile.leftButton, .left)]
        if let right = profile.rightButton { list.append((right, .right)) }
        if let middle = profile.middleButton { list.append((middle, .middle)) }
        // The side buttons, as `MouseSideButtons` reads them for the picture: first back, then forward.
        for (index, side) in (profile.auxiliaryButtons ?? []).prefix(2).enumerated() {
            list.append((side, index == 0 ? .back : .forward))
        }
        return list
    }

    private func watch(_ mouse: GCMouse) {
        guard let profile = mouse.mouseInput else { return }
        // GameController calls these on the main queue unless a handler queue is set.
        profile.mouseMovedHandler = { [weak self] _, x, y in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.input.mouseMoved(by: InputController.screenDelta(gameControllerX: x, y: y), modifiers: self.modifiers())
            }
        }
        profile.scroll.valueChangedHandler = { [weak self] _, x, y in
            MainActor.assumeIsolated {
                guard let self, x != 0 || y != 0 else { return }
                self.input.mouseScrolled(by: CGSize(width: Double(x), height: Double(y)), modifiers: self.modifiers())
            }
        }
        for (control, button) in buttons(of: profile) {
            control.pressedChangedHandler = { [weak self] _, _, pressed in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if pressed { self.held.insert(button) } else { self.held.remove(button) }
                    self.input.mouseButton(button, isDown: pressed, modifiers: self.modifiers())
                }
            }
        }
    }
}
#endif
