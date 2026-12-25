import CryptoKit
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
    /// Set for a secret that only this device keeps: when the version of the model it belongs to was saved. Never in iCloud
    /// Keychain. Other versions of FlowDown do not know it.
    public var keptForMs: Int64?
    /// Set beside `keptForMs`: `digest` of the secret for all devices that was there then. Another one there was entered since.
    public var keptBeside: String?
    /// Set beside `keptForMs` for what was changed around the key while that was not here: everything else is in the entry for all
    /// devices, and is taken from there once it is here. A key kept beside it is used until then.
    public var waitsForKey: Bool?
    /// Set beside `keptForMs` when the person took away the key that only this device had: it goes on without one, and leaves the one
    /// for all devices alone, until one is entered here or on another device.
    public var isKeyLeftBlank: Bool?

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
        case keptForMs
        case keptBeside
        case waitsForKey
        case isKeyLeftBlank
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
        keptForMs: Int64? = nil,
        keptBeside: String? = nil,
        waitsForKey: Bool? = nil,
        isKeyLeftBlank: Bool? = nil,
    ) {
        self.keptForMs = keptForMs
        self.keptBeside = keptBeside
        self.waitsForKey = waitsForKey
        self.isKeyLeftBlank = isKeyLeftBlank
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
            keptForMs: try c.decodeIfPresent(Int64.self, forKey: .keptForMs),
            keptBeside: try c.decodeIfPresent(String.self, forKey: .keptBeside),
            waitsForKey: try c.decodeIfPresent(Bool.self, forKey: .waitsForKey),
            isKeyLeftBlank: try c.decodeIfPresent(Bool.self, forKey: .isKeyLeftBlank),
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
        try c.encodeIfPresent(keptForMs, forKey: .keptForMs)
        try c.encodeIfPresent(keptBeside, forKey: .keptBeside)
        try c.encodeIfPresent(waitsForKey, forKey: .waitsForKey)
        try c.encodeIfPresent(isKeyLeftBlank, forKey: .isKeyLeftBlank)
    }

    /// True when no credential data is stored (neither token, headers, URL secrets, nor body-field secrets), and nothing says
    /// that there is none on purpose.
    public var isEmpty: Bool {
        isKeyLeftBlank != true
            && token.isEmpty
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

    /// The secrets that are not in a field of their own.
    private var valuesInAddressesAndBody: Set<String> {
        var values = Set([endpointUserinfo, modelListEndpointUserinfo].compactMap(\.self))
        for more in [endpointQuerySecrets, modelListEndpointQuerySecrets, bodyFieldSecrets] { values.formUnion((more ?? [:]).values) }
        return values
    }

    func hasSameKeys(as other: ModelSecret) -> Bool {
        token == other.token && headers == other.headers && valuesInAddressesAndBody == other.valuesInAddressesAndBody
    }

    /// Of the key: the token, or everything where there is none. Only for the Keychain, never for a file or a log.
    var digest: String {
        guard token.isEmpty else { return SecretStore.digest(of: [token]) }
        var secrets = [token]
        for name in headers.keys.sorted() { secrets += [name, headers[name] ?? ""] }
        return SecretStore.digest(of: secrets + [""] + valuesInAddressesAndBody.sorted())
    }

    /// Takes over what `own` has in the addresses and the body.
    fileprivate mutating func addAddressAndBodySecrets(of own: ModelSecret) {
        func value(_ mine: String?, _ here: String?) -> String? { mine?.isEmpty == false ? mine : here }
        func values(_ mine: [String: String]?, _ here: [String: String]?) -> [String: String]? {
            guard let mine, !mine.isEmpty else { return here }
            return (here ?? [:]).merging(mine) { $1.isEmpty ? $0 : $1 }
        }
        endpointUserinfo = value(own.endpointUserinfo, endpointUserinfo)
        endpointQuerySecrets = values(own.endpointQuerySecrets, endpointQuerySecrets)
        modelListEndpointUserinfo = value(own.modelListEndpointUserinfo, modelListEndpointUserinfo)
        modelListEndpointQuerySecrets = values(own.modelListEndpointQuerySecrets, modelListEndpointQuerySecrets)
        bodyFieldSecrets = values(own.bodyFieldSecrets, bodyFieldSecrets)
    }

    /// Nothing in it that `other` does not have.
    private func isPart(of other: ModelSecret) -> Bool {
        headers.allSatisfy { other.headers[$0.key] == $0.value } && valuesInAddressesAndBody.isSubset(of: other.valuesInAddressesAndBody)
    }

    /// This device's own secret once the app saved the model again, with `saved` in it. Nil when the person entered another key: the
    /// entry for all devices has one that was never seen here, and nothing less may take its place.
    /// It stays bound to its servers: on another one the person is asked.
    public func goingOn(with saved: ModelSecret, from oldMs: Int64, to newMs: Int64) -> ModelSecret? {
        guard let keptForMs else { return nil }
        let isSame = hasSameKeys(as: saved)
        // Without a token the key is in a header, an address or the body.
        let isStillThere = !token.isEmpty || (isKeyLeftBlank != true && expectsSecret && isPart(of: saved))
        let isSameKey = isSame || (token == saved.token && isStillThere)
        // The key was taken away here, or was already.
        let isLeftBlank = saved.token.isEmpty && (isKeyLeftBlank == true || !token.isEmpty || (!isSame && saved.isPart(of: self)))
        guard isSameKey || isLeftBlank else { return nil }
        var next = saved
        if isSameKey { (next.boundEndpointOrigin, next.boundModelListOrigin) = (boundEndpointOrigin, boundModelListOrigin) }
        // One that only stands in for the key of a newer version goes on doing that.
        next.keptForMs = oldMs <= keptForMs || !isSame ? newMs : keptForMs
        next.keptBeside = keptBeside
        // A key without a token is among what would go on with another one: it must not take the place of that.
        next.waitsForKey = isSame || (isSameKey && token.isEmpty) ? waitsForKey : isSameKey ? true : nil
        next.isKeyLeftBlank = isLeftBlank ? true : nil
        return next
    }
}

