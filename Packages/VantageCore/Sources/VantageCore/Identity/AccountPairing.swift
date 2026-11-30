import CryptoKit
import Foundation
import Security

/// How a device came to be paired with a computer: shown in Casement Host › Settings › Devices
/// and in the device's Info.
public enum PairingMethod: String, Codable, Sendable, CaseIterable {
    /// The six-digit code, typed over Tailscale.
    case code
    /// The pairing link, scanned or pasted.
    case link
    /// The secret Casement Host keeps in iCloud Keychain, found by a device on the same Apple Account.
    case appleAccount
}

/// Apple Account pairing: the pairing link's proof with its secret delivered by iCloud Keychain
/// instead of a QR code. Casement Host for Mac keeps one of these per host key as a synchronizable
/// Keychain item in the access group both apps share (`AccountPairingKeychain`); a device signed
/// in to the same Apple Account finds the item for the computer it is talking to by the key's
/// fingerprint. The item carries the host's key, so it also tells the device which key to expect:
/// a never-seen computer's key is authenticated by the person's own Keychain.
///
/// Unlike a link, the secret isn't used up by a pairing. It is replaced whenever the feature is
/// turned on, and deleted (on every device, through iCloud) when it is turned off.
public struct AccountPairingSecret: Codable, Sendable, Equatable {
    public static let version = 1

    public var hostPublicKey: Data
    /// The computer's name as Casement Host shows it.
    public var name: String
    /// Names this secret (`PairingLink.idLength` bytes): a device's proof starts with it, so the
    /// host can tell a proof made with an older secret (not yet replaced by iCloud) from a wrong one.
    public var id: Data
    public var secret: Data

    public init(hostPublicKey: Data, name: String, id: Data, secret: Data) {
        self.hostPublicKey = hostPublicKey
        self.name = name
        self.id = id
        self.secret = secret
    }

    /// A fresh id and secret for this host key.
    public static func make(hostPublicKey: Data, name: String) -> AccountPairingSecret {
        AccountPairingSecret(hostPublicKey: hostPublicKey, name: name, id: PairingLink.randomBytes(PairingLink.idLength),
                             secret: PairingLink.randomBytes(PairingLink.secretLength))
    }

    /// The Keychain account the item is filed under: the host key's fingerprint.
    public var fingerprint: String { DeviceIdentity.fingerprint(of: hostPublicKey) }

    /// Every field the right size; an item that isn't is ignored.
    public var isWellFormed: Bool {
        hostPublicKey.count == 32 && id.count == PairingLink.idLength && secret.count == PairingLink.secretLength
    }

    private enum CodingKeys: String, CodingKey {
        case version = "v", hostPublicKey = "k", name = "n", id = "i", secret = "s"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(Int.self, forKey: .version) == Self.version else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container, debugDescription: "a newer Apple Account pairing item")
        }
        hostPublicKey = try container.decode(Data.self, forKey: .hostPublicKey)
        name = try container.decode(String.self, forKey: .name)
        id = try container.decode(Data.self, forKey: .id)
        secret = try container.decode(Data.self, forKey: .secret)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.version, forKey: .version)
        try container.encode(hostPublicKey, forKey: .hostPublicKey)
        try container.encode(name, forKey: .name)
        try container.encode(id, forKey: .id)
        try container.encode(secret, forKey: .secret)
    }

    /// The item's value in the Keychain.
    public var encoded: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    /// Reads an item's value; nil for anything malformed or from a newer version.
    public init?(encoded: Data) {
        guard let value = try? JSONDecoder().decode(AccountPairingSecret.self, from: encoded), value.isWellFormed else { return nil }
        self = value
    }

    #if DEBUG
    /// DEBUG test hand-off (`--print-account-pairing` on a synthetic host, `-VantageAccountPairingItem`
    /// on the device): the item as base64url, so a loopback test can give both sides the same secret
    /// without iCloud. Never in a release build.
    public var debugToken: String { PairingLink.base64url(encoded) }

    public init?(debugToken: String) {
        guard let data = PairingLink.data(base64url: debugToken.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        self.init(encoded: data)
    }
    #endif
}

