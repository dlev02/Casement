import SwiftUI
import VantageCore

/// Each choice is a session-local handle. The Mac sends an app icon, never a preview of a
/// document someone hasn't picked. Refreshing invalidates the old choices on both ends.
struct RemoteWindowPicker: View {
    let model: ScreenSessionModel
    @State private var query = ""
    @State private var selection: UUID?

    private var list: WindowList? { model.session.windowChoices }
    private var results: [SharedWindow] {
        let text = query.trimmingCharacters(in: .whitespaces)
        return (list?.windows ?? []).filter {
            text.isEmpty || $0.title.localizedCaseInsensitiveContains(text) || $0.app.localizedCaseInsensitiveContains(text)
        }
    }

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            HStack {
                TextField("Search apps and windows", text: $query)
                    .textFieldStyle(.roundedBorder)
                refresh
            }
            .padding(16)
            Divider()
            List(results, selection: $selection) { item in
                row(item)
                    .tag(item.id)
            }
            .listStyle(.inset)
            .onSubmit { openSelection() }
            .contextMenu(forSelectionType: UUID.self) { ids in
                if let item = results.first(where: { ids.contains($0.id) }) {
                    Button("Open Window") { model.session.chooseWindow(item) }
                }
            } primaryAction: { ids in
                if let item = results.first(where: { ids.contains($0.id) }) { model.session.chooseWindow(item) }
            }
            .overlay { emptyState }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.disconnect() }
                    .keyboardShortcut(.cancelAction)
                Button("Open") { openSelection() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!results.contains { $0.id == selection })
                    .accessibilityIdentifier("windows.open")
            }
            .padding(16)
        }
        .background(.background)
        .onChange(of: results.map(\.id), initial: true) { _, ids in
            if !ids.contains(where: { $0 == selection }) { selection = ids.first }
        }
        #else
        NavigationStack {
            List(results) { item in
                Button { model.session.chooseWindow(item) } label: {
                    row(item)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("windows.choose")
            }
            .overlay { emptyState }
            #if os(visionOS)
            .navigationTitle("Open a Window on \(model.device.name)")
            #else
            .navigationTitle("Open a Window")
            .navigationSubtitle(model.device.name)
            #endif
            .searchable(text: $query, prompt: "Search windows")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { model.disconnect() }
                }
                ToolbarItem(placement: .primaryAction) { refresh }
            }
        }
        #endif
    }

    private var refresh: some View {
        Button { model.session.refreshWindows() } label: {
            Label("Refresh Windows", systemImage: "arrow.clockwise")
        }
        .labelStyle(.iconOnly)
        .accessibilityIdentifier("windows.refresh")
        .disabled(list == nil)
    }

    private func openSelection() {
        guard let window = results.first(where: { $0.id == selection }) else { return }
        model.session.chooseWindow(window)
    }

    @ViewBuilder private var emptyState: some View {
        if list == nil {
            ProgressView("Finding windows…")
        } else if list?.windows.isEmpty == true {
            ContentUnavailableView("No Windows Available", systemImage: "macwindow",
                                   description: Text("Open a window on \(model.device.name), then refresh."))
        } else if results.isEmpty {
            ContentUnavailableView.search(text: query)
        }
    }

    private func row(_ item: SharedWindow) -> some View {
        HStack(spacing: 12) {
            Group {
                #if os(macOS)
                if let data = list?.icons[item.iconID], let icon = NSImage(data: data) {
                    Image(nsImage: icon).resizable()
                } else { fallback }
                #else
                if let data = list?.icons[item.iconID], let icon = UIImage(data: data) {
                    Image(uiImage: icon).resizable()
                } else { fallback }
                #endif
            }
            .scaledToFit()
            .frame(width: 38, height: 38)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.title.isEmpty ? item.app : item.title)
                    .font(.body.weight(.medium))
                if !item.title.isEmpty, item.title != item.app {
                    Text(verbatim: item.app)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var fallback: some View {
        Image(systemName: "macwindow")
            .font(.title)
            .foregroundStyle(.secondary)
    }
}
