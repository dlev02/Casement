#if canImport(UIKit)
import UIKit

/// The one rule for when the session may hold the keyboard: only while nothing is in front of it.
/// A sheet, a cover or an alert presented over the session (a pairing link's Add Computer, Edit
/// Computer, Settings, Info, Transfers) or App Lock's curtain owns the keyboard; the session must
/// neither take first responder back (its views ask again on every SwiftUI update and whenever a
/// hardware keyboard connects) nor send what is typed there. UIKit gives first responder back to
/// the session when the sheet closes, so the keyboard returns only if it was up before.
/// Both of the session's key catchers ask here: `RemoteKeyboardView` (the software keyboard) and
/// `RemoteInteractionView` (a hardware keyboard).
@MainActor
enum SessionKeyboardGate {
    /// Posted by the session's cover as something is presented over it: keys held on the computer
    /// are let go then, since their key-ups will go to what is in front.
    static let somethingCameInFront = Notification.Name("SessionKeyboardGate.somethingCameInFront")

    /// Whether `view` is in front: in the key window (App Lock's curtain takes key), with nothing
    /// presented over the view controller it belongs to, or one being dismissed.
    static func isInFront(_ view: UIView) -> Bool {
        guard let window = view.window, window.isKeyWindow else { return false }
        var responder: UIResponder? = view
        while let next = responder, !(next is UIViewController) { responder = next.next }
        guard var controller = responder as? UIViewController else { return true }
        while let parent = controller.parent { controller = parent }
        guard let presented = controller.presentedViewController else { return true }
        return presented.isBeingDismissed
    }
}
#endif
