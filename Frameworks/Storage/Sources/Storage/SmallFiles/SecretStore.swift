import Foundation
import os
import Security

/// Cloud model credentials stored in iCloud Keychain (`wiki.qaq.flow.model-secret`, account = `<model objectId>`).
/// Never logged or written into data-area `.fdmodel` files (mapping section 3; Ato question 1).
public struct ModelSecret: Codable, Equatable, Sendable {
    public var token: String
    public var headers: [String: String]
    public var endpointUserinfo: String?
    public var endpointQuerySecrets: [String: String]?
    public var modelListEndpointUserinfo: String?
    public var modelListEndpointQuerySecrets: [String: String]?
    public var bodyFieldSecrets: [String: String]?
    /// Lowercased `scheme://host[:port]` recorded when saved/edited in-app or trusted on first use.
    public var boundEndpointOrigin: String?
    /// The same for `model_list_endpoint`, which gets the same credentials. A version of FlowDown that does not know this
    /// field reads the rest and drops it when it writes; it is then trusted once more.
    public var boundModelListOrigin: String?

    public enum CodingKeys: String, CodingKey {
        case token
        case headers
        case endpointUserinfo
        case endpointQuerySecrets
        case modelListEndpointUserinfo
        case modelListEndpointQuerySecrets
        case bodyFieldSecrets
        case boundEndpointOrigin
        case boundModelListOrigin
    }

