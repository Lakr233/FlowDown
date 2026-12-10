import Foundation
import Logger
import WCDBSwift

enum DBVersion: Int, CaseIterable {
    case Version0 = 0, Version1, Version2, Version3, Version4, Version5, Version6, Version7, Version8
    static var latest: DBVersion { allCases.last! }
}

// MARK: - macOS Dynamic WCDBSwift Table Schemas

private struct AttachmentTableSchema: TableCodable {
    var objectId: String = ""
    var deviceId: String = ""
    var messageId: String = ""
    var data: Data = .init()
    var previewImageData: Data = .init()
    var imageRepresentation: Data = .init()
    var representedDocument: String = ""
    var type: String = ""
    var name: String = ""
    var storageSuffix: String = ""
    var removed: Bool = false
    var creation: Date = .now
    var modified: Date = .now

    enum CodingKeys: String, CodingTableKey {
        typealias Root = AttachmentTableSchema
        static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(objectId, isNotNull: true, isUnique: true)
            BindColumnConstraint(deviceId, isNotNull: true)
            BindColumnConstraint(messageId, isNotNull: true, defaultTo: "")
            BindColumnConstraint(data, isNotNull: true, defaultTo: Data())
            BindColumnConstraint(previewImageData, isNotNull: true, defaultTo: Data())
            BindColumnConstraint(imageRepresentation, isNotNull: true, defaultTo: Data())
            BindColumnConstraint(representedDocument, isNotNull: true, defaultTo: "")
            BindColumnConstraint(type, isNotNull: true, defaultTo: "")
            BindColumnConstraint(name, isNotNull: true, defaultTo: "")
            BindColumnConstraint(storageSuffix, isNotNull: true, defaultTo: "")
            BindColumnConstraint(removed, isNotNull: false, defaultTo: false)
            BindColumnConstraint(creation, isNotNull: true)
            BindColumnConstraint(modified, isNotNull: true)
            BindIndex(creation, namedWith: "_creationIndex")
            BindIndex(modified, namedWith: "_modifiedIndex")
            BindIndex(messageId, namedWith: "_messageIdIndex")
        }

        case objectId, deviceId, messageId, data, previewImageData, imageRepresentation
        case representedDocument, type, name, storageSuffix, removed, creation, modified
    }
}

private struct MessageTableSchema: TableCodable {
    var objectId: String = ""
    var deviceId: String = ""
    var conversationId: String = ""
    var creation: Date = .now
    var role: String = Message.Role.system.rawValue
    var thinkingDuration: Double = 0
    var reasoningContent: String = ""
    var isThinkingFold: Bool = false
    var document: String = ""
    var documentNodes: Data = .init()
    var webSearchStatus: Data = .init()
    var toolStatus: Data = .init()
    var removed: Bool = false
    var modified: Date = .now
    var metadata: Data?

    enum CodingKeys: String, CodingTableKey {
        typealias Root = MessageTableSchema
        static let objectRelationalMapping = TableBinding(CodingKeys.self) {
            BindColumnConstraint(objectId, isNotNull: true, isUnique: true)
            BindColumnConstraint(deviceId, isNotNull: true)
            BindColumnConstraint(conversationId, isNotNull: true)
            BindColumnConstraint(creation, isNotNull: true)
            BindColumnConstraint(role, isNotNull: true, defaultTo: Message.Role.system.rawValue)
            BindColumnConstraint(thinkingDuration, isNotNull: true, defaultTo: 0)
            BindColumnConstraint(reasoningContent, isNotNull: true, defaultTo: "")
            BindColumnConstraint(isThinkingFold, isNotNull: true, defaultTo: false)
            BindColumnConstraint(document, isNotNull: true, defaultTo: "")
            BindColumnConstraint(documentNodes, isNotNull: true, defaultTo: Data())
            BindColumnConstraint(webSearchStatus, isNotNull: true, defaultTo: Data())
            BindColumnConstraint(toolStatus, isNotNull: true, defaultTo: Data())
            BindColumnConstraint(removed, isNotNull: false, defaultTo: false)
            BindColumnConstraint(modified, isNotNull: true)
            BindColumnConstraint(metadata, isNotNull: false)
            BindIndex(creation, namedWith: "_creationIndex")
            BindIndex(modified, namedWith: "_modifiedIndex")
            BindIndex(conversationId, namedWith: "_conversationIdIndex")
        }

