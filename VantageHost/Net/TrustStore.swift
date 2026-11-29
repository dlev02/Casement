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
        var id: String { fingerprint }
        /// What it is, for an icon: from the model, else guessed from the name.
        var symbol: String { DeviceSymbol.for(model: model, name: name) }
    }

    private let defaults = HostOptions.shared.syntheticCapture || HostOptions.shared.allowsSelfCurtain
        ? UserDefaults(suiteName: "com.benjaminlevinson.vantage.synthetic")! : .standard
    private let key = "vantage.trustedClients"
    private let keychain = HostOptions.shared.syntheticCapture || HostOptions.shared.allowsSelfCurtain
        ? nil : KeychainStore(service: "com.benjaminlevinson.vantage.host")
    private let keychainAccount = "trusted-clients"
    private let log = Logger(subsystem: "com.benjaminlevinson.vantage.host", category: "trust")
    private let lock = NSLock()
    /// The list as last read or written; nil until the first read succeeds.
    private var loadedClients: [TrustedClient]?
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

    /// A code shown on the Mac stops working after ten minutes (`PairingCodes.lifetime`).
    static let pairingLifetime: TimeInterval = TimeInterval(PairingCodes.lifetime.components.seconds)

    var onChange: (@Sendable () -> Void)?
    /// Called when a code stops being valid (used, expired, or burned by wrong guesses).
    var onPairingCodeCleared: (@Sendable () -> Void)?
    /// Called when pairing pauses, locks or opens again; `started` when a wrong code just paused
    /// or locked it (the moment to tell someone at the Mac).
    var onPairingLockoutChanged: (@Sendable (_ state: PairingLockout.State, _ started: Bool) -> Void)?

    func isTrusted(_ publicKey: Data) -> Bool {
        let fingerprint = DeviceIdentity.fingerprint(of: publicKey)
        return trustedClients().contains { $0.fingerprint == fingerprint }
    }

    func trust(_ publicKey: Data, name: String, model: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard var clients = loadClientsLocked() else { return }
        let fingerprint = DeviceIdentity.fingerprint(of: publicKey)
        guard !clients.contains(where: { $0.fingerprint == fingerprint }) else { return }
        clients.append(TrustedClient(fingerprint: fingerprint, name: name, addedAt: Date(), model: model))
        save(clients)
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

    func pairingLinkStatus(id: Data) -> PairingCheck {
        lock.lock(); defer { lock.unlock() }
        switch loadLockoutLocked().state(at: Date()) {
        case .paused(let until): return .paused(until: until)
        case .locked: return .locked
        case .open: return links.status(of: id, now: .now)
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
