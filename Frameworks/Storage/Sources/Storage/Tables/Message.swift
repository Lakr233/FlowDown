import Foundation
import MarkdownParser
import WCDBSwift

public final class Message: Identifiable, Codable, Equatable, Hashable, TableNamed, TableCodable, Updatable {
    public static let tableName: String = "Message"
    public var id: String { objectId }

    public package(set) var objectId: String = UUID().uuidString
    public package(set) var deviceId: String = ""
    public package(set) var conversationId: Conversation.ID = ""
    public package(set) var creation: Date = .now
    public package(set) var role: Role = .system
    public package(set) var thinkingDuration: TimeInterval = 0
    public package(set) var reasoningContent: String = ""
    public package(set) var isThinkingFold: Bool = false
    public package(set) var document: String = ""
    public package(set) var documentNodes: [MarkdownBlockNode] = []
    public package(set) var webSearchStatus: WebSearchStatus = .init()
    public package(set) var toolStatus: ToolStatus = .init()
    public package(set) var removed: Bool = false
    public package(set) var modified: Date = .now
    public package(set) var metadata: Data?

    public enum CodingKeys: String, CodingTableKey {
        public typealias Root = Message
        public static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(objectId, isNotNull: true, isUnique: true)
            BindColumnConstraint(deviceId, isNotNull: true)
            BindColumnConstraint(creation, isNotNull: true)
            BindColumnConstraint(modified, isNotNull: true)
            BindColumnConstraint(removed, isNotNull: false, defaultTo: false)
            BindColumnConstraint(conversationId, isNotNull: true)
            BindColumnConstraint(role, isNotNull: true, defaultTo: Role.system.rawValue)
            BindColumnConstraint(thinkingDuration, isNotNull: true, defaultTo: 0)
            BindColumnConstraint(reasoningContent, isNotNull: true, defaultTo: "")
            BindColumnConstraint(isThinkingFold, isNotNull: true, defaultTo: false)
            BindColumnConstraint(document, isNotNull: true, defaultTo: "")
            BindColumnConstraint(documentNodes, isNotNull: true, defaultTo: [MarkdownBlockNode]())
            BindColumnConstraint(webSearchStatus, isNotNull: true, defaultTo: WebSearchStatus())
            BindColumnConstraint(toolStatus, isNotNull: true, defaultTo: ToolStatus())
            BindColumnConstraint(metadata, isNotNull: false)
            BindIndex(creation, namedWith: "_creationIndex")
            BindIndex(modified, namedWith: "_modifiedIndex")
            BindIndex(conversationId, namedWith: "_conversationIdIndex")
        }

        case objectId, deviceId, conversationId, creation, role, thinkingDuration, reasoningContent
        case isThinkingFold, document, documentNodes, webSearchStatus, toolStatus, removed, modified, metadata
    }

    public init(deviceId: String) { self.deviceId = deviceId }

    public convenience init(deviceId: String, conversationId: Conversation.ID) {
        self.init(deviceId: deviceId)
        self.conversationId = conversationId
    }

    public func markModified(_ date: Date = .now) { modified = date }

    package func clearContentForExport() {
        document = ""
        documentNodes = []
        reasoningContent = ""
        webSearchStatus = .init()
        toolStatus = .init()
        metadata = nil
    }

    public static func == (lhs: Message, rhs: Message) -> Bool {
        lhs.objectId == rhs.objectId && lhs.deviceId == rhs.deviceId &&
            lhs.conversationId == rhs.conversationId && lhs.creation == rhs.creation &&
            lhs.role == rhs.role && lhs.thinkingDuration == rhs.thinkingDuration &&
            lhs.reasoningContent == rhs.reasoningContent && lhs.isThinkingFold == rhs.isThinkingFold &&
            lhs.document == rhs.document && lhs.webSearchStatus == rhs.webSearchStatus &&
            lhs.removed == rhs.removed && lhs.modified == rhs.modified
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combineAll(
            objectId, deviceId, conversationId, creation, role, thinkingDuration,
            reasoningContent, isThinkingFold, document, webSearchStatus, removed, modified,
        )
    }
}

public extension Message {
    enum Role: String, Codable, ColumnCodable, Sendable {
        case user
        /// Deprecated: attachments are now stored in the dedicated `Attachment` table.
        case userAttachmentHint
        case assistant
        case system
        case hint
        case webSearch
        case toolHint

        /// Supplement rows attached to a message; excludes `.toolHint` which holds persistent tool info.
        public var isSupplementKind: Bool {
            self == .userAttachmentHint || self == .hint || self == .webSearch
        }
    }

    struct WebSearchStatus: JSONBlobColumnCodable, Hashable, Sendable {
        public var id: UUID = .init()
        public var queries: [String] = []
        public var currentQuery: Int = 0
        public var currentQueryBeginDate: Date = .init(timeIntervalSince1970: 0)
        public var currentSource: Int = 0
        public var numberOfSource: Int = 0
        public var numberOfWebsites: Int = 0
        public var numberOfResults: Int = 0
        public var proccessProgress: Double = 0
        public var searchResults: [SearchResult] = []

        public struct SearchResult: Codable, Hashable, Sendable {
            public var title: String
            public var url: URL

            public init(title: String, url: URL) {
                self.title = title
                self.url = url
            }
        }

        public init() {}
    }

    struct ToolStatus: Identifiable, JSONBlobColumnCodable, Hashable, Sendable {
        public var id: UUID = .init()
        public var name: String = ""
        public var state: Int = 0
        public var message: String = ""

        public init(name: String = "", state: Int = 0, message: String = "") {
            self.name = name
            self.state = state
            self.message = message
        }
    }
}
