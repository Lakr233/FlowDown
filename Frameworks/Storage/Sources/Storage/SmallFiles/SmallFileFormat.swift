import Foundation

/// The small-file object kinds kept in a FlowDown 6.0 data area (mapping sections 1, 2.4, 2.6, 2.7, appendix A):
///
/// - `Models/<objectId>.fdmodel`
/// - `MCP/<objectId>.fdmcp`
/// - `Templates/<objectId>.fdtemplate`
/// - `ManagedModels/<objectId>.fdmm`
///
/// Their deletion markers live beside conversation markers in `Deleted/<objectId>.<ext>`, where tombstones ALWAYS win.
public enum SmallFileKind: String, CaseIterable, Codable, Hashable, Sendable {
    case model
    case mcp
    case template
    case managedModel

    public var folderName: String {
        switch self {
        case .model: DataAreaLayout.models
        case .mcp: DataAreaLayout.mcp
        case .template: DataAreaLayout.templates
        case .managedModel: DataAreaLayout.managedModels
        }
    }

    public var fileExtension: String {
        switch self {
        case .model: "fdmodel"
        case .mcp: "fdmcp"
        case .template: "fdtemplate"
        case .managedModel: "fdmm"
        }
    }

    public func folderURL(in area: any DataArea) -> URL {
        switch self {
        case .model: area.modelsURL
        case .mcp: area.mcpURL
        case .template: area.templatesURL
        case .managedModel: area.managedModelsURL
        }
    }

    public func fileName(for id: String) -> String {
        "\(id).\(fileExtension)"
    }

    public func fileURL(in area: any DataArea, id: String) -> URL {
        folderURL(in: area).appendingPathComponent(fileName(for: id), isDirectory: false)
    }

    public func markerURL(in area: any DataArea, id: String) -> URL {
        area.deletedURL.appendingPathComponent(fileName(for: id), isDirectory: false)
    }

    init?(fileExtension: String) {
        guard let kind = Self.allCases.first(where: { $0.fileExtension == fileExtension.lowercased() }) else { return nil }
        self = kind
    }

    /// When the item in the file was changed last. Nil when it cannot be decoded.
    func modifiedMs(of data: Data) -> Int64? {
        switch self {
        case .model: (try? CloudModelFile.decode(from: data))?.effectiveModifiedMs
        case .mcp: (try? MCPServerFile.decode(from: data))?.effectiveModifiedMs
        case .template: (try? ChatTemplateFile.decode(from: data))?.effectiveModifiedMs
        case .managedModel: (try? ManagedModelFile.decode(from: data))?.effectiveModifiedMs
        }
    }

    /// Extracts `<objectId>` from `<objectId>.<ext>` when the filename matches this kind and has a valid object id.
    public func parseFileName(_ name: String) -> String? {
        let suffix = "." + fileExtension
        guard name.count > suffix.count, name.lowercased().hasSuffix(suffix) else { return nil }
        let id = String(name.dropLast(suffix.count))
        return Self.isValidObjectId(id) ? id : nil
    }

    /// Parses a deletion marker name in `Deleted/` (`<objectId>.fdmodel | .fdmcp | .fdtemplate | .fdmm`).
    /// Returns nil for conversation markers (which have no small-file extension) or invalid names.
    public static func parseMarkerName(_ name: String) -> (kind: SmallFileKind, id: String)? {
        for kind in allCases {
            if let id = kind.parseFileName(name) { return (kind, id) }
        }
        return nil
    }

    /// Rejects empty ids, path separators, leading dots, and traversal tokens so no small-file name can escape its folder.
    public static func isValidObjectId(_ id: String) -> Bool {
        guard !id.isEmpty, !id.hasPrefix("."), !id.contains("/"), !id.contains("\\"), !id.contains("..") else {
            return false
        }
        return true
    }
}

/// Common interface of the XML PropertyList small-file records (`.fdmodel`, `.fdmcp`, `.fdtemplate`, `.fdmm`).
public protocol SmallFilePayload: Codable, Equatable, Sendable {
    static var kind: SmallFileKind { get }
    var fileObjectId: String { get }
    var effectiveModifiedMs: Int64 { get }
    static func decode(from data: Data) throws -> Self
    func encode() throws -> Data
    /// Whether a newer FlowDown wrote `data`. It cannot be decoded here, and nothing this version knows may replace it.
    static func isFromNewerVersion(_ data: Data) -> Bool
}

public extension SmallFilePayload {
    static func isFromNewerVersion(_: Data) -> Bool { false }

    static func decode(from data: Data) throws -> Self {
        try PropertyListDecoder().decode(Self.self, from: data)
    }

    func encode() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        return try encoder.encode(self)
    }
}

// MARK: - .fdmodel (Appendix A1)

/// XML PropertyList representation of `Models/<objectId>.fdmodel` (appendix A1).
///
/// Carries all 17 columns of `CloudModel` plus optional `modifiedMs` (millisecond tiebreaker beyond XML plist's
/// 1-second date resolution) and optional `hasSecret` (distinguishes keyless local gateways from models expecting a
/// Keychain secret). In data-area files, `token == ""`, `headers == [:]`, `removed == false`, and `bodyFields` stays.
/// Older 5.x FlowDown versions ignore `modifiedMs` and `hasSecret` on import.
public struct CloudModelFile: SmallFilePayload {
    public static let kind: SmallFileKind = .model

    public var objectId: String
    public var deviceId: String
    public var model_identifier: String
    public var model_list_endpoint: String
    public var creation: Date
    public var modified: Date
    public var removed: Bool
    public var endpoint: String
    public var token: String
    public var headers: [String: String]
    public var bodyFields: String
    public var capabilities: Set<ModelCapabilities>
    public var context: ModelContextLength
    public var temperature_preference: ModelTemperaturePreference
    public var response_format: CloudModel.ResponseFormat
    public var comment: String
    public var name: String
    public var modifiedMs: Int64?
    public var hasSecret: Bool?

    public var fileObjectId: String { objectId }
    public var effectiveModifiedMs: Int64 { modifiedMs ?? ConversationTimestamp.milliseconds(of: modified) }

    public enum CodingKeys: String, CodingKey {
        case objectId, deviceId, model_identifier, model_list_endpoint, creation, endpoint, token
        case headers, bodyFields, capabilities, context, response_format, comment, name
        case temperature_preference, removed, modified, modifiedMs, hasSecret
    }

    public init(
        objectId: String,
        deviceId: String,
        model_identifier: String,
        model_list_endpoint: String,
        creation: Date,
        modified: Date,
        removed: Bool = false,
        endpoint: String,
        token: String = "",
        headers: [String: String] = [:],
        bodyFields: String = "",
        capabilities: Set<ModelCapabilities> = [],
        context: ModelContextLength = .short_8k,
        temperature_preference: ModelTemperaturePreference = .inherit,
        response_format: CloudModel.ResponseFormat = .default,
        comment: String = "",
        name: String = "",
        modifiedMs: Int64? = nil,
        hasSecret: Bool? = nil,
    ) {
        self.objectId = objectId
        self.deviceId = deviceId
        self.model_identifier = model_identifier
        self.model_list_endpoint = model_list_endpoint
        self.creation = creation
        self.modified = modified
        self.removed = removed
        self.endpoint = endpoint
        self.token = token
        self.headers = headers
        self.bodyFields = bodyFields
        self.capabilities = capabilities
        self.context = context
        self.temperature_preference = temperature_preference
        self.response_format = response_format
        self.comment = comment
        self.name = name
        self.modifiedMs = modifiedMs ?? ConversationTimestamp.milliseconds(of: modified)
        self.hasSecret = hasSecret
    }

