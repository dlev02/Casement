import AppKit
import Foundation
import Observation
import VantageCore
import os

/// A session sees agents through the hub.
extension AgentHub: HostAgents {
    nonisolated var isOn: Bool { isEnabled }
}

/// The agents' book in the Keychain, beside the paired devices and for the same reason: any
/// program running as the user can rewrite defaults, and these are security settings. Readable
/// only while the Mac is unlocked, on this Mac only. A read that fails fails closed (Agents stays
/// off and nothing is written over it).
nonisolated struct KeychainAgentBookStore: AgentBookStore {
    private let keychain = KeychainStore(service: "com.benjaminlevinson.vantage.host", unlockedOnly: true)
    private let account = "agents"

    func load() throws -> AgentBook? {
        guard let data = try keychain.data(for: account) else { return nil }
        return try JSONDecoder().decode(AgentBook.self, from: data)
    }

    func save(_ book: AgentBook) throws {
        let data = try JSONEncoder().encode(book)
        do { try keychain.set(data, for: account) } catch {
            // An item something else overwrote can't be updated; replace it.
            try? keychain.remove(account)
            try keychain.set(data, for: account)
        }
    }
}

/// Agents as Casement Host runs them: owned by `HostController`, it holds the hub, starts and
/// stops the endpoint with Let Agents Use This Mac, picks the desktop (the real Mac or a synthetic
/// host's pretend one), and gives Settings, the menu and the approval panel what they show.
@MainActor
@Observable
final class AgentService {
    static let defaultPort: UInt16 = 47810
    private let logger = Log("agents")

    let hub: AgentHub
    let port: UInt16
    let isSynthetic: Bool
    /// Where the log and reports live.
    let folder: URL
    private(set) var snapshot: AgentHubSnapshot
    private(set) var reports: [AgentReport] = []
    /// The endpoint couldn't start (the port is taken), for Needs Attention.
    private(set) var listenerProblem: String?
    private(set) var isListening = false

    @ObservationIgnored let log: AgentLog
    @ObservationIgnored let reportStore: AgentReports
    @ObservationIgnored private var desktop: (any AgentDesktop)?
    @ObservationIgnored private var runner: AgentRunner?
    @ObservationIgnored private var server: AgentHTTPServer?
    @ObservationIgnored private var watching = false
    @ObservationIgnored private var watchCheck: Task<Void, Never>?
    @ObservationIgnored private var lastReportsRevision = -1
    /// A synthetic host's pretend desktop, for its stream's picture.
    @ObservationIgnored private(set) var syntheticDesktop: SyntheticAgentDesktop?

    init() {
        let options = HostOptions.shared
        isSynthetic = options.syntheticCapture
        port = options.agentsPort ?? Self.defaultPort
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support")
        let store: any AgentBookStore
        if isSynthetic {
            // A synthetic host keeps its agents beside its identity, never in the Keychain, one
            // folder per endpoint port so hosts running side by side don't share.
            folder = SyntheticHostEnvironment.stateDirectory.appending(path: "Agents-\(port)", directoryHint: .isDirectory)
            store = FileAgentBookStore(file: folder.appending(path: "agents.json"))
        } else {
            folder = support.appending(path: "Vantage Host/Agents", directoryHint: .isDirectory)
            store = KeychainAgentBookStore()
        }
        let hub = AgentHub(store: store)
        self.hub = hub
        log = AgentLog(folder: folder.appending(path: "Log", directoryHint: .isDirectory), keepDays: 30)
        reportStore = AgentReports(folder: folder.appending(path: "Reports", directoryHint: .isDirectory))
        if isSynthetic {
            syntheticDesktop = SyntheticAgentDesktop(eventLog: options.agentsDesktopLog.map { URL(fileURLWithPath: $0) })
        }
        snapshot = AgentHubSnapshot(book: AgentBook(), live: [:], approvals: [], isPaused: false, pointerHolder: nil, lockedOutUntil: nil, reportsRevision: 0)
    }

    /// The desktop agents use, once the environment exists: the real Mac's input path, or the
    /// pretend desktop.
    func attach(makeInputSink: (@Sendable (CGRect, Bool) -> any InputSink)?) {
        let desktop: any AgentDesktop
        if let pretend = syntheticDesktop {
            desktop = pretend
        } else {
            desktop = MacAgentDesktop(makeInputSink: makeInputSink)
        }
        self.desktop = desktop
        runner = AgentRunner(hub: hub, desktop: desktop, log: log, reports: reportStore, hostVersion: HostUpdater.currentVersion)
    }