public enum AccountPairing {
    /// `Authenticate.pairingProof` for Apple Account pairing: the secret's id, then the MAC. A
    /// pairing link's proof is the bare 32-byte MAC, so the length says which it is.
    public static let proofLength = PairingLink.idLength + 32

    static let keyInfo = Data("casement-account-pair-v1".utf8)
    static let proofDomain = Data("casement-account-proof-v1".utf8)

    /// `id ‖ HMAC-SHA256(HKDF-SHA256(ikm: secret, salt: id, info: "casement-account-pair-v1", 32), "casement-account-proof-v1" ‖ clientBytes)`,
    /// where `clientBytes` is exactly what the device signs (`AuthTranscript.clientBytes`). Domain-
    /// separated from the pairing link's proof, and bound to this connection like it.
    public static func proof(_ secret: AccountPairingSecret, clientBytes: Data) -> Data {
        var proof = secret.id
        proof.append(mac(secret: secret.secret, id: secret.id, clientBytes: clientBytes))
        return proof
    }

    /// A proof's id and MAC, or nil when it isn't an Apple Account proof.
    public static func split(_ proof: Data) -> (id: Data, mac: Data)? {
        guard proof.count == proofLength else { return nil }
        let bytes = Data(proof)
        return (bytes.prefix(PairingLink.idLength), bytes.suffix(32))
    }

    /// Checks a proof's MAC in constant time (the id was already matched).
    public static func verify(mac: Data, secret: AccountPairingSecret, clientBytes: Data) -> Bool {
        let expected = Self.mac(secret: secret.secret, id: secret.id, clientBytes: clientBytes)
        guard mac.count == expected.count else { return false }
        return zip(mac, expected).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    static func mac(secret: Data, id: Data, clientBytes: Data) -> Data {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: id, info: keyInfo, outputByteCount: 32)
        var message = proofDomain
        message.append(clientBytes)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
    }

