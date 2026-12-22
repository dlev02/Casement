import SwiftUI

// What's New: the newest release in a sheet once after an update, and the whole update log in
// Settings › What's New (Help › What's New on a Mac). The words are in `Model/WhatsNew.swift`.

/// One release, shown over the list after an update.
///
/// On iPhone, iPad and Vision Pro its More rows push inside the sheet. A Mac sheet pushes nothing
/// (`SheetStack`): there they open the Mac's own What's New, Help and Report a Problem windows.
struct WhatsNewSheetView: View {
    let release: WhatsNewRelease
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            page
            Divider()
            HStack {
                Spacer()
                Button("Continue") { dismiss() }
                    .buttonStyle(.onCardProminent)
                    .prominentFill()
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("whatsNew.continue")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 560, height: 680)
        .background {
            // Escape closes it too; one button is enough to see.
            Button("Close") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
        #else
        NavigationStack {
            page
                .safeAreaBar(edge: .bottom, spacing: 0) { continueBar }
                .contentMargins(.top, 0, for: .scrollContent)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { dismiss() }
                            .accessibilityIdentifier("whatsNew.close")
                    }
                }
        }
        #endif
    }

    private var page: some View {
        SettingsContainer {
            Section {
                masthead
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            WhatsNewReleaseSections(release: release)
            WhatsNewClosingSections(showsUpdateLog: true)
        }
        .accessibilityIdentifier("whatsNew")
    }

    private var masthead: some View {
        VStack(spacing: 12) {
            CasementIconImage(size: 52)
            VStack(spacing: 6) {
                Text("What's New in Casement")
                    .font(.title2.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 8) {
                    Text(release.version)
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.tint)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 2)
                        .background(.tint.opacity(0.14), in: .capsule)
                        .accessibilityLabel("Version \(release.version)")
                    Text(release.dateLabel)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Text(release.subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    #if !os(macOS)
    private var continueBar: some View {
        Button { dismiss() } label: {
            Text("Continue").frame(maxWidth: .infinity)
        }
        .buttonStyle(.onCardProminent)
        .prominentFill()
        .controlSize(.large)
        .keyboardShortcut(.defaultAction)
        .frame(maxWidth: 460)
        .padding(.horizontal, 28)
        .padding(.top, 24)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        #if os(iOS)
        // The rows fade out under the button instead of showing again below it.
        .background {
            LinearGradient(stops: [.init(color: Color(uiColor: .systemGroupedBackground).opacity(0), location: 0),
                                   .init(color: Color(uiColor: .systemGroupedBackground), location: 0.45)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
        #endif
        .accessibilityIdentifier("whatsNew.continue")
    }
    #endif
}

/// Every release, newest first.
struct UpdateLogView: View {
    var body: some View {
        SettingsContainer {
            ForEach(WhatsNewCatalog.releases) { release in
                Section {
                    WhatsNewReleaseHeading(release: release)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                WhatsNewReleaseSections(release: release)
            }
            WhatsNewClosingSections(showsUpdateLog: false)
        }
        .navigationTitle("What's New")
        .accessibilityIdentifier("updateLog")
    }
}

/// A release's version, date, name and summary in the update log.
private struct WhatsNewReleaseHeading: View {
    let release: WhatsNewRelease

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(release.version)
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.tint)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(.tint.opacity(0.14), in: .capsule)
                    .accessibilityLabel("Version \(release.version)")
                Text(release.dateLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Text(release.title)
                .font(.title2.weight(.bold))
            Text(release.subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// New, Improved and Fixed, with the entries this platform has.
private struct WhatsNewReleaseSections: View {
    let release: WhatsNewRelease

    var body: some View {
        ForEach(release.visibleSections()) { section in
            Section {
                ForEach(section.entries) { entry in
                    WhatsNewEntryRow(entry: entry, color: section.kind.color)
                }
            } header: {
                WhatsNewSectionHeader(kind: section.kind)
            }
        }
    }
}

private struct WhatsNewSectionHeader: View {
    let kind: WhatsNewSectionKind

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(kind.color)
                .frame(width: 7, height: 7)
            Text(kind.title)
                .font(.footnote.weight(.semibold))
                .textCase(.uppercase)
                .tracking(0.8)
                .foregroundStyle(Color.secondary) // a header is dimmed already; `.secondary` dims it twice
                .fixedSize()
            Rectangle()
                .fill(.separator)
                .frame(height: 0.5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(kind.title)
        .accessibilityAddTraits(.isHeader)
    }
}

private struct WhatsNewEntryRow: View {
    let entry: WhatsNewEntry
    let color: Color
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title3) private var glyphWidth: CGFloat = 30

    var body: some View {
        // Beside the words, or above them at the accessibility sizes, as Settings' rows do.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        layout {
            Image(systemName: entry.symbolName)
                .font(.title3)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(color)
                .frame(width: typeSize.isAccessibilitySize ? nil : glyphWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title)
                    .font(.headline)
                Text(entry.detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let credit = entry.credit {
                    creditLine(credit)
                        .font(.caption)
                        .padding(.top, 3)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("whatsNew.entry.\(entry.id)")
    }

    @ViewBuilder private func creditLine(_ credit: String) -> some View {
        if let url = entry.creditURL {
            Link(credit, destination: url)
                .buttonStyle(.borderless) // only the words open it, not the whole row
        } else {
            Text(credit).foregroundStyle(.secondary)
        }
    }
}

/// The thank-you, then where to read more or get help. No donation link: App Review 3.1.1.
private struct WhatsNewClosingSections: View {
    /// All Release Notes, in the sheet; the update log is that page already.
    let showsUpdateLog: Bool
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        Section {
            Label {
                Text(WhatsNewCatalog.thankYouNote)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                SettingsRowIcon(symbol: "heart.fill")
            }
            .labelStyle(.settingsRow)
            .padding(.vertical, 4)
        }
        Section("More") {
            if showsUpdateLog {
                #if os(macOS)
                windowRow("All Release Notes", symbol: "clock.arrow.circlepath", window: MacWhatsNewWindow.sceneID)
                #else
                pageRow("All Release Notes", symbol: "clock.arrow.circlepath") { UpdateLogView() }
                #endif
            }
            linkRow("Full Release Notes on GitHub", symbol: "doc.text", destination: WhatsNewCatalog.releasesURL)
            #if os(macOS)
            windowRow("Help & FAQ", symbol: SettingsPage.help.symbol, window: MacHelpWindow.sceneID)
            windowRow("Report a Problem", symbol: SettingsPage.report.symbol, window: MacReportWindow.sceneID)
            #else
            pageRow("Help & FAQ", symbol: SettingsPage.help.symbol) { HelpScreen() }
            pageRow("Report a Problem", symbol: SettingsPage.report.symbol) { ReportProblemScreen() }
            #endif
            linkRow("Source Code on GitHub", symbol: "chevron.left.forwardslash.chevron.right", destination: AppInfo.githubURL)
        }
    }

    private func label(_ title: LocalizedStringKey, symbol: String) -> some View {
        Label {
            Text(title).foregroundStyle(Color.primary) // `.primary` in a Link is the tint
        } icon: {
            SettingsRowIcon(symbol: symbol)
        }
        .labelStyle(.settingsRow)
    }

    private func linkRow(_ title: LocalizedStringKey, symbol: String, destination: URL) -> some View {
        Link(destination: destination) { trailing("arrow.up.right") { label(title, symbol: symbol) } }
    }

    #if os(macOS)
    private func windowRow(_ title: LocalizedStringKey, symbol: String, window: String) -> some View {
        Button { openWindow(id: window) } label: {
            trailing("chevron.right") { label(title, symbol: symbol) }.contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
    #else
    private func pageRow(_ title: LocalizedStringKey, symbol: String, @ViewBuilder page: () -> some View) -> some View {
        NavigationLink(destination: page) { label(title, symbol: symbol) }
    }
    #endif

    private func trailing(_ glyph: String, @ViewBuilder label: () -> some View) -> some View {
        HStack {
            label()
            Spacer()
            Image(systemName: glyph)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
    }
}

private extension WhatsNewSectionKind {
    /// Tells the three groups apart at a glance; each is also named in its header.
    var color: Color {
        switch self {
        case .new: .accentColor
        case .improved: .teal
        case .fixed: .green
        }
    }
}

// MARK: After an update

extension View {
    /// The What's New sheet, once per release, on the list of computers and only while nothing else
    /// is going on. `sessionIsOpen`: the list opened a session over itself (iPhone and iPad).
    func whatsNewPresentation(actions: DeviceActions, sessionIsOpen: Bool = false) -> some View {
        modifier(WhatsNewPresentation(actions: actions, sessionIsOpen: sessionIsOpen))
    }
}

private struct WhatsNewPresentation: ViewModifier {
    let actions: DeviceActions
    let sessionIsOpen: Bool

    @Environment(DeviceStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var release: WhatsNewRelease?
    /// The release on screen, for `onDismiss`, when `release` is already nil.
    @State private var shown: WhatsNewRelease?
    private let lock = AppLock.shared
    private let firstRun = FirstRun.shared
    private let pending = PendingConnection.shared
    private let sharedFiles = SharedFileInbox.shared
    private let pairingLinks = PairingLinkInbox.shared

    func body(content: Content) -> some View {
        content
            .sheet(item: $release, onDismiss: {
                if let shown { WhatsNewStore.markSeen(shown) }
                shown = nil
            }) { release in
                WhatsNewSheetView(release: release)
                    #if os(visionOS)
                    .frame(width: 620, height: 760)
                    #endif
                    .appLockCurtain()
            }
            .task(id: isClear) {
                guard isClear else { return }
                // A widget, a link, a file, or Connect When Casement Opens (half a second) comes first.
                try? await Task.sleep(for: .milliseconds(900))
                guard !Task.isCancelled, isClear, !hasSessionWindows else { return }
                shown = WhatsNewStore.evaluateAutoPresentation(hasComputers: !store.devices.isEmpty,
                                                               isFirstRunActive: isFirstRunActive, isSuppressed: false)
                release = shown
            }
            // Something the person asked for meanwhile takes the sheet's place.
            .onChange(of: mustStepAside) { _, stepAside in
                if stepAside { release = nil }
            }
    }

    private var isClear: Bool {
        !mustStepAside && !lock.isLocked && scenePhase != .background && pairingLinks.opened == nil && !actions.isPresenting
    }

    private var isFirstRunActive: Bool { firstRun.phase != nil || firstRun.isShowingSetup }

    private var mustStepAside: Bool {
        var busy = sessionIsOpen || isFirstRunActive || pending.requestedMacID != nil
            || !sharedFiles.offered.isEmpty || !sharedFiles.pending.isEmpty
        #if os(iOS)
        // A pairing link's sheet opens over this one (`AppPresence`), and would close with it.
        busy = busy || MacHostedSettingsRequest.shared.isPresented
        #else
        busy = busy || pairingLinks.opened != nil
        #endif
        return busy
    }

    /// Sessions in windows of their own (Mac): the news waits for a launch without one.
    private var hasSessionWindows: Bool {
        #if os(macOS)
        MacWindowRouter.shared.openSessions > 0
        #else
        false
        #endif
    }
}
