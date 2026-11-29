//
//  DBMigration.swift
//  Storage
//
//  Created by KK on 2025/10/9.
//

import Foundation
import Logger
import WCDBSwift

private struct AttachmentTableSchema: TableCodable {
    var objectId: String = .init()
    var deviceId: String = .init()
    var messageId: String = .init()
    var data: Data = .init()
    var previewImageData: Data = .init()
    var imageRepresentation: Data = .init()
    var representedDocument: String = .init()
    var type: String = .init()
    var name: String = .init()
    var storageSuffix: String = .init()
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

        case objectId
        case deviceId
        case messageId
        case data
        case previewImageData
        case imageRepresentation
        case representedDocument
        case type
        case name
        case storageSuffix
        case removed
        case creation
        case modified
    }
}

private struct MessageTableSchema: TableCodable {
    var objectId: String = .init()
    var deviceId: String = .init()
    var conversationId: String = .init()
    var creation: Date = .now
    var role: String = Message.Role.system.rawValue
    var thinkingDuration: Double = 0
    var reasoningContent: String = .init()
    var isThinkingFold: Bool = false
    var document: String = .init()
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

        case objectId
        case deviceId
        case conversationId
        case creation
        case role
        case thinkingDuration
        case reasoningContent
        case isThinkingFold
        case document
        case documentNodes
        case webSearchStatus
        case toolStatus
        case removed
        case modified
        case metadata
    }
}

private func createUploadQueueTable(db: Database) throws {
    let columns: [ColumnDef] = [
        ColumnDef(with: Column(named: "id"), and: .integer64)
            .makePrimary(isAutoIncrement: true),
        ColumnDef(with: Column(named: "tableName"), and: .text)
            .makeNotNull(),
        ColumnDef(with: Column(named: "objectId"), and: .text)
            .makeNotNull(),
        ColumnDef(with: Column(named: "deviceId"), and: .text)
            .makeNotNull(),
        ColumnDef(with: Column(named: "creation"), and: .float)
            .makeNotNull(),
        ColumnDef(with: Column(named: "modified"), and: .float)
            .makeNotNull(),
        ColumnDef(with: Column(named: "changes"), and: .integer32)
            .makeNotNull()
            .makeDefault(to: UploadQueue.Changes.insert.rawValue),
        ColumnDef(with: Column(named: "state"), and: .integer32)
            .makeNotNull()
            .makeDefault(to: UploadQueue.State.pending.rawValue),
        ColumnDef(with: Column(named: "failCount"), and: .integer32)
            .makeNotNull()
            .makeDefault(to: 0),
    ]
    let statement = StatementCreateTable()
        .create(table: UploadQueue.tableName)
        .ifNotExists()
        .with(columns: columns)
    try db.exec(statement)

    let stateIndex = StatementCreateIndex()
        .create(index: "\(UploadQueue.tableName)_stateIndex")
        .ifNotExists()
        .on(table: UploadQueue.tableName)
        .indexesBy(Column(named: "state"))
    try db.exec(stateIndex)

    let tableNameAndStateIndex = StatementCreateIndex()
        .create(index: "\(UploadQueue.tableName)_tableNameAndStateIndex")
        .ifNotExists()
        .on(table: UploadQueue.tableName)
        .indexesBy(Column(named: "tableName"), Column(named: "state"))
    try db.exec(tableNameAndStateIndex)

    let tableNameAndObjectIdIndex = StatementCreateIndex()
        .create(index: "\(UploadQueue.tableName)_tableNameANDObjectIdIndex")
        .ifNotExists()
        .on(table: UploadQueue.tableName)
        .indexesBy(Column(named: "tableName"), Column(named: "objectId"))
    try db.exec(tableNameAndObjectIdIndex)
}

protocol DBMigration {
    var fromVersion: DBVersion { get }
    var toVersion: DBVersion { get }
    func migrate(db: Database) throws
}

extension DBMigration {
    /// 检查迁移是否合法：不允许跨多个版本
    var isSingleStep: Bool {
        toVersion.rawValue - fromVersion.rawValue == 1
    }
}

struct MigrationV0ToV1: DBMigration {
    let fromVersion: DBVersion = .Version0
    let toVersion: DBVersion = .Version1

    func migrate(db: Database) throws {
        let start = Date.now
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) begin")

        try db.create(table: AttachmentV1.tableName, of: AttachmentV1.self)
        try db.create(table: MessageV1.tableName, of: MessageV1.self)
        try db.create(table: ConversationV1.tableName, of: ConversationV1.self)