/// Alias for `ModelSecret` used by Files-exposure sanitization and endpoint-origin binding APIs.
public typealias CloudModelSecret = ModelSecret

/// MCP server header payload stored in iCloud Keychain (`wiki.qaq.flow.mcp-header`, account = `<server objectId>`).
/// Never logged or written into data-area `.fdmcp` files (mapping section 2.6, 3; Ato question 1).
public struct MCPSecret: Codable, Equatable, Sendable {
    public var header: String
    /// The server the header is for, and when the version it belongs to was saved: only for a header that only this device
    /// keeps, as `ModelSecret.keptForMs` and `keptBeside`.
    public var boundEndpointOrigin: String?
    public var keptForMs: Int64?
    public var keptBeside: String?

    public init(header: String = "", boundEndpointOrigin: String? = nil, keptForMs: Int64? = nil, keptBeside: String? = nil) {
        self.header = header
        self.boundEndpointOrigin = boundEndpointOrigin
        self.keptForMs = keptForMs
        self.keptBeside = keptBeside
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
    /// The items of which this device keeps nothing of its own: only `writeOnThisDevice` changes that, so they are not looked
    /// for at every read. `ownLock` is held from the read or write until this says the same.
    private var withoutOwn: Set<String> = []
    private let ownLock = NSLock()

    public init(backend: any KeychainBackend = SystemKeychainBackend()) {
        self.backend = backend
    }

    // MARK: Cloud Models

    /// Reads `{token, headers}` for `modelId` live from Keychain (synchronizable first, then local fallback).
    /// Never caches a nil result. Without what only this device keeps: `readModelSecret(for file:)` is what to use.
    public func readModelSecret(for modelId: String) -> ModelSecret? {
        guard !modelId.isEmpty else { return nil }
        guard let data = readRaw(service: Self.modelSecretService, account: modelId) else { return nil }
        guard let decoded = try? JSONDecoder().decode(ModelSecret.self, from: data), !decoded.isEmpty, decoded.keptForMs == nil else {
            return nil
        }
        return decoded
    }

    /// The secret that goes with `file`: the one only this device keeps, if it is in use, else the one for all devices.
    /// Either may be for another server (`CloudModelSecretSanitizer.originMismatch`): the person is asked before it is sent.
    public func readModelSecret(for file: CloudModelFile) -> ModelSecret? {
        ownModelSecret(inUseFor: file) ?? readModelSecret(for: file.objectId)
    }

    /// What only this device keeps (`keptForMs`).
    public func ownModelSecret(for modelId: String) -> ModelSecret? {
        guard let own: ModelSecret = readOnThisDevice(service: Self.modelSecretService, account: modelId), !own.isEmpty else { return nil }
        return own
    }

    /// It is used for the version it belongs to, beside the key that iCloud Keychain had then, unless only that one is for the
    /// server in `file`; and for a newer version until the key of that is here.
    public func ownModelSecret(inUseFor file: CloudModelFile) -> ModelSecret? {
        guard file.hasSecret != false, let own = ownModelSecret(for: file.objectId), let keptForMs = own.keptForMs else { return nil }
        guard let stored = readModelSecret(for: file.objectId) else { return own }
        guard own.isKeyLeftBlank == true else { return inUse(own, keptForMs, for: file, beside: stored) }
        // Until another key is entered elsewhere, none is sent from here.
        guard own.keptBeside == nil || own.keptBeside == stored.digest else { return nil }
        var blank = inUse(own, keptForMs, for: file, beside: stored) ?? stored
        (blank.token, blank.keptForMs, blank.keptBeside, blank.isKeyLeftBlank) = ("", keptForMs, stored.digest, true)
        return blank
    }

    private func inUse(_ own: ModelSecret, _ keptForMs: Int64, for file: CloudModelFile, beside stored: ModelSecret) -> ModelSecret? {
        guard file.effectiveModifiedMs <= keptForMs else { return nil }
        let isForOtherServer = CloudModelSecretSanitizer.originMismatch(of: file, secret: own) != nil
        if own.keptBeside == stored.digest {
            let isStoredForThisServer = stored.boundEndpointOrigin != nil && CloudModelSecretSanitizer.originMismatch(of: file, secret: stored) == nil
            return isForOtherServer && isStoredForThisServer ? nil : own
        }
        guard own.waitsForKey == true, own.token.isEmpty || !isForOtherServer else { return nil }
        var whole = stored
        whole.headers.merge(own.headers) { $1 }
        whole.addAddressAndBodySecrets(of: own)
        (whole.keptForMs, whole.keptBeside) = (keptForMs, stored.digest)
        return whole
    }

    /// Keeps the key in `file`, which still has it (a row of 5.x), for this device when the stored one is another: that is of
    /// another device, whose file may be newer. True when this device goes on with its own.
    public func keepModelSecretBesideAnother(of file: CloudModelFile) throws -> Bool {
        if hasOwn(ownModelSecret(for: file.objectId)?.keptForMs, of: file) { return true }
        guard let stored = readModelSecret(for: file.objectId), stored.expectsSecret,
              let secret = CloudModelSecretSanitizer.sanitize(file, isInAppEdit: true).secret,
              CloudModelSecretSanitizer.originMismatch(of: file, secret: stored) != nil || !stored.hasSameKeys(as: secret)
        else { return false }
        return try keepModelSecretOnThisDevice(of: file)
    }

    /// The same without looking at the stored one. False when there is nothing to keep, or no place for it: without iCloud
    /// Keychain the entry of this device is the one in use.
    @discardableResult
    public func keepModelSecretOnThisDevice(of file: CloudModelFile) throws -> Bool {
        if hasOwn(ownModelSecret(for: file.objectId)?.keptForMs, of: file) { return true }
        // Bound to no server, it could go anywhere.
        guard var secret = CloudModelSecretSanitizer.sanitize(file, isInAppEdit: true).secret, secret.expectsSecret, secret.boundEndpointOrigin != nil
        else { return false }
        (secret.keptForMs, secret.keptBeside) = (file.effectiveModifiedMs, readModelSecret(for: file.objectId)?.digest)
        return try writeOnThisDevice(secret, service: Self.modelSecretService, account: file.objectId)
    }

    /// The app saved `file` again without its key being touched: what only this device keeps goes on with it.
    public func goOnWithOwnModelSecret(from file: CloudModelFile, to newMs: Int64) {
        guard let own = ownModelSecret(inUseFor: file), let next = own.goingOn(with: own, from: file.effectiveModifiedMs, to: newMs), next != own else { return }
        goOnOnThisDevice(next, service: Self.modelSecretService, account: file.objectId)
    }

    /// Every key of the model on this device, in use or not.
    public func allModelSecrets(for modelId: String) -> [ModelSecret] {
        [ownModelSecret(for: modelId), readModelSecret(for: modelId)].compactMap(\.self)
    }

    /// Writes `{token, headers}` for `modelId` to iCloud Keychain (with local fallback on entitlement error), or
    /// deletes the item when `secret` is nil or empty. One that only this device keeps stays here, with its secrets in the
    /// addresses and the body: beside the key for all devices they could go to the server that one is for.
    public func writeModelSecret(_ secret: ModelSecret?, for modelId: String) throws {
        guard !modelId.isEmpty else { return }
        guard let secret, !secret.isEmpty else {
            try deleteModelSecret(for: modelId)
            return
        }
        guard secret.keptForMs == nil else {
            _ = try writeOnThisDevice(secret, service: Self.modelSecretService, account: modelId)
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
    /// Never caches a nil result. Without what only this device keeps, as for a model.
    public func readMCPHeader(for serverId: String) -> String? {
        guard !serverId.isEmpty else { return nil }
        guard let data = readRaw(service: Self.mcpHeaderService, account: serverId), !data.isEmpty else { return nil }
        if let decoded = try? JSONDecoder().decode(MCPSecret.self, from: data) {
            return decoded.header.isEmpty || decoded.keptForMs != nil ? nil : decoded.header
        }
        if let raw = String(data: data, encoding: .utf8), !raw.isEmpty {
            return raw
        }
        return nil
    }

    /// The header that goes with `file`, as for a model. Nobody is asked about a tool server: what only this device keeps is not
    /// used for another address.
    public func readMCPHeader(for file: MCPServerFile) -> String? {
        ownMCPSecret(inUseFor: file)?.header ?? readMCPHeader(for: file.objectId)
    }

    public func ownMCPSecret(for serverId: String) -> MCPSecret? {
        guard let own: MCPSecret = readOnThisDevice(service: Self.mcpHeaderService, account: serverId), !own.isEmpty else { return nil }
        return own
    }

    public func ownMCPSecret(inUseFor file: MCPServerFile) -> MCPSecret? {
        guard file.hasSecret != false, let own = ownMCPSecret(for: file.objectId), let keptForMs = own.keptForMs,
              own.boundEndpointOrigin == CloudModelSecretSanitizer.normalizedEndpointOrigin(of: file.endpoint)
        else { return nil }
        guard let stored = readMCPHeader(for: file.objectId) else { return own }
        return file.effectiveModifiedMs <= keptForMs && own.keptBeside == Self.digest(of: [stored]) ? own : nil
    }

    public func keepMCPHeaderBesideAnother(of file: MCPServerFile) throws -> Bool {
        if hasOwn(ownMCPSecret(for: file.objectId)?.keptForMs, of: file) { return true }
        guard let stored = readMCPHeader(for: file.objectId), stored != file.header else { return false }
        return try keepMCPHeaderOnThisDevice(of: file)
    }

    @discardableResult
    public func keepMCPHeaderOnThisDevice(of file: MCPServerFile) throws -> Bool {
        if hasOwn(ownMCPSecret(for: file.objectId)?.keptForMs, of: file) { return true }
        guard ModelContextServer.expectsSecret(header: file.header), let origin = CloudModelSecretSanitizer.normalizedEndpointOrigin(of: file.endpoint)
        else { return false }
        let beside = readMCPHeader(for: file.objectId).map { Self.digest(of: [$0]) }
        let secret = MCPSecret(header: file.header, boundEndpointOrigin: origin, keptForMs: file.effectiveModifiedMs, keptBeside: beside)
        return try writeOnThisDevice(secret, service: Self.mcpHeaderService, account: file.objectId)
    }

    /// As for a model, but a new address is the person's own doing, and they see the header with it.
    public func goOnWithOwnMCPHeader(from file: MCPServerFile, to newMs: Int64, endpoint: String) {
        guard let own = ownMCPSecret(inUseFor: file), let keptForMs = own.keptForMs else { return }
        var next = own
        next.boundEndpointOrigin = CloudModelSecretSanitizer.normalizedEndpointOrigin(of: endpoint)
        next.keptForMs = file.effectiveModifiedMs <= keptForMs ? newMs : keptForMs
        if next != own { goOnOnThisDevice(next, service: Self.mcpHeaderService, account: file.objectId) }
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

    /// What only this device keeps (`keptForMs`), not an entry it has for want of iCloud Keychain.
    private func readOnThisDevice<T: Decodable>(service: String, account: String) -> T? {
        guard !account.isEmpty else { return nil }
        return ownLock.withLock {
            guard !withoutOwn.contains(service + account), case let .success(data) = backend.read(service: service, account: account, synchronizable: false)
            else { return nil }
            guard let data, (try? JSONDecoder().decode(Kept.self, from: data))?.keptForMs != nil else {
                withoutOwn.insert(service + account)
                return nil
            }
            return try? JSONDecoder().decode(T.self, from: data)
        }
    }

    fileprivate static func digest(of secrets: [String]) -> String {
        let data = (try? JSONEncoder().encode(secrets)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func hasOwn(_ keptForMs: Int64?, of file: some SmallFilePayload) -> Bool {
        keptForMs.map { $0 >= file.effectiveModifiedMs } ?? false
    }

    private func goOnOnThisDevice(_ secret: some Encodable, service: String, account: String) {
        do { _ = try writeOnThisDevice(secret, service: service, account: account) } catch {
            Logger.database.errorFile("[Keychain] cannot go on with what this device keeps for \(service): \(error.logCode)")
        }
    }

    private struct Kept: Decodable { var keptForMs: Int64? }

    /// Writes what only this device keeps. False when the entry of this device is the one for all devices, for want of iCloud
    /// Keychain: that one stays.
    private func writeOnThisDevice(_ secret: some Encodable, service: String, account: String) throws -> Bool {
        let isBeside = if case .success(_?) = backend.read(service: service, account: account, synchronizable: true) { true } else { false }
        if !isBeside, let there = try backend.read(service: service, account: account, synchronizable: false).get(),
           (try? JSONDecoder().decode(Kept.self, from: there))?.keptForMs == nil { return false }
        let data = try encodeJSON(secret)
        try ownLock.withLock {
            withoutOwn.remove(service + account)
            try backend.write(data, service: service, account: account, synchronizable: false, accessible: Self.defaultAccessible).get()
        }
        return true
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