    public init(
        token: String = "",
        headers: [String: String] = [:],
        endpointUserinfo: String? = nil,
        endpointQuerySecrets: [String: String]? = nil,
        modelListEndpointUserinfo: String? = nil,
        modelListEndpointQuerySecrets: [String: String]? = nil,
        bodyFieldSecrets: [String: String]? = nil,
        boundEndpointOrigin: String? = nil,
        boundModelListOrigin: String? = nil,
    ) {
        self.token = token
        self.headers = headers
        self.endpointUserinfo = endpointUserinfo?.isEmpty == true ? nil : endpointUserinfo
        self.endpointQuerySecrets = endpointQuerySecrets?.isEmpty == true ? nil : endpointQuerySecrets
        self.modelListEndpointUserinfo = modelListEndpointUserinfo?.isEmpty == true ? nil : modelListEndpointUserinfo
        self.modelListEndpointQuerySecrets = modelListEndpointQuerySecrets?.isEmpty == true ? nil : modelListEndpointQuerySecrets
        self.bodyFieldSecrets = bodyFieldSecrets?.isEmpty == true ? nil : bodyFieldSecrets
        self.boundEndpointOrigin = boundEndpointOrigin?.isEmpty == true ? nil : boundEndpointOrigin
        self.boundModelListOrigin = boundModelListOrigin?.isEmpty == true ? nil : boundModelListOrigin
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedToken = try c.decodeIfPresent(String.self, forKey: .token) ?? ""
        let decodedHeaders = try c.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        let decodedEndpointUserinfo = try c.decodeIfPresent(String.self, forKey: .endpointUserinfo)
        let decodedEndpointQuerySecrets = try c.decodeIfPresent([String: String].self, forKey: .endpointQuerySecrets)
        let decodedModelListEndpointUserinfo = try c.decodeIfPresent(String.self, forKey: .modelListEndpointUserinfo)
        let decodedModelListEndpointQuerySecrets = try c.decodeIfPresent([String: String].self, forKey: .modelListEndpointQuerySecrets)
        let decodedBodyFieldSecrets = try c.decodeIfPresent([String: String].self, forKey: .bodyFieldSecrets)
        let decodedBoundEndpointOrigin = try c.decodeIfPresent(String.self, forKey: .boundEndpointOrigin)
        self.init(
            token: decodedToken,
            headers: decodedHeaders,
            endpointUserinfo: decodedEndpointUserinfo,
            endpointQuerySecrets: decodedEndpointQuerySecrets,
            modelListEndpointUserinfo: decodedModelListEndpointUserinfo,
            modelListEndpointQuerySecrets: decodedModelListEndpointQuerySecrets,
            bodyFieldSecrets: decodedBodyFieldSecrets,
            boundEndpointOrigin: decodedBoundEndpointOrigin,
            boundModelListOrigin: try c.decodeIfPresent(String.self, forKey: .boundModelListOrigin),
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(token, forKey: .token)
        try c.encode(headers, forKey: .headers)
        if let endpointUserinfo, !endpointUserinfo.isEmpty {
            try c.encode(endpointUserinfo, forKey: .endpointUserinfo)
        }
        if let endpointQuerySecrets, !endpointQuerySecrets.isEmpty {
            try c.encode(endpointQuerySecrets, forKey: .endpointQuerySecrets)
        }
        if let modelListEndpointUserinfo, !modelListEndpointUserinfo.isEmpty {
            try c.encode(modelListEndpointUserinfo, forKey: .modelListEndpointUserinfo)
        }
        if let modelListEndpointQuerySecrets, !modelListEndpointQuerySecrets.isEmpty {
            try c.encode(modelListEndpointQuerySecrets, forKey: .modelListEndpointQuerySecrets)
        }
        if let bodyFieldSecrets, !bodyFieldSecrets.isEmpty {
            try c.encode(bodyFieldSecrets, forKey: .bodyFieldSecrets)
        }
        if let boundEndpointOrigin, !boundEndpointOrigin.isEmpty {
            try c.encode(boundEndpointOrigin, forKey: .boundEndpointOrigin)
        }
        if let boundModelListOrigin, !boundModelListOrigin.isEmpty {
            try c.encode(boundModelListOrigin, forKey: .boundModelListOrigin)
        }
    }

    /// True when no credential data is stored (neither token, headers, URL secrets, nor body-field secrets).
    public var isEmpty: Bool {
        token.isEmpty
            && headers.isEmpty
            && (endpointUserinfo?.isEmpty ?? true)
            && (endpointQuerySecrets?.isEmpty ?? true)
            && (modelListEndpointUserinfo?.isEmpty ?? true)
            && (modelListEndpointQuerySecrets?.isEmpty ?? true)
            && (bodyFieldSecrets?.isEmpty ?? true)
    }

    /// True when the payload contains at least one real credential (excluding FlowDown's built-in default attribution
    /// headers alone) and therefore requires Keychain presence and endpoint-origin binding.
    public var expectsSecret: Bool {
        CloudModel.expectsSecret(token: token, headers: headers)
            || !(endpointUserinfo?.isEmpty ?? true)
            || !(endpointQuerySecrets?.isEmpty ?? true)
            || !(modelListEndpointUserinfo?.isEmpty ?? true)
            || !(modelListEndpointQuerySecrets?.isEmpty ?? true)
            || !(bodyFieldSecrets?.isEmpty ?? true)
    }
}

/// Alias for `ModelSecret` used by Files-exposure sanitization and endpoint-origin binding APIs.
public typealias CloudModelSecret = ModelSecret

/// MCP server header payload stored in iCloud Keychain (`wiki.qaq.flow.mcp-header`, account = `<server objectId>`).
/// Never logged or written into data-area `.fdmcp` files (mapping section 2.6, 3; Ato question 1).
public struct MCPSecret: Codable, Equatable, Sendable {
    public var header: String

    public init(header: String = "") {
        self.header = header
    }

    public var isEmpty: Bool { header.isEmpty }
}

/// Errors returned by a `KeychainBackend` (never containing secret values).
public enum KeychainError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Synchronizable Keychain is unavailable on this build/host (e.g. Developer ID Mac without sync entitlement).
    case syncEntitlementUnavailable(OSStatus)
    case osStatus(OSStatus)
    case encodingFailed

    public var description: String {
        switch self {
        case let .syncEntitlementUnavailable(status): "synchronizable Keychain unavailable (status \(status))"
        case let .osStatus(status): "Keychain error (status \(status))"
        case .encodingFailed: "Keychain payload encoding failed"
        }
    }
}

/// Low-level Keychain storage protocol behind `SecretStore` so unit tests can inspect exact attributes,
/// inject entitlement failures, simulate delayed iCloud Keychain delivery, and verify service isolation.
public protocol KeychainBackend: AnyObject, Sendable {
    func read(service: String, account: String, synchronizable: Bool) -> Result<Data?, KeychainError>
    func write(_ data: Data, service: String, account: String, synchronizable: Bool, accessible: String) -> Result<Void, KeychainError>
    func delete(service: String, account: String, synchronizable: Bool) -> Result<Void, KeychainError>
    func deleteAll(service: String, synchronizable: Bool) -> Result<Void, KeychainError>
}

