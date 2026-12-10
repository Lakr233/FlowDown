import Foundation
import WCDBSwift

/// Retired Memory table kept only for V1->V2->V7->V8 migrations (`SyncEngine.retiredTables`).
final class Memory: Codable, TableNamed, TableCodable {
    static let tableName: String = "Memory"

    var objectId: String = UUID().uuidString
    var deviceId: String = ""
    var content: String = ""
    var creation: Date = .now
    var conversationId: String? = nil
    var removed: Bool = false
    var modified: Date = .now

    enum CodingKeys: String, CodingTableKey {
        typealias Root = Memory
        static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(objectId, isNotNull: true, isUnique: true)
            BindColumnConstraint(deviceId, isNotNull: true)
            BindColumnConstraint(creation, isNotNull: true)
            BindColumnConstraint(modified, isNotNull: true)
            BindColumnConstraint(removed, isNotNull: false, defaultTo: false)
            BindColumnConstraint(content, isNotNull: true, defaultTo: "")
            BindColumnConstraint(conversationId, isNotNull: false, defaultTo: nil)
            BindIndex(creation, namedWith: "_creationIndex")
            BindIndex(modified, namedWith: "_modifiedIndex")
            BindIndex(conversationId, namedWith: "_conversationIdIndex")
        }

        case objectId, deviceId, content, creation, conversationId, removed, modified
    }

    init(deviceId: String, content: String, conversationId: String? = nil) {
        self.deviceId = deviceId
        self.content = content
        self.conversationId = conversationId
    }

    func markModified(_ date: Date = .now) { modified = date }
}