        try db.create(table: CloudModelV1.tableName, of: CloudModelV1.self)
        try db.create(table: ModelContextServerV1.tableName, of: ModelContextServerV1.self)
        try db.create(table: MemoryV1.tableName, of: MemoryV1.self)

        try db.exec(StatementPragma().pragma(.userVersion).to(toVersion.rawValue))

        let elapsed = Date.now.timeIntervalSince(start) * 1000.0
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) end elapsed \(Int(elapsed))ms")
    }
}

struct MigrationV1ToV2: DBMigration {
    let fromVersion: DBVersion = .Version1
    let toVersion: DBVersion = .Version2
    let deviceId: String
    let requiresDataMigration: Bool

    func migrate(db: Database) throws {
        let start = Date.now
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) begin")

        if requiresDataMigration {
            try performDataMigration(db: db)
        } else {
            try performSchemaMigration(db: db)
        }

        try db.exec(StatementPragma().pragma(.userVersion).to(toVersion.rawValue))

        if requiresDataMigration {
            // 初始化上传队列
            try initializeUploadQueue(db: db)
        }

        let elapsed = Date.now.timeIntervalSince(start) * 1000.0
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) end elapsed \(Int(elapsed))ms")

        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) end")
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
        // 重命名旧表
        let oldTableSuffix = "_old"
        let oldTables: [TableNamed.Type] = [
            CloudModelV1.self,
            ModelContextServerV1.self,
            MemoryV1.self,
            ConversationV1.self,
            MessageV1.self,
            AttachmentV1.self,
        ]

        var tableExists: [String: String] = [:]
        for table in oldTables {
            if try db.isTableExists(table.tableName) {
                let oldTableName = "\(table.tableName)\(oldTableSuffix)"
                let alter = StatementAlterTable().alter(table: table.tableName).rename(to: oldTableName)
                try db.exec(alter)
                Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) rename \(table.tableName) -> \(oldTableName)")
                tableExists[table.tableName] = oldTableName
            }
        }

        // 创建新表
        try performSchemaMigration(db: db)

        try db.run(transaction: { handle in
            if let oldTableName = tableExists[CloudModelV1.tableName] {
                let cloudModelCount = try migrateCloudModels(handle: handle, oldTableName: oldTableName)
                Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) cloudModels \(cloudModelCount)")
            }

            if let oldTableName = tableExists[ModelContextServerV1.tableName] {
                let modelContextServerCount = try migrateModelContextServers(handle: handle, oldTableName: oldTableName)
                Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) modelContextServers \(modelContextServerCount)")
            }

            if let oldTableName = tableExists[MemoryV1.tableName] {
                let memoryCount = try migrateMemorys(handle: handle, oldTableName: oldTableName)
                Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) memorys \(memoryCount)")
            }
        })

        var conversationsMap: [ConversationV1.ID: Conversation] = [:]
        var messagesMap: [MessageV1.ID: Message] = [:]

        // 迁移会话
        if let oldTableName = tableExists[ConversationV1.tableName] {
            try db.run(transaction: { handle in
                conversationsMap = try migrateConversations(handle: handle, oldTableName: oldTableName)
                guard !conversationsMap.isEmpty else {
                    return
                }
                Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) conversations \(conversationsMap.count)")
            })
        }

        // 迁移消息
        if let oldTableName = tableExists[MessageV1.tableName] {
            try db.run(transaction: { handle in
                messagesMap = try migrateMessages(
                    handle: handle,
                    conversationsMap: conversationsMap,
                    oldTableName: oldTableName
                )
                guard !messagesMap.isEmpty else {
                    return
                }
                Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) messages \(messagesMap.count)")
            })
        }

        // 迁移附件
        if let oldTableName = tableExists[AttachmentV1.tableName] {
            try db.run(transaction: { handle in
                let attachments = try migrateAttachments(
                    handle: handle,
                    messagesMap: messagesMap,
                    oldTableName: oldTableName
                )
                guard !attachments.isEmpty else {
                    return
                }
                Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) attachments \(attachments.count)")
            })
        }

        // 删除旧表
        for (_, oldTable) in tableExists {
            try db.drop(table: oldTable)
        }
    }

    private func migrateCloudModels(handle: Handle, oldTableName: String) throws -> Int {
        let cloudModels: [CloudModelV1] = try handle.getObjects(fromTable: oldTableName)
        guard !cloudModels.isEmpty else {
            return 0
        }

        var migrateCloudModels: [CloudModel] = []

        for cloudModel in cloudModels {
            let update = CloudModel(deviceId: deviceId)
            update.objectId = cloudModel.id
            update.model_identifier = cloudModel.model_identifier
            update.model_list_endpoint = cloudModel.model_list_endpoint
            update.creation = cloudModel.creation
            update.modified = cloudModel.creation
            update.endpoint = cloudModel.endpoint
            update.token = cloudModel.token
            update.headers = cloudModel.headers
            update.capabilities = cloudModel.capabilities
            update.context = cloudModel.context
            update.comment = cloudModel.comment

            migrateCloudModels.append(update)
        }

        guard !migrateCloudModels.isEmpty else {
            return 0
        }

        try handle.insertOrReplace(migrateCloudModels, intoTable: CloudModel.tableName)
        return migrateCloudModels.count
    }

    private func migrateModelContextServers(handle: Handle, oldTableName: String) throws -> Int {
        let mcss: [ModelContextServerV1] = try handle.getObjects(fromTable: oldTableName)
        guard !mcss.isEmpty else {
            return 0
        }

        var migrateMCSs: [ModelContextServer] = []
        for mcs in mcss {
            let update = ModelContextServer()
            update.objectId = mcs.id
            update.name = mcs.name
            update.comment = mcs.comment
            update.type = mcs.type
            update.endpoint = mcs.endpoint
            update.header = mcs.header
            update.timeout = mcs.timeout
            update.isEnabled = mcs.isEnabled
            update.toolsEnabled = mcs.toolsEnabled
            update.resourcesEnabled = mcs.resourcesEnabled
            update.templateEnabled = mcs.templateEnabled
            update.lastConnected = mcs.lastConnected
            update.connectionStatus = mcs.connectionStatus
            update.capabilities = mcs.capabilities

            migrateMCSs.append(update)
        }

        guard !migrateMCSs.isEmpty else {
            return 0
        }

        try handle.insertOrReplace(migrateMCSs, intoTable: ModelContextServer.tableName)
        return migrateMCSs.count
    }

    private func migrateMemorys(handle: Handle, oldTableName: String) throws -> Int {
        let memorys: [MemoryV1] = try handle.getObjects(fromTable: oldTableName)
        guard !memorys.isEmpty else {
            return 0
        }

        var migrateMemorys: [Memory] = []
        for memory in memorys {
            let update = Memory(deviceId: deviceId, content: memory.content, conversationId: memory.conversationId)
            update.objectId = memory.id
            update.creation = memory.timestamp
            update.modified = memory.timestamp

            migrateMemorys.append(update)
        }

        guard !migrateMemorys.isEmpty else {
            return 0
        }

        try handle.insertOrReplace(migrateMemorys, intoTable: Memory.tableName)
        return migrateMemorys.count
    }

    private func migrateConversations(
        handle: Handle,
        oldTableName: String
    ) throws -> [ConversationV1.ID: Conversation] {
        let conversations: [ConversationV1] = try handle.getObjects(fromTable: oldTableName)
        guard !conversations.isEmpty else {
            return [:]
        }

        var migrateConversations: [Conversation] = []
        var migrateConversationsMap: [ConversationV1.ID: Conversation] = [:]
        for conversation in conversations {
            let update = Conversation(deviceId: deviceId)
            update.title = conversation.title
            update.creation = conversation.creation
            update.modified = conversation.creation
            update.icon = conversation.icon
            update.isFavorite = conversation.isFavorite
            update.shouldAutoRename = conversation.shouldAutoRename
            update.modelId = conversation.modelId

            migrateConversations.append(update)
            migrateConversationsMap[conversation.id] = update
        }
        try handle.insertOrReplace(migrateConversations, intoTable: Conversation.tableName)
        return migrateConversationsMap
    }

    private func migrateMessages(
        handle: Handle,
        conversationsMap: [ConversationV1.ID: Conversation],
        oldTableName: String
    ) throws -> [MessageV1.ID: Message] {
        let messages: [MessageV1] = try handle.getObjects(fromTable: oldTableName)

        guard !messages.isEmpty else {
            return [:]
        }

        var migrateMessagess: [Message] = []
        var migrateMessagessMap: [MessageV1.ID: Message] = [:]

        for message in messages {
            guard let conv = conversationsMap[message.conversationId] else { continue }

            let update = Message(deviceId: deviceId)
            update.conversationId = conv.objectId
            update.creation = message.creation
            update.modified = message.creation
            update.role = message.role
            update.thinkingDuration = message.thinkingDuration
            update.reasoningContent = message.reasoningContent
            update.isThinkingFold = message.isThinkingFold
            update.document = message.document
            update.documentNodes = message.documentNodes
            update.webSearchStatus = message.webSearchStatus
            update.toolStatus = message.toolStatus

            migrateMessagess.append(update)
            migrateMessagessMap[message.id] = update
        }

        try handle.insertOrReplace(migrateMessagess, intoTable: Message.tableName)
        return migrateMessagessMap
    }

    private func migrateAttachments(
        handle: Handle,
        messagesMap: [MessageV1.ID: Message],
        oldTableName: String
    ) throws -> [Attachment] {
        let attachments: [AttachmentV1] = try handle.getObjects(fromTable: oldTableName)
        guard !attachments.isEmpty else {
            return []
        }

        let groupedAttachments = Dictionary(grouping: attachments, by: { $0.messageId })
            .mapValues { $0.sorted(by: { $0.id < $1.id }) }

        var migrateAttachment: [Attachment] = []
        for (messageId, sortedAttachments) in groupedAttachments {
            guard let message = messagesMap[messageId] else { continue }

            var createat = message.creation
            for attachment in sortedAttachments {
                let update = Attachment(deviceId: deviceId)
                update.messageId = message.objectId
                update.creation = createat
                update.modified = createat
                update.data = attachment.data
                update.previewImageData = attachment.previewImageData
                update.imageRepresentation = attachment.imageRepresentation
                update.representedDocument = attachment.representedDocument
                update.type = attachment.type
                update.name = attachment.name

                migrateAttachment.append(update)
                createat.addTimeInterval(0.1)
            }
        }

        guard !migrateAttachment.isEmpty else {
            return []
        }

        try handle.insertOrReplace(migrateAttachment, intoTable: Attachment.tableName)

        return migrateAttachment
    }

    /// 初始化上传队列
    private func initializeUploadQueue(db: Database) throws {
        let start = Date.now
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) initializeUploadQueue begin")

        let tables: [any (Syncable & SyncQueryable).Type] = [
            CloudModel.self,
            ModelContextServer.self,
            Conversation.self,
            Message.self,
            Attachment.self,
            Memory.self,
            ChatTemplateRecord.self,
        ]

        let row = try db.getRow(on: UploadQueue.Properties.id.max(), fromTable: UploadQueue.tableName)
        var startId = row[0].int64Value
        for table in tables {
            guard try db.isTableExists(table.tableName) else {
                Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) skip upload init for missing table \(table.tableName)")
                continue
            }
            startId = try initializeMigrationUploadQueue(table: table, db: db, startId: startId + 1)
        }

        let elapsed = Date.now.timeIntervalSince(start) * 1000.0
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) initializeUploadQueue end elapsed \(Int(elapsed))ms")
    }

    private func initializeMigrationUploadQueue<T: Syncable & SyncQueryable>(
        table _: T.Type,
        db: Database,
        startId: Int64
    ) throws -> Int64 {
        let batchSize = 500
        var lastObjectId: String?
        var lastCreation: Date?
        var innerStartId = startId
        var lastInsertedRowID = startId

        while true {
            var finish = false
            try db.run(transaction: { handle in
                // Page by (creation, objectId) so rows sharing a creation time are
                // each read exactly once, however many of them there are.
                let objects: [T] = if let lastObjectId, let lastCreation {
                    try handle.getObjects(
                        fromTable: T.tableName,
                        where:
                        T.SyncQuery.creation > lastCreation
                            || (T.SyncQuery.creation == lastCreation && T.SyncQuery.objectId > lastObjectId),
                        orderBy: [
                            T.SyncQuery.creation.order(.ascending),
                            T.SyncQuery.objectId.order(.ascending),
                        ],
                        limit: batchSize,
                    )
                } else {
                    try handle.getObjects(
                        fromTable: T.tableName,
                        orderBy: [
                            T.SyncQuery.creation.order(.ascending),
                            T.SyncQuery.objectId.order(.ascending),
                        ],
                        limit: batchSize,
                    )
                }

                guard !objects.isEmpty else {
                    finish = true
                    return
                }

                lastObjectId = objects.last?.objectId
                lastCreation = objects.last?.creation
                var queues: [UploadQueue] = []
                for object in objects {
                    let queue = try UploadQueue(source: object, changes: object.removed ? .delete : .insert)
                    queue.id = innerStartId
                    innerStartId += 1
                    queues.append(queue)
                }

                try handle.insert(queues, intoTable: UploadQueue.tableName)
                lastInsertedRowID = handle.lastInsertedRowID

                Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) firstMigrationUploadQueue \(T.tableName)  -> batch \(queues.count)")

                if objects.count < batchSize {
                    finish = true
                }
            })

            if finish {
                break
            }
        }

        return lastInsertedRowID
    }
}

