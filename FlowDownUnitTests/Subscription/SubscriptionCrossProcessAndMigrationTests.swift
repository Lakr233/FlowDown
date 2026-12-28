@testable import FlowDown
import Foundation
import KWWKAI
import os
import Security
import Storage
import Testing

private final class MockSubscriptionKeychainBackend: SubscriptionKeychainOperating, @unchecked Sendable {
    struct Key: Hashable {
        let group: String
        let service: String
        let account: String
    }

    private struct State {
        var items: [Key: Data] = [:]
        var readStatusOverride: [String: OSStatus] = [:]
        var writeStatusOverride: [String: OSStatus] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func seed(group: String, service: String, account: String, data: Data) {
        state.withLock { $0.items[Key(group: group, service: service, account: account)] = data }
    }

    func rawData(group: String, service: String, account: String) -> Data? {
        state.withLock { $0.items[Key(group: group, service: service, account: account)] }
    }

    func setReadStatus(_ status: OSStatus?, forGroup group: String) {
        state.withLock { $0.readStatusOverride[group] = status }
    }

    func setWriteStatus(_ status: OSStatus?, forGroup group: String) {
        state.withLock { $0.writeStatusOverride[group] = status }
    }

    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
        let group = query[kSecAttrAccessGroup as String] as? String ?? "<default>"
        let service = query[kSecAttrService as String] as? String ?? ""
        let account = query[kSecAttrAccount as String] as? String
        let limitAll = (query[kSecMatchLimit as String] as? String) == (kSecMatchLimitAll as String)
        let wantsData = (query[kSecReturnData as String] as? Bool) == true
        let wantsAttrs = (query[kSecReturnAttributes as String] as? Bool) == true

        return state.withLockUnchecked { s in
            if let override = s.readStatusOverride[group] { return (override, nil) }
            let matched = s.items.filter { key, _ in
                key.group == group && key.service == service && (account == nil || key.account == account)
            }
            guard !matched.isEmpty else { return (errSecItemNotFound, nil) }
            if limitAll, wantsAttrs {
                let dicts: [[String: Any]] = matched.keys.map { [kSecAttrAccount as String: $0.account, kSecAttrAccessGroup as String: $0.group] }
                return (errSecSuccess, dicts as NSArray)
            }
            let first = matched.first!
            if wantsData { return (errSecSuccess, first.value as NSData) }
            if wantsAttrs {
                let dict: [String: Any] = [
                    kSecAttrAccount as String: first.key.account,
                    kSecAttrAccessGroup as String: first.key.group,
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
                    kSecAttrSynchronizable as String: false,
                ]
                return (errSecSuccess, dict as NSDictionary)
            }
            return (errSecSuccess, nil)
        }
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        let group = attributes[kSecAttrAccessGroup as String] as? String ?? "<default>"
        let service = attributes[kSecAttrService as String] as? String ?? ""
        let account = attributes[kSecAttrAccount as String] as? String ?? ""
        let data = attributes[kSecValueData as String] as? Data ?? Data()
        return state.withLock { s in
            if let override = s.writeStatusOverride[group] { return override }
            let key = Key(group: group, service: service, account: account)
            if s.items[key] != nil { return errSecDuplicateItem }
            s.items[key] = data
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        let group = query[kSecAttrAccessGroup as String] as? String ?? "<default>"
        let service = query[kSecAttrService as String] as? String ?? ""
        let account = query[kSecAttrAccount as String] as? String ?? ""
        let data = attributes[kSecValueData as String] as? Data ?? Data()
        return state.withLock { s in
            if let override = s.writeStatusOverride[group] { return override }
            let key = Key(group: group, service: service, account: account)
            guard s.items[key] != nil else { return errSecItemNotFound }
            s.items[key] = data
            return errSecSuccess
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        let group = query[kSecAttrAccessGroup as String] as? String ?? "<default>"
        let service = query[kSecAttrService as String] as? String ?? ""
        let account = query[kSecAttrAccount as String] as? String
        return state.withLock { s in
            let keysToRemove = s.items.keys.filter {
                $0.group == group && $0.service == service && (account == nil || $0.account == account)
            }
            guard !keysToRemove.isEmpty else { return errSecItemNotFound }
            for key in keysToRemove { s.items.removeValue(forKey: key) }
            return errSecSuccess
        }
    }
}

private final class SlowRotatingOAuthRefresher: OAuthProvider, @unchecked Sendable {
    let id = "anthropic"
    let name = "Anthropic"
    private let lock = OSAllocatedUnfairLock(initialState: 0)

    var refreshCount: Int { lock.withLock { $0 } }

    func refresh(_ credentials: OAuthCredentials, using _: any HTTPClient) async throws -> OAuthCredentials {
        let attempt = lock.withLock { count -> Int in
            count += 1
            return count
        }
        try await Task.sleep(for: .milliseconds(120))
        return OAuthCredentials(
            access: "fresh-access-\(attempt)",
            refresh: "fresh-refresh-\(attempt)",
            expires: Int64(Date.now.addingTimeInterval(3600).timeIntervalSince1970 * 1000),
            extras: credentials.extras,
        )
    }
}

@Suite(.serialized)
struct SubscriptionCrossProcessAndMigrationTests {
    private static let service = "wiki.qaq.flow.subscription"
    private static let sharedGroup = "TEAM123456.wiki.qaq.flow.subscription"
    private static let legacyGroup = "TEAM123456.wiki.qaq.flow"

