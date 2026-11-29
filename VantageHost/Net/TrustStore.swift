import Foundation
import VantageCore
import os

/// Stores trusted client device public keys and manages one-time pairing codes.
/// Trusted keys decide who gets the screen and input, so they live in the Keychain beside the host
/// identity: any program this user runs can rewrite UserDefaults without a Screen Recording or
/// Accessibility grant, and could have paired itself that way. Synthetic hosts keep their
/// throwaway list in a defaults suite of their own.
nonisolated final class TrustStore: HostTrust, @unchecked Sendable {
    struct TrustedClient: Codable, Sendable, Identifiable {
        var fingerprint: String
        var name: String
        var addedAt: Date
        /// The device's hardware model when it paired ("iPad16,6"); nil for older pairings.
        var model: String?
        /// When a screen session from it last signed in; nil until it does (older pairings too).
        var lastConnectedAt: Date?
        /// How it reached this Mac then: "tailnet", "localNetwork" or "loopback" (`PeerReach`).
        var lastRoute: String?
        /// How it paired: a code, a pairing link or the Apple Account; nil for pairings before this was kept.
        var pairedBy: PairingMethod?
        var id: String { fingerprint }
        /// What it is, for an icon: from the model, else guessed from the name.
        var symbol: String { DeviceSymbol.for(model: model, name: name) }
    }

    private let defaults = HostOptions.shared.syntheticCapture || HostOptions.shared.allowsSelfCurtain
        ? HostOptions.shared.testDefaults : .standard
    private let key = "vantage.trustedClients"
    private let keychain = HostOptions.shared.syntheticCapture || HostOptions.shared.allowsSelfCurtain
        ? nil : KeychainStore(service: "com.benjaminlevinson.vantage.host")
    private let keychainAccount = "trusted-clients"
    private let log = Log(.trust)
    private let lock = NSLock()
    /// The list as last read or written; nil until the first read succeeds.
    private var loadedClients: [TrustedClient]? {
        // The log file writes paired devices' names as <name> whatever a line says (`LogFile.keepOut`).
        didSet { if let loadedClients { LogFile.shared.keepOut(loadedClients.map(\.name), from: "paired devices") } }
    }
    /// The code on show, with its ten-minute and five-miss rules (`PairingCodes`, VantageCore).
    private var codes = PairingCodes(fixedCode: HostOptions.shared.fixedPairingCode)
    /// The pairing link shown beside it as a QR code: issued and withdrawn with the code, one
    /// pairing, ten minutes (none for a DEBUG fixed code), burned by one wrong proof.
    private var links = PairingLinks(neverExpires: HostOptions.shared.fixedPairingCode != nil)
    /// The pause and lock across codes (`PairingLockout`), beside the paired devices for the same
    /// reason they are in the Keychain: a program that could reset it in defaults could guess on.
    /// Nil until first read.
    private var loadedLockout: PairingLockout?
    private let lockoutKey = "vantage.pairingLockout"
    private let lockoutAccount = "pairing-lockout"
    /// Apple Account pairing's live secret and the devices removed from this Mac
    /// (`AccountPairingGate`). The removed list is kept beside the paired one, in the Keychain, so
    /// a removal sticks across launches: a removed device still holds the secret. Nil until the
    /// removed list is first read; while it can't be, nothing pairs through the Apple Account.
    private var accountGate: AccountPairingGate?
    private var accountSecret: AccountPairingSecret?
    /// The stored removed list didn't decode (something else overwrote it): nothing pairs through
    /// the Apple Account until someone here removes a device or pairs one by hand, which writes it afresh.
    private var removedListUnreadable = false
    private let removedKey = "vantage.removedClients"
    private let removedAccount = "removed-clients"

    /// A code shown on the Mac stops working after ten minutes (`PairingCodes.lifetime`).
    static let pairingLifetime: TimeInterval = TimeInterval(PairingCodes.lifetime.components.seconds)

    var onChange: (@Sendable () -> Void)?
    /// Called when a code stops being valid (used, expired, or burned by wrong guesses).
    var onPairingCodeCleared: (@Sendable () -> Void)?
    /// Called when pairing pauses, locks or opens again; `started` when a wrong code just paused
    /// or locked it (the moment to tell someone at the Mac).
    var onPairingLockoutChanged: (@Sendable (_ state: PairingLockout.State, _ started: Bool) -> Void)?
    /// Called with a device's name each time one pairs through the Apple Account (a notification on the Mac).
    var onPairedThroughAccount: (@Sendable (_ name: String) -> Void)?

    func isTrusted(_ publicKey: Data) -> Bool {
        let fingerprint = DeviceIdentity.fingerprint(of: publicKey)
        return trustedClients().contains { $0.fingerprint == fingerprint }
    }

    func trust(_ publicKey: Data, name: String, model: String? = nil) {
        trust(publicKey, name: name, model: model, method: .code)
    }

    func trust(_ publicKey: Data, name: String, model: String?, method: PairingMethod) {
        lock.lock(); defer { lock.unlock() }
        guard var clients = loadClientsLocked() else { return }
        let fingerprint = DeviceIdentity.fingerprint(of: publicKey)
        guard !clients.contains(where: { $0.fingerprint == fingerprint }) else { return }
        clients.append(TrustedClient(fingerprint: fingerprint, name: name, addedAt: Date(), model: model, pairedBy: method))
        save(clients)
        if method == .appleAccount {
            log.info("paired a device through the Apple Account")
            onPairedThroughAccount?(name)
        } else if var gate = loadGateLocked(), gate.devicePairedByHand(fingerprint) || removedListUnreadable {
            // Paired by hand again after a removal: the Apple Account may pair it again later.
            saveGateLocked(gate)
        }
        onChange?()
    }

    /// What iOS and visionOS call every device, now that apps can't read the name its owner gave it.
    static func isGenericName(_ name: String) -> Bool { HostSession.isGenericName(name) }

    func name(ofFingerprint fingerprint: String) -> String? {
        trustedClients().first { $0.fingerprint == fingerprint }?.name
    }

    /// Renames a paired device; a blank name keeps the old one.
    func rename(fingerprint: String, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard var clients = loadClientsLocked() else { return }
        guard let index = clients.firstIndex(where: { $0.fingerprint == fingerprint }), clients[index].name != name else { return }
        clients[index].name = name
        save(clients)
        onChange?()
    }

    /// A screen session from this device signed in: when, and how it reached this Mac (Settings ›
    /// Devices). One Keychain write per connection.
    func recordConnection(fingerprint: String, reach: PeerReach) {
        lock.lock(); defer { lock.unlock() }
        guard var clients = loadClientsLocked(), let index = clients.firstIndex(where: { $0.fingerprint == fingerprint }) else { return }
        clients[index].lastConnectedAt = Date()
        clients[index].lastRoute = switch reach {
        case .tailnet: "tailnet"
        case .privateNetwork: "localNetwork" // the stored name from before VPN connections
        case .loopback: "loopback"
        }
        save(clients)
        onChange?()
    }

    /// Swaps a generic "iPad" for the device's tailnet name; a name someone chose stays.
    func adoptTailnetName(_ name: String, fingerprint: String) {
        guard let current = self.name(ofFingerprint: fingerprint), Self.isGenericName(current) else { return }
        rename(fingerprint: fingerprint, to: name)
    }

    func revoke(fingerprint: String) {
        lock.lock(); defer { lock.unlock() }
        guard var clients = loadClientsLocked() else { return }
        clients.removeAll { $0.fingerprint == fingerprint }
        save(clients)
        // It may still hold the Apple Account pairing secret: remember it so it can't pair itself again.
        if var gate = loadGateLocked(), gate.deviceRemoved(fingerprint) || removedListUnreadable { saveGateLocked(gate) }
        onChange?()
    }

    func trustedClients() -> [TrustedClient] {
        lock.lock(); defer { lock.unlock() }
        return loadClientsLocked() ?? []
    }

    // MARK: Pairing

    /// Generates a fresh six-digit pairing code the user reads off the Mac; nil while pairing is
    /// paused or locked.
    @discardableResult
    func newPairingCode() -> String? {
        lock.lock(); defer { lock.unlock() }
        guard loadLockoutLocked().state(at: Date()) == .open else { return nil }
        _ = links.issue(now: .now)
        return codes.issue(now: .now)
    }

    /// The pairing link's id and secret, while a code is on show.
    var currentPairingLink: (id: Data, secret: Data)? {
        lock.lock(); defer { lock.unlock() }
        return links.current
    }

    /// The pairing link on show, or (off Tailscale) the Apple Account pairing secret a device names.
    func pairingLinkStatus(id: Data) -> PairingCheck {
        lock.lock(); defer { lock.unlock() }
        switch loadLockoutLocked().state(at: Date()) {
        case .paused(let until): return .paused(until: until)
        case .locked: return .locked
        case .open:
            let link = links.status(of: id, now: .now)
            if link == .accepted { return link }
            return loadGateLocked()?.status(of: id) ?? .unavailable
        }
    }

    // MARK: Apple Account pairing

    /// The live secret (`AccountPairingHost` sets it as the setting and the Keychain allow), nil when off.
    func setAccountPairingSecret(_ secret: AccountPairingSecret?) {
        lock.lock(); defer { lock.unlock() }
        accountSecret = secret
        if accountGate != nil { accountGate?.setSecret(secret) }
    }

    /// A device's Apple Account pairing proof (`AccountPairingGate.check`). Never logs the secret,
    /// its id or the proof.
    func consumeAccountPairingProof(_ proof: Data, clientPublicKey: Data, clientBytes: Data) -> PairingCheck {
        lock.lock(); defer { lock.unlock() }
        guard let gate = loadGateLocked(), !removedListUnreadable else { return .unavailable }
        var lockout = loadLockoutLocked()
        let wallClock = Date()
        let verdict = gate.check(proof: proof, clientPublicKey: clientPublicKey, clientBytes: clientBytes, lockout: &lockout, wallClock: wallClock)
        if verdict.lockoutChanged { saveLockoutLocked(lockout) }
        switch verdict.reason {
        case .paired:
            if verdict.lockoutChanged { onPairingLockoutChanged?(.open, false) }
        case .wrongProof:
            if verdict.startedPauseOrLock {
                // Nothing stays on show once pairing pauses or locks.
                links.cancel()
                if codes.cancel() { onPairingCodeCleared?() }
                onPairingLockoutChanged?(lockout.state(at: wallClock), true)
            }
            log.error("a wrong Apple Account pairing proof (\(lockout.missesSincePairing, privacy: .public) wrong since the last pairing)")
        case .removedDevice:
            log.info("refused Apple Account pairing for a device removed from this Mac; it can pair again with a code or link")
        case .notLive:
            log.info("an Apple Account pairing proof for a secret this Mac doesn't have (turned off, or replaced); asked for the code")
        case .pausedOrLocked:
            break
        }
        return verdict.result
    }

    /// The removed list and the live secret; nil while the list can't be read from the Keychain.
    private func loadGateLocked() -> AccountPairingGate? {
        if let accountGate { return accountGate }
        var removed: [String] = []
        if let keychain {
            do {
                if let stored = try keychain.data(for: removedAccount) {
                    if let list = try? JSONDecoder().decode([String].self, from: stored) {
                        removed = list
                    } else {
                        // Overwritten by something else: fail closed until it's written afresh.
                        log.error("the removed-devices list in the Keychain can't be read; Apple Account pairing is off until a device is removed or paired by hand")
                        removedListUnreadable = true
                    }
                }
            } catch {
                log.error("couldn't read the removed devices from the Keychain: \(String(describing: error), privacy: .public)")
                return nil
            }
        } else if let stored = defaults.data(forKey: removedKey) {
            removed = (try? JSONDecoder().decode([String].self, from: stored)) ?? []
        }
        let gate = AccountPairingGate(secret: accountSecret, removed: removed)
        accountGate = gate
        return gate
    }

    private func saveGateLocked(_ gate: AccountPairingGate) {
        accountGate = gate
        removedListUnreadable = false
        guard let data = try? JSONEncoder().encode(gate.removed) else { return }
        guard let keychain else {
            defaults.set(data, forKey: removedKey)
            return
        }
        do {
            try keychain.set(data, for: removedAccount)
        } catch {
            try? keychain.remove(removedAccount)
            do { try keychain.set(data, for: removedAccount) } catch {
                log.error("couldn't save the removed devices to the Keychain: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// A device's proof that it saw the link: right pairs it and withdraws the code too; wrong burns
    /// the link and counts as a wrong code (`PairingLockout`).
    func consumePairingProof(_ proof: Data, linkID: Data, clientBytes: Data) -> PairingCheck {
        lock.lock(); defer { lock.unlock() }
        var lockout = loadLockoutLocked()
        let wallClock = Date()
        switch lockout.state(at: wallClock) {
        case .paused(let until): return .paused(until: until)
        case .locked: return .locked
        case .open: break
        }
        let result = links.consume(proof: proof, id: linkID, clientBytes: clientBytes, now: .now)
        switch result {
        case .accepted:
            codes.cancel()
            if lockout.recordPairing() {
                saveLockoutLocked(lockout)
                onPairingLockoutChanged?(.open, false)
            }
            onPairingCodeCleared?()
            log.info("paired a device with the pairing link")
            return .accepted
        case .incorrect:
            let missed = lockout.recordMiss(wallClock: wallClock)
            saveLockoutLocked(lockout)
            if missed != .incorrect {
                codes.cancel()
                onPairingLockoutChanged?(lockout.state(at: wallClock), true)
            }
            onPairingCodeCleared?()
            log.error("a wrong pairing-link proof burned the link (\(lockout.missesSincePairing, privacy: .public) wrong since the last pairing)")
            return missed
        default:
            return result
        }
    }

    func consumePairingCode(_ code: String) -> PairingCheck {
        lock.lock(); defer { lock.unlock() }
        var lockout = loadLockoutLocked()
        let wallClock = Date()
        let verdict = lockout.check(code, codes: &codes, now: .now, wallClock: wallClock)
        if verdict.changed { saveLockoutLocked(lockout) }
        // One pairing per Pair a Device, and nothing stays on show once pairing pauses or locks.
        if verdict.result == .accepted || verdict.startedPauseOrLock { links.cancel() }
        if verdict.codeCleared { onPairingCodeCleared?() }
        switch verdict.result {
        case .paused, .locked:
            log.error("pairing refused: \(String(describing: verdict.result), privacy: .public) after \(lockout.missesSincePairing, privacy: .public) wrong codes")
        case .incorrect:
            log.info("wrong pairing code (\(lockout.missesSincePairing, privacy: .public) since the last pairing)")
        default: break
        }
        if verdict.startedPauseOrLock || (verdict.result == .accepted && verdict.changed) {
            onPairingLockoutChanged?(lockout.state(at: wallClock), verdict.startedPauseOrLock)
        }
        return verdict.result
    }

    /// Whether a code can be shown now: open, paused until a time, or locked.
    func pairingLockoutState() -> PairingLockout.State {
        lock.lock(); defer { lock.unlock() }
        return loadLockoutLocked().state(at: Date())
    }

    /// Allow Pairing Again (menu or Settings › Devices), by someone at the Mac: the pause or lock
    /// ends and the count starts over. It holds for this run even if it can't be saved.
    func allowPairingAgain() {
        lock.lock(); defer { lock.unlock() }
        saveLockoutLocked(PairingLockout())
        log.info("pairing allowed again from this Mac")
        onPairingLockoutChanged?(.open, false)
    }

    /// Withdraws the code shown on the Mac (Done, or its ten minutes ran out).
    func cancelPairingCode() {
        lock.lock(); defer { lock.unlock() }
        links.cancel()
        if codes.cancel() { onPairingCodeCleared?() }
    }

    var currentPairingCode: String? {
        lock.lock(); defer { lock.unlock() }
        return codes.current
    }

    /// Nil when the Keychain can't be read right now: nobody is trusted, and nothing is saved over
    /// the list until it can be.
    private func loadClientsLocked() -> [TrustedClient]? {
        if let loadedClients { return loadedClients }
        guard let keychain else {
            let clients = decode(defaults.data(forKey: key))
            loadedClients = clients
            return clients
        }
        do {
            if let stored = try keychain.data(for: keychainAccount) {
                let clients = decode(stored)
                loadedClients = clients
                return clients
            }
        } catch {
            log.error("couldn't read the paired devices from the Keychain: \(String(describing: error), privacy: .public)")
            return nil
        }
        // First launch of a host that keeps them in the Keychain: bring over the older list. The
        // Keychain then always holds a list, even an empty one, so defaults are never read again.
        let clients = decode(defaults.data(forKey: key))
        loadedClients = clients
        if save(clients) { defaults.removeObject(forKey: key) }
        return clients
    }

    /// The lockout as last read or written. A Keychain item that can't be read (something else
    /// overwrote it, which leaves it unreadable) fails closed: pairing is locked until someone at
    /// the Mac allows it again. Paired devices are unaffected.
    private func loadLockoutLocked() -> PairingLockout {
        if let loadedLockout { return loadedLockout }
        var lockout = PairingLockout()
        if let keychain {
            do {
                if let stored = try keychain.data(for: lockoutAccount) {
                    lockout = (try? JSONDecoder().decode(PairingLockout.self, from: stored)) ?? .lockedUntilAllowed
                }
            } catch {
                // Not remembered, so the next look tries the Keychain again.
                log.error("couldn't read the pairing lockout from the Keychain: \(String(describing: error), privacy: .public); pairing stays locked")
                return .lockedUntilAllowed
            }
        } else if let stored = defaults.data(forKey: lockoutKey) {
            lockout = (try? JSONDecoder().decode(PairingLockout.self, from: stored)) ?? .lockedUntilAllowed
        }
        loadedLockout = lockout
        return lockout
    }

    private func saveLockoutLocked(_ lockout: PairingLockout) {
        loadedLockout = lockout
        guard let data = try? JSONEncoder().encode(lockout) else { return }
        guard let keychain else {
            defaults.set(data, forKey: lockoutKey)
            return
        }
        do {
            try keychain.set(data, for: lockoutAccount)
        } catch {
            // Delete and write again, for an item something else overwrote and left unreadable.
            try? keychain.remove(lockoutAccount)
            do { try keychain.set(data, for: lockoutAccount) } catch {
                log.error("couldn't save the pairing lockout to the Keychain: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func decode(_ data: Data?) -> [TrustedClient] {
        data.flatMap { try? JSONDecoder().decode([TrustedClient].self, from: $0) } ?? []
    }

    @discardableResult
    private func save(_ clients: [TrustedClient]) -> Bool {
        loadedClients = clients
        guard let data = try? JSONEncoder().encode(clients) else { return false }
        guard let keychain else {
            defaults.set(data, forKey: key)
            return true
        }
        do {
            try keychain.set(data, for: keychainAccount)
            return true
        } catch {
            log.error("couldn't save the paired devices to the Keychain: \(String(describing: error), privacy: .public)")
            return false
        }
    }
}
