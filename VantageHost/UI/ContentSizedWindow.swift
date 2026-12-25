import AppKit
import SwiftUI

extension NSWindow {
    /// A window that's always as big as its SwiftUI content, growing and shrinking with it.
    ///
    /// The content is rounded up to whole points: text can end on a half point on a Retina display,
    /// but a window can't. With the content under the title bar (`fullSizeContentView`), SwiftUI and
    /// AppKit then resize each other in one constraint pass until AppKit throws.
    static func sized<Content: View>(to content: Content, styleMask: StyleMask) -> NSWindow {
        let hosting = NSHostingController(rootView: WholePointSize { content })
        hosting.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = styleMask
        return window
    }
}

/// Its one subview, in a frame rounded up to whole points.
private struct WholePointSize: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(proposal) ?? .zero
        return CGSize(width: size.width.rounded(.up), height: size.height.rounded(.up))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: proposal)
    }
}