/// Live Security.framework Keychain backend using Data Protection Keychain (`kSecUseDataProtectionKeychain = true`),
/// with automatic legacy-keychain fallback for non-synchronizable writes on Developer ID macOS builds when the
/// Data Protection Keychain entitlement is absent.
public final class SystemKeychainBackend: KeychainBackend, @unchecked Sendable {
    static let defaultMaxLegacyDeletes = 10_000

    /// Injectable Security.framework primitives for unit tests; production `init()` uses live `Security.framework`.
    struct Ops: Sendable {
        var copyMatching: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
        var update: @Sendable (CFDictionary, CFDictionary) -> OSStatus
        var add: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
        var delete: @Sendable (CFDictionary) -> OSStatus

        static let live = Ops(
            copyMatching: { SecItemCopyMatching($0, $1) },
            update: { SecItemUpdate($0, $1) },
            add: { SecItemAdd($0, $1) },
            delete: { SecItemDelete($0) },
        )
    }

    private let lock = OSAllocatedUnfairLock()
    private let ops: Ops
    private let maxLegacyDeletes: Int

    public init() {
        ops = .live
        maxLegacyDeletes = Self.defaultMaxLegacyDeletes
    }

    init(ops: Ops, maxLegacyDeletes: Int = defaultMaxLegacyDeletes) {
        self.ops = ops
        self.maxLegacyDeletes = max(1, maxLegacyDeletes)
    }

    static func isSyncEntitlementStatus(_ status: OSStatus) -> Bool {
        status == errSecMissingEntitlement || status == errSecNotAvailable || status == errSecUnimplemented || status == errSecParam
    }

    private static func isLegacyFallbackFailure<T>(_ result: Result<T, KeychainError>) -> Bool {
        guard case let .failure(.osStatus(status)) = result else { return false }
        return isSyncEntitlementStatus(status)
    }

    private func baseQuery(service: String, account: String?, synchronizable: Bool, dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: (synchronizable ? kCFBooleanTrue : kCFBooleanFalse) as Any,
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        if let account {
            query[kSecAttrAccount as String] = account
        }
        return query
    }

    public func read(service: String, account: String, synchronizable: Bool) -> Result<Data?, KeychainError> {
        lock.withLockUnchecked {
            let primary = readOnce(service: service, account: account, synchronizable: synchronizable, dataProtection: true)
            if !synchronizable {
                let primaryMissing: Bool = if case .success(.none) = primary { true } else { false }
                let fallbackNeeded = Self.isLegacyFallbackFailure(primary)
                if primaryMissing || fallbackNeeded {
                    let legacy = readOnce(service: service, account: account, synchronizable: false, dataProtection: false)
                    if case let .success(data?) = legacy { return .success(data) }
                    if fallbackNeeded { return legacy }
                }
            }
            return primary
        }
    }

    private func readOnce(service: String, account: String, synchronizable: Bool, dataProtection: Bool) -> Result<Data?, KeychainError> {
        var query = baseQuery(service: service, account: account, synchronizable: synchronizable, dataProtection: dataProtection)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = ops.copyMatching(query as CFDictionary, &result)
        if status == errSecSuccess {
            return .success(result as? Data)
        }
        if status == errSecItemNotFound {
            return .success(nil)
        }
        if synchronizable, Self.isSyncEntitlementStatus(status) {
            return .failure(.syncEntitlementUnavailable(status))
        }
        return .failure(.osStatus(status))
    }

    public func write(_ data: Data, service: String, account: String, synchronizable: Bool, accessible: String) -> Result<Void, KeychainError> {
        lock.withLockUnchecked {
            let primary = writeOnce(data, service: service, account: account, synchronizable: synchronizable, accessible: accessible, dataProtection: true)
            if !synchronizable, Self.isLegacyFallbackFailure(primary) {
                return writeOnce(data, service: service, account: account, synchronizable: false, accessible: accessible, dataProtection: false)
            }
            return primary
        }
    }

