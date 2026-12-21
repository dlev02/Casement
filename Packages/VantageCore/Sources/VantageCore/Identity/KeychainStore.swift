import Foundation
import Security
#if os(macOS)
import LocalAuthentication
#endif

public enum KeychainError: Error, Sendable {
    case unexpectedStatus(OSStatus)
}

/// Minimal generic-password Keychain wrapper shared by host and client.
///
/// On provisioned macOS builds (App Store, TestFlight, Developer ID notarized
/// Casement Host, and team-signed Xcode builds), all items live in the Data
/// Protection Keychain (`kSecUseDataProtectionKeychain`), governed by
/// code-signing entitlements with zero legacy `SecurityAgent` ACL prompts.
/// Pre-upgrade local items in `login.keychain-db` migrate silently on first
/// read when readable without UI.
///
/// On unprovisioned/unsigned macOS builds and test runners, local items are
/// isolated under a non-production service suffix and updated in place so they
/// never collide with installed Casement / Casement Host credentials.
public struct KeychainStore: Sendable {
    public let service: String
    /// Synchronizable items ride iCloud Keychain to the user's other devices. They can't be
    /// "this device only", so they get the plain after-first-unlock protection class instead.
    public let synchronizable: Bool
    /// Secrets only used while someone is actively using the app (passwords, API keys) are
    /// readable only while the device is unlocked, not merely after the first unlock since boot.
    public let unlockedOnly: Bool

    public init(service: String = "com.benjaminlevinson.vantage", synchronizable: Bool = false, unlockedOnly: Bool = false) {
        self.service = service
        self.synchronizable = synchronizable
        self.unlockedOnly = unlockedOnly
    }

    #if os(macOS)
    private static let productionBundleIdentifiers: Set<String> = [
        "me.drewlevinson.casement",
        "me.drewlevinson.casement.host",
        "me.drewlevinson.casement.widgets",
    ]

