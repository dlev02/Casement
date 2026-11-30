import Foundation

/// The app an action lands in.
nonisolated struct AgentAppTarget: Sendable, Equatable {
    var bundleID: String?
    var name: String
    /// The window's title, for System Settings' panes.
    var windowTitle: String?

    init(bundleID: String?, name: String, windowTitle: String? = nil) {
        self.bundleID = bundleID
        self.name = name
        self.windowTitle = windowTitle
    }
}

/// What an agent wants to do, as the policy judges it.
nonisolated enum AgentActionKind: Sendable, Equatable {
    /// Screenshots, the accessibility tree, the app list.
    case look
    /// Press, set a value, focus or scroll an element from `read_ui`.
    case element(AgentAppTarget, isSecure: Bool)
    /// Keys to the app in front (typing, or an app's shortcut).
    case keys(AgentAppTarget, chord: AgentChord.Kind)
    /// A click, drag, scroll or hover at a point: the Mac's own pointer.
    case pointer(AgentAppTarget)
    /// Open an app, a page or a document in `handler`.
    case open(AgentAppTarget, what: String)
    /// Bring an app to the front (it takes the keyboard from the person).
    case focus(AgentAppTarget)
    case clipboardRead
    case clipboardWrite
}

nonisolated struct AgentAsk: Sendable, Equatable {
    var title: String
    var detail: String
    var bundleID: String?
    /// Offer Always (adds an Allow rule for `bundleID`).
    var canRemember: Bool
    /// An Allow Once answer lets the same request through once.
    var grantKey: String
}

nonisolated enum AgentDecision: Sendable, Equatable {
    case allow
    case ask(AgentAsk)
    /// Never allowed now; the text tells the agent why and what to do.
    case refuse(String)
}