    private func writeOnce(
        _ data: Data,
        service: String,
        account: String,
        synchronizable: Bool,
        accessible: String,
        dataProtection: Bool,
    ) -> Result<Void, KeychainError> {
        let query = baseQuery(service: service, account: account, synchronizable: synchronizable, dataProtection: dataProtection)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessible,
        ]
        var status = ops.update(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = ops.add(query.merging(attributes) { $1 } as CFDictionary, nil)
        }
        if status == errSecSuccess {
            return .success(())
        }
        if synchronizable, Self.isSyncEntitlementStatus(status) {
            return .failure(.syncEntitlementUnavailable(status))
        }
        return .failure(.osStatus(status))
    }

    public func delete(service: String, account: String, synchronizable: Bool) -> Result<Void, KeychainError> {
        lock.withLockUnchecked {
            let primary = deleteOnce(service: service, account: account, synchronizable: synchronizable, dataProtection: true)
            if !synchronizable {
                let legacy = deleteOnce(service: service, account: account, synchronizable: false, dataProtection: false)
                if Self.isLegacyFallbackFailure(primary) { return legacy }
            }
            return primary
        }
    }

    public func deleteAll(service: String, synchronizable: Bool) -> Result<Void, KeychainError> {
        lock.withLockUnchecked {
            let primary = deleteOnce(service: service, account: nil, synchronizable: synchronizable, dataProtection: true)
            if !synchronizable {
                let legacy = deleteOnce(service: service, account: nil, synchronizable: false, dataProtection: false)
                if Self.isLegacyFallbackFailure(primary) { return legacy }
            }
            return primary
        }
    }

    private func deleteOnce(service: String, account: String?, synchronizable: Bool, dataProtection: Bool) -> Result<Void, KeychainError> {
        let query = baseQuery(service: service, account: account, synchronizable: synchronizable, dataProtection: dataProtection)
        if account == nil, !dataProtection {
            // On legacy macOS file-based Keychain, `SecItemDelete` without `kSecAttrAccount` deletes at most one
            // matching item per call and returns `errSecSuccess`, leaving items 2..N behind. Loop until
            // `errSecItemNotFound` without setting `kSecMatchLimit` (which is rejected on Data Protection queries).
            for _ in 0 ..< maxLegacyDeletes {
                let status = ops.delete(query as CFDictionary)
                if status == errSecItemNotFound {
                    return .success(())
                }
                if status == errSecSuccess {
                    continue
                }
                if synchronizable, Self.isSyncEntitlementStatus(status) {
                    return .failure(.syncEntitlementUnavailable(status))
                }
                return .failure(.osStatus(status))
            }
            Logger.database.errorFile("[Keychain] legacy deleteAll for \(service) exceeded \(maxLegacyDeletes) iterations")
            return .failure(.osStatus(errSecInternalComponent))
        }
        let status = ops.delete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return .success(())
        }
        if synchronizable, Self.isSyncEntitlementStatus(status) {
            return .failure(.syncEntitlementUnavailable(status))
        }
        return .failure(.osStatus(status))
    }
}

/// FlowDown 6.0 iCloud Keychain secrets store (step 3, commit 5; mapping section 3; Ato question 1 items 1-5):
///
/// - Cloud models: service `wiki.qaq.flow.model-secret`, account = `<model objectId>`, payload JSON `{token, headers}`.
/// - MCP servers: service `wiki.qaq.flow.mcp-header`, account = `<server objectId>`, payload JSON `{header}`.
/// - Attributes: `kSecAttrSynchronizable = true` and `kSecAttrAccessible = kSecAttrAccessibleAfterFirstUnlock` (so
///   locked-device Shortcuts and background tasks can read them).
/// - Developer ID Mac fallback: if a synchronizable write fails with an entitlement/sync error, falls back cleanly to
///   local non-synchronizable Keychain (`kSecAttrSynchronizable = false`) and logs once; reads try synchronizable first,
///   then local fallback.
/// - NEVER caches "missing secret": every read queries Keychain live so delayed iCloud Keychain arrival takes effect
///   immediately without user action.
/// - NEVER logs or prints API keys, headers, or secret payloads.
public final class SecretStore: @unchecked Sendable {
    public static let modelSecretService = "wiki.qaq.flow.model-secret"
    public static let mcpHeaderService = "wiki.qaq.flow.mcp-header"
    public static let defaultAccessible: String = kSecAttrAccessibleAfterFirstUnlock as String