    /// Creates a `.fdmodel` record from `cloudModel`. Repairs an empty `objectId` before saving.
    /// When `stripSecrets` is true (data-area storage), `token`, `headers`, and `removed` are cleared while
    /// `bodyFields` is preserved.
    public init(
        cloudModel: CloudModel,
        modifiedMs: Int64? = nil,
        hasSecret: Bool? = nil,
        stripSecrets: Bool = true,
    ) {
        cloudModel.repairEmptyObjectIdIfNeeded()
        let expects = hasSecret ?? CloudModel.expectsSecret(token: cloudModel.token, headers: cloudModel.headers)
        self.init(
            objectId: cloudModel.objectId,
            deviceId: cloudModel.deviceId,
            model_identifier: cloudModel.model_identifier,
            model_list_endpoint: cloudModel.model_list_endpoint,
            creation: cloudModel.creation,
            modified: cloudModel.modified,
            removed: stripSecrets ? false : cloudModel.removed,
            endpoint: cloudModel.endpoint,
            token: stripSecrets ? "" : cloudModel.token,
            headers: stripSecrets ? [:] : cloudModel.headers,
            bodyFields: cloudModel.bodyFields,
            capabilities: cloudModel.capabilities,
            context: cloudModel.context,
            temperature_preference: .inherit,
            response_format: cloudModel.response_format,
            comment: cloudModel.comment,
            name: cloudModel.name,
            modifiedMs: modifiedMs ?? ConversationTimestamp.milliseconds(of: cloudModel.modified),
            hasSecret: expects,
        )
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = try c.decode(String.self, forKey: .objectId)
        guard SmallFileKind.isValidObjectId(decodedId) else {
            throw DecodingError.dataCorruptedError(forKey: .objectId, in: c, debugDescription: "invalid or empty CloudModel objectId")
        }
        objectId = decodedId
        deviceId = try c.decodeOrDefault(.deviceId, default: Storage.deviceId)
        model_identifier = try c.decodeOrDefault(.model_identifier, default: "")
        model_list_endpoint = try c.decodeOrDefault(.model_list_endpoint, default: "")
        creation = try c.decodeOrDefault(.creation, default: Date())
        modified = try c.decodeOrDefault(.modified, default: creation)
        endpoint = try c.decodeOrDefault(.endpoint, default: "")
        token = try c.decodeOrDefault(.token, default: "")
        headers = try c.decodeOrDefault(.headers, default: [:])
        bodyFields = try c.decodeOrDefault(.bodyFields, default: "")
        capabilities = try c.decodeOrDefault(.capabilities, default: [])
        context = try c.decodeOrDefault(.context, default: .short_8k)
        comment = try c.decodeOrDefault(.comment, default: "")
        name = try c.decodeOrDefault(.name, default: "")
        temperature_preference = try c.decodeOrDefault(.temperature_preference, default: .inherit)
        response_format = try c.decodeOrDefault(.response_format, default: .default)
        removed = try c.decodeOrDefault(.removed, default: false)
        modifiedMs = try c.decodeIfPresent(Int64.self, forKey: .modifiedMs)
        hasSecret = try c.decodeIfPresent(Bool.self, forKey: .hasSecret)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(objectId, forKey: .objectId)
        try c.encode(deviceId, forKey: .deviceId)
        try c.encode(model_identifier, forKey: .model_identifier)
        try c.encode(model_list_endpoint, forKey: .model_list_endpoint)
        try c.encode(creation, forKey: .creation)
        try c.encode(endpoint, forKey: .endpoint)
        try c.encode(token, forKey: .token)
        try c.encode(headers, forKey: .headers)
        try c.encode(bodyFields, forKey: .bodyFields)
        // Encode capabilities in canonical raw-value order so two devices migrating the same model write identical bytes.
        try c.encode(capabilities.sorted { $0.rawValue < $1.rawValue }, forKey: .capabilities)
        try c.encode(context, forKey: .context)
        try c.encode(response_format, forKey: .response_format)
        try c.encode(comment, forKey: .comment)
        try c.encode(name, forKey: .name)
        try c.encode(temperature_preference, forKey: .temperature_preference)
        try c.encode(removed, forKey: .removed)
        try c.encode(modified, forKey: .modified)
        try c.encodeIfPresent(modifiedMs, forKey: .modifiedMs)
        try c.encodeIfPresent(hasSecret, forKey: .hasSecret)
    }

    /// Direct hydration into a `CloudModel` without resetting `objectId`, `deviceId`, or timestamps.
    /// Restores Keychain token, headers, URL secrets, and `bodyFields` secrets while enforcing endpoint-origin binding.
    public func makeCloudModel(secret: ModelSecret? = nil) -> CloudModel {
        CloudModelSecretSanitizer.restore(file: self, secret: secret, allowUnboundOrigin: false).model
    }
}

// MARK: - CloudModelSecretSanitizer

/// Sanitizes `.fdmodel` records before they reach disk or Files app, moves credentials (token, headers, URL userinfo,
/// credential query params, and `bodyFields` credential values) into `ModelSecret` (iCloud Keychain), restores them
/// transparently at runtime, enforces endpoint-origin binding, and redacts URLs for logging.
public enum CloudModelSecretSanitizer {
    /// Sentinel placeholder left in `.fdmodel` query items and `bodyFields` JSON wherever a credential was moved to
    /// iCloud Keychain, allowing exact round-trip reconstruction on every device.
    public static let secretPlaceholder = "__FD_KEYCHAIN_SECRET__"

    /// Result of sanitizing a `CloudModelFile`.
    public struct SanitizedResult: Equatable, Sendable {
        public var file: CloudModelFile
        public var secret: CloudModelSecret?
        public var didExtractSecrets: Bool
        public var endpointOriginChanged: Bool
        /// True when `secret` differs from `existingSecret` (e.g. extracted new credentials or recorded `boundEndpointOrigin`).
        public var secretChanged: Bool
        public var expectedOrigin: String?
        public var actualOrigin: String?
        /// True when `endpoint`, `model_list_endpoint`, or `bodyFields` could not be safely parsed to verify/extract secrets.
        public var hasUnsanitizableContent: Bool

        public init(
            file: CloudModelFile,
            secret: CloudModelSecret?,
            didExtractSecrets: Bool,
            endpointOriginChanged: Bool,
            secretChanged: Bool = false,
            expectedOrigin: String? = nil,
            actualOrigin: String? = nil,
            hasUnsanitizableContent: Bool = false,
        ) {
            self.file = file
            self.secret = secret
            self.didExtractSecrets = didExtractSecrets
            self.endpointOriginChanged = endpointOriginChanged
            self.secretChanged = secretChanged
            self.expectedOrigin = expectedOrigin
            self.actualOrigin = actualOrigin
            self.hasUnsanitizableContent = hasUnsanitizableContent
        }
    }

    /// Result of restoring Keychain secrets into a runtime `CloudModel`.
    public struct RestoredResult: Equatable {
        public var model: CloudModel
        public var originMismatch: Bool
        public var expectedOrigin: String?
        public var actualOrigin: String?

        public init(
            model: CloudModel,
            originMismatch: Bool,
            expectedOrigin: String?,
            actualOrigin: String?,
        ) {
            self.model = model
            self.originMismatch = originMismatch
            self.expectedOrigin = expectedOrigin
            self.actualOrigin = actualOrigin
        }
    }

    private static let nonCredentialCollapsedKeys: Set<String> = [
        "tokenlimit", "tokenbudget", "tokencount", "tokenspersecond",
        "apiversion", "promptcachekey", "cachekey", "idempotencykey",
        "routingkey", "partitionkey", "sortkey", "primarykey",
        "foreignkey", "groupkey", "shardingkey", "objectkey",
        "storagekey", "keyname", "keytype", "keyformat",
    ]

    private static let nonCredentialTokenModifiers: Set<String> = [
        "limit", "budget", "count", "size", "length", "usage", "rate", "window", "price", "cost",
    ]