        case objectId, deviceId, conversationId, creation, role, thinkingDuration, reasoningContent
        case isThinkingFold, document, documentNodes, webSearchStatus, toolStatus, removed, modified, metadata
    }
}

private func createUploadQueueTable(db: Database) throws {
    let columns: [ColumnDef] = [
        ColumnDef(with: Column(named: "id"), and: .integer64).makePrimary(isAutoIncrement: true),
        ColumnDef(with: Column(named: "tableName"), and: .text).makeNotNull(),
        ColumnDef(with: Column(named: "objectId"), and: .text).makeNotNull(),
        ColumnDef(with: Column(named: "deviceId"), and: .text).makeNotNull(),
        ColumnDef(with: Column(named: "creation"), and: .float).makeNotNull(),
        ColumnDef(with: Column(named: "modified"), and: .float).makeNotNull(),
        ColumnDef(with: Column(named: "changes"), and: .integer32).makeNotNull().makeDefault(to: UploadQueue.Changes.insert.rawValue),
        ColumnDef(with: Column(named: "state"), and: .integer32).makeNotNull().makeDefault(to: UploadQueue.State.pending.rawValue),
        ColumnDef(with: Column(named: "failCount"), and: .integer32).makeNotNull().makeDefault(to: 0),
    ]
    try db.exec(StatementCreateTable().create(table: UploadQueue.tableName).ifNotExists().with(columns: columns))

    for (suffix, columnNames) in [
        ("_stateIndex", ["state"]),
        ("_tableNameAndStateIndex", ["tableName", "state"]),
        ("_tableNameANDObjectIdIndex", ["tableName", "objectId"]),
    ] {
        let indexedColumns: [any IndexedColumnConvertible] = columnNames.map { Column(named: $0) }
        try db.exec(
            StatementCreateIndex().create(index: "\(UploadQueue.tableName)\(suffix)").ifNotExists()
                .on(table: UploadQueue.tableName).indexesBy(indexedColumns),
        )
    }
}

// MARK: - Migrations

protocol DBMigration {
    var fromVersion: DBVersion { get }
    var toVersion: DBVersion { get }
    func migrate(db: Database) throws
}

extension DBMigration {
    var isSingleStep: Bool { toVersion.rawValue - fromVersion.rawValue == 1 }

    func runTimed(db: Database, writeVersion: Bool = true, _ body: () throws -> Void) throws {
        try Storage.schemaSetupLock.withLock {
            let start = Date.now
            Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) begin")
            try body()
            if writeVersion { try db.exec(StatementPragma().pragma(.userVersion).to(toVersion.rawValue)) }
            Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) end elapsed \(Int(Date.now.timeIntervalSince(start) * 1000.0))ms")
        }
    }
}

enum DBMigrations {
    static func all(deviceId: String, includeV0ToV1: Bool, requiresDataMigration: Bool) -> [any DBMigration] {
        var list: [any DBMigration] = [
            MigrationV1ToV2(deviceId: deviceId, requiresDataMigration: requiresDataMigration),
            SchemaMigration(from: .Version2, to: .Version3) { db in
                try db.create(table: Message.tableName, of: Message.self)
                try createUploadQueueTable(db: db)
            },
            SchemaMigration(from: .Version3, to: .Version4) { db in
                try db.create(table: CloudModel.tableName, of: CloudModel.self)
            },
            MigrationV4ToV5(),
            MigrationV5ToV6(),
            SchemaMigration(from: .Version6, to: .Version7) { db in
                try db.create(table: SyncDeferredDeletion.tableName, of: SyncDeferredDeletion.self)
            },
            // Drops the retired Memory table and all local sync state referencing it.
            SchemaMigration(from: .Version7, to: .Version8, writeVersion: false) { db in
                let tableName = Memory.tableName
                let recordNameSuffix = "\(UploadQueue.CKRecordIDSeparator)\(tableName)"
                try db.run(transaction: { handle in
                    try handle.delete(fromTable: UploadQueue.tableName, where: UploadQueue.Properties.tableName == tableName)
                    try handle.delete(fromTable: SyncMetadata.tableName, where: SyncMetadata.Properties.recordName.like("%\(recordNameSuffix)"))
                    try handle.delete(fromTable: SyncDeferredDeletion.tableName, where: SyncDeferredDeletion.Properties.tableName == tableName)
                    try handle.exec(StatementDropTable().drop(table: tableName).ifExists())
                    try handle.exec(StatementPragma().pragma(.userVersion).to(DBVersion.Version8.rawValue))
                })
            },
        ]
        if includeV0ToV1 { list.insert(MigrationV0ToV1(), at: 0) }
        return list
    }
}

