import CryptoKit
import Darwin
import Foundation
import os
import Security
import Storage

/// Wire-compatible JSON value mirroring `KWWKAuth.JSONValue` so `FlowDownKeyboard` reads and writes the exact
/// same Keychain JSON payloads as the main app without linking `KWWKAI` or `KWWKAuth`.
enum KeyboardJSONValue: Sendable, Equatable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([KeyboardJSONValue])
    case object([String: KeyboardJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let v = try? container.decode(Bool.self) {
            self = .bool(v)
            return
        }
        if let v = try? container.decode(Int.self) {
            self = .int(v)
            return
        }
        if let v = try? container.decode(Double.self) {
            self = .double(v)
            return
        }
        if let v = try? container.decode(String.self) {
            self = .string(v)
            return
        }
        if let v = try? container.decode([KeyboardJSONValue].self) {
            self = .array(v)
            return
        }
        if let v = try? container.decode([String: KeyboardJSONValue].self) {
            self = .object(v)
            return
        }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(v): try container.encode(v)
        case let .int(v): try container.encode(v)
        case let .double(v): try container.encode(v)
        case let .string(v): try container.encode(v)
        case let .array(v): try container.encode(v)
        case let .object(v): try container.encode(v)
        }
    }

    var stringValue: String? {
        if case let .string(v) = self { return v }
        return nil
    }

    var intValue: Int? {
        if case let .int(v) = self { return v }
        return nil
    }

    var objectValue: [String: KeyboardJSONValue]? {
        if case let .object(v) = self { return v }
        return nil
    }
}

/// Wire-compatible mirror of `KWWKAuth.OAuthCredentials`.
struct KeyboardOAuthCredentials: Codable, Equatable, Hashable, Sendable {
    var access: String
    var refresh: String
    var expires: Int64
    var extras: [String: KeyboardJSONValue]

    init(access: String, refresh: String, expires: Int64, extras: [String: KeyboardJSONValue] = [:]) {
        self.access = access
        self.refresh = refresh
        self.expires = expires
        self.extras = extras
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        access = try c.decode(String.self, forKey: .access)
        refresh = try c.decode(String.self, forKey: .refresh)
        expires = try c.decode(Int64.self, forKey: .expires)
        extras = try c.decodeIfPresent([String: KeyboardJSONValue].self, forKey: .extras) ?? [:]
    }

    private enum CodingKeys: String, CodingKey {
        case access, refresh, expires, extras
    }
}

/// Wire-compatible mirror of `SubscriptionCredential` stored in the shared iOS Keychain access group
/// `$(AppIdentifierPrefix)wiki.qaq.flow.subscription`.
struct KeyboardStoredCredential: Codable, Equatable, Sendable {
    struct Tokens: Codable, Equatable, Sendable {
        var access: String
        var refresh: String?
        var expiresAt: Date
        var earliestRefreshAt: Date?
        var scopes: [String]

        func needsRenewal(at now: Date = .now) -> Bool {
            guard now < expiresAt else { return true }
            if refresh == nil { return false }
            if let earliestRefreshAt, now < earliestRefreshAt { return false }
            return expiresAt.timeIntervalSince(now) < 5 * 60
        }
    }

    var tokens: Tokens?
    var idToken: String?
    var clientID: String
    var subject: String
    var savedAt: Date
    var provider: String?
    var kwwkCredentials: KeyboardOAuthCredentials?
    var kwwkStoreID: String?

    var resolvedProvider: KeyboardSubscriptionProvider? {
        guard let raw = provider else { return .chatGPT }
        return KeyboardSubscriptionProvider(rawValue: raw)
    }

    /// As `SubscriptionCredential` has it.
    var isFormerChatGPTSignIn: Bool { resolvedProvider == .chatGPT && kwwkStoreID == nil }

    func renewed(with kwwk: KeyboardOAuthCredentials) -> KeyboardStoredCredential {
        let expiresAt: Date = if kwwk.expires == .max {
            .distantFuture
        } else if kwwk.expires <= 0 {
            .distantPast
        } else {
            Date(timeIntervalSince1970: TimeInterval(kwwk.expires) / 1000.0)
        }
        var copy = self
        copy.tokens = Tokens(
            access: kwwk.access,
            refresh: kwwk.refresh.isEmpty ? nil : kwwk.refresh,
            expiresAt: expiresAt,
            earliestRefreshAt: nil,
            scopes: tokens?.scopes ?? [],
        )
        copy.kwwkCredentials = kwwk
        copy.savedAt = .now
        return copy
    }
}

enum KeyboardCredentialError: Error, Equatable, Sendable {
    case deviceLocked
    case keychainUnavailable
    case signInRequired
    case signInExpired
    case temporarilyUnavailable
}

protocol KeyboardCredentialStoring: AnyObject, Sendable {
    func credential(for accountID: String) throws -> KeyboardStoredCredential?
    func save(_ credential: KeyboardStoredCredential, for accountID: String) throws
    func hostID() throws -> String?
}

protocol KeyboardKeychainOperating: Sendable {
    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?)
    func add(_ attributes: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
}

struct SystemKeyboardKeychainOperations: KeyboardKeychainOperating {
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
}

/// Shared Keychain reader/writer matching `SubscriptionCredentialKeychainStore`'s exact service,
/// access group (`$(AppIdentifierPrefix)wiki.qaq.flow.subscription`), and account naming.
final class KeyboardKeychainCredentialStore: KeyboardCredentialStoring, @unchecked Sendable {
    static let serviceName = "wiki.qaq.flow.subscription"
    static let sharedAccessGroupSuffix = "wiki.qaq.flow.subscription"
    private static let credentialSuffix = "/credential"
    private static let hostAccount = "host-id"

    static let shared: KeyboardKeychainCredentialStore = {
        let group = resolvedSharedAccessGroup(bundle: .main)
        return KeyboardKeychainCredentialStore(service: serviceName, accessGroup: group)
    }()

    static func resolvedSharedAccessGroup(bundle: Bundle = .main) -> String? {
        resolvedSharedAccessGroup(rawPrefix: bundle.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String)
    }

    static func resolvedSharedAccessGroup(rawPrefix: String?) -> String? {
        #if targetEnvironment(macCatalyst)
            return nil
        #else
            guard let rawPrefix, !rawPrefix.contains("$(") else { return nil }
            let prefix = rawPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prefix.isEmpty, prefix.hasSuffix(".") else { return nil }
            return "\(prefix)\(sharedAccessGroupSuffix)"
        #endif
    }

    let service: String
    let accessGroup: String?
    private let keychain: any KeyboardKeychainOperating
    private let lock = OSAllocatedUnfairLock()