    private static let exactCredentialCollapsedKeys: Set<String> = [
        "apikey", "xapikey", "xgoogapikey",
        "token", "accesstoken", "authtoken", "xauthtoken", "refreshtoken", "idtoken",
        "bearertoken", "apitoken", "sessiontoken", "secrettoken", "oauthtoken",
        "clienttoken", "personaltoken",
        "secret", "apisecret", "clientsecret", "sharedsecret", "appsecret",
        "signingsecret", "webhooksecret",
        "password", "passwd", "pwd", "passphrase",
        "authorization", "proxyauthorization", "auth", "authkey", "xauthkey", "authheader",
        "key", "privatekey", "secretkey", "accesskey", "accesskeyid", "secretaccesskey",
        "subscriptionkey", "ocpapimsubscriptionkey",
        "bearer", "credential", "credentials", "cookie", "setcookie", "sessionid",
    ]

    private static let credentialSegments: Set<String> = [
        "password", "passwd", "pwd", "passphrase", "secret", "bearer",
        "authorization", "credential", "credentials", "apikey",
    ]

    private static let keyCredentialPrefixes: Set<String> = [
        "api", "auth", "access", "private", "secret", "subscription", "client",
        "app", "master", "admin", "service", "x", "goog", "google", "openai",
        "anthropic", "gemini", "azure", "bearer", "signing", "encryption", "decrypt", "token",
    ]

    private static let validModelCodingKeys: Set<String> = Set([
        "objectId", "deviceId", "model_identifier", "model_list_endpoint", "creation", "endpoint", "token",
        "headers", "bodyFields", "capabilities", "context", "response_format", "comment", "name",
        "temperature_preference", "removed", "modified", "modifiedMs", "hasSecret",
    ])

    /// Lowercased `scheme://host[:port]` origin (omitting default ports 80 for `http` and 443 for `https`),
    /// or `nil` when `endpoint` does not have a valid scheme and host.
    public static func normalizedEndpointOrigin(of endpoint: String) -> String? {
        let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let components = URLComponents(string: trimmed),
              let rawScheme = components.scheme?.lowercased(), !rawScheme.isEmpty,
              let rawHost = components.host?.lowercased(), !rawHost.isEmpty
        else { return nil }

        let host = (rawHost.contains(":") && !rawHost.hasPrefix("[")) ? "[\(rawHost)]" : rawHost
        if let port = components.port {
            let isDefaultPort = (rawScheme == "http" && port == 80) || (rawScheme == "https" && port == 443)
            if !isDefaultPort {
                return "\(rawScheme)://\(host):\(port)"
            }
        }
        return "\(rawScheme)://\(host)"
    }

    /// `model_list_endpoint` as it is asked: `$INFERENCE_ENDPOINT$` stands for the endpoint.
    public static func expandedModelListEndpoint(_ modelListEndpoint: String, endpoint: String) -> String {
        modelListEndpoint.replacingOccurrences(of: "$INFERENCE_ENDPOINT$", with: endpoint)
    }

    static func modelListOrigin(of file: CloudModelFile) -> String? {
        normalizedEndpointOrigin(of: expandedModelListEndpoint(file.model_list_endpoint, endpoint: file.endpoint))
    }

    /// The origin to trust for the model list. One that follows the endpoint, or no list at all, is bound to the endpoint's.
    public static func trustedModelListOrigin(of file: CloudModelFile, endpointOrigin: String?) -> String? {
        let actual = modelListOrigin(of: file)
        return actual == nil || actual == normalizedEndpointOrigin(of: file.endpoint) ? endpointOrigin : actual
    }

    /// An address in `file` that is not on the server the credentials are bound to.
    public struct OriginMismatch: Equatable, Sendable {
        public enum Address: Equatable, Sendable { case endpoint, modelList }

        public let address: Address
        public let expectedOrigin: String
        public let actualOrigin: String?
    }

    /// The first address the credentials must not be sent to before the person agrees: the endpoint, then the model list.
    public static func originMismatch(of file: CloudModelFile, secret: CloudModelSecret?) -> OriginMismatch? {
        guard let secret, secret.expectsSecret else { return nil }
        let endpoint = normalizedEndpointOrigin(of: file.endpoint)
        if let bound = trimmedOrigin(secret.boundEndpointOrigin), bound != endpoint {
            return OriginMismatch(address: .endpoint, expectedOrigin: bound, actualOrigin: endpoint)
        }
        // Without an address nothing is sent, so there is nothing to ask.
        if let bound = trimmedOrigin(secret.boundModelListOrigin), let list = modelListOrigin(of: file), bound != list {
            return OriginMismatch(address: .modelList, expectedOrigin: bound, actualOrigin: list)
        }
        return nil
    }

    /// Binds the credentials to the address the person was asked about, and to nothing else: another address on yet another
    /// server is asked about next.
    public static func confirmingOrigin(of file: CloudModelFile, secret: CloudModelSecret) -> CloudModelSecret {
        var secret = secret
        let endpoint = normalizedEndpointOrigin(of: file.endpoint)
        switch originMismatch(of: file, secret: secret)?.address {
        case .endpoint:
            secret.boundEndpointOrigin = endpoint
            if modelListOrigin(of: file) == endpoint { secret.boundModelListOrigin = endpoint }
        case .modelList:
            secret.boundModelListOrigin = modelListOrigin(of: file)
        case nil:
            break
        }
        return secret
    }

    private static func trimmedOrigin(_ origin: String?) -> String? {
        origin?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmptyLocal
    }

    /// Case-insensitive detector for credential parameter / JSON key names (handles snake_case, kebab-case, camelCase).
    public static func isCredentialKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let segments = splitKeySegments(trimmed)
        guard !segments.isEmpty else { return false }
        let collapsed = segments.joined()

        // Exclude known LLM parameter & non-credential naming patterns (e.g. max_tokens, api-version).
        if segments.last == "tokens" { return false }
        if nonCredentialCollapsedKeys.contains(collapsed) { return false }
        if segments.first == "token", segments.count >= 2, nonCredentialTokenModifiers.contains(segments[1]) {
            return false
        }

