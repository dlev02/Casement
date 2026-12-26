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
    @State private var iconData: [String: Data] = [:]
    @FocusState private var listFocused: Bool
    #else
    @State private var icons: [String: UIImage] = [:]
    @State private var iconData: [String: Data] = [:]
    #endif

    private var list: WindowList? { model.session.windowChoices }
    private var launchingApp: LaunchableApp? { model.session.launchingApp }
    private var hasAppsCapability: Bool { list?.apps != nil }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private var windowResults: [SharedWindow] {
        let text = trimmedQuery
        return (list?.windows ?? []).filter {
            text.isEmpty || $0.title.localizedCaseInsensitiveContains(text) || $0.app.localizedCaseInsensitiveContains(text)
        }
    }

    private var appResults: [LaunchableApp] {
        let text = trimmedQuery
        return (list?.apps ?? []).filter {
            text.isEmpty || $0.name.localizedCaseInsensitiveContains(text)
        }
    }

    private var hasAnyChoices: Bool {
        !(list?.windows.isEmpty ?? true) || !(list?.apps?.isEmpty ?? true)
    }

    private var hasMatchingResults: Bool {
        !windowResults.isEmpty || !appResults.isEmpty
    }

    var body: some View {
        #if os(macOS)
        macPicker
        #else
        NavigationStack {
            Group {
                if let launching = launchingApp {
                    launchingView(launching)
                } else {
                    List {
                        if let notice = model.session.windowLaunchNotice {
                            Section {
                                Label(notice, systemImage: "exclamationmark.circle.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if !windowResults.isEmpty {
                            if hasAppsCapability {
                                Section("Open Windows") {
                                    windowRows
                                }
                            } else {
                                windowRows
                            }
                        }
                        if !appResults.isEmpty {
                            Section("Apps") {
                                ForEach(appResults) { app in
                                    Button { model.session.launchApp(app) } label: {
                                        appRow(app)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("windows.launchApp")
                                    .onAppear { model.session.requestWindowIcon(app.iconID) }
                                }
                            }
                        }
                    }
                    .overlay { emptyState }
                    .searchable(text: $query, prompt: hasAppsCapability ? "Search windows and apps" : "Search windows")
                }
            }
            #if os(visionOS)
            .navigationTitle("Open a Window on \(model.device.name)")
            #else
            .navigationTitle("Open a Window")
            .navigationSubtitle(model.device.name)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { model.disconnect() }
                }
                ToolbarItem(placement: .primaryAction) { refresh }
            }
            .onChange(of: list, initial: true) { _, _ in syncIcons() }
            .onChange(of: model.session.windowAppIcons) { _, _ in syncIcons() }
        }
        #endif
    }

    private var refresh: some View {
        Button { model.session.refreshWindows() } label: {
            Label("Refresh Windows", systemImage: "arrow.clockwise")
        }
        .labelStyle(.iconOnly)
        .accessibilityIdentifier("windows.refresh")
        .disabled(list == nil || launchingApp != nil)
    }

    // Decode each app icon once per list (reusing unchanged entries and pruning removed ones)
    // rather than decoding PNG data on every search keystroke or row re-render.
    private func syncIcons() {
        var incoming = list?.icons ?? [:]
        for (key, data) in model.session.windowAppIcons where incoming[key] == nil {
            incoming[key] = data
        }
        #if os(macOS)
        var nextIcons: [String: NSImage] = [:]
        var nextData: [String: Data] = [:]
        nextIcons.reserveCapacity(incoming.count)
        nextData.reserveCapacity(incoming.count)
        for (key, data) in incoming {
            if iconData[key] == data, let cached = icons[key] {
                nextIcons[key] = cached
                nextData[key] = data
            } else if let decoded = NSImage(data: data) {
                nextIcons[key] = decoded
                nextData[key] = data
            }
        }
        icons = nextIcons
        iconData = nextData
        #else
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
        #endif
    }

    #if os(macOS)
    private var allSelectionIDs: [UUID] {
        windowResults.map(\.id) + appResults.map(\.id)
    }

    private var canOpen: Bool {
        launchingApp == nil && allSelectionIDs.contains { $0 == selection }
    }
    #endif

    private func openSelection() {
        guard launchingApp == nil, let selection else { return }
        if let window = windowResults.first(where: { $0.id == selection }) {
            model.session.chooseWindow(window)
        } else if let app = appResults.first(where: { $0.id == selection }) {
            model.session.launchApp(app)
        }
    }

    #if !os(macOS)
    private var windowRows: some View {
        ForEach(windowResults) { item in
            Button { model.session.chooseWindow(item) } label: {
                row(item)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("windows.choose")
        }
    }

    @ViewBuilder private var emptyState: some View {
        if list == nil {
            ProgressView("Finding windows…")
        } else if !hasAnyChoices {
            ContentUnavailableView("No Windows Available", systemImage: "macwindow",
                                   description: Text("Open a window on \(model.device.name), then refresh."))
        } else if !hasMatchingResults {
            ContentUnavailableView.search(text: query)
        }
    }

    private func launchingView(_ app: LaunchableApp) -> some View {
        VStack(spacing: 14) {
            Group {
                if let icon = icons[app.iconID] {
                    Image(uiImage: icon).resizable()
                } else {
                    Image(systemName: "app.dashed")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                }
            }
            .scaledToFit()
            .frame(width: 56, height: 56)
            .accessibilityHidden(true)
            ProgressView()
            Text("Opening \(app.name)…")
                .font(.headline)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    private func appRow(_ app: LaunchableApp) -> some View {
        HStack(spacing: 12) {
            Group {
                if let icon = icons[app.iconID] {
                    Image(uiImage: icon).resizable()
                } else { appFallback }
            }
            .scaledToFit()
            .frame(width: 38, height: 38)
            .accessibilityHidden(true)
            Text(verbatim: app.name)
                .font(.body.weight(.medium))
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

    private var appFallback: some View {
        Image(systemName: "app.dashed")
            .font(.title2)
            .foregroundStyle(.secondary)
    }
    #endif
}

#if os(macOS)
// The Mac: the window's own title bar names the computer, the toolbar holds search, Refresh and
// Open, and the list keeps focus so arrows, Return, Escape and type-select work at once.
extension RemoteWindowPicker {
    fileprivate var macPicker: some View {
        Group {
            if let launching = launchingApp {
                VStack(spacing: 14) {
                    Group {
                        if let icon = icons[launching.iconID] {
                            Image(nsImage: icon)
                                .resizable()
                                .scaledToFit()
                                .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                        } else {
                            Image(systemName: "app.dashed")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 52, height: 52)
                    .accessibilityHidden(true)
                    ProgressView()
                    Text("Opening \(launching.name)…")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onExitCommand { model.disconnect() }
            } else {
                List(selection: $selection) {
                    if let notice = model.session.windowLaunchNotice {
                        Label(notice, systemImage: "exclamationmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .listRowSeparator(.hidden)
                    }
                    if !windowResults.isEmpty {
                        if hasAppsCapability {
                            Section("Open Windows") { macWindowRows }
                        } else {
                            macWindowRows
                        }
                    }
                    if !appResults.isEmpty {
                        Section("Apps") {
                            ForEach(appResults) { app in
                                MacAppChoiceRow(app: app, icon: icons[app.iconID])
                                    .tag(app.id)
                                    .listRowSeparator(.hidden)
                                    .typeSelectEquivalent(app.name)
                                    .onAppear { model.session.requestWindowIcon(app.iconID) }
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .focused($listFocused)
                .accessibilityIdentifier("windows.list")
                .contextMenu(forSelectionType: UUID.self) { ids in
                    if let item = windowResults.first(where: { ids.contains($0.id) }) {
                        Button("Open Window", systemImage: "macwindow") { model.session.chooseWindow(item) }
                    } else if let app = appResults.first(where: { ids.contains($0.id) }) {
                        Button("Open App", systemImage: "arrow.up.forward.app") { model.session.launchApp(app) }
                    }
                } primaryAction: { ids in
                    if let item = windowResults.first(where: { ids.contains($0.id) }) {
                        model.session.chooseWindow(item)
                    } else if let app = appResults.first(where: { ids.contains($0.id) }) {
                        model.session.launchApp(app)
                    }
                }
                .onKeyPress(.return) {
                    openSelection()
                    return .handled
                }
                .onExitCommand { model.disconnect() }
                .overlay { macEmptyState }
                .onAppear { listFocused = true }
            }
        }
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
        .onChange(of: allSelectionIDs, initial: true) { _, ids in
            if !ids.contains(where: { $0 == selection }) { selection = ids.first }
        }
        .onChange(of: list, initial: true) { _, _ in syncIcons() }
        .onChange(of: model.session.windowAppIcons) { _, _ in syncIcons() }
    }

    private var macWindowRows: some View {
        ForEach(windowResults) { item in
            MacWindowChoiceRow(item: item, icon: icons[item.iconID])
                .tag(item.id)
                .listRowSeparator(.hidden)
                .typeSelectEquivalent(item.title.isEmpty ? item.app : item.title)
        }
    }

    @ViewBuilder private var macEmptyState: some View {
        if list == nil {
            ProgressView()
        } else if !hasAnyChoices {
            ContentUnavailableView {
                Label("No Windows on \(model.device.name)", systemImage: "macwindow")
            } actions: {
                Button("Refresh") { model.session.refreshWindows() }
                    .buttonStyle(.onCard)
            }
        } else if !hasMatchingResults {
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

private struct MacAppChoiceRow: View {
    let app: LaunchableApp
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
                    Image(systemName: "app.dashed")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 30, height: 30)
            .accessibilityHidden(true)
            Text(verbatim: app.name)
                .fontWeight(.medium)
                .layoutPriority(1)
            Spacer(minLength: 4)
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