    init(
        service: String = serviceName,
        accessGroup: String? = nil,
        keychain: any KeyboardKeychainOperating = SystemKeyboardKeychainOperations(),
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.keychain = keychain
    }

    func credential(for accountID: String) throws -> KeyboardStoredCredential? {
        guard let data = try read(accountID.lowercased() + Self.credentialSuffix) else { return nil }
        return try? JSONDecoder().decode(KeyboardStoredCredential.self, from: data)
    }

    func save(_ credential: KeyboardStoredCredential, for accountID: String) throws {
        let data = try JSONEncoder().encode(credential)
        try write(data, to: accountID.lowercased() + Self.credentialSuffix)
    }

    func hostID() throws -> String? {
        try read(Self.hostAccount).flatMap { String(data: $0, encoding: .utf8) }
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private func read(_ account: String) throws -> Data? {
        var query = baseQuery(account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        let (status, result) = lock.withLockUnchecked { keychain.copyMatching(query) }
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw status == errSecInteractionNotAllowed
                ? KeyboardCredentialError.deviceLocked
                : KeyboardCredentialError.keychainUnavailable
        }
        return result as? Data
    }

    private func write(_ data: Data, to account: String) throws {
        let query = baseQuery(account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = lock.withLockUnchecked {
            let updateStatus = keychain.update(query, attributes: attributes)
            return updateStatus == errSecItemNotFound ? keychain.add(query.merging(attributes) { $1 }) : updateStatus
        }
        guard status == errSecSuccess else {
            throw status == errSecInteractionNotAllowed
                ? KeyboardCredentialError.deviceLocked
                : KeyboardCredentialError.keychainUnavailable
        }
    }
}

/// In-memory credential store for deterministic keyboard unit tests.
final class KeyboardMemoryCredentialStore: KeyboardCredentialStoring, @unchecked Sendable {
    private struct State {
        var items: [String: KeyboardStoredCredential] = [:]
        var hostID: String?
        var readError: KeyboardCredentialError?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setReadError(_ error: KeyboardCredentialError?) {
        state.withLock { $0.readError = error }
    }

    func setHostID(_ hostID: String?) {
        state.withLock { $0.hostID = hostID }
    }

    func credential(for accountID: String) throws -> KeyboardStoredCredential? {
        try state.withLock { s in
            if let error = s.readError { throw error }
            return s.items[accountID.lowercased()]
        }
    }

    func save(_ credential: KeyboardStoredCredential, for accountID: String) throws {
        state.withLock { $0.items[accountID.lowercased()] = credential }
    }

    func removeCredential(for accountID: String) {
        state.withLock { _ = $0.items.removeValue(forKey: accountID.lowercased()) }
    }

    func hostID() throws -> String? {
        state.withLock { $0.hostID }
    }
}

/// Cross-process `flock` helper sharing the EXACT lock file path convention with `SubscriptionCrossProcessLock`
/// (`<group.wiki.qaq>/FlowDown/Locks/subscription-<accountID>.lock`).
enum KeyboardCrossProcessLock {
    static let retryInterval: Duration = .milliseconds(15)
    static let defaultTimeout: Duration = .seconds(15)

    static func lockFileURL(for accountID: String, in directory: URL) -> URL {
        let sanitized = accountID
            .lowercased()
            .map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "_" }
        return directory.appendingPathComponent("subscription-\(String(sanitized)).lock", isDirectory: false)
    }

    static func withAccountLock<Value: Sendable>(
        accountID: String,
        directory: URL? = AppGroup.sharedSubscriptionLocksURL,
        timeout: Duration = defaultTimeout,
        operation: @Sendable () async throws -> Value,
    ) async throws -> Value {
        try Task.checkCancellation()
        guard let directory else { return try await operation() }
        do {
            try AppGroup.ensureDirectoryExcludedFromBackup(directory)
        } catch {
            return try await operation()
        }

        let lockURL = lockFileURL(for: accountID, in: directory)
        let deadline = ContinuousClock.now + timeout
        var lockedFD: Int32 = -1

        while lockedFD < 0 {
            try Task.checkCancellation()
            let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { return try await operation() }

            var acquired = false
            while true {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    acquired = true
                    break
                }
                let err = errno
                if err == EINTR { continue }
                if err != EWOULDBLOCK, err != EAGAIN { break }
                if ContinuousClock.now >= deadline {
                    close(fd)
                    throw URLError(.timedOut)
                }
                do {
                    try Task.checkCancellation()
                    let remaining = ContinuousClock.now.duration(to: deadline)
                    let step = remaining < retryInterval ? max(.milliseconds(1), remaining) : retryInterval
                    try await Task.sleep(for: step)
                } catch {
                    close(fd)
                    throw error
                }
            }

            guard acquired else {
                close(fd)
                return try await operation()
            }

            var fdStat = stat()
            var pathStat = stat()
            if fstat(fd, &fdStat) == 0,
               stat(lockURL.path, &pathStat) == 0,
               fdStat.st_dev == pathStat.st_dev,
               fdStat.st_ino == pathStat.st_ino
            {
                lockedFD = fd
            } else {
                _ = flock(fd, LOCK_UN)
                close(fd)
                if ContinuousClock.now >= deadline {
                    throw URLError(.timedOut)
                }
            }
        }

        defer {
            _ = flock(lockedFD, LOCK_UN)
            close(lockedFD)
        }

        try Task.checkCancellation()
        return try await operation()
    }
}

/// Lightweight pure-Foundation OAuth token resolver and refresher shared with the keyboard extension.
/// Coordinates cross-process refreshes via `KeyboardCrossProcessLock` and posts Darwin state notifications.
final class KeyboardCredentialManager: @unchecked Sendable {
    typealias HTTPExecutor = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    /// Runs a block that keeps the process awake until it returns, and once more with `true` when the time is up.
    typealias BackgroundActivity = @Sendable (@escaping @Sendable (_ isExpired: Bool) -> Void) -> Void

    private static let expiryMarginMs: Int64 = 5 * 60 * 1000
    private static let formAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    let store: any KeyboardCredentialStoring
    let lockDirectory: URL?
    let httpExecutor: HTTPExecutor
    let onStatePersisted: @Sendable () -> Void
    private let backgroundActivity: BackgroundActivity