private struct SchemaMigration: DBMigration {
    let fromVersion: DBVersion
    let toVersion: DBVersion
    let writeVersion: Bool
    let body: (Database) throws -> Void

    init(from: DBVersion, to: DBVersion, writeVersion: Bool = true, _ body: @escaping (Database) throws -> Void) {
        fromVersion = from
        toVersion = to
        self.writeVersion = writeVersion
        self.body = body
    }

    func migrate(db: Database) throws { try runTimed(db: db, writeVersion: writeVersion) { try body(db) } }
}

struct MigrationV0ToV1: DBMigration {
    let fromVersion: DBVersion = .Version0
    let toVersion: DBVersion = .Version1

    func migrate(db: Database) throws {
        try runTimed(db: db) {
            try db.create(table: AttachmentV1.tableName, of: AttachmentV1.self)
            try db.create(table: MessageV1.tableName, of: MessageV1.self)
            try db.create(table: ConversationV1.tableName, of: ConversationV1.self)
            try db.create(table: CloudModelV1.tableName, of: CloudModelV1.self)
            try db.create(table: ModelContextServerV1.tableName, of: ModelContextServerV1.self)
            try db.create(table: MemoryV1.tableName, of: MemoryV1.self)
        }
    }
}

struct MigrationV4ToV5: DBMigration {
    let fromVersion: DBVersion = .Version4
    let toVersion: DBVersion = .Version5
    func migrate(db: Database) throws { try runTimed(db: db) { try db.create(table: ChatTemplateRecord.tableName, of: ChatTemplateRecord.self) } }
}

struct MigrationV5ToV6: DBMigration {
    let fromVersion: DBVersion = .Version5
    let toVersion: DBVersion = .Version6
    func migrate(db: Database) throws { try runTimed(db: db) { try db.create(table: ConversationSummary.tableName, of: ConversationSummary.self) } }
}

struct MigrationV1ToV2: DBMigration {
    let fromVersion: DBVersion = .Version1
    let toVersion: DBVersion = .Version2
    let deviceId: String
    let requiresDataMigration: Bool

    func migrate(db: Database) throws {
        try runTimed(db: db, writeVersion: false) {
            if requiresDataMigration { try performDataMigration(db: db) } else { try performSchemaMigration(db: db) }
            try db.exec(StatementPragma().pragma(.userVersion).to(toVersion.rawValue))
            if requiresDataMigration {
                let tables: [any Syncable.Type] = [
                    CloudModel.self, ModelContextServer.self, Conversation.self,
                    Message.self, Attachment.self, Memory.self, ChatTemplateRecord.self,
                ]
                try Storage.enqueueAllRows(for: tables, db: db)
            }
        }
    }

    private func performSchemaMigration(db: Database) throws {
        try db.create(table: Attachment.tableName, of: AttachmentTableSchema.self)
        try db.create(table: Message.tableName, of: MessageTableSchema.self)
        try db.create(table: Conversation.tableName, of: Conversation.self)
        try db.create(table: CloudModel.tableName, of: CloudModel.self)
        try db.create(table: ModelContextServer.tableName, of: ModelContextServer.self)
        try db.create(table: Memory.tableName, of: Memory.self)
        try db.create(table: SyncMetadata.tableName, of: SyncMetadata.self)
        try createUploadQueueTable(db: db)
    }