        if exactCredentialCollapsedKeys.contains(collapsed) { return true }
        if segments.contains(where: { credentialSegments.contains($0) }) { return true }
        if segments.last == "token" { return true }
        if segments.last == "key" {
            if segments.count == 1 { return true }
            if segments.dropLast().contains(where: { keyCredentialPrefixes.contains($0) }) { return true }
        }
        if segments.first == "auth" { return true }
        return false
    }

    /// Extracts all secrets from `file` into an updated `CloudModelSecret` and returns a clean `CloudModelFile`.
    ///
    /// - When `isInAppEdit` is `true`, updates `boundEndpointOrigin` and `boundModelListOrigin` to the current origins and treats `file`'s
    ///   credential fields as authoritative (removing credentials cleared in-app).
    /// - When `isInAppEdit` is `false`, preserves existing Keychain secrets not present in `file`, trusts the current
    ///   endpoint origin once when `boundEndpointOrigin == nil`, and flags `endpointOriginChanged = true` without
    ///   re-binding if `boundEndpointOrigin` already exists and differs from the file's current endpoint origin.
    public static func sanitize(
        _ file: CloudModelFile,
        existingSecret: CloudModelSecret? = nil,
        isInAppEdit: Bool,
    ) -> SanitizedResult {
        var cleaned = file
        var didExtractSecrets = false
        var hasUnsanitizableContent = false

        // 1. Collect known plaintext secret values for value-matching against query params and bodyFields.
        var knownSecretValues = collectKnownSecretValues(token: file.token, headers: file.headers)
        if !isInAppEdit, let existingSecret {
            knownSecretValues.formUnion(collectKnownSecretValues(token: existingSecret.token, headers: existingSecret.headers))
        }

        // 2. Token & headers.
        let resolvedToken: String
        if !file.token.isEmpty {
            resolvedToken = file.token
            cleaned.token = ""
            didExtractSecrets = true
        } else {
            resolvedToken = isInAppEdit ? "" : (existingSecret?.token ?? "")
        }

        let resolvedHeaders: [String: String]
        if !file.headers.isEmpty {
            resolvedHeaders = file.headers
            cleaned.headers = [:]
            didExtractSecrets = true
        } else {
            resolvedHeaders = isInAppEdit ? [:] : (existingSecret?.headers ?? [:])
        }

        // 3. Endpoint URL userinfo & credential query params.
        let endpointSanitized = sanitizeURL(
            file.endpoint,
            existingUserinfo: existingSecret?.endpointUserinfo,
            existingQuerySecrets: existingSecret?.endpointQuerySecrets,
            knownSecretValues: knownSecretValues,
            isInAppEdit: isInAppEdit,
        )
        cleaned.endpoint = endpointSanitized.cleanedURL
        if endpointSanitized.didExtract { didExtractSecrets = true }
        if endpointSanitized.unsanitizable { hasUnsanitizableContent = true }

        // 4. Model list endpoint URL userinfo & credential query params.
        let modelListSanitized = sanitizeURL(
            file.model_list_endpoint,
            existingUserinfo: existingSecret?.modelListEndpointUserinfo,
            existingQuerySecrets: existingSecret?.modelListEndpointQuerySecrets,
            knownSecretValues: knownSecretValues,
            isInAppEdit: isInAppEdit,
        )
        cleaned.model_list_endpoint = modelListSanitized.cleanedURL
        if modelListSanitized.didExtract { didExtractSecrets = true }
        if modelListSanitized.unsanitizable { hasUnsanitizableContent = true }

        // 5. `bodyFields` JSON credentials.
        let bodySanitized = sanitizeBodyFields(
            file.bodyFields,
            existingBodySecrets: existingSecret?.bodyFieldSecrets,
            knownSecretValues: knownSecretValues,
            isInAppEdit: isInAppEdit,
        )
        cleaned.bodyFields = bodySanitized.cleanedBodyFields
        if bodySanitized.didExtract { didExtractSecrets = true }
        if bodySanitized.unsanitizable { hasUnsanitizableContent = true }

        // 6. Endpoint-origin binding.
        let currentOrigin = normalizedEndpointOrigin(of: cleaned.endpoint)
        let existingBoundOrigin = trimmedOrigin(existingSecret?.boundEndpointOrigin)
        let existingBoundListOrigin = trimmedOrigin(existingSecret?.boundModelListOrigin)

        var candidateSecret = CloudModelSecret(
            token: resolvedToken,
            headers: resolvedHeaders,
            endpointUserinfo: endpointSanitized.userinfo,
            endpointQuerySecrets: endpointSanitized.querySecrets,
            modelListEndpointUserinfo: modelListSanitized.userinfo,
            modelListEndpointQuerySecrets: modelListSanitized.querySecrets,
            bodyFieldSecrets: bodySanitized.secrets,
            boundEndpointOrigin: nil,
        )

        if candidateSecret.expectsSecret {
            // Bound by an edit in the app, otherwise trusted once and kept.
            let boundOrigin = isInAppEdit ? currentOrigin : existingBoundOrigin ?? currentOrigin
            candidateSecret.boundEndpointOrigin = boundOrigin
            candidateSecret.boundModelListOrigin = (isInAppEdit ? nil : existingBoundListOrigin)
                ?? trustedModelListOrigin(of: cleaned, endpointOrigin: boundOrigin)
        } else if !isInAppEdit {
            candidateSecret.boundEndpointOrigin = existingBoundOrigin
            candidateSecret.boundModelListOrigin = existingBoundListOrigin
        }
        // What only this device keeps stays that, unless a key was entered.
        if let existingSecret, !isInAppEdit, !didExtractSecrets || existingSecret.isKeyLeftBlank == true && resolvedToken.isEmpty {
            (candidateSecret.keptForMs, candidateSecret.waitsForKey) = (existingSecret.keptForMs, existingSecret.waitsForKey)
            candidateSecret.keptBeside = existingSecret.keptBeside
            candidateSecret.isKeyLeftBlank = existingSecret.isKeyLeftBlank
        }
        let mismatch = originMismatch(of: cleaned, secret: candidateSecret)

        let finalSecret: CloudModelSecret? = candidateSecret.isEmpty ? nil : candidateSecret

        // Keep `hasSecret` accurate:
        // - If we have a real secret, `hasSecret = true`.
        // - On external load when Keychain hasn't arrived yet (`existingSecret == nil` and `finalSecret == nil`),
        //   preserve `file.hasSecret` (and set `true` if the file already contains secret placeholders).
        if let finalSecret, finalSecret.expectsSecret {
            cleaned.hasSecret = true
        } else if isInAppEdit {
            cleaned.hasSecret = endpointSanitized.hasPlaceholders
                || modelListSanitized.hasPlaceholders
                || bodySanitized.hasPlaceholders
        } else if file.hasSecret == true
            || endpointSanitized.hasPlaceholders
            || modelListSanitized.hasPlaceholders
            || bodySanitized.hasPlaceholders
        {
            cleaned.hasSecret = true
        } else {
            cleaned.hasSecret = false
        }

        let secretChanged = (finalSecret != existingSecret)
        return SanitizedResult(
            file: cleaned,
            secret: finalSecret,
            didExtractSecrets: didExtractSecrets,
            endpointOriginChanged: mismatch != nil,
            secretChanged: secretChanged,
            expectedOrigin: mismatch?.expectedOrigin ?? existingBoundOrigin,
            actualOrigin: mismatch?.actualOrigin ?? currentOrigin,
            hasUnsanitizableContent: hasUnsanitizableContent,
        )
    }

    /// Whether an address or the body has a place for a secret that `secret` does not have. The placeholder must not be sent.
    public static func lacksSecret(for file: CloudModelFile, in secret: CloudModelSecret?) -> Bool {
        guard [file.endpoint, file.model_list_endpoint, file.bodyFields].contains(where: { $0.contains(secretPlaceholder) }) else { return false }
        let model = restore(file: file, secret: secret, allowUnboundOrigin: true).model
        return [model.endpoint, model.model_list_endpoint, model.bodyFields].contains { $0.contains(secretPlaceholder) }
    }

    /// Restores Keychain credentials into a runtime `CloudModel`.
    /// When the endpoint or the model list is not on the origin bound for it (and `!allowUnboundOrigin`), returns `originMismatch == true` WITHOUT attaching Keychain credentials.
    public static func restore(
        file: CloudModelFile,
        secret: CloudModelSecret?,
        allowUnboundOrigin: Bool = false,
    ) -> RestoredResult {
        let actualOrigin = normalizedEndpointOrigin(of: file.endpoint)
        let expectedOrigin = trimmedOrigin(secret?.boundEndpointOrigin)

        if !allowUnboundOrigin, let mismatch = originMismatch(of: file, secret: secret) {
            let unhydrated = CloudModel(
                deviceId: file.deviceId,
                objectId: file.objectId,
                model_identifier: file.model_identifier,
                model_list_endpoint: file.model_list_endpoint,
                creation: file.creation,
                endpoint: file.endpoint,
                token: "",
                headers: [:],
                bodyFields: file.bodyFields,
                context: file.context,
                capabilities: file.capabilities,
                comment: file.comment,
                name: file.name,
                response_format: file.response_format,
            )
            unhydrated.modified = file.modified
            unhydrated.removed = false
            return RestoredResult(
                model: unhydrated,
                originMismatch: true,
                expectedOrigin: mismatch.expectedOrigin,
                actualOrigin: mismatch.actualOrigin,
            )
        }

        let restoredEndpoint = restoreURL(
            file.endpoint,
            userinfo: secret?.endpointUserinfo,
            querySecrets: secret?.endpointQuerySecrets,
        )
        let restoredModelListEndpoint = restoreURL(
            file.model_list_endpoint,
            userinfo: secret?.modelListEndpointUserinfo,
            querySecrets: secret?.modelListEndpointQuerySecrets,
        )
        let restoredBodyFields = restoreBodyFields(
            file.bodyFields,
            secrets: secret?.bodyFieldSecrets,
        )
        let restoredToken = (secret?.token.isEmpty == false) ? secret!.token : file.token
        let restoredHeaders = (secret?.headers.isEmpty == false) ? secret!.headers : file.headers

        let model = CloudModel(
            deviceId: file.deviceId,
            objectId: file.objectId,
            model_identifier: file.model_identifier,
            model_list_endpoint: restoredModelListEndpoint,
            creation: file.creation,
            endpoint: restoredEndpoint,
            token: restoredToken,
            headers: restoredHeaders,
            bodyFields: restoredBodyFields,
            context: file.context,
            capabilities: file.capabilities,
            comment: file.comment,
            name: file.name,
            response_format: file.response_format,
        )
        model.modified = file.modified
        model.removed = false
        return RestoredResult(
            model: model,
            originMismatch: false,
            expectedOrigin: expectedOrigin,
            actualOrigin: actualOrigin,
        )
    }

    /// Fail-closed check for raw `.fdmodel` bytes (XML/binary PropertyList or JSON).
    /// Returns `true` if ANY plaintext secret is present (`token`, `headers`, URL userinfo, non-placeholder
    /// credential query param, non-placeholder credential `bodyFields` value) OR if the bytes/URL/`bodyFields`
    /// cannot be parsed cleanly.
    public static func hasPlaintextSecrets(in data: Data) -> Bool {
        guard !data.isEmpty else { return true }

        // Validate raw top-level structure first so type mismatches cannot hide behind `decodeOrDefault`.
        let rawDictionary: [String: Any]
        let decodedFile: CloudModelFile

        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let file = try? CloudModelFile.decode(from: data)
        {
            rawDictionary = plist
            decodedFile = file
        } else if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let file = try? JSONDecoder().decode(CloudModelFile.self, from: data)
        {
            rawDictionary = json
            decodedFile = file
        } else {
            return true
        }

        // Reject unexpected raw types on security-relevant keys (fail-closed).
        for stringKey in ["token", "endpoint", "model_list_endpoint", "bodyFields"] {
            if let value = rawDictionary[stringKey], !(value is String) {
                return true
            }
        }
        if let rawHeaders = rawDictionary["headers"] {
            guard let dict = rawHeaders as? [String: Any] else { return true }
            if !dict.isEmpty { return true }
        }
        // Reject stray credential keys hand-added outside the schema, at any depth.
        for (key, value) in rawDictionary {
            let isStray = !validModelCodingKeys.contains(key)
            if hasStrayCredential(in: value, underCredentialKey: isStray && isCredentialKey(key)) {
                return true
            }
        }

        return hasPlaintextSecrets(in: decodedFile)
    }

    /// Inspects a decoded `CloudModelFile` for plaintext secrets or unsanitizable URL / `bodyFields` content.
    public static func hasPlaintextSecrets(in file: CloudModelFile) -> Bool {
        if !file.token.isEmpty || !file.headers.isEmpty { return true }
        let knownValues = collectKnownSecretValues(token: file.token, headers: file.headers)
        if urlHasPlaintextSecrets(file.endpoint, knownSecretValues: knownValues) { return true }
        if urlHasPlaintextSecrets(file.model_list_endpoint, knownSecretValues: knownValues) { return true }
        if bodyFieldsHasPlaintextSecrets(file.bodyFields, knownSecretValues: knownValues) { return true }
        return false
    }

    // MARK: Private Helpers

    private struct URLSanitizeOutput {
        var cleanedURL: String
        var userinfo: String?
        var querySecrets: [String: String]?
        var didExtract: Bool
        var hasPlaceholders: Bool
        var unsanitizable: Bool
    }

    private struct BodySanitizeOutput {
        var cleanedBodyFields: String
        var secrets: [String: String]?
        var didExtract: Bool
        var hasPlaceholders: Bool
        var unsanitizable: Bool
    }

    private static func splitKeySegments(_ key: String) -> [String] {
        var segments: [String] = []
        var current = ""
        let chars = Array(key)
        for index in chars.indices {
            let ch = chars[index]
            if ch == "_" || ch == "-" || ch == "." || ch == "/" || ch.isWhitespace {
                if !current.isEmpty {
                    segments.append(current.lowercased())
                    current = ""
                }
                continue
            }
            if ch.isUppercase, !current.isEmpty {
                let prev = chars[index - 1]
                let nextIsLower = (index + 1 < chars.count) && chars[index + 1].isLowercase
                if prev.isLowercase || prev.isNumber || (prev.isUppercase && nextIsLower) {
                    segments.append(current.lowercased())
                    current = ""
                }
            }
            current.append(ch)
        }
        if !current.isEmpty {
            segments.append(current.lowercased())
        }
        return segments
    }

    private static func collectKnownSecretValues(token: String, headers: [String: String]) -> Set<String> {
        var values: Set<String> = []
        func addValue(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != secretPlaceholder else { return }
            values.insert(trimmed)
            if let bearer = stripBearerPrefix(trimmed), !bearer.isEmpty {
                values.insert(bearer)
            }
        }
        addValue(token)
        for (key, value) in headers where CloudModel.defaultHeaders[key] != value {
            addValue(value)
        }
        return values
    }

    private static func stripBearerPrefix(_ value: String) -> String? {
        guard value.count > 7, value.prefix(7).lowercased() == "bearer " else { return nil }
        let remainder = value.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
        return remainder.isEmpty ? nil : remainder
    }

    private static func matchesKnownSecretValue(_ value: String, knownSecretValues: Set<String>) -> Bool {
        guard !knownSecretValues.isEmpty else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != secretPlaceholder else { return false }
        if knownSecretValues.contains(trimmed) { return true }
        if let bearer = stripBearerPrefix(trimmed), knownSecretValues.contains(bearer) { return true }
        return false
    }

    private static func hasNonPlaceholderSecretValue(_ value: Any) -> Bool {
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && trimmed != secretPlaceholder
        }
        if let dict = value as? [String: Any] {
            return dict.values.contains { hasNonPlaceholderSecretValue($0) }
        }
        if let arr = value as? [Any] {
            return arr.contains { hasNonPlaceholderSecretValue($0) }
        }
        return false
    }

    private static func hasStrayCredential(in value: Any, underCredentialKey: Bool) -> Bool {
        if let dict = value as? [String: Any] {
            return dict.contains { hasStrayCredential(in: $0.value, underCredentialKey: underCredentialKey || isCredentialKey($0.key)) }
        }
        if let array = value as? [Any] {
            return array.contains { hasStrayCredential(in: $0, underCredentialKey: underCredentialKey) }
        }
        return underCredentialKey && hasNonPlaceholderSecretValue(value)
    }

    private static func fragmentHasCredentialParams(_ fragment: String) -> Bool {
        for part in fragment.split(separator: "&") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let name = String(part[..<eq])
            let rawVal = String(part[part.index(after: eq)...])
            let val = rawVal.removingPercentEncoding ?? rawVal
            if !val.isEmpty, val != secretPlaceholder, isCredentialKey(name) {
                return true
            }
        }
        return false
    }

    private static func extractUserinfo(from components: URLComponents) -> String? {
        let encUser = components.percentEncodedUser
        let encPass = components.percentEncodedPassword
        let hasUser = encUser != nil && !encUser!.isEmpty
        let hasPass = encPass != nil && !encPass!.isEmpty
        guard hasUser || hasPass else { return nil }
        if let u = encUser, let p = encPass {
            return "\(u):\(p)"
        }
        if let u = encUser {
            return u
        }
        return ":\(encPass ?? "")"
    }

    private static func isValidPercentEncoded(_ value: String, allowed: CharacterSet) -> Bool {
        let scalars = Array(value.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            if scalar == "%" {
                guard i + 2 < scalars.count,
                      isHexDigit(scalars[i + 1]),
                      isHexDigit(scalars[i + 2])
                else { return false }
                i += 3
            } else {
                guard allowed.contains(scalar) else { return false }
                i += 1
            }
        }
        return true
    }

    private static func isHexDigit(_ scalar: UnicodeScalar) -> Bool {
        (scalar >= "0" && scalar <= "9")
            || (scalar >= "a" && scalar <= "f")
            || (scalar >= "A" && scalar <= "F")
    }

    private static func applyUserinfo(_ userinfo: String, to components: inout URLComponents) {
        if let colon = userinfo.firstIndex(of: ":") {
            let userPart = String(userinfo[..<colon])
            let passPart = String(userinfo[userinfo.index(after: colon)...])
            if isValidPercentEncoded(userPart, allowed: .urlUserAllowed) {
                components.percentEncodedUser = userPart
            } else {
                components.user = userPart
            }
            if isValidPercentEncoded(passPart, allowed: .urlPasswordAllowed) {
                components.percentEncodedPassword = passPart
            } else {
                components.password = passPart
            }
        } else {
            if isValidPercentEncoded(userinfo, allowed: .urlUserAllowed) {
                components.percentEncodedUser = userinfo
            } else {
                components.user = userinfo
            }
            components.percentEncodedPassword = nil
        }
    }

    private static func sanitizeURL(
        _ urlString: String,
        existingUserinfo: String?,
        existingQuerySecrets: [String: String]?,
        knownSecretValues: Set<String>,
        isInAppEdit: Bool,
    ) -> URLSanitizeOutput {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return URLSanitizeOutput(
                cleanedURL: urlString,
                userinfo: isInAppEdit ? nil : existingUserinfo,
                querySecrets: isInAppEdit ? nil : existingQuerySecrets,
                didExtract: false,
                hasPlaceholders: false,
                unsanitizable: false,
            )
        }
        guard var components = URLComponents(string: trimmed) else {
            return URLSanitizeOutput(
                cleanedURL: urlString,
                userinfo: isInAppEdit ? nil : existingUserinfo,
                querySecrets: isInAppEdit ? nil : existingQuerySecrets,
                didExtract: false,
                hasPlaceholders: false,
                unsanitizable: true,
            )
        }

        var didModify = false
        var didExtract = false
        var hasPlaceholders = false
        var unsanitizable = false

        let resolvedUserinfo: String?
        if let extracted = extractUserinfo(from: components) {
            resolvedUserinfo = extracted
            components.percentEncodedUser = nil
            components.percentEncodedPassword = nil
            didModify = true
            didExtract = true
        } else {
            resolvedUserinfo = isInAppEdit ? nil : existingUserinfo
        }

        var resolvedQuerySecrets: [String: String] = [:]
        if var items = components.queryItems, !items.isEmpty {
            for index in items.indices {
                let name = items[index].name
                let value = items[index].value ?? ""
                guard !value.isEmpty else { continue }
                if value == secretPlaceholder {
                    hasPlaceholders = true
                    if let existing = existingQuerySecrets?[name], !existing.isEmpty {
                        resolvedQuerySecrets[name] = existing
                    }
                } else if isCredentialKey(name) || matchesKnownSecretValue(value, knownSecretValues: knownSecretValues) {
                    resolvedQuerySecrets[name] = value
                    items[index] = URLQueryItem(name: name, value: secretPlaceholder)
                    didModify = true
                    didExtract = true
                    hasPlaceholders = true
                }
            }
            if didModify {
                components.queryItems = items
            }
        }

        if let fragment = components.fragment, fragmentHasCredentialParams(fragment) {
            unsanitizable = true
        }

        let finalURL = didModify ? (components.string ?? urlString) : urlString
        return URLSanitizeOutput(
            cleanedURL: finalURL,
            userinfo: resolvedUserinfo,
            querySecrets: resolvedQuerySecrets.isEmpty ? nil : resolvedQuerySecrets,
            didExtract: didExtract,
            hasPlaceholders: hasPlaceholders,
            unsanitizable: unsanitizable,
        )
    }

    private static func urlHasPlaintextSecrets(_ urlString: String, knownSecretValues: Set<String>) -> Bool {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard let components = URLComponents(string: trimmed) else { return true }
        if extractUserinfo(from: components) != nil { return true }
        if let items = components.queryItems {
            for item in items {
                let value = item.value ?? ""
                guard !value.isEmpty, value != secretPlaceholder else { continue }
                if isCredentialKey(item.name) || matchesKnownSecretValue(value, knownSecretValues: knownSecretValues) {
                    return true
                }
            }
        }
        if let fragment = components.fragment, fragmentHasCredentialParams(fragment) {
            return true
        }
        return false
    }

    private static func restoreURL(
        _ urlString: String,
        userinfo: String?,
        querySecrets: [String: String]?,
    ) -> String {
        let hasUserinfo = userinfo?.isEmpty == false
        let hasQueries = querySecrets?.isEmpty == false
        guard !urlString.isEmpty, hasUserinfo || hasQueries else { return urlString }
        guard var components = URLComponents(string: urlString) else { return urlString }

        var didModify = false
        if let userinfo, !userinfo.isEmpty, extractUserinfo(from: components) == nil {
            applyUserinfo(userinfo, to: &components)
            didModify = true
        }
        if let querySecrets, !querySecrets.isEmpty, var items = components.queryItems {
            for index in items.indices {
                if items[index].value == secretPlaceholder, let secretVal = querySecrets[items[index].name] {
                    items[index] = URLQueryItem(name: items[index].name, value: secretVal)
                    didModify = true
                }
            }
            if didModify {
                components.queryItems = items
            }
        }
        return didModify ? (components.string ?? urlString) : urlString
    }

    private static func escapePathSegment(_ key: String) -> String {
        var out = ""
        out.reserveCapacity(key.count)
        for ch in key {
            if ch == "\\" || ch == "." || ch == "[" || ch == "]" {
                out.append("\\")
            }
            out.append(ch)
        }
        return out
    }

    private static func sanitizeBodyFields(
        _ bodyFields: String,
        existingBodySecrets: [String: String]?,
        knownSecretValues: Set<String>,
        isInAppEdit: Bool,
    ) -> BodySanitizeOutput {
        let trimmed = bodyFields.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return BodySanitizeOutput(
                cleanedBodyFields: bodyFields,
                secrets: isInAppEdit ? nil : existingBodySecrets,
                didExtract: false,
                hasPlaceholders: false,
                unsanitizable: false,
            )
        }
        guard let data = bodyFields.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        else {
            return BodySanitizeOutput(
                cleanedBodyFields: bodyFields,
                secrets: isInAppEdit ? nil : existingBodySecrets,
                didExtract: false,
                hasPlaceholders: false,
                unsanitizable: true,
            )
        }

        var extracted: [String: String] = [:]
        var didExtract = false
        var hasPlaceholders = false

        func walk(_ node: Any, path: [String], inCredentialSubtree: Bool) -> Any {
            if let dict = node as? [String: Any] {
                var result: [String: Any] = [:]
                for key in dict.keys.sorted() {
                    guard let value = dict[key] else { continue }
                    let childPath = path + [escapePathSegment(key)]
                    let joinedPath = childPath.joined(separator: ".")
                    let keyIsCred = inCredentialSubtree || isCredentialKey(key)
                    if let str = value as? String {
                        if str == secretPlaceholder {
                            hasPlaceholders = true
                            if let existing = existingBodySecrets?[joinedPath], !existing.isEmpty {
                                extracted[joinedPath] = existing
                            }
                            result[key] = str
                        } else if !str.isEmpty, keyIsCred || matchesKnownSecretValue(str, knownSecretValues: knownSecretValues) {
                            extracted[joinedPath] = str
                            result[key] = secretPlaceholder
                            didExtract = true
                            hasPlaceholders = true
                        } else {
                            result[key] = str
                        }
                    } else if value is [String: Any] || value is [Any] {
                        result[key] = walk(value, path: childPath, inCredentialSubtree: keyIsCred)
                    } else {
                        result[key] = value
                    }
                }
                return result
            }
            if let array = node as? [Any] {
                return array.enumerated().map { idx, element -> Any in
                    let childPath = path + ["[\(idx)]"]
                    let joinedPath = childPath.joined(separator: ".")
                    if let str = element as? String {
                        if str == secretPlaceholder {
                            hasPlaceholders = true
                            if let existing = existingBodySecrets?[joinedPath], !existing.isEmpty {
                                extracted[joinedPath] = existing
                            }
                            return str
                        } else if !str.isEmpty, inCredentialSubtree || matchesKnownSecretValue(str, knownSecretValues: knownSecretValues) {
                            extracted[joinedPath] = str
                            didExtract = true
                            hasPlaceholders = true
                            return secretPlaceholder
                        }
                        return str
                    } else if element is [String: Any] || element is [Any] {
                        return walk(element, path: childPath, inCredentialSubtree: inCredentialSubtree)
                    }
                    return element
                }
            }
            return node
        }

        let sanitizedRoot = walk(root, path: [], inCredentialSubtree: false)
        let finalBody: String
        if didExtract {
            if JSONSerialization.isValidJSONObject(sanitizedRoot),
               let encoded = try? JSONSerialization.data(withJSONObject: sanitizedRoot, options: [.sortedKeys, .withoutEscapingSlashes]),
               let text = String(data: encoded, encoding: .utf8)
            {
                finalBody = text
            } else {
                return BodySanitizeOutput(
                    cleanedBodyFields: bodyFields,
                    secrets: isInAppEdit ? nil : existingBodySecrets,
                    didExtract: false,
                    hasPlaceholders: hasPlaceholders,
                    unsanitizable: true,
                )
            }
        } else {
            finalBody = bodyFields
        }

        return BodySanitizeOutput(
            cleanedBodyFields: finalBody,
            secrets: extracted.isEmpty ? nil : extracted,
            didExtract: didExtract,
            hasPlaceholders: hasPlaceholders,
            unsanitizable: false,
        )
    }

    private static func bodyFieldsHasPlaintextSecrets(_ bodyFields: String, knownSecretValues: Set<String>) -> Bool {
        let trimmed = bodyFields.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard let data = bodyFields.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        else { return true }

        func inspect(_ node: Any, inCredentialSubtree: Bool) -> Bool {
            if let dict = node as? [String: Any] {
                for (key, value) in dict {
                    let keyIsCred = inCredentialSubtree || isCredentialKey(key)
                    if let str = value as? String {
                        guard !str.isEmpty, str != secretPlaceholder else { continue }
                        if keyIsCred || matchesKnownSecretValue(str, knownSecretValues: knownSecretValues) {
                            return true
                        }
                    } else if value is [String: Any] || value is [Any] {
                        if inspect(value, inCredentialSubtree: keyIsCred) { return true }
                    }
                }
                return false
            }
            if let array = node as? [Any] {
                for element in array {
                    if let str = element as? String {
                        guard !str.isEmpty, str != secretPlaceholder else { continue }
                        if inCredentialSubtree || matchesKnownSecretValue(str, knownSecretValues: knownSecretValues) {
                            return true
                        }
                    } else if element is [String: Any] || element is [Any] {
                        if inspect(element, inCredentialSubtree: inCredentialSubtree) { return true }
                    }
                }
                return false
            }
            return false
        }

        return inspect(root, inCredentialSubtree: false)
    }

    private static func restoreBodyFields(_ bodyFields: String, secrets: [String: String]?) -> String {
        guard let secrets, !secrets.isEmpty,
              !bodyFields.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = bodyFields.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        else { return bodyFields }

        var didModify = false

        func walk(_ node: Any, path: [String]) -> Any {
            if let dict = node as? [String: Any] {
                var result: [String: Any] = [:]
                for (key, value) in dict {
                    let childPath = path + [escapePathSegment(key)]
                    let joinedPath = childPath.joined(separator: ".")
                    if let str = value as? String, str == secretPlaceholder, let secretVal = secrets[joinedPath] {
                        didModify = true
                        result[key] = secretVal
                    } else if value is [String: Any] || value is [Any] {
                        result[key] = walk(value, path: childPath)
                    } else {
                        result[key] = value
                    }
                }
                return result
            }
            if let array = node as? [Any] {
                return array.enumerated().map { idx, element -> Any in
                    let childPath = path + ["[\(idx)]"]
                    let joinedPath = childPath.joined(separator: ".")
                    if let str = element as? String, str == secretPlaceholder, let secretVal = secrets[joinedPath] {
                        didModify = true
                        return secretVal
                    } else if element is [String: Any] || element is [Any] {
                        return walk(element, path: childPath)
                    }
                    return element
                }
            }
            return node
        }

        let restoredRoot = walk(root, path: [])
        guard didModify,
              JSONSerialization.isValidJSONObject(restoredRoot),
              let encoded = try? JSONSerialization.data(withJSONObject: restoredRoot, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: encoded, encoding: .utf8)
        else { return bodyFields }
        return text
    }
}

