import Darwin
import Foundation
import Security
import os

/// Which program is on the other end of a loopback connection, and its code signature: the pid
/// whose TCP socket runs from the connection's port to the endpoint's (libproc), then that
/// process's signing team and identifier (Security). Done once per connection.
nonisolated enum AgentPeerLookup {
    private static let log = Logger(subsystem: "com.benjaminlevinson.vantage.host", category: "agents")

    static func peer(remotePort: UInt16, localPort: UInt16) -> AgentPeer {
        let started = ContinuousClock.now
        guard let pid = pid(connectingFrom: remotePort, to: localPort) else {
            log.error("couldn't find the program behind a connection from port \(remotePort)")
            return AgentPeer(pid: nil, signer: nil, programName: "an unknown program")
        }
        let signer = signer(of: pid)
        var name = programName(pid)
        // A binary named for its version ("2.1.330") reads better by its signature's name.
        if name.first?.isNumber == true, let identifier = signer?.identifier.split(separator: ".").last { name = String(identifier) }
        let elapsed = ContinuousClock.now - started
        log.info("agent connection from \(name, privacy: .public) (pid \(pid)) signed \(signer.map { "\($0.identifier) \($0.teamID ?? "platform")" } ?? "no", privacy: .public) in \(elapsed.components.attoseconds / 1_000_000_000_000_000 + elapsed.components.seconds * 1000) ms")
        return AgentPeer(pid: pid, signer: signer, programName: name)
    }

    /// The process (of this user's) with a TCP socket from `remotePort` to `localPort`.
    static func pid(connectingFrom remotePort: UInt16, to localPort: UInt16) -> pid_t? {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard filled > 0 else { return nil }
        let own = getpid(), uid = getuid()
        for pid in pids.prefix(Int(filled)) where pid > 0 && pid != own {
            var bsd = proc_bsdshortinfo()
            guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdshortinfo>.size)) > 0,
                  bsd.pbsi_uid == uid else { continue }
            let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard size > 0 else { continue }
            let slots = Int(size) / MemoryLayout<proc_fdinfo>.size
            var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: slots)
            let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, size)
            guard used > 0 else { continue }
            for fd in fds.prefix(Int(used) / MemoryLayout<proc_fdinfo>.size) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var info = socket_fdinfo()
                guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, Int32(MemoryLayout<socket_fdinfo>.size)) > 0,
                      info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
                let tcp = info.psi.soi_proto.pri_tcp.tcpsi_ini
                let local = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.insi_lport))
                let foreign = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.insi_fport))
                if local == remotePort && foreign == localPort { return pid }
            }
        }
        return nil
    }

    static func programName(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 {
            let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self)).lastPathComponent
        }
        return "pid \(pid)"
    }

    /// The process's valid code signature: its team and identifier. Nil for an unsigned or ad hoc
    /// signed program, or one whose signature doesn't check out.
    static func signer(of pid: pid_t) -> AgentSigner? {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any], let identifier = dictionary[kSecCodeInfoIdentifier as String] as? String else { return nil }
        let flags = (dictionary[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let isAdHoc = flags & 0x2 != 0 // kSecCodeSignatureAdhoc
        let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String
        let isPlatform = dictionary[kSecCodeInfoPlatformIdentifier as String] != nil
        if isAdHoc || (team == nil && !isPlatform) { return nil }
        return AgentSigner(teamID: isPlatform ? nil : team, identifier: identifier, isPlatform: isPlatform)
    }
}
