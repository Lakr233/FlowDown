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
        #if targetEnvironment(macCatalyst)
            return nil
        #else
            guard let rawPrefix = bundle.object(forInfoDictionaryKey: "AppIdentifierPrefix") as? String,
                  !rawPrefix.contains("$(")
            else { return nil }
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

    private static let expiryMarginMs: Int64 = 5 * 60 * 1000
    private static let formAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    let store: any KeyboardCredentialStoring
    let lockDirectory: URL?
    let httpExecutor: HTTPExecutor
    let onStatePersisted: @Sendable () -> Void

    init(
        store: any KeyboardCredentialStoring = KeyboardKeychainCredentialStore.shared,
        lockDirectory: URL? = AppGroup.sharedSubscriptionLocksURL,
        httpExecutor: HTTPExecutor? = nil,
        onStatePersisted: (@Sendable () -> Void)? = nil,
    ) {
        self.store = store
        self.lockDirectory = lockDirectory
        if let httpExecutor {
            self.httpExecutor = httpExecutor
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 8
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
    ) async throws -> KeyboardStoredCredential {
        guard let initial = try store.credential(for: accountID) else {
            throw KeyboardCredentialError.signInRequired
        }
        guard let tokens = initial.tokens else {
            throw KeyboardCredentialError.signInExpired
        }
        let needsRefresh = (rejectedAccess != nil && tokens.access == rejectedAccess) || tokens.needsRenewal()
        guard needsRefresh else { return initial }

        return try await KeyboardCrossProcessLock.withAccountLock(accountID: accountID, directory: lockDirectory) {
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
                if rejectedAccess != nil {
                    try self.markExpiredHoldingLock(latest, accountID: accountID)
                    throw KeyboardCredentialError.signInExpired
                }
                if Date.now >= latestTokens.expiresAt {
                    try self.markExpiredHoldingLock(latest, accountID: accountID)
                    throw KeyboardCredentialError.signInExpired
                }
                return latest
            }

            do {
                let renewed = try await self.refreshCredential(latest, provider: provider, region: region, refreshToken: refreshToken)
                try self.store.save(renewed, for: accountID)
                self.onStatePersisted()
                return renewed
            } catch KeyboardCredentialError.signInExpired {
                try self.markExpiredHoldingLock(latest, accountID: accountID)
                throw KeyboardCredentialError.signInExpired
            } catch {
                if rejectedAccess == nil, Date.now < latestTokens.expiresAt {
                    return latest
                }
                throw error
            }
        }
    }

    private func markExpiredHoldingLock(_ credential: KeyboardStoredCredential, accountID: String) throws {
        var expired = credential
        expired.tokens = nil
        expired.kwwkCredentials = nil
        try store.save(expired, for: accountID)
        onStatePersisted()
    }

    // MARK: - Provider Refresh Implementations

    private func refreshCredential(
        _ credential: KeyboardStoredCredential,
        provider: KeyboardSubscriptionProvider,
        region: String?,
        refreshToken: String,
    ) async throws -> KeyboardStoredCredential {
        switch provider {
        case .chatGPT:
            return try await refreshChatGPT(credential, refreshToken: refreshToken)
        case .claude:
            return try await refreshClaude(credential, refreshToken: refreshToken)
        case .googleAIUltra:
            return try await refreshGoogleAIUltra(credential, refreshToken: refreshToken)
        case .githubCopilot:
            return try await refreshGitHubCopilot(credential, refreshToken: refreshToken)
        case .kimiCode:
            return try await refreshKimiCode(credential, region: region, refreshToken: refreshToken)
        case .xai:
            return try await refreshXAI(credential, refreshToken: refreshToken)
        case .workBuddy:
            return try await refreshWorkBuddy(credential, region: region, refreshToken: refreshToken)
        case .trae:
            return try await refreshTrae(credential, region: region, refreshToken: refreshToken)
        case .raccoon:
            return try await refreshRaccoon(credential, refreshToken: refreshToken)
        case .openRouter, .openCodeGo, .openCodeZen, .zai, .fireworksNexus:
            throw KeyboardCredentialError.signInExpired
        }
    }

    private func refreshChatGPT(_ credential: KeyboardStoredCredential, refreshToken: String) async throws -> KeyboardStoredCredential {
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
        let (data, http) = try await httpExecutor(req)
        guard http.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty
        else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let expiresIn = (obj["expires_in"] as? Double) ?? Double((obj["expires_in"] as? Int) ?? 3600)
        var renewed = credential
        renewed.tokens = KeyboardStoredCredential.Tokens(
            access: access,
            refresh: (obj["refresh_token"] as? String) ?? refreshToken,
            expiresAt: Date.now.addingTimeInterval(expiresIn),
            earliestRefreshAt: nil,
            scopes: (obj["scope"] as? String).map { $0.split(separator: " ").map(String.init) } ?? credential.tokens?.scopes ?? [],
        )
        if let idToken = obj["id_token"] as? String, !idToken.isEmpty {
            renewed.idToken = idToken
        }
        renewed.savedAt = .now
        return renewed
    }

    private func refreshClaude(_ credential: KeyboardStoredCredential, refreshToken: String) async throws -> KeyboardStoredCredential {
        var req = URLRequest(url: URL(string: "https://platform.claude.com/v1/oauth/token")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "client_id": "9d1c250a-e61b-44d9-88ed-5944d1962f5e",
            "refresh_token": refreshToken,
        ])
        let (data, http) = try await httpExecutor(req)
        guard http.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty
        else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let expiresIn = Int64((obj["expires_in"] as? Int) ?? 3600)
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
        let kwwk = KeyboardOAuthCredentials(
            access: access,
            refresh: (obj["refresh_token"] as? String) ?? refreshToken,
            expires: nowMs + expiresIn * 1000 - Self.expiryMarginMs,
            extras: credential.kwwkCredentials?.extras ?? [:],
        )
        return credential.renewed(with: kwwk)
    }

    private func refreshGoogleAIUltra(_ credential: KeyboardStoredCredential, refreshToken: String) async throws -> KeyboardStoredCredential {
        let extras = credential.kwwkCredentials?.extras ?? [:]
        guard let keyObj = extras["dpopKey"]?.objectValue,
              let x = keyObj["x"]?.stringValue,
              let y = keyObj["y"]?.stringValue,
              let d = keyObj["d"]?.stringValue,
              let rawKey = Self.base64URLDecode(d),
              let privateKey = try? P256.Signing.PrivateKey(rawRepresentation: rawKey)
        else {
            throw KeyboardCredentialError.signInExpired
        }
        guard let clientID = extras["clientId"]?.stringValue, !clientID.isEmpty,
              let clientSecret = extras["clientSecret"]?.stringValue, !clientSecret.isEmpty
        else {
            throw KeyboardCredentialError.signInExpired
        }
        let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
        var nonce = extras["dpopNonce"]?.stringValue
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
            let (data, http) = try await httpExecutor(req)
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
        let expiresIn = Int64((body["expires_in"] as? Int) ?? 3599)
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
        var updatedExtras = extras
        if let keptNonce = http.value(forHTTPHeaderField: "DPoP-Nonce") ?? nonce, !keptNonce.isEmpty {
            updatedExtras["dpopNonce"] = .string(keptNonce)
        }
        let kwwk = KeyboardOAuthCredentials(
            access: access,
            refresh: (body["refresh_token"] as? String) ?? refreshToken,
            expires: nowMs + expiresIn * 1000 - Self.expiryMarginMs,
            extras: updatedExtras,
        )
        return credential.renewed(with: kwwk)
    }

    private func refreshGitHubCopilot(_ credential: KeyboardStoredCredential, refreshToken: String) async throws -> KeyboardStoredCredential {
        var req = URLRequest(url: URL(string: "https://api.github.com/copilot_internal/v2/token")!)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(refreshToken)", forHTTPHeaderField: "Authorization")
        req.setValue("vscode/1.107.0", forHTTPHeaderField: "editor-version")
        req.setValue("copilot-chat/0.35.0", forHTTPHeaderField: "editor-plugin-version")
        req.setValue("GitHubCopilotChat/0.35.0", forHTTPHeaderField: "user-agent")
        req.setValue("vscode-chat", forHTTPHeaderField: "copilot-integration-id")
        let (data, http) = try await httpExecutor(req)
        guard http.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let token = obj["token"] as? String, !token.isEmpty
        else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let expiresAtSec: Int64 = if let v = obj["expires_at"] as? Int64 {
            v
        } else if let v = obj["expires_at"] as? Int {
            Int64(v)
        } else if let v = obj["expires_at"] as? Double {
            Int64(v)
        } else {
            Int64(Date.now.timeIntervalSince1970) + 25 * 60
        }
        var extras = credential.kwwkCredentials?.extras ?? [:]
        if let endpoints = obj["endpoints"] as? [String: Any], let api = endpoints["api"] as? String, !api.isEmpty {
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

    private func refreshKimiCode(_ credential: KeyboardStoredCredential, region: String?, refreshToken: String) async throws -> KeyboardStoredCredential {
        let isChina = (credential.kwwkStoreID == "kimi-coding") || (region == "china")
        let tokenURL = URL(string: isChina ? "https://auth.kimi.com/api/oauth/token" : "https://auth.kimi.ai/api/oauth/token")!
        let extras = credential.kwwkCredentials?.extras ?? [:]
        let deviceID = extras["deviceId"]?.stringValue ?? (try? store.hostID()) ?? UUID().uuidString.lowercased()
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
        let (data, http) = try await httpExecutor(req)
        guard http.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty
        else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let expiresIn = Int64((obj["expires_in"] as? Int) ?? 3600)
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
        var updatedExtras = extras
        updatedExtras["deviceId"] = .string(deviceID)
        let kwwk = KeyboardOAuthCredentials(
            access: access,
            refresh: (obj["refresh_token"] as? String) ?? refreshToken,
            expires: nowMs + expiresIn * 1000 - Self.expiryMarginMs,
            extras: updatedExtras,
        )
        return credential.renewed(with: kwwk)
    }

    private func refreshXAI(_ credential: KeyboardStoredCredential, refreshToken: String) async throws -> KeyboardStoredCredential {
        var req = URLRequest(url: URL(string: "https://auth.x.ai/oauth2/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = Data(Self.formBody([
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": "b1a00492-073a-47ea-816f-4c329264a828",
        ]).utf8)
        let (data, http) = try await httpExecutor(req)
        guard http.statusCode == 200,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty
        else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let expiresIn = Int64((obj["expires_in"] as? Int) ?? 3600)
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
        let kwwk = KeyboardOAuthCredentials(
            access: access,
            refresh: (obj["refresh_token"] as? String) ?? refreshToken,
            expires: nowMs + expiresIn * 1000 - Self.expiryMarginMs,
            extras: credential.kwwkCredentials?.extras ?? [:],
        )
        return credential.renewed(with: kwwk)
    }

    private func refreshWorkBuddy(_ credential: KeyboardStoredCredential, region: String?, refreshToken: String) async throws -> KeyboardStoredCredential {
        let extras = credential.kwwkCredentials?.extras ?? [:]
        if let refreshEnds = extras["refreshExpiresAt"]?.intValue, refreshEnds > 0,
           Int64(Date.now.timeIntervalSince1970 * 1000) >= Int64(refreshEnds)
        {
            throw KeyboardCredentialError.signInExpired
        }
        let isChina = (credential.kwwkStoreID == "workbuddy") || (region == "china")
        let base = isChina ? "https://copilot.tencent.com" : "https://www.workbuddy.ai"
        var req = URLRequest(url: URL(string: "\(base)/v2/plugin/auth/token/refresh")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("WorkBuddy/5.5.6", forHTTPHeaderField: "User-Agent")
        req.setValue(refreshToken, forHTTPHeaderField: "X-Refresh-Token")
        req.setValue("plugin", forHTTPHeaderField: "X-Auth-Refresh-Source")
        let domain = extras["domain"]?.stringValue ?? URL(string: base)?.host ?? ""
        req.setValue(domain, forHTTPHeaderField: "X-Domain")
        if let enterprise = extras["enterpriseId"]?.stringValue, !enterprise.isEmpty {
            req.setValue(enterprise, forHTTPHeaderField: "X-Enterprise-Id")
            req.setValue(enterprise, forHTTPHeaderField: "X-Tenant-Id")
        }
        req.httpBody = Data("{}".utf8)
        let (data, http) = try await httpExecutor(req)
        guard http.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let payload = (root["data"] as? [String: Any]) ?? root
        guard let access = payload["accessToken"] as? String, !access.isEmpty else {
            throw KeyboardCredentialError.temporarilyUnavailable
        }
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
        let expiresAt: Int64 = if let at = payload["expiresAt"] as? Int64, at > 0 {
            at - Self.expiryMarginMs
        } else if let sec = payload["expiresIn"] as? Int, sec > 0 {
            nowMs + Int64(sec) * 1000 - Self.expiryMarginMs
        } else {
            nowMs + 55 * 60 * 1000
        }
        let rotated = (payload["refreshToken"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? refreshToken
        let kwwk = KeyboardOAuthCredentials(access: access, refresh: rotated, expires: expiresAt, extras: extras)
        return credential.renewed(with: kwwk)
    }

    private func refreshTrae(_ credential: KeyboardStoredCredential, region: String?, refreshToken: String) async throws -> KeyboardStoredCredential {
        let extras = credential.kwwkCredentials?.extras ?? [:]
        let isChina = (credential.kwwkStoreID == "trae") || (region == "china")
        let defaultGate = isChina ? "https://api.trae.cn" : "https://grow-normal.trae.ai"
        let gate = (extras["oauthHost"]?.stringValue?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) ?? defaultGate
        guard let url = URL(string: "\(gate)/cloudide/api/v3/trae/oauth/ExchangeToken") else {
            throw KeyboardCredentialError.signInExpired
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
        let (data, http) = try await httpExecutor(req)
        guard http.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let result = (root["Result"] as? [String: Any]) ?? (root["data"] as? [String: Any]) ?? root
        guard let access = (result["Token"] as? String) ?? (result["access_token"] as? String), !access.isEmpty else {
            throw KeyboardCredentialError.temporarilyUnavailable
        }
        let rotated = ((result["RefreshToken"] as? String) ?? (result["refresh_token"] as? String)).flatMap { $0.isEmpty ? nil : $0 } ?? refreshToken
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
        let kwwk = KeyboardOAuthCredentials(access: access, refresh: rotated, expires: nowMs + 55 * 60 * 1000, extras: extras)
        return credential.renewed(with: kwwk)
    }

    private func refreshRaccoon(_ credential: KeyboardStoredCredential, refreshToken: String) async throws -> KeyboardStoredCredential {
        var req = URLRequest(url: URL(string: "https://xiaohuanxiong.com/api/web/auth/v1/refresh")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["refresh_token": refreshToken])
        let (data, http) = try await httpExecutor(req)
        guard http.statusCode == 200,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            throw Self.classifyRefreshError(status: http.statusCode, data: data)
        }
        let payload = (root["data"] as? [String: Any]) ?? root
        guard let access = (payload["access_token"] as? String) ?? (payload["accessToken"] as? String), !access.isEmpty else {
            let code = (root["code"] as? Int) ?? 0
            if [200001, 200003, 200012].contains(code) {
                throw KeyboardCredentialError.signInExpired
            }
            throw KeyboardCredentialError.temporarilyUnavailable
        }
        let rotated = ((payload["refresh_token"] as? String) ?? (payload["refreshToken"] as? String)).flatMap { $0.isEmpty ? nil : $0 } ?? refreshToken
        var extras = credential.kwwkCredentials?.extras ?? [:]
        if let office = (payload["office_identity"] as? String) ?? (payload["officeIdentity"] as? String), !office.isEmpty {
            extras["officeIdentity"] = .string(office)
        }
        let nowMs = Int64(Date.now.timeIntervalSince1970 * 1000)
        let kwwk = KeyboardOAuthCredentials(access: access, refresh: rotated, expires: nowMs + 55 * 60 * 1000, extras: extras)
        return credential.renewed(with: kwwk)
    }

    // MARK: - Helpers

    private static func classifyRefreshError(status: Int, data: Data) -> KeyboardCredentialError {
        if status == 401 { return .signInExpired }
        if (400 ..< 500).contains(status), status != 429, status != 408 {
            if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                let code = (((root["error"] as? [String: Any])?["code"] ?? root["error"] ?? root["code"]) as? String)?.lowercased() ?? ""
                if ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused", "unauthorized_client"].contains(code) {
                    return .signInExpired
                }
            }
        }
        return .temporarilyUnavailable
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
