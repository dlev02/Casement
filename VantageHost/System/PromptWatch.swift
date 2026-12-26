import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Security
import Synchronization
import VantageCore

/// Per-subscription identities. Window numbers, process IDs and sheet references stay on the Mac.
nonisolated struct PromptWatch {
    enum Key: Hashable, Sendable {
        case window(pid_t, CGWindowID)
        case sheet(pid_t, WindowKey)
    }

    struct Candidate: Sendable {
        let key: Key
        let rect: CGRect
        let acceptsPassword: Bool
    }

    private static let log = Log(.windows)
    private var revision: UInt64 = 0
    private var tokens: [Key: String] = [:]
    private var last: PromptFocusSnapshot?

    mutating func invalidate(clearTokens: Bool) {
        last = nil
        if clearTokens { tokens.removeAll() }
    }

    mutating func snapshot(_ candidates: [Candidate], displayID: UInt32) -> PromptFocusSnapshot? {
        var next: [Key: String] = [:]
        let targets = candidates.map { candidate in
            let token = tokens[candidate.key] ?? UUID().uuidString
            next[candidate.key] = token
            let rect = candidate.rect
            return PromptTarget(id: token, x: rect.minX, y: rect.minY, width: rect.width, height: rect.height,
                                acceptsPassword: candidate.acceptsPassword)
        }
        tokens = next
        guard last?.displayID != displayID || last?.prompts != targets else { return nil }
        revision += 1
        last = PromptFocusSnapshot(displayID: displayID, revision: revision, prompts: targets)
        Self.log.info("prompt snapshot for display \(displayID): \(targets.count) targets, revision \(revision)")
        return last
    }

    /// Called on the serial Accessibility queue. Never ask for a title, value or text.
    static func scan(display: CGRect, secureInput: Bool, settingsPID: pid_t?) -> [Candidate] {
        let started = ContinuousClock.now
        let curtain = Set(CurtainWindows.current)
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else {
            log.error("prompt scan failed: window list unavailable after \((ContinuousClock.now - started).formatted(.units(allowed: [.milliseconds])), privacy: .public)")
            return []
        }
        let active = secureInput && IsSecureEventInputEnabled()
        let session = active ? CGSessionCopyCurrentDictionary() as? [String: Any] : nil
        let owner = (session?["kCGSSessionSecureInputPID"] ?? session?["CGSSessionSecureInputPID"]) as? NSNumber
        let pid = owner?.int32Value
        var executables: [pid_t: String] = [:]
        func executableFor(_ pid: pid_t) -> String {
            if let cached = executables[pid] { return cached }
            let path = executable(pid)
            executables[pid] = path
            return path
        }
        let input = PromptRule.SecureInput(active: active, pid: pid, executable: pid.map(executableFor) ?? "")
        var result: [Candidate] = []
        var checkedSettings = false
        var verified: [pid_t: Bool] = [:]
        for info in windows {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  let id = info[kCGWindowNumber as String] as? CGWindowID, !curtain.contains(id),
                  let layer = info[kCGWindowLayer as String] as? Int, layer >= 0,
                  let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  let rect = PromptRule.normalized(frame, in: display) else { continue }
            if pid == settingsPID, !checkedSettings, input.allows(pid, requireOwner: true),
               executableFor(pid).hasPrefix("/System/Applications/System Settings.app/") {
                checkedSettings = true
                result += sheets(pid: pid, display: display)
            }
            guard frame.width >= 48, frame.height >= 40,
                  let owner = info[kCGWindowOwnerName as String] as? String else { continue }
            let system = PromptRule.systemOwners.contains(owner)
            if !system {
                guard frame.width >= 300, frame.height >= 160,
                      !(frame.minY <= display.minY + 48 && frame.width <= 440) else { continue }
                if verified[pid] == nil {
                    verified[pid] = isVerifiedLittleSnitch(pid)
                }
                guard verified[pid] == true else { continue }
            }
            guard let password = PromptRule.acceptsPassword(owner: owner, executable: system ? executableFor(pid) : "",
                                                            pid: pid, verifiedLittleSnitch: verified[pid] == true,
                                                            frame: frame, layer: layer, display: display, secureInput: input) else { continue }
            result.append(Candidate(key: .window(pid, id), rect: rect, acceptsPassword: password))
        }
        log.debug("prompt scan found \(result.count) in \((ContinuousClock.now - started).formatted(.units(allowed: [.milliseconds])), privacy: .public)")
        return result
    }

    private static let littleSnitchID = "at.obdev.littlesnitch.agent"
    private struct Process: Equatable, Sendable {
        let pid: pid_t
        let seconds: UInt64
        let micros: UInt64

        init?(_ pid: pid_t) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            self.pid = pid
            seconds = info.pbi_start_tvsec
            micros = info.pbi_start_tvusec
        }
    }

    // Only one agent is expected. Never reuse a signature or bundle-ID decision across process lifetimes.
    private static let verifiedAgent = Mutex<Process?>(nil)
    private static let nonLittleSnitchProcesses = Mutex<[pid_t: Process]>([:])
    private static let maxCachedProcesses = 256

    private static func isVerifiedLittleSnitch(_ pid: pid_t) -> Bool {
        guard let process = Process(pid) else { return false }
        if verifiedAgent.withLock({ $0 == process }) { return true }
        if nonLittleSnitchProcesses.withLock({ $0[pid] == process }) { return false }
        // Launch Services can return nil while an application is starting.
        guard let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return false }
        guard bundleID == littleSnitchID else {
            nonLittleSnitchProcesses.withLock { cache in
                if cache.count >= maxCachedProcesses { cache.removeAll(keepingCapacity: true) }
                cache[pid] = process
            }
            return false
        }
        return verifyLittleSnitch(pid, process: process)
    }

    private static func verifyLittleSnitch(_ pid: pid_t, process: Process) -> Bool {
        let started = ContinuousClock.now
        var code: SecCode?
        var requirement: SecRequirement?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        let rule = #"anchor apple generic and identifier "at.obdev.littlesnitch.agent" and certificate leaf[subject.OU] = "MLZF7K7B5R""#
        var status = SecRequirementCreateWithString(rule as CFString, [], &requirement)
        if status == errSecSuccess { status = SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) }
        if let code, let requirement { status = SecCodeCheckValidity(code, [], requirement) }
        guard status == errSecSuccess, code != nil, requirement != nil, Process(pid) == process else {
            log.error("prompt agent signature rejected: \(status) after \((ContinuousClock.now - started).formatted(.units(allowed: [.milliseconds])), privacy: .public)")
            return false
        }
        verifiedAgent.withLock { $0 = process }
        return true
    }

    private static func executable(_ pid: pid_t) -> String {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: Int(MAXPATHLEN) * 4) { buffer in
            guard let base = buffer.baseAddress else { return "" }
            let length = proc_pidpath(pid, base, UInt32(buffer.count))
            return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : ""
        }
    }

    private static func sheets(pid: pid_t, display: CGRect) -> [Candidate] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let window = WindowAssist.copyElement(app, kAXFocusedWindowAttribute) else { return [] }
        // AXSheets is a string attribute without an SDK constant. Some versions expose
        // sheets as direct AXChildren instead.
        let sheets = WindowAssist.copyAttribute(window, "AXSheets") as? [AXUIElement]
            ?? (WindowAssist.copyAttribute(window, kAXChildrenAttribute) as? [AXUIElement] ?? []).filter {
                WindowAssist.copyAttribute($0, kAXRoleAttribute) as? String == kAXSheetRole
            }
        return sheets.compactMap { sheet in
            guard WindowAssist.copyAttribute(sheet, "AXVisible") as? Bool != false,
                  let frame = WindowAssist.frame(of: sheet), let rect = PromptRule.normalized(frame, in: display) else { return nil }
            return Candidate(key: .sheet(pid, WindowKey(sheet)), rect: rect, acceptsPassword: true)
        }
    }
}