struct MigrationV2ToV3: DBMigration {
    let fromVersion: DBVersion = .Version2
    let toVersion: DBVersion = .Version3

    func migrate(db: Database) throws {
        let start = Date.now
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) begin")
        // 增加了字段
        try db.create(table: Message.tableName, of: Message.self)

        // 调整了索引
        try createUploadQueueTable(db: db)

        try db.exec(StatementPragma().pragma(.userVersion).to(toVersion.rawValue))

        let elapsed = Date.now.timeIntervalSince(start) * 1000.0
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) end elapsed \(Int(elapsed))ms")
    }
}

struct MigrationV3ToV4: DBMigration {
    let fromVersion: DBVersion = .Version3
    let toVersion: DBVersion = .Version4

    func migrate(db: Database) throws {
        let start = Date.now
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) begin")

        // Add bodyFields column to CloudModel table
        try db.create(table: CloudModel.tableName, of: CloudModel.self)

        try db.exec(StatementPragma().pragma(.userVersion).to(toVersion.rawValue))

        let elapsed = Date.now.timeIntervalSince(start) * 1000.0
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) end elapsed \(Int(elapsed))ms")
    }
}

struct MigrationV4ToV5: DBMigration {
    let fromVersion: DBVersion = .Version4
    let toVersion: DBVersion = .Version5