private extension String {
    var nilIfEmptyLocal: String? { isEmpty ? nil : self }
}

// MARK: - .fdmcp (Appendix A2)

/// XML PropertyList representation of `MCP/<objectId>.fdmcp` (appendix A2).
///
/// Carries all columns of `ModelContextServer` plus optional `modifiedMs` and optional `hasSecret`. In data-area
/// files, `header == ""`, `lastConnected == nil`, `connectionStatus == .disconnected`, and `removed == false` so
/// runtime connection state never triggers sync churn.
public struct MCPServerFile: SmallFilePayload {
    public static let kind: SmallFileKind = .mcp

    public var objectId: String
    public var deviceId: String
    public var name: String
    public var comment: String
    public var type: ModelContextServer.ServerType
    public var endpoint: String
    public var header: String
    public var timeout: Int
    public var isEnabled: Bool
    public var toolsEnabled: ModelContextServer.EnableCodable
    public var resourcesEnabled: ModelContextServer.EnableCodable
    public var templateEnabled: ModelContextServer.EnableCodable
    public var lastConnected: Date?
    public var connectionStatus: ModelContextServer.ConnectionStatus
    public var capabilities: StringArrayCodable
    public var removed: Bool
    public var creation: Date
    public var modified: Date
    public var modifiedMs: Int64?
    public var hasSecret: Bool?

