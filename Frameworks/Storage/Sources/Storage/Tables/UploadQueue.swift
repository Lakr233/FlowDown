import Foundation
import WCDBSwift

package final class UploadQueue: Identifiable, Codable, TableNamed, TableCodable {
    package static let tableName: String = "UploadQueue"
    /// Upload attempts after which a queue entry is no longer retried.
    static let maxFailCount = 100

    package var id: Int64 = 0
    package var tableName: String = ""
    package var objectId: String = ""
    package var deviceId: String = ""
    package var creation: Date = .now
    package var modified: Date = .now
    package var changes: UploadQueue.Changes = .insert
    package var state: UploadQueue.State = .pending
    package var failCount: Int = 0
    package var realObject: (any Syncable)?

    package enum CodingKeys: String, CodingTableKey {
        package typealias Root = UploadQueue
        package static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(.id, isPrimary: true, isAutoIncrement: true)
            BindColumnConstraint(tableName, isNotNull: true)
            BindColumnConstraint(objectId, isNotNull: true)
            BindColumnConstraint(deviceId, isNotNull: true)
            BindColumnConstraint(creation, isNotNull: true)
            BindColumnConstraint(modified, isNotNull: true)
            BindColumnConstraint(changes, isNotNull: true)
            BindColumnConstraint(state, isNotNull: true)
            BindColumnConstraint(failCount, isNotNull: true)
            BindIndex(state, namedWith: "_stateIndex")
            BindIndex(tableName, state, namedWith: "_tableNameAndStateIndex")
            BindIndex(tableName, objectId, namedWith: "_tableNameANDObjectIdIndex")
        }

        case id, tableName, objectId, deviceId, creation, modified, changes, state, failCount
    }

    package var isAutoIncrement: Bool = true
    package var lastInsertedRowID: Int64 = .min

    package enum Changes: Int, Codable, Equatable, Int32ColumnEnum {
        case insert = 0, update = 1, delete = 2
    }

    package enum State: Int, Codable, Equatable, Int32ColumnEnum {
        case pending = 0, uploading = 1, finish = 2, failed = 3
    }

    package convenience init<T: Syncable>(source: T, changes: Changes) throws {
        self.init()
        objectId = source.objectId
        deviceId = source.deviceId
        tableName = T.tableName
        creation = source.creation
        modified = source.modified
        self.changes = changes
    }
}
