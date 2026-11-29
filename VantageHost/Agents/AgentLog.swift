import Foundation
import os

/// One call, as the log keeps it.
nonisolated struct AgentLogEntry: Codable, Sendable, Equatable, Identifiable {
    var id = UUID()
    var time: Date
    var agentID: UUID
    var agent: String
    /// "claude-code 2.1.330".
    var client: String?
    /// "com.anthropic.claude-code (Anthropic)".
    var signer: String?
    var tool: String
    /// What the agent asked for, with typed text cut to 500 characters and clipboard text as its
    /// length only.
    var arguments: JSONValue
    /// ok, error, refused, paused, waiting, denied, approved, slowDown, badArguments.
    var outcome: String
    /// The answer's text (cut), or why it was refused.
    var detail: String?
    var milliseconds: Int
    /// The person was using the Mac or a device when the call came.
    var personActive: Bool
    /// A screenshot kept beside the day's file (only with Keep Screenshots in the Log).
    var screenshot: String?

    /// One line for Settings: "10:42 click “OK” in Casement Test · ok".
    var summary: String {
        var target = ""
        if let element = arguments["element"]?.stringValue { target = " \(element)" }
        else if let point = arguments["coordinate"]?.arrayValue, point.count == 2 {
            target = " at \(Int(point[0].doubleValue ?? 0)),\(Int(point[1].doubleValue ?? 0))"
        } else if let app = arguments["app"]?.stringValue { target = " \(app)" }
        else if let keys = arguments["keys"]?.stringValue { target = " \(keys)" }
        return "\(tool)\(target) · \(outcome)"
    }

    /// What the log keeps of a call's arguments.
    static func redact(tool: String, _ arguments: [String: JSONValue]) -> JSONValue {
        var kept: [String: JSONValue] = [:]
        for (key, value) in arguments {
            switch (tool, key) {
            case ("clipboard", "text"):
                kept[key] = .string("\(value.stringValue?.count ?? 0) characters")
            case (_, "text"), (_, "details"):
                kept[key] = .string(String((value.stringValue ?? value.compactText).prefix(500)))
            default:
                if let text = value.stringValue { kept[key] = .string(String(text.prefix(500))) } else { kept[key] = value }
            }
        }
        return .object(kept)
    }
}

/// The agents' audit log: `Agents/Log/YYYY-MM-DD.jsonl`, one line per call, in a folder only
/// the user can open (0700, files 0600). Written through a buffer flushed once a second, never on
/// the call's path; kept `keepDays` and at most 200 MB (oldest days go first).
actor AgentLog {
    let folder: URL
    private let log = Logger(subsystem: "com.benjaminlevinson.vantage.host", category: "agents")
    private var pending: [AgentLogEntry] = []
    private var flushScheduled = false
    private var keepDays: Int
    private var lastPrune: Date?
    static let sizeCap: Int64 = 200 * 1024 * 1024

    init(folder: URL, keepDays: Int) {
        self.folder = folder
        self.keepDays = keepDays
    }

    static func dayName(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    func setKeepDays(_ days: Int) {
        keepDays = days
        prune(force: true)
    }

    /// Queues a line; `screenshot` (JPEG) is kept beside the day's file.
    func append(_ entry: AgentLogEntry, screenshot: Data? = nil) {
        var entry = entry
        if let screenshot, ensureFolder() {
            let name = "\(Self.dayName(entry.time))-\(entry.id.uuidString.prefix(8)).jpg"
            if FileManager.default.createFile(atPath: folder.appending(path: name).path(percentEncoded: false), contents: screenshot,
                                              attributes: [.posixPermissions: 0o600]) {
                entry.screenshot = name
            }
        }
        pending.append(entry)
        guard !flushScheduled else { return }
        flushScheduled = true
        Task {
            try? await Task.sleep(for: .seconds(1))
            self.flush()
        }
    }

    func flush() {
        flushScheduled = false
        guard !pending.isEmpty, ensureFolder() else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let byDay = Dictionary(grouping: pending) { Self.dayName($0.time) }
        pending.removeAll()
        for (day, entries) in byDay {
            var data = Data()
            for entry in entries {
                guard let line = try? encoder.encode(entry) else { continue }
                data.append(line)
                data.append(0x0A)
            }
            let file = folder.appending(path: "\(day).jsonl")
            let path = file.path(percentEncoded: false)
            if !FileManager.default.fileExists(atPath: path) {
                FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            do {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                log.error("couldn't write the agents' log: \(error.localizedDescription, privacy: .public)")
            }
        }
        prune(force: false)
    }

    /// Lines for one agent (or all), newest first, from the last few days.
    func entries(agent: UUID? = nil, limit: Int = 200) -> [AgentLogEntry] {
        flush()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var found: [AgentLogEntry] = []
        for file in dayFiles().reversed() {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n").reversed() {
                guard let entry = try? decoder.decode(AgentLogEntry.self, from: Data(line.utf8)) else { continue }
                if agent == nil || entry.agentID == agent { found.append(entry) }
                if found.count >= limit { return found }
            }
        }
        return found
    }

    /// Clear Log: every day and every kept screenshot.
    func clear() {
        pending.removeAll()
        for file in allFiles() { try? FileManager.default.removeItem(at: file) }
        log.info("agents' log cleared")
    }

    var totalBytes: Int64 {
        allFiles().reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    private func dayFiles() -> [URL] {
        allFiles().filter { $0.pathExtension == "jsonl" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func allFiles() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
    }

    /// Days past `keepDays` go, then the oldest days while the folder is over the cap. At most
    /// once an hour unless asked.
    private func prune(force: Bool) {
        if !force, let lastPrune, Date.now.timeIntervalSince(lastPrune) < 3600 { return }
        lastPrune = .now
        let cutoff = Self.dayName(Date.now.addingTimeInterval(-Double(keepDays) * 86_400))
        var files = allFiles().sorted { $0.lastPathComponent < $1.lastPathComponent }
        for file in files where String(file.lastPathComponent.prefix(10)) < cutoff {
            try? FileManager.default.removeItem(at: file)
        }
        files = allFiles().sorted { $0.lastPathComponent < $1.lastPathComponent }
        var total = files.reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        while total > Self.sizeCap, let oldest = files.first {
            let day = oldest.lastPathComponent.prefix(10)
            for file in files where file.lastPathComponent.hasPrefix(day) {
                total -= Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                try? FileManager.default.removeItem(at: file)
            }
            files.removeAll { $0.lastPathComponent.hasPrefix(day) }
        }
    }

    private func ensureFolder() -> Bool {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return true
        } catch {
            log.error("couldn't make the agents' log folder: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
