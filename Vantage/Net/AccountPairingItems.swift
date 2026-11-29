import Foundation
import VantageCore

/// The Apple Account pairing items this device can read: Casement Host for Mac's secrets in
/// iCloud Keychain (`AccountPairingKeychain`, the access group in both client entitlements files),
/// or with DEBUG `-VantageAccountPairingItem <token>` one handed over by a test host
/// (`--print-account-pairing`). The device only reads; it never writes, deletes or logs them.
enum AccountPairingItems {
    private static let store: any AccountPairingStore = {
        #if DEBUG
        if let item = ClientOptions.accountPairingItem { return MemoryAccountPairingStore([item]) }
        #endif
        return AccountPairingKeychain()
    }()

    /// The item for exactly this host key; nil when there is none or it can't be read (iCloud
    /// Keychain off or not synced yet, a build without the access group, the device locked).
    static func secret(for hostKey: Data) -> AccountPairingSecret? {
        try? store.secret(forHostKey: hostKey)
    }
}