    func start() {
        Task { [weak self] in
            guard let self else { return }
            await hub.setObserver { [weak self] snapshot in
                Task { @MainActor in self?.apply(snapshot) }
            }
            let options = HostOptions.shared
            let known = await hub.book.agents.map(\.token)
            for (index, token) in options.agentTokens.enumerated() where !known.contains(token) {
                _ = await hub.addAgent(kind: .other, name: "Test Agent \(index + 1)", token: token)
            }
            if options.agentsForTesting, !hub.isEnabled {
                await hub.setEnabled(true, persist: isSynthetic)
            }
            await log.setKeepDays(await hub.book.keepLogDays)
            syncServer(enabled: hub.isEnabled)
            await reloadReports()
            #if DEBUG
            if options.agentsDemo, let runner { AgentDemo.start(hub: hub, runner: runner) }
            #endif
        }
    }

    func stop() {
        server?.stop()
        server = nil
        watchCheck?.cancel()
        Task { await desktop?.watchPerson(nil) }
    }

    private func apply(_ new: AgentHubSnapshot) {
        let wasEnabled = snapshot.book.enabled
        snapshot = new
        if new.book.enabled != wasEnabled { syncServer(enabled: new.book.enabled) }
        if new.reportsRevision != lastReportsRevision {
            lastReportsRevision = new.reportsRevision
            Task { await reloadReports() }
        }
        AgentApprovalPanel.shared.update(new.approvals) { [weak self] id, answer in self?.answer(id, answer) }
        watchThePerson()
    }

    /// The Mac's own keyboard and mouse are listened to only while agents are on and one acted in
    /// the last minute.
    private func watchThePerson() {
        let recent = snapshot.book.enabled && snapshot.live.values.contains { $0.lastCall.map { Date.now.timeIntervalSince($0) < 60 } ?? false }
        guard recent != watching else { return }
        watching = recent
        let hub = self.hub
        var handler: (@Sendable () -> Void)?
        if recent { handler = { hub.macInput() } }
        let desktop = self.desktop
        Task { [handler] in await desktop?.watchPerson(handler) }
        watchCheck?.cancel()
        if recent {
            watchCheck = Task { [weak self] in
                try? await Task.sleep(for: .seconds(61))
                self?.watchThePerson()
            }
        }
    }

    private func syncServer(enabled: Bool) {
        if enabled, server == nil, let runner {
            let endpoint = MCPEndpoint(port: port, serverVersion: HostUpdater.currentVersion, backend: AgentBackend(hub: hub, runner: runner))
            let server = AgentHTTPServer(port: port, endpoint: endpoint)
            server.onFailure = { [weak self] problem in
                Task { @MainActor in
                    self?.listenerProblem = problem
                    self?.isListening = false
                }
            }
            do {
                try server.start()
                self.server = server
                isListening = true
                listenerProblem = nil
            } catch {
                listenerProblem = error.localizedDescription
                logger.error("agent endpoint couldn't start: \(error.localizedDescription, privacy: .public)")
            }
        } else if !enabled, let server {
            server.stop()
            self.server = nil
            isListening = false
            listenerProblem = nil
            Task {
                await desktop?.watchPerson(nil)
                (desktop as? MacAgentDesktop)?.releaseInputs()
            }
        }
    }

    // MARK: Settings

    var isEnabled: Bool { snapshot.book.enabled }
    var address: String { "127.0.0.1:\(port)" }
    /// The address Settings shows. `--agents-demo` shows the default port, so pictures taken
    /// from a test host on another port read as a real Mac's (copying still gives the real one).
    var shownAddress: String {
        #if DEBUG
        if HostOptions.shared.agentsDemo { return "127.0.0.1:\(Self.defaultPort)" }
        #endif
        return address
    }
    var endpointURL: String { "http://\(address)/mcp" }

    func setEnabled(_ on: Bool) {
        Task { await hub.setEnabled(on) }
    }

    func connect(kind: AgentKind, name: String) async -> AgentRecord? {
        await hub.addAgent(kind: kind, name: name)
    }

    /// Cancel on the Connect sheet: the agent goes if it never made a call.
    func cancelConnect(_ id: UUID) {
        Task {
            guard let record = await hub.agent(id), record.signer == nil, record.lastSeen == nil else { return }
            await hub.removeAgent(id)
        }
    }

    func update(_ id: UUID, _ change: @escaping @Sendable (inout AgentRecord) -> Void) {
        Task { await hub.updateAgent(id, change) }
    }

    func remove(_ id: UUID) {
        Task {
            await hub.removeAgent(id)
            await runner?.forget(id)
        }
    }

    func newToken(_ id: UUID) async -> String? { await hub.rotateToken(id) }

    func answer(_ approval: String, _ answer: AgentApprovalAnswer) {
        Task { await hub.answer(approval, answer, from: "this Mac") }
    }

    func setPauseAll(_ on: Bool) {
        Task { await hub.setPauseAll(on, from: "this Mac") }
    }

    func setKeepLogDays(_ days: Int) {
        Task {
            await hub.updateLogSettings(keepDays: days)
            await log.setKeepDays(days)
        }
    }

    func setKeepScreenshots(_ on: Bool) { Task { await hub.updateLogSettings(keepScreenshots: on) } }
    func setReportsAllowed(_ on: Bool) { Task { await hub.updateLogSettings(reportsAllowed: on) } }