    init(
        store: any KeyboardCredentialStoring = KeyboardKeychainCredentialStore.shared,
        lockDirectory: URL? = AppGroup.sharedSubscriptionLocksURL,
        httpExecutor: HTTPExecutor? = nil,
        onStatePersisted: (@Sendable () -> Void)? = nil,
        backgroundActivity: @escaping BackgroundActivity = {
            ProcessInfo.processInfo.performExpiringActivity(withReason: "wiki.qaq.flowdown.subscription", using: $0)
        },
    ) {
        self.store = store
        self.lockDirectory = lockDirectory
        self.backgroundActivity = backgroundActivity
        if let httpExecutor {
            self.httpExecutor = httpExecutor
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 12
            config.timeoutIntervalForResource = 12
            config.httpCookieAcceptPolicy = .never
            config.httpShouldSetCookies = false
            config.urlCache = nil
            let session = URLSession(configuration: config)
            self.httpExecutor = { request in
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw KeyboardCredentialError.temporarilyUnavailable
                }
                return (data, http)
            }
        }
        self.onStatePersisted = onStatePersisted ?? {
            #if !targetEnvironment(macCatalyst)
                FileProviderDarwinNotify.post(name: AppGroup.subscriptionStateDidChangeNotification)
            #endif
        }
    }

    func validCredential(
        for accountID: String,
        provider: KeyboardSubscriptionProvider,
        region: String? = nil,
        replacing rejectedAccess: String? = nil,
        deadline: Date? = nil,
        minimumRemaining: TimeInterval = 0.1,
    ) async throws -> KeyboardStoredCredential {
        let floor = max(0, minimumRemaining)
        if let deadline, deadline.timeIntervalSinceNow <= floor {
            throw URLError(.timedOut)
        }
        guard let initial = try store.credential(for: accountID) else {
            throw KeyboardCredentialError.signInRequired
        }
        guard let tokens = initial.tokens else {
            throw KeyboardCredentialError.signInExpired
        }
        let needsRefresh = (rejectedAccess != nil && tokens.access == rejectedAccess) || tokens.needsRenewal()
        guard needsRefresh else { return initial }

        let lockTimeout: Duration
        if let deadline {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > floor else { throw URLError(.timedOut) }
            lockTimeout = .milliseconds(max(1, Int64(remaining * 1000)))
        } else {
            lockTimeout = KeyboardCrossProcessLock.defaultTimeout
        }

        return try await holdingLock(accountID: accountID, timeout: lockTimeout, deadline: deadline) {
            if let deadline, deadline.timeIntervalSinceNow <= floor {
                throw URLError(.timedOut)
            }
            guard let latest = try self.store.credential(for: accountID) else {
                throw KeyboardCredentialError.signInRequired
            }
            guard let latestTokens = latest.tokens else {
                throw KeyboardCredentialError.signInExpired
            }
            if let rejectedAccess, latestTokens.access != rejectedAccess, !latestTokens.needsRenewal() {
                return latest
            }
            if rejectedAccess == nil, !latestTokens.needsRenewal() {
                return latest
            }

            guard let refreshToken = latestTokens.refresh, !refreshToken.isEmpty else {
                if let rejectedAccess {
                    if let newer = try self.markExpiredHoldingLock(
                        accountID: accountID,
                        usedRefresh: nil,
                        usedAccess: rejectedAccess,
                    ) {
                        return newer
                    }
                    throw KeyboardCredentialError.signInExpired
                }
                if !(Date.now < latestTokens.expiresAt) {
                    if let newer = try self.markExpiredHoldingLock(
                        accountID: accountID,
                        usedRefresh: nil,
                        usedAccess: latestTokens.access,
                    ) {
                        return newer
                    }
                    throw KeyboardCredentialError.signInExpired
                }
                return latest
            }

            let renewed: KeyboardStoredCredential
            do {
                renewed = try await self.refreshCredential(
                    latest,
                    provider: provider,
                    region: region,
                    refreshToken: refreshToken,
                    deadline: deadline,
                    minimumRemaining: floor,
                )
            } catch KeyboardCredentialError.signInExpired {
                if let newer = try self.markExpiredHoldingLock(
                    accountID: accountID,
                    usedRefresh: refreshToken,
                    usedAccess: nil,
                ) {
                    return newer
                }
                throw KeyboardCredentialError.signInExpired
            } catch {
                if error is CancellationError { throw error }
                if let deadline, deadline.timeIntervalSinceNow <= floor {
                    throw URLError(.timedOut)
                }
                let isTransientFailure = error is URLError
                    || (error as? KeyboardCredentialError) == .temporarilyUnavailable
                if isTransientFailure, rejectedAccess == nil, Date.now < latestTokens.expiresAt {
                    return latest
                }
                throw error
            }

            // CAS write-back verification (aligned with SubscriptionSessions.swift:427):
            // Kept outside the refresh catch block so concurrent sign-out (.signInRequired) during an
            // early-refresh window can never fall back to returning the signed-out credential.
            guard let current = try self.store.credential(for: accountID) else {
                throw KeyboardCredentialError.signInRequired
            }
            guard current.tokens?.refresh == refreshToken else {
                guard current.tokens != nil else {
                    throw KeyboardCredentialError.signInExpired
                }
                return current
            }
            try self.store.save(renewed, for: accountID)
            self.onStatePersisted()
            return renewed
        }
    }

    /// Runs `renewal` under the lock of the account. A refresh token works only once, so a renewal that has begun goes on
    /// until its answer is saved, and keeps the lock until then. Whoever is cancelled or reaches `deadline` just stops
    /// waiting. Only iOS can end it: a keyboard that is suspended with the lock is killed.
    private func holdingLock(
        accountID: String,
        timeout: Duration,
        deadline: Date?,
        renewal: @escaping @Sendable () async throws -> KeyboardStoredCredential,
    ) async throws -> KeyboardStoredCredential {
        try Task.checkCancellation()
        let (answers, answer) = AsyncThrowingStream<KeyboardStoredCredential, any Error>.makeStream()
        let hasBegun = OSAllocatedUnfairLock(initialState: false)
        let running = DispatchGroup()
        running.enter()
        let work = Task { [lockDirectory] in
            do {
                let credential = try await KeyboardCrossProcessLock.withAccountLock(accountID: accountID, directory: lockDirectory, timeout: timeout) {
                    hasBegun.withLock { $0 = true }
                    try Task.checkCancellation()
                    return try await renewal()
                }
                answer.yield(credential)
                answer.finish()
            } catch {
                answer.finish(throwing: error)
            }
            running.leave()
        }
        backgroundActivity { isExpired in
            // Called again when the time is up, while the first call still waits.
            if isExpired { work.cancel() }
            running.wait()
        }
        let clock = Task {
            guard let deadline else { return }
            try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            answer.finish(throwing: URLError(.timedOut))
        }
        defer {
            hasBegun.withLock { if !$0 { work.cancel() } }
            clock.cancel()
        }
        for try await credential in answers {
            return credential
        }
        throw CancellationError()
    }