    public static let shared = SecretStore(backend: SystemKeychainBackend())

    public let backend: any KeychainBackend
    private let didLogSyncFallback = OSAllocatedUnfairLock(initialState: false)

    public init(backend: any KeychainBackend = SystemKeychainBackend()) {
        self.backend = backend
    }

    // MARK: Cloud Models

    /// Reads `{token, headers}` for `modelId` live from Keychain (synchronizable first, then local fallback).
    /// Never caches a nil result.
    public func readModelSecret(for modelId: String) -> ModelSecret? {
        guard !modelId.isEmpty else { return nil }
        guard let data = readRaw(service: Self.modelSecretService, account: modelId) else { return nil }
        guard let decoded = try? JSONDecoder().decode(ModelSecret.self, from: data), !decoded.isEmpty else {
            return nil
        }
        return decoded
    }

    /// Writes `{token, headers}` for `modelId` to iCloud Keychain (with local fallback on entitlement error), or
    /// deletes the item when `secret` is nil or empty.
    public func writeModelSecret(_ secret: ModelSecret?, for modelId: String) throws {
        guard !modelId.isEmpty else { return }
        guard let secret, !secret.isEmpty else {
            try deleteModelSecret(for: modelId)
            return
        }
        let data = try encodeJSON(secret)
        try writeRaw(data, service: Self.modelSecretService, account: modelId)
    }

    /// Deletes both synchronizable and local fallback Keychain entries for `modelId`.
    public func deleteModelSecret(for modelId: String) throws {
        guard !modelId.isEmpty else { return }
        try deleteRaw(service: Self.modelSecretService, account: modelId)
    }

    /// Deletes only the entry of this device for `modelId`; the one in iCloud Keychain stays for the other devices.
    public func deleteLocalFallbackModelSecret(for modelId: String) throws {
        guard !modelId.isEmpty else { return }
        try backend.delete(service: Self.modelSecretService, account: modelId, synchronizable: false).get()
    }

    // MARK: MCP Servers

    /// Reads the MCP header string for `serverId` live from Keychain (synchronizable first, then local fallback).
    /// Never caches a nil result.
    public func readMCPHeader(for serverId: String) -> String? {
        guard !serverId.isEmpty else { return nil }
        guard let data = readRaw(service: Self.mcpHeaderService, account: serverId), !data.isEmpty else { return nil }
        if let decoded = try? JSONDecoder().decode(MCPSecret.self, from: data) {
            return decoded.header.isEmpty ? nil : decoded.header
        }
        if let raw = String(data: data, encoding: .utf8), !raw.isEmpty {
            return raw
        }
        return nil
    }

    /// Writes the MCP header string for `serverId` to iCloud Keychain (with local fallback on entitlement error), or
    /// deletes the item when `header` is nil or empty.
    public func writeMCPHeader(_ header: String?, for serverId: String) throws {
        guard !serverId.isEmpty else { return }
        guard let header, !header.isEmpty else {
            try deleteMCPHeader(for: serverId)
            return
        }
        let data = try encodeJSON(MCPSecret(header: header))
        try writeRaw(data, service: Self.mcpHeaderService, account: serverId)
    }

    /// Deletes both synchronizable and local fallback Keychain entries for `serverId`.
    public func deleteMCPHeader(for serverId: String) throws {
        guard !serverId.isEmpty else { return }
        try deleteRaw(service: Self.mcpHeaderService, account: serverId)
    }

    /// Deletes only the entry of this device for `serverId`; the one in iCloud Keychain stays for the other devices.
    public func deleteLocalFallbackMCPHeader(for serverId: String) throws {
        guard !serverId.isEmpty else { return }
        try backend.delete(service: Self.mcpHeaderService, account: serverId, synchronizable: false).get()
    }

    // MARK: Clear All FlowDown Secrets (Ato question 1 item 4)