    private func performDataMigration(db: Database) throws {
        let oldTables: [any TableNamed.Type] = [
            CloudModelV1.self, ModelContextServerV1.self, MemoryV1.self,
            ConversationV1.self, MessageV1.self, AttachmentV1.self,
        ]
        var renamed: [String: String] = [:]
        for table in oldTables where try db.isTableExists(table.tableName) {
            let oldName = "\(table.tableName)_old"
            try db.exec(StatementAlterTable().alter(table: table.tableName).rename(to: oldName))
            renamed[table.tableName] = oldName
        }
        try performSchemaMigration(db: db)

        try db.run(transaction: { handle in
            if let old = renamed[CloudModelV1.tableName] {
                try migrateRows(handle, from: old, to: CloudModel.tableName) { (v1: CloudModelV1) -> CloudModel in
                    let item = CloudModel(deviceId: deviceId)
                    item.objectId = v1.id
                    item.model_identifier = v1.model_identifier
                    item.model_list_endpoint = v1.model_list_endpoint
                    item.creation = v1.creation
                    item.modified = v1.creation
                    item.endpoint = v1.endpoint
                    item.token = v1.token
                    item.headers = v1.headers
                    item.capabilities = v1.capabilities
                    item.context = v1.context
                    item.comment = v1.comment
                    return item
                }
            }
            if let old = renamed[ModelContextServerV1.tableName] {
                try migrateRows(handle, from: old, to: ModelContextServer.tableName) { (v1: ModelContextServerV1) in
                    ModelContextServer(fromV1: v1)
                }
            }
            if let old = renamed[MemoryV1.tableName] {
                try migrateRows(handle, from: old, to: Memory.tableName) { (v1: MemoryV1) -> Memory in
                    let item = Memory(deviceId: deviceId, content: v1.content, conversationId: v1.conversationId)
                    item.objectId = v1.id
                    item.creation = v1.timestamp
                    item.modified = v1.timestamp
                    return item
                }
            }
        })

        var conversationsMap: [ConversationV1.ID: Conversation] = [:]
        var messagesMap: [MessageV1.ID: Message] = [:]

        if let old = renamed[ConversationV1.tableName] {
            try db.run(transaction: { handle in
                try migrateRows(handle, from: old, to: Conversation.tableName) { (v1: ConversationV1) -> Conversation in
                    let item = Conversation(deviceId: deviceId)
                    item.title = v1.title
                    item.creation = v1.creation
                    item.modified = v1.creation
                    item.icon = v1.icon
                    item.isFavorite = v1.isFavorite
                    item.shouldAutoRename = v1.shouldAutoRename
                    item.modelId = v1.modelId
                    conversationsMap[v1.id] = item
                    return item
                }
            })
        }

        if let old = renamed[MessageV1.tableName] {
            try db.run(transaction: { handle in
                try migrateRows(handle, from: old, to: Message.tableName) { (v1: MessageV1) -> Message? in
                    guard let conv = conversationsMap[v1.conversationId] else { return nil }
                    let item = Message(deviceId: deviceId)
                    item.conversationId = conv.objectId
                    item.creation = v1.creation
                    item.modified = v1.creation
                    item.role = v1.role
                    item.thinkingDuration = v1.thinkingDuration
                    item.reasoningContent = v1.reasoningContent
                    item.isThinkingFold = v1.isThinkingFold
                    item.document = v1.document
                    item.documentNodes = v1.documentNodes
                    item.webSearchStatus = v1.webSearchStatus
                    item.toolStatus = v1.toolStatus
                    messagesMap[v1.id] = item
                    return item
                }
            })
        }

        if let old = renamed[AttachmentV1.tableName] {
            try db.run(transaction: { handle in
                let rows: [AttachmentV1] = try handle.getObjects(fromTable: old)
                guard !rows.isEmpty else { return }
                let grouped = Dictionary(grouping: rows, by: \.messageId).mapValues { $0.sorted { $0.id < $1.id } }
                var migrated: [Attachment] = []
                for (messageId, sortedAttachments) in grouped {
                    guard let message = messagesMap[messageId] else { continue }
                    var createdAt = message.creation
                    for v1 in sortedAttachments {
                        let item = Attachment(deviceId: deviceId)
                        item.messageId = message.objectId
                        item.creation = createdAt
                        item.modified = createdAt
                        item.data = v1.data
                        item.previewImageData = v1.previewImageData
                        item.imageRepresentation = v1.imageRepresentation
                        item.representedDocument = v1.representedDocument
                        item.type = v1.type
                        item.name = v1.name
                        migrated.append(item)
                        createdAt.addTimeInterval(0.1)
                    }
                }
                if !migrated.isEmpty { try handle.insertOrReplace(migrated, intoTable: Attachment.tableName) }
            })
        }

        for oldTable in renamed.values { try db.drop(table: oldTable) }
    }

    private func migrateRows<Old: TableDecodable, New: TableEncodable>(
        _ handle: Handle,
        from oldTable: String,
        to newTable: String,
        transform: (Old) -> New?,
    ) throws {
        let rows: [Old] = try handle.getObjects(fromTable: oldTable)
        let migrated = rows.compactMap(transform)
        if !migrated.isEmpty { try handle.insertOrReplace(migrated, intoTable: newTable) }
    }
}
