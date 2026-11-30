import AppKit
import ApplicationServices
import CoreGraphics
import CoreMedia
import Foundation
import SystemConfiguration
import UniformTypeIdentifiers
import UserNotifications
import VantageCore
import VideoToolbox

/// Casement Host's own log and crash reports, and the report Settings › Help (and the menu's
/// More) makes from them: Save a Report… writes one file and shows it in Finder; Report a
/// Problem… opens the bug form with the versions filled in. Nothing is sent by the host.
@MainActor
enum HostDiagnostics {
    private static let log = Log(.diagnostics)

    /// ~/Library/Logs/Casement Host; a synthetic test host keeps its own beside it, one per
    /// port, so test runs never write into the real host's log.
    nonisolated static let logDirectory: URL = {
        let base = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/Casement Host", directoryHint: .isDirectory)
        let options = HostOptions.shared
        return options.syntheticCapture ? base.appending(path: "Synthetic \(options.port)", directoryHint: .isDirectory) : base
    }()

    nonisolated static var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }

    /// Before anything else runs (`HostEntry.main`).
    nonisolated static func start() {
        LogFile.shared.start(in: logDirectory, launchLine: "Casement Host \(version) on \(macLine)\(HostOptions.shared.syntheticCapture ? ", synthetic" : "")")
        Task.detached(priority: .utility) {
            CrashDiagnostics.shared.start(in: logDirectory.appending(path: "Diagnostics", directoryHint: .isDirectory))
        }
    }

    /// After launch: `--write-report <path>` (DEBUG) writes a report there without any window,
    /// for checking one from a script.
    static func runLaunchRequests(controller: HostController) {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "--write-report"), index + 1 < args.count {
            let url = URL(fileURLWithPath: args[index + 1])
            Task {
                try? await Task.sleep(for: .seconds(2)) // let the listener and Tailscale state settle
                let report = await makeReport(controller: controller)
                do {
                    try report.text(whatHappened: "--write-report").write(to: url, atomically: true, encoding: .utf8)
                    log.notice("--write-report: wrote \(url.lastPathComponent, privacy: .public)")
                } catch {
                    log.error("--write-report: couldn't write the report: \(error)")
                }
            }
        }
        #endif
    }

    static func clearLogs() {
        LogFile.shared.clear()
        CrashDiagnostics.shared.clear()
        log.notice("logs and crash reports cleared from Settings")
    }

    // MARK: Actions

    /// Asks where (the Desktop by default), writes the file, and shows it in Finder.
    static func saveReport(controller: HostController, whatHappened: String = "") {
        Task {
            let report = await makeReport(controller: controller)
            let panel = NSSavePanel()
            panel.nameFieldStringValue = report.fileName
            panel.allowedContentTypes = [.plainText]
            panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            NSApp.activate()
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do {
                try report.text(whatHappened: whatHappened).write(to: url, atomically: true, encoding: .utf8)
                log.notice("report saved (\(url.lastPathComponent, privacy: .public))")
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                log.error("couldn't save the report: \(error)")
                NSAlert(error: error).runModal()
            }
        }
    }

    /// The bug form with the versions filled in (the person attaches a saved report).
    static func openIssue(controller: HostController, whatHappened: String = "") {
        let redactor = ReportRedactor(terms: localTerms(controller))
        let fields = ["versions": "Casement Host \(version), \(macLine)", "host": "Mac", "what": whatHappened]
        let url = ProblemReport.issueURL(title: "", fields: fields.mapValues(redactor.redact))
        log.notice("opening the bug form")
        NSWorkspace.shared.open(url)
    }

    // MARK: The report

    static func makeReport(controller: HostController) async -> ProblemReport {
        let notifications = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        let state = StateSnapshot(controller: controller, notifications: notifications)
        let localTerms = localTerms(controller)
        return await Task.detached(priority: .userInitiated) {
            var terms = localTerms
            let tailscale = tailscaleSection(terms: &terms)
            let sections: [ProblemReport.Section] = [state.appSection(), state.permissionsSection(), displaysSection(),
                                                     encoderSection(), tailscale, state.devicesSection(), settingsSection(),
                                                     .crashReports(), .recentLog()]
            return ProblemReport(product: "Casement Host", sections: sections, redactor: ReportRedactor(terms: terms))
        }.value
    }

    /// This Mac's and its people's names, and every paired device's.
    private static func localTerms(_ controller: HostController) -> [String] {
        var terms = controller.trustedClients.map(\.name) + controller.connectedDevices.map(\.name)
        terms += [SCDynamicStoreCopyComputerName(nil, nil) as String?, SCDynamicStoreCopyLocalHostName(nil) as String?,
                  NSFullUserName(), NSUserName(), controller.tailscaleSelfName].compactMap { $0 }
        return terms
    }

    nonisolated static var macLine: String {
        "\(sysctl("hw.model") ?? "Mac"), macOS \(ProcessInfo.processInfo.operatingSystemVersionString.replacingOccurrences(of: "Version ", with: ""))"
    }

    nonisolated private static func sysctl(_ key: String) -> String? {
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var value = [CChar](repeating: 0, count: size)
        guard sysctlbyname(key, &value, &size, nil, 0) == 0 else { return nil }
        return String(decoding: value.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// What the controller knows, read on the main actor; the sections are made from it elsewhere.
    private nonisolated struct StateSnapshot: Sendable {
        let status: String
        let synthetic: Bool
        let port: UInt16
        let localNetwork: Bool
        let screenRecording: Bool
        let accessibility: Bool
        let notifications: String
        let devices: [(model: String?, paired: Date, lastConnected: Date?, route: String?, connectedNow: Bool)]
        let live: [String]

        @MainActor init(controller: HostController, notifications: UNAuthorizationStatus) {
            status = switch controller.status {
            case .idle: "not listening"
            case .listening: "ready"
            case .connected(let count): "\(count) connected"
            case .error(let message): "can't accept connections: \(message)"
            }
            synthetic = HostOptions.shared.syntheticCapture
            port = HostOptions.shared.port
            localNetwork = controller.localNetworkEnabled
            screenRecording = CGPreflightScreenCaptureAccess()
            accessibility = AXIsProcessTrusted()
            self.notifications = switch notifications {
            case .authorized, .provisional, .ephemeral: "allowed"
            case .denied: "turned off"
            case .notDetermined: "not asked yet"
            @unknown default: "unknown"
            }
            let connected = Set(controller.connectedDevices.map(\.fingerprint))
            devices = controller.trustedClients
                .sorted { ($0.lastConnectedAt ?? $0.addedAt) > ($1.lastConnectedAt ?? $1.addedAt) }
                .map { ($0.model, $0.addedAt, $0.lastConnectedAt, $0.lastRoute, connected.contains($0.fingerprint)) }
            live = controller.connectedDevices.compactMap { device in
                guard let stats = controller.sessionStats[device.id] else { return "\(device.model) over \(device.reach)" }
                let fps = stats.framesPerSecond.map { String(format: "%.0f fps", $0) } ?? "no frames yet"
                let rate = stats.kilobitsPerSecond.map { String(format: "%.1f Mb/s", $0 / 1000) } ?? "-"
                return "\(device.model) over \(stats.reach): display \(stats.display.pixelWidth)x\(stats.display.pixelHeight)\(stats.display.isVirtual ? " (fitted)" : ""), \(stats.codec.rawValue), \(stats.quality.rawValue), \(fps), \(rate) (target \(stats.targetKbps) kb/s)"
            }
        }

        func appSection() -> ProblemReport.Section {
            var lines = ["Casement Host \(HostDiagnostics.version)", HostDiagnostics.macLine,
                         "Listener: \(status), port \(port)", "Local network connections: \(localNetwork ? "on" : "off")"]
            #if DEBUG
            lines.append("Debug build")
            #endif
            if synthetic { lines.append("Synthetic test host (no real screen, input or Tailscale)") }
            lines += live.map { "Streaming to \($0)" }
            return .init(title: "App and Mac", summary: "Casement Host \(HostDiagnostics.version), macOS \(ProcessInfo.processInfo.operatingSystemVersion.majorVersion).\(ProcessInfo.processInfo.operatingSystemVersion.minorVersion)", lines: lines)
        }

        func permissionsSection() -> ProblemReport.Section {
            let lines = ["Screen Recording: \(screenRecording ? "allowed" : "not allowed")",
                         "Accessibility: \(accessibility ? "allowed" : "not allowed")",
                         "Notifications: \(notifications)"]
            return .init(title: "Permissions", summary: "Permissions", lines: lines)
        }

        func devicesSection() -> ProblemReport.Section {
            let lines = devices.enumerated().map { index, device in
                var parts = ["Device \(index + 1): \(device.model ?? "older pairing, model unknown")", "paired \(ProblemReport.stamp(device.paired))"]
                if let last = device.lastConnected {
                    parts.append("last connected \(ProblemReport.relative(last))\(device.route.map { " over \($0)" } ?? "")")
                }
                if device.connectedNow { parts.append("connected now") }
                return parts.joined(separator: ", ")
            }
            let summary = devices.isEmpty ? "Paired devices (none)" : "Paired devices (\(devices.count))"
            return .init(title: "Paired devices", summary: summary, lines: lines)
        }
    }

    nonisolated private static func displaysSection() -> ProblemReport.Section {
        guard !HostOptions.shared.syntheticCapture else {
            return .init(title: "Displays", summary: "Displays (pretend)", lines: ["Not checked: synthetic test host (a pretend display)"])
        }
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let lines = ids.prefix(Int(count)).enumerated().map { index, id -> String in
            let mode = CGDisplayCopyDisplayMode(id)
            let size = mode.map { "\($0.pixelWidth)x\($0.pixelHeight) pixels, \($0.width)x\($0.height) points" } ?? "unknown size"
            let refresh = mode.map { String(format: "%.0f Hz", $0.refreshRate) } ?? ""
            var kinds: [String] = []
            if CGDisplayIsMain(id) != 0 { kinds.append("main") }
            if CGDisplayIsBuiltin(id) != 0 { kinds.append("built-in") }
            if CGDisplayIsAsleep(id) != 0 { kinds.append("asleep") }
            if CGDisplayIsInMirrorSet(id) != 0 { kinds.append("mirrored") }
            return "Display \(index + 1): \(size), \(refresh)\(kinds.isEmpty ? "" : ", " + kinds.joined(separator: ", "))"
        }
        return .init(title: "Displays", summary: "Displays (\(count))", lines: lines)
    }

    nonisolated private static func encoderSection() -> ProblemReport.Section {
        var list: CFArray?
        VTCopyVideoEncoderList(nil, &list)
        let encoders = (list as? [[String: Any]]) ?? []
        func hardware(_ codec: CMVideoCodecType) -> Bool {
            encoders.contains { entry in
                (entry[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value == codec
                    && (entry[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool) == true
            }
        }
        let lines = ["HEVC hardware encoder: \(hardware(kCMVideoCodecType_HEVC) ? "yes" : "no")",
                     "H.264 hardware encoder: \(hardware(kCMVideoCodecType_H264) ? "yes" : "no")",
                     "Encoders listed: \(encoders.count)"]
        return .init(title: "Video encoder", summary: "Video encoders", lines: lines)
    }

    /// Whether Tailscale is up and how many peers it sees; never their names or addresses
    /// (which go into `terms`, so they're taken out wherever else they appear).
    nonisolated private static func tailscaleSection(terms: inout [String]) -> ProblemReport.Section {
        guard !HostOptions.shared.syntheticCapture else {
            return .init(title: "Tailscale", summary: "Tailscale (not used by a synthetic host)", lines: ["Not checked: synthetic test host"])
        }
        guard TailscaleCLI.executablePath != nil else {
            return .init(title: "Tailscale", summary: "Tailscale (not found)", lines: ["Tailscale's command-line tool wasn't found"])
        }
        do {
            let status = try TailscaleCLI.status()
            let peers = Array(status.peers?.values ?? [:].values)
            terms += [status.selfNode?.hostName, status.selfNode?.dnsName, status.magicDNSSuffix].compactMap { $0 }
            terms += peers.flatMap { [$0.hostName, $0.dnsName].compactMap { $0 } }
            let lines = ["State: \(status.backendState ?? "unknown")",
                         "This Mac online: \(status.selfNode?.online.map { $0 ? "yes" : "no" } ?? "unknown")",
                         "Peers: \(peers.count), \(peers.filter { $0.online == true }.count) online, \(peers.filter { $0.relay?.isEmpty == false && $0.curAddr?.isEmpty != false }.count) relayed"]
            return .init(title: "Tailscale", summary: "Tailscale", lines: lines)
        } catch {
            return .init(title: "Tailscale", summary: "Tailscale (couldn't read its state)",
                         lines: ["tailscale status failed: \(String(describing: error))",
                                 "Tailscale address on this Mac: \(TailscaleCLI.hasTailscaleAddress() ? "yes" : "no")"])
        }
    }

    nonisolated private static func settingsSection() -> ProblemReport.Section {
        let lines = ProblemReport.settingsLines(.standard, prefixes: ["vantage.", "dictation.", "power.", "updates.", "setup.", "menu.",
                                                                     "files.", "arrival", "confirmRestart", "curtain."],
                                                skipping: ["vantage.trustedClients"])
        return .init(title: "Settings", summary: "Settings (\(lines.count))", lines: lines)
    }
}