    func clearLog() { Task { await log.clear() } }

    func showLogInFinder() {
        let folder = log.folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    func recentLog(for id: UUID) async -> [AgentLogEntry] { await log.entries(agent: id, limit: 10) }

    // MARK: Reports

    var unreadReports: Int { reports.filter { !$0.isRead }.count }

    func reloadReports() async {
        reports = await reportStore.all()
        var counts: [UUID: Int] = [:]
        for report in reports where !report.isRead { counts[report.agentID, default: 0] += 1 }
        await hub.setUnreadReports(counts)
    }

    func markRead(_ id: UUID) {
        Task {
            await reportStore.markRead(id)
            await reloadReports()
        }
    }

    func deleteReport(_ id: UUID) {
        Task {
            await reportStore.delete(id)
            await reloadReports()
        }
    }

    func screenshotURL(of report: AgentReport) -> URL? {
        report.hasScreenshot ? reportStore.imageURL(report.id) : nil
    }

    enum SendChoice { case issue, email, file, copy }

    /// Nothing leaves the Mac until the person picks one of these.
    func send(_ report: AgentReport, _ choice: SendChoice, includeScreenshot: Bool) {
        let screenshot = includeScreenshot ? screenshotURL(of: report) : nil
        switch choice {
        case .issue:
            if let url = report.issueURL() { NSWorkspace.shared.open(url) }
            // The full report (and the screenshot) to drag into the issue.
            NSWorkspace.shared.activateFileViewerSelecting([reportStore.jsonURL(report.id)] + (screenshot.map { [$0] } ?? []))
        case .email:
            if let url = report.mailURL() { NSWorkspace.shared.open(url) }
            if let screenshot { NSWorkspace.shared.activateFileViewerSelecting([screenshot]) }
        case .file:
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Casement agent report.txt"
            NSApp.activate()
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try? report.text(includingScreenshotNote: screenshot != nil).write(to: url, atomically: true, encoding: .utf8)
            if let screenshot {
                try? FileManager.default.copyItem(at: screenshot, to: url.deletingPathExtension().appendingPathExtension("jpg"))
            }
        case .copy:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(report.text(), forType: .string)
        }
        markRead(report.id)
    }
}

#if DEBUG
/// `--agents-demo`: a pretend agent on a synthetic host's pretend desktop, so the device banner,
/// an approval and a report can be seen and photographed without a model. It reads the window,
/// types a name, presses OK, asks to open Terminal, and files a report, then rests and repeats.
enum AgentDemo {
    static let token = "cas_demo-agent-token-not-a-secret-0000000000000"

    static func start(hub: AgentHub, runner: AgentRunner) {
        Task {
            let id: UUID
            if let existing = await hub.book.agents.first(where: { $0.token == token }) { id = existing.id }
            else if let added = await hub.addAgent(kind: .claudeCode, name: "Claude Code", token: token) { id = added.id }
            else { return }
            await hub.updateAgent(id) { $0.appRules["com.example.casementtest"] = .allow }
            // A second, idle agent, so Settings › Agents shows a list as a real Mac's would.
            let idle = "cas_demo-agent-token-not-a-secret-0000000000001"
            if await !hub.book.agents.contains(where: { $0.token == idle }),
               let added = await hub.addAgent(kind: .codex, name: "Codex", token: idle) {
                await hub.updateAgent(added.id) { $0.lastSeen = Date().addingTimeInterval(-4 * 60) }
            }
            var round = 0
            while !Task.isCancelled {
                round += 1
                let client = MCPClientInfo(name: "claude-code", version: "demo")
                _ = await runner.call(agent: id, tool: "screenshot", arguments: [:], client: client)
                _ = await runner.call(agent: id, tool: "read_ui", arguments: [:], client: client)
                try? await Task.sleep(for: .seconds(2))
                _ = await runner.call(agent: id, tool: "type_text", arguments: ["element": "e3", "text": "Drew", "replace": true], client: client)
                try? await Task.sleep(for: .seconds(2))
                _ = await runner.call(agent: id, tool: "click", arguments: ["element": "e11"], client: client)
                try? await Task.sleep(for: .seconds(2))
                _ = await runner.call(agent: id, tool: "open", arguments: ["app": "Terminal"], client: client)
                if round == 1 {
                    _ = await runner.call(agent: id, tool: "report_problem", arguments: [
                        "summary": "The OK button doesn't say when it's done",
                        "details": "After pressing OK in Casement Test the status line changed, but nothing told me whether the name was saved.",
                        "tool": "click", "expected": "A confirmation I can read with read_ui."], client: client)
                }
                for _ in 0..<12 where !Task.isCancelled {
                    _ = await runner.call(agent: id, tool: "screenshot", arguments: [:], client: client)
                    try? await Task.sleep(for: .seconds(2.5))
                }
            }
        }
    }
}
#endif