    /// Deletes ALL FlowDown secret Keychain items across both `wiki.qaq.flow.model-secret` and
    /// `wiki.qaq.flow.mcp-header` (both synchronizable and local fallback) while leaving unrelated services (such as
    /// local `MCPOAuthStore`) untouched. Wired into "Delete iCloud Data" and "Erase All Data" in commit 6.
    public func clearAllFlowDownSecrets() throws {
        var firstError: KeychainError?
        for service in [Self.modelSecretService, Self.mcpHeaderService] {
            if case let .failure(error) = backend.deleteAll(service: service, synchronizable: true) {
                if case .syncEntitlementUnavailable = error {
                    // Expected on hosts without sync entitlement; continue clearing local fallback.
                } else if firstError == nil {
                    firstError = error
                }
            }
            if case let .failure(error) = backend.deleteAll(service: service, synchronizable: false), firstError == nil {
                firstError = error
            }
        }
        if let firstError {
            Logger.database.errorFile("[Keychain] failed to clear FlowDown secrets: \(firstError.logCode)")
            throw firstError
        }
    }

    /// Deletes ONLY local non-synchronizable FlowDown Keychain items (`kSecAttrSynchronizable = false`) across both
    /// `wiki.qaq.flow.model-secret` and `wiki.qaq.flow.mcp-header`, keeping synchronizable iCloud Keychain items
    /// intact for other devices and leaving unrelated services (such as local `MCPOAuthStore`) untouched.
    /// Used by local-only `DataMaintenance.reset()`.
    public func clearLocalFallbackSecrets() throws {
        var firstError: KeychainError?
        for service in [Self.modelSecretService, Self.mcpHeaderService] {
            if case let .failure(error) = backend.deleteAll(service: service, synchronizable: false), firstError == nil {
                firstError = error
            }
        }
        if let firstError {
            Logger.database.errorFile("[Keychain] failed to clear local fallback FlowDown secrets: \(firstError.logCode)")
            throw firstError
        }
    }

    // MARK: Internal Helpers

    private func encodeJSON(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do { return try encoder.encode(value) } catch { throw KeychainError.encodingFailed }
    }

    private func readRaw(service: String, account: String) -> Data? {
        switch backend.read(service: service, account: account, synchronizable: true) {
        case let .success(data?):
            return data
        case .success(.none):
            break
        case let .failure(.syncEntitlementUnavailable(status)):
            logSyncFallbackOnce(status: status)
        case let .failure(error):
            Logger.database.errorFile("[Keychain] synchronizable read failed for \(service): \(error.logCode)")
        }
        switch backend.read(service: service, account: account, synchronizable: false) {
        case let .success(data):
            return data
        case let .failure(error):
            Logger.database.errorFile("[Keychain] local read failed for \(service): \(error.logCode)")
            return nil
        }
    }

    private func writeRaw(_ data: Data, service: String, account: String) throws {
        switch backend.write(data, service: service, account: account, synchronizable: true, accessible: Self.defaultAccessible) {
        case .success:
            // Remove any older local fallback entry so reads always see the synchronizable item.
            _ = backend.delete(service: service, account: account, synchronizable: false)
        case let .failure(.syncEntitlementUnavailable(status)):
            logSyncFallbackOnce(status: status)
            switch backend.write(data, service: service, account: account, synchronizable: false, accessible: Self.defaultAccessible) {
            case .success:
                return
            case let .failure(localError):
                Logger.database.errorFile("[Keychain] local fallback write failed for \(service): \(localError.logCode)")
                throw localError
            }
        case let .failure(error):
            Logger.database.errorFile("[Keychain] synchronizable write failed for \(service): \(error.logCode)")
            throw error
        }
    }

    private func deleteRaw(service: String, account: String) throws {
        var firstError: KeychainError?
        if case let .failure(error) = backend.delete(service: service, account: account, synchronizable: true) {
            if case let .syncEntitlementUnavailable(status) = error {
                logSyncFallbackOnce(status: status)
            } else {
                firstError = error
            }
        }
        if case let .failure(error) = backend.delete(service: service, account: account, synchronizable: false), firstError == nil {
            firstError = error
        }
        if let firstError {
            Logger.database.errorFile("[Keychain] delete failed for \(service): \(firstError.logCode)")
            throw firstError
        }
    }

    private func logSyncFallbackOnce(status: OSStatus) {
        let shouldLog = didLogSyncFallback.withLock { logged -> Bool in
            guard !logged else { return false }
            logged = true
            return true
        }
        if shouldLog {
            Logger.database.infoFile("[Keychain] iCloud Keychain sync unavailable (status \(status)); using local Keychain fallback")
        }
    }
}

