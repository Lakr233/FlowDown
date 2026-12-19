import Foundation

/// The three small-file object kinds kept in a FlowDown 6.0 data area (mapping sections 1, 2.4, 2.6, 2.7, appendix A):
///
/// - `Models/<objectId>.fdmodel`
/// - `MCP/<objectId>.fdmcp`
/// - `Templates/<objectId>.fdtemplate`
///
/// Their deletion markers live beside conversation markers in `Deleted/<objectId>.<ext>`, where tombstones ALWAYS win.
public enum SmallFileKind: String, CaseIterable, Codable, Hashable, Sendable {
    case model
    case mcp
    case template

    public var folderName: String {
        switch self {
        case .model: DataAreaLayout.models
        case .mcp: DataAreaLayout.mcp
        case .template: DataAreaLayout.templates
        }
    }

    public var fileExtension: String {
        switch self {
        case .model: "fdmodel"
        case .mcp: "fdmcp"
        case .template: "fdtemplate"
        }
    }

    public func folderURL(in area: any DataArea) -> URL {
        switch self {
        case .model: area.modelsURL
        case .mcp: area.mcpURL
        case .template: area.templatesURL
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

    /// Extracts `<objectId>` from `<objectId>.<ext>` when the filename matches this kind and has a valid object id.
    public func parseFileName(_ name: String) -> String? {
        let suffix = "." + fileExtension
        guard name.count > suffix.count, name.lowercased().hasSuffix(suffix) else { return nil }
        let id = String(name.dropLast(suffix.count))
        return Self.isValidObjectId(id) ? id : nil
    }

    /// Parses a deletion marker name in `Deleted/` (`<objectId>.fdmodel | .fdmcp | .fdtemplate`).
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

/// Common interface of the three XML PropertyList small-file records (`.fdmodel`, `.fdmcp`, `.fdtemplate`).
public protocol SmallFilePayload: Codable, Equatable, Sendable {
    static var kind: SmallFileKind { get }
    var fileObjectId: String { get }
    var effectiveModifiedMs: Int64 { get }
    static func decode(from data: Data) throws -> Self
    func encode() throws -> Data
}

public extension SmallFilePayload {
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
    public func makeCloudModel(secret: ModelSecret? = nil) -> CloudModel {
        let model = CloudModel(
            deviceId: deviceId,
            objectId: objectId,
            model_identifier: model_identifier,
            model_list_endpoint: model_list_endpoint,
            creation: creation,
            endpoint: endpoint,
            token: secret?.token ?? token,
            headers: secret?.headers ?? headers,
            bodyFields: bodyFields,
            context: context,
            capabilities: capabilities,
            comment: comment,
            name: name,
            response_format: response_format,
        )
        model.modified = modified
        model.removed = false
        return model
    }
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
                sortIndex = Int((try c.decode(Double.self, forKey: .sortIndex)).rounded())
            }
        } else {
            sortIndex = nil
        }
        creation = try c.decodeIfPresent(Date.self, forKey: .creation)
        modified = try c.decodeIfPresent(Date.self, forKey: .modified)
        modifiedMs = try c.decodeIfPresent(Int64.self, forKey: .modifiedMs)
    }
}