    /// `true` when this macOS binary carries a provisioned application
    /// identifier or keychain access group entitlement so Data Protection
    /// Keychain calls succeed without `errSecMissingEntitlement` (-34018).
    private static let supportsDataProtectionKeychain: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        if let appID = SecTaskCopyValueForEntitlement(
            task, "com.apple.application-identifier" as CFString, nil
        ) as? String, !appID.isEmpty {
            return true
        }
        if let groups = SecTaskCopyValueForEntitlement(
            task, "keychain-access-groups" as CFString, nil
        ) as? [String], !groups.isEmpty {
            return true
        }
        return false
    }()

    /// Non-empty for test runners, alternate dev bundle IDs, or unsigned
    /// unprovisioned builds so they never touch installed Casement credentials.
    private static let devServiceSuffix: String = {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
            || Bundle.main.bundlePath.hasSuffix(".xctest")
            || ProcessInfo.processInfo.processName.hasSuffix("xctest")
        {
            return ".tests"
        }
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        if !bundleID.isEmpty, !productionBundleIdentifiers.contains(bundleID) {
            return ".\(bundleID)"
        }
        if !supportsDataProtectionKeychain {
            return ".unsigned"
        }
        return ""
    }()

    private var effectiveService: String {
        Self.devServiceSuffix.isEmpty ? service : service + Self.devServiceSuffix
    }

    private var usesDataProtectionKeychain: Bool {
        synchronizable || Self.supportsDataProtectionKeychain
    }

    private static func silentAuthContext() -> LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }

    private func legacyBaseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecUseAuthenticationContext as String: Self.silentAuthContext(),
        ]
    }
    #endif

    private var accessibility: CFString {
        switch (synchronizable, unlockedOnly) {
        case (true, true): kSecAttrAccessibleWhenUnlocked
        case (true, false): kSecAttrAccessibleAfterFirstUnlock
        case (false, true): kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        case (false, false): kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
    }

    private var baseQuery: [String: Any] {
        #if os(macOS)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: effectiveService,
            kSecAttrSynchronizable as String: synchronizable,
        ]
        if usesDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
        #else
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: synchronizable,
        ]
        #endif
    }

    /// A presence check for the sign-in UI. No password data is requested.
    public func contains(_ account: String) -> Bool {
        var query = baseQuery
        query[kSecAttrAccount as String] = account
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess {
            return true
        }
        #if os(macOS)
        if !synchronizable, Self.supportsDataProtectionKeychain, Self.devServiceSuffix.isEmpty {
            var legacy = legacyBaseQuery(account: account)
            legacy[kSecMatchLimit as String] = kSecMatchLimitOne
            return SecItemCopyMatching(legacy as CFDictionary, nil) == errSecSuccess
        }
        #endif
        return false
    }

    public func data(for account: String) throws -> Data? {
        var query = baseQuery
        query[kSecAttrAccount as String] = account
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess: return item as? Data
        case errSecItemNotFound:
            #if os(macOS)
            if !synchronizable, Self.supportsDataProtectionKeychain, Self.devServiceSuffix.isEmpty {
                return try migrateLegacyItemIfReadable(account: account)
            }
            #endif
            return nil
        default: throw KeychainError.unexpectedStatus(status)
        }
    }

    public func set(_ value: Data, for account: String) throws {
        var query = baseQuery
        query[kSecAttrAccount as String] = account
        #if os(macOS)
        let includeAccessibleOnUpdate = usesDataProtectionKeychain
        #else
        let includeAccessibleOnUpdate = true
        #endif
        var updateAttributes: [String: Any] = [kSecValueData as String: value]
        if includeAccessibleOnUpdate {
            updateAttributes[kSecAttrAccessible as String] = accessibility
        }

        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = value
            addQuery[kSecAttrAccessible as String] = accessibility
            var addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecDuplicateItem {
                addStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
            }
            #if os(macOS)
            if addStatus != errSecSuccess, !usesDataProtectionKeychain {
                addQuery.removeValue(forKey: kSecAttrAccessible as String)
                addStatus = SecItemAdd(addQuery as CFDictionary, nil)
                if addStatus == errSecDuplicateItem {
                    addStatus = SecItemUpdate(query as CFDictionary, [kSecValueData as String: value] as CFDictionary)
                }
            }
            #endif
            guard addStatus == errSecSuccess else { throw KeychainError.unexpectedStatus(addStatus) }
        } else if updateStatus != errSecSuccess {
            throw KeychainError.unexpectedStatus(updateStatus)
        }

        #if os(macOS)
        if !synchronizable, Self.supportsDataProtectionKeychain, Self.devServiceSuffix.isEmpty {
            SecItemDelete(legacyBaseQuery(account: account) as CFDictionary)
        }
        #endif
    }

    public func remove(_ account: String) throws {
        var query = baseQuery
        query[kSecAttrAccount as String] = account
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
        #if os(macOS)
        if !synchronizable, Self.supportsDataProtectionKeychain, Self.devServiceSuffix.isEmpty {
            SecItemDelete(legacyBaseQuery(account: account) as CFDictionary)
        }
        #endif
    }

    #if os(macOS)
    private func migrateLegacyItemIfReadable(account: String) throws -> Data? {
        var legacy = legacyBaseQuery(account: account)
        legacy[kSecReturnData as String] = true
        legacy[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(legacy as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { return nil }
            // Copy into the Data Protection Keychain first; only delete the legacy
            // login.keychain-db copy once the write succeeds.
            try? set(data, for: account)
            return data
        case errSecItemNotFound:
            return nil
        default:
            // Preserve fail-closed behavior (e.g. locked login keychain or
            // unauthorized legacy ACL) instead of reporting the item missing
            // and letting callers replace device identity, trust, or lockout state.
            throw KeychainError.unexpectedStatus(status)
        }
    }
    #endif

    public func string(for account: String) throws -> String? {
        guard let data = try data(for: account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func set(_ value: String, for account: String) throws {
        try set(Data(value.utf8), for: account)
    }

    /// Loads the device identity from the Keychain, creating and storing one if absent.
    public func loadOrCreateIdentity(account: String = "device-identity") throws -> DeviceIdentity {
        if let raw = try data(for: account), let identity = try? DeviceIdentity(rawRepresentation: raw) {
            return identity
        }
        let identity = DeviceIdentity()
        try set(identity.rawRepresentation, for: account)
        return identity
    }
}
