import Foundation
import WCDBSwift

public final class ConversationSummary: Identifiable, Codable, Equatable, Hashable, TableNamed, TableCodable, Updatable {
    public static let tableName: String = "ConversationSummary"
    static func objectId(forConversationID conversationId: String) -> String { "conversation-summary-\(conversationId)" }
    public var id: String { objectId }

    public package(set) var objectId: String = UUID().uuidString
    public package(set) var deviceId: String = ""
    public package(set) var conversationId: String = ""
    public package(set) var summary: String = ""
    public package(set) var topics: String = ""
    public package(set) var messageCount: Int = 0
    public package(set) var creation: Date = .now
    public package(set) var modified: Date = .now
    public package(set) var removed: Bool = false

    public enum CodingKeys: String, CodingTableKey {
        public typealias Root = ConversationSummary
        public static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(objectId, isNotNull: true, isUnique: true)
            BindColumnConstraint(deviceId, isNotNull: true)
            BindColumnConstraint(conversationId, isNotNull: true, isUnique: true)
            BindColumnConstraint(summary, isNotNull: true, defaultTo: "")
            BindColumnConstraint(topics, isNotNull: true, defaultTo: "")
            BindColumnConstraint(messageCount, isNotNull: true, defaultTo: 0)
            BindColumnConstraint(creation, isNotNull: true)
            BindColumnConstraint(modified, isNotNull: true)
            BindColumnConstraint(removed, isNotNull: false, defaultTo: false)
            BindIndex(creation, namedWith: "_creationIndex")
            BindIndex(modified, namedWith: "_modifiedIndex")
            BindIndex(conversationId, namedWith: "_conversationIdIndex")
        }

        case objectId, deviceId, conversationId, summary, topics, messageCount, creation, modified, removed
    }

    public init(deviceId: String, conversationId: String) {
        objectId = Self.objectId(forConversationID: conversationId)
        self.deviceId = deviceId
        self.conversationId = conversationId
    }

    public func markModified(_ date: Date = .now) { modified = date }

    public static func == (lhs: ConversationSummary, rhs: ConversationSummary) -> Bool {
        lhs.objectId == rhs.objectId && lhs.deviceId == rhs.deviceId && lhs.conversationId == rhs.conversationId &&
            lhs.summary == rhs.summary && lhs.topics == rhs.topics && lhs.messageCount == rhs.messageCount &&
            lhs.creation == rhs.creation && lhs.modified == rhs.modified && lhs.removed == rhs.removed
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combineAll(objectId, deviceId, conversationId, summary, topics, messageCount, creation, modified, removed)
    }
}