    private static func makeCredential(access: String = "acc-1", refresh: String = "ref-1") -> SubscriptionCredential {
        SubscriptionCredential(
            tokens: .init(access: access, refresh: refresh, expiresAt: .now.addingTimeInterval(3600), earliestRefreshAt: nil, scopes: [ChatGPTOAuthClient.planScope]),
            idToken: "id-1",
            clientID: "client-1",
            subject: "sub-1",
            savedAt: .now,
            provider: SubscriptionProvider.chatGPT.rawValue,
        )
    }

    @Test
    func `startup migration moves legacy credentials and host-id to shared group and removes legacy copies only after success`() throws {
        let backend = MockSubscriptionKeychainBackend()
        let cred = Self.makeCredential(access: "legacy-access")
        let encoded = try JSONEncoder().encode(cred)
        backend.seed(group: Self.legacyGroup, service: Self.service, account: "acct-a/credential", data: encoded)
        backend.seed(group: Self.legacyGroup, service: Self.service, account: "host-id", data: Data("urn:uuid:host-1".utf8))

        let mainStore = SubscriptionCredentialKeychainStore(
            service: Self.service,
            accessGroup: Self.sharedGroup,
            legacyAccessGroup: Self.legacyGroup,
            canMigrateFromLegacy: true,
            keychain: backend,
        )
        let extensionStore = SubscriptionCredentialKeychainStore(
            service: Self.service,
            accessGroup: Self.sharedGroup,
            legacyAccessGroup: Self.legacyGroup,
            canMigrateFromLegacy: false,
            keychain: backend,
        )

        // Before migration, extension (shared group only) cannot see legacy items while main app sees them in union.
        #expect(try extensionStore.accountIDs().isEmpty)
        #expect(try mainStore.accountIDs() == ["acct-a"])

        // When shared write fails, legacy items must remain intact.
        backend.setWriteStatus(errSecIO, forGroup: Self.sharedGroup)
        mainStore.migrateLegacyItemsIfNeeded()
        #expect(backend.rawData(group: Self.legacyGroup, service: Self.service, account: "acct-a/credential") != nil)
        #expect(backend.rawData(group: Self.legacyGroup, service: Self.service, account: "host-id") != nil)
        #expect(backend.rawData(group: Self.sharedGroup, service: Self.service, account: "acct-a/credential") == nil)

        // Once shared group is writable, migration copies both items to shared group and cleans legacy copies.
        backend.setWriteStatus(nil, forGroup: Self.sharedGroup)
        mainStore.migrateLegacyItemsIfNeeded()
        #expect(backend.rawData(group: Self.legacyGroup, service: Self.service, account: "acct-a/credential") == nil)
        #expect(backend.rawData(group: Self.legacyGroup, service: Self.service, account: "host-id") == nil)
        #expect(try extensionStore.credential(for: "acct-a") == cred)
        #expect(try extensionStore.hostID() == "urn:uuid:host-1")
        #expect(try extensionStore.accountIDs() == ["acct-a"])
    }

    @Test
    func `read fallback migrates on demand and deletions clear both shared and legacy groups`() throws {
        let backend = MockSubscriptionKeychainBackend()
        let credA = Self.makeCredential(access: "a")
        let credB = Self.makeCredential(access: "b")
        backend.seed(group: Self.legacyGroup, service: Self.service, account: "acct-a/credential", data: try JSONEncoder().encode(credA))
        backend.seed(group: Self.legacyGroup, service: Self.service, account: "acct-b/credential", data: try JSONEncoder().encode(credB))
        backend.seed(group: Self.sharedGroup, service: Self.service, account: "acct-b/credential", data: try JSONEncoder().encode(credB))

        let mainStore = SubscriptionCredentialKeychainStore(
            service: Self.service,
            accessGroup: Self.sharedGroup,
            legacyAccessGroup: Self.legacyGroup,
            canMigrateFromLegacy: true,
            keychain: backend,
        )

        #expect(try mainStore.credential(for: "acct-a") == credA)
        #expect(backend.rawData(group: Self.sharedGroup, service: Self.service, account: "acct-a/credential") != nil)
        #expect(backend.rawData(group: Self.legacyGroup, service: Self.service, account: "acct-a/credential") == nil)

        try mainStore.removeCredential(for: "acct-b")
        #expect(backend.rawData(group: Self.sharedGroup, service: Self.service, account: "acct-b/credential") == nil)
        #expect(backend.rawData(group: Self.legacyGroup, service: Self.service, account: "acct-b/credential") == nil)

        backend.seed(group: Self.legacyGroup, service: Self.service, account: "acct-c/credential", data: try JSONEncoder().encode(credA))
        #expect(mainStore.removeEverything())
        #expect(try mainStore.accountIDs().isEmpty)
        #expect(backend.rawData(group: Self.sharedGroup, service: Self.service, account: "acct-a/credential") == nil)
        #expect(backend.rawData(group: Self.legacyGroup, service: Self.service, account: "acct-c/credential") == nil)
    }

