import Foundation

/// When "Show Keyboard for Text Fields" opens or closes the software keyboard. It never pops up
/// on its own: the computer's focus change counts only when it arrives within `window` of the
/// person's own tap or click on the picture, and nothing happens while a hardware keyboard is
/// attached. It closes only a keyboard it opened, so one the person opened stays.
nonisolated struct TextFocusKeyboard: Equatable, Sendable {
    enum Action: Equatable, Sendable { case show, hide }

    /// How long after a tap or click a focus change still counts as its answer.
    var window: Duration = .seconds(1)
    private(set) var lastPress: ContinuousClock.Instant?
    /// The keyboard is up because this opened it.
    private(set) var opened = false

    init(window: Duration = .seconds(1)) {
        self.window = window
    }

    /// The person tapped or clicked on the picture.
    mutating func notePress(at now: ContinuousClock.Instant) {
        lastPress = now
    }

    /// The keyboard went away some other way (the person closed it, the app left the screen).
    mutating func keyboardClosed() {
        opened = false
    }

    /// What to do about the computer saying focus is now in (or out of) a text field.
    mutating func focusChanged(isTextField: Bool, at now: ContinuousClock.Instant, isEnabled: Bool,
                               hasHardwareKeyboard: Bool, isKeyboardShown: Bool) -> Action? {
        guard isEnabled, !hasHardwareKeyboard, let lastPress, now - lastPress <= window, now >= lastPress else { return nil }
        if isTextField {
            guard !isKeyboardShown else { return nil }
            opened = true
            return .show
        }
        guard isKeyboardShown, opened else { return nil }
        opened = false
        return .hide
    }
}
