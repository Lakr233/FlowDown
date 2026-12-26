import Foundation
import os
import Security

/// Keeps this device's sign-ins. Everything throws `SubscriptionError.keychainUnavailable` when that does not work: not
/// being able to look is not the same as not being signed in. Account ids are compared without case.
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
}

extension SubscriptionCredentialStoring {
    /// What OpenAI knows this device by. Made before the first sign-in and kept, also after signing out. It says nothing of the person.
    func hostIDForSignIn() throws -> String {
        if let hostID = try hostID() { return hostID }
        let hostID = "urn:uuid:\(UUID().uuidString.lowercased())"
        try saveHostID(hostID)
        return hostID
    }
}

/// Device-only Keychain items, as in `MCPOAuthKeychainStore`.
final class SubscriptionCredentialKeychainStore: SubscriptionCredentialStoring, @unchecked Sendable {
    static let shared = SubscriptionCredentialKeychainStore(service: "wiki.qaq.flow.subscription")

    private static let credentialSuffix = "/credential"
    private static let hostAccount = "host-id"
    let service: String
    private let lock = OSAllocatedUnfairLock()

    init(service: String) { self.service = service }

    func credential(for accountID: String) throws -> SubscriptionCredential? {
        guard let data = try read(Self.account(accountID)) else { return nil }
        do { return try JSONDecoder().decode(SubscriptionCredential.self, from: data) } catch {
            Logger.network.errorFile("[Subscription] a sign-in in the Keychain cannot be read: \(error.logCode)")
            return nil
        }
    }

    func save(_ credential: SubscriptionCredential, for accountID: String) throws {
        try write(JSONEncoder().encode(credential), to: Self.account(accountID))
    }

    func removeCredential(for accountID: String) throws {
        let status = lock.withLock { SecItemDelete(query(Self.account(accountID)) as CFDictionary) }
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.failure("delete", status) }
    }

    func accountIDs() throws -> Set<String> {
        guard let items = try copyMatching(query(), limit: kSecMatchLimitAll, returning: kSecReturnAttributes) as? [[String: Any]] else { return [] }
        return Set(items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String, account.hasSuffix(Self.credentialSuffix) else { return nil }
            return String(account.dropLast(Self.credentialSuffix.count))
        })
    }

    func hostID() throws -> String? { try read(Self.hostAccount).flatMap { String(data: $0, encoding: .utf8) } }
    func saveHostID(_ hostID: String) throws { try write(Data(hostID.utf8), to: Self.hostAccount) }

    @discardableResult
    func removeEverything() -> Bool {
        let status = lock.withLock { SecItemDelete(query() as CFDictionary) }
        guard status == errSecSuccess || status == errSecItemNotFound else {
            _ = Self.failure("delete", status)
            return false
        }
        return true
    }

    func attributes(of accountID: String) throws -> [String: Any]? {
        try copyMatching(query(Self.account(accountID)), limit: kSecMatchLimitOne, returning: kSecReturnAttributes) as? [String: Any]
    }

    private static func account(_ accountID: String) -> String { accountID.lowercased() + credentialSuffix }

    private func query(_ account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any, kSecUseDataProtectionKeychain as String: true,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    private func read(_ account: String) throws -> Data? {
        try copyMatching(query(account), limit: kSecMatchLimitOne, returning: kSecReturnData) as? Data
    }

    private func copyMatching(_ query: [String: Any], limit: CFString, returning: CFString) throws -> CFTypeRef? {
        var query = query
        query[kSecMatchLimit as String] = limit
        query[returning as String] = true
        var result: CFTypeRef?
        let status = lock.withLockUnchecked { SecItemCopyMatching(query as CFDictionary, &result) }
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Self.failure("read", status) }
        return result
    }

    private func write(_ data: Data, to account: String) throws {
        let query = query(account)
        let attributes: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = lock.withLockUnchecked {
            let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            return status == errSecItemNotFound ? SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil) : status
        }
        guard status == errSecSuccess else { throw Self.failure("write", status) }
    }

    private static func failure(_ action: String, _ status: OSStatus) -> SubscriptionError {
        Logger.network.errorFile("[Subscription] Keychain \(action) failed: \(status)")
        return .keychainUnavailable
    }
}

/// For tests.
final class SubscriptionCredentialMemoryStore: SubscriptionCredentialStoring, @unchecked Sendable {
    private struct Contents {
        var credentials: [String: SubscriptionCredential] = [:]
        var hostID: String?
        var refusesWrites = false
        var refusesReads = false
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
            if $0.refusesReads { throw SubscriptionError.keychainUnavailable }
            return body($0)
        }
    }

    private func writing(_ body: @Sendable (inout Contents) -> Void) throws {
        try contents.withLock {
            if $0.refusesWrites { throw SubscriptionError.keychainUnavailable }
            body(&$0)
        }
    }
}