// MARK: - Local Per-Device Keychain Failure Tracking (Never Synced)

/// One per-device Keychain write failure record (never contains secrets; stored only in `Local/secret-failures.json`,
/// never inside the data area; read by commit 5 UI and commit 7 migration).
public struct LocalSecretFailure: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case model
        case mcp
    }

    public var kind: Kind
    /// Lowercased object id.
    public var id: String
    public var failedAtMs: Int64

    public init(kind: Kind, id: String, failedAtMs: Int64 = ConversationTimestamp.milliseconds(of: Date())) {
        self.kind = kind
        self.id = id.lowercased()
        self.failedAtMs = failedAtMs
    }
}

/// Manages `Application Support/FlowDown/Local/secret-failures.json` (never inside the data area) for tracking
/// per-device Keychain write failures (Ato question 1 item 3; ready for commit 7 migration).
public enum LocalSecretFailures {
    public static let fileName = "secret-failures.json"
    private static let lock = NSLock()

    /// `<local state>/secret-failures.json` for `area`, resolved via `DataAreaRegistry`.
    public static func fileURL(for area: any DataArea) -> URL {
        let folder = DataAreaRegistry.localFolder(for: area)
            ?? FDConvStore.localStateFolder(forRoot: area.conversationsURL)
        return folder.appendingPathComponent(fileName, isDirectory: false)
    }

    public static func all(in file: URL) -> [LocalSecretFailure] {
        lock.withLock {
            do { return try read(file) } catch {
                Logger.database.errorFile("[Keychain] cannot read local secret failures: \(error.logCode)")
                return []
            }
        }
    }

    public static func hasFailure(kind: LocalSecretFailure.Kind, id: String, in file: URL) -> Bool {
        let key = id.lowercased()
        return all(in: file).contains { $0.kind == kind && $0.id == key }
    }

    public static func recordFailure(
        kind: LocalSecretFailure.Kind,
        id: String,
        in file: URL,
        now: Date = Date(),
    ) throws {
        let key = id.lowercased()
        guard !key.isEmpty else { return }
        try lock.withLock {
            var list = try read(file)
            let entry = LocalSecretFailure(kind: kind, id: key, failedAtMs: ConversationTimestamp.milliseconds(of: now))
            if let idx = list.firstIndex(where: { $0.kind == kind && $0.id == key }) {
                list[idx] = entry
            } else {
                list.append(entry)
            }
            try write(list, to: file)
        }
    }

    public static func clearFailure(kind: LocalSecretFailure.Kind, id: String, in file: URL) throws {
        let key = id.lowercased()
        try lock.withLock {
            let list = try read(file)
            let kept = list.filter { !($0.kind == kind && $0.id == key) }
            guard kept.count != list.count else { return }
            try write(kept, to: file)
        }
    }

    private static func read(_ file: URL) throws -> [LocalSecretFailure] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file)
        do { return try JSONDecoder().decode([LocalSecretFailure].self, from: data) } catch {
            let aside = LocalStateFiles.asideURL(for: file)
            try manager.moveItem(at: file, to: aside)
            Logger.database.errorFile("[Keychain] local secret failures cannot be decoded (\(error.logCode)), moved aside as \(aside.lastPathComponent)")
            return []
        }
    }

    private static func write(_ list: [LocalSecretFailure], to file: URL) throws {
        let manager = FileManager.default
        guard !list.isEmpty else {
            if manager.fileExists(atPath: file.path) { try manager.removeItem(at: file) }
            return
        }
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LocalStateFiles.encoded(list).write(to: file, options: .atomic)
    }
}

// MARK: - Secrets Shared With Other Devices (Never Synced)

/// Remembers in `Local/shared-secrets.json` which models and tool servers were in iCloud when sync was turned off here.
/// iCloud Keychain has one entry for all devices, so deleting one of them in `LocalData/` must leave that entry alone
/// until its deletion marker is in iCloud. Only ids are stored, never a secret.
public enum SharedSecretRecord {
    public static let fileName = "shared-secrets.json"
    private static let lock = NSLock()

    private struct Entry: Codable, Hashable {
        var kind: LocalSecretFailure.Kind
        /// As in the file name: Keychain accounts are case-sensitive.
        var id: String
    }

