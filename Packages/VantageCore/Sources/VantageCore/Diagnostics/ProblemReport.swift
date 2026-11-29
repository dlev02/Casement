import Foundation

/// One Report a Problem file: the person's own words, then sections of plain lines (the app and
/// device, recent connections, settings, crash reports, the log), all run through
/// `ReportRedactor` once more as the text is made. The client and the host each gather their
/// own sections; this only lays them out the same way.
public struct ProblemReport: Sendable {
    public struct Section: Sendable, Identifiable {
        public var id: String { title }
        public let title: String
        /// What the "what's included" list calls it, e.g. "Recent log (412 lines)".
        public let summary: String
        public let body: String

        public init(title: String, summary: String, body: String) {
            self.title = title
            self.summary = summary
            self.body = body
        }

        public init(title: String, summary: String, lines: [String]) {
            self.init(title: title, summary: summary, body: lines.joined(separator: "\n"))
        }
    }

    public let product: String
    public let made: Date
    public let sections: [Section]
    public let redactor: ReportRedactor

    public init(product: String, made: Date = Date(), sections: [Section], redactor: ReportRedactor) {
        self.product = product
        self.made = made
        self.sections = sections
        self.redactor = redactor
    }

    /// The whole file, with what the person wrote at the top.
    public func text(whatHappened: String) -> String {
        let words = whatHappened.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = "\(product) problem report\nMade \(Self.stamp(made)).\n"
        out += Self.heading("What happened") + (words.isEmpty ? "(not filled in)" : words) + "\n"
        for section in sections {
            out += Self.heading(section.title) + (section.body.isEmpty ? "(none)" : section.body) + "\n"
        }
        return redactor.redact(out)
    }

    /// "Casement Report 2026-11-29 0219.txt"
    public var fileName: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        return "\(product) Report \(formatter.string(from: made)).txt"
    }

    /// The repository's bug form, with the given fields filled in (field ids from
    /// `.github/ISSUE_TEMPLATE/bug_report.yml`). The report itself never goes in a URL: the
    /// person attaches the file.
    public static func issueURL(title: String, fields: [String: String]) -> URL {
        var components = URLComponents(string: "https://github.com/dlev02/Casement/issues/new")!
        var items = [URLQueryItem(name: "template", value: "bug_report.yml"), URLQueryItem(name: "title", value: title)]
        for key in fields.keys.sorted() { items.append(URLQueryItem(name: key, value: fields[key])) }
        components.queryItems = items
        return components.url!
    }

    /// Settings that change behaviour, as "key: value" lines: switches, numbers and short
    /// choice names. Anything longer (lists, names, data) is only said to be set, never shown.
    public static func settingsLines(_ defaults: UserDefaults, prefixes: [String], skipping: Set<String> = []) -> [String] {
        defaults.dictionaryRepresentation()
            .filter { key, _ in prefixes.contains(where: key.hasPrefix) && !skipping.contains(key) }
            .sorted { $0.key < $1.key }
            .map { key, value in "\(key): \(describeSetting(value))" }
    }

    static func describeSetting(_ value: Any) -> String {
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "on" : "off" }
            return number.stringValue
        }
        if let string = value as? String {
            let isChoice = string.count <= 32 && UUID(uuidString: string) == nil
                && string.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
            return isChoice ? string : "(set)"
        }
        if let data = value as? Data { return "(set, \(data.count) bytes)" }
        if let array = value as? [Any] { return "(\(array.count) items)" }
        return "(set)"
    }

    public static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm zzz"
        return formatter.string(from: date)
    }

    public static func relative(_ date: Date, to now: Date = Date()) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return "\(stamp(date)) (\(formatter.localizedString(for: date, relativeTo: now)))"
    }

    private static func heading(_ title: String) -> String {
        "\n\(title)\n\(String(repeating: "-", count: title.count))\n"
    }
}

public extension ProblemReport.Section {
    /// MetricKit's crash and hang reports from earlier launches, each summarised, then its JSON.
    static func crashReports() -> Self {
        let payloads = CrashDiagnostics.shared.payloads()
        let body = payloads.map { "Received \(ProblemReport.stamp($0.received)): \($0.summary)\n\($0.json)" }
            .joined(separator: "\n\n")
        let summary = payloads.isEmpty ? "Crash reports (none)" : "Crash reports (\(payloads.count))"
        return .init(title: "Crash and hang reports", summary: summary, body: body)
    }

    /// This device's log, oldest first.
    static func recentLog() -> Self {
        let text = LogFile.shared.contents()
        let lines = text.reduce(into: 0) { count, character in if character == "\n" { count += 1 } }
        return .init(title: "Log", summary: "Activity log (\(lines) lines)", body: text)
    }
}
