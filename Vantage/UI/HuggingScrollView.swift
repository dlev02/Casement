import SwiftUI

/// A vertical scroll view as tall as its content while that fits, and as tall as the room it's
/// given (scrolling inside it) once it doesn't. It is always the same scroll view: the
/// `ViewThatFits { content; ScrollView { content } }` it replaces swapped one copy of the content
/// for the other whenever the height crossed the room's, so a section folding open or shut
/// mid-animation tore the old copy down and dropped the new one in at its final place (the session
/// panel's Connection details flew up as they closed).
struct HuggingScrollView<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HuggingLayout {
            ScrollView { content }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.hidden)
        }
    }
}

/// Lays its one subview out at its ideal height, capped at the height offered. A scroll view's
/// ideal height is its content's, so this hugs the content until the room runs out, and a change
/// of height animates as an ordinary change of frame.
private struct HuggingLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let ideal = subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let height = min(ideal.height, proposal.height ?? ideal.height)
        return CGSize(width: proposal.width ?? ideal.width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