    func migrate(db: Database) throws {
        let start = Date.now
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) begin")

        try db.create(table: ChatTemplateRecord.tableName, of: ChatTemplateRecord.self)

        try db.exec(StatementPragma().pragma(.userVersion).to(toVersion.rawValue))

        let elapsed = Date.now.timeIntervalSince(start) * 1000.0
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) end elapsed \(Int(elapsed))ms")
    }
}

struct MigrationV5ToV6: DBMigration {
    let fromVersion: DBVersion = .Version5
    let toVersion: DBVersion = .Version6

    func migrate(db: Database) throws {
        let start = Date.now
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) begin")

        try db.create(table: ConversationSummary.tableName, of: ConversationSummary.self)

        try db.exec(StatementPragma().pragma(.userVersion).to(toVersion.rawValue))

        let elapsed = Date.now.timeIntervalSince(start) * 1000.0
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) end elapsed \(Int(elapsed))ms")
    }
}

struct MigrationV6ToV7: DBMigration {
    let fromVersion: DBVersion = .Version6
    let toVersion: DBVersion = .Version7

    func migrate(db: Database) throws {
        let start = Date.now
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) begin")

        try db.create(table: SyncDeferredDeletion.tableName, of: SyncDeferredDeletion.self)

        try db.exec(StatementPragma().pragma(.userVersion).to(toVersion.rawValue))

