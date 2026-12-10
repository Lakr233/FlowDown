import Foundation
import MarkdownParser
import WCDBSwift

package final class AttachmentV1: Identifiable, Codable, TableNamed, TableCodable {
    package static let tableName: String = "Attachment"
    package var id: Int64 = 0
    package var messageId: MessageV1.ID = 0
    package var data: Data = .init()
    package var previewImageData: Data = .init()
    package var imageRepresentation: Data = .init()
    package var representedDocument: String = ""
    package var type: String = ""
    package var name: String = ""
    package var storageSuffix: String = ""
    package var objectIdentifier: String = ""
    package var isAutoIncrement: Bool = false
    package var lastInsertedRowID: Int64 = 0

    package enum CodingKeys: String, CodingTableKey {
        package typealias Root = AttachmentV1
        package static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(id, isPrimary: true, isAutoIncrement: true, isUnique: true)
            BindColumnConstraint(messageId, isNotNull: true, defaultTo: 0)
            BindColumnConstraint(data, isNotNull: true, defaultTo: Date(timeIntervalSince1970: 0))
            BindColumnConstraint(previewImageData, isNotNull: true, defaultTo: Data())
            BindColumnConstraint(representedDocument, isNotNull: true, defaultTo: "")
            BindColumnConstraint(type, isNotNull: true, defaultTo: "")
            BindColumnConstraint(name, isNotNull: true, defaultTo: "")
            BindColumnConstraint(storageSuffix, isNotNull: true, defaultTo: "")
            BindColumnConstraint(imageRepresentation, isNotNull: true, defaultTo: Data())
            BindColumnConstraint(objectIdentifier, isNotNull: true, defaultTo: "")
            BindForeginKey(
                messageId,
                foreignKey: ForeignKey().references(with: MessageV1.tableName).columns(MessageV1.CodingKeys.id).onDelete(.cascade),
            )
        }

        case id, messageId, data, previewImageData, imageRepresentation
        case representedDocument, type, name, storageSuffix, objectIdentifier
    }
}

package final class CloudModelV1: Identifiable, Codable, TableNamed, TableCodable {
    package static let tableName: String = "CloudModel"
    package var id: String = ""
    package var model_identifier: String = ""
    package var model_list_endpoint: String = ""
    package var creation: Date = .init()
    package var endpoint: String = ""
    package var token: String = ""
    package var headers: [String: String] = [:]
    package var capabilities: Set<ModelCapabilities> = []
    package var context: ModelContextLength = .short_8k
    package var temperature_preference: ModelTemperaturePreference = .inherit
    package var comment: String = ""

    package enum CodingKeys: String, CodingTableKey {
        package typealias Root = CloudModelV1
        package static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(id, isPrimary: true, isUnique: true, defaultTo: "")
            BindColumnConstraint(model_identifier, isNotNull: true, defaultTo: "")
            BindColumnConstraint(model_list_endpoint, isNotNull: true, defaultTo: "")
            BindColumnConstraint(creation, isNotNull: true, defaultTo: Date(timeIntervalSince1970: 0))
            BindColumnConstraint(endpoint, isNotNull: true, defaultTo: "")
            BindColumnConstraint(token, isNotNull: true, defaultTo: "")
            BindColumnConstraint(headers, isNotNull: true, defaultTo: [String: String]())
            BindColumnConstraint(capabilities, isNotNull: true, defaultTo: Set<ModelCapabilities>())
            BindColumnConstraint(context, isNotNull: true, defaultTo: ModelContextLength.short_8k)
            BindColumnConstraint(comment, isNotNull: true, defaultTo: "")
            BindColumnConstraint(temperature_preference, isNotNull: true, defaultTo: ModelTemperaturePreference.inherit)
        }

        case id, model_identifier, model_list_endpoint, creation, endpoint, token
        case headers, capabilities, context, comment, temperature_preference
    }

    package init(
        id: String = UUID().uuidString,
        model_identifier: String = "",
        model_list_endpoint: String = "$INFERENCE_ENDPOINT$/../../models",
        creation: Date = .init(),
        endpoint: String = "",
        token: String = "",
        headers: [String: String] = [:],
        context _: ModelContextLength = .medium_64k,
        capabilities: Set<ModelCapabilities> = [],
        comment: String = "",
        temperature_preference: ModelTemperaturePreference = .inherit,
    ) {
        self.id = id
        self.model_identifier = model_identifier
        self.model_list_endpoint = model_list_endpoint
        self.creation = creation
        self.endpoint = endpoint
        self.token = token
        self.headers = headers
        self.capabilities = capabilities
        self.comment = comment
        self.temperature_preference = temperature_preference
    }
}

