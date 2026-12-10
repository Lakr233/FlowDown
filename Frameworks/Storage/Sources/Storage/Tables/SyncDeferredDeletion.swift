import Foundation
import WCDBSwift

/// Remote deletions deferred by earlier versions while a Sync Scope group was off.
/// Drained on the next full fetch from a nil change token; never synced.
package final class SyncDeferredDeletion: Identifiable, Codable, TableNamed, TableCodable {
    package static let tableName: String = "SyncDeferredDeletion"
    package var id: String { recordName }

    package var tableName: String = ""
    package var recordName: String = ""

    package enum CodingKeys: String, CodingTableKey {
        package typealias Root = SyncDeferredDeletion
        package static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(tableName, isNotNull: true)
            BindColumnConstraint(recordName, isNotNull: true, isUnique: true)
            BindIndex(tableName, namedWith: "_tableNameIndex")
        }

        case tableName, recordName
    }

    package convenience init(tableName: String, recordName: String) {
        self.init()
        self.tableName = tableName
        self.recordName = recordName
    }
}