    static func equal(_ a: Data, _ b: Data) -> Bool {
        a.count == b.count && zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

/// Apple Account pairing's rules on a host. Pure: the caller keeps it beside `PairingCodes`
/// under one lock, passes the lockout and the clock, and saves what `Verdict` says changed.
///
/// - Only the live secret pairs. A proof naming another id was made with a secret this host has
///   replaced (iCloud hasn't caught up) or never had: it pairs nothing and counts for nothing.
/// - A wrong proof for the live secret counts as a wrong code (`PairingLockout`); while pairing is
///   paused or locked nothing pairs this way either.
/// - **Removing a device sticks**: it still holds the secret, so its key is remembered and refused
///   here until it pairs again with a code or a link, which clears it.
public struct AccountPairingGate: Sendable, Equatable {
    /// At most this many removed devices are remembered; the oldest go first.
    public static let removedLimit = 256

    /// The live secret, nil while the feature is off or unavailable.
    public private(set) var secret: AccountPairingSecret?
    /// Fingerprints of devices removed from this computer, oldest first.
    public private(set) var removed: [String]

    public init(secret: AccountPairingSecret? = nil, removed: [String] = []) {
        self.secret = secret
        self.removed = Array(removed.suffix(Self.removedLimit))
    }

    public mutating func setSecret(_ secret: AccountPairingSecret?) {
        self.secret = secret?.isWellFormed == true ? secret : nil
    }

    /// For `SessionAdmission.begin` off Tailscale: whether `id` names the live secret.
    public func status(of id: Data) -> PairingCheck {
        guard let secret, AccountPairing.equal(secret.id, id) else { return .unavailable }
        return .accepted
    }

    public func isRemoved(_ fingerprint: String) -> Bool { removed.contains(fingerprint) }

    /// What one proof did.
    public struct Verdict: Sendable, Equatable {
        public enum Reason: Sendable, Equatable {
            case paired, wrongProof, notLive, removedDevice, pausedOrLocked
        }
        public var result: PairingCheck
        public var reason: Reason
        /// The lockout changed and should be saved.
        public var lockoutChanged: Bool
        /// This proof paused or locked pairing (withdraw the code on show, tell someone at the computer).
        public var startedPauseOrLock: Bool
    }

    /// Judges a device's proof (`AccountPairing.proof`) over `clientBytes`.
    public func check(proof: Data, clientPublicKey: Data, clientBytes: Data, lockout: inout PairingLockout, wallClock: Date) -> Verdict {
        switch lockout.state(at: wallClock) {
        case .paused(let until):
            return Verdict(result: .paused(until: until), reason: .pausedOrLocked, lockoutChanged: false, startedPauseOrLock: false)
        case .locked:
            return Verdict(result: .locked, reason: .pausedOrLocked, lockoutChanged: false, startedPauseOrLock: false)
        case .open: break
        }
        guard let secret, let (id, mac) = AccountPairing.split(proof), AccountPairing.equal(id, secret.id) else {
            return Verdict(result: .unavailable, reason: .notLive, lockoutChanged: false, startedPauseOrLock: false)
        }
        guard AccountPairing.verify(mac: mac, secret: secret, clientBytes: clientBytes) else {
            let result = lockout.recordMiss(wallClock: wallClock)
            return Verdict(result: result, reason: .wrongProof, lockoutChanged: true, startedPauseOrLock: result != .incorrect)
        }
        // Checked after the proof, so a removed device can't learn anything a wrong proof wouldn't tell it.
        if isRemoved(DeviceIdentity.fingerprint(of: clientPublicKey)) {
            return Verdict(result: .unavailable, reason: .removedDevice, lockoutChanged: false, startedPauseOrLock: false)
        }
        let changed = lockout.recordPairing()
        return Verdict(result: .accepted, reason: .paired, lockoutChanged: changed, startedPauseOrLock: false)
    }

    /// A device was removed from this computer. True when that changed the list.
    @discardableResult
    public mutating func deviceRemoved(_ fingerprint: String) -> Bool {
        guard !removed.contains(fingerprint) else { return false }
        removed.append(fingerprint)
        if removed.count > Self.removedLimit { removed.removeFirst(removed.count - Self.removedLimit) }
        return true
    }

    /// A device paired with a code or a link: it may pair through the Apple Account again.
    @discardableResult
    public mutating func devicePairedByHand(_ fingerprint: String) -> Bool {
        guard let index = removed.firstIndex(of: fingerprint) else { return false }
        removed.remove(at: index)
        return true
    }
}

/// What turning Apple Account pairing on and off does to a host's secret in its store.
public enum AccountPairingKeeper {
    /// At launch with the feature on: the stored secret for this key (its name brought up to date,
    /// which iCloud then carries to the devices), or a new one when there is none.
    public static func resume(store: any AccountPairingStore, hostPublicKey: Data, name: String) throws(AccountPairingStoreError) -> AccountPairingSecret {
        if var stored = try store.secret(forHostKey: hostPublicKey) {
            if stored.name != name {
                stored.name = name
                try store.save(stored)
            }
            return stored
        }
        return try turnOn(store: store, hostPublicKey: hostPublicKey, name: name)
    }

    /// Turned on: always a new secret, so one a removed or lost device kept from before is no good.
    public static func turnOn(store: any AccountPairingStore, hostPublicKey: Data, name: String) throws(AccountPairingStoreError) -> AccountPairingSecret {
        let secret = AccountPairingSecret.make(hostPublicKey: hostPublicKey, name: name)
        try store.save(secret)
        return secret
    }

    /// Turned off: the item goes, here and (through iCloud) on every device.
    public static func turnOff(store: any AccountPairingStore, hostPublicKey: Data) throws(AccountPairingStoreError) {
        try store.delete(hostKey: hostPublicKey)
    }
}

// MARK: Where the secret lives

public enum AccountPairingStoreError: Error, Equatable, Sendable {
    /// This app can't use the shared access group (built without the entitlement, or a Mac host
    /// signed without its provisioning profile). Apple Account pairing is then unavailable.
    case unavailable
    /// Anything else the Keychain said (locked, interrupted).
    case failed(OSStatus)
}

/// Where Apple Account pairing secrets are kept: iCloud Keychain in the apps, memory in tests and
/// DEBUG runs. The host writes and deletes its own; a device only reads.
public protocol AccountPairingStore: Sendable {
    /// The secret for this host key, nil when there is none (or one that isn't for exactly this key).
    func secret(forHostKey hostPublicKey: Data) throws(AccountPairingStoreError) -> AccountPairingSecret?
    /// Saves the secret for its host key, replacing any other.
    func save(_ secret: AccountPairingSecret) throws(AccountPairingStoreError)
    /// Deletes the secret for this host key (and, through iCloud, on every device).
    func delete(hostKey hostPublicKey: Data) throws(AccountPairingStoreError)
}

/// Secrets in memory, for tests and DEBUG runs that hand each side the same secret.
public final class MemoryAccountPairingStore: AccountPairingStore, @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: AccountPairingSecret]