package final class ConversationV1: Identifiable, Codable, TableNamed, TableCodable {
    package static let tableName: String = "Conversation"
    package var id: Int64 = 0
    package var title: String = ""
    package var creation: Date = .init()
    package var icon: Data = .init()
    package var isFavorite: Bool = false
    package var shouldAutoRename: Bool = true
    package var modelId: String? = nil
    package var isAutoIncrement: Bool = false
    package var lastInsertedRowID: Int64 = 0

    package enum CodingKeys: String, CodingTableKey {
        package typealias Root = ConversationV1
        package static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(id, isPrimary: true, isAutoIncrement: true, isUnique: true)
            BindColumnConstraint(title, isNotNull: true, defaultTo: "")
            BindColumnConstraint(creation, isNotNull: true, defaultTo: Date(timeIntervalSince1970: 0))
            BindColumnConstraint(icon, isNotNull: true, defaultTo: Data())
            BindColumnConstraint(isFavorite, isNotNull: true, defaultTo: false)
            BindColumnConstraint(shouldAutoRename, isNotNull: true, defaultTo: true)
            BindColumnConstraint(modelId, isNotNull: false, defaultTo: nil)
        }

        case id, title, creation, icon, isFavorite, shouldAutoRename, modelId
    }
}

package final class MemoryV1: Identifiable, Codable, TableNamed, TableCodable {
    package static let tableName: String = "Memory"
    package var id: String = UUID().uuidString
    package var content: String = ""
    package var timestamp: Date = .init()
    package var conversationId: String? = nil
    package var isAutoIncrement: Bool = false
    package var lastInsertedRowID: Int64 = 0

    package enum CodingKeys: String, CodingTableKey {
        package typealias Root = MemoryV1
        package static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(id, isPrimary: true, isUnique: true)
            BindColumnConstraint(content, isNotNull: true, defaultTo: "")
            BindColumnConstraint(timestamp, isNotNull: true, defaultTo: Date(timeIntervalSince1970: 0))
            BindColumnConstraint(conversationId, isNotNull: false, defaultTo: nil)
        }

        case id, content, timestamp, conversationId
    }

    package init() {}
    package init(content: String, conversationId: String? = nil) {
        self.content = content
        self.conversationId = conversationId
        timestamp = Date()
    }
}

