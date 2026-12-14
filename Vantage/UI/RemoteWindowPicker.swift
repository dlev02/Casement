import SwiftUI
import VantageCore

/// Each choice is a session-local handle. The Mac sends an app icon, never a preview of a
/// document someone hasn't picked. Refreshing invalidates the old choices on both ends.
struct RemoteWindowPicker: View {
    let model: ScreenSessionModel
    @State private var query = ""
    @State private var selection: UUID?
    #if os(macOS)
    @State private var icons: [String: NSImage] = [:]
    @FocusState private var listFocused: Bool
    #else
    @State private var icons: [String: UIImage] = [:]
    @State private var iconData: [String: Data] = [:]
    #endif

    private var list: WindowList? { model.session.windowChoices }
    private var results: [SharedWindow] {
        let text = query.trimmingCharacters(in: .whitespaces)
        return (list?.windows ?? []).filter {
            text.isEmpty || $0.title.localizedCaseInsensitiveContains(text) || $0.app.localizedCaseInsensitiveContains(text)
        }
    }

    var body: some View {
        #if os(macOS)
        macPicker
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
            // Decode each app icon once per list (reusing unchanged entries and pruning removed ones)
            // rather than decoding PNG data on every search keystroke or row re-render.
            .onChange(of: list, initial: true) { _, newList in
                let incoming = newList?.icons ?? [:]
                var nextIcons: [String: UIImage] = [:]
                var nextData: [String: Data] = [:]
                nextIcons.reserveCapacity(incoming.count)
                nextData.reserveCapacity(incoming.count)
                for (key, data) in incoming {
                    if iconData[key] == data, let cached = icons[key] {
                        nextIcons[key] = cached
                        nextData[key] = data
                    } else if let decoded = UIImage(data: data) {
                        nextIcons[key] = decoded
                        nextData[key] = data
                    }
                }
                icons = nextIcons
                iconData = nextData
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

    #if os(macOS)
    private var canOpen: Bool { results.contains { $0.id == selection } }
    #endif

    private func openSelection() {
        guard let window = results.first(where: { $0.id == selection }) else { return }
        model.session.chooseWindow(window)
    }

    #if !os(macOS)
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
                if let icon = icons[item.iconID] {
                    Image(uiImage: icon).resizable()
                } else { fallback }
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
    #endif
}

#if os(macOS)
// The Mac: the window's own title bar names the computer, the toolbar holds search, Refresh and
// Open, and the list keeps focus so arrows, Return, Escape and type-select work at once.
extension RemoteWindowPicker {
    fileprivate var macPicker: some View {
        List(results, selection: $selection) { item in
            MacWindowChoiceRow(item: item, icon: icons[item.iconID])
                .tag(item.id)
                .listRowSeparator(.hidden)
                .typeSelectEquivalent(item.title.isEmpty ? item.app : item.title)
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .focused($listFocused)
        .accessibilityIdentifier("windows.list")
        .contextMenu(forSelectionType: UUID.self) { ids in
            if let item = results.first(where: { ids.contains($0.id) }) {
                Button("Open Window", systemImage: "macwindow") { model.session.chooseWindow(item) }
            }
        } primaryAction: { ids in
            if let item = results.first(where: { ids.contains($0.id) }) { model.session.chooseWindow(item) }
        }
        .onKeyPress(.return) {
            openSelection()
            return .handled
        }
        .onExitCommand { model.disconnect() }
        .overlay { macEmptyState }
        // A readable column in a wide session window; the list's own background stays clear.
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.windowBackground)
        .searchable(text: $query, placement: .toolbar, prompt: "Search")
        .onSubmit(of: .search) { openSelection() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                refresh
                    .help("Refresh")
                    .keyboardShortcut("r", modifiers: .command)
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Button("Open", action: openSelection)
                    .buttonStyle(.glassProminent)
                    .prominentFill()
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canOpen)
                    .accessibilityIdentifier("windows.open")
            }
        }
        .onChange(of: results.map(\.id), initial: true) { _, ids in
            if !ids.contains(where: { $0 == selection }) { selection = ids.first }
        }
        // Decoded once per list, not on every keystroke in the search field.
        .onChange(of: list, initial: true) { _, list in
            icons = (list?.icons ?? [:]).compactMapValues { NSImage(data: $0) }
        }
        .onAppear { listFocused = true }
    }

    @ViewBuilder private var macEmptyState: some View {
        if list == nil {
            ProgressView()
        } else if list?.windows.isEmpty == true {
            ContentUnavailableView {
                Label("No Windows on \(model.device.name)", systemImage: "macwindow")
            } actions: {
                Button("Refresh") { model.session.refreshWindows() }
                    .buttonStyle(.onCard)
            }
        } else if results.isEmpty {
            ContentUnavailableView.search(text: query)
        }
    }
}

/// The picker receives an app icon and title, never a document preview.
private struct MacWindowChoiceRow: View {
    let item: SharedWindow
    let icon: NSImage?

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let icon {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .shadow(color: .black.opacity(0.18), radius: 1.5, y: 1)
                } else {
                    Image(systemName: "macwindow")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 30, height: 30)
            .accessibilityHidden(true)
            Text(verbatim: item.title.isEmpty ? item.app : item.title)
                .fontWeight(.medium)
                .layoutPriority(1)
            Spacer(minLength: 4)
            if !item.title.isEmpty, item.title != item.app {
                Text(verbatim: item.app).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .padding(.vertical, 5)
        .padding(.horizontal, 4)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}
#endif
