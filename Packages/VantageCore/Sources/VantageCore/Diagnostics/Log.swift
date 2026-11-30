import Foundation
import os

/// The one logging helper for the client, the host and this package: `os.Logger` underneath,
/// so lines show in Console and `log stream` as before, and every line at `info` or above also
/// goes, already redacted, to this device's own short log (`LogFile`), which Report a Problem
/// attaches. Call sites read like `os.Logger`'s:
///
///     private let log = Log(.session)
///     log.info("connecting to \(name, privacy: .private(mask: .hash)) over \(route, privacy: .public)")
///
/// Privacy follows `os.Logger`'s defaults: numbers and Booleans are public, everything else is
/// private unless marked `.public`. A private value is written as `<private>` (in Console too:
/// the line goes to `os.Logger` already redacted); `.private(mask: .hash)` writes a short tag
/// that stays the same for the same value on this device, so lines about one computer can be
/// followed without naming it. Names, addresses, file names, clipboard and dictation text,
/// pairing codes and keys are never `.public`. An `Error` interpolates as its description with
/// its domain and code, so a line keeps the system's error code.
public struct Log: Sendable {
    public let category: LogCategory
    private let logger: Logger
    private let osLog: OSLog

    public init(_ category: LogCategory) {
        self.category = category
        osLog = OSLog(subsystem: Log.subsystem, category: category.rawValue)
        logger = Logger(osLog)
    }

    /// The subsystem every line goes under: the host's when this process is Casement Host. They
    /// keep the old `com.benjaminlevinson.vantage…` namespaces, so existing `log stream`
    /// predicates still match.
    public static let subsystem: String = {
        let isHost = Bundle.main.bundleIdentifier?.hasSuffix(".host") == true
            || Bundle.main.bundleURL.lastPathComponent == "Casement Host.app"
        return isHost ? "com.benjaminlevinson.vantage.host" : "com.benjaminlevinson.vantage"
    }()

    /// Built only while something is listening for debug lines; never written to the file.
    public func debug(_ message: @autoclosure () -> LogMessage) {
        guard osLog.isEnabled(type: .debug) else { return }
        let text = message().text
        logger.debug("\(text, privacy: .public)")
    }

    public func info(_ message: LogMessage) { write(message, level: .info) }
    public func notice(_ message: LogMessage) { write(message, level: .notice) }
    public func warning(_ message: LogMessage) { write(message, level: .warning) }
    public func error(_ message: LogMessage) { write(message, level: .error) }
    public func fault(_ message: LogMessage) { write(message, level: .fault) }

    private func write(_ message: LogMessage, level: LogLevel) {
        let text = message.text
        switch level {
        case .info: logger.info("\(text, privacy: .public)")
        case .notice: logger.notice("\(text, privacy: .public)")
        case .warning: logger.warning("\(text, privacy: .public)")
        case .error: logger.error("\(text, privacy: .public)")
        case .fault: logger.fault("\(text, privacy: .public)")
        }
        LogFile.shared.append(text, level: level, category: category.rawValue)
    }
}

public enum LogLevel: Int, Sendable, Comparable {
    case info, notice, warning, error, fault

    /// One letter in the file: I, N, W, E, F.
    var letter: Character {
        switch self {
        case .info: "I"
        case .notice: "N"
        case .warning: "W"
        case .error: "E"
        case .fault: "F"
        }
    }

    public static func < (a: LogLevel, b: LogLevel) -> Bool { a.rawValue < b.rawValue }
}

/// Where a line comes from. Use the closest existing one; a new area gets a new constant here,
/// so a typo can't start a category nobody filters for.
public struct LogCategory: RawRepresentable, Hashable, Sendable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }
}

public extension LogCategory {
    // Both sides
    /// Connecting, the handshake, reconnects, the client's session lifecycle.
    static let client: Self = "client"
    /// One screen session: the host's `HostSession`, the client's `ScreenSessionModel`.
    static let session: Self = "session"
    /// The framed transport (`MessageChannel`).
    static let channel: Self = "channel"
    static let files: Self = "files"
    static let dictation: Self = "dictation"
    static let audio: Self = "audio"
    static let clipboard: Self = "clipboard"
    static let apps: Self = "apps"
    static let windows: Self = "windows"
    /// Report a Problem, MetricKit payloads, the log file itself.
    static let diagnostics: Self = "diagnostics"
    /// Permission states and their changes (Screen Recording, Accessibility, Local Network, Microphone…).
    static let permissions: Self = "permissions"

    // The client
    static let video: Self = "video"
    static let discovery: Self = "discovery"
    static let login: Self = "login"
    static let sync: Self = "sync"
    static let lastScreen: Self = "lastScreen"
    /// Cover photos people choose for their computers (`ComputerCoverStore`).
    static let covers: Self = "covers"
    static let secrets: Self = "secrets"
    static let window: Self = "window"
    static let tailscaleAPI: Self = "tailscaleAPI"