package final class MessageV1: Identifiable, Codable, TableNamed, TableCodable {
    package static let tableName: String = "Message"
    package var id: Int64 = 0
    package var conversationId: ConversationV1.ID = 0
    package var creation: Date = .init()
    package var role: Message.Role = .system
    package var thinkingDuration: TimeInterval = 0
    package var reasoningContent: String = ""
    package var isThinkingFold: Bool = false
    package var document: String = ""
    package var documentNodes: [MarkdownBlockNode] = []
    package var webSearchStatus: Message.WebSearchStatus = .init()
    package var toolStatus: Message.ToolStatus = .init()
    package var isAutoIncrement: Bool = false
    package var lastInsertedRowID: Int64 = 0

    package enum CodingKeys: String, CodingTableKey {
        package typealias Root = MessageV1
        package static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(id, isPrimary: true, isAutoIncrement: true, isUnique: true)
            BindColumnConstraint(conversationId, isNotNull: true)
            BindColumnConstraint(creation, isNotNull: true, defaultTo: Date(timeIntervalSince1970: 0))
            BindColumnConstraint(role, isNotNull: true, defaultTo: Message.Role.system.rawValue)
            BindColumnConstraint(thinkingDuration, isNotNull: true, defaultTo: 0)
            BindColumnConstraint(reasoningContent, isNotNull: true, defaultTo: "")
            BindColumnConstraint(isThinkingFold, isNotNull: true, defaultTo: false)
            BindColumnConstraint(document, isNotNull: true, defaultTo: "")
            BindColumnConstraint(documentNodes, isNotNull: true, defaultTo: [MarkdownBlockNode]())
            BindColumnConstraint(webSearchStatus, isNotNull: true, defaultTo: Message.WebSearchStatus())
            BindColumnConstraint(toolStatus, isNotNull: true, defaultTo: Message.ToolStatus())
            BindForeginKey(
                conversationId,
                foreignKey: ForeignKey().references(with: ConversationV1.tableName).columns(ConversationV1.CodingKeys.id).onDelete(.cascade),
            )
        }

        case id, conversationId, creation, role, thinkingDuration, reasoningContent
        case isThinkingFold, document, documentNodes, webSearchStatus, toolStatus
    }
}

package final class ModelContextServerV1: Identifiable, Codable, TableNamed, TableCodable {
    package static let tableName: String = "ModelContextServer"
    package var id: String = UUID().uuidString
    package var name: String = ""
    package var comment: String = ""
    package var type: ModelContextServer.ServerType = .http
    package var endpoint: String = ""
    package var header: String = ""
    package var timeout: Int = 60
    package var isEnabled: Bool = true
    package var toolsEnabled: ModelContextServer.EnableCodable = .init()
    package var resourcesEnabled: ModelContextServer.EnableCodable = .init()
    package var templateEnabled: ModelContextServer.EnableCodable = .init()
    package var lastConnected: Date?
    package var connectionStatus: ModelContextServer.ConnectionStatus = .disconnected
    package var capabilities: StringArrayCodable = .init([])

    package enum CodingKeys: String, CodingTableKey {
        package typealias Root = ModelContextServerV1
        package static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(id, isPrimary: true, defaultTo: UUID().uuidString)
            BindColumnConstraint(name, isNotNull: true, defaultTo: "")
            BindColumnConstraint(comment, isNotNull: true, defaultTo: "")
            BindColumnConstraint(type, isNotNull: true, defaultTo: ModelContextServer.ServerType.http.rawValue)
            BindColumnConstraint(endpoint, isNotNull: true, defaultTo: "")
            BindColumnConstraint(header, isNotNull: true, defaultTo: "")
            BindColumnConstraint(timeout, isNotNull: true, defaultTo: 60)
            BindColumnConstraint(isEnabled, isNotNull: true, defaultTo: true)
            BindColumnConstraint(toolsEnabled, isNotNull: true, defaultTo: ModelContextServer.EnableCodable())
            BindColumnConstraint(resourcesEnabled, isNotNull: true, defaultTo: ModelContextServer.EnableCodable())
            BindColumnConstraint(templateEnabled, isNotNull: true, defaultTo: ModelContextServer.EnableCodable())
            BindColumnConstraint(lastConnected, isNotNull: false)
            BindColumnConstraint(connectionStatus, isNotNull: true, defaultTo: ModelContextServer.ConnectionStatus.disconnected.rawValue)
            BindColumnConstraint(capabilities, isNotNull: true, defaultTo: StringArrayCodable([]))
        }

        case id, name, comment, type, endpoint, header, timeout, isEnabled
        case toolsEnabled, templateEnabled, resourcesEnabled, lastConnected, connectionStatus, capabilities
    }
}