    public init(_ secrets: [AccountPairingSecret] = []) {
        self.secrets = Dictionary(secrets.map { ($0.fingerprint, $0) }) { $1 }
    }

    public func secret(forHostKey hostPublicKey: Data) throws(AccountPairingStoreError) -> AccountPairingSecret? {
        lock.withLock { secrets[DeviceIdentity.fingerprint(of: hostPublicKey)] }.flatMap { $0.hostPublicKey == hostPublicKey ? $0 : nil }
    }

    public func save(_ secret: AccountPairingSecret) throws(AccountPairingStoreError) {
        lock.withLock { secrets[secret.fingerprint] = secret }
    }

    public func delete(hostKey hostPublicKey: Data) throws(AccountPairingStoreError) {
        _ = lock.withLock { secrets.removeValue(forKey: DeviceIdentity.fingerprint(of: hostPublicKey)) }
    }

    /// Every secret held (tests).
    public var all: [AccountPairingSecret] { lock.withLock { Array(secrets.values) } }
}

/// The secrets in iCloud Keychain: synchronizable generic passwords in the data protection
/// Keychain, in the access group Casement and Casement Host share
/// (`$(AppIdentifierPrefix)me.drewlevinson.casement.shared`), filed under the host key's
/// fingerprint. Only an app carrying that group can read them; one without it gets
/// `errSecMissingEntitlement`, reported as `.unavailable`. Nothing here logs.
public struct AccountPairingKeychain: AccountPairingStore {
    /// The shared access group (team `7BVMD7TA97`). Both client entitlements files list it after the
    /// app's own group; Casement Host claims it only when signed with its provisioning profile.
    public static let accessGroup = "7BVMD7TA97.me.drewlevinson.casement.shared"
    public static let service = "me.drewlevinson.casement.account-pairing"

    public init() {}

    private func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: Self.accessGroup,
            kSecAttrSynchronizable as String: true,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    private static func error(_ status: OSStatus) -> AccountPairingStoreError {
        switch status {
        case errSecMissingEntitlement, errSecNotAvailable, errSecNoAccessForItem: .unavailable
        default: .failed(status)
        }
    }

    public func secret(forHostKey hostPublicKey: Data) throws(AccountPairingStoreError) -> AccountPairingSecret? {
        var query = query(account: DeviceIdentity.fingerprint(of: hostPublicKey))
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            // An item filed under this fingerprint but for another key (a fingerprint is 8 bytes) is no item.
            guard let data = item as? Data, let secret = AccountPairingSecret(encoded: data), secret.hostPublicKey == hostPublicKey else { return nil }
            return secret
        case errSecItemNotFound: return nil
        default: throw Self.error(status)
        }
    }

    public func save(_ secret: AccountPairingSecret) throws(AccountPairingStoreError) {
        let query = query(account: secret.fingerprint)
        let attributes: [String: Any] = [
            kSecValueData as String: secret.encoded,
            kSecAttrLabel as String: "Casement pairing",
            // Synchronizable items can't be "this device only".
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updated == errSecItemNotFound {
            let added = SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
            guard added == errSecSuccess else { throw Self.error(added) }
        } else if updated != errSecSuccess {
            throw Self.error(updated)
        }
    }

    public func delete(hostKey hostPublicKey: Data) throws(AccountPairingStoreError) {
        let status = SecItemDelete(query(account: DeviceIdentity.fingerprint(of: hostPublicKey)) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.error(status) }
    }
}
