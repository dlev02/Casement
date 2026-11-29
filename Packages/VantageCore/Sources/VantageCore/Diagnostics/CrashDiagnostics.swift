import CryptoKit
import Foundation
#if canImport(MetricKit)
import MetricKit
#endif

/// MetricKit's crash, hang and exception diagnostics from earlier launches, kept beside the log
/// (`Diagnostics/`, the newest `keepLimit`, each at most `sizeLimit` bytes) for Report a
/// Problem. The system delivers them on its own schedule, usually at the next launch; nothing
/// is sent anywhere.
public final class CrashDiagnostics: NSObject, @unchecked Sendable {
    public static let shared = CrashDiagnostics()

    public static let keepLimit = 5
    public static let sizeLimit = 256 * 1024

    private let log = Log(.diagnostics)
    private let lock = NSLock()
    private var directory: URL?

    /// One kept payload: when it came, what it holds (for the list), and its JSON.
    public struct Payload: Sendable {
        public let received: Date
        public let summary: String
        public let json: String
    }

    /// Starts listening, keeping payloads in `directory`.
    public func start(in directory: URL) {
        lock.lock()
        let started = self.directory != nil
        if !started { self.directory = directory }
        lock.unlock()
        guard !started else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        #if canImport(MetricKit) && !os(tvOS) && !os(watchOS)
        MXMetricManager.shared.add(self)
        // Ones delivered before this launch subscribed.
        let past = MXMetricManager.shared.pastDiagnosticPayloads
        if !past.isEmpty { keep(past.map { $0.jsonRepresentation() }) }
        log.info("MetricKit diagnostics: listening (\(self.payloads().count) kept)")
        #endif
    }

    /// The kept payloads, newest first.
    public func payloads() -> [Payload] {
        guard let directory = currentDirectory() else { return [] }
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? [])
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        return files.compactMap { url in
            guard let data = try? Data(contentsOf: url), let json = String(data: data, encoding: .utf8) else { return nil }
            let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return Payload(received: date, summary: Self.summarize(data), json: json)
        }
    }

    public func clear() {
        guard let directory = currentDirectory() else { return }
        for url in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func currentDirectory() -> URL? {
        lock.lock(); defer { lock.unlock() }
        return directory
    }

    func keep(_ payloads: [Data]) {
        guard let directory = currentDirectory() else { return }
        let fm = FileManager.default
        let existing = Set(((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).compactMap { $0.split(separator: "-").last.map(String.init) })
        for (index, data) in payloads.enumerated() {
            // The same payload can come again (`pastDiagnosticPayloads` at every launch).
            let digest = SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined() + ".json"
            guard !existing.contains(digest) else { continue }
            let name = "\(Int(Date().timeIntervalSince1970 * 1000) + index)-\(digest)"
            let kept = data.count > Self.sizeLimit ? Data(data.prefix(Self.sizeLimit)) : data
            fm.createFile(atPath: directory.appending(path: name).path, contents: kept, attributes: [.posixPermissions: 0o600])
            log.notice("MetricKit diagnostic payload kept: \(Self.summarize(data), privacy: .public) (\(data.count) bytes)")
        }
        let files = ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in files.dropFirst(Self.keepLimit) { try? fm.removeItem(at: old) }
    }

    /// "1 crash (EXC_BAD_ACCESS / SIGSEGV), 1 hang (2.1 s)" from a payload's JSON.
    static func summarize(_ data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "unreadable payload" }
        var parts: [String] = []
        if let crashes = object["crashDiagnostics"] as? [[String: Any]], !crashes.isEmpty {
            let kinds = crashes.map { crash -> String in
                let meta = crash["diagnosticMetaData"] as? [String: Any] ?? [:]
                let exception = meta["exceptionType"].map { "exception \($0)" }
                let signal = meta["signal"].map { "signal \($0)" }
                let reason = (meta["terminationReason"] as? String).map { String($0.prefix(80)) }
                return [exception, signal, reason].compactMap { $0 }.joined(separator: ", ")
            }
            parts.append("\(crashes.count) crash\(crashes.count == 1 ? "" : "es") (\(kinds.joined(separator: "; ")))")
        }
        if let hangs = object["hangDiagnostics"] as? [[String: Any]], !hangs.isEmpty {
            let durations = hangs.compactMap { ($0["diagnosticMetaData"] as? [String: Any])?["hangDuration"] as? String }
            parts.append("\(hangs.count) hang\(hangs.count == 1 ? "" : "s") (\(durations.joined(separator: ", ")))")
        }
        for (key, name) in [("cpuExceptionDiagnostics", "CPU exception"), ("diskWriteExceptionDiagnostics", "disk-write exception"),
                            ("appLaunchDiagnostics", "slow launch")] {
            if let list = object[key] as? [Any], !list.isEmpty { parts.append("\(list.count) \(name)\(list.count == 1 ? "" : "s")") }
        }
        return parts.isEmpty ? "no diagnostics" : parts.joined(separator: ", ")
    }
}

#if canImport(MetricKit) && !os(tvOS) && !os(watchOS)
extension CrashDiagnostics: MXMetricManagerSubscriber {
    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        keep(payloads.map { $0.jsonRepresentation() })
    }
}
#endif
