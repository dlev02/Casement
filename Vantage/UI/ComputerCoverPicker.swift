import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Chooses what a computer's card, row and Info page show in the picture's place
/// (`ComputerCover`): its last screen, a photo from this device, or one of Casement's drawn
/// covers, in its own colours or the accent's. Nothing changes until Done; a photo is kept only
/// while it is the cover, so choosing another deletes it (`ComputerCoverStore`).
struct ComputerCoverPicker: View {
    let device: SavedDevice
    @Environment(DeviceStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ComputerCover = .lastScreen
    /// Kept across presets, so trying another doesn't drop the tint.
    @State private var tinted = false
    /// A photo picked here and made small, saved on Done.
    @State private var newPhoto: (data: Data, image: CGImage)?
    @State private var photoItem: PhotosPickerItem?
    @State private var choosingPhoto = false
    @State private var choosingFile = false
    @State private var preparing = false
    @State private var problem: String?
    @State private var filled = false
    private let covers = ComputerCoverStore.shared

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    preview
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                }
                Section {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 12)], spacing: 14) {
                        option(String(localized: "Last Screen"), selected: draft == .lastScreen) {
                            LastScreenThumbnail(device: device, cornerRadius: Self.tileRadius, glyphSize: 20, coverOverride: .lastScreen)
                        } action: { draft = .lastScreen }
                        option(String(localized: "Photo"), selected: draft == .customPhoto) {
                            photoTile
                        } action: {
                            if hasPhoto { draft = .customPhoto } else { choosingPhoto = true }
                        }
                        .accessibilityIdentifier("cover.photo")
                        ForEach(CoverPreset.all) { preset in
                            option(preset.name, selected: draft.preset == preset) {
                                CoverArtwork(preset: preset, tinted: tinted)
                                    .aspectRatio(LastScreenThumbnail<EmptyView>.aspectRatio, contentMode: .fit)
                                    .clipShape(.rect(cornerRadius: Self.tileRadius, style: .continuous))
                            } action: { draft = .preset(id: preset.id, useAccentTint: tinted) }
                            .accessibilityIdentifier("cover.\(preset.id)")
                        }
                    }
                    .padding(.vertical, 6)
                    if draft.preset != nil {
                        Toggle("Tint with Accent Color", isOn: $tinted)
                            .accessibilityIdentifier("cover.tint")
                    }
                }
                Section {
                    Button { choosingPhoto = true } label: { Label("Choose Photo…", systemImage: "photo.on.rectangle") }
                    Button { choosingFile = true } label: { Label("Choose File…", systemImage: "folder") }
                    if preparing {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Preparing…").foregroundStyle(.secondary)
                        }
                    }
                    if let problem {
                        Text(problem).foregroundStyle(.orange)
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            #endif
            .navigationTitle("Cover")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { save() }.disabled(preparing)
                }
            }
            .onAppear(perform: fill)
            .onChange(of: tinted) { _, on in
                if case .preset(let id, _) = draft { draft = .preset(id: id, useAccentTint: on) }
            }
            .photosPicker(isPresented: $choosingPhoto, selection: $photoItem, matching: .images, preferredItemEncoding: .compatible)
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                photoItem = nil
                prepare { try? await item.loadTransferable(type: Data.self) }
            }
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.image]) { result in
                guard case .success(let url) = result else { return }
                preparing = true
                problem = nil
                Task {
                    let scoped = url.startAccessingSecurityScopedResource()
                    let prepared = await ComputerCoverStore.prepare(url: url)
                    if scoped { url.stopAccessingSecurityScopedResource() }
                    use(prepared)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 520, minHeight: 560, idealHeight: 680)
        #endif
    }

    private static let tileRadius: CGFloat = 10

    /// The card as it will look.
    private var preview: some View {
        VStack(alignment: .leading, spacing: 10) {
            LastScreenThumbnail(device: device, cornerRadius: 12, glyphSize: 34, coverOverride: draft, photoOverride: newPhoto?.image)
            DeviceNameLine(device: device, maxLines: 2)
                .padding(.horizontal, 6)
        }
        .padding(8)
        .padding(.bottom, 6)
        .frame(maxWidth: 320)
        #if os(visionOS)
        .platformGlass(in: .rect(cornerRadius: 20))
        #else
        .background(Color.computerCardBackground, in: .rect(cornerRadius: 20, style: .continuous))
        #endif
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Preview: \(device.name), \(draft.label)"))
    }

    /// The photo when there is one, otherwise a frame asking for one.
    @ViewBuilder private var photoTile: some View {
        if hasPhoto {
            LastScreenThumbnail(device: device, cornerRadius: Self.tileRadius, glyphSize: 20, coverOverride: .customPhoto,
                                photoOverride: newPhoto?.image)
        } else {
            RoundedRectangle(cornerRadius: Self.tileRadius, style: .continuous)
                .fill(.fill.tertiary)
                .aspectRatio(LastScreenThumbnail<EmptyView>.aspectRatio, contentMode: .fit)
                .overlay {
                    Image(systemName: "photo.badge.plus")
                        .font(.title3)
                        .foregroundStyle(.tint)
                }
        }
    }

    private func option<Art: View>(_ title: String, selected: Bool, @ViewBuilder art: () -> Art,
                                   action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                art()
                    .overlay {
                        RoundedRectangle(cornerRadius: Self.tileRadius + 3, style: .continuous)
                            .strokeBorder(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), lineWidth: 2.5)
                            .padding(-4)
                    }
                    .padding(4)
                Text(title)
                    .font(.caption.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private var hasPhoto: Bool { newPhoto != nil || covers.hasPhoto(device.id) }

    private func fill() {
        guard !filled else { return }
        filled = true
        let saved = store.devices.first { $0.id == device.id }?.cover ?? device.cover ?? .lastScreen
        draft = saved
        tinted = saved.usesAccentTint
    }

    private func prepare(_ load: @escaping () async -> Data?) {
        preparing = true
        problem = nil
        Task {
            guard let data = await load() else { return use(nil) }
            use(await ComputerCoverStore.prepare(data: data))
        }
    }

    private func use(_ prepared: (data: Data, image: CGImage)?) {
        preparing = false
        guard let prepared else {
            problem = String(localized: "Couldn't use that picture. Choose another one.")
            return
        }
        newPhoto = prepared
        draft = .customPhoto
    }

    private func save() {
        if draft == .customPhoto, let newPhoto {
            guard covers.save(newPhoto.data, for: device.id) else {
                problem = String(localized: "Couldn't keep that photo. Check that \(LocalDevice.this) has space, then try again.")
                return
            }
        } else if draft != .customPhoto, covers.hasPhoto(device.id) {
            covers.remove(device.id) // a photo is kept only while it's the cover
        }
        store.setCover(draft, for: device.id)
        dismiss()
    }
}