    public var fileObjectId: String { objectId }
    public var effectiveModifiedMs: Int64 { modifiedMs ?? ConversationTimestamp.milliseconds(of: modified) }

    public enum CodingKeys: String, CodingKey {
        case objectId, deviceId, name, comment, type, endpoint, header, timeout, isEnabled
        case toolsEnabled, templateEnabled, resourcesEnabled, lastConnected, connectionStatus
        case capabilities, removed, creation, modified, modifiedMs, hasSecret
    }

    public init(
        objectId: String,
        deviceId: String,
        name: String = "",
        comment: String = "",
        type: ModelContextServer.ServerType = .http,
        endpoint: String = "",
        header: String = "",
        timeout: Int = 60,
        isEnabled: Bool = true,
        toolsEnabled: ModelContextServer.EnableCodable = .init(),
        resourcesEnabled: ModelContextServer.EnableCodable = .init(),
        templateEnabled: ModelContextServer.EnableCodable = .init(),
        lastConnected: Date? = nil,
        connectionStatus: ModelContextServer.ConnectionStatus = .disconnected,
        capabilities: StringArrayCodable = .init([]),
        removed: Bool = false,
        creation: Date = .now,
        modified: Date = .now,
        modifiedMs: Int64? = nil,
        hasSecret: Bool? = nil,
    ) {
        self.objectId = objectId
        self.deviceId = deviceId
        self.name = name
        self.comment = comment
        self.type = type
        self.endpoint = endpoint
        self.header = header
        self.timeout = timeout
        self.isEnabled = isEnabled
        self.toolsEnabled = toolsEnabled
        self.resourcesEnabled = resourcesEnabled
        self.templateEnabled = templateEnabled
        self.lastConnected = lastConnected
        self.connectionStatus = connectionStatus
        self.capabilities = capabilities
        self.removed = removed
        self.creation = creation
        self.modified = modified
        self.modifiedMs = modifiedMs ?? ConversationTimestamp.milliseconds(of: modified)
        self.hasSecret = hasSecret
    }

