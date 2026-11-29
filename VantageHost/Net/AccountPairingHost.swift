import Foundation
import Observation
import Security
import VantageCore

/// Settings › Devices › Pair My Devices Automatically: Apple Account pairing on this Mac.
///
/// Available only when the app carries the shared Keychain access group, which Casement Host
/// claims only when signed with its provisioning profile (`VantageHost-VirtualHID.entitlements`);
/// a host built without it has no Apple Account pairing and says nothing about it. On by default
/// where available. While on, the secret for this Mac's key lives in iCloud Keychain
/// (`AccountPairingKeychain`) and in `TrustStore`'s gate; turning it off deletes the item (on every
/// device, through iCloud), turning it on makes a new one. A Keychain write or read that fails for
/// want of the entitlement makes it unavailable; everything else works as before. Nothing about
/// the secret is logged.
@MainActor @Observable
final class AccountPairingHost {
    /// The Settings row shows only when this is true.
    private(set) var isAvailable: Bool
    private(set) var isOn: Bool

    @ObservationIgnored private let store: (any AccountPairingStore)?
    @ObservationIgnored private let trust: TrustStore
    @ObservationIgnored private let hostKey: Data
    @ObservationIgnored private let log = Log(.trust)
    @ObservationIgnored private static let defaultsKey = "vantage.accountPairing"
    /// A test host's switch changes only this run (its defaults are shared with other test hosts
    /// and, in Debug, with the real host).
    @ObservationIgnored private let persists: Bool
    /// The Keychain work in order: a switch flipped twice can't finish out of turn.
    @ObservationIgnored private var work: Task<Void, Never>?

    init(trust: TrustStore, hostKey: Data) {
        self.trust = trust
        self.hostKey = hostKey
        #if DEBUG
        if HostOptions.shared.accountPairingInMemory {
            store = MemoryAccountPairingStore()
            persists = false
            isAvailable = true
            isOn = true
            return
        }
        #endif
        persists = true
        // A synthetic host never touches the Keychain (an unsigned build would prompt).
        if !HostOptions.shared.syntheticCapture, !HostOptions.shared.allowsSelfCurtain, Self.carriesSharedAccessGroup() {
            store = AccountPairingKeychain()
            isAvailable = true
            isOn = UserDefaults.standard.object(forKey: Self.defaultsKey) as? Bool ?? true
        } else {
            store = nil
            isAvailable = false
            isOn = false
        }
    }

    /// At launch: the stored secret for this key (or a new one) while on; while off, whatever item
    /// an earlier run left is deleted.
    func start(name: String) {
        guard isAvailable else { return }
        apply(on: isOn, fresh: false, name: name)
    }

    /// The Settings switch.
    func set(_ on: Bool, name: String) {
        guard isAvailable, on != isOn else { return }
        isOn = on
        if persists { UserDefaults.standard.set(on, forKey: Self.defaultsKey) }
        apply(on: on, fresh: true, name: name)
    }

    private func apply(on: Bool, fresh: Bool, name: String) {
        guard let store else { return }
        if !on { trust.setAccountPairingSecret(nil) }
        let key = hostKey, previous = work
        work = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            let result: Result<AccountPairingSecret?, AccountPairingStoreError>
            do throws(AccountPairingStoreError) {
                if on {
                    result = .success(fresh ? try AccountPairingKeeper.turnOn(store: store, hostPublicKey: key, name: name)
                                            : try AccountPairingKeeper.resume(store: store, hostPublicKey: key, name: name))
                } else {
                    try AccountPairingKeeper.turnOff(store: store, hostPublicKey: key)
                    result = .success(nil)
                }
            } catch {
                result = .failure(error)
            }
            await self?.finish(result, on: on)
        }
    }

    private func finish(_ result: Result<AccountPairingSecret?, AccountPairingStoreError>, on: Bool) {
        // A later switch already decided otherwise.
        guard on == isOn else { return }
        switch result {
        case .success(let secret):
            trust.setAccountPairingSecret(secret)
            log.info("Apple Account pairing \(on ? "on" : "off", privacy: .public)")
            #if DEBUG
            if let secret, HostOptions.shared.printAccountPairing {
                FileHandle.standardOutput.write(Data("account pairing item: \(secret.debugToken)\n".utf8))
            }
            #endif
        case .failure(.unavailable):
            // The access group isn't really there: no row, nothing else changes.
            trust.setAccountPairingSecret(nil)
            isAvailable = false
            log.error("Apple Account pairing is unavailable: the Keychain refused the shared access group")
        case .failure(.failed(let status)):
            trust.setAccountPairingSecret(nil)
            log.error("Apple Account pairing couldn't use the Keychain (\(status, privacy: .public)); devices pair with a code until the next launch")
        }
    }

    #if DEBUG
    /// DEBUG `--account-pairing-keychain-check`: the iCloud Keychain layer on its own, with a
    /// throwaway host key (never this Mac's identity): save an item, read it back, delete it, read
    /// again, and print what happened (never the secret). For a copy signed with the profile
    /// (`scripts/sign-host-with-profile.sh`); an unprofiled build reports it unavailable. Returns
    /// the exit code: 0 when every step did what it should and nothing is left behind.
    nonisolated static func keychainCheck() -> Int32 {
        func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }
        say("entitlement: \(carriesSharedAccessGroup() ? "carries \(AccountPairingKeychain.accessGroup)" : "no shared access group")")
        let store = AccountPairingKeychain()
        let throwaway = AccountPairingSecret.make(hostPublicKey: DeviceIdentity().publicKeyData, name: "Casement Keychain check")
        say("throwaway key fingerprint: \(throwaway.fingerprint)")
        var failed = false
        do {
            try store.save(throwaway)
            say("save: ok")
        } catch {
            say("save: \(error)")
            return error == .unavailable ? 2 : 1
        }
        do {
            let read = try store.secret(forHostKey: throwaway.hostPublicKey)
            say("read: \(read == throwaway ? "the same item" : read == nil ? "nothing" : "a different item")")
            failed = failed || read != throwaway
            let other = try store.secret(forHostKey: DeviceIdentity().publicKeyData)
            say("read for another key: \(other == nil ? "nothing" : "an item")")
            failed = failed || other != nil
        } catch {
            say("read: \(error)")
            failed = true
        }
        do {
            try store.delete(hostKey: throwaway.hostPublicKey)
            say("delete: ok")
            let after = try store.secret(forHostKey: throwaway.hostPublicKey)
            say("read after delete: \(after == nil ? "nothing" : "still there")")
            failed = failed || after != nil
        } catch {
            say("delete: \(error)")
            failed = true
        }
        return failed ? 1 : 0
    }
    #endif

    /// Whether this app's signature claims the shared access group (only a host signed with its
    /// provisioning profile does). Checked before any Keychain call, so an unprofiled host never
    /// touches the data protection Keychain at all.
    nonisolated static func carriesSharedAccessGroup() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) else { return false }
        return (value as? [String])?.contains(AccountPairingKeychain.accessGroup) == true
    }
}
