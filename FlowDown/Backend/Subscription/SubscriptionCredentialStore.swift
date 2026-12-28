import Foundation
import Logger
import os
import Security

/// Keeps this device's sign-ins. Everything throws `SubscriptionError.keychainUnavailable` (or `.deviceLocked` before
/// first unlock) when Keychain access fails: not being able to look is not the same as not being signed in. Account ids
/// are compared without case.
protocol SubscriptionCredentialStoring: AnyObject, Sendable {
    func credential(for accountID: String) throws -> SubscriptionCredential?
    func save(_ credential: SubscriptionCredential, for accountID: String) throws
    func removeCredential(for accountID: String) throws
    /// Lowercased.
    func accountIDs() throws -> Set<String>
    func hostID() throws -> String?
    func saveHostID(_ hostID: String) throws
    /// For erase and reset: the sign-ins and the host id.
    @discardableResult func removeEverything() -> Bool
    /// Migrates any legacy main-app-private Keychain items into the shared iOS subscription access group.
    func migrateLegacyItemsIfNeeded()
}

extension SubscriptionCredentialStoring {
    func migrateLegacyItemsIfNeeded() {}

    /// What OpenAI knows this device by. Made before the first sign-in and kept, also after signing out. It says nothing of the person.
    func hostIDForSignIn() throws -> String {
        if let hostID = try hostID() { return hostID }
        let hostID = "urn:uuid:\(UUID().uuidString.lowercased())"
        try saveHostID(hostID)
        return hostID
    }
}

