import CryptoKit
import Foundation

/// This device's own short log: the same redacted lines `Log` sends to `os.Logger`, kept across
/// launches (`OSLogStore` only reads the current process on iOS) for Report a Problem. Two
/// files, `casement.log` and the one before it, `casement.1.log`, each at most `segmentLimit`
/// bytes, so the whole log never passes twice that: when the current one fills, it replaces the
/// older one and a new one starts. Lines go through `ReportRedactor` before they're written,
/// on a utility queue of the file's own, and reach the disk in batches (at once for errors), so
/// logging costs the caller only a string.
///
/// The folder is set once at launch (`start(in:)`): the client's is Library/Logs/Casement in its
/// own container, the host's ~/Library/Logs/Casement Host. It's excluded from backups and never
/// synced; on iPhone and iPad the files are protected while the device is locked (complete
/// unless already open, so a session kept in the background can still write). Until `start`,
/// lines wait in memory (at most `pendingLimit`); a process that never starts it (tests) writes
/// nothing.
public final class LogFile: @unchecked Sendable {
    public static let shared = LogFile()

    public static let fileName = "casement.log"
    public static let previousFileName = "casement.1.log"

    public let segmentLimit: Int
    private let pendingLimit = 400
    private let queue = DispatchQueue(label: "casement.log-file", qos: .utility)

