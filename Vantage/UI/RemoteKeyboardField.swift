#if canImport(UIKit)
import SwiftUI
import UIKit

/// A text-input responder backed by `SoftwareKeyboardBuffer` so multistage IME composition
/// (Japanese, Chinese, Korean, dead keys) works locally while committed text and Backspace
/// reach the remote computer.
struct RemoteKeyboardField: UIViewRepresentable {
    @Binding var isPresented: Bool
    let onText: (String) -> Void
    let onKey: (UInt16) -> Void
    /// The row above an iPhone's keyboard (esc, the modifiers, the app keys); nil keeps a plain
    /// Done bar.
    var accessory: AnyView?
    /// Enables native QuickPath swipe typing, autocorrection, spell checking, and inline predictions.
    var allowsAutocorrection = false
    /// Uses dark keyboard chrome to match the session canvas.
    var darkAppearance = false

    func makeUIView(context: Context) -> RemoteKeyboardView { RemoteKeyboardView() }

    func updateUIView(_ view: RemoteKeyboardView, context: Context) {
        view.wantsKeyboard = isPresented
        if !isPresented {
            view.hasPendingDismiss = false
            if view.isFirstResponder { _ = view.resignFirstResponder() }
            return
        }
        view.setAccessoryContent(accessory)
        view.allowsAutocorrection = allowsAutocorrection
        view.darkAppearance = darkAppearance
        view.onText = onText
        view.onKey = onKey
        view.onDismiss = { isPresented = false }
        if !view.hasPendingDismiss, view.window != nil, !view.isFirstResponder { _ = view.becomeFirstResponder() }
    }

    static func dismantleUIView(_ view: RemoteKeyboardView, coordinator: ()) {
        view.wantsKeyboard = false
        view.hasPendingDismiss = false
        _ = view.resignFirstResponder()
    }
}

final class RemoteKeyboardView: UIView, UITextInput {
    var onText: ((String) -> Void)?
    var onKey: ((UInt16) -> Void)?
    var onDismiss: (() -> Void)?
    var wantsKeyboard = false
    /// Held while an async `onDismiss` syncs a user-initiated hide (iPadOS hide-keyboard key or
    /// swipe down) back into SwiftUI's `isPresented`, so an intervening update can't re-raise it.
    var hasPendingDismiss = false
    private var buffer = SoftwareKeyboardBuffer()
    /// This turn's edits, sent together as their net change (`SoftwareKeyboardBuffer.endTurn`).
    private var turnActions: [SoftwareKeyboardBuffer.Action] = []
    private var turnEndScheduled = false

    override var canBecomeFirstResponder: Bool { true }
    override var textInputContextIdentifier: String? { "casement.remoteKeyboard" }