/// Who may do what: the fixed Never list, the Mac's state, each agent's permissions and app
/// rules. Pure, so the rules that keep agents out of security UI are tested directly.
nonisolated enum AgentPolicy {
    /// Apps no agent may ever use, whatever its rules say: Casement itself, the Mac's security
    /// and permission prompts, the lock screen and screen saver, and password managers.
    static let neverBundleIDs: Set<String> = [
        "me.drewlevinson.casement", "me.drewlevinson.casement.host",
        "com.benjaminlevinson.vantage", "com.benjaminlevinson.vantage.host",
        "com.apple.SecurityAgent", "com.apple.UserNotificationCenter", "com.apple.LocalAuthentication.UIAgent",
        "com.apple.coreautha", "com.apple.loginwindow", "com.apple.ScreenSaver.Engine", "com.apple.ScreenSharing",
        "com.apple.keychainaccess", "com.apple.Passwords", "com.apple.Passwords.MenuBarExtra",
        "com.1password.1password", "com.agilebits.onepassword7", "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop", "com.dashlane.dashlanephonefinal", "com.dashlane.Dashlane",
        "org.keepassxc.keepassxc", "in.sinew.Enpass-Desktop", "com.nordpass.macos.NordPass", "me.proton.pass.electron",
    ]

    /// The same apps by name, for a build with a bundle id this list doesn't know.
    static let neverNames: Set<String> = [
        "casement", "casement host", "1password", "bitwarden", "dashlane", "keepassxc", "enpass", "nordpass", "proton pass",
        "keychain access", "passwords", "securityagent", "screen sharing", "loginwindow",
    ]

    static let systemSettingsBundleID = "com.apple.systempreferences"
    /// System Settings panes that are never available.
    static let neverSettingsPanes = ["Privacy & Security", "Login Items", "Users & Groups", "Passwords", "Touch ID & Password"]

    /// Whether an app is on the fixed Never list (Settings doesn't let anyone add one of these).
    static func isNever(_ app: AgentAppTarget) -> Bool {
        if let bundleID = app.bundleID, neverBundleIDs.contains(bundleID) { return true }
        if neverNames.contains(app.name.lowercased()) { return true }
        if app.bundleID == systemSettingsBundleID, let title = app.windowTitle,
           neverSettingsPanes.contains(where: { title.localizedCaseInsensitiveContains($0) }) { return true }
        return false
    }

    static func isNever(bundleID: String) -> Bool { neverBundleIDs.contains(bundleID) }

    static func decide(_ kind: AgentActionKind, agent: AgentRecord, mac: AgentMacState) -> AgentDecision {
        var none: Set<String> = []
        return decide(kind, agent: agent, mac: mac, grants: &none)
    }

    /// `grants` are Allow Once answers waiting for the agent to try again; one this decision
    /// relies on is used up.
    static func decide(_ kind: AgentActionKind, agent: AgentRecord, mac: AgentMacState, grants: inout Set<String>) -> AgentDecision {
        // Nothing at all while the Mac is locked: not even a look at the lock screen.
        if mac.isLocked || mac.isScreenSaverRunning {
            return .refuse("The Mac is locked. Wait until its owner unlocks it, then call status.")
        }
        if mac.isDisplayAsleep {
            return .refuse("The Mac's display is asleep. Wait until its owner wakes it, then call status.")
        }
        switch kind {
        case .look:
            return .allow
        case .clipboardRead, .clipboardWrite:
            guard agent.permissions.useClipboard else {
                return .refuse("Use the Clipboard is off for this agent. Its owner can turn it on in Casement Host → Settings → Agents.")
            }
            return askEveryAction(agent, tool: kind == .clipboardRead ? "read the clipboard" : "write to the clipboard", grants: &grants)
        case .element(let app, let isSecure):
            if let refusal = refusal(for: app, mac: mac) { return refusal }
            if isSecure { return .refuse(Self.secureText) }
            return appRule(agent, app, verb: "use", grants: &grants)
        case .keys(let app, let chord):
            if let refusal = refusal(for: app, mac: mac) { return refusal }
            if mac.isSecureInputOn { return .refuse(Self.secureText) }
            switch chord {
            case .forbidden:
                return .refuse("That shortcut locks, logs out, force quits or ends Casement's control, so agents can't press it.")
            case .system where !agent.permissions.systemShortcuts:
                return .refuse("System Shortcuts is off for this agent. Its owner can turn it on in Casement Host → Settings → Agents.")
            case .system, .app:
                return appRule(agent, app, verb: "type in", grants: &grants)
            }
        case .pointer(let app):
            if let refusal = refusal(for: app, mac: mac) { return refusal }
            guard agent.permissions.borrowPointer else {
                return .refuse("Borrow the Pointer is off for this agent, so it can't click, drag, scroll or hover at a point. Use element ids from read_ui instead.")
            }
            return appRule(agent, app, verb: "use", grants: &grants)
        case .focus(let app):
            if let refusal = refusal(for: app, mac: mac) { return refusal }
            guard agent.permissions.borrowPointer else {
                return .refuse("Borrow the Pointer is off for this agent, so it can't bring apps to the front. Use element ids from read_ui instead.")
            }
            return appRule(agent, app, verb: "use", grants: &grants)
        case .open(let app, let what):
            if isNever(app) { return .refuse(neverText(app)) }
            switch agent.permissions.openThings {
            case .never:
                return .refuse("Open Apps, Pages and Documents is set to Never for this agent.")
            case .allow:
                return appRule(agent, app, verb: "open", grants: &grants)
            case .ask:
                let rule = effectiveRule(agent, app)
                if rule == .never { return .refuse(ruleNeverText(app)) }
                if rule == .allow { return askEveryAction(agent, tool: "open \(what)", grants: &grants) }
                let key = "open:\(app.bundleID ?? app.name)"
                if grants.remove(key) != nil { return .allow }
                return .ask(AgentAsk(title: "Open \(what)?", detail: "\(agent.name) wants to open \(what).", bundleID: app.bundleID,
                                     canRemember: app.bundleID != nil, grantKey: key))
            }
        }
    }

    static let secureText = "That's a password field. Agents never type or read passwords; ask the Mac's owner to fill it in."

    private static func neverText(_ app: AgentAppTarget) -> String {
        "Agents can't use \(app.name). Casement keeps every agent out of security prompts, password managers, privacy settings and Casement itself."
    }

    private static func ruleNeverText(_ app: AgentAppTarget) -> String {
        "The Mac's owner set \(app.name) to Never for this agent."
    }

    /// The Never list, then a security prompt or Casement Host's own window in the way.
    private static func refusal(for app: AgentAppTarget, mac: AgentMacState) -> AgentDecision? {
        if isNever(app) { return .refuse(neverText(app)) }
        if let prompt = mac.blockingPrompt {
            return .refuse("\(prompt) is on screen. Agents can't touch it; wait for the Mac's owner, then call status.")
        }
        return nil
    }

    /// The agent's rule for an app; System Settings can't be set past Ask first.
    private static func effectiveRule(_ agent: AgentRecord, _ app: AgentAppTarget) -> AgentRule {
        let rule = agent.rule(forApp: app.bundleID)
        if app.bundleID == systemSettingsBundleID, rule == .allow { return .ask }
        return rule
    }

    private static func appRule(_ agent: AgentRecord, _ app: AgentAppTarget, verb: String, grants: inout Set<String>) -> AgentDecision {
        switch effectiveRule(agent, app) {
        case .never:
            return .refuse(ruleNeverText(app))
        case .allow:
            return askEveryAction(agent, tool: "\(verb) \(app.name)", grants: &grants)
        case .ask:
            let key = "app:\(app.bundleID ?? app.name)"
            if grants.remove(key) != nil { return askEveryAction(agent, tool: "\(verb) \(app.name)", grants: &grants) }
            return .ask(AgentAsk(title: "Let \(agent.name) use \(app.name)?", detail: "\(agent.name) wants to \(verb) \(app.name).",
                                 bundleID: app.bundleID, canRemember: app.bundleID != nil && app.bundleID != systemSettingsBundleID,
                                 grantKey: key))
        }
    }

    private static func askEveryAction(_ agent: AgentRecord, tool: String, grants: inout Set<String>) -> AgentDecision {
        guard agent.permissions.askEveryAction else { return .allow }
        let key = "every:\(tool)"
        if grants.remove(key) != nil { return .allow }
        return .ask(AgentAsk(title: "Allow \(agent.name) to \(tool)?", detail: "Ask Before Every Action is on for \(agent.name).",
                             bundleID: nil, canRemember: false, grantKey: key))
    }
}
