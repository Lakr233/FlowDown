import Foundation
import os
import Security
import Storage

enum MCPOAuthState: Equatable {
    case none, signInRequired, clientIDRequired, signedIn, unsupported(String)
    var needsSignIn: Bool { self == .signInRequired || self == .clientIDRequired }
}

enum MCPOAuthError: Swift.Error, LocalizedError, Equatable {
    case insecureEndpoint, discoveryFailed(String), pkceUnsupported, clientIDRequired, registrationFailed(String)
    case authorizationDenied(String), cancelled, tokenRequestFailed(String), signInInProgress, manualAuthorizationHeader, keychainUnavailable

    var errorDescription: String? {
        switch self {
        case .insecureEndpoint: String(localized: "Signing in needs a server address that starts with https://.")
        case let .discoveryFailed(reason): String(localized: "This server doesn't support sign-in. Details: \(reason)")
        case .pkceUnsupported: String(localized: "This server doesn't support the secure sign-in method FlowDown requires (PKCE S256), so FlowDown can't sign in.")
        case .clientIDRequired: String(localized: "This server can't set up sign-in for FlowDown on its own. Enter a Client ID, then sign in.")
        case let .registrationFailed(reason): String(localized: "FlowDown couldn't register with this server. Details: \(reason)")
        case let .authorizationDenied(reason): String(localized: "Sign-in was denied. Details: \(reason)")
        case .cancelled: String(localized: "Sign-in was canceled.")
        case let .tokenRequestFailed(reason): String(localized: "FlowDown couldn't finish signing in. Details: \(reason)")
        case .signInInProgress: String(localized: "Sign-in for this server is already in progress.")
        case .manualAuthorizationHeader: String(localized: "This server uses the Authorization field above. To sign in instead, clear that field.")
        case .keychainUnavailable: String(localized: "FlowDown couldn't save your sign-in to this device's Keychain, so you'd have to sign in again on every connection. Try again later.")
        }
    }
}

struct MCPOAuthClientRecord: Codable, Equatable {
    enum Source: String, Codable { case manual, dynamic }
    var clientID: String
    var clientSecret: String?
    var tokenEndpointAuthMethod: String
    var source: Source
    var issuer: String?
    var endpoint: String

    func matches(endpoint: URL, issuer: URL?) -> Bool {
        guard self.endpoint == endpoint.absoluteString else { return false }
        return source != .dynamic || (issuer != nil && self.issuer == issuer?.absoluteString)
    }
}

struct MCPOAuthTokenRecord: Codable, Equatable {
    var endpoint: String
    var resource: String
    var issuer: String?
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    var scopes: [String]
    var clientID: String?
    var tokenEndpoint: String?

    func matches(endpoint: URL) -> Bool { self.endpoint == endpoint.absoluteString }
    func isExpired(now: Date = .now, skew: TimeInterval = 30) -> Bool {
        // `!(a < b)`, not `>=`: see Date+BackDeployedComparison.swift.
        expiresAt.map { !(now.addingTimeInterval(skew) < $0) } ?? false
    }
}

protocol MCPOAuthStoring: AnyObject, Sendable {
    func tokens(for serverID: ModelContextServer.ID) -> MCPOAuthTokenRecord?
    @discardableResult func setTokens(_ record: MCPOAuthTokenRecord?, for serverID: ModelContextServer.ID) -> Bool
    func client(for serverID: ModelContextServer.ID) -> MCPOAuthClientRecord?
    func setClient(_ record: MCPOAuthClientRecord?, for serverID: ModelContextServer.ID)
    func storedServerIDs() -> Set<ModelContextServer.ID>
}

extension MCPOAuthStoring {
    func removeAll(for serverID: ModelContextServer.ID) {
        setTokens(nil, for: serverID)
        setClient(nil, for: serverID)
    }
}

/// Device-only Keychain items (non-synchronizable, AfterFirstUnlockThisDeviceOnly).
final class MCPOAuthKeychainStore: MCPOAuthStoring, @unchecked Sendable {
    static let shared = MCPOAuthKeychainStore(service: "wiki.qaq.flow.mcp-oauth")
    let service: String
    private let lock = OSAllocatedUnfairLock()
    init(service: String) { self.service = service }