    /// Never over a sheet, cover or alert in front of the session (`SessionKeyboardGate`): this is
    /// asked again on every update of the session's view, and took the keyboard back from a field
    /// in a pairing link's Add Computer, so typing went to the computer.
    override func becomeFirstResponder() -> Bool {
        guard wantsKeyboard, SessionKeyboardGate.isInFront(self) else { return false }
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            let inFront = SessionKeyboardGate.isInFront(self)
            if inFront { emit(buffer.unmarkText()) }
            endTurn()
            buffer.reset()
            if inFront, wantsKeyboard, !hasPendingDismiss {
                hasPendingDismiss = true
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.hasPendingDismiss else { return }
                    self.hasPendingDismiss = false
                    self.onDismiss?()
                }
            }
        }
        return resigned
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, wantsKeyboard, !hasPendingDismiss { becomeFirstResponder() }
    }

    // MARK: UITextInputTraits

    var hasText: Bool { buffer.hasText }
    var allowsAutocorrection = false {
        didSet {
            guard allowsAutocorrection != oldValue else { return }
            autocorrectionType = allowsAutocorrection ? .default : .no
            spellCheckingType = allowsAutocorrection ? .default : .no
            inlinePredictionType = allowsAutocorrection ? .default : .no
            if isFirstResponder {
                reloadInputViews()
            }
        }
    }
    var darkAppearance = false {
        didSet {
            guard darkAppearance != oldValue else { return }
            keyboardAppearance = darkAppearance ? .dark : .default
            if isFirstResponder {
                reloadInputViews()
            }
        }
    }
    var keyboardAppearance: UIKeyboardAppearance = .default
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var inlinePredictionType: UITextInlinePredictionType = .no
    var writingToolsBehavior: UIWritingToolsBehavior = .none

    override init(frame: CGRect) { super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    #if !os(visionOS) // no keyboard accessory views or 3-finger editing gestures on visionOS
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    /// iPadOS puts a hide-keyboard key on its own keyboard, and the control strip toggles
    /// the keyboard too, so an accessory bar there only covers more of the Mac and can't line
    /// up with the floating controls. iPhone's keyboard has no dismiss key, so it keeps one: the
    /// session's key row when it gives one, else a Done bar.
    private lazy var accessory: UIView? = {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return nil }
        if let row = keyRow { return row }
        let toolbar = UIToolbar()
        toolbar.items = [UIBarButtonItem(systemItem: .flexibleSpace),
                         UIBarButtonItem(title: "Done", style: .prominent, target: self, action: #selector(dismissKeyboard))]
        toolbar.sizeToFit()
        return toolbar
    }()

    private var keyRow: KeyRowAccessory?

    override var inputAccessoryView: UIView? { accessory }
    #endif

    /// The SwiftUI row above the keyboard; set before the keyboard first shows, then updated in place.
    func setAccessoryContent(_ content: AnyView?) {
        #if !os(visionOS)
        guard let content, UIDevice.current.userInterfaceIdiom == .phone else { return }
        if let keyRow {
            keyRow.host.rootView = content
        } else {
            keyRow = KeyRowAccessory(content: content)
        }
        #endif
    }

    // MARK: UIKeyInput

    func insertText(_ text: String) {
        guard keepsTyping() else { return }
        emit(buffer.insertText(text))
    }

    func deleteBackward() {
        guard keepsTyping() else { return }
        emit(buffer.deleteBackward())
    }

    // MARK: UITextInput

    weak var inputDelegate: (any UITextInputDelegate)?
    var markedTextStyle: [NSAttributedString.Key: Any]?
    private lazy var stringTokenizer = UITextInputStringTokenizer(textInput: self)
    var tokenizer: any UITextInputTokenizer { stringTokenizer }

    var beginningOfDocument: UITextPosition { RemoteTextPosition(0) }
    var endOfDocument: UITextPosition { RemoteTextPosition(buffer.utf16Length) }

    var selectedTextRange: UITextRange? {
        get { RemoteTextRange(buffer.selectedRange) }
        set {
            guard let range = newValue as? RemoteTextRange else { return }
            buffer.setSelectedRange(range.range)
        }
    }

    var markedTextRange: UITextRange? {
        buffer.markedRange.map(RemoteTextRange.init)
    }

    func text(in range: UITextRange) -> String? {
        guard let range = range as? RemoteTextRange else { return nil }
        return buffer.text(in: range.range)
    }

    func replace(_ range: UITextRange, withText text: String) {
        guard keepsTyping(), let range = range as? RemoteTextRange else { return }
        emit(buffer.replace(range.range, withText: text))
    }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        guard keepsTyping() else { return }
        emit(buffer.setMarkedText(markedText, selectedRange: selectedRange))
    }

    func unmarkText() {
        guard keepsTyping() else { return }
        emit(buffer.unmarkText())
    }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let from = fromPosition as? RemoteTextPosition, let to = toPosition as? RemoteTextPosition else { return nil }
        let start = min(from.offset, to.offset)
        let end = max(from.offset, to.offset)
        guard start >= 0, end <= buffer.utf16Length else { return nil }
        return RemoteTextRange(NSRange(location: start, length: end - start))
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let pos = position as? RemoteTextPosition else { return nil }
        let target = pos.offset + offset
        guard target >= 0, target <= buffer.utf16Length else { return nil }
        return RemoteTextPosition(target)
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        switch direction {
        case .left, .up: self.position(from: position, offset: -offset)
        case .right, .down: self.position(from: position, offset: offset)
        @unknown default: nil
        }
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let lhs = position as? RemoteTextPosition, let rhs = other as? RemoteTextPosition else { return .orderedSame }
        if lhs.offset < rhs.offset { return .orderedAscending }
        if lhs.offset > rhs.offset { return .orderedDescending }
        return .orderedSame
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let start = from as? RemoteTextPosition, let end = toPosition as? RemoteTextPosition else { return 0 }
        return end.offset - start.offset
    }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        switch direction {
        case .left, .up: range.start
        case .right, .down: range.end
        @unknown default: range.end
        }
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        guard let pos = position as? RemoteTextPosition else { return nil }
        switch direction {
        case .left, .up: return RemoteTextRange(NSRange(location: 0, length: pos.offset))
        case .right, .down: return RemoteTextRange(NSRange(location: pos.offset, length: buffer.utf16Length - pos.offset))
        @unknown default: return nil
        }
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection { .natural }
    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}
    func firstRect(for range: UITextRange) -> CGRect { .zero }
    func caretRect(for position: UITextPosition) -> CGRect { CGRect(x: 0, y: 0, width: 1, height: 1) }
    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }
    func closestPosition(to point: CGPoint) -> UITextPosition? { endOfDocument }
    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? { range.end }
    func characterRange(at point: CGPoint) -> UITextRange? { nil }

    // MARK: Helpers

    private func emit(_ actions: [SoftwareKeyboardBuffer.Action]) {
        turnActions += actions
        guard !turnEndScheduled else { return }
        turnEndScheduled = true
        DispatchQueue.main.async { [weak self] in self?.endTurn() }
    }

    private func endTurn() {
        turnEndScheduled = false
        let actions = buffer.endTurn(turnActions)
        turnActions = []
        for action in actions {
            switch action {
            case .text(let text): onText?(text)
            case .key(let keyCode): onKey?(keyCode)
            }
        }
    }

    /// Something came in front without taking the keyboard: what was typed is for it, not the computer.
    private func keepsTyping() -> Bool {
        guard SessionKeyboardGate.isInFront(self) else {
            buffer.reset()
            resignFirstResponder()
            return false
        }
        return true
    }

    @objc private func dismissKeyboard() { _ = resignFirstResponder() }
}

