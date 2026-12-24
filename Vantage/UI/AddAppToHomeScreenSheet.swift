#if os(iOS)
import CoreTransferable
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Adds a pinned Mac app to the Home Screen or iPad Dock with its own icon, through the
/// "Open Pinned App" action in Shortcuts. Each step holds the button that does it.
struct AddAppToHomeScreenSheet: View {
    let pin: PinnedMacApp
    /// Asks the connected computer for the full-size icon; false when it can't be asked.
    var requestSharpIcon: () -> Bool = { false }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private let pins = PinnedAppsStore.shared
    @State private var isAwaitingSharpIcon = false
    /// The whole sheet at its content's height, bars included.
    @State private var fittedHeight: CGFloat = 440

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    VStack(spacing: 12) {
                        MacAppIcon(artwork: pins.artwork(for: pin.id), size: 88)
                        VStack(spacing: 4) {
                            Text(pin.appName)
                                .font(.title2.weight(.semibold))
                            if pins.pins.spanSeveralComputers {
                                Text("on \(pin.deviceName)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .multilineTextAlignment(.center)
                    }
                    steps
                }
                .padding(20)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                // An iPad's form is the whole sheet; an iPhone's detent leaves out the bottom safe area.
                geometry.contentSize.height + geometry.contentInsets.top + (isPad ? geometry.contentInsets.bottom : 0)
            } action: { _, height in
                fittedHeight = height
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Add to Home Screen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .modifier(FittedSheet(height: fittedHeight, isPad: isPad))
        .task(id: pin.id) {
            // Save waits a moment for the sharp icon, never for a computer that doesn't answer.
            guard pins.needsSharpIcon(for: pin.id), requestSharpIcon() else { return }
            isAwaitingSharpIcon = true
            try? await Task.sleep(for: .seconds(3))
            isAwaitingSharpIcon = false
        }
    }

    // MARK: Steps

    private var steps: some View {
        VStack(alignment: .leading, spacing: 16) {
            step(1, "Save the icon") { saveButton }
            step(2, "In Shortcuts, add “Open Pinned App” and choose \(pin.appName)") {
                Button {
                    if let url = URL(string: "shortcuts://create-shortcut") { UIApplication.shared.open(url) }
                } label: {
                    buttonLabel("Open")
                }
                .accessibilityLabel("Open Shortcuts")
                .accessibilityIdentifier("addToHomeScreen.openShortcuts")
                .modifier(StepButton())
            }
            step(3, isPad ? "Share → Add to Home Screen, choose the saved icon, then drag it into your Dock"
                          : "Share → Add to Home Screen, then choose the saved icon") { EmptyView() }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 20, style: .continuous))
    }

    @ViewBuilder private var saveButton: some View {
        if let png = pins.iconPNG(for: pin.id), let artwork = pins.artwork(for: pin.id) {
            ShareLink(item: HomeScreenIconFile(iconPNG: png, appName: pin.appName),
                      preview: SharePreview(pin.appName, image: Image(decorative: artwork.image, scale: 1))) {
                buttonLabel("Save")
            }
            .disabled(isAwaitingSharpIcon && pins.needsSharpIcon(for: pin.id))
            .accessibilityLabel("Save Icon")
            .accessibilityIdentifier("addToHomeScreen.saveIcon")
            .modifier(StepButton())
        } else {
            Button {} label: { buttonLabel("Save") }
                .disabled(true)
                .accessibilityLabel("Save Icon")
                .modifier(StepButton())
        }
    }

    private func buttonLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .fontWeight(.medium)
            .lineLimit(1)
            .frame(minWidth: 52)
    }

    private func step(_ number: Int, _ text: LocalizedStringKey, @ViewBuilder action: () -> some View) -> some View {
        let isStacked = dynamicTypeSize.isAccessibilitySize
        let layout = isStacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("\(number)")
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(6)
                    .frame(minWidth: 26, minHeight: 26)
                    .background(Color(uiColor: .tertiarySystemFill), in: .circle)
                Text(text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            if !isStacked { Spacer(minLength: 0) }
            action()
        }
        .frame(minHeight: 34)
    }
}

/// Both step buttons: the same capsule, on a fill that shows against the card in light and dark.
private struct StepButton: ViewModifier {
    func body(content: Content) -> some View {
        content
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(Color.accentColor)
            .background(Color(uiColor: .tertiarySystemGroupedBackground), in: .capsule)
    }
}

/// The sheet as tall as its content: a fitted form on iPad, a measured detent on iPhone.
private struct FittedSheet: ViewModifier {
    let height: CGFloat
    let isPad: Bool

    func body(content: Content) -> some View {
        if isPad {
            content
                .frame(idealHeight: height)
                .presentationSizing(.form.fitted(horizontal: false, vertical: true))
        } else {
            content.presentationDetents([.height(height), .large])
        }
    }
}

/// The Home Screen version of the icon as "⟨app⟩.png", made when the share sheet asks for it.
private nonisolated struct HomeScreenIconFile: Transferable {
    let iconPNG: Data
    let appName: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .png) { icon in
            guard let png = MacAppIconArtwork.homeScreenPNG(from: icon.iconPNG) else { throw CocoaError(.fileWriteUnknown) }
            let folder = FileManager.default.temporaryDirectory.appending(path: "Home Screen Icon", directoryHint: .isDirectory)
            try? FileManager.default.removeItem(at: folder) // the last one shared
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appending(path: MacAppIconArtwork.fileName(for: icon.appName))
            try png.write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
        .suggestedFileName { MacAppIconArtwork.fileName(for: $0.appName) }
    }
}
#endif
