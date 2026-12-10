import Foundation
import WCDBSwift

public final class Conversation: Identifiable, Codable, Equatable, Hashable, TableNamed, TableCodable, Updatable {
    public static let tableName: String = "Conversation"
    public var id: String { objectId }

    public package(set) var title: String = ""
    public package(set) var creation: Date = .now
    public package(set) var icon: Data = .init()
    public package(set) var isFavorite: Bool = false
    public package(set) var shouldAutoRename: Bool = true
    /// Deprecated: conversations use the global default model; kept for older devices.
    public package(set) var modelId: String? = nil
    public package(set) var objectId: String = UUID().uuidString
    public package(set) var deviceId: String = ""
    public package(set) var removed: Bool = false
    public package(set) var modified: Date = .init()

    public enum CodingKeys: String, CodingTableKey {
        public typealias Root = Conversation
        public static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(objectId, isNotNull: true, isUnique: true)
            BindColumnConstraint(deviceId, isNotNull: true)
            BindColumnConstraint(creation, isNotNull: true)
            BindColumnConstraint(modified, isNotNull: true)
            BindColumnConstraint(removed, isNotNull: false, defaultTo: false)
            BindColumnConstraint(title, isNotNull: true, defaultTo: "")
            BindColumnConstraint(icon, isNotNull: true, defaultTo: Data())
            BindColumnConstraint(isFavorite, isNotNull: true, defaultTo: false)
            BindColumnConstraint(shouldAutoRename, isNotNull: true, defaultTo: true)
            BindColumnConstraint(modelId, isNotNull: false, defaultTo: nil)
            BindIndex(creation, namedWith: "_creationIndex")
            BindIndex(modified, namedWith: "_modifiedIndex")
        }

        case objectId, deviceId, title, creation, icon, isFavorite, shouldAutoRename, modelId, removed, modified
    }

    public init(deviceId: String) { self.deviceId = deviceId }
    public func markModified(_ date: Date = .now) { modified = date }

    public static func == (lhs: Conversation, rhs: Conversation) -> Bool {
        lhs.objectId == rhs.objectId && lhs.deviceId == rhs.deviceId && lhs.title == rhs.title &&
            lhs.creation == rhs.creation && lhs.icon == rhs.icon && lhs.isFavorite == rhs.isFavorite &&
            lhs.shouldAutoRename == rhs.shouldAutoRename && lhs.modelId == rhs.modelId &&
            lhs.removed == rhs.removed && lhs.modified == rhs.modified
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combineAll(objectId, deviceId, title, creation, icon, isFavorite, shouldAutoRename, modelId, removed, modified)
    }
}
