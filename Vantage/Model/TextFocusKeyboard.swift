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
    /// The launcher shortcut that opened the keyboard (`expectsTextInput`): a `textFocus(false)`
    /// answering that same press (because the launcher doesn't report AX text focus and took
    /// focus away from an earlier text field) must not immediately close the keyboard we just opened.
    private var openedByLauncherFor: ContinuousClock.Instant?

    init(window: Duration = .seconds(1)) {
        self.window = window
    }

    /// The person tapped or clicked on the picture (or pressed a key that may move focus).
    mutating func notePress(at now: ContinuousClock.Instant) {
        lastPress = now
    }

    /// The person triggered a shortcut or launcher (Spotlight/Raycast, Start, ⌘L, ⌘F, an app key).
    /// Always opens the focus window so host text-focus changes answer the shortcut; when the
    /// shortcut itself opens a text-entry launcher (`expectsTextInput`), opens the keyboard at
    /// once without waiting for an accessibility report.
    mutating func noteShortcut(at now: ContinuousClock.Instant, expectsTextInput: Bool, isEnabled: Bool,
                               hasHardwareKeyboard: Bool, isKeyboardShown: Bool) -> Action? {
        lastPress = now
        guard expectsTextInput, isEnabled, !hasHardwareKeyboard, !isKeyboardShown else { return nil }
        opened = true
        openedFor = now
        openedByLauncherFor = now
        return .show
    }

    /// The person used a session control (the Apps rail, App Keys, the session panel, a desktop
    /// switch): any focus change that follows (such as switching to an app whose text field is
    /// already focused) isn't an answer to an earlier tap on the picture.
    mutating func clearPress() {
        lastPress = nil
        openedByLauncherFor = nil
    }

    /// The keyboard went away some other way (the person closed it, the app left the screen).
    mutating func keyboardClosed() {
        opened = false
        openedByLauncherFor = nil
    }

    /// What to do about the computer saying focus is now in (or out of) a text field.
    mutating func focusChanged(isTextField: Bool, at now: ContinuousClock.Instant, isEnabled: Bool,
                               hasHardwareKeyboard: Bool, isKeyboardShown: Bool) -> Action? {
        guard isEnabled, !hasHardwareKeyboard, let lastPress, now - lastPress <= window, now >= lastPress else { return nil }
        if isTextField {
            guard !isKeyboardShown, openedFor != lastPress else { return nil }
            opened = true
            openedFor = lastPress
            openedByLauncherFor = nil
            return .show
        }
        guard isKeyboardShown, opened, openedByLauncherFor != lastPress else { return nil }
        opened = false
        openedByLauncherFor = nil
        return .hide
    }
}