/// Low-level Keychain operations abstraction so shared/legacy access-group migration and `errSecInteractionNotAllowed`
/// handling can be verified deterministically in unit tests without depending on host entitlements.
protocol SubscriptionKeychainOperating: Sendable {
    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?)
    func add(_ attributes: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

struct SystemSubscriptionKeychainOperations: SubscriptionKeychainOperating {
    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

/// Device-only Keychain items, shared on iOS between FlowDown and `FlowDownTranslationProvider` through a dedicated
/// subscription access group (`$(AppIdentifierPrefix)wiki.qaq.flow.subscription`), with transparent one-way migration
/// from the legacy main-app private group (`$(AppIdentifierPrefix)wiki.qaq.flow`). Mac Catalyst keeps `accessGroup = nil`.
final class SubscriptionCredentialKeychainStore: SubscriptionCredentialStoring, @unchecked Sendable {
    static let sharedAccessGroupSuffix = "wiki.qaq.flow.subscription"
    static let legacyAccessGroupSuffix = "wiki.qaq.flow"

    #if APP_EXTENSION
        static let defaultCanMigrateFromLegacy = false
    #else
        static let defaultCanMigrateFromLegacy = true
    #endif

    static let shared: SubscriptionCredentialKeychainStore = {
        let groups = resolvedAccessGroups(bundle: .main, canMigrateFromLegacy: defaultCanMigrateFromLegacy)
        return SubscriptionCredentialKeychainStore(
            service: "wiki.qaq.flow.subscription",
            accessGroup: groups.shared,
            legacyAccessGroup: groups.legacy,
            canMigrateFromLegacy: defaultCanMigrateFromLegacy,
        )
    }()

    static func resolvedAccessGroups(
        bundle: Bundle = .main,
        canMigrateFromLegacy: Bool = defaultCanMigrateFromLegacy,
    ) -> (shared: String?, legacy: String?) {
        resolvedAccessGroups(
            rawPrefix: bundle.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String,
            canMigrateFromLegacy: canMigrateFromLegacy,
        )
    }

    static func resolvedAccessGroups(
        rawPrefix: String?,
        canMigrateFromLegacy: Bool = defaultCanMigrateFromLegacy,
    ) -> (shared: String?, legacy: String?) {
        #if targetEnvironment(macCatalyst)
            return (nil, nil)
        #else
            guard let rawPrefix, !rawPrefix.contains("$(") else { return (nil, nil) }
            let prefix = rawPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prefix.isEmpty, prefix.hasSuffix(".") else { return (nil, nil) }
            let shared = "\(prefix)\(sharedAccessGroupSuffix)"
            let legacy = canMigrateFromLegacy ? "\(prefix)\(legacyAccessGroupSuffix)" : nil
            return (shared, legacy)
        #endif
    }

    private static let credentialSuffix = "/credential"
    private static let hostAccount = "host-id"

    let service: String
    let accessGroup: String?
    let legacyAccessGroup: String?
    let canMigrateFromLegacy: Bool

    private let keychain: any SubscriptionKeychainOperating
    private let lock = OSAllocatedUnfairLock()

    init(
        service: String,
        accessGroup: String? = nil,
        legacyAccessGroup: String? = nil,
        canMigrateFromLegacy: Bool = false,
        keychain: any SubscriptionKeychainOperating = SystemSubscriptionKeychainOperations(),
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.legacyAccessGroup = canMigrateFromLegacy && legacyAccessGroup != accessGroup ? legacyAccessGroup : nil
        self.canMigrateFromLegacy = canMigrateFromLegacy && self.legacyAccessGroup != nil && accessGroup != nil
        self.keychain = keychain
    }

    func migrateLegacyItemsIfNeeded() {
        guard canMigrateFromLegacy, let legacyGroup = legacyAccessGroup, let sharedGroup = accessGroup else { return }
        guard let legacyAccounts = try? listAccounts(in: legacyGroup) else { return }
        for account in legacyAccounts {
            guard account == Self.hostAccount || account.hasSuffix(Self.credentialSuffix) else { continue }
            guard let data = try? read(account, in: legacyGroup) else { continue }
            do {
                // Insert only (`SecItemAdd`); if the shared group already has an item (`errSecDuplicateItem`),
                // keep the shared copy untouched so a stale legacy leftover never overwrites a rotated token.
                _ = try addIfAbsent(data, to: account, in: sharedGroup)
                _ = delete(account, in: legacyGroup)
            } catch {
                // Keep the legacy copy untouched whenever inserting into the shared group fails.
                Logger.network.errorFile("[Subscription] legacy Keychain migration deferred: \(error.logCode)")
            }
        }
    }

    func credential(for accountID: String) throws -> SubscriptionCredential? {
        guard let data = try readWithMigration(Self.account(accountID)) else { return nil }
        do { return try JSONDecoder().decode(SubscriptionCredential.self, from: data) } catch {
            Logger.network.errorFile("[Subscription] a sign-in in the Keychain cannot be read: \(error.logCode)")
            return nil
        }
    }

    func save(_ credential: SubscriptionCredential, for accountID: String) throws {
        let account = Self.account(accountID)
        try write(JSONEncoder().encode(credential), to: account, in: accessGroup)
        if let legacyGroup = legacyAccessGroup {
            _ = delete(account, in: legacyGroup)
        }
    }

    func removeCredential(for accountID: String) throws {
        let account = Self.account(accountID)
        var firstError: (any Error)?
        do {
            try deleteThrowing(account, in: accessGroup)
        } catch {
            firstError = error
        }
        if let legacyGroup = legacyAccessGroup {
            do {
                try deleteThrowing(account, in: legacyGroup)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }

    func accountIDs() throws -> Set<String> {
        var combined = try listAccounts(in: accessGroup)
        if let legacyGroup = legacyAccessGroup {
            combined.formUnion(try listAccounts(in: legacyGroup))
        }
        return Set(combined.compactMap { account in
            guard account.hasSuffix(Self.credentialSuffix) else { return nil }
            return String(account.dropLast(Self.credentialSuffix.count))
        })
    }

    func hostID() throws -> String? {
        try readWithMigration(Self.hostAccount).flatMap { String(data: $0, encoding: .utf8) }
    }

    func saveHostID(_ hostID: String) throws {
        try write(Data(hostID.utf8), to: Self.hostAccount, in: accessGroup)
        if let legacyGroup = legacyAccessGroup {
            _ = delete(Self.hostAccount, in: legacyGroup)
        }
    }

    @discardableResult
    func removeEverything() -> Bool {
        var allSucceeded = delete(nil, in: accessGroup)
        if let legacyGroup = legacyAccessGroup {
            allSucceeded = delete(nil, in: legacyGroup) && allSucceeded
        }
        return allSucceeded
    }

    func attributes(of accountID: String) throws -> [String: Any]? {
        let account = Self.account(accountID)
        if let attrs = try copyMatching(query(account, accessGroup: accessGroup), limit: kSecMatchLimitOne, returning: kSecReturnAttributes) as? [String: Any] {
            return attrs
        }
        if let legacyGroup = legacyAccessGroup {
            return try copyMatching(query(account, accessGroup: legacyGroup), limit: kSecMatchLimitOne, returning: kSecReturnAttributes) as? [String: Any]
        }
        return nil
    }

    private static func account(_ accountID: String) -> String { accountID.lowercased() + credentialSuffix }

    private func query(_ account: String? = nil, accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any, kSecUseDataProtectionKeychain as String: true,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    private func listAccounts(in group: String?) throws -> Set<String> {
        guard let items = try copyMatching(query(nil, accessGroup: group), limit: kSecMatchLimitAll, returning: kSecReturnAttributes) as? [[String: Any]] else { return [] }
        return Set(items.compactMap { $0[kSecAttrAccount as String] as? String })
    }

    private func readWithMigration(_ account: String) throws -> Data? {
        if let data = try read(account, in: accessGroup) { return data }
        guard canMigrateFromLegacy, let legacyGroup = legacyAccessGroup, let sharedGroup = accessGroup else { return nil }
        guard let legacyData = try read(account, in: legacyGroup) else { return nil }
        do {
            let inserted = try addIfAbsent(legacyData, to: account, in: sharedGroup)
            _ = delete(account, in: legacyGroup)
            if !inserted, let sharedData = try? read(account, in: sharedGroup) {
                return sharedData
            }
        } catch {
            // Preserve the legacy copy if migration insert failed; still return the read credential.
            Logger.network.errorFile("[Subscription] read-fallback Keychain migration deferred: \(error.logCode)")
        }
        return legacyData
    }

    private func read(_ account: String, in group: String?) throws -> Data? {
        try copyMatching(query(account, accessGroup: group), limit: kSecMatchLimitOne, returning: kSecReturnData) as? Data
    }

    private func copyMatching(_ query: [String: Any], limit: CFString, returning: CFString) throws -> AnyObject? {
        var query = query
        query[kSecMatchLimit as String] = limit
        query[returning as String] = true
        let (status, result) = lock.withLockUnchecked { keychain.copyMatching(query) }
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Self.failure("read", status) }
        return result
    }

    /// Adds `data` into `group` only if absent (`SecItemAdd`, never `SecItemUpdate`).
    /// Returns `true` when inserted and `false` when `errSecDuplicateItem` indicates a shared item already exists.
    private func addIfAbsent(_ data: Data, to account: String, in group: String?) throws -> Bool {
        let query = query(account, accessGroup: group)
        let attributes: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = lock.withLockUnchecked { keychain.add(query.merging(attributes) { $1 }) }
        if status == errSecSuccess { return true }
        if status == errSecDuplicateItem { return false }
        throw Self.failure("write", status)
    }

    private func write(_ data: Data, to account: String, in group: String?) throws {
        let query = query(account, accessGroup: group)
        let attributes: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = lock.withLockUnchecked {
            let status = keychain.update(query, attributes: attributes)
            return status == errSecItemNotFound ? keychain.add(query.merging(attributes) { $1 }) : status
        }
        guard status == errSecSuccess else { throw Self.failure("write", status) }
    }

    private func deleteThrowing(_ account: String?, in group: String?) throws {
        let status = lock.withLockUnchecked { keychain.delete(query(account, accessGroup: group)) }
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.failure("delete", status) }
    }

    @discardableResult
    private func delete(_ account: String?, in group: String?) -> Bool {
        let status = lock.withLockUnchecked { keychain.delete(query(account, accessGroup: group)) }
        guard status == errSecSuccess || status == errSecItemNotFound else {
            _ = Self.failure("delete", status)
            return false
        }
        return true
    }

    private static func failure(_ action: String, _ status: OSStatus) -> SubscriptionError {
        Logger.network.errorFile("[Subscription] Keychain \(action) failed: \(status)")
        return status == errSecInteractionNotAllowed ? .deviceLocked : .keychainUnavailable
    }
}

/// For tests.
final class SubscriptionCredentialMemoryStore: SubscriptionCredentialStoring, @unchecked Sendable {
    private struct Contents {
        var credentials: [String: SubscriptionCredential] = [:]
        var hostID: String?
        var refusesWrites = false
        var refusesReads = false
        var readError: SubscriptionError?
        var writeError: SubscriptionError?
    }

    private let contents = OSAllocatedUnfairLock(initialState: Contents())

    var refusesWrites: Bool {
        get { contents.withLock { $0.refusesWrites } }
        set { contents.withLock { $0.refusesWrites = newValue } }
    }

    var refusesReads: Bool {
        get { contents.withLock { $0.refusesReads } }
        set { contents.withLock { $0.refusesReads = newValue } }
    }

    var readError: SubscriptionError? {
        get { contents.withLock { $0.readError } }
        set { contents.withLock { $0.readError = newValue } }
    }

    var writeError: SubscriptionError? {
        get { contents.withLock { $0.writeError } }
        set { contents.withLock { $0.writeError = newValue } }
    }

    func credential(for accountID: String) throws -> SubscriptionCredential? { try reading { $0.credentials[accountID.lowercased()] } }
    func save(_ credential: SubscriptionCredential, for accountID: String) throws { try writing { $0.credentials[accountID.lowercased()] = credential } }
    func removeCredential(for accountID: String) throws { contents.withLock { $0.credentials[accountID.lowercased()] = nil } }
    func accountIDs() throws -> Set<String> { try reading { Set($0.credentials.keys) } }
    func hostID() throws -> String? { try reading { $0.hostID } }
    func saveHostID(_ hostID: String) throws { try writing { $0.hostID = hostID } }

    @discardableResult
    func removeEverything() -> Bool {
        contents.withLock {
            $0.credentials = [:]
            $0.hostID = nil
        }
        return true
    }

    private func reading<T: Sendable>(_ body: @Sendable (Contents) -> T) throws -> T {
        try contents.withLock {
            if let error = $0.readError { throw error }
            if $0.refusesReads { throw SubscriptionError.keychainUnavailable }
            return body($0)
        }
    }

    private func writing(_ body: @Sendable (inout Contents) -> Void) throws {
        try contents.withLock {
            if let error = $0.writeError { throw error }
            if $0.refusesWrites { throw SubscriptionError.keychainUnavailable }
            body(&$0)
        }
    }
}