    @Test
    func `errSecInteractionNotAllowed maps to deviceLocked instead of signedOut or keychainUnavailable`() throws {
        let backend = MockSubscriptionKeychainBackend()
        backend.setReadStatus(errSecInteractionNotAllowed, forGroup: Self.sharedGroup)
        let store = SubscriptionCredentialKeychainStore(
            service: Self.service,
            accessGroup: Self.sharedGroup,
            legacyAccessGroup: nil,
            canMigrateFromLegacy: false,
            keychain: backend,
        )

        #expect(throws: SubscriptionError.deviceLocked) { _ = try store.credential(for: "acct-locked") }
        #expect(throws: SubscriptionError.deviceLocked) { _ = try store.accountIDs() }

        let sessions = SubscriptionSessions(store: store, lockDirectory: nil, observeDarwinNotifications: false, onStatePersisted: nil)
        #expect(sessions.liveAccessProblem(for: "acct-locked", provider: .claude) == .deviceLocked)
    }

    @Test
    func `cross-process flock serializes concurrent renewals across two sessions and double-checks Keychain with zero duplicate refresh`() async throws {
        let lockDir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-sub-flock-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: lockDir) }

        let sharedStore = SubscriptionCredentialMemoryStore()
        let expiredKWWK = OAuthCredentials(
            access: "stale-access",
            refresh: "rotating-refresh-1",
            expires: Int64(Date.now.addingTimeInterval(-60).timeIntervalSince1970 * 1000),
            extras: [:],
        )
        try sharedStore.save(
            SubscriptionCredential(kwwk: expiredKWWK, provider: .claude, storeID: "anthropic", subject: "sub-claude"),
            for: "acct-flock",
        )

        let refresher = SlowRotatingOAuthRefresher()
        let persistedCount = OSAllocatedUnfairLock(initialState: 0)
        let sessionA = SubscriptionSessions(
            store: sharedStore,
            kwwkRefresherFactory: { _, _ in refresher },
            lockDirectory: lockDir,
            observeDarwinNotifications: false,
            onStatePersisted: { persistedCount.withLock { $0 += 1 } },
        )
        let sessionB = SubscriptionSessions(
            store: sharedStore,
            kwwkRefresherFactory: { _, _ in refresher },
            lockDirectory: lockDir,
            observeDarwinNotifications: false,
            onStatePersisted: { persistedCount.withLock { $0 += 1 } },
        )

        async let credsA = sessionA.kwwkCredentials(for: "acct-flock", provider: .claude)
        async let credsB = sessionB.kwwkCredentials(for: "acct-flock", provider: .claude)
        let (a, b) = try await (credsA, credsB)

        #expect(a.access == "fresh-access-1")
        #expect(b.access == "fresh-access-1")
        #expect(refresher.refreshCount == 1)
        #expect(persistedCount.withLock { $0 } == 1)
    }

    @Test
    @MainActor
    func `DataMaintenance reset clears shared subscription metadata and lock directories`() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-reset-sub-\(UUID().uuidString)", isDirectory: true)
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let lib = root.appendingPathComponent("Library", isDirectory: true)
        let tmp = root.appendingPathComponent("tmp", isDirectory: true)
        let db = root.appendingPathComponent("db", isDirectory: true)
        let cloudDir = root.appendingPathComponent("AppGroup/Models/Cloud", isDirectory: true)
        let subDir = root.appendingPathComponent("AppGroup/Models/Subscriptions", isDirectory: true)
        let lockDir = root.appendingPathComponent("AppGroup/Locks", isDirectory: true)
        for dir in [docs, lib, tmp, db, cloudDir, subDir, lockDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }

        let sampleSub = subDir.appendingPathComponent("acct-1.fdmm")
        let sampleLock = lockDir.appendingPathComponent("subscription-acct-1.lock")
        try Data("meta".utf8).write(to: sampleSub)
        try Data().write(to: sampleLock)

        let suiteName = "fd-reset-sub-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        DataMaintenance.resetHooksForTesting()
        defer { DataMaintenance.resetHooksForTesting() }

        let terminated = OSAllocatedUnfairLock(initialState: false)
        DataMaintenance.appGroupCloudModelsURL = { cloudDir }
        DataMaintenance.appGroupSubscriptionAccountsURL = { subDir }
        DataMaintenance.appGroupSubscriptionLocksURL = { lockDir }
        DataMaintenance.terminationHandler = { terminated.withLock { $0 = true } }
        DataMaintenance.resetTargetsProvider = {
            .init(
                documents: [docs],
                library: [lib],
                temporary: tmp,
                databaseDir: db,
                defaults: defaults,
                domain: suiteName,
                cleanCaches: {},
                legacyDatabaseReset: {},
            )
        }

        await DataMaintenance.reset()

        #expect(terminated.withLock { $0 })
        #expect(!FileManager.default.fileExists(atPath: sampleSub.path))
        #expect(!FileManager.default.fileExists(atPath: sampleLock.path))
    }
}