    // The host
    static let controller: Self = "controller"
    static let listener: Self = "listener"
    static let trust: Self = "trust"
    static let input: Self = "input"
    static let virtualHID: Self = "virtualhid"
    static let tailscale: Self = "tailscale"
    static let curtain: Self = "curtain"
    static let power: Self = "power"
    static let loginItem: Self = "loginitem"
    static let updates: Self = "updates"
    static let virtualDisplay: Self = "virtualdisplay"
    static let restart: Self = "restart"
    static let commands: Self = "commands"
    static let encoder: Self = "encoder"
    static let capture: Self = "capture"
}

/// How a value is written: the same names as `os.Logger`'s `OSLogPrivacy`.
public struct LogPrivacy: Sendable, Equatable {
    enum Kind: Sendable, Equatable { case `public`, `private`, hash }
    let kind: Kind

    public static let `public` = LogPrivacy(kind: .public)
    public static let `private` = LogPrivacy(kind: .private)
    public static let sensitive = LogPrivacy(kind: .private)
    public static func `private`(mask: Mask) -> LogPrivacy { LogPrivacy(kind: .hash) }
    public static func sensitive(mask: Mask) -> LogPrivacy { LogPrivacy(kind: .hash) }

    public struct Mask: Sendable, Equatable {
        /// A short tag that is the same for the same value on this device and means nothing elsewhere.
        public static let hash = Mask()
    }
}

/// How a floating-point value is written: `.fixed(precision: 1)` (the name `os.Logger` uses).
public struct LogFloatFormat: Sendable {
    let precision: Int
    public static func fixed(precision: Int) -> LogFloatFormat { LogFloatFormat(precision: max(0, precision)) }
}

/// A log line built from string interpolation, with each value written by its privacy.
public struct LogMessage: ExpressibleByStringInterpolation, Sendable {
    public let text: String

    public init(stringLiteral value: String) { text = value }
    public init(stringInterpolation: Interpolation) { text = stringInterpolation.text }

    public struct Interpolation: StringInterpolationProtocol {
        var text = ""

        public init(literalCapacity: Int, interpolationCount: Int) {
            text.reserveCapacity(literalCapacity + interpolationCount * 12)
        }

        public mutating func appendLiteral(_ literal: String) { text += literal }

        public mutating func appendInterpolation(_ value: some CustomStringConvertible, privacy: LogPrivacy = .private) {
            append(value.description, privacy)
        }

        public mutating func appendInterpolation(_ value: some BinaryInteger, privacy: LogPrivacy = .public) {
            append(String(value), privacy)
        }

        public mutating func appendInterpolation(_ value: Double, privacy: LogPrivacy = .public) {
            append(Self.format(value), privacy)
        }

        /// `\(seconds, format: .fixed(precision: 1))`, as with `os.Logger`.
        public mutating func appendInterpolation(_ value: Double, format: LogFloatFormat, privacy: LogPrivacy = .public) {
            append(String(format: "%.\(format.precision)f", value), privacy)
        }

        public mutating func appendInterpolation(_ value: Float, privacy: LogPrivacy = .public) {
            append(Self.format(Double(value)), privacy)
        }

        public mutating func appendInterpolation(_ value: CGFloat, privacy: LogPrivacy = .public) {
            append(Self.format(Double(value)), privacy)
        }

        public mutating func appendInterpolation(_ value: Bool, privacy: LogPrivacy = .public) {
            append(value ? "true" : "false", privacy)
        }

        /// The description, then the domain and code, which outlive any wording.
        public mutating func appendInterpolation(_ error: any Error, privacy: LogPrivacy = .public) {
            append(Self.describe(error), privacy)
        }

        public mutating func appendInterpolation(_ type: any Any.Type, privacy: LogPrivacy = .public) {
            append(String(describing: type), privacy)
        }

        private mutating func append(_ value: String, _ privacy: LogPrivacy) {
            switch privacy.kind {
            case .public: text += value
            case .private: text += "<private>"
            case .hash: text += "<#" + LogFile.shared.tag(for: value) + ">"
            }
        }

        private static func format(_ value: Double) -> String {
            guard value.isFinite else { return String(value) }
            if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
            return String(format: "%.3g", value)
        }

        static func describe(_ error: any Error) -> String {
            let ns = error as NSError
            // A Swift error bridges with its type's name as the domain and its case's index as
            // the code; the case itself, with its payload, says more.
            if ns.domain == String(reflecting: type(of: error)) {
                let described = String(describing: error)
                let localized = (error as? any LocalizedError)?.errorDescription
                return localized.map { "\(described): \($0)" } ?? described
            }
            return "\(ns.localizedDescription) (\(ns.domain) \(ns.code))"
        }
    }
}
