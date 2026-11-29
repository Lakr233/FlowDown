//
//  Memory.swift
//  Storage
//
//  Created by Alan Ye on 8/14/25.
//

import Foundation
import WCDBSwift

/// The table of the removed Memory feature, kept only for the migrations that came before its removal.
///
/// `MigrationV1ToV2` still creates this table and copies the version 1 memories into it, and
/// `MigrationV7ToV8` drops it again, so nothing else reads or writes it. Earlier versions still
/// sync it: its records stay in iCloud for them, and this version ignores them
/// (`SyncEngine.retiredTables`).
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

        case objectId
        case deviceId
        case content
        case creation
        case conversationId

        case removed
        case modified
    }

    init(deviceId: String, content: String, conversationId: String? = nil) {
        self.deviceId = deviceId
        self.content = content
        self.conversationId = conversationId
    }

    func markModified(_ date: Date = .now) {
        modified = date
    }
}

/// `MigrationV1ToV2` queues the memories it copies for upload; `MigrationV7ToV8` drops those entries.
extension Memory: Syncable, SyncQueryable {
    static let SyncQuery: SyncQueryProperties = .init(objectId: Memory.Properties.objectId.asProperty(), creation: Memory.Properties.creation.asProperty(), modified: Memory.Properties.modified.asProperty(), removed: Memory.Properties.removed.asProperty())

    func encodePayload() throws -> Data {
        try Storage.encodePayloadSyncable(self)
    }

    static func decodePayload(_ data: Data) throws -> Self {
        try Storage.decodePayloadSyncable(Self.self, data)
    }
}
