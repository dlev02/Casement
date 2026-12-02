#if os(iOS)
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import VantageCore
import os

extension View {
    /// Multi-select Photos library picker for sending photos, screenshots and videos through
    /// `FileTransferController`'s temporary outbox copy path.
    func photoTransferPicker(isPresented: Binding<Bool>, files: @escaping () -> FileTransferController?) -> some View {
        modifier(PhotoTransferPickerModifier(isPresented: isPresented, files: files))
    }
}

private struct PhotoTransferPickerModifier: ViewModifier {
    @Binding var isPresented: Bool
    let files: () -> FileTransferController?
    @State private var selection: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $isPresented, selection: $selection, matching: .any(of: [.images, .videos]),
                          preferredItemEncoding: .current)
            .onChange(of: selection) { _, items in
                guard !items.isEmpty else { return }
                selection = []
                guard let target = files() else { return }
                Self.export(items, to: target)
            }
    }

    /// Exports each picked asset to a temporary outbox file off the main actor and queues it as
    /// soon as it lands, so large batches and videos start sending immediately without holding
    /// media in memory.
    private static func export(_ items: [PhotosPickerItem], to target: FileTransferController) {
        let total = items.count
        let log = Log(.files)
        Task.detached(priority: .userInitiated) {
            for (offset, item) in items.enumerated() {
                let started = ContinuousClock.now
                do {
                    guard let picked = try await item.loadTransferable(type: PickedMediaFile.self) else {
                        log.error("picked photo item \(offset + 1) of \(total) had no transferable file")
                        continue
                    }
                    let cleanName = FileTransferController.photoTransferName(
                        for: picked.outboxURL.lastPathComponent,
                        types: item.supportedContentTypes,
                        index: offset + 1,
                        total: total
                    )
                    let finalURL = Self.renameIfNeeded(picked.outboxURL, to: cleanName)
                    let elapsed = ContinuousClock.now - started
                    let millis = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
                    log.info("prepared photo item \(offset + 1) of \(total) in \(millis) ms")
                    await MainActor.run { target.sendOutboxCopy(finalURL) }
                } catch {
                    let elapsed = ContinuousClock.now - started
                    let millis = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
                    log.error("couldn't export picked photo item \(offset + 1) of \(total) after \(millis) ms: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    private nonisolated static func renameIfNeeded(_ url: URL, to name: String) -> URL {
        guard url.lastPathComponent != name else { return url }
        let renamed = url.deletingLastPathComponent().appending(path: name, directoryHint: .notDirectory)
        do {
            try FileManager.default.moveItem(at: url, to: renamed)
            return renamed
        } catch {
            Log(.files).error("couldn't rename exported photo to clean name: \(error.localizedDescription, privacy: .public)")
            return url
        }
    }
}

/// Copies a picked photo or video on disk into `FileTransferController.outboxDirectory` while the
/// temporary file from PhotosUI is live, keeping videos out of memory and preserving original format.
private struct PickedMediaFile: Transferable, Sendable {
    let outboxURL: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            PickedMediaFile(outboxURL: try FileTransferController.copyToOutbox(received.file))
        }
        FileRepresentation(importedContentType: .image) { received in
            PickedMediaFile(outboxURL: try FileTransferController.copyToOutbox(received.file))
        }
        FileRepresentation(importedContentType: .data) { received in
            PickedMediaFile(outboxURL: try FileTransferController.copyToOutbox(received.file))
        }
    }
}

/// Compact popover anchored to the control strip's Send Files button on iPhone and iPad: chooses
/// between Files and Photos (and Transfers once files have moved), avoiding a system `Menu` which
/// raises iOS's software keyboard in a session.
struct SendSourcePopover: View {
    let hasTransfers: Bool
    let onChooseFiles: () -> Void
    let onChoosePhotos: () -> Void
    let onShowTransfers: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row("Choose Files…", symbol: StripItem.sendFile.symbol, identifier: "session.sendSource.files", action: onChooseFiles)
            Divider()
            row("Choose Photos…", symbol: "photo.on.rectangle", identifier: "session.sendSource.photos", action: onChoosePhotos)
            if hasTransfers {
                Divider()
                row("Transfers…", symbol: "arrow.up.arrow.down", identifier: "session.sendSource.transfers", action: onShowTransfers)
            }
        }
        .padding(.vertical, 6)
        .frame(minWidth: 210)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ title: String, symbol: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.body)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }
}
#endif
