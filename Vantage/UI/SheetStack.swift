import SwiftUI

/// A sheet's title and navigation, the native way on each platform.
///
/// On iPhone, iPad and Vision Pro it's a navigation stack with the title in its bar, and the
/// sheet's buttons go in that bar through `.toolbar` as before.
///
/// On the Mac, a navigation stack in a sheet keeps room for a Back button even at its root, which
/// pushed every sheet's title in past the form below it. So the title is a header of the sheet's
/// own, lined up with a grouped form's section headers, with `accessory` (Refresh, Send Files…)
/// on its trailing edge; Cancel, Done and the like stay `.cancellationAction` and
/// `.confirmationAction` toolbar items, which macOS puts in the sheet's footer. Nothing pushes
/// inside a Mac sheet: a screen another platform would push comes up as a sheet of its own.
struct SheetStack<Content: View, Accessory: View>: View {
    private let title: Text
    private let subtitle: String?
    private let accessory: Accessory
    private let content: Content

    init(_ title: LocalizedStringKey, subtitle: String? = nil,
         @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = Text(title)
        self.subtitle = subtitle
        self.accessory = accessory()
        self.content = content()
    }

    init(verbatim title: String, subtitle: String? = nil,
         @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = Text(verbatim: title)
        self.subtitle = subtitle
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            MacSheetHeader(title: title, subtitle: subtitle) { accessory }
            content
                .navigationTitle(title)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #else
        NavigationStack {
            content.navigationTitle(title)
        }
        #endif
    }
}

extension SheetStack where Accessory == EmptyView {
    init(_ title: LocalizedStringKey, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title, subtitle: subtitle, accessory: { EmptyView() }, content: content)
    }

    init(verbatim title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(verbatim: title, subtitle: subtitle, accessory: { EmptyView() }, content: content)
    }
}

#if os(macOS)
/// A Mac sheet's title, where a grouped form's section headers start (20 pt to the cards, 10 more
/// to their text), and what acts on the whole sheet on the trailing edge, over the cards' edge.
struct MacSheetHeader<Accessory: View>: View {
    let title: Text
    var subtitle: String?
    @ViewBuilder var accessory: Accessory

    /// Where a grouped form's section headers and row text start.
    static var leadingInset: CGFloat { 30 }
    /// Where a grouped form's cards end.
    static var trailingInset: CGFloat { 20 }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                title
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 12)
            accessory
        }
        .frame(minHeight: 28)
        .padding(.leading, Self.leadingInset)
        .padding(.trailing, Self.trailingInset)
        .padding(.top, 18)
        .padding(.bottom, 2)
    }
}
#endif