    /// Adds every model and tool server of `icloud` that is not deleted, also those that are not downloaded.
    public static func addItems(of icloud: any DataArea, to localFolder: URL) throws {
        var entries: [Entry] = []
        for (kind, smallFileKind) in kinds {
            let deleted = deletedIds(of: smallFileKind, in: icloud)
            for item in DataAreaItems.list(in: smallFileKind.folderURL(in: icloud)) where !item.isDirectory {
                guard let id = smallFileKind.parseFileName(item.name), !deleted.contains(id.lowercased()) else { continue }
                entries.append(Entry(kind: kind, id: id))
            }
        }
        guard !entries.isEmpty else { return }
        try lock.withLock {
            let file = fileURL(in: localFolder)
            var known: [Entry] = []
            do { known = try read(file) } catch is DecodingError {
                try FileManager.default.moveItem(at: file, to: LocalStateFiles.asideURL(for: file))
            }
            try write(Array(Set(known + entries)), to: file)
        }
    }

    /// Whether the secret of `id` may be in use on other devices while `area` is not in iCloud. A record that cannot be
    /// read counts as yes: a secret that stays is harmless, one that is gone is gone everywhere.
    static func isShared(kind: LocalSecretFailure.Kind, id: String, in area: any DataArea) -> Bool {
        guard area.kind == .local else { return false }
        let localFolder = DataAreaRegistry.localFolder(for: area) ?? FDConvStore.localStateFolder(forRoot: area.conversationsURL)
        let key = id.lowercased()
        return lock.withLock {
            do {
                return try read(fileURL(in: localFolder)).contains { $0.kind == kind && $0.id.lowercased() == key }
            } catch {
                Logger.database.errorFile("[Keychain] cannot read which secrets are shared: \(error.logCode)")
                return true
            }
        }
    }

    /// Deletes the secrets of recorded items whose deletion marker is in `icloud` now.
    public static func deleteSecretsOfDeletedItems(in icloud: any DataArea, localFolder: URL, secretStore: SecretStore) {
        guard icloud.kind == .iCloud, !icloud.access.isReadOnly else { return }
        lock.withLock {
            do {
                let file = fileURL(in: localFolder)
                let entries = try read(file)
                guard !entries.isEmpty else { return }
                let deletedModels = deletedIds(of: .model, in: icloud)
                let deletedServers = deletedIds(of: .mcp, in: icloud)
                let kept = entries.filter { entry in
                    let key = entry.id.lowercased()
                    do {
                        switch entry.kind {
                        case .model:
                            guard deletedModels.contains(key) else { return true }
                            try secretStore.deleteModelSecret(for: entry.id)
                        case .mcp:
                            guard deletedServers.contains(key) else { return true }
                            try secretStore.deleteMCPHeader(for: entry.id)
                        }
                        return false
                    } catch {
                        return true
                    }
                }
                if kept.count != entries.count { try write(kept, to: file) }
            } catch {
                Logger.database.errorFile("[Keychain] cannot clean up shared secrets: \(error.logCode)")
            }
        }
    }

    private static let kinds: [(LocalSecretFailure.Kind, SmallFileKind)] = [(.model, .model), (.mcp, .mcp)]

    private static func fileURL(in localFolder: URL) -> URL {
        localFolder.appendingPathComponent(fileName, isDirectory: false)
    }

    private static func deletedIds(of kind: SmallFileKind, in area: any DataArea) -> Set<String> {
        var ids: Set<String> = []
        for item in DataAreaItems.list(in: area.deletedURL) where !item.isDirectory {
            guard let parsed = SmallFileKind.parseMarkerName(item.name), parsed.kind == kind else { continue }
            ids.insert(parsed.id.lowercased())
        }
        return ids
    }

    private static func read(_ file: URL) throws -> [Entry] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([Entry].self, from: Data(contentsOf: file))
    }

    private static func write(_ entries: [Entry], to file: URL) throws {
        guard !entries.isEmpty else {
            try FileManager.default.removeItem(at: file)
            return
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sorted = entries.sorted { ($0.kind.rawValue, $0.id) < ($1.kind.rawValue, $1.id) }
        try LocalStateFiles.encoded(sorted).write(to: file, options: .atomic)
    }
}
