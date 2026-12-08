import Foundation
import os
import VantageCore

/// Reads Tailscale state on the host by shelling out to the `tailscale` CLI, which robustly
/// finds the GUI variant's LocalAPI regardless of the app flavor. Read-only: never runs
/// `up`/`down`/`set`. Every invocation is wrapped in a watchdog so a hung CLI can't block.
nonisolated enum TailscaleCLI {
    private static let log = Log(.tailscale)

    static let candidatePaths = [
        "/usr/local/bin/tailscale",
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale",
    ]

    static var executablePath: String? {
        candidatePaths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    struct Status: Codable, Sendable {
        struct Peer: Codable, Sendable {
            var hostName: String?
            var dnsName: String?
            var tailscaleIPs: [String]?
            var os: String?
            var online: Bool?
            var relay: String?
            var curAddr: String?
            enum CodingKeys: String, CodingKey {
                case hostName = "HostName", dnsName = "DNSName", tailscaleIPs = "TailscaleIPs"
                case os = "OS", online = "Online", relay = "Relay", curAddr = "CurAddr"
            }
        }
        struct SelfNode: Codable, Sendable {
            var hostName: String?
            var dnsName: String?
            var tailscaleIPs: [String]?
            var online: Bool?
            enum CodingKeys: String, CodingKey {
                case hostName = "HostName", dnsName = "DNSName", tailscaleIPs = "TailscaleIPs", online = "Online"
            }
        }
        var backendState: String?
        var magicDNSSuffix: String?
        var selfNode: SelfNode?
        var peers: [String: Peer]?
        enum CodingKeys: String, CodingKey {
            case backendState = "BackendState", magicDNSSuffix = "MagicDNSSuffix"
            case selfNode = "Self", peers = "Peer"
        }
    }

    /// Whether Tailscale is up. The CLI's own state wins when it answers; when it can't be read (not
    /// installed where we look, timed out, or printing a message instead of JSON, as the Mac app's
    /// binary does with "The Tailscale CLI failed to start: …" and exit status 0), a Tailscale
    /// address on one of this Mac's tunnel interfaces says it's running.
    static func isRunning() -> Bool { selfState().running }

    /// `isRunning` and this Mac's MagicDNS name from one `tailscale status` call, without the
    /// peer list (the name is empty when the CLI can't be read).
    static func selfState() -> (running: Bool, dnsName: String) {
        do {
            let status = try status(peers: false)
            return (status.backendState == "Running", status.selfNode?.dnsName ?? "")
        } catch {
            let present = hasTailscaleAddress()
            noteFallback("\(error)", present: present)
            return (present, "")
        }
    }

    static func status(peers: Bool = true) throws -> Status {
        let data = try run(["status", "--json", peers ? "--peers" : "--peers=false"])
        do {
            return try JSONDecoder().decode(Status.self, from: data)
        } catch {
            throw TailscaleError.unreadable(firstLine(of: data))
        }
    }

    /// The first line the CLI printed, short enough for a log line or a report.
    static func firstLine(of data: Data) -> String {
        let text = String(decoding: data.prefix(400), as: UTF8.self)
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "(nothing)" : String(trimmed.prefix(160))
    }

    /// An interface that's up and holds an address in Tailscale's ranges (100.64.0.0/10, or
    /// fd7a:115c:a1e0::/48): what Tailscale's tunnel looks like whichever app variant runs it.
    static func hasTailscaleAddress() -> Bool {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard String(cString: current.pointee.ifa_name).hasPrefix("utun"),
                  (current.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  let address = current.pointee.ifa_addr else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                let bytes = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                    withUnsafeBytes(of: pointer.pointee.sin_addr) { Array($0) }
                }
                if bytes[0] == 100, bytes[1] & 0xC0 == 64 { return true }
            case AF_INET6:
                let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                    withUnsafeBytes(of: pointer.pointee.sin6_addr) { Array($0) }
                }
                if bytes.starts(with: [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0]) { return true }
            default:
                continue
            }
        }
        return false
    }

    private static let fallbackLock = NSLock()
    nonisolated(unsafe) private static var lastFallback: String?

    /// Logs the CLI failing once per distinct failure, not on every refresh.
    private static func noteFallback(_ reason: String, present: Bool) {
        let entry = "\(reason) \(present)"
        let isNew = fallbackLock.withLock {
            defer { lastFallback = entry }
            return lastFallback != entry
        }
        guard isNew else { return }
        log.error("tailscale status unreadable (\(reason, privacy: .public)); Tailscale address on this Mac: \(present ? "yes" : "no", privacy: .public)")
    }

    private static let whoisLock = NSLock()
    nonisolated(unsafe) private static var whoisCache: [String: String?] = [:]

    /// Identifies the tailnet node behind a peer IP using LocalAPI whois via the CLI. The result
    /// is cached per address for the life of the process so reconnects don't pay for a subprocess
    /// on the handshake path.
    static func whois(addr: String) -> String? {
        let address = addr.split(separator: ":").first.map(String.init) ?? addr
        whoisLock.lock()
        if let cached = whoisCache[address] { whoisLock.unlock(); return cached }
        whoisLock.unlock()

        var name: String?
        if let data = try? run(["whois", "--json", address], timeout: 2),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let userProfile = object["UserProfile"] as? [String: Any] {
            name = userProfile["LoginName"] as? String ?? userProfile["DisplayName"] as? String
        }
        whoisLock.lock()
        whoisCache[address] = name
        whoisLock.unlock()
        return name
    }

    /// The connected device's own name on the tailnet ("Alex's iPad Pro", or its machine name
    /// "alex-ipad-pro" where iOS reports "localhost"), for notifications and paired devices.
    /// Nil when the address isn't a tailnet peer (loopback tests) or the CLI isn't there.
    static func deviceName(host: String) -> String? {
        guard let data = try? run(["whois", "--json", host], timeout: 2),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let node = object["Node"] as? [String: Any] else { return nil }
        if let hostinfo = node["Hostinfo"] as? [String: Any], let hostname = hostinfo["Hostname"] as? String,
           !hostname.isEmpty, hostname != "localhost" {
            return hostname
        }
        return (node["ComputedName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    @discardableResult
    static func run(_ arguments: [String], timeout: TimeInterval = 6) throws -> Data {
        guard let path = executablePath else { throw TailscaleError.notInstalled }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        try process.run()

        let deadline = DispatchTime.now() + timeout
        let group = DispatchGroup()
        group.enter()
        var output = Data()
        DispatchQueue.global().async {
            output = pipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        if group.wait(timeout: deadline) == .timedOut {
            process.terminate()
            throw TailscaleError.timedOut
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw TailscaleError.exit(process.terminationStatus) }
        return output
    }

    static let adminConsoleURL = URL(string: "https://login.tailscale.com/admin/machines")!
}

enum TailscaleError: Error, CustomStringConvertible {
    case notInstalled
    case timedOut
    case exit(Int32)
    /// The CLI exited cleanly but printed something other than JSON: its first line.
    case unreadable(String)

    var description: String {
        switch self {
        case .notInstalled: "Tailscale's command-line tool wasn't found"
        case .timedOut: "the command timed out"
        case .exit(let status): "the command exited with status \(status)"
        case .unreadable(let line): "the command printed \"\(line)\" instead of JSON"
        }
    }
}