    /// Marks the credential expired only if the current Keychain entry still matches the rejected refresh/access token.
    /// Returns a newer credential if another login or refresh replaced it concurrently; throws `.signInRequired` if
    /// the account was signed out (never resurrecting a deleted Keychain entry).
    private func markExpiredHoldingLock(
        accountID: String,
        usedRefresh: String?,
        usedAccess: String?,
    ) throws -> KeyboardStoredCredential? {
        guard var current = try store.credential(for: accountID) else {
            throw KeyboardCredentialError.signInRequired
        }
        if let tokens = current.tokens {
            if let usedRefresh, tokens.refresh != usedRefresh {
                return current
            }
            if let usedAccess, tokens.access != usedAccess {
                return current
            }
        }
        if current.tokens != nil || current.kwwkCredentials != nil {
            current.tokens = nil
            current.kwwkCredentials = nil
            try store.save(current, for: accountID)
            onStatePersisted()
        }
        return nil
    }

    /// The deadline only decides whether the request is sent. Then it has the time of its session: an answer that is
    /// never read costs the sign-in.
    private func executeRefreshRequest(
        _ request: URLRequest,
        deadline: Date?,
        minimumRemaining: TimeInterval,
    ) async throws -> (Data, HTTPURLResponse) {
        if let deadline, deadline.timeIntervalSinceNow <= minimumRemaining { throw URLError(.timedOut) }
        return try await httpExecutor(request)
    }

    // MARK: - Provider Refresh Implementations

    private func refreshCredential(
        _ credential: KeyboardStoredCredential,
        provider: KeyboardSubscriptionProvider,
        region: String?,
        refreshToken: String,
        deadline: Date?,
        minimumRemaining: TimeInterval,
    ) async throws -> KeyboardStoredCredential {
        switch provider {
        case .chatGPT where !credential.isFormerChatGPTSignIn:
            return try await refreshCodex(credential, refreshToken: refreshToken, deadline: deadline, minimumRemaining: minimumRemaining)
        case .chatGPT:
            return try await refreshChatGPT(credential, refreshToken: refreshToken, deadline: deadline, minimumRemaining: minimumRemaining)
        case .claude:
            return try await refreshClaude(credential, refreshToken: refreshToken, deadline: deadline, minimumRemaining: minimumRemaining)
        case .googleAIUltra:
            return try await refreshGoogleAIUltra(credential, refreshToken: refreshToken, deadline: deadline, minimumRemaining: minimumRemaining)
        case .githubCopilot:
            return try await refreshGitHubCopilot(credential, refreshToken: refreshToken, deadline: deadline, minimumRemaining: minimumRemaining)
        case .kimiCode:
            return try await refreshKimiCode(credential, region: region, refreshToken: refreshToken, deadline: deadline, minimumRemaining: minimumRemaining)
        case .xai:
            return try await refreshWithForm(
                credential,
                tokenURL: "https://auth.x.ai/oauth2/token",
                clientID: "b1a00492-073a-47ea-816f-4c329264a828",
                refreshToken: refreshToken,
                deadline: deadline,
                minimumRemaining: minimumRemaining,
            )
        case .workBuddy:
            return try await refreshWorkBuddy(credential, region: region, refreshToken: refreshToken, deadline: deadline, minimumRemaining: minimumRemaining)
        case .trae:
            return try await refreshTrae(credential, region: region, refreshToken: refreshToken, deadline: deadline, minimumRemaining: minimumRemaining)
        case .raccoon:
            return try await refreshRaccoon(credential, refreshToken: refreshToken, deadline: deadline, minimumRemaining: minimumRemaining)
        case .openRouter, .openCodeGo, .openCodeZen, .zai, .fireworksNexus:
            throw KeyboardCredentialError.temporarilyUnavailable
        }
    }

    private func refreshChatGPT(
        _ credential: KeyboardStoredCredential,
        refreshToken: String,
        deadline: Date?,
        minimumRemaining: TimeInterval,
    ) async throws -> KeyboardStoredCredential {
        var req = URLRequest(url: URL(string: "https://auth.openai.com/api/accounts/oauth/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = Data(Self.formBody([
            "grant_type": "refresh_token",
            "client_id": credential.clientID,
            "refresh_token": refreshToken,
            "resource": "https://api.openai.com/v1",
        ]).utf8)
        let (data, http) = try await executeRefreshRequest(req, deadline: deadline, minimumRemaining: minimumRemaining)
        guard http.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty
        else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        if let tokenType = obj["token_type"] as? String, !tokenType.isEmpty, tokenType.lowercased() != "bearer" {
            throw KeyboardCredentialError.temporarilyUnavailable
        }
        let expiresIn = Self.parseExpiresInSeconds(obj["expires_in"], default: 3600)
        let rotatedRefresh = Self.nonEmptyRefreshToken(obj["refresh_token"], fallback: refreshToken)
        let earliestRefreshAt = Self.parseMomentDate(obj["earliest_refresh_at"])
        let scopes: [String] = if let scopeStr = obj["scope"] as? String, !scopeStr.isEmpty {
            scopeStr.split(separator: " ").map(String.init)
        } else {
            credential.tokens?.scopes ?? []
        }

