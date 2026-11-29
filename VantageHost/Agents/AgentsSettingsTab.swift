import AppKit
import LocalAuthentication
import SwiftUI
import VantageCore

/// Settings → Agents: the switch, the agents connected, their reports, and the log.
struct AgentsSettingsTab: View {
    let agents: AgentService
    @State private var connecting: AgentRecord?
    @State private var opened: UUID?
    @State private var reading: AgentReport?
    @State private var confirmClear = false

    private var book: AgentBook { agents.snapshot.book }

    var body: some View {
        Form {
            Section {
                Toggle("Let agents use this Mac", isOn: Binding(get: { agents.isEnabled }, set: { agents.setEnabled($0) }))
                if agents.isEnabled {
                    LabeledContent("Address") {
                        HStack(spacing: 6) {
                            Text(agents.shownAddress)
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                            CopyTextButton(text: agents.endpointURL, label: "Copy address")
                        }
                    }
                    if let problem = agents.listenerProblem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            } footer: {
                Footer("Agents can see your screen and use your Mac. What they see goes to their AI provider.")
            }
            if agents.isEnabled {
                agentsSection
                if !agents.reports.isEmpty { reportsSection }
                logSection
            }
        }
        .formStyle(.grouped)
        .sheet(item: $connecting) { record in
            ConnectAgentSheet(agents: agents, agentID: record.id, onCancel: {
                agents.cancelConnect(record.id)
                connecting = nil
            }, onDone: { connecting = nil })
        }
        .sheet(item: Binding(get: { opened.map(IdentifiedID.init) }, set: { opened = $0?.id })) { item in
            AgentDetailSheet(agents: agents, agentID: item.id) { opened = nil }
        }
        .sheet(item: $reading) { report in
            AgentReportSheet(agents: agents, report: report) { reading = nil }
        }
        .confirmationDialog("Clear the agents' log?", isPresented: $confirmClear) {
            Button("Clear Log", role: .destructive) { agents.clearLog() }
        } message: {
            Text("Every day's record of what agents did on this Mac is deleted.")
        }
    }

    private var agentsSection: some View {
        Section {
            ForEach(book.agents) { record in
                Button { opened = record.id } label: {
                    AgentRow(record: record, live: agents.snapshot.live[record.id],
                             unread: agents.reports.filter { $0.agentID == record.id && !$0.isRead }.count)
                }
                .buttonStyle(.plain)
            }
            Button("Connect an Agent…") {
                Task {
                    if let record = await agents.connect(kind: .claudeCode, name: AgentKind.claudeCode.defaultName) { connecting = record }
                }
            }
            .disabled(book.agents.count >= AgentBook.maxAgents)
        } header: {
            Text("Agents")
        } footer: {
            if book.agents.count >= AgentBook.maxAgents { Footer("Remove an agent to connect another.") }
        }
    }

    private var reportsSection: some View {
        Section("Reports") {
            ForEach(agents.reports) { report in
                Button {
                    agents.markRead(report.id)
                    reading = report
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(report.summary)
                                .fontWeight(report.isRead ? .regular : .semibold)
                                .lineLimit(1)
                            Text("\(report.agentName) · \(report.created.formatted(.relative(presentation: .named)))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var logSection: some View {
        Section {
            Picker("Keep log for", selection: Binding(get: { book.keepLogDays }, set: { agents.setKeepLogDays($0) })) {
                Text("7 days").tag(7)
                Text("30 days").tag(30)
                Text("90 days").tag(90)
            }
            Toggle("Keep screenshots in the log", isOn: Binding(get: { book.keepScreenshots }, set: { agents.setKeepScreenshots($0) }))
            Toggle("Agents can send reports", isOn: Binding(get: { book.reportsAllowed }, set: { agents.setReportsAllowed($0) }))
            HStack {
                Spacer()
                Button("Show in Finder") { agents.showLogInFinder() }
                Button("Clear…") { confirmClear = true }
            }
        } header: {
            Text("Log")
        } footer: {
            Footer("Every call an agent makes is recorded on this Mac. Reports stay here until you send them.")
        }
    }
}

private struct IdentifiedID: Identifiable {
    let id: UUID
}

/// An agent in Settings: its icon, name, and what it's up to.
private struct AgentRow: View {
    let record: AgentRecord
    let live: AgentLiveState?
    let unread: Int

    var body: some View {
        HStack(spacing: 10) {
            AgentIcon(kind: record.kind, color: record.color, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.name)
                Text(line)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if unread > 0 {
                Text("\(unread)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(.red, in: .capsule)
                    .foregroundStyle(.white)
                    .accessibilityLabel("\(unread) unread reports")
            }
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    private var line: String {
        switch live?.state {
        case .working?: return live?.activity ?? "Working"
        case .waiting?: return "Waiting for you"
        case .paused?: return "Paused"
        case .pausedForYou?: return "Paused while you use the Mac"
        case .blocked?: return "Can't act right now"
        default:
            guard let last = live?.lastCall ?? record.lastSeen else { return "Not connected yet" }
            return "Last used \(last.formatted(.relative(presentation: .named)))"
        }
    }
}

struct AgentIcon: View {
    let kind: AgentKind
    let color: Int
    var size: CGFloat = 22

    var body: some View {
        Image(systemName: AgentPalette.symbol(kind))
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(AgentPalette.color(color).gradient, in: .rect(cornerRadius: size * 0.27, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// Copies a string; the glyph turns into a checkmark for a moment.
struct CopyTextButton: View {
    let text: String
    var label = "Copy"
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(copied ? "Copied" : label)
    }
}

// MARK: Connect

/// Connect an Agent: pick the tool, name it, and copy what sets it up. The agent and its token
/// exist from the moment the sheet opens; Cancel removes it unless it has already called.
struct ConnectAgentSheet: View {
    let agents: AgentService
    let agentID: UUID
    let onCancel: () -> Void
    let onDone: () -> Void
    @State private var kind: AgentKind = .claudeCode
    @State private var name = AgentKind.claudeCode.defaultName

    private var record: AgentRecord? { agents.snapshot.book.agents.first { $0.id == agentID } }
    private var isConnected: Bool { record?.signer != nil || record?.lastSeen != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connect an Agent").font(.title2.weight(.semibold))
            Picker("Agent", selection: $kind) {
                ForEach(AgentKind.allCases) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: kind) { old, new in
                if name == old.defaultName || name.isEmpty { name = new.defaultName }
                let chosen = new
                agents.update(agentID) { $0.kind = chosen }
            }
            TextField("Name", text: $name)
                .onSubmit(saveName)
            if let record {
                let setup = AgentSetup(kind: kind, url: agents.endpointURL, token: record.token)
                VStack(alignment: .leading, spacing: 8) {
                    Text(setup.instruction).font(.callout)
                    ScrollView([.vertical, .horizontal]) {
                        Text(setup.text)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize()
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 120)
                    .background(.quinary, in: .rect(cornerRadius: 8))
                    HStack {
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(setup.text, forType: .string)
                        }
                        if let deeplink = setup.deeplink {
                            Button("Open in Cursor") { NSWorkspace.shared.open(deeplink) }
                        }
                        if let config = setup.configFile {
                            Button("Open Config File") { AgentSetup.openConfig(config, adding: setup.text) }
                        }
                        Spacer()
                        if isConnected {
                            Label("Connected", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .transition(.opacity)
                        }
                    }
                }
            }
            HStack {
                Spacer()
                if !isConnected { Button("Cancel", role: .cancel, action: onCancel) }
                Button("Done") {
                    saveName()
                    onDone()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
        .animation(.snappy, value: isConnected)
    }

    private func saveName() {
        let chosen = name.trimmingCharacters(in: .whitespaces)
        guard !chosen.isEmpty else { return }
        agents.update(agentID) { $0.name = String(chosen.prefix(60)) }
    }
}

/// What each tool needs to reach Casement Host.
struct AgentSetup {
    let kind: AgentKind
    let url: String
    let token: String

    var instruction: String {
        switch kind {
        case .claudeCode: "Run this in Terminal:"
        case .codex: "Run this in Terminal, or add the table to ~/.codex/config.toml:"
        case .cursor: "Open it in Cursor, or add this to ~/.cursor/mcp.json:"
        case .antigravity: "Add this to ~/.gemini/config/mcp_config.json:"
        case .other: "Use this address and header:"
        }
    }

    var text: String {
        switch kind {
        case .claudeCode:
            return "claude mcp remove casement --scope user 2>/dev/null; claude mcp add --scope user --transport http casement \(url) --header \"Authorization: Bearer \(token)\""
        case .codex:
            return """
            codex mcp remove casement 2>/dev/null; cat >> ~/.codex/config.toml <<'EOF'

            [mcp_servers.casement]
            url = "\(url)"
            http_headers = { Authorization = "Bearer \(token)" }
            tool_timeout_sec = 120
            EOF
            """
        case .cursor:
            return #"{ "mcpServers": { "casement": { "url": "\#(url)", "headers": { "Authorization": "Bearer \#(token)" } } } }"#
        case .antigravity:
            return #"{ "mcpServers": { "casement": { "serverUrl": "\#(url)", "headers": { "Authorization": "Bearer \#(token)" }, "tools": { "screenshot": { "eager": true }, "read_ui": { "eager": true } } } } }"#
        case .other:
            return "\(url)\nAuthorization: Bearer \(token)"
        }
    }

    var deeplink: URL? {
        guard kind == .cursor else { return nil }
        let config = #"{"url":"\#(url)","headers":{"Authorization":"Bearer \#(token)"}}"#
        var components = URLComponents(string: "cursor://anysphere.cursor-deeplink/mcp/install")
        components?.queryItems = [URLQueryItem(name: "name", value: "casement"), URLQueryItem(name: "config", value: Data(config.utf8).base64EncodedString())]
        return components?.url
    }

    var configFile: URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch kind {
        case .cursor: return home.appending(path: ".cursor/mcp.json")
        case .antigravity: return home.appending(path: ".gemini/config/mcp_config.json")
        default: return nil
        }
    }

    /// Opens the file in the person's editor, making it with just this entry when it doesn't
    /// exist. An existing file is never edited: the person merges the entry in.
    static func openConfig(_ file: URL, adding entry: String) {
        let path = file.path(percentEncoded: false)
        if !FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: path, contents: Data((entry + "\n").utf8), attributes: [.posixPermissions: 0o600])
        }
        NSWorkspace.shared.open(file)
    }
}

// MARK: One agent

struct AgentDetailSheet: View {
    let agents: AgentService
    let agentID: UUID
    let onDone: () -> Void
    @State private var recent: [AgentLogEntry] = []
    @State private var shownToken: String?
    @State private var confirmRemove = false
    @State private var confirmNewToken = false
    @State private var name = ""

    private var record: AgentRecord? { agents.snapshot.book.agents.first { $0.id == agentID } }

    var body: some View {
        if let record {
            VStack(spacing: 0) {
                Form {
                    Section { header(record) }
                    permissions(record)
                    apps(record)
                    recentSection
                    tokenSection(record)
                }
                .formStyle(.grouped)
                HStack {
                    Button("Remove Agent…", role: .destructive) { confirmRemove = true }
                    Spacer()
                    Button("Done", action: onDone).keyboardShortcut(.defaultAction)
                }
                .padding(16)
            }
            .frame(width: 500, height: 620)
            .task(id: record.lastSeen) { recent = await agents.recentLog(for: agentID) }
            .onAppear { name = record.name }
            .confirmationDialog("Remove \(record.name)?", isPresented: $confirmRemove) {
                Button("Remove Agent", role: .destructive) {
                    agents.remove(agentID)
                    onDone()
                }
            } message: {
                Text("Its token stops working at once. Its log stays until the log is cleared.")
            }
            .confirmationDialog("Make a new token for \(record.name)?", isPresented: $confirmNewToken) {
                Button("New Token") {
                    Task { shownToken = await agents.newToken(agentID) }
                }
            } message: {
                Text("The old token stops working. You'll need to set the agent up again with the new one.")
            }
        }
    }

    private func header(_ record: AgentRecord) -> some View {
        HStack(spacing: 12) {
            AgentIcon(kind: record.kind, color: record.color, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                TextField("Name", text: $name)
                    .textFieldStyle(.plain)
                    .font(.title3.weight(.semibold))
                    .onSubmit {
                        let chosen = name.trimmingCharacters(in: .whitespaces)
                        if !chosen.isEmpty { agents.update(agentID) { $0.name = String(chosen.prefix(60)) } }
                    }
                Text([record.provenance, record.lastSeen.map { "last used \($0.formatted(.relative(presentation: .named)))" }]
                    .compactMap { $0 }.joined(separator: " · ").nilIfEmpty ?? "Not connected yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func permissions(_ record: AgentRecord) -> some View {
        Section("Permissions") {
            Picker("Open apps, pages and documents", selection: binding(record.permissions.openThings) { $0.permissions.openThings = $1 }) {
                Text("Ask First").tag(AgentRule.ask)
                Text("Allow").tag(AgentRule.allow)
                Text("Never").tag(AgentRule.never)
            }
            Toggle(isOn: binding(record.permissions.useClipboard) { $0.permissions.useClipboard = $1 }) {
                Text("Use the clipboard")
                Text("Never what a password manager marks private")
            }
            Toggle(isOn: binding(record.permissions.borrowPointer) { $0.permissions.borrowPointer = $1 }) {
                Text("Borrow the pointer")
                Text("To click, drag, scroll and hover while you're not using it")
            }
            Toggle(isOn: binding(record.permissions.systemShortcuts) { $0.permissions.systemShortcuts = $1 }) {
                Text("System shortcuts")
                Text("Spotlight, the app switcher, screenshots")
            }
            Toggle("Ask before every action", isOn: binding(record.permissions.askEveryAction) { $0.permissions.askEveryAction = $1 })
        }
    }

    private func apps(_ record: AgentRecord) -> some View {
        Section {
            ForEach(record.appRules.keys.sorted(), id: \.self) { bundleID in
                Picker(selection: binding(record.appRules[bundleID] ?? .ask) { $0.appRules[bundleID] = $1 }) {
                    Text("Ask First").tag(AgentRule.ask)
                    Text("Allow").tag(AgentRule.allow)
                    Text("Never").tag(AgentRule.never)
                } label: {
                    AppLabel(bundleID: bundleID)
                }
                .contextMenu {
                    Button("Remove") { agents.update(agentID) { $0.appRules[bundleID] = nil } }
                }
            }
            Picker("Other apps", selection: binding(record.otherApps) { $0.otherApps = $1 }) {
                Text("Ask First").tag(AgentRule.ask)
                Text("Allow").tag(AgentRule.allow)
                Text("Never").tag(AgentRule.never)
            }
        } header: {
            HStack {
                Text("Apps")
                Spacer()
                Menu {
                    ForEach(Self.addableApps(excluding: Set(record.appRules.keys)), id: \.bundleID) { app in
                        Button(app.name) { agents.update(agentID) { $0.appRules[app.bundleID] = .allow } }
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Add an app")
                .accessibilityLabel("Add an app")
            }
        } footer: {
            Footer("Password managers, security prompts, privacy settings and Casement itself are always off limits.")
        }
    }

    /// Running apps that aren't already listed and aren't on the fixed Never list.
    private static func addableApps(excluding: Set<String>) -> [(bundleID: String, name: String)] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> (String, String)? in
                guard let id = app.bundleIdentifier, !excluding.contains(id), !AgentPolicy.isNever(bundleID: id),
                      id != Bundle.main.bundleIdentifier else { return nil }
                return (id, app.localizedName ?? id)
            }
            .sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
            .map { (bundleID: $0.0, name: $0.1) }
    }

    private var recentSection: some View {
        Section {
            if recent.isEmpty {
                Text("No calls yet").foregroundStyle(.secondary)
            }
            ForEach(recent) { entry in
                HStack(alignment: .firstTextBaseline) {
                    Text(entry.time, style: .time)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Text(entry.summary)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .help(entry.detail ?? "")
            }
        } header: {
            HStack {
                Text("Recent")
                Spacer()
                Button("Show Full Log") { agents.showLogInFinder() }
                    .controlSize(.small)
            }
        }
    }

    private func tokenSection(_ record: AgentRecord) -> some View {
        Section {
            if let shownToken {
                LabeledContent("Token") {
                    HStack(spacing: 6) {
                        Text(shownToken)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        CopyTextButton(text: shownToken, label: "Copy token")
                    }
                }
            }
            HStack {
                Spacer()
                if shownToken == nil {
                    Button("Show Token…") { Task { await reveal(record) } }
                }
                Button("New Token…") { confirmNewToken = true }
            }
        }
    }

    /// The token is a credential: Touch ID or the Mac's password first.
    private func reveal(_ record: AgentRecord) async {
        let context = LAContext()
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "show \(record.name)'s token") else { return }
            shownToken = agents.snapshot.book.agents.first { $0.id == agentID }?.token
        } catch {}
    }

    private func binding<Value: Sendable>(_ value: Value, _ set: @escaping @Sendable (inout AgentRecord, Value) -> Void) -> Binding<Value> {
        Binding(get: { value }, set: { new in agents.update(agentID) { set(&$0, new) } })
    }
}

private struct AppLabel: View {
    let bundleID: String

    var body: some View {
        HStack(spacing: 8) {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false)))
                    .resizable()
                    .frame(width: 20, height: 20)
                Text(FileManager.default.displayName(atPath: url.path(percentEncoded: false)).replacingOccurrences(of: ".app", with: ""))
            } else {
                Image(systemName: "app.dashed").frame(width: 20, height: 20)
                Text(bundleID)
            }
        }
    }
}

// MARK: A report

struct AgentReportSheet: View {
    let agents: AgentService
    let report: AgentReport
    let onDone: () -> Void
    @State private var includeScreenshot = false
    @State private var confirmDelete = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(report.summary).font(.title3.weight(.semibold))
                    Text("\(report.agentName)\(report.client.map { " (\($0))" } ?? "") · \(report.created.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(report.details).textSelection(.enabled)
                    if let expected = report.expected {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Expected").font(.headline)
                            Text(expected).textSelection(.enabled)
                        }
                    }
                    if !report.recentCalls.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Recent calls").font(.headline)
                            Text(report.recentCalls.joined(separator: "\n"))
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    if let url = agents.screenshotURL(of: report), let image = NSImage(contentsOf: url) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .clipShape(.rect(cornerRadius: 8))
                        Toggle("Include the screenshot", isOn: $includeScreenshot)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Button("Delete", role: .destructive) { confirmDelete = true }
                Spacer()
                Menu("Send…") {
                    Button("Open a GitHub Issue") { agents.send(report, .issue, includeScreenshot: includeScreenshot) }
                    Button("Email") { agents.send(report, .email, includeScreenshot: includeScreenshot) }
                    Button("Save to File…") { agents.send(report, .file, includeScreenshot: includeScreenshot) }
                    Button("Copy") { agents.send(report, .copy, includeScreenshot: false) }
                }
                .fixedSize()
                Button("Done", action: onDone).keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 520, height: 560)
        .confirmationDialog("Delete this report?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) {
                agents.deleteReport(report.id)
                onDone()
            }
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
