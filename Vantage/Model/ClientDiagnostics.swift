import Foundation
import VantageCore
#if canImport(UIKit)
import UIKit
#endif

/// Casement's own log and crash reports on this device, and the report Settings › Help ›
/// Report a Problem makes from them. Nothing here sends anything: the person shares the file.
enum ClientDiagnostics {
    private static let log = Log(.diagnostics)

    /// Library/Logs/Casement in the app's own container: never synced, excluded from backups.
    nonisolated static let logDirectory = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appending(path: "Logs/Casement", directoryHint: .isDirectory)

    /// At launch: the log file, MetricKit, and a flush whenever the app leaves the screen.
    static func start() {
        LogFile.shared.start(in: logDirectory, launchLine: "Casement \(AppInfo.versionString) on \(deviceLine)")
        Task.detached(priority: .utility) {
            CrashDiagnostics.shared.start(in: logDirectory.appending(path: "Diagnostics", directoryHint: .isDirectory))
        }
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in
            LogFile.shared.flush()
        }
        #endif
        #if DEBUG
        // `-VantageTestCrash 1`: crash 3 s after launch, to check MetricKit delivers a crash
        // report at the next launch (Report a Problem lists it under Crash and hang reports).
        if UserDefaults.standard.bool(forKey: "VantageTestCrash") {
            log.fault("test crash requested (-VantageTestCrash); crashing in 3 s")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                LogFile.shared.flush()
                fatalError("deliberate test crash (-VantageTestCrash)")
            }
        }
        #endif
    }

    /// Clear Logs: the log file and the kept crash reports.
    static func clearLogs() {
        LogFile.shared.clear()
        CrashDiagnostics.shared.clear()
        log.notice("logs and crash reports cleared from Settings")
    }

    // MARK: This device

    /// "iPhone18,1 (Simulator), iOS 27.2 (24C101)"
    static var deviceLine: String { "\(modelIdentifier), \(osLine)" }

    static var modelIdentifier: String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return "\(simulated) (Simulator)" }
        let key = { () -> String in
            #if os(macOS)
            "hw.model"
            #else
            "hw.machine"
            #endif
        }()
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 else { return "unknown model" }
        var value = [CChar](repeating: 0, count: size)
        guard sysctlbyname(key, &value, &size, nil, 0) == 0 else { return "unknown model" }
        let model = String(decoding: value.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return ProcessInfo.processInfo.isiOSAppOnMac ? "\(model) (iPad app on a Mac)" : model
    }

    static var osLine: String {
        let version = ProcessInfo.processInfo.operatingSystemVersionString.replacingOccurrences(of: "Version ", with: "")
        #if os(macOS)
        return "macOS \(version)"
        #elseif os(visionOS)
        return "visionOS \(version)"
        #else
        return "\(LocalDevice.noun == "iPad" ? "iPadOS" : "iOS") \(version)"
        #endif
    }

    // MARK: The report

    /// Everything the report holds, gathered now; the file is made when it's shared.
    static func makeReport(devices: [SavedDevice]) async -> ProblemReport {
        let app = appSection()
        let connections = connectionsSection(devices)
        let settings = settingsSection()
        let terms = redactionTerms(devices)
        return await Task.detached(priority: .userInitiated) {
            ProblemReport(product: "Casement",
                          sections: [app, connections, settings, .crashReports(), .recentLog()],
                          redactor: ReportRedactor(terms: terms))
        }.value
    }

    /// The bug form, with the version details filled in (never the log: that's the file).
    static func issueURL(whatHappened: String, devices: [SavedDevice]) -> URL {
        var fields = ["versions": "Casement \(AppInfo.versionString), \(deviceLine)",
                      "client": clientDropdown,
                      "what": whatHappened]
        let platforms = Set(devices.map(\.platform))
        if platforms == [.windows] { fields["host"] = "Windows PC" } else if platforms == [.macOS] { fields["host"] = "Mac" }
        let redactor = ReportRedactor(terms: redactionTerms(devices))
        return ProblemReport.issueURL(title: "", fields: fields.mapValues(redactor.redact))
    }

    private static var clientDropdown: String {
        #if os(macOS)
        "Mac"
        #elseif os(visionOS)
        "Apple Vision Pro"
        #else
        ProcessInfo.processInfo.isiOSAppOnMac ? "Mac" : LocalDevice.noun
        #endif
    }

    private static func appSection() -> ProblemReport.Section {
        var lines = ["Casement \(AppInfo.versionString)", deviceLine,
                     "Language: \(Locale.preferredLanguages.first ?? "unknown")",
                     "Low Power Mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off")",
                     "Thermal state: \(thermalState)"]
        #if DEBUG
        lines.append("Debug build")
        #endif
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return .init(title: "App and device", summary: "Casement \(AppInfo.versionString), \(osLine.split(separator: " ").first ?? "") \(os.majorVersion).\(os.minorVersion)", lines: lines)
    }

    private static var thermalState: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    /// Each saved computer as "Computer N", with how this device last reached it; no names or addresses.
    private static func connectionsSection(_ devices: [SavedDevice]) -> ProblemReport.Section {
        let ordered = devices.sorted { ($0.lastConnected ?? .distantPast) > ($1.lastConnected ?? .distantPast) }
        let lines = ordered.enumerated().map { index, device -> String in
            let history = ConnectionHistory.entry(for: device.id)
            var parts = ["Computer \(index + 1): \(device.platform == .windows ? "PC" : "Mac")",
                         "\(device.connectionCount) connection\(device.connectionCount == 1 ? "" : "s")"]
            // When the last session ended, as Info says (the history keeps when it began).
            if let last = device.lastConnected ?? history?.lastConnected {
                // The route as the device names it everywhere (GLOSSARY.md, Route); no address.
                let route: String = if ConnectionHistory.Route.testHostName(device.host) != nil {
                    " on this Mac"
                } else {
                    switch history?.route {
                    case .tailscale?: " over Tailscale"
                    case .localNetwork?: " over the local network"
                    case .privateAddress?: " at its private address"
                    case nil: ""
                    }
                }
                parts.append("last \(ProblemReport.relative(last))\(route)")
            } else {
                parts.append("never connected from this device")
            }
            if let first = history?.firstConnected { parts.append("first \(ProblemReport.stamp(first))") }
            parts.append(device.hostPublicKey == nil ? "identity not yet saved" : "identity saved")
            if device.homeAddress != nil { parts.append("home address saved") }
            if let quality = device.quality { parts.append("quality \(quality.rawValue)") }
            if let fit = device.useVirtualDisplay { parts.append("fit display \(fit ? "on" : "off")") }
            if device.playMacAudio == true { parts.append("sound on") }
            if device.curtain == true { parts.append("curtain on") }
            return parts.joined(separator: ", ")
        }
        let summary = devices.isEmpty ? "Recent connections (none)"
            : "Recent connections to \(devices.count) computer\(devices.count == 1 ? "" : "s")"
        return .init(title: "Computers and connections", summary: summary, lines: lines)
    }

    private static func settingsSection() -> ProblemReport.Section {
        let lines = ProblemReport.settingsLines(.standard, prefixes: ["vantage."])
        return .init(title: "Settings", summary: "Settings (\(lines.count))", lines: lines)
    }

    /// Names and addresses to take out wherever they turn up.
    static func redactionTerms(_ devices: [SavedDevice]) -> [String] {
        var terms = devices.flatMap { [$0.name, $0.host, $0.homeAddress].compactMap { $0 } }
        #if os(macOS)
        terms += [NSFullUserName(), NSUserName()]
        #endif
        return terms
    }
}
