#if os(iOS)
import SwiftUI
import UIKit

/// Guides adding a pinned Mac app to the Home Screen and iPad Dock using its real Mac icon
/// and the "Open Mac App" Shortcut action.
struct AddAppToHomeScreenSheet: View {
    let pin: PinnedMacApp
    @Environment(\.dismiss) private var dismiss
    private let pins = PinnedAppsStore.shared

    private var iconPNG: Data? {
        _ = pins.iconRevision
        return pins.iconPNG(for: pin.id)
    }

    private var shareImage: Image? {
        guard let iconPNG, let uiImage = UIImage(data: iconPNG) else { return nil }
        return Image(uiImage: uiImage)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    VStack(spacing: 12) {
                        iconView
                        VStack(spacing: 4) {
                            Text(pin.appName)
                                .font(.title2.weight(.semibold))
                            Text("on \(pin.deviceName)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 12)

                    HStack(spacing: 12) {
                        if let shareImage {
                            ShareLink(item: shareImage, preview: SharePreview(pin.appName, image: shareImage)) {
                                Label("Save Icon", systemImage: "square.and.arrow.down")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                        }
                        Button {
                            if let url = URL(string: "shortcuts://create-shortcut") {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Label("Open Shortcuts", systemImage: "app.connected.to.app.below.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .prominentFill()
                        .controlSize(.large)
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        stepRow(number: 1, text: "Save the icon above, then open Shortcuts.")
                        stepRow(number: 2, text: "Add “Open Mac App” and pick \(pin.appName).")
                        stepRow(number: 3, text: "Tap Share → Add to Home Screen, choose the saved icon, and drag it into your Dock.")
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 20, style: .continuous))
                }
                .padding(20)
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
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder private var iconView: some View {
        if let iconPNG, let uiImage = UIImage(data: iconPNG) {
            Image(uiImage: uiImage)
                .resizable()
                .scaledToFit()
                .frame(width: 96, height: 96)
                .clipShape(.rect(cornerRadius: 22, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        } else {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.accentColor.opacity(0.15))
                .frame(width: 96, height: 96)
                .overlay {
                    Image(systemName: "app.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(Color.accentColor)
                }
        }
    }

    private func stepRow(number: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.footnote.weight(.bold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(Color.accentColor, in: .circle)
                .accessibilityHidden(true)
            Text(text)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
#endif
