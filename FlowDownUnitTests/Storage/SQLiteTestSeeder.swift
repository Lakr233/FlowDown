import Foundation
import SQLite3
@testable import Storage
import class Storage.Attachment

/// Pure-system-`SQLite3` fixture builder for legacy FlowDown 5.x (`Objects.db`) databases in `FlowDownUnitTests`.
/// Writes exact V8 / V4 / V3 / V2 / V1 schemas and rows using the exact SQLite wire encoding that FlowDown 5.x used,
/// with zero third-party database dependencies.
final class SQLiteTestSeeder {
    enum SchemaVersion: Int {
        case v1 = 1
        case v2 = 2
        case v3 = 3
        case v4 = 4
        case v8 = 8
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    let databaseDir: URL
    let databaseLocation: URL
    private var db: OpaquePointer?

    init(databaseDir: URL, version: SchemaVersion = .v8) throws {
        self.databaseDir = databaseDir
        self.databaseLocation = databaseDir.appendingPathComponent("database.db", isDirectory: false)
        try FileManager.default.createDirectory(at: databaseDir, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(databaseLocation.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close_v2(handle) }
            throw Failure(description: "open \(databaseLocation.path): \(msg)")
        }
        db = handle
        sqlite3_busy_timeout(handle, 5000)

        try createSchema(version: version)
    }

    deinit {
        close()
    }

    func close() {
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
    }

    /// Checkpoints any WAL frames into `database.db`, switches to DELETE journal mode, and closes the seeder handle.
    func checkpointAndClose() throws {
        try exec("PRAGMA wal_checkpoint(TRUNCATE)")
        try exec("PRAGMA journal_mode = DELETE")
        close()
    }

    func makeReader() -> LegacySQLiteReader {
        LegacySQLiteReader(databaseDir: databaseDir)
    }

    func exec(_ sql: String) throws {
        guard let db else { throw Failure(description: "database already closed") }
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let err { sqlite3_free(err) }
            throw Failure(description: "\(sql): \(msg)")
        }
    }

    func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try body()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    // MARK: - Schema Creation