        var renewed = credential
        renewed.tokens = KeyboardStoredCredential.Tokens(
            access: access,
            refresh: rotatedRefresh,
            expiresAt: Date.now.addingTimeInterval(expiresIn),
            earliestRefreshAt: earliestRefreshAt,
            scopes: scopes,
        )
        if let idToken = obj["id_token"] as? String, !idToken.isEmpty {
            renewed.idToken = idToken
        }
        if var kwwk = renewed.kwwkCredentials {
            let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
            kwwk.access = access
            kwwk.refresh = rotatedRefresh
            kwwk.expires = nowMs + Int64(expiresIn * 1000.0) - Self.expiryMarginMs
            if let earliestRefreshAt {
                kwwk.extras["earliest_refresh_at"] = .double(earliestRefreshAt.timeIntervalSince1970)
            } else {
                kwwk.extras.removeValue(forKey: "earliest_refresh_at")
            }
            renewed.kwwkCredentials = kwwk
        }
        renewed.savedAt = .now
        return renewed
    }

    private func refreshClaude(
        _ credential: KeyboardStoredCredential,
        refreshToken: String,
        deadline: Date?,
        minimumRemaining: TimeInterval,
    ) async throws -> KeyboardStoredCredential {
        var req = URLRequest(url: URL(string: "https://platform.claude.com/v1/oauth/token")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "client_id": "9d1c250a-e61b-44d9-88ed-5944d1962f5e",
            "refresh_token": refreshToken,
        ])
        let (data, http) = try await executeRefreshRequest(req, deadline: deadline, minimumRemaining: minimumRemaining)
        guard http.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty
        else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let expiresIn = Self.parseExpiresInSeconds(obj["expires_in"], default: 3600)
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
        let kwwk = KeyboardOAuthCredentials(
            access: access,
            refresh: Self.nonEmptyRefreshToken(obj["refresh_token"], fallback: refreshToken),
            expires: nowMs + Int64(expiresIn * 1000.0) - Self.expiryMarginMs,
            extras: credential.kwwkCredentials?.extras ?? [:],
        )
        return credential.renewed(with: kwwk)
    }

    private func refreshGoogleAIUltra(
        _ credential: KeyboardStoredCredential,
        refreshToken: String,
        deadline: Date?,
        minimumRemaining: TimeInterval,
    ) async throws -> KeyboardStoredCredential {
        // Aligned with kwwk GoogleAiUltraOAuth extras ("dpopKey", "dpopNonce", "clientId", "clientSecret").
        // Missing or unreadable local config MUST return `.temporarilyUnavailable` and NEVER `.signInExpired`,
        // so the shared Keychain (including the DPoP private key) stays completely untouched.
        let extras = credential.kwwkCredentials?.extras ?? [:]
        guard let keyObj = extras["dpopKey"]?.objectValue,
              (keyObj["kty"]?.stringValue ?? "EC") == "EC",
              (keyObj["crv"]?.stringValue ?? "P-256") == "P-256",
              let x = keyObj["x"]?.stringValue, !x.isEmpty,
              let y = keyObj["y"]?.stringValue, !y.isEmpty,
              let d = keyObj["d"]?.stringValue, !d.isEmpty,
              let rawKey = Self.base64URLDecode(d),
              let privateKey = try? P256.Signing.PrivateKey(rawRepresentation: rawKey)
        else {
            throw KeyboardCredentialError.temporarilyUnavailable
        }
        guard let clientID = extras["clientId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !clientID.isEmpty,
              let clientSecret = extras["clientSecret"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !clientSecret.isEmpty
        else {
            throw KeyboardCredentialError.temporarilyUnavailable
        }
        let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
        let rawNonce = extras["dpopNonce"]?.stringValue
        var nonce: String? = (rawNonce?.isEmpty == false) ? rawNonce : nil
        var iat: Int64?

        func sendOnce() async throws -> (Data, HTTPURLResponse, [String: Any]) {
            var randomBytes = [UInt8](repeating: 0, count: 24)
            _ = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
            let jti = Self.base64URLEncode(Data(randomBytes))
            let header: [String: Any] = [
                "typ": "dpop+jwt",
                "alg": "ES256",
                "jwk": ["kty": "EC", "crv": "P-256", "x": x, "y": y],
            ]
            var payload: [String: Any] = [
                "jti": jti,
                "htm": "POST",
                "htu": tokenURL.absoluteString,
                "iat": iat ?? Int64(Date.now.timeIntervalSince1970),
            ]
            if let nonce, !nonce.isEmpty { payload["nonce"] = nonce }
            let headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
            let payloadData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            let signingInput = Self.base64URLEncode(headerData) + "." + Self.base64URLEncode(payloadData)
            let signature = try privateKey.signature(for: Data(signingInput.utf8))
            let proof = signingInput + "." + Self.base64URLEncode(signature.rawRepresentation)

            var req = URLRequest(url: tokenURL)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue(proof, forHTTPHeaderField: "DPoP")
            req.httpBody = Data(Self.formBody([
                "grant_type": "refresh_token",
                "refresh_token": refreshToken,
                "client_id": clientID,
                "client_secret": clientSecret,
            ]).utf8)
            let (data, http) = try await executeRefreshRequest(req, deadline: deadline, minimumRemaining: minimumRemaining)
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            return (data, http, body)
        }

        var (data, http, body) = try await sendOnce()
        for _ in 0 ..< 2 {
            let err = body["error"] as? String
            if err == "use_dpop_nonce",
               let fresh = http.value(forHTTPHeaderField: "DPoP-Nonce"),
               !fresh.isEmpty,
               fresh != nonce
            {
                nonce = fresh
                (data, http, body) = try await sendOnce()
            } else if err == "invalid_dpop_proof",
                      iat == nil,
                      let dateHeader = http.value(forHTTPHeaderField: "Date"),
                      let serverTime = Self.parseHTTPDate(dateHeader)
            {
                iat = serverTime
                (data, http, body) = try await sendOnce()
            } else {
                break
            }
        }

        guard http.statusCode == 200, let access = body["access_token"] as? String, !access.isEmpty else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let expiresIn = Self.parseExpiresInSeconds(body["expires_in"], default: 3599)
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
        var updatedExtras = extras
        let headerNonce = http.value(forHTTPHeaderField: "DPoP-Nonce").flatMap { $0.isEmpty ? nil : $0 }
        if let keptNonce = headerNonce ?? nonce, !keptNonce.isEmpty {
            updatedExtras["dpopNonce"] = .string(keptNonce)
        }
        let kwwk = KeyboardOAuthCredentials(
            access: access,
            refresh: Self.nonEmptyRefreshToken(body["refresh_token"], fallback: refreshToken),
            expires: nowMs + Int64(expiresIn * 1000.0) - Self.expiryMarginMs,
            extras: updatedExtras,
        )
        return credential.renewed(with: kwwk)
    }

    private func refreshGitHubCopilot(
        _ credential: KeyboardStoredCredential,
        refreshToken: String,
        deadline: Date?,
        minimumRemaining: TimeInterval,
    ) async throws -> KeyboardStoredCredential {
        var req = URLRequest(url: URL(string: "https://api.github.com/copilot_internal/v2/token")!)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("token \(refreshToken)", forHTTPHeaderField: "Authorization")
        req.setValue("vscode/1.107.0", forHTTPHeaderField: "editor-version")
        req.setValue("copilot-chat/0.35.0", forHTTPHeaderField: "editor-plugin-version")
        req.setValue("GitHubCopilotChat/0.35.0", forHTTPHeaderField: "user-agent")
        req.setValue("vscode-chat", forHTTPHeaderField: "copilot-integration-id")
        let (data, http) = try await executeRefreshRequest(req, deadline: deadline, minimumRemaining: minimumRemaining)
        guard http.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let token = obj["token"] as? String, !token.isEmpty
        else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let expiresAtSec: Int64 = Self.parseInt64(obj["expires_at"]).flatMap { $0 > 0 ? $0 : nil }
            ?? (Int64(Date.now.timeIntervalSince1970) + 25 * 60)
        var extras = credential.kwwkCredentials?.extras ?? [:]
        if let endpoints = obj["endpoints"] as? [String: Any],
           let api = (endpoints["api"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !api.isEmpty
        {
            extras["endpoint"] = .string(api)
        }
        let kwwk = KeyboardOAuthCredentials(
            access: token,
            refresh: refreshToken,
            expires: expiresAtSec * 1000 - Self.expiryMarginMs,
            extras: extras,
        )
        return credential.renewed(with: kwwk)
    }

    private func refreshKimiCode(
        _ credential: KeyboardStoredCredential,
        region: String?,
        refreshToken: String,
        deadline: Date?,
        minimumRemaining: TimeInterval,
    ) async throws -> KeyboardStoredCredential {
        let isChina: Bool = if credential.kwwkStoreID == "kimi-coding" {
            true
        } else if credential.kwwkStoreID == "kimi-coding-ai" {
            false
        } else {
            region?.lowercased() == "china"
        }
        let tokenURL = URL(string: isChina ? "https://auth.kimi.com/api/oauth/token" : "https://auth.kimi.ai/api/oauth/token")!
        let extras = credential.kwwkCredentials?.extras ?? [:]
        let recordedDeviceID = extras["deviceId"]?.stringValue
        let storedHostID = try? store.hostID()
        let deviceID: String = if let recordedDeviceID, !recordedDeviceID.isEmpty {
            recordedDeviceID
        } else if let storedHostID, !storedHostID.isEmpty {
            storedHostID
        } else {
            UUID().uuidString.lowercased()
        }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("KimiCLI/1.5", forHTTPHeaderField: "User-Agent")
        req.setValue("kimi_cli", forHTTPHeaderField: "X-Msh-Platform")
        req.setValue("1.5", forHTTPHeaderField: "X-Msh-Version")
        req.setValue("FlowDown", forHTTPHeaderField: "X-Msh-Device-Name")
        req.setValue("iOS", forHTTPHeaderField: "X-Msh-Device-Model")
        req.setValue("iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)", forHTTPHeaderField: "X-Msh-Os-Version")
        req.setValue(deviceID, forHTTPHeaderField: "X-Msh-Device-Id")
        req.httpBody = Data(Self.formBody([
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": "17e5f671-d194-4dfb-9706-5516cb48c098",
        ]).utf8)
        let (data, http) = try await executeRefreshRequest(req, deadline: deadline, minimumRemaining: minimumRemaining)
        guard http.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty
        else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let expiresIn = Self.parseExpiresInSeconds(obj["expires_in"], default: 3600)
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
        var updatedExtras = extras
        updatedExtras["deviceId"] = .string(deviceID)
        let kwwk = KeyboardOAuthCredentials(
            access: access,
            refresh: Self.nonEmptyRefreshToken(obj["refresh_token"], fallback: refreshToken),
            expires: nowMs + Int64(expiresIn * 1000.0) - Self.expiryMarginMs,
            extras: updatedExtras,
        )
        return credential.renewed(with: kwwk)
    }

    /// The plain OAuth 2 renewal.
    private func refreshWithForm(
        _ credential: KeyboardStoredCredential,
        tokenURL: String,
        clientID: String,
        headers: [String: String] = [:],
        unauthorized: KeyboardCredentialError? = nil,
        refreshToken: String,
        deadline: Date?,
        minimumRemaining: TimeInterval,
    ) async throws -> KeyboardStoredCredential {
        var req = URLRequest(url: URL(string: tokenURL)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in headers { req.setValue(value, forHTTPHeaderField: name) }
        req.httpBody = Data(Self.formBody([
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientID,
        ]).utf8)
        let (data, http) = try await executeRefreshRequest(req, deadline: deadline, minimumRemaining: minimumRemaining)
        guard http.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty
        else {
            if http.statusCode == 401, let unauthorized { throw unauthorized }
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let expiresIn = Self.parseExpiresInSeconds(obj["expires_in"], default: 3600)
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
        let kwwk = KeyboardOAuthCredentials(
            access: access,
            refresh: Self.nonEmptyRefreshToken(obj["refresh_token"], fallback: refreshToken),
            expires: nowMs + Int64(expiresIn * 1000.0) - Self.expiryMarginMs,
            extras: credential.kwwkCredentials?.extras ?? [:],
        )
        return credential.renewed(with: kwwk)
    }

    private func refreshCodex(
        _ credential: KeyboardStoredCredential,
        refreshToken: String,
        deadline: Date?,
        minimumRemaining: TimeInterval,
    ) async throws -> KeyboardStoredCredential {
        var renewed = try await refreshWithForm(
            credential,
            tokenURL: "https://auth.openai.com/oauth/token",
            clientID: "app_EMoamEEZ73f0CkXaXp7hrann",
            headers: KeyboardTextActionService.chatGPTIdentityHeaders,
            // Whatever code comes with it, ChatGPT takes the sign-in no longer. `signInExpired` would delete the tokens.
            unauthorized: .signInRequired,
            refreshToken: refreshToken,
            deadline: deadline,
            minimumRemaining: minimumRemaining,
        )
        if let access = renewed.tokens?.access, let accountID = Self.codexAccountID(in: access) {
            renewed.kwwkCredentials?.extras["accountId"] = .string(accountID)
        }
        return renewed
    }

    private func refreshWorkBuddy(
        _ credential: KeyboardStoredCredential,
        region: String?,
        refreshToken: String,
        deadline: Date?,
        minimumRemaining: TimeInterval,
    ) async throws -> KeyboardStoredCredential {
        // Aligned 1:1 with kwwk WorkBuddyOAuth.refresh. Never self-destruct Keychain solely on local
        // refreshExpiresAt timestamp (which may suffer from clock skew or stale metadata).
        let extras = credential.kwwkCredentials?.extras ?? [:]
        let isChina = (region?.lowercased() == "china") || (credential.kwwkStoreID == "workbuddy")
        let base = isChina ? "https://copilot.tencent.com" : "https://www.workbuddy.ai"
        var req = URLRequest(url: URL(string: "\(base)/v2/plugin/auth/token/refresh")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("WorkBuddy/5.5.6", forHTTPHeaderField: "User-Agent")
        req.setValue(refreshToken, forHTTPHeaderField: "X-Refresh-Token")
        req.setValue("plugin", forHTTPHeaderField: "X-Auth-Refresh-Source")
        let domain = extras["domain"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDomain = (domain?.isEmpty == false) ? domain! : (URL(string: base)?.host ?? "")
        req.setValue(resolvedDomain, forHTTPHeaderField: "X-Domain")
        if let enterprise = extras["enterpriseId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !enterprise.isEmpty
        {
            req.setValue(enterprise, forHTTPHeaderField: "X-Enterprise-Id")
            req.setValue(enterprise, forHTTPHeaderField: "X-Tenant-Id")
        }
        req.httpBody = Data("{}".utf8)
        let (data, http) = try await executeRefreshRequest(req, deadline: deadline, minimumRemaining: minimumRemaining)
        guard (200 ..< 300).contains(http.statusCode),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        if let bizCode = Self.parseInt64(root["code"]), bizCode != 0 {
            // Matching WorkBuddyOAuthProvider: a non-zero business code under HTTP 200 never wipes Keychain.
            throw KeyboardCredentialError.temporarilyUnavailable
        }
        let payload = (root["data"] as? [String: Any]) ?? root
        guard let access = payload["accessToken"] as? String, !access.isEmpty else {
            throw KeyboardCredentialError.temporarilyUnavailable
        }
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
        func parseWorkBuddyTimeMs(atKey: String, inKey: String) -> Int64? {
            if let at = Self.parseInt64(payload[atKey]), at > 0 {
                return at > 1_000_000_000_000 ? at : at * 1000
            }
            if let sec = Self.parseInt64(payload[inKey]), sec > 0 {
                return nowMs + sec * 1000
            }
            return nil
        }

        var updatedExtras = extras
        for key in ["domain", "tokenType"] {
            if let value = payload[key] as? String, !value.isEmpty {
                updatedExtras[key] = .string(value)
            }
        }
        if let refreshEnds = parseWorkBuddyTimeMs(atKey: "refreshExpiresAt", inKey: "refreshExpiresIn") {
            updatedExtras["refreshExpiresAt"] = .int(Int(clamping: refreshEnds))
        }

        let expiresAtMs: Int64
        if let parsed = parseWorkBuddyTimeMs(atKey: "expiresAt", inKey: "expiresIn") {
            expiresAtMs = parsed - Self.expiryMarginMs
        } else if let jwtExp = Self.jwtExpiryMillis(access) {
            expiresAtMs = jwtExp
        } else {
            expiresAtMs = nowMs + 60 * 60 * 1000 - Self.expiryMarginMs
        }

        let rotated = Self.nonEmptyRefreshToken(payload["refreshToken"], fallback: refreshToken)
        let kwwk = KeyboardOAuthCredentials(
            access: access,
            refresh: rotated,
            expires: expiresAtMs,
            extras: updatedExtras,
        )
        return credential.renewed(with: kwwk)
    }

    private func refreshTrae(
        _ credential: KeyboardStoredCredential,
        region: String?,
        refreshToken: String,
        deadline: Date?,
        minimumRemaining: TimeInterval,
    ) async throws -> KeyboardStoredCredential {
        // Aligned 1:1 with kwwk TraeOAuthProvider.refresh.
        let extras = credential.kwwkCredentials?.extras ?? [:]
        let isChina: Bool = if credential.kwwkStoreID == "trae" {
            true
        } else if credential.kwwkStoreID == "trae-intl" {
            false
        } else {
            region?.lowercased() == "china"
        }
        let allowedOrigins: [String] = isChina
            ? ["https://api.trae.cn"]
            : [
                "https://grow-normal.trae.ai",
                "https://growsg-normal.trae.ai",
                "https://grow-normal.traeapi.us",
                "https://api.marscode.com",
                "https://api.trae.ai",
                "https://www.trae.ai",
            ]
        let recorded = extras["oauthHost"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let gate: String
        if recorded.isEmpty {
            gate = allowedOrigins[0]
        } else {
            let normalizedRecorded = recorded.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let matched = allowedOrigins.first(where: {
                $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")) == normalizedRecorded
            }) else {
                // Never wipe Keychain or leak tokens to an unrecognized host.
                throw KeyboardCredentialError.temporarilyUnavailable
            }
            gate = matched
        }
        guard let url = URL(string: "\(gate)/cloudide/api/v3/trae/oauth/ExchangeToken") else {
            throw KeyboardCredentialError.temporarilyUnavailable
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "ClientID": "ono9krqynydwx5",
            "RefreshToken": refreshToken,
            "ClientSecret": "-",
            "UserID": extras["userId"]?.stringValue ?? "",
        ], options: [.sortedKeys])
        let (data, http) = try await executeRefreshRequest(req, deadline: deadline, minimumRemaining: minimumRemaining)
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let root, let gateCode = Self.gateRefusalCode(in: root) {
            if gateCode == 20101 {
                throw KeyboardCredentialError.signInExpired
            }
            throw KeyboardCredentialError.temporarilyUnavailable
        }
        guard http.statusCode == 200, let root else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let result = (root["Result"] as? [String: Any])
            ?? (root["result"] as? [String: Any])
            ?? (root["data"] as? [String: Any])
            ?? root
        guard let access = Self.firstNonEmptyString(in: result, keys: ["Token", "token", "AccessToken", "accessToken", "access_token"]) else {
            throw KeyboardCredentialError.temporarilyUnavailable
        }
        let rotated = Self.firstNonEmptyString(in: result, keys: ["RefreshToken", "refreshToken", "refresh_token"]) ?? refreshToken
        let expiresMs = Self.parseGateExpiryMs(
            raw: result["TokenExpireAt"] ?? result["tokenExpireAt"] ?? result["ExpiresAt"] ?? result["expiresAt"],
            expiresInRaw: result["ExpiresIn"] ?? result["expires_in"] ?? result["expiresIn"],
            access: access,
        )
        let kwwk = KeyboardOAuthCredentials(access: access, refresh: rotated, expires: expiresMs, extras: extras)
        return credential.renewed(with: kwwk)
    }

    private func refreshRaccoon(
        _ credential: KeyboardStoredCredential,
        refreshToken: String,
        deadline: Date?,
        minimumRemaining: TimeInterval,
    ) async throws -> KeyboardStoredCredential {
        // Aligned 1:1 with kwwk RaccoonOAuthProvider.refresh.
        var req = URLRequest(url: URL(string: "https://xiaohuanxiong.com/api/web/auth/v1/refresh")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["refresh_token": refreshToken])
        let (data, http) = try await executeRefreshRequest(req, deadline: deadline, minimumRemaining: minimumRemaining)
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let root, let gateCode = Self.gateRefusalCode(in: root) {
            if [200001, 200003, 200012].contains(gateCode) {
                throw KeyboardCredentialError.signInExpired
            }
            throw KeyboardCredentialError.temporarilyUnavailable
        }
        guard http.statusCode == 200, let root else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let payload = ((root["data"] ?? root["Data"]) as? [String: Any]) ?? root
        guard let access = Self.firstNonEmptyString(in: payload, keys: ["access_token", "accessToken"]) else {
            throw KeyboardCredentialError.temporarilyUnavailable
        }
        let rotated = Self.firstNonEmptyString(in: payload, keys: ["refresh_token", "refreshToken"]) ?? refreshToken
        var extras = credential.kwwkCredentials?.extras ?? [:]
        if let office = Self.firstNonEmptyString(in: payload, keys: ["office_identity", "officeIdentity"]) {
            extras["officeIdentity"] = .string(office)
        }
        let expiresMs = Self.parseGateExpiryMs(
            raw: payload["expires_at"] ?? payload["expiresAt"] ?? payload["exp"],
            expiresInRaw: payload["expires_in"] ?? payload["expiresIn"],
            access: access,
        )
        let kwwk = KeyboardOAuthCredentials(access: access, refresh: rotated, expires: expiresMs, extras: extras)
        return credential.renewed(with: kwwk)
    }

    // MARK: - Helpers

    /// Classifies non-200 OAuth2 `/token` refresh errors without wiping Keychain on bare HTTP 401/403
    /// responses lacking an explicit terminal OAuth error code (aligned with `ChatGPTOAuthClient.Refusal.endsSignIn`).
    static func classifyRefreshError(status: Int, data: Data) -> KeyboardCredentialError {
        guard (400 ..< 500).contains(status), status != 403, status != 408, status != 429 else {
            return .temporarilyUnavailable
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .temporarilyUnavailable
        }
        let errorObj = root["error"] as? [String: Any]
        let responseMetaErr = (root["ResponseMetadata"] as? [String: Any])?["Error"] as? [String: Any]
        let candidates: [Any?] = [
            errorObj?["code"],
            errorObj?["type"],
            root["error"],
            root["code"],
            responseMetaErr?["Code"],
        ]
        let terminalCodes: Set<String> = [
            "invalid_grant",
            "invalid_token",
            "invalid_refresh_token",
            "unauthorized_client",
            "access_denied",
            "revoked",
            "token_revoked",
            "expired_token",
            "token_expired",
            "refresh_token_expired",
            "refresh_token_invalidated",
            "refresh_token_reused",
        ]
        for candidate in candidates {
            guard let text = candidate as? String else { continue }
            let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if terminalCodes.contains(normalized) {
                return .signInExpired
            }
        }
        return .temporarilyUnavailable
    }

    private static func nonEmptyRefreshToken(_ raw: Any?, fallback: String) -> String {
        guard let text = raw as? String, !text.isEmpty else { return fallback }
        return text
    }

    private static func firstNonEmptyString(in object: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let text = object[key] as? String, !text.isEmpty {
                return text
            }
        }
        return nil
    }

    static func parseExpiresInSeconds(_ value: Any?, default fallback: TimeInterval) -> TimeInterval {
        if let number = value as? NSNumber, CFBooleanGetTypeID() != CFGetTypeID(number) {
            let seconds = number.doubleValue
            if seconds.isFinite, seconds > 0 { return seconds }
        }
        if let text = value as? String,
           let seconds = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)),
           seconds.isFinite, seconds > 0
        {
            return seconds
        }
        return fallback
    }

    private static func parseInt64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber, CFBooleanGetTypeID() != CFGetTypeID(number) {
            return Int64(number.doubleValue)
        }
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let direct = Int64(trimmed) { return direct }
            if let dbl = Double(trimmed), dbl.isFinite { return Int64(dbl) }
        }
        return nil
    }

    private static func parseMomentDate(_ value: Any?) -> Date? {
        if let number = value as? NSNumber, CFBooleanGetTypeID() != CFGetTypeID(number) {
            let seconds = number.doubleValue
            if seconds.isFinite, seconds > 0 {
                return Date(timeIntervalSince1970: seconds)
            }
        }
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let seconds = Double(trimmed), seconds.isFinite, seconds > 0 {
                return Date(timeIntervalSince1970: seconds)
            }
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: trimmed) ?? ISO8601DateFormatter().date(from: trimmed) {
                return date
            }
        }
        return nil
    }

    private static func gateRefusalCode(in root: [String: Any]) -> Int? {
        let metadata = root["ResponseMetadata"] as? [String: Any]
        let envelope = (metadata?["Error"] as? [String: Any]) ?? root
        for key in ["code", "Code", "errCode", "ErrCode"] {
            if let code = parseInt64(envelope[key]).map(Int.init), code != 0 {
                return code
            }
        }
        return nil
    }

    private static func parseGateExpiryMs(raw: Any?, expiresInRaw: Any?, access: String) -> Int64 {
        func unixMs(_ value: Double) -> Int64 {
            let whole = Int64(value)
            return (whole > 1_000_000_000_000 ? whole : whole * 1000) - expiryMarginMs
        }
        if let number = raw as? NSNumber, CFBooleanGetTypeID() != CFGetTypeID(number), number.doubleValue > 0 {
            return unixMs(number.doubleValue)
        }
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if let seconds = Double(trimmed), seconds.isFinite, seconds > 0 {
                    return unixMs(seconds)
                }
                let fractional = ISO8601DateFormatter()
                fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = fractional.date(from: trimmed) ?? ISO8601DateFormatter().date(from: trimmed) {
                    return Int64(date.timeIntervalSince1970 * 1000) - expiryMarginMs
                }
            }
        }
        if let expiresInRaw {
            let seconds = parseExpiresInSeconds(expiresInRaw, default: 0)
            if seconds > 0 {
                let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
                return nowMs + Int64(seconds * 1000.0) - expiryMarginMs
            }
        }
        if let jwtExp = jwtExpiryMillis(access) {
            return jwtExp
        }
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
        return nowMs + 55 * 60 * 1000
    }

    private static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count == 3, let data = base64URLDecode(String(parts[1])) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The ChatGPT account an access token belongs to, as `OpenAICodexOAuthProvider` reads it.
    static func codexAccountID(in token: String) -> String? {
        let claim = jwtClaims(token)?["https://api.openai.com/auth"] as? [String: Any]
        guard let accountID = claim?["chatgpt_account_id"] as? String, !accountID.isEmpty else { return nil }
        return accountID
    }

    private static func jwtExpiryMillis(_ token: String) -> Int64? {
        guard let obj = jwtClaims(token) else { return nil }
        if let number = obj["exp"] as? NSNumber, CFBooleanGetTypeID() != CFGetTypeID(number), number.doubleValue > 0 {
            return Int64(number.doubleValue * 1000.0) - expiryMarginMs
        }
        return nil
    }

    private static func formBody(_ params: [String: String]) -> String {
        params.sorted { $0.key < $1.key }.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ text: String) -> Data? {
        var s = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s.append("=") }
        return Data(base64Encoded: s)
    }

    private static func parseHTTPDate(_ value: String) -> Int64? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { Int64($0.timeIntervalSince1970) }
    }
}