    private func baseQuery(account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any, kSecUseDataProtectionKeychain as String: true,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    func tokens(for serverID: ModelContextServer.ID) -> MCPOAuthTokenRecord? { read("\(serverID)/tokens") }
    @discardableResult func setTokens(_ record: MCPOAuthTokenRecord?, for serverID: ModelContextServer.ID) -> Bool { write(record, account: "\(serverID)/tokens") }
    func client(for serverID: ModelContextServer.ID) -> MCPOAuthClientRecord? { read("\(serverID)/client") }
    func setClient(_ record: MCPOAuthClientRecord?, for serverID: ModelContextServer.ID) { write(record, account: "\(serverID)/client") }

    func storedServerIDs() -> Set<ModelContextServer.ID> {
        let (status, result) = copyMatching(account: nil, limit: kSecMatchLimitAll, returnKey: kSecReturnAttributes)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { return [] }
        return Set(items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String, let slash = account.lastIndex(of: "/") else { return nil }
            return String(account[..<slash])
        })
    }

    func attributes(forTokensOf serverID: ModelContextServer.ID) -> [String: Any]? {
        let (status, result) = copyMatching(account: "\(serverID)/tokens", limit: kSecMatchLimitOne, returnKey: kSecReturnAttributes)
        return status == errSecSuccess ? result as? [String: Any] : nil
    }

    private func copyMatching(account: String?, limit: CFString, returnKey: CFString) -> (OSStatus, CFTypeRef?) {
        var query = baseQuery(account: account)
        query[kSecMatchLimit as String] = limit
        query[returnKey as String] = true
        var result: CFTypeRef?
        return (lock.withLockUnchecked { SecItemCopyMatching(query as CFDictionary, &result) }, result)
    }

    private func read<T: Decodable>(_ account: String) -> T? {
        let (status, result) = copyMatching(account: account, limit: kSecMatchLimitOne, returnKey: kSecReturnData)
        guard status == errSecSuccess, let data = result as? Data else {
            if status != errSecItemNotFound { Logger.network.errorFile("mcp oauth keychain read failed: \(status)") }
            return nil
        }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    @discardableResult
    private func write(_ value: (some Encodable)?, account: String) -> Bool {
        lock.withLock {
            let query = baseQuery(account: account)
            guard let value, let data = try? JSONEncoder().encode(value) else {
                let status = SecItemDelete(query as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else {
                    Logger.network.errorFile("mcp oauth keychain delete failed: \(status)")
                    return false
                }
                return true
            }
            let attributes: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
            var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound { status = SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil) }
            guard status == errSecSuccess else {
                Logger.network.errorFile("mcp oauth keychain write failed: \(status)")
                return false
            }
            return true
        }
    }
}

final class MCPOAuthMemoryStore: MCPOAuthStoring, @unchecked Sendable {
    let failsTokenWrites: Bool
    private let state = OSAllocatedUnfairLock(
        initialState: (tokens: [ModelContextServer.ID: MCPOAuthTokenRecord](), clients: [ModelContextServer.ID: MCPOAuthClientRecord]()),
    )

    init(failsTokenWrites: Bool = false) { self.failsTokenWrites = failsTokenWrites }
    func tokens(for serverID: ModelContextServer.ID) -> MCPOAuthTokenRecord? { state.withLock { $0.tokens[serverID] } }
    func client(for serverID: ModelContextServer.ID) -> MCPOAuthClientRecord? { state.withLock { $0.clients[serverID] } }
    func setClient(_ record: MCPOAuthClientRecord?, for serverID: ModelContextServer.ID) { state.withLock { $0.clients[serverID] = record } }
    func storedServerIDs() -> Set<ModelContextServer.ID> { state.withLock { Set($0.tokens.keys).union($0.clients.keys) } }

    @discardableResult
    func setTokens(_ record: MCPOAuthTokenRecord?, for serverID: ModelContextServer.ID) -> Bool {
        if failsTokenWrites, record != nil { return false }
        state.withLock { $0.tokens[serverID] = record }
        return true
    }
}
