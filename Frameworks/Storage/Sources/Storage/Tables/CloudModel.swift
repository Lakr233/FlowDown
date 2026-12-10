import Foundation
import WCDBSwift

public final class CloudModel: Identifiable, Codable, Equatable, Hashable, TableNamed, TableCodable, Updatable {
    public static let tableName: String = "CloudModel"
    public var id: String { objectId }

    public package(set) var objectId: String = UUID().uuidString
    public package(set) var deviceId: String = Storage.deviceId
    public package(set) var model_identifier: String = ""
    public package(set) var model_list_endpoint: String = ""
    public package(set) var creation: Date = .now
    public package(set) var modified: Date = .now
    public package(set) var removed: Bool = false
    public package(set) var endpoint: String = ""
    public package(set) var token: String = ""
    public package(set) var headers: [String: String] = [:]
    public package(set) var bodyFields: String = ""
    public package(set) var capabilities: Set<ModelCapabilities> = []
    public package(set) var context: ModelContextLength = .short_8k

    /// Deprecated legacy column; temperature is now configured in `bodyFields`.
    package var temperature_preference: ModelTemperaturePreference = .inherit {
        didSet {
            assert(temperature_preference == .inherit)
            assert(oldValue == temperature_preference)
        }
    }

    public package(set) var response_format: CloudModel.ResponseFormat = .default
    public package(set) var comment: String = ""
    public package(set) var name: String = ""

    public enum CodingKeys: String, CodingTableKey {
        public typealias Root = CloudModel
        public static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(objectId, isNotNull: true, isUnique: true)
            BindColumnConstraint(deviceId, isNotNull: true)
            BindColumnConstraint(creation, isNotNull: true)
            BindColumnConstraint(modified, isNotNull: true)
            BindColumnConstraint(removed, isNotNull: false, defaultTo: false)
            BindColumnConstraint(model_identifier, isNotNull: true, defaultTo: "")
            BindColumnConstraint(model_list_endpoint, isNotNull: true, defaultTo: "")
            BindColumnConstraint(endpoint, isNotNull: true, defaultTo: "")
            BindColumnConstraint(token, isNotNull: true, defaultTo: "")
            BindColumnConstraint(headers, isNotNull: true, defaultTo: [String: String]())
            BindColumnConstraint(bodyFields, isNotNull: true, defaultTo: "")
            BindColumnConstraint(capabilities, isNotNull: true, defaultTo: Set<ModelCapabilities>())
            BindColumnConstraint(context, isNotNull: true, defaultTo: ModelContextLength.short_8k)
            BindColumnConstraint(comment, isNotNull: true, defaultTo: "")
            BindColumnConstraint(name, isNotNull: true, defaultTo: "")
            BindColumnConstraint(temperature_preference, isNotNull: false, defaultTo: ModelTemperaturePreference.inherit)
            BindColumnConstraint(response_format, isNotNull: true, defaultTo: CloudModel.ResponseFormat.default)
            BindIndex(creation, namedWith: "_creationIndex")
            BindIndex(modified, namedWith: "_modifiedIndex")
        }

        case objectId, deviceId, model_identifier, model_list_endpoint, creation, endpoint, token
        case headers, bodyFields, capabilities, context, response_format, comment, name
        case temperature_preference, removed, modified
    }

    public init(
        deviceId: String,
        objectId: String = UUID().uuidString,
        model_identifier: String = "",
        model_list_endpoint: String = "$INFERENCE_ENDPOINT$/../../models",
        creation: Date = .init(),
        endpoint: String = "",
        token: String = "",
        headers: [String: String] = ["HTTP-Referer": "https://flowdown.ai/", "X-Title": "FlowDown"],
        bodyFields: String = "",
        context: ModelContextLength = .medium_64k,
        capabilities: Set<ModelCapabilities> = [],
        comment: String = "",
        name: String = "",
        response_format: CloudModel.ResponseFormat = .default,
    ) {
        self.deviceId = deviceId
        self.objectId = objectId
        self.model_identifier = model_identifier
        self.model_list_endpoint = model_list_endpoint
        self.creation = creation
        modified = creation
        self.endpoint = endpoint
        self.token = token
        self.headers = headers
        self.bodyFields = bodyFields
        self.capabilities = capabilities
        self.comment = comment
        self.name = name
        self.context = context
        self.response_format = response_format
    }

    public required init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        objectId = try c.decodeOrDefault(.objectId, default: UUID().uuidString)
        deviceId = try c.decodeOrDefault(.deviceId, default: Storage.deviceId)
        model_identifier = try c.decodeOrDefault(.model_identifier, default: "")
        model_list_endpoint = try c.decodeOrDefault(.model_list_endpoint, default: "")
        creation = try c.decodeOrDefault(.creation, default: Date())
        modified = try c.decodeOrDefault(.modified, default: Date())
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
    }

    public func markModified(_ date: Date = .now) { modified = date }

    public static func == (lhs: CloudModel, rhs: CloudModel) -> Bool { lhs.hashValue == rhs.hashValue }

    public func hash(into hasher: inout Hasher) {
        hasher.combineAll(
            objectId, deviceId, model_identifier, model_list_endpoint, creation, modified,
            endpoint, token, headers, bodyFields, capabilities, context, response_format, comment, name, removed,
        )
    }
}

public extension CloudModel {
    enum ResponseFormat: String, CaseIterable, Codable, ColumnCodable {
        case chatCompletions
        case responses

        public static let `default`: CloudModel.ResponseFormat = .chatCompletions

        public init?(with value: WCDBSwift.Value) {
            self = Self(rawValue: value.stringValue) ?? .default
        }
    }
}