private final class RemoteTextPosition: UITextPosition {
    nonisolated let offset: Int
    nonisolated init(_ offset: Int) { self.offset = offset }
    nonisolated override func isEqual(_ object: Any?) -> Bool { (object as? RemoteTextPosition)?.offset == offset }
    nonisolated override var hash: Int { offset.hashValue }
}

private final class RemoteTextRange: UITextRange {
    nonisolated let range: NSRange
    nonisolated init(_ range: NSRange) { self.range = range }
    override var start: UITextPosition { RemoteTextPosition(range.location) }
    override var end: UITextPosition { RemoteTextPosition(range.upperBound) }
    override var isEmpty: Bool { range.length == 0 }
    nonisolated override func isEqual(_ object: Any?) -> Bool { (object as? RemoteTextRange)?.range == range }
    nonisolated override var hash: Int { range.hashValue }
}

#if !os(visionOS)
/// Holds the session's SwiftUI key row as the keyboard's accessory view: clear, so the row's own
/// glass shows over the picture, and as tall as one row of keys.
final class KeyRowAccessory: UIView {
    let host: UIHostingController<AnyView>
    static let height: CGFloat = 52

    init(content: AnyView) {
        host = UIHostingController(rootView: content)
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: Self.height))
        autoresizingMask = [.flexibleWidth]
        backgroundColor = .clear
        host.view.backgroundColor = .clear
        host.sizingOptions = []
        host.view.frame = bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(host.view)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: Self.height) }
}
#endif
#endif