    /// Creates a `.fdmcp` record from `server`. Repairs an empty `objectId` before saving.
    /// When `stripSecrets` is true (data-area storage), strips `header`, `lastConnected`, `connectionStatus`, and `removed`.
    public init(
        server: ModelContextServer,
        modifiedMs: Int64? = nil,
        hasSecret: Bool? = nil,
        stripSecrets: Bool = true,
    ) {
        server.repairEmptyObjectIdIfNeeded()
        let expects = hasSecret ?? ModelContextServer.expectsSecret(header: server.header)
        self.init(
            objectId: server.objectId,
            deviceId: server.deviceId,
            name: server.name,
            comment: server.comment,
            type: server.type,
            endpoint: server.endpoint,
            header: stripSecrets ? "" : server.header,
            timeout: server.timeout,
            isEnabled: server.isEnabled,
            toolsEnabled: server.toolsEnabled,
            resourcesEnabled: server.resourcesEnabled,
            templateEnabled: server.templateEnabled,
            lastConnected: stripSecrets ? nil : server.lastConnected,
            connectionStatus: stripSecrets ? .disconnected : server.connectionStatus,
            capabilities: server.capabilities,
            removed: stripSecrets ? false : server.removed,
            creation: server.creation,
            modified: server.modified,
            modifiedMs: modifiedMs ?? ConversationTimestamp.milliseconds(of: server.modified),
            hasSecret: expects,
        )
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = try c.decode(String.self, forKey: .objectId)
        guard SmallFileKind.isValidObjectId(decodedId) else {
            throw DecodingError.dataCorruptedError(forKey: .objectId, in: c, debugDescription: "invalid or empty ModelContextServer objectId")
        }
        objectId = decodedId
        deviceId = try c.decodeOrDefault(.deviceId, default: Storage.deviceId)
        name = try c.decodeOrDefault(.name, default: "")
        comment = try c.decodeOrDefault(.comment, default: "")
        type = try c.decodeOrDefault(.type, default: .http)
        endpoint = try c.decodeOrDefault(.endpoint, default: "")
        header = try c.decodeOrDefault(.header, default: "")
        timeout = try c.decodeOrDefault(.timeout, default: 60)
        isEnabled = try c.decodeOrDefault(.isEnabled, default: true)
        toolsEnabled = try c.decodeOrDefault(.toolsEnabled, default: .init())
        resourcesEnabled = try c.decodeOrDefault(.resourcesEnabled, default: .init())
        templateEnabled = try c.decodeOrDefault(.templateEnabled, default: .init())
        lastConnected = try c.decodeIfPresent(Date.self, forKey: .lastConnected)
        connectionStatus = try c.decodeOrDefault(.connectionStatus, default: .disconnected)
        capabilities = try c.decodeOrDefault(.capabilities, default: .init([]))
        removed = try c.decodeOrDefault(.removed, default: false)
        creation = try c.decodeOrDefault(.creation, default: Date())
        modified = try c.decodeOrDefault(.modified, default: creation)
        modifiedMs = try c.decodeIfPresent(Int64.self, forKey: .modifiedMs)
        hasSecret = try c.decodeIfPresent(Bool.self, forKey: .hasSecret)
    }