    private func createSchema(version: SchemaVersion) throws {
        switch version {
        case .v1:
            try exec("""
            CREATE TABLE IF NOT EXISTS Conversation (
                id INTEGER PRIMARY KEY AUTOINCREMENT UNIQUE,
                title TEXT NOT NULL DEFAULT '',
                creation REAL NOT NULL DEFAULT 0,
                icon BLOB NOT NULL DEFAULT X'',
                isFavorite INTEGER NOT NULL DEFAULT 0,
                shouldAutoRename INTEGER NOT NULL DEFAULT 1,
                modelId TEXT
            );
            CREATE TABLE IF NOT EXISTS Message (
                id INTEGER PRIMARY KEY AUTOINCREMENT UNIQUE,
                conversationId INTEGER NOT NULL,
                creation REAL NOT NULL DEFAULT 0,
                role TEXT NOT NULL DEFAULT 'system',
                thinkingDuration REAL NOT NULL DEFAULT 0,
                reasoningContent TEXT NOT NULL DEFAULT '',
                isThinkingFold INTEGER NOT NULL DEFAULT 0,
                document TEXT NOT NULL DEFAULT '',
                documentNodes BLOB NOT NULL DEFAULT X'',
                webSearchStatus BLOB NOT NULL DEFAULT X'',
                toolStatus BLOB NOT NULL DEFAULT X''
            );
            CREATE TABLE IF NOT EXISTS Attachment (
                id INTEGER PRIMARY KEY AUTOINCREMENT UNIQUE,
                messageId INTEGER NOT NULL DEFAULT 0,
                data BLOB NOT NULL DEFAULT X'',
                previewImageData BLOB NOT NULL DEFAULT X'',
                imageRepresentation BLOB NOT NULL DEFAULT X'',
                representedDocument TEXT NOT NULL DEFAULT '',
                type TEXT NOT NULL DEFAULT '',
                name TEXT NOT NULL DEFAULT '',
                storageSuffix TEXT NOT NULL DEFAULT '',
                objectIdentifier TEXT NOT NULL DEFAULT ''
            );
            CREATE TABLE IF NOT EXISTS CloudModel (
                id TEXT PRIMARY KEY UNIQUE DEFAULT '',
                model_identifier TEXT NOT NULL DEFAULT '',
                model_list_endpoint TEXT NOT NULL DEFAULT '',
                creation REAL NOT NULL DEFAULT 0,
                endpoint TEXT NOT NULL DEFAULT '',
                token TEXT NOT NULL DEFAULT '',
                headers BLOB NOT NULL DEFAULT X'',
                capabilities BLOB NOT NULL DEFAULT X'',
                context INTEGER NOT NULL DEFAULT 8000,
                comment TEXT NOT NULL DEFAULT '',
                temperature_preference TEXT NOT NULL DEFAULT 'inherit'
            );
            CREATE TABLE IF NOT EXISTS ModelContextServer (
                id TEXT PRIMARY KEY DEFAULT '',
                name TEXT NOT NULL DEFAULT '',
                comment TEXT NOT NULL DEFAULT '',
                type TEXT NOT NULL DEFAULT 'http',
                endpoint TEXT NOT NULL DEFAULT '',
                header TEXT NOT NULL DEFAULT '',
                timeout INTEGER NOT NULL DEFAULT 60,
                isEnabled INTEGER NOT NULL DEFAULT 1,
                toolsEnabled BLOB NOT NULL DEFAULT X'',
                templateEnabled BLOB NOT NULL DEFAULT X'',
                resourcesEnabled BLOB NOT NULL DEFAULT X'',
                lastConnected REAL,
                connectionStatus TEXT NOT NULL DEFAULT 'disconnected',
                capabilities TEXT NOT NULL DEFAULT '[]'
            );
            CREATE TABLE IF NOT EXISTS Memory (
                id TEXT PRIMARY KEY UNIQUE,
                content TEXT NOT NULL DEFAULT '',
                timestamp REAL NOT NULL DEFAULT 0,
                conversationId TEXT
            );
            PRAGMA user_version = 1;
            """)
        case .v2, .v3, .v4, .v8:
            let messageMetadataCol = version.rawValue >= 3 ? ", metadata BLOB" : ""
            let cloudModelExtraCols = version.rawValue >= 4
                ? ", bodyFields TEXT NOT NULL DEFAULT '', response_format TEXT NOT NULL DEFAULT 'chatCompletions', name TEXT NOT NULL DEFAULT ''"
                : ""
            try exec("""
            CREATE TABLE IF NOT EXISTS Conversation (
                objectId TEXT NOT NULL UNIQUE,
                deviceId TEXT NOT NULL,
                title TEXT NOT NULL DEFAULT '',
                creation REAL NOT NULL,
                icon BLOB NOT NULL DEFAULT X'',
                isFavorite INTEGER NOT NULL DEFAULT 0,
                shouldAutoRename INTEGER NOT NULL DEFAULT 1,
                modelId TEXT,
                removed INTEGER DEFAULT 0,
                modified REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS Message (
                objectId TEXT NOT NULL UNIQUE,
                deviceId TEXT NOT NULL,
                conversationId TEXT NOT NULL,
                creation REAL NOT NULL,
                role TEXT NOT NULL DEFAULT 'system',
                thinkingDuration REAL NOT NULL DEFAULT 0,
                reasoningContent TEXT NOT NULL DEFAULT '',
                isThinkingFold INTEGER NOT NULL DEFAULT 0,
                document TEXT NOT NULL DEFAULT '',
                documentNodes BLOB NOT NULL DEFAULT X'',
                webSearchStatus BLOB NOT NULL DEFAULT X'',
                toolStatus BLOB NOT NULL DEFAULT X'',
                removed INTEGER DEFAULT 0,
                modified REAL NOT NULL\(messageMetadataCol)
            );
            CREATE TABLE IF NOT EXISTS Attachment (
                objectId TEXT NOT NULL UNIQUE,
                deviceId TEXT NOT NULL,
                messageId TEXT NOT NULL DEFAULT '',
                data BLOB NOT NULL DEFAULT X'',
                previewImageData BLOB NOT NULL DEFAULT X'',
                imageRepresentation BLOB NOT NULL DEFAULT X'',
                representedDocument TEXT NOT NULL DEFAULT '',
                type TEXT NOT NULL DEFAULT '',
                name TEXT NOT NULL DEFAULT '',
                storageSuffix TEXT NOT NULL DEFAULT '',
                removed INTEGER DEFAULT 0,
                creation REAL NOT NULL,
                modified REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS CloudModel (
                objectId TEXT NOT NULL UNIQUE,
                deviceId TEXT NOT NULL,
                model_identifier TEXT NOT NULL DEFAULT '',
                model_list_endpoint TEXT NOT NULL DEFAULT '',
                creation REAL NOT NULL,
                endpoint TEXT NOT NULL DEFAULT '',
                token TEXT NOT NULL DEFAULT '',
                headers BLOB NOT NULL DEFAULT X'',
                capabilities BLOB NOT NULL DEFAULT X'',
                context INTEGER NOT NULL DEFAULT 8000,
                comment TEXT NOT NULL DEFAULT '',
                temperature_preference TEXT DEFAULT 'inherit',
                removed INTEGER DEFAULT 0,
                modified REAL NOT NULL\(cloudModelExtraCols)
            );
            CREATE TABLE IF NOT EXISTS ModelContextServer (
                objectId TEXT NOT NULL UNIQUE,
                deviceId TEXT NOT NULL,
                name TEXT NOT NULL DEFAULT '',
                comment TEXT NOT NULL DEFAULT '',
                type TEXT NOT NULL DEFAULT 'http',
                endpoint TEXT NOT NULL DEFAULT '',
                header TEXT NOT NULL DEFAULT '',
                timeout INTEGER NOT NULL DEFAULT 60,
                isEnabled INTEGER NOT NULL DEFAULT 1,
                toolsEnabled BLOB NOT NULL DEFAULT X'',
                templateEnabled BLOB NOT NULL DEFAULT X'',
                resourcesEnabled BLOB NOT NULL DEFAULT X'',
                lastConnected REAL,
                connectionStatus TEXT NOT NULL DEFAULT 'disconnected',
                capabilities TEXT NOT NULL DEFAULT '[]',
                removed INTEGER DEFAULT 0,
                creation REAL NOT NULL,
                modified REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS SyncMetadata (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL DEFAULT '',
                data BLOB,
                modified REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS UploadQueue (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                tableName TEXT NOT NULL,
                objectId TEXT NOT NULL,
                deviceId TEXT NOT NULL,
                creation REAL NOT NULL,
                modified REAL NOT NULL,
                changes INTEGER NOT NULL DEFAULT 0,
                state INTEGER NOT NULL DEFAULT 0,
                failCount INTEGER NOT NULL DEFAULT 0
            );
            """)
            if version == .v8 {
                try exec("""
                CREATE TABLE IF NOT EXISTS ChatTemplate (
                    objectId TEXT NOT NULL UNIQUE,
                    deviceId TEXT NOT NULL,
                    name TEXT NOT NULL DEFAULT '',
                    avatar BLOB NOT NULL DEFAULT X'',
                    prompt TEXT NOT NULL DEFAULT '',
                    inheritApplicationPrompt INTEGER NOT NULL DEFAULT 1,
                    sortIndex REAL NOT NULL DEFAULT 0,
                    creation REAL NOT NULL,
                    modified REAL NOT NULL,
                    removed INTEGER DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS ConversationSummary (
                    objectId TEXT NOT NULL UNIQUE,
                    deviceId TEXT NOT NULL,
                    conversationId TEXT NOT NULL,
                    summary TEXT NOT NULL DEFAULT '',
                    modelIdentifier TEXT NOT NULL DEFAULT '',
                    messageCount INTEGER NOT NULL DEFAULT 0,
                    creation REAL NOT NULL,
                    modified REAL NOT NULL,
                    removed INTEGER DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS SyncDeferredDeletion (
                    tableName TEXT NOT NULL,
                    recordName TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS _message_conversationId_idx ON Message(conversationId);
                CREATE INDEX IF NOT EXISTS _attachment_messageId_idx ON Attachment(messageId);
                PRAGMA user_version = 8;
                """)
            } else {
                try exec("""
                CREATE TABLE IF NOT EXISTS Memory (
                    objectId TEXT NOT NULL UNIQUE,
                    deviceId TEXT NOT NULL,
                    content TEXT NOT NULL DEFAULT '',
                    timestamp REAL NOT NULL,
                    conversationId TEXT,
                    removed INTEGER DEFAULT 0,
                    creation REAL NOT NULL,
                    modified REAL NOT NULL
                );
                PRAGMA user_version = \(version.rawValue);
                """)
            }
        }
    }

