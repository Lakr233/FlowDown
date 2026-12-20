import Foundation
import WCDBSwift

public struct StringArrayCodable: ColumnCodable, Equatable, Sendable {
    public let array: [String]

    public init(_ array: [String]) { self.array = array }

    public init?(with value: WCDBSwift.Value) {
        let data = Data(value.stringValue.utf8)
        guard let array = try? JSONDecoder().decode([String].self, from: data) else { return nil }
        self.array = array
    }

    public func archivedValue() -> WCDBSwift.Value {
        let data = (try? JSONEncoder().encode(array)) ?? Data()
        return .init(String(data: data, encoding: .utf8) ?? "[]")
    }

    public static var columnType: WCDBSwift.ColumnType { .text }
}

public final class ModelContextServer: Identifiable, Codable, Equatable, Hashable, TableNamed, TableCodable, Updatable {
    public static let tableName: String = "ModelContextServer"
    public var id: String { objectId }

    public package(set) var objectId: String = UUID().uuidString
    public package(set) var deviceId: String = Storage.deviceId
    public package(set) var name: String = ""
    public package(set) var comment: String = ""
    public package(set) var type: ServerType = .http
    public package(set) var endpoint: String = ""
    public package(set) var header: String = ""
    public package(set) var timeout: Int = 60
    public package(set) var isEnabled: Bool = true
    public package(set) var toolsEnabled: EnableCodable = .init()
    public package(set) var resourcesEnabled: EnableCodable = .init()
    public package(set) var templateEnabled: EnableCodable = .init()
    public package(set) var lastConnected: Date?
    public package(set) var connectionStatus: ConnectionStatus = .disconnected
    public package(set) var capabilities: StringArrayCodable = .init([])
    public package(set) var removed: Bool = false
    public package(set) var creation: Date = .now
    public package(set) var modified: Date = .now

    public enum CodingKeys: String, CodingTableKey {
        public typealias Root = ModelContextServer
        public static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(objectId, isNotNull: true, isUnique: true)
            BindColumnConstraint(deviceId, isNotNull: true)
            BindColumnConstraint(creation, isNotNull: true)
            BindColumnConstraint(modified, isNotNull: true)
            BindColumnConstraint(removed, isNotNull: false, defaultTo: false)
            BindColumnConstraint(name, isNotNull: true, defaultTo: "")
            BindColumnConstraint(comment, isNotNull: true, defaultTo: "")
            BindColumnConstraint(type, isNotNull: true, defaultTo: ServerType.http.rawValue)
            BindColumnConstraint(endpoint, isNotNull: true, defaultTo: "")
            BindColumnConstraint(header, isNotNull: true, defaultTo: "")
            BindColumnConstraint(timeout, isNotNull: true, defaultTo: 60)
            BindColumnConstraint(isEnabled, isNotNull: true, defaultTo: true)
            BindColumnConstraint(toolsEnabled, isNotNull: true, defaultTo: EnableCodable())
            BindColumnConstraint(resourcesEnabled, isNotNull: true, defaultTo: EnableCodable())
            BindColumnConstraint(templateEnabled, isNotNull: true, defaultTo: EnableCodable())
            BindColumnConstraint(lastConnected, isNotNull: false)
            BindColumnConstraint(connectionStatus, isNotNull: true, defaultTo: ConnectionStatus.disconnected.rawValue)
            BindColumnConstraint(capabilities, isNotNull: true, defaultTo: StringArrayCodable([]))
            BindIndex(creation, namedWith: "_creationIndex")
            BindIndex(modified, namedWith: "_modifiedIndex")
        }

        case objectId, deviceId, name, comment, type, endpoint, header, timeout, isEnabled
        case toolsEnabled, templateEnabled, resourcesEnabled, lastConnected, connectionStatus
        case capabilities, removed, creation, modified
    }

    public init(
        name: String = "",
        comment: String = "",
        type: ServerType = .http,
        endpoint: String = "",
        header: String = "",
        timeout: Int = 60,
        isEnabled: Bool = true,
        toolsEnabled: EnableCodable = .init(),
        resourcesEnabled: EnableCodable = .init(),
        templateEnabled: EnableCodable = .init(),
        lastConnected: Date? = nil,
        connectionStatus: ConnectionStatus = .disconnected,
        capabilities: StringArrayCodable = StringArrayCodable([]),
    ) {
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
    }

    convenience init(fromV1 old: ModelContextServerV1) {
        self.init(
            name: old.name, comment: old.comment, type: old.type, endpoint: old.endpoint, header: old.header,
            timeout: old.timeout, isEnabled: old.isEnabled, toolsEnabled: old.toolsEnabled,
            resourcesEnabled: old.resourcesEnabled, templateEnabled: old.templateEnabled,
            lastConnected: old.lastConnected, connectionStatus: old.connectionStatus, capabilities: old.capabilities,
        )
        objectId = old.id
    }

    public required init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        objectId = try c.decodeOrDefault(.objectId, default: UUID().uuidString)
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
        modified = try c.decodeOrDefault(.modified, default: Date())
    }

    /// Whether an MCP server with `header` expects a Keychain secret on another device.
    public static func expectsSecret(header: String) -> Bool {
        !header.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func repairEmptyObjectIdIfNeeded() {
        if objectId.isEmpty { objectId = UUID().uuidString }
    }

    /// Returns an independent copy of this MCP server, optionally overriding hydrated/runtime fields.
    public func clone(
        header overrideHeader: String? = nil,
        lastConnected overrideLastConnected: Date?? = nil,
        connectionStatus overrideStatus: ConnectionStatus? = nil,
        capabilities overrideCapabilities: StringArrayCodable? = nil,
    ) -> ModelContextServer {
        let copy = ModelContextServer(
            name: name,
            comment: comment,
            type: type,
            endpoint: endpoint,
            header: overrideHeader ?? header,
            timeout: timeout,
            isEnabled: isEnabled,
            toolsEnabled: toolsEnabled,
            resourcesEnabled: resourcesEnabled,
            templateEnabled: templateEnabled,
            lastConnected: overrideLastConnected ?? lastConnected,
            connectionStatus: overrideStatus ?? connectionStatus,
            capabilities: overrideCapabilities ?? capabilities,
        )
        copy.objectId = objectId
        copy.deviceId = deviceId
        copy.creation = creation
        copy.modified = modified
        copy.removed = removed
        return copy
    }

    public func markModified(_ date: Date = .now) { modified = date }
    public static func == (lhs: ModelContextServer, rhs: ModelContextServer) -> Bool { lhs.objectId == rhs.objectId }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    public static func decodeCompatible(from data: Data) throws -> ModelContextServer {
        let decoder = PropertyListDecoder()
        if let old = try? decoder.decode(ModelContextServerV1.self, from: data) {
            return ModelContextServer(fromV1: old)
        }
        return try decoder.decode(ModelContextServer.self, from: data)
    }

    public enum ServerType: String, Codable, ColumnCodable, Equatable, Sendable {
        case http
    }

    public enum ConnectionStatus: String, Codable, ColumnCodable, Equatable, Sendable {
        case disconnected, connecting, connected, failed
    }

    public struct EnableCodable: JSONBlobColumnCodable, Equatable, Sendable {
        public var value: [String: Bool] = [:]

        public init() { value = [:] }
        public init(value: [String: Bool]) { self.value = value }
    }
}