    /// Direct hydration into a `ModelContextServer` without resetting `objectId`, `deviceId`, or timestamps.
    public func makeServer(
        header liveHeader: String? = nil,
        lastConnected runtimeLastConnected: Date? = nil,
        connectionStatus runtimeStatus: ModelContextServer.ConnectionStatus = .disconnected,
        capabilities runtimeCapabilities: StringArrayCodable? = nil,
    ) -> ModelContextServer {
        let server = ModelContextServer(
            name: name,
            comment: comment,
            type: type,
            endpoint: endpoint,
            header: liveHeader ?? header,
            timeout: timeout,
            isEnabled: isEnabled,
            toolsEnabled: toolsEnabled,
            resourcesEnabled: resourcesEnabled,
            templateEnabled: templateEnabled,
            lastConnected: runtimeLastConnected,
            connectionStatus: runtimeStatus,
            capabilities: runtimeCapabilities ?? capabilities,
        )
        server.objectId = objectId
        server.deviceId = deviceId
        server.creation = creation
        server.modified = modified
        server.removed = false
        return server
    }
}

// MARK: - .fdtemplate (Appendix A3)

/// XML PropertyList representation of `Templates/<objectId>.fdtemplate` (appendix A3).
///
/// Extends `ChatTemplate`'s 5 exported fields (`id`, `name`, `avatar`, `prompt`, `inheritApplicationPrompt`) with
/// optional `deviceId`, `sortIndex`, `creation`, `modified`, and `modifiedMs`. All 5 new fields are optional so legacy
/// `.fdtemplate` exports still decode cleanly.
public struct ChatTemplateFile: SmallFilePayload {
    public static let kind: SmallFileKind = .template

    public var id: UUID
    public var name: String
    public var avatar: Data
    public var prompt: String
    public var inheritApplicationPrompt: Bool
    public var deviceId: String?
    public var sortIndex: Int?
    public var creation: Date?
    public var modified: Date?
    public var modifiedMs: Int64?

    public var fileObjectId: String { id.uuidString }
    public var effectiveModifiedMs: Int64 {
        if let modifiedMs { return modifiedMs }
        if let modified { return ConversationTimestamp.milliseconds(of: modified) }
        if let creation { return ConversationTimestamp.milliseconds(of: creation) }
        return 0
    }

    public enum CodingKeys: String, CodingKey {
        case id, name, avatar, prompt, inheritApplicationPrompt
        case deviceId, sortIndex, creation, modified, modifiedMs
    }

    public init(
        id: UUID,
        name: String,
        avatar: Data,
        prompt: String,
        inheritApplicationPrompt: Bool,
        deviceId: String? = nil,
        sortIndex: Int? = nil,
        creation: Date? = nil,
        modified: Date? = nil,
        modifiedMs: Int64? = nil,
    ) {
        self.id = id
        self.name = name
        self.avatar = avatar
        self.prompt = prompt
        self.inheritApplicationPrompt = inheritApplicationPrompt
        self.deviceId = deviceId
        self.sortIndex = sortIndex
        self.creation = creation
        self.modified = modified
        self.modifiedMs = modifiedMs ?? modified.map { ConversationTimestamp.milliseconds(of: $0) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        avatar = try c.decode(Data.self, forKey: .avatar)
        prompt = try c.decode(String.self, forKey: .prompt)
        inheritApplicationPrompt = try c.decode(Bool.self, forKey: .inheritApplicationPrompt)
        deviceId = try c.decodeIfPresent(String.self, forKey: .deviceId)
        if c.contains(.sortIndex) {
            if let intValue = try? c.decode(Int.self, forKey: .sortIndex) {
                sortIndex = intValue
            } else {
                // A number that does not fit counts as no place in the order, it must not stop the app.
                sortIndex = try Int(exactly: c.decode(Double.self, forKey: .sortIndex).rounded())
            }
        } else {
            sortIndex = nil
        }
        creation = try c.decodeIfPresent(Date.self, forKey: .creation)
        modified = try c.decodeIfPresent(Date.self, forKey: .modified)
        modifiedMs = try c.decodeIfPresent(Int64.self, forKey: .modifiedMs)
    }
}