    // MARK: - Single & Batch Inserts (V4 / V8)

    func insert(_ conversation: Conversation) throws {
        try insert(conversations: [conversation])
    }

    func insert(conversations: [Conversation]) throws {
        guard !conversations.isEmpty else { return }
        let sql = """
        INSERT OR REPLACE INTO Conversation (
            objectId, deviceId, title, creation, icon, isFavorite, shouldAutoRename, modelId, removed, modified
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        try runBatch(sql, items: conversations) { stmt, conversation in
            bindText(stmt, 1, conversation.objectId)
            bindText(stmt, 2, conversation.deviceId)
            bindText(stmt, 3, conversation.title)
            sqlite3_bind_double(stmt, 4, conversation.creation.timeIntervalSince1970)
            bindBlob(stmt, 5, conversation.icon)
            sqlite3_bind_int64(stmt, 6, conversation.isFavorite ? 1 : 0)
            sqlite3_bind_int64(stmt, 7, conversation.shouldAutoRename ? 1 : 0)
            bindOptionalText(stmt, 8, conversation.modelId)
            sqlite3_bind_int64(stmt, 9, conversation.removed ? 1 : 0)
            sqlite3_bind_double(stmt, 10, conversation.modified.timeIntervalSince1970)
        }
    }

    func insert(_ message: Message) throws {
        try insert(messages: [message])
    }

    func insert(messages: [Message]) throws {
        guard !messages.isEmpty else { return }
        let sql = """
        INSERT OR REPLACE INTO Message (
            objectId, deviceId, conversationId, creation, role, thinkingDuration, reasoningContent,
            isThinkingFold, document, documentNodes, webSearchStatus, toolStatus, removed, modified, metadata
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        let encoder = JSONEncoder()
        let emptyNodes = Data("[]".utf8)
        try runBatch(sql, items: messages) { stmt, message in
            let wsData = try encoder.encode(message.webSearchStatus)
            let toolData = try encoder.encode(message.toolStatus)
            bindText(stmt, 1, message.objectId)
            bindText(stmt, 2, message.deviceId)
            bindText(stmt, 3, message.conversationId)
            sqlite3_bind_double(stmt, 4, message.creation.timeIntervalSince1970)
            bindText(stmt, 5, message.role.rawValue)
            sqlite3_bind_double(stmt, 6, message.thinkingDuration)
            bindText(stmt, 7, message.reasoningContent)
            sqlite3_bind_int64(stmt, 8, message.isThinkingFold ? 1 : 0)
            bindText(stmt, 9, message.document)
            bindBlob(stmt, 10, emptyNodes)
            bindBlob(stmt, 11, wsData)
            bindBlob(stmt, 12, toolData)
            sqlite3_bind_int64(stmt, 13, message.removed ? 1 : 0)
            sqlite3_bind_double(stmt, 14, message.modified.timeIntervalSince1970)
            bindOptionalBlob(stmt, 15, message.metadata)
        }
    }

    func insert(_ attachment: Attachment) throws {
        try insert(attachments: [attachment])
    }

    func insert(attachments: [Attachment]) throws {
        guard !attachments.isEmpty else { return }
        let sql = """
        INSERT OR REPLACE INTO Attachment (
            objectId, deviceId, messageId, data, previewImageData, imageRepresentation,
            representedDocument, type, name, storageSuffix, removed, creation, modified
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        try runBatch(sql, items: attachments) { stmt, attachment in
            bindText(stmt, 1, attachment.objectId)
            bindText(stmt, 2, attachment.deviceId)
            bindText(stmt, 3, attachment.messageId)
            bindBlob(stmt, 4, attachment.data)
            bindBlob(stmt, 5, attachment.previewImageData)
            bindBlob(stmt, 6, attachment.imageRepresentation)
            bindText(stmt, 7, attachment.representedDocument)
            bindText(stmt, 8, attachment.type)
            bindText(stmt, 9, attachment.name)
            bindText(stmt, 10, attachment.storageSuffix)
            sqlite3_bind_int64(stmt, 11, attachment.removed ? 1 : 0)
            sqlite3_bind_double(stmt, 12, attachment.creation.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 13, attachment.modified.timeIntervalSince1970)
        }
    }

    func insert(_ model: CloudModel) throws {
        try insert(cloudModels: [model])
    }

    func insert(cloudModels: [CloudModel]) throws {
        guard !cloudModels.isEmpty else { return }
        let sql = """
        INSERT OR REPLACE INTO CloudModel (
            objectId, deviceId, model_identifier, model_list_endpoint, creation, endpoint, token,
            headers, bodyFields, capabilities, context, response_format, comment, name,
            temperature_preference, removed, modified
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        let encoder = JSONEncoder()
        try runBatch(sql, items: cloudModels) { stmt, model in
            let headersData = try encoder.encode(model.headers)
            let capsData = try encoder.encode(model.capabilities)
            bindText(stmt, 1, model.objectId)
            bindText(stmt, 2, model.deviceId)
            bindText(stmt, 3, model.model_identifier)
            bindText(stmt, 4, model.model_list_endpoint)
            sqlite3_bind_double(stmt, 5, model.creation.timeIntervalSince1970)
            bindText(stmt, 6, model.endpoint)
            bindText(stmt, 7, model.token)
            bindBlob(stmt, 8, headersData)
            bindText(stmt, 9, model.bodyFields)
            bindBlob(stmt, 10, capsData)
            sqlite3_bind_int64(stmt, 11, Int64(model.context.rawValue))
            bindText(stmt, 12, model.response_format.rawValue)
            bindText(stmt, 13, model.comment)
            bindText(stmt, 14, model.name)
            bindText(stmt, 15, model.temperature_preference.rawValue)
            sqlite3_bind_int64(stmt, 16, model.removed ? 1 : 0)
            sqlite3_bind_double(stmt, 17, model.modified.timeIntervalSince1970)
        }
    }

    func insert(_ server: ModelContextServer) throws {
        try insert(mcpServers: [server])
    }

    func insert(mcpServers: [ModelContextServer]) throws {
        guard !mcpServers.isEmpty else { return }
        let sql = """
        INSERT OR REPLACE INTO ModelContextServer (
            objectId, deviceId, name, comment, type, endpoint, header, timeout, isEnabled,
            toolsEnabled, templateEnabled, resourcesEnabled, lastConnected, connectionStatus,
            capabilities, removed, creation, modified
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        let encoder = JSONEncoder()
        try runBatch(sql, items: mcpServers) { stmt, server in
            let toolsData = try encoder.encode(server.toolsEnabled)
            let templateData = try encoder.encode(server.templateEnabled)
            let resourcesData = try encoder.encode(server.resourcesEnabled)
            let capsText = String(data: try encoder.encode(server.capabilities.array), encoding: .utf8) ?? "[]"
            bindText(stmt, 1, server.objectId)
            bindText(stmt, 2, server.deviceId)
            bindText(stmt, 3, server.name)
            bindText(stmt, 4, server.comment)
            bindText(stmt, 5, server.type.rawValue)
            bindText(stmt, 6, server.endpoint)
            bindText(stmt, 7, server.header)
            sqlite3_bind_int64(stmt, 8, Int64(server.timeout))
            sqlite3_bind_int64(stmt, 9, server.isEnabled ? 1 : 0)
            bindBlob(stmt, 10, toolsData)
            bindBlob(stmt, 11, templateData)
            bindBlob(stmt, 12, resourcesData)
            if let lastConnected = server.lastConnected {
                sqlite3_bind_double(stmt, 13, lastConnected.timeIntervalSince1970)
            } else {
                sqlite3_bind_null(stmt, 13)
            }
            bindText(stmt, 14, server.connectionStatus.rawValue)
            bindText(stmt, 15, capsText)
            sqlite3_bind_int64(stmt, 16, server.removed ? 1 : 0)
            sqlite3_bind_double(stmt, 17, server.creation.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 18, server.modified.timeIntervalSince1970)
        }
    }

    func insert(_ template: ChatTemplateRecord) throws {
        try insert(templates: [template])
    }

    func insert(templates: [ChatTemplateRecord]) throws {
        guard !templates.isEmpty else { return }
        let sql = """
        INSERT OR REPLACE INTO ChatTemplate (
            objectId, deviceId, name, avatar, prompt, inheritApplicationPrompt, sortIndex,
            creation, modified, removed
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        try runBatch(sql, items: templates) { stmt, template in
            bindText(stmt, 1, template.objectId)
            bindText(stmt, 2, template.deviceId)
            bindText(stmt, 3, template.name)
            bindBlob(stmt, 4, template.avatar)
            bindText(stmt, 5, template.prompt)
            sqlite3_bind_int64(stmt, 6, template.inheritApplicationPrompt ? 1 : 0)
            sqlite3_bind_double(stmt, 7, template.sortIndex)
            sqlite3_bind_double(stmt, 8, template.creation.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 9, template.modified.timeIntervalSince1970)
            sqlite3_bind_int64(stmt, 10, template.removed ? 1 : 0)
        }
    }

    // MARK: - V1 Inserts

    func insertV1CloudModel(
        id: String,
        modelIdentifier: String,
        creation: Date,
        endpoint: String,
        token: String,
        headers: [String: String] = [:],
        capabilities: Set<ModelCapabilities> = [],
        context: ModelContextLength = .short_8k,
        comment: String = "",
    ) throws {
        let sql = """
        INSERT OR REPLACE INTO CloudModel (
            id, model_identifier, model_list_endpoint, creation, endpoint, token,
            headers, capabilities, context, comment, temperature_preference
        ) VALUES (?, ?, '$INFERENCE_ENDPOINT$/../../models', ?, ?, ?, ?, ?, ?, ?, 'inherit')
        """
        let headersData = try JSONEncoder().encode(headers)
        let capsData = try JSONEncoder().encode(capabilities)
        try runSingle(sql) { stmt in
            bindText(stmt, 1, id)
            bindText(stmt, 2, modelIdentifier)
            sqlite3_bind_double(stmt, 3, creation.timeIntervalSince1970)
            bindText(stmt, 4, endpoint)
            bindText(stmt, 5, token)
            bindBlob(stmt, 6, headersData)
            bindBlob(stmt, 7, capsData)
            sqlite3_bind_int64(stmt, 8, Int64(context.rawValue))
            bindText(stmt, 9, comment)
        }
    }

    func insertV1MCPServer(
        id: String,
        name: String,
        endpoint: String,
        header: String = "",
        toolsEnabled: [String: Bool] = [:],
        capabilities: [String] = [],
    ) throws {
        let sql = """
        INSERT OR REPLACE INTO ModelContextServer (
            id, name, comment, type, endpoint, header, timeout, isEnabled,
            toolsEnabled, templateEnabled, resourcesEnabled, lastConnected, connectionStatus, capabilities
        ) VALUES (?, ?, '', 'http', ?, ?, 60, 1, ?, ?, ?, NULL, 'disconnected', ?)
        """
        let toolsData = try JSONEncoder().encode(ModelContextServer.EnableCodable(value: toolsEnabled))
        let emptyEnable = try JSONEncoder().encode(ModelContextServer.EnableCodable())
        let capsText = String(data: try JSONEncoder().encode(capabilities), encoding: .utf8) ?? "[]"
        try runSingle(sql) { stmt in
            bindText(stmt, 1, id)
            bindText(stmt, 2, name)
            bindText(stmt, 3, endpoint)
            bindText(stmt, 4, header)
            bindBlob(stmt, 5, toolsData)
            bindBlob(stmt, 6, emptyEnable)
            bindBlob(stmt, 7, emptyEnable)
            bindText(stmt, 8, capsText)
        }
    }

    func insertV1Conversation(
        id: Int64,
        title: String,
        creation: Date,
        isFavorite: Bool = false,
        shouldAutoRename: Bool = true,
    ) throws {
        let sql = """
        INSERT OR REPLACE INTO Conversation (
            id, title, creation, icon, isFavorite, shouldAutoRename, modelId
        ) VALUES (?, ?, ?, X'', ?, ?, NULL)
        """
        try runSingle(sql) { stmt in
            sqlite3_bind_int64(stmt, 1, id)
            bindText(stmt, 2, title)
            sqlite3_bind_double(stmt, 3, creation.timeIntervalSince1970)
            sqlite3_bind_int64(stmt, 4, isFavorite ? 1 : 0)
            sqlite3_bind_int64(stmt, 5, shouldAutoRename ? 1 : 0)
        }
    }

    func insertV1Message(id: Int64, conversationId: Int64, creation: Date, role: Message.Role, document: String) throws {
        let sql = """
        INSERT OR REPLACE INTO Message (
            id, conversationId, creation, role, thinkingDuration, reasoningContent,
            isThinkingFold, document, documentNodes, webSearchStatus, toolStatus
        ) VALUES (?, ?, ?, ?, 0, '', 0, ?, X'', ?, ?)
        """
        let wsData = try JSONEncoder().encode(Message.WebSearchStatus())
        let toolData = try JSONEncoder().encode(Message.ToolStatus())
        try runSingle(sql) { stmt in
            sqlite3_bind_int64(stmt, 1, id)
            sqlite3_bind_int64(stmt, 2, conversationId)
            sqlite3_bind_double(stmt, 3, creation.timeIntervalSince1970)
            bindText(stmt, 4, role.rawValue)
            bindText(stmt, 5, document)
            bindBlob(stmt, 6, wsData)
            bindBlob(stmt, 7, toolData)
        }
    }

    func insertV1Attachment(
        id: Int64,
        messageId: Int64,
        type: String,
        name: String,
        storageSuffix: String,
        representedDocument: String = "",
        imageRepresentation: Data = Data(),
    ) throws {
        let sql = """
        INSERT OR REPLACE INTO Attachment (
            id, messageId, data, previewImageData, imageRepresentation,
            representedDocument, type, name, storageSuffix, objectIdentifier
        ) VALUES (?, ?, X'', X'', ?, ?, ?, ?, ?, '')
        """
        try runSingle(sql) { stmt in
            sqlite3_bind_int64(stmt, 1, id)
            sqlite3_bind_int64(stmt, 2, messageId)
            bindBlob(stmt, 3, imageRepresentation)
            bindText(stmt, 4, representedDocument)
            bindText(stmt, 5, type)
            bindText(stmt, 6, name)
            bindText(stmt, 7, storageSuffix)
        }
    }

    // MARK: - Convenience Builders & Legacy Maintenance Helpers

    @discardableResult
    func conversationMake(_ configure: ((Conversation) -> Void)? = nil) throws -> Conversation {
        let conv = Conversation(deviceId: Storage.deviceId)
        configure?(conv)
        try insert(conv)
        return conv
    }

    @discardableResult
    func makeMessage(with conversationId: Conversation.ID, _ configure: ((Message) -> Void)? = nil) throws -> Message {
        let msg = Message(deviceId: Storage.deviceId, conversationId: conversationId)
        configure?(msg)
        try insert(msg)
        return msg
    }

    @discardableResult
    func attachmentMake(with messageId: Message.ID, _ configure: ((Attachment) -> Void)? = nil) throws -> Attachment {
        let att = Attachment(deviceId: Storage.deviceId)
        att.update(\.messageId, to: messageId)
        configure?(att)
        try insert(att)
        return att
    }

    @discardableResult
    func modelContextServerMake(_ configure: ((ModelContextServer) -> Void)? = nil) throws -> ModelContextServer {
        let server = ModelContextServer()
        configure?(server)
        try insert(server)
        return server
    }

    func conversationRemove(conversationWith id: Conversation.ID, modified: Date = .now) throws {
        let sql = "UPDATE Conversation SET removed = 1, modified = ? WHERE objectId = ?"
        try runSingle(sql) { stmt in
            sqlite3_bind_double(stmt, 1, modified.timeIntervalSince1970)
            bindText(stmt, 2, id)
        }
    }

    /// Mirrors legacy 5.x launch clean-up (`clearRemovedContent`): empties content payloads on soft-deleted
    /// `Message` and `Attachment` rows with `modified > modifiedAfter` while preserving row identity and timestamps.
    func clearRemovedContent(modifiedAfter cutoff: Date) throws {
        let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let emptyNodes = Data("[]".utf8)
        var emptyWSValue = Message.WebSearchStatus()
        emptyWSValue.id = zeroUUID
        let emptyWS = try encoder.encode(emptyWSValue)
        var emptyToolValue = Message.ToolStatus()
        emptyToolValue.id = zeroUUID
        let emptyTool = try encoder.encode(emptyToolValue)
        try transaction {
            try runSingle("""
            UPDATE Message
            SET document = '', documentNodes = ?, reasoningContent = '', webSearchStatus = ?, toolStatus = ?, metadata = NULL
            WHERE removed = 1 AND modified > ?
            """) { stmt in
                bindBlob(stmt, 1, emptyNodes)
                bindBlob(stmt, 2, emptyWS)
                bindBlob(stmt, 3, emptyTool)
                sqlite3_bind_double(stmt, 4, cutoff.timeIntervalSince1970)
            }
            try runSingle("""
            UPDATE Attachment
            SET data = X'', previewImageData = X'', imageRepresentation = X'', representedDocument = ''
            WHERE removed = 1 AND modified > ?
            """) { stmt in
                sqlite3_bind_double(stmt, 1, cutoff.timeIntervalSince1970)
            }
        }
    }

    /// Mirrors `StorageUnitTestSupport.addBlobMessage` for seeding soft-deleted rows with large attachment blobs.
    @discardableResult
    func addBlobMessage(to convID: String, title: String, document: String? = nil, rich: Bool = false) throws -> (StorageUnitTestSupport.BlobPair, Attachment) {
        let blobs = StorageUnitTestSupport.randomBlobs()
        let doc = document ?? "\(title) document"
        let msg = try makeMessage(with: convID) {
            $0.update(\.role, to: .user)
            $0.update(\.document, to: doc)
            guard rich else { return }
            var search = Message.WebSearchStatus()
            search.queries = ["query"]
            $0.update(\.reasoningContent, to: "\(title) reasoning")
            $0.assign(\.webSearchStatus, to: search)
            $0.assign(\.toolStatus, to: Message.ToolStatus(name: "tool", state: 1, message: "tool result"))
            $0.assign(\.metadata, to: Data("metadata".utf8))
        }
        let att = try attachmentMake(with: msg.id) {
            $0.update(\.type, to: "image")
            $0.update(\.name, to: rich ? title : doc)
            $0.update(\.data, to: blobs[0])
            $0.update(\.previewImageData, to: blobs[1])
            $0.update(\.imageRepresentation, to: blobs[2])
            if rich { $0.update(\.representedDocument, to: "\(title) text") }
        }
        return ((msg.id, att.id, blobs), att)
    }

    // MARK: - SQLite Internals

    private func runSingle(_ sql: String, bind: (OpaquePointer) throws -> Void) throws {
        guard let db else { throw Failure(description: "database already closed") }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw Failure(description: "prepare failed: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        try bind(stmt)
        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_DONE else {
            throw Failure(description: "step failed (\(stepRC)): \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    private func runBatch<T>(_ sql: String, items: [T], bind: (OpaquePointer, T) throws -> Void) throws {
        guard let db else { throw Failure(description: "database already closed") }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw Failure(description: "prepare failed: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }

        let manageTransaction = sqlite3_get_autocommit(db) != 0 && items.count > 1
        if manageTransaction { try exec("BEGIN IMMEDIATE") }
        do {
            for item in items {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                try bind(stmt, item)
                let stepRC = sqlite3_step(stmt)
                guard stepRC == SQLITE_DONE else {
                    throw Failure(description: "step failed (\(stepRC)): \(String(cString: sqlite3_errmsg(db)))")
                }
            }
            if manageTransaction { try exec("COMMIT") }
        } catch {
            if manageTransaction { try? exec("ROLLBACK") }
            throw error
        }
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        let bytes = Array(value.utf8)
        if bytes.isEmpty {
            sqlite3_bind_text(stmt, index, "", 0, Self.sqliteTransient)
        } else {
            _ = bytes.withUnsafeBufferPointer { buf in
                buf.baseAddress?.withMemoryRebound(to: CChar.self, capacity: buf.count) { ptr in
                    sqlite3_bind_text(stmt, index, ptr, Int32(buf.count), Self.sqliteTransient)
                }
            }
        }
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            bindText(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindBlob(_ stmt: OpaquePointer, _ index: Int32, _ data: Data) {
        if data.isEmpty {
            sqlite3_bind_blob(stmt, index, "", 0, Self.sqliteTransient)
        } else {
            _ = data.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(data.count), Self.sqliteTransient)
            }
        }
    }

    private func bindOptionalBlob(_ stmt: OpaquePointer, _ index: Int32, _ data: Data?) {
        if let data {
            bindBlob(stmt, index, data)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }
}
