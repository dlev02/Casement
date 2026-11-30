import Foundation

/// When "Show Keyboard for Text Fields" opens or closes the software keyboard. It never pops up
/// on its own: the computer's focus change counts only when it arrives within `window` of the
/// person's own tap or click on the picture, and nothing happens while a hardware keyboard is
/// attached. One tap opens it at most once, so a keyboard the person closes stays closed until
/// they tap again. It closes only a keyboard it opened, so one the person opened stays.
nonisolated struct TextFocusKeyboard: Equatable, Sendable {
    enum Action: Equatable, Sendable { case show, hide }

    /// How long after a tap or click a focus change still counts as its answer.
    var window: Duration = .seconds(1)
    private(set) var lastPress: ContinuousClock.Instant?
    /// The keyboard is up because this opened it.
    private(set) var opened = false
    /// The press that last opened the keyboard: a second report for the same press (an app moving
    /// focus out of a field and back) can't open it again once the person closed it.
    private var openedFor: ContinuousClock.Instant?

    init(window: Duration = .seconds(1)) {
        self.window = window
    }

    /// The person tapped or clicked on the picture.
    mutating func notePress(at now: ContinuousClock.Instant) {
        lastPress = now
    }

    /// The person used a session control (the Apps rail, App Keys, the session panel): any focus
    /// change that follows (such as switching to an app whose text field is already focused) isn't
    /// an answer to an earlier tap on the picture.
    mutating func clearPress() {
        lastPress = nil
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
            guard !isKeyboardShown, openedFor != lastPress else { return nil }
            opened = true
            openedFor = lastPress
            return .show
        }
        guard isKeyboardShown, opened else { return nil }
        opened = false
        return .hide
    }
}