    // Queue state.
    private var directory: URL?
    private var handle: FileHandle?
    private var currentSize = 0
    private var buffer = Data()
    private var pending: [String] = []
    private var flushScheduled = false
    private var redactor = ReportRedactor()
    /// Names to keep out of the file, by who gave them (`keepOut`).
    private var namesBySource: [String: [String]] = [:]
    private let timestamps: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    // Tag salt, read from any thread (locked).
    private let saltLock = NSLock()
    private var salt = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }) // until `start` loads the kept one

    public init(segmentLimit: Int = 256 * 1024) {
        self.segmentLimit = segmentLimit
    }

    /// Starts writing into `directory` (created if needed). `launchLine` opens this launch's
    /// lines, e.g. "Casement 1.2 (11) on iPhone, iOS 27.2".
    public func start(in directory: URL, launchLine: String) {
        queue.async { // the folder and file are made off the caller's thread; lines after this wait behind it
            guard self.directory == nil else { return }
            do {
                try Self.prepare(directory)
            } catch {
                return // nothing to write into; lines keep going to os.Logger
            }
            self.directory = directory
            self.loadSalt(in: directory)
            let zone = TimeZone.current.abbreviation() ?? TimeZone.current.identifier
            self.enqueue(self.stamp(Date(), "N", "diagnostics", "— \(launchLine) launched (times are \(zone)) —"))
            for line in self.pending { self.enqueue(line) }
            self.pending.removeAll()
            self.flushNow()
        }
    }

    public var isStarted: Bool { queue.sync { directory != nil } }

    /// Names this device knows (its computers, the devices paired with this Mac, this Mac's own)
    /// are written `<name>`, whatever a line marked public: a net under the call sites' privacy,
    /// since a refusal's or an error's words can carry a computer's name. `source` replaces what it
    /// gave before. Lines already waiting to be written are redacted when they were logged.
    public func keepOut(_ names: [String], from source: String) {
        queue.async {
            self.namesBySource[source] = names
            self.redactor = ReportRedactor(terms: Array(self.namesBySource.values.joined()))
        }
    }

    func append(_ text: String, level: LogLevel, category: String) {
        let date = Date()
        queue.async {
            let line = self.stamp(date, level.letter, category, self.redactor.redact(text))
            guard self.directory != nil else {
                if self.pending.count < self.pendingLimit { self.pending.append(line) }
                return
            }
            self.enqueue(line)
            if level >= .error || self.buffer.count >= 16 * 1024 {
                self.flushNow()
            } else if !self.flushScheduled {
                self.flushScheduled = true
                self.queue.asyncAfter(deadline: .now() + 1) { self.flushNow() }
            }
        }
    }

    /// Everything kept, oldest first.
    public func contents() -> String {
        queue.sync {
            flushNow()
            guard let directory else { return "" }
            let older = (try? String(contentsOf: directory.appending(path: Self.previousFileName), encoding: .utf8)) ?? ""
            let current = (try? String(contentsOf: directory.appending(path: Self.fileName), encoding: .utf8)) ?? ""
            return older + current
        }
    }

    /// Writes what's waiting now (before the app is suspended, or a report is built).
    public func flush() { queue.sync { flushNow() } }

    /// Deletes both files and starts an empty one (Clear Logs). Tags change too, so lines from
    /// before can't be matched with lines after.
    public func clear() {
        queue.sync {
            buffer.removeAll()
            try? handle?.close()
            handle = nil
            currentSize = 0
            guard let directory else { return }
            let fm = FileManager.default
            for name in [Self.fileName, Self.previousFileName, "tag-salt"] {
                try? fm.removeItem(at: directory.appending(path: name))
            }
            loadSalt(in: directory)
            enqueue(stamp(Date(), "N", "diagnostics", "logs cleared"))
            flushNow()
        }
    }

    /// The size of both files on disk, in bytes.
    public func sizeOnDisk() -> Int {
        queue.sync {
            flushNow()
            guard let directory else { return 0 }
            return [Self.fileName, Self.previousFileName].reduce(0) { total, name in
                let size = (try? FileManager.default.attributesOfItem(atPath: directory.appending(path: name).path)[.size]) as? Int
                return total + (size ?? 0)
            }
        }
    }

    /// A short tag for a private value (`.private(mask: .hash)`): the same for the same value on
    /// this device until Clear Logs, and meaningless anywhere else.
    func tag(for value: String) -> String {
        saltLock.lock()
        let salt = self.salt
        saltLock.unlock()
        var hasher = SHA256()
        hasher.update(data: salt)
        hasher.update(data: Data(value.utf8))
        return hasher.finalize().prefix(3).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Queue work

    private func stamp(_ date: Date, _ level: Character, _ category: String, _ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ⏎ ")
        return "\(timestamps.string(from: date)) \(level) \(category): \(flat)\n"
    }

    private func enqueue(_ line: String) {
        buffer.append(Data(line.utf8))
    }

    private func flushNow() {
        flushScheduled = false
        guard !buffer.isEmpty, let directory else { return }
        if currentSize + buffer.count > segmentLimit, currentSize > 0 { rotate(in: directory) }
        if handle == nil { open(in: directory) }
        guard let handle else { buffer.removeAll(); return }
        // One batch never passes the limit alone either: keep its newest lines.
        if buffer.count > segmentLimit {
            buffer = Self.newestLines(of: buffer, fitting: segmentLimit)
        }
        do {
            try handle.write(contentsOf: buffer)
            currentSize += buffer.count
        } catch {
            try? handle.close()
            self.handle = nil // locked device, full disk: drop this batch, try again later
        }
        buffer.removeAll(keepingCapacity: true)
    }

    private func open(in directory: URL) {
        let url = directory.appending(path: Self.fileName)
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: Self.fileAttributes)
        }
        handle = try? FileHandle(forWritingTo: url)
        currentSize = Int((try? handle?.seekToEnd()) ?? 0)
    }

    private func rotate(in directory: URL) {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        let current = directory.appending(path: Self.fileName)
        let previous = directory.appending(path: Self.previousFileName)
        try? fm.removeItem(at: previous)
        try? fm.moveItem(at: current, to: previous)
        currentSize = 0
    }

    private func loadSalt(in directory: URL) {
        let url = directory.appending(path: "tag-salt")
        var data = (try? Data(contentsOf: url)) ?? Data()
        if data.count != 16 {
            data = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
            FileManager.default.createFile(atPath: url.path, contents: data, attributes: Self.fileAttributes)
        }
        saltLock.lock()
        salt = data
        saltLock.unlock()
    }

    private static var fileAttributes: [FileAttributeKey: Any] {
        #if os(iOS) || os(visionOS)
        [.protectionKey: FileProtectionType.completeUnlessOpen, .posixPermissions: 0o600]
        #else
        [.posixPermissions: 0o600]
        #endif
    }

    private static func prepare(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    static func newestLines(of data: Data, fitting limit: Int) -> Data {
        var tail = data.suffix(limit)
        if let newline = tail.firstIndex(of: UInt8(ascii: "\n")) { tail = tail[tail.index(after: newline)...] }
        return Data(tail)
    }
}