        let elapsed = Date.now.timeIntervalSince(start) * 1000.0
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) end elapsed \(Int(elapsed))ms")
    }
}

/// Drops the table of the removed Memory feature, and everything that tracked its sync.
///
/// The memories on this device are deleted, not exported. Their records stay in iCloud for the
/// devices still on a version with Memory; this version neither uploads nor applies them
/// (`SyncEngine.retiredTables`). Every statement is idempotent, so a migration cut short runs
/// again on the next launch.
struct MigrationV7ToV8: DBMigration {
    let fromVersion: DBVersion = .Version7
    let toVersion: DBVersion = .Version8

    func migrate(db: Database) throws {
        let start = Date.now
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) begin")

        let tableName = Memory.tableName
        let recordNameSuffix = "\(UploadQueue.CKRecordIDSeparator)\(tableName)"

        try db.run(transaction: { handle in
            // A queued memory change would otherwise go out to iCloud, and a save with no row left
            // to read would empty the record that the older devices still use.
            try handle.delete(
                fromTable: UploadQueue.tableName,
                where: UploadQueue.Properties.tableName == tableName,
            )
            try handle.delete(
                fromTable: SyncMetadata.tableName,
                where: SyncMetadata.Properties.recordName.like("%\(recordNameSuffix)"),
            )
            try handle.delete(
                fromTable: SyncDeferredDeletion.tableName,
                where: SyncDeferredDeletion.Properties.tableName == tableName,
            )
            try handle.exec(StatementDropTable().drop(table: tableName).ifExists())
            try handle.exec(StatementPragma().pragma(.userVersion).to(toVersion.rawValue))
        })

        let elapsed = Date.now.timeIntervalSince(start) * 1000.0
        Logger.database.infoFile("[*] migrate version \(fromVersion.rawValue) -> \(toVersion.rawValue) end elapsed \(Int(elapsed))ms")
    }
}
