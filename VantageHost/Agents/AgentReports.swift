import Foundation
import os

/// A problem an agent reported (`report_problem`): what it wrote, what it was doing, and the
/// facts someone fixing Casement needs. Stays on the Mac until the person sends or deletes it.
nonisolated struct AgentReport: Codable, Sendable, Equatable, Identifiable {
    var id: UUID
    var agentID: UUID
    var agentName: String
    var client: String?
    var created: Date
    var summary: String
    var details: String
    var tool: String?
    var expected: String?
    /// The agent's last calls before the report, oldest first.
    var recentCalls: [String]
    var macOSVersion: String
    var hostVersion: String
    var frontApp: String?
    /// A screenshot is kept beside it (`<id>.jpg`), sent only if the person ticks it.
    var hasScreenshot: Bool
    var isRead: Bool

    /// Plain text for an issue, an email or a file. Paths in the person's home folder read `~`.
    func text(includingScreenshotNote: Bool = false) -> String {
        var lines = ["Agent report: \(summary)", ""]
        lines.append("Agent: \(agentName)\(client.map { " (\($0))" } ?? "")")
        lines.append("Casement Host \(hostVersion) · macOS \(macOSVersion)")
        lines.append("Reported \(created.formatted(.iso8601))")
        if let frontApp { lines.append("App in front: \(frontApp)") }
        if let tool { lines.append("Tool: \(tool)") }
        lines += ["", "What happened", details]
        if let expected { lines += ["", "What the agent expected", expected] }
        if !recentCalls.isEmpty { lines += ["", "Recent calls"] + recentCalls }
        if includingScreenshotNote && hasScreenshot { lines += ["", "A screenshot is attached."] }
        return Self.homeless(lines.joined(separator: "\n"))
    }

    /// A new GitHub issue with the report, cut to fit a URL.
    func issueURL() -> URL? {
        var body = text()
        let limit = 6000
        if body.utf8.count > limit {
            body = String(body.prefix(limit - 80)) + "\n\n(Cut short: the full report is attached as a file.)"
        }
        var components = URLComponents(string: "https://github.com/dlev02/Casement/issues/new")
        components?.queryItems = [URLQueryItem(name: "title", value: "Agent report: \(summary)"), URLQueryItem(name: "body", value: body)]
        return components?.url
    }

    /// An email draft to nobody, for the person to address.
    func mailURL() -> URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = ""
        components.queryItems = [URLQueryItem(name: "subject", value: "Casement agent report: \(summary)"),
                                 URLQueryItem(name: "body", value: String(text().prefix(6000)))]
        return components.url
    }

    static func homeless(_ text: String) -> String {
        let home = NSHomeDirectory()
        guard home.count > 1 else { return text }
        return text.replacingOccurrences(of: home, with: "~")
    }
}

/// Agent reports on disk: `Agents/Reports/<id>.json` (and `<id>.jpg`), 0600 in a 0700 folder.
/// Each agent files at most ten a day.
actor AgentReports {
    let folder: URL
    private let log = Logger(subsystem: "com.benjaminlevinson.vantage.host", category: "agents")
    static let dailyLimit = 10

    init(folder: URL) {
        self.folder = folder
    }

    func all() -> [AgentReport] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(AgentReport.self, from: Data(contentsOf: $0)) }
            .sorted { $0.created > $1.created }
    }

    /// Files one, or says why not.
    func file(_ report: AgentReport, screenshot: Data?) -> String? {
        let today = Calendar.current.startOfDay(for: .now)
        let filedToday = all().filter { $0.agentID == report.agentID && $0.created >= today }.count
        guard filedToday < Self.dailyLimit else { return "This agent already sent \(Self.dailyLimit) reports today." }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var report = report
            if let screenshot {
                report.hasScreenshot = FileManager.default.createFile(atPath: imageURL(report.id).path(percentEncoded: false), contents: screenshot,
                                                                      attributes: [.posixPermissions: 0o600])
            }
            try write(report)
            log.info("agent report \(report.id, privacy: .public) from \(report.agentID, privacy: .public)")
            return nil
        } catch {
            log.error("couldn't save an agent report: \(error.localizedDescription, privacy: .public)")
            return "Casement Host couldn't save the report."
        }
    }

    func markRead(_ id: UUID) {
        guard var report = all().first(where: { $0.id == id }), !report.isRead else { return }
        report.isRead = true
        try? write(report)
    }

    func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: jsonURL(id))
        try? FileManager.default.removeItem(at: imageURL(id))
    }

    nonisolated func imageURL(_ id: UUID) -> URL { folder.appending(path: "\(id.uuidString).jpg") }
    nonisolated func jsonURL(_ id: UUID) -> URL { folder.appending(path: "\(id.uuidString).json") }

    private func write(_ report: AgentReport) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let url = jsonURL(report.id)
        let data = try encoder.encode(report)
        if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path(percentEncoded: false))
        } else if !FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: data, attributes: [.posixPermissions: 0o600]) {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
