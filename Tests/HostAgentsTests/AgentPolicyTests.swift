import Foundation
import Testing
@testable import VantageHostAgents

/// The rules that keep agents out of security UI, password fields and a locked Mac, which an
/// app rule or a permission must never get around.
@Suite struct AgentPolicyTests {
    static func agent(_ change: (inout AgentRecord) -> Void = { _ in }) -> AgentRecord {
        var record = AgentRecord(name: "Claude Code", kind: .claudeCode, token: "cas_x", color: 0)
        change(&record)
        return record
    }

    static let notes = AgentAppTarget(bundleID: "com.example.notes", name: "Notes")
    static let mac = AgentMacState()

    @Test func theNeverListBeatsAnAllowRule() {
        let passwords = AgentAppTarget(bundleID: "com.1password.1password", name: "1Password")
        let agent = Self.agent {
            $0.appRules["com.1password.1password"] = .allow
            $0.otherApps = .allow
        }
        for kind: AgentActionKind in [.element(passwords, isSecure: false), .keys(passwords, chord: .app), .pointer(passwords),
                                      .focus(passwords), .open(passwords, what: "1Password")] {
            guard case .refuse = AgentPolicy.decide(kind, agent: agent, mac: Self.mac) else { Issue.record("\(kind) allowed"); continue }
        }
        // By name too, and Casement itself, and the Mac's security prompts.
        for target in [AgentAppTarget(bundleID: "com.example.renamed", name: "Bitwarden"),
                       AgentAppTarget(bundleID: "me.drewlevinson.casement.host", name: "Casement Host"),
                       AgentAppTarget(bundleID: "com.apple.SecurityAgent", name: "SecurityAgent"),
                       AgentAppTarget(bundleID: "com.apple.systempreferences", name: "System Settings", windowTitle: "Privacy & Security")] {
            guard case .refuse = AgentPolicy.decide(.pointer(target), agent: agent, mac: Self.mac) else { Issue.record("\(target.name) allowed"); continue }
        }
        // Other System Settings panes can't be set past Ask.
        let general = AgentAppTarget(bundleID: "com.apple.systempreferences", name: "System Settings", windowTitle: "General")
        let allowing = Self.agent { $0.appRules["com.apple.systempreferences"] = .allow }
        guard case .ask = AgentPolicy.decide(.element(general, isSecure: false), agent: allowing, mac: Self.mac) else {
            Issue.record("System Settings allowed without asking"); return
        }
    }

    @Test func passwordsAndALockedMacAreRefused() {
        let agent = Self.agent { $0.otherApps = .allow }
        guard case .refuse = AgentPolicy.decide(.element(Self.notes, isSecure: true), agent: agent, mac: Self.mac) else { Issue.record("secure element"); return }
        var secure = Self.mac
        secure.isSecureInputOn = true
        guard case .refuse = AgentPolicy.decide(.keys(Self.notes, chord: .app), agent: agent, mac: secure) else { Issue.record("Secure Input"); return }
        var locked = Self.mac
        locked.isLocked = true
        for kind: AgentActionKind in [.look, .element(Self.notes, isSecure: false), .keys(Self.notes, chord: .app), .pointer(Self.notes)] {
            guard case .refuse = AgentPolicy.decide(kind, agent: agent, mac: locked) else { Issue.record("\(kind) while locked"); continue }
        }
        var prompt = Self.mac
        prompt.blockingPrompt = "An approval"
        guard case .refuse = AgentPolicy.decide(.pointer(Self.notes), agent: agent, mac: prompt) else { Issue.record("prompt on screen"); return }
        #expect(AgentPolicy.decide(.look, agent: agent, mac: prompt) == .allow)
    }

    @Test func permissionsGateThePointerShortcutsAndTheClipboard() {
        let agent = Self.agent {
            $0.otherApps = .allow
            $0.permissions.borrowPointer = false
        }
        guard case .refuse = AgentPolicy.decide(.pointer(Self.notes), agent: agent, mac: Self.mac) else { Issue.record("pointer"); return }
        guard case .refuse = AgentPolicy.decide(.keys(Self.notes, chord: .system), agent: agent, mac: Self.mac) else { Issue.record("system chord"); return }
        guard case .refuse = AgentPolicy.decide(.clipboardRead, agent: agent, mac: Self.mac) else { Issue.record("clipboard"); return }
        #expect(AgentPolicy.decide(.keys(Self.notes, chord: .app), agent: agent, mac: Self.mac) == .allow)
        let everything = Self.agent {
            $0.otherApps = .allow
            $0.permissions.systemShortcuts = true
            $0.permissions.useClipboard = true
        }
        #expect(AgentPolicy.decide(.keys(Self.notes, chord: .system), agent: everything, mac: Self.mac) == .allow)
        #expect(AgentPolicy.decide(.clipboardRead, agent: everything, mac: Self.mac) == .allow)
        // Locking, logging out, force quit and Curtain's chord: never, whatever the permissions.
        for chord in ["ctrl+cmd+q", "cmd+shift+q", "cmd+opt+escape", "ctrl+opt+cmd+l"] {
            guard case .success(let parsed) = AgentChord.parse(chord) else { Issue.record("parse \(chord)"); continue }
            #expect(parsed.kind == .forbidden, "\(chord)")
            guard case .refuse = AgentPolicy.decide(.keys(Self.notes, chord: parsed.kind), agent: everything, mac: Self.mac) else { Issue.record("\(chord)"); continue }
        }
        guard case .success(let spotlight) = AgentChord.parse("cmd+space"), case .success(let save) = AgentChord.parse("cmd+s") else { return }
        #expect(spotlight.kind == .system)
        #expect(save.kind == .app)
    }

    @Test func askRulesAskAndAllowOnceIsUsedUp() {
        let agent = Self.agent()
        var grants: Set<String> = []
        guard case .ask(let ask) = AgentPolicy.decide(.element(Self.notes, isSecure: false), agent: agent, mac: Self.mac, grants: &grants) else {
            Issue.record("didn't ask"); return
        }
        #expect(ask.canRemember)
        grants.insert(ask.grantKey)
        #expect(AgentPolicy.decide(.element(Self.notes, isSecure: false), agent: agent, mac: Self.mac, grants: &grants) == .allow)
        #expect(grants.isEmpty)
        guard case .ask = AgentPolicy.decide(.element(Self.notes, isSecure: false), agent: agent, mac: Self.mac, grants: &grants) else {
            Issue.record("allowed twice"); return
        }
        let never = Self.agent { $0.appRules["com.example.notes"] = .never }
        guard case .refuse = AgentPolicy.decide(.element(Self.notes, isSecure: false), agent: never, mac: Self.mac) else { Issue.record("never"); return }
        let every = Self.agent {
            $0.otherApps = .allow
            $0.permissions.askEveryAction = true
        }
        guard case .ask(let each) = AgentPolicy.decide(.element(Self.notes, isSecure: false), agent: every, mac: Self.mac) else {
            Issue.record("Ask Before Every Action didn't ask"); return
        }
        #expect(!each.canRemember)
    }
}
