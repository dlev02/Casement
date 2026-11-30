#if canImport(UIKit)
import SwiftUI
import UIKit

/// A text-input responder with no local buffer. Keeping hasText true lets Backspace reach the
/// remote Mac even when this view has never stored a character.
struct RemoteKeyboardField: UIViewRepresentable {
    @Binding var isPresented: Bool
    let onText: (String) -> Void
    let onKey: (UInt16) -> Void
    /// The row above an iPhone's keyboard (esc, the modifiers, the app keys); nil keeps a plain
    /// Done bar.
    var accessory: AnyView?

    func makeUIView(context: Context) -> RemoteKeyboardView { RemoteKeyboardView() }

    func updateUIView(_ view: RemoteKeyboardView, context: Context) {
        view.setAccessoryContent(accessory)
        view.onText = onText
        view.onKey = onKey
        view.onDismiss = { isPresented = false }
        if !isPresented { view.clearPendingDismiss() }
        view.wantsKeyboard = isPresented && !view.hasPendingDismiss
        if view.wantsKeyboard, view.window != nil, !view.isFirstResponder { view.becomeFirstResponder() }
        else if !isPresented, view.isFirstResponder { view.resignFirstResponder() }
    }

    static func dismantleUIView(_ view: RemoteKeyboardView, coordinator: ()) {
        view.prepareForRemoval()
        view.resignFirstResponder()
    }
}

final class RemoteKeyboardView: UIView, UIKeyInput {
    var onText: ((String) -> Void)?
    var onKey: ((UInt16) -> Void)?
    var onDismiss: (() -> Void)?
    var wantsKeyboard = false
    /// Set between UIKit resigning this view on a user hide (iPadOS's hide-keyboard key) and the
    /// async `onDismiss` flipping `isPresented`, so an intervening SwiftUI update can't raise it again.
    private(set) var hasPendingDismiss = false
    override var canBecomeFirstResponder: Bool { true }

    func clearPendingDismiss() { hasPendingDismiss = false }

    func prepareForRemoval() {
        wantsKeyboard = false
        hasPendingDismiss = false
        onDismiss = nil
    }

    /// Never over a sheet, cover or alert in front of the session (`SessionKeyboardGate`): this is
    /// asked again on every update of the session's view, and took the keyboard back from a field
    /// in a pairing link's Add Computer, so typing went to the computer.
    @discardableResult
    override func becomeFirstResponder() -> Bool {
        guard SessionKeyboardGate.isInFront(self) else { return false }
        return super.becomeFirstResponder()
    }

    /// When the person hides the keyboard through the system (iPadOS's hide-keyboard key or a swipe
    /// down), UIKit resigns this view without going through `isPresented`. Sync `isPresented` back
    /// to false so the next SwiftUI update (tapping Apps or any control on the strip) doesn't call
    /// `becomeFirstResponder()` and bring the keyboard back. Leave `isPresented` alone while a
    /// sheet or cover is in front (`!SessionKeyboardGate.isInFront(self)`) so UIKit still restores
    /// the keyboard when that sheet closes.
    @discardableResult
    override func resignFirstResponder() -> Bool {
        let wasWanted = wantsKeyboard
        let inFront = window != nil && SessionKeyboardGate.isInFront(self)
        let resigned = super.resignFirstResponder()
        if resigned, wasWanted, inFront {
            wantsKeyboard = false
            hasPendingDismiss = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.hasPendingDismiss else { return }
                self.hasPendingDismiss = false
                self.onDismiss?()
            }
        }
        return resigned
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, wantsKeyboard { becomeFirstResponder() }
    }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no

    override init(frame: CGRect) { super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    #if !os(visionOS) // no keyboard accessory views on visionOS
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

    func insertText(_ text: String) {
        guard keepsTyping() else { return }
        if text == "\n" || text == "\r" { onKey?(0x24) }
        else { onText?(text) }
    }

    func deleteBackward() {
        guard keepsTyping() else { return }
        onKey?(0x33)
    }

    /// Something came in front without taking the keyboard: what was typed is for it, not the computer.
    private func keepsTyping() -> Bool {
        guard SessionKeyboardGate.isInFront(self) else {
            resignFirstResponder()
            return false
        }
        return true
    }
    @objc private func dismissKeyboard() {
        wantsKeyboard = false
        hasPendingDismiss = false
        resignFirstResponder()
        onDismiss?()
    }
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
