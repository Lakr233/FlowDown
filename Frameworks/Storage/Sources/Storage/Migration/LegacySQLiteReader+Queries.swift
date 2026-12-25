import Foundation
import SQLite3

// MARK: - Core Read-Only Migration Queries (V1 through V8)

public extension LegacySQLiteReader {
    /// Lists every `CloudModel` row (active and removed, including dirty empty `objectId` rows) strictly read-only.
    func legacyAllCloudModels() throws -> [LegacyCloudModelRow] {
        try withConnection { db, schema, _ in
            try Self.readAllCloudModelRows(db: db, schema: schema)
        } ?? []
    }

    /// Lists every `ModelContextServer` row (active and removed) strictly read-only.
    func legacyAllMCPServers() throws -> [LegacyMCPServerRow] {
        try withConnection { db, schema, _ in
            try Self.readAllMCPServerRows(db: db, schema: schema)
        } ?? []
    }

    /// Lists every `ChatTemplateRecord` row (active and removed) strictly read-only.
    /// Returns `[]` cleanly when `ChatTemplate` (added in V5) is absent on V1–V4 databases.
    func legacyAllChatTemplates() throws -> [LegacyChatTemplateRow] {
        try withConnection { db, schema, _ in
            guard schema.hasTable(ChatTemplateRecord.tableName) else { return [] }
            return try Self.readAllChatTemplateRows(db: db, schema: schema)
        } ?? []
    }

    /// Lists every conversation summary (active and removed) strictly read-only for Phase 2 newest-to-oldest ordering.
    func legacyAllConversationSummaries() throws -> [LegacyConversationSummary] {
        try withConnection { db, schema, _ in
            try Self.requireTable(Conversation.tableName, in: schema)
            if schema.isV1Table(Conversation.tableName) {
                return try Self.readV1ConversationSummaries(db: db, schema: schema)
            }
            try Self.requireColumns(["objectId", "title", "creation", "modified", "removed"], in: Conversation.tableName, schema: schema)
            let stmt = try Self.prepare(db, "SELECT \"objectId\", \"title\", \"creation\", \"modified\", \"removed\" FROM \"Conversation\"")
            defer { sqlite3_finalize(stmt) }
            var rows: [LegacyConversationSummary] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw Self.queryError(db, code: rc) }
                rows.append(Self.decodeConversationSummary(stmt))
            }
            return rows
        } ?? []
    }

    /// When 5.x last changed each conversation that is not removed, or a message in it: a message leaves the date of its
    /// conversation as it is.
    func legacyConversationChangeDates() throws -> [Conversation.ID: Date] {
        let conversations = try legacyAllConversationSummaries().filter { !$0.removed }
        let messages = try withConnection { db, schema, _ -> [Conversation.ID: Date] in
            try Self.requireColumns(["conversationId", "modified"], in: Message.tableName, schema: schema)
            let stmt = try Self.prepare(db, "SELECT \"conversationId\", MAX(\"modified\") FROM \"Message\" GROUP BY \"conversationId\"")
            defer { sqlite3_finalize(stmt) }
            var dates: [Conversation.ID: Date] = [:]
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw Self.queryError(db, code: rc) }
                dates[Self.columnString(stmt, 0)] = Self.optionalDate(stmt, 1)
            }
            return dates
        } ?? [:]
        return Dictionary(conversations.map { ($0.objectId, max($0.modified, messages[$0.objectId] ?? $0.modified)) }) { max($0, $1) }
    }

    /// Every conversation id in the database, removed conversations included. Throws when `Conversation` cannot be read.
    func legacyConversationIdentifiers() throws -> [Conversation.ID] {
        try withConnection { db, schema, _ in
            try Self.requireTable(Conversation.tableName, in: schema)
            if schema.isV1Table(Conversation.tableName) {
                let stmt = try Self.prepare(db, "SELECT \"id\" FROM \"Conversation\"")
                defer { sqlite3_finalize(stmt) }
                var ids: [String] = []
                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE { break }
                    guard rc == SQLITE_ROW else { throw Self.queryError(db, code: rc) }
                    ids.append(Self.v1ConversationObjectId(Self.columnInt64(stmt, 0)))
                }
                return ids
            }
            try Self.requireColumns(["objectId"], in: Conversation.tableName, schema: schema)
            let stmt = try Self.prepare(db, "SELECT \"objectId\" FROM \"Conversation\"")
            defer { sqlite3_finalize(stmt) }
            var ids: [String] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw Self.queryError(db, code: rc) }
                ids.append(Self.columnString(stmt, 0))
            }
            return ids
        } ?? []
    }

    /// One conversation with all its message and attachment rows, removed rows included, for the converter.
    /// Returns `nil` when the conversation does not exist; throws when core tables are missing or rows cannot decode.
    func legacyConversationSnapshot(identifier: Conversation.ID) throws -> LegacyConversationSnapshot? {
        try withConnection { db, schema, state in
            try Self.requireTable(Conversation.tableName, in: schema)
            try Self.requireTable(Message.tableName, in: schema)
            try Self.requireTable(Attachment.tableName, in: schema)
            if schema.isV1Table(Conversation.tableName) {
                return try Self.readV1ConversationSnapshot(identifier: identifier, db: db, schema: schema, state: &state)
            }
            return try Self.readV2ConversationSnapshot(identifier: identifier, db: db, schema: schema, state: &state)
        } ?? nil
    }

    func legacyConversationDates(identifier: Conversation.ID) throws -> LegacyConversationSnapshot? {
        let dates = try withConnection { db, schema, state -> LegacyConversationSnapshot?? in
            // Both are read their own way.
            guard state.damage == nil, !schema.isV1Table(Conversation.tableName) else { return nil }
            try Self.requireColumns(["objectId", "conversationId", "creation", "modified", "removed"], in: Message.tableName, schema: schema)
            guard let conversation = try Self.readV2ConversationRowExact(identifier: identifier, db: db, state: &state)
                ?? Self.readV2ConversationRowCaseInsensitive(identifier: identifier, db: db, state: &state)
            else { return .some(nil) }
            let sql = "SELECT \"objectId\", \"creation\", \"modified\", \"removed\" FROM \"Message\" WHERE \"conversationId\" = ?"
            let stmt = try Self.prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            try Self.bindText(stmt, index: 1, value: conversation.objectId)
            var messages: [LegacyMessageRow] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw Self.queryError(db, code: rc) }
                let id = Self.columnString(stmt, 0)
                try messages.append(LegacyMessageRow(
                    objectId: id,
                    creation: Self.requiredDate(stmt, 1, table: Message.tableName, objectId: id, column: "creation"),
                    modified: Self.requiredDate(stmt, 2, table: Message.tableName, objectId: id, column: "modified"),
                    role: "", removed: Self.columnBool(stmt, 3, default: false),
                ))
            }
            return LegacyConversationSnapshot(conversation: conversation, messages: messages, attachments: [])
        } ?? nil
        return try dates ?? legacyConversationSnapshot(identifier: identifier)
    }

    /// Resolves `model_id` metadata through `CloudModel` (identifier, endpoint host, API style only; never reads secrets).
    func legacyModelLookup(localModels: [String: String] = [:]) throws -> LegacyConversationConverter.ModelLookup {
        var table: [String: LegacyModelInfo] = [:]
        var lowerTable: [String: LegacyModelInfo] = [:]
        _ = try withConnection { db, schema, _ in
            try Self.requireTable(CloudModel.tableName, in: schema)
            let isV1 = schema.isV1Table(CloudModel.tableName)
            let idExpr = isV1 ? "\"id\"" : "\"objectId\""
            try Self.requireColumns([isV1 ? "id" : "objectId", "model_identifier", "endpoint"], in: CloudModel.tableName, schema: schema)
            let responseFormatExpr = schema.hasColumn("response_format", in: CloudModel.tableName)
                ? "\"response_format\""
                : "'\(CloudModel.ResponseFormat.default.rawValue)'"
            let sql = "SELECT \(idExpr), \"model_identifier\", \"endpoint\", \(responseFormatExpr) FROM \"CloudModel\""
            let stmt = try Self.prepare(db, sql)
            defer { sqlite3_finalize(stmt) }
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw Self.queryError(db, code: rc) }
                let id = Self.columnString(stmt, 0)
                let modelIdentifier = Self.columnString(stmt, 1)
                let endpoint = Self.columnString(stmt, 2)
                let formatRaw = Self.columnString(stmt, 3)
                let host = URL(string: endpoint)?.host ?? ""
                let api = CloudModel.ResponseFormat(rawValue: formatRaw) == .responses ? "openai-responses" : "openai-completions"
                let info = LegacyModelInfo(model: modelIdentifier, provider: host, api: api)
                table[id] = info
                lowerTable[id.lowercased()] = info
            }
        }
        for (id, name) in localModels {
            let info = LegacyModelInfo(model: name, provider: LegacyModelInfo.localProvider, api: "")
            table[id] = info
            lowerTable[id.lowercased()] = info
        }
        return { table[$0] ?? lowerTable[$0.lowercased()] }
    }

    /// Read-only reverse lookup: parent lowercased `conversationId`s for a set of lowercased `Message.objectId`s.
    func legacyConversationLowerIds(forMessageLowerIds lowerIds: Set<String>) -> Set<String> {
        guard hasBackingDatabase, !lowerIds.isEmpty else { return [] }
        return (try? withConnection { db, schema, _ in
            guard schema.hasTable(Message.tableName) else { return Set<String>() }
            if schema.isV1Table(Message.tableName) {
                guard schema.hasColumn("conversationId", in: Message.tableName) else { return Set<String>() }
                let stmt = try Self.prepare(db, "SELECT \"id\", \"conversationId\" FROM \"Message\"")
                defer { sqlite3_finalize(stmt) }
                var result: Set<String> = []
                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE { break }
                    guard rc == SQLITE_ROW else { throw Self.queryError(db, code: rc) }
                    let msgUUID = Self.v1MessageObjectId(Self.columnInt64(stmt, 0)).lowercased()
                    if lowerIds.contains(msgUUID) {
                        result.insert(Self.v1ConversationObjectId(Self.columnInt64(stmt, 1)).lowercased())
                    }
                }
                return result
            }
            guard schema.hasColumn("objectId", in: Message.tableName),
                  schema.hasColumn("conversationId", in: Message.tableName)
            else { return Set<String>() }
            return try Self.batchedLowerParentLookup(
                db: db,
                table: Message.tableName,
                childColumn: "objectId",
                parentColumn: "conversationId",
                childLowerIds: lowerIds,
            )
        }) ?? []
    }

    /// Read-only reverse lookup: parent lowercased `messageId`s for a set of lowercased `Attachment.objectId`s.
    func legacyMessageLowerIds(forAttachmentLowerIds lowerIds: Set<String>) -> Set<String> {
        guard hasBackingDatabase, !lowerIds.isEmpty else { return [] }
        return (try? withConnection { db, schema, _ in
            guard schema.hasTable(Attachment.tableName) else { return Set<String>() }
            if schema.isV1Table(Attachment.tableName) {
                guard schema.hasColumn("messageId", in: Attachment.tableName) else { return Set<String>() }
                let stmt = try Self.prepare(db, "SELECT \"id\", \"messageId\" FROM \"Attachment\"")
                defer { sqlite3_finalize(stmt) }
                var result: Set<String> = []
                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE { break }
                    guard rc == SQLITE_ROW else { throw Self.queryError(db, code: rc) }
                    let attUUID = Self.v1AttachmentObjectId(Self.columnInt64(stmt, 0)).lowercased()
                    if lowerIds.contains(attUUID) {
                        result.insert(Self.v1MessageObjectId(Self.columnInt64(stmt, 1)).lowercased())
                    }
                }
                return result
            }
            guard schema.hasColumn("objectId", in: Attachment.tableName),
                  schema.hasColumn("messageId", in: Attachment.tableName)
            else { return Set<String>() }
            return try Self.batchedLowerParentLookup(
                db: db,
                table: Attachment.tableName,
                childColumn: "objectId",
                parentColumn: "messageId",
                childLowerIds: lowerIds,
            )
        }) ?? []
    }
}

// MARK: - Active Overlay, Fallback & Erase Read-Only Helpers

public extension LegacySQLiteReader {
    func conversationList() -> [Conversation] {
        (try? withConnection { db, schema, _ in
            guard schema.hasTable(Conversation.tableName) else { return [Conversation]() }
            if schema.isV1Table(Conversation.tableName) {
                return try Self.readV1ActiveConversations(db: db, schema: schema)
            }
            return try Self.readV2ActiveConversations(db: db, schema: schema, exactObjectId: nil)
        }) ?? []
    }

    func conversationWith(identifier: Conversation.ID) -> Conversation? {
        (try? withConnection { db, schema, state in
            guard schema.hasTable(Conversation.tableName) else { return nil }
            if schema.isV1Table(Conversation.tableName) {
                guard let rowId = try Self.resolveV1ConversationRowId(identifier: identifier, db: db, state: &state) else { return nil }
                return try Self.readV1ActiveConversation(rowId: rowId, db: db, schema: schema)
            }
            return try Self.readV2ActiveConversations(db: db, schema: schema, exactObjectId: identifier).first
        }) ?? nil
    }

    func conversationActiveIdentifiers() throws -> Set<Conversation.ID> {
        try withConnection { db, schema, _ in
            try Self.requireTable(Conversation.tableName, in: schema)
            if schema.isV1Table(Conversation.tableName) {
                let stmt = try Self.prepare(db, "SELECT \"id\" FROM \"Conversation\"")
                defer { sqlite3_finalize(stmt) }
                var ids: Set<String> = []
                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE { break }
                    guard rc == SQLITE_ROW else { throw Self.queryError(db, code: rc) }
                    ids.insert(Self.v1ConversationObjectId(Self.columnInt64(stmt, 0)))
                }
                return ids
            }
            try Self.requireColumns(["objectId", "removed"], in: Conversation.tableName, schema: schema)
            let stmt = try Self.prepare(db, "SELECT \"objectId\" FROM \"Conversation\" WHERE \"removed\" = 0 OR \"removed\" IS NULL")
            defer { sqlite3_finalize(stmt) }
            var ids: Set<String> = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw Self.queryError(db, code: rc) }
                ids.insert(Self.columnString(stmt, 0))
            }
            return ids
        } ?? []
    }

    func conversationIdentifiersByRemoval() throws -> (active: Set<Conversation.ID>, removed: Set<Conversation.ID>) {
        try withConnection { db, schema, _ in
            try Self.requireTable(Conversation.tableName, in: schema)
            if schema.isV1Table(Conversation.tableName) {
                let stmt = try Self.prepare(db, "SELECT \"id\" FROM \"Conversation\"")
                defer { sqlite3_finalize(stmt) }
                var active: Set<String> = []
                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE { break }
                    guard rc == SQLITE_ROW else { throw Self.queryError(db, code: rc) }
                    active.insert(Self.v1ConversationObjectId(Self.columnInt64(stmt, 0)))
                }
                return (active, Set<String>())
            }
            try Self.requireColumns(["objectId", "removed"], in: Conversation.tableName, schema: schema)
            let stmt = try Self.prepare(db, "SELECT \"objectId\", \"removed\" FROM \"Conversation\"")
            defer { sqlite3_finalize(stmt) }
            var active: Set<String> = []
            var removed: Set<String> = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw Self.queryError(db, code: rc) }
                let id = Self.columnString(stmt, 0)
                if Self.columnBool(stmt, 1, default: false) {
                    removed.insert(id)
                } else {
                    active.insert(id)
                }
            }
            return (active, removed)
        } ?? ([], [])
    }

    func listMessages(within conv: Conversation.ID) -> [Message] {
        (try? withConnection { db, schema, state in
            guard schema.hasTable(Message.tableName) else { return [Message]() }
            if schema.isV1Table(Message.tableName) {
                guard let rowId = try Self.resolveV1ConversationRowId(identifier: conv, db: db, state: &state) else { return [] }
                return try Self.readV1ActiveMessages(conversationRowId: rowId, conversationObjectId: Self.v1ConversationObjectId(rowId), db: db, schema: schema)
            }
            return try Self.readV2ActiveMessages(conversationId: conv, db: db, schema: schema, state: state)
        }) ?? []
    }

    func listMessageTexts(
        within conversationID: Conversation.ID,
        roles: Set<Message.Role>,
        includesReasoning: Bool = true,
        hiding filter: HiddenReplyFilter? = nil,
    ) -> [MessageTextRecord] {
        guard hasBackingDatabase, !conversationID.isEmpty, !roles.isEmpty else { return [] }
        return (try? withConnection { db, schema, state in
            guard schema.hasTable(Message.tableName) else { return [MessageTextRecord]() }
            if schema.isV1Table(Message.tableName) {
                return try Self.readV1MessageTexts(
                    conversationID: conversationID,
                    roles: roles,
                    includesReasoning: includesReasoning,
                    hiding: filter,
                    db: db,
                    schema: schema,
                    state: &state,
                )
            }
            return try Self.readV2MessageTexts(
                conversationID: conversationID,
                roles: roles,
                includesReasoning: includesReasoning,
                hiding: filter,
                db: db,
                schema: schema,
            )
        }) ?? []
    }

    func messageActivity(
        roles: Set<Message.Role>,
        hiding filter: HiddenReplyFilter? = nil,
    ) -> [Conversation.ID: ConversationMessageActivity] {
        guard hasBackingDatabase, !roles.isEmpty else { return [:] }
        return (try? withConnection { db, schema, _ in
            guard schema.hasTable(Message.tableName) else { return [Conversation.ID: ConversationMessageActivity]() }
            if schema.isV1Table(Message.tableName) {
                return try Self.readV1MessageActivity(roles: roles, hiding: filter, db: db, schema: schema)
            }
            return try Self.readV2MessageActivity(roles: roles, hiding: filter, db: db, schema: schema)
        }) ?? [:]
    }

    func attachment(for messageID: String) -> [Attachment] {
        (try? withConnection { db, schema, state in
            guard schema.hasTable(Attachment.tableName) else { return [Attachment]() }
            if schema.isV1Table(Attachment.tableName) {
                return try Self.readV1ActiveAttachments(forMessageObjectId: messageID, db: db, schema: schema)
            }
            return try Self.readV2ActiveAttachments(forMessageId: messageID, db: db, schema: schema, state: state)
        }) ?? []
    }

    func attachmentNames(forMessages messageIDs: [Message.ID]) -> [Message.ID: [String]] {
        guard hasBackingDatabase, !messageIDs.isEmpty else { return [:] }
        return (try? withConnection { db, schema, _ in
            guard schema.hasTable(Attachment.tableName) else { return [Message.ID: [String]]() }
            if schema.isV1Table(Attachment.tableName) {
                return try Self.readV1AttachmentNames(forMessages: messageIDs, db: db, schema: schema)
            }
            return try Self.readV2AttachmentNames(forMessages: messageIDs, db: db, schema: schema)
        }) ?? [:]
    }

    func cloudModelList() -> [CloudModel] {
        (try? withConnection { db, schema, _ in
            guard schema.hasTable(CloudModel.tableName) else { return [CloudModel]() }
            let rows = try Self.readAllCloudModelRows(db: db, schema: schema, activeOnly: true, orderByModelIdentifier: true)
            return rows.map(Self.makeCloudModel(from:))
        }) ?? []
    }

    func cloudModel(with identifier: CloudModel.ID) -> CloudModel? {
        (try? withConnection { db, schema, _ in
            guard schema.hasTable(CloudModel.tableName) else { return nil }
            let rows = try Self.readAllCloudModelRows(db: db, schema: schema, exactObjectId: identifier, activeOnly: true)
            return rows.first.map(Self.makeCloudModel(from:))
        }) ?? nil
    }

    func modelContextServerList() -> [ModelContextServer] {
        (try? withConnection { db, schema, _ in
            guard schema.hasTable(ModelContextServer.tableName) else { return [ModelContextServer]() }
            return try Self.readActiveMCPServerObjects(db: db, schema: schema, exactObjectId: nil)
        }) ?? []
    }

    func modelContextServerWith(_ identifier: ModelContextServer.ID) -> ModelContextServer? {
        (try? withConnection { db, schema, _ in
            guard schema.hasTable(ModelContextServer.tableName) else { return nil }
            return try Self.readActiveMCPServerObjects(db: db, schema: schema, exactObjectId: identifier).first
        }) ?? nil
    }

    func templateList() -> [ChatTemplateRecord] {
        (try? withConnection { db, schema, _ in
            guard schema.hasTable(ChatTemplateRecord.tableName) else { return [ChatTemplateRecord]() }
            let rows = try Self.readAllChatTemplateRows(db: db, schema: schema, exactObjectId: nil, activeOnly: true)
            return rows.map(Self.makeChatTemplateRecord(from:))
        }) ?? []
    }

    func template(with identifier: ChatTemplateRecord.ID) -> ChatTemplateRecord? {
        (try? withConnection { db, schema, _ in
            guard schema.hasTable(ChatTemplateRecord.tableName) else { return nil }
            let rows = try Self.readAllChatTemplateRows(db: db, schema: schema, exactObjectId: identifier, activeOnly: true)
            return rows.first.map(Self.makeChatTemplateRecord(from:))
        }) ?? nil
    }
}

// MARK: - Internal Query Implementations

extension LegacySQLiteReader {
    static func requireTable(_ table: String, in schema: SchemaInfo) throws {
        guard schema.hasTable(table) else {
            throw LegacySQLiteError.missingTable(table)
        }
    }

    static func requireColumns(_ required: [String], in table: String, schema: SchemaInfo) throws {
        let cols = schema.columns(for: table)
        for col in required where !cols.contains(col) {
            throw LegacySQLiteError.missingColumn(table: table, column: col)
        }
    }

    private static func optionalColumnExpr(_ column: String, in table: String, schema: SchemaInfo, fallbackSQL: String) -> String {
        schema.hasColumn(column, in: table) ? "\"\(column)\"" : fallbackSQL
    }

    /// Projects `CloudModel.bodyFields` cleanly across V1, V2/V3 (absent), the brief 4.1 `body_fields` window, and V4+.
    private static func cloudModelBodyFieldsExpr(schema: SchemaInfo) -> String {
        let hasCamel = schema.hasColumn("bodyFields", in: CloudModel.tableName)
        let hasSnake = schema.hasColumn("body_fields", in: CloudModel.tableName)
        switch (hasCamel, hasSnake) {
        case (true, true): return "COALESCE(NULLIF(\"bodyFields\", ''), \"body_fields\", '')"
        case (true, false): return "\"bodyFields\""
        case (false, true): return "\"body_fields\""
        case (false, false): return "''"
        }
    }

    // MARK: CloudModel

    private static func readAllCloudModelRows(
        db: OpaquePointer,
        schema: SchemaInfo,
        exactObjectId: String? = nil,
        activeOnly: Bool = false,
        orderByModelIdentifier: Bool = false,
    ) throws -> [LegacyCloudModelRow] {
        try requireTable(CloudModel.tableName, in: schema)
        let isV1 = schema.isV1Table(CloudModel.tableName)
        let idCol = isV1 ? "id" : "objectId"
        try requireColumns([idCol, "model_identifier", "endpoint"], in: CloudModel.tableName, schema: schema)

        let deviceIdExpr = optionalColumnExpr("deviceId", in: CloudModel.tableName, schema: schema, fallbackSQL: "''")
        let modelListExpr = optionalColumnExpr("model_list_endpoint", in: CloudModel.tableName, schema: schema, fallbackSQL: "''")
        let creationExpr = optionalColumnExpr("creation", in: CloudModel.tableName, schema: schema, fallbackSQL: "0.0")
        let modifiedExpr = optionalColumnExpr("modified", in: CloudModel.tableName, schema: schema, fallbackSQL: creationExpr)
        let removedExpr = optionalColumnExpr("removed", in: CloudModel.tableName, schema: schema, fallbackSQL: "0")
        let tokenExpr = optionalColumnExpr("token", in: CloudModel.tableName, schema: schema, fallbackSQL: "''")
        let headersExpr = optionalColumnExpr("headers", in: CloudModel.tableName, schema: schema, fallbackSQL: "X''")
        let bodyFieldsExpr = cloudModelBodyFieldsExpr(schema: schema)
        let capabilitiesExpr = optionalColumnExpr("capabilities", in: CloudModel.tableName, schema: schema, fallbackSQL: "X''")
        let contextExpr = optionalColumnExpr("context", in: CloudModel.tableName, schema: schema, fallbackSQL: "\(ModelContextLength.short_8k.rawValue)")
        let responseFormatExpr = optionalColumnExpr(
            "response_format",
            in: CloudModel.tableName,
            schema: schema,
            fallbackSQL: "'\(CloudModel.ResponseFormat.default.rawValue)'",
        )
        let commentExpr = optionalColumnExpr("comment", in: CloudModel.tableName, schema: schema, fallbackSQL: "''")
        let nameExpr = optionalColumnExpr("name", in: CloudModel.tableName, schema: schema, fallbackSQL: "''")

        var conditions: [String] = []
        if activeOnly, schema.hasColumn("removed", in: CloudModel.tableName) {
            conditions.append("(\"removed\" = 0 OR \"removed\" IS NULL)")
        }
        if exactObjectId != nil {
            conditions.append("\"\(idCol)\" = ?")
        }
        let whereClause = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        let orderClause = orderByModelIdentifier && exactObjectId == nil ? " ORDER BY \"model_identifier\" ASC" : ""
        let limitClause = exactObjectId != nil ? " LIMIT 1" : ""

        let sql = """
        SELECT "\(idCol)", \(deviceIdExpr), "model_identifier", \(modelListExpr), \(creationExpr), \(modifiedExpr),
               \(removedExpr), "endpoint", \(tokenExpr), \(headersExpr), \(bodyFieldsExpr), \(capabilitiesExpr),
               \(contextExpr), \(responseFormatExpr), \(commentExpr), \(nameExpr)
        FROM "CloudModel"\(whereClause)\(orderClause)\(limitClause)
        """
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        if let exactObjectId {
            try bindText(stmt, index: 1, value: exactObjectId)
        }

        var rows: [LegacyCloudModelRow] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            let creation = optionalDate(stmt, 4) ?? Date(timeIntervalSince1970: 0)
            let modified = optionalDate(stmt, 5) ?? creation
            let headers: [String: String] = lenientJSONBlob(stmt, 9, default: [:])
            let capabilities = decodeCapabilities(stmt, 11)
            let contextRaw = columnInt(stmt, 12, default: ModelContextLength.short_8k.rawValue)
            let context = ModelContextLength(rawValue: contextRaw) ?? .short_8k
            let responseFormat = CloudModel.ResponseFormat(rawValue: columnString(stmt, 13)) ?? .default
            rows.append(LegacyCloudModelRow(
                objectId: columnString(stmt, 0),
                deviceId: columnString(stmt, 1),
                model_identifier: columnString(stmt, 2),
                model_list_endpoint: columnString(stmt, 3),
                creation: creation,
                modified: modified,
                removed: columnBool(stmt, 6, default: false),
                endpoint: columnString(stmt, 7),
                token: columnString(stmt, 8),
                headers: headers,
                bodyFields: columnString(stmt, 10),
                capabilities: capabilities,
                context: context,
                response_format: responseFormat,
                comment: columnString(stmt, 14),
                name: columnString(stmt, 15),
            ))
        }
        return rows
    }

    private static func makeCloudModel(from row: LegacyCloudModelRow) -> CloudModel {
        let model = CloudModel(
            deviceId: row.deviceId,
            objectId: row.objectId,
            model_identifier: row.model_identifier,
            model_list_endpoint: row.model_list_endpoint,
            creation: row.creation,
            endpoint: row.endpoint,
            token: row.token,
            headers: row.headers,
            bodyFields: row.bodyFields,
            context: row.context,
            capabilities: row.capabilities,
            comment: row.comment,
            name: row.name,
            response_format: row.response_format,
        )
        model.modified = row.modified
        model.removed = row.removed
        return model
    }

    // MARK: ModelContextServer

    private static func readAllMCPServerRows(db: OpaquePointer, schema: SchemaInfo) throws -> [LegacyMCPServerRow] {
        try requireTable(ModelContextServer.tableName, in: schema)
        let isV1 = schema.isV1Table(ModelContextServer.tableName)
        let idCol = isV1 ? "id" : "objectId"
        try requireColumns([idCol, "name", "endpoint"], in: ModelContextServer.tableName, schema: schema)

        let deviceIdExpr = optionalColumnExpr("deviceId", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "''")
        let commentExpr = optionalColumnExpr("comment", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "''")
        let typeExpr = optionalColumnExpr("type", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "'http'")
        let headerExpr = optionalColumnExpr("header", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "''")
        let timeoutExpr = optionalColumnExpr("timeout", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "60")
        let isEnabledExpr = optionalColumnExpr("isEnabled", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "1")
        let toolsExpr = optionalColumnExpr("toolsEnabled", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "X''")
        let resourcesExpr = optionalColumnExpr("resourcesEnabled", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "X''")
        let templateExpr = optionalColumnExpr("templateEnabled", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "X''")
        let capabilitiesExpr = optionalColumnExpr("capabilities", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "'[]'")
        let removedExpr = optionalColumnExpr("removed", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "0")
        let creationExpr = optionalColumnExpr("creation", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "0.0")
        let modifiedExpr = optionalColumnExpr("modified", in: ModelContextServer.tableName, schema: schema, fallbackSQL: creationExpr)

        let sql = """
        SELECT "\(idCol)", \(deviceIdExpr), "name", \(commentExpr), \(typeExpr), "endpoint", \(headerExpr),
               \(timeoutExpr), \(isEnabledExpr), \(toolsExpr), \(resourcesExpr), \(templateExpr),
               \(capabilitiesExpr), \(removedExpr), \(creationExpr), \(modifiedExpr)
        FROM "ModelContextServer"
        """
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        var rows: [LegacyMCPServerRow] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            let creation = optionalDate(stmt, 14) ?? Date(timeIntervalSince1970: 0)
            let modified = optionalDate(stmt, 15) ?? creation
            rows.append(LegacyMCPServerRow(
                objectId: columnString(stmt, 0),
                deviceId: columnString(stmt, 1),
                name: columnString(stmt, 2),
                comment: columnString(stmt, 3),
                type: ModelContextServer.ServerType(rawValue: columnString(stmt, 4)) ?? .http,
                endpoint: columnString(stmt, 5),
                header: columnString(stmt, 6),
                timeout: columnInt(stmt, 7, default: 60),
                isEnabled: columnBool(stmt, 8, default: true),
                toolsEnabled: lenientJSONBlob(stmt, 9, default: ModelContextServer.EnableCodable()),
                resourcesEnabled: lenientJSONBlob(stmt, 10, default: ModelContextServer.EnableCodable()),
                templateEnabled: lenientJSONBlob(stmt, 11, default: ModelContextServer.EnableCodable()),
                capabilities: decodeStringArrayCodable(stmt, 12),
                removed: columnBool(stmt, 13, default: false),
                creation: creation,
                modified: modified,
            ))
        }
        return rows
    }

    private static func readActiveMCPServerObjects(
        db: OpaquePointer,
        schema: SchemaInfo,
        exactObjectId: String?,
    ) throws -> [ModelContextServer] {
        try requireTable(ModelContextServer.tableName, in: schema)
        let isV1 = schema.isV1Table(ModelContextServer.tableName)
        let idCol = isV1 ? "id" : "objectId"
        try requireColumns([idCol, "name", "endpoint"], in: ModelContextServer.tableName, schema: schema)

        let deviceIdExpr = optionalColumnExpr("deviceId", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "''")
        let commentExpr = optionalColumnExpr("comment", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "''")
        let typeExpr = optionalColumnExpr("type", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "'http'")
        let headerExpr = optionalColumnExpr("header", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "''")
        let timeoutExpr = optionalColumnExpr("timeout", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "60")
        let isEnabledExpr = optionalColumnExpr("isEnabled", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "1")
        let toolsExpr = optionalColumnExpr("toolsEnabled", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "X''")
        let resourcesExpr = optionalColumnExpr("resourcesEnabled", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "X''")
        let templateExpr = optionalColumnExpr("templateEnabled", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "X''")
        let lastConnectedExpr = optionalColumnExpr("lastConnected", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "NULL")
        let connectionStatusExpr = optionalColumnExpr("connectionStatus", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "'disconnected'")
        let capabilitiesExpr = optionalColumnExpr("capabilities", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "'[]'")
        let creationExpr = optionalColumnExpr("creation", in: ModelContextServer.tableName, schema: schema, fallbackSQL: "0.0")
        let modifiedExpr = optionalColumnExpr("modified", in: ModelContextServer.tableName, schema: schema, fallbackSQL: creationExpr)

        var conditions: [String] = []
        if schema.hasColumn("removed", in: ModelContextServer.tableName) {
            conditions.append("(\"removed\" = 0 OR \"removed\" IS NULL)")
        }
        if exactObjectId != nil {
            conditions.append("\"\(idCol)\" = ?")
        }
        let whereClause = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        let orderClause = exactObjectId == nil && schema.hasColumn("creation", in: ModelContextServer.tableName)
            ? " ORDER BY \"creation\" ASC"
            : ""
        let limitClause = exactObjectId != nil ? " LIMIT 1" : ""

        let sql = """
        SELECT "\(idCol)", \(deviceIdExpr), "name", \(commentExpr), \(typeExpr), "endpoint", \(headerExpr),
               \(timeoutExpr), \(isEnabledExpr), \(toolsExpr), \(resourcesExpr), \(templateExpr),
               \(lastConnectedExpr), \(connectionStatusExpr), \(capabilitiesExpr), \(creationExpr), \(modifiedExpr)
        FROM "ModelContextServer"\(whereClause)\(orderClause)\(limitClause)
        """
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        if let exactObjectId {
            try bindText(stmt, index: 1, value: exactObjectId)
        }
        var servers: [ModelContextServer] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            let creation = optionalDate(stmt, 15) ?? Date(timeIntervalSince1970: 0)
            let modified = optionalDate(stmt, 16) ?? creation
            let server = ModelContextServer(
                name: columnString(stmt, 2),
                comment: columnString(stmt, 3),
                type: ModelContextServer.ServerType(rawValue: columnString(stmt, 4)) ?? .http,
                endpoint: columnString(stmt, 5),
                header: columnString(stmt, 6),
                timeout: columnInt(stmt, 7, default: 60),
                isEnabled: columnBool(stmt, 8, default: true),
                toolsEnabled: lenientJSONBlob(stmt, 9, default: ModelContextServer.EnableCodable()),
                resourcesEnabled: lenientJSONBlob(stmt, 10, default: ModelContextServer.EnableCodable()),
                templateEnabled: lenientJSONBlob(stmt, 11, default: ModelContextServer.EnableCodable()),
                lastConnected: optionalDate(stmt, 12),
                connectionStatus: ModelContextServer.ConnectionStatus(rawValue: columnString(stmt, 13)) ?? .disconnected,
                capabilities: decodeStringArrayCodable(stmt, 14),
            )
            server.objectId = columnString(stmt, 0)
            server.deviceId = columnString(stmt, 1)
            server.creation = creation
            server.modified = modified
            server.removed = false
            servers.append(server)
        }
        return servers
    }

    // MARK: ChatTemplate

    private static func readAllChatTemplateRows(
        db: OpaquePointer,
        schema: SchemaInfo,
        exactObjectId: String? = nil,
        activeOnly: Bool = false,
    ) throws -> [LegacyChatTemplateRow] {
        try requireColumns(["objectId", "name", "prompt"], in: ChatTemplateRecord.tableName, schema: schema)

        let deviceIdExpr = optionalColumnExpr("deviceId", in: ChatTemplateRecord.tableName, schema: schema, fallbackSQL: "''")
        let avatarExpr = optionalColumnExpr("avatar", in: ChatTemplateRecord.tableName, schema: schema, fallbackSQL: "X''")
        let inheritExpr = optionalColumnExpr("inheritApplicationPrompt", in: ChatTemplateRecord.tableName, schema: schema, fallbackSQL: "1")
        let sortIndexExpr = optionalColumnExpr("sortIndex", in: ChatTemplateRecord.tableName, schema: schema, fallbackSQL: "0.0")
        let creationExpr = optionalColumnExpr("creation", in: ChatTemplateRecord.tableName, schema: schema, fallbackSQL: "0.0")
        let modifiedExpr = optionalColumnExpr("modified", in: ChatTemplateRecord.tableName, schema: schema, fallbackSQL: creationExpr)
        let removedExpr = optionalColumnExpr("removed", in: ChatTemplateRecord.tableName, schema: schema, fallbackSQL: "0")

        var conditions: [String] = []
        if activeOnly, schema.hasColumn("removed", in: ChatTemplateRecord.tableName) {
            conditions.append("(\"removed\" = 0 OR \"removed\" IS NULL)")
        }
        if exactObjectId != nil {
            conditions.append("\"objectId\" = ?")
        }
        let whereClause = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        let orderClause = activeOnly && exactObjectId == nil ? " ORDER BY \(sortIndexExpr) ASC, \(creationExpr) ASC" : ""
        let limitClause = exactObjectId != nil ? " LIMIT 1" : ""

        let sql = """
        SELECT "objectId", \(deviceIdExpr), "name", \(avatarExpr), "prompt", \(inheritExpr),
               \(sortIndexExpr), \(creationExpr), \(modifiedExpr), \(removedExpr)
        FROM "ChatTemplate"\(whereClause)\(orderClause)\(limitClause)
        """
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        if let exactObjectId {
            try bindText(stmt, index: 1, value: exactObjectId)
        }
        var rows: [LegacyChatTemplateRow] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            let creation = optionalDate(stmt, 7) ?? Date(timeIntervalSince1970: 0)
            let modified = optionalDate(stmt, 8) ?? creation
            rows.append(LegacyChatTemplateRow(
                objectId: columnString(stmt, 0),
                deviceId: columnString(stmt, 1),
                name: columnString(stmt, 2),
                avatar: columnData(stmt, 3),
                prompt: columnString(stmt, 4),
                inheritApplicationPrompt: columnBool(stmt, 5, default: true),
                sortIndex: columnDouble(stmt, 6, default: 0),
                creation: creation,
                modified: modified,
                removed: columnBool(stmt, 9, default: false),
            ))
        }
        return rows
    }

    private static func makeChatTemplateRecord(from row: LegacyChatTemplateRow) -> ChatTemplateRecord {
        let record = ChatTemplateRecord(
            deviceId: row.deviceId,
            objectId: row.objectId,
            name: row.name,
            avatar: row.avatar,
            prompt: row.prompt,
            inheritApplicationPrompt: row.inheritApplicationPrompt,
            sortIndex: row.sortIndex,
            creation: row.creation,
        )
        record.modified = row.modified
        record.removed = row.removed
        return record
    }

    // MARK: V2–V8 Conversation Snapshot & Active Readers

    private static func readV2ConversationSnapshot(
        identifier: Conversation.ID,
        db: OpaquePointer,
        schema: SchemaInfo,
        state: inout ConnectionState,
    ) throws -> LegacyConversationSnapshot? {
        try requireColumns(
            ["objectId", "title", "creation", "icon", "isFavorite", "shouldAutoRename", "removed", "modified"],
            in: Conversation.tableName,
            schema: schema,
        )
        try requireColumns(
            ["objectId", "conversationId", "creation", "modified", "role", "thinkingDuration", "reasoningContent", "isThinkingFold", "document", "webSearchStatus", "toolStatus", "removed"],
            in: Message.tableName,
            schema: schema,
        )
        try requireColumns(
            ["objectId", "messageId", "type", "name", "storageSuffix", "previewImageData", "imageRepresentation", "representedDocument", "removed", "creation", "modified"],
            in: Attachment.tableName,
            schema: schema,
        )

        let conversationRow: LegacyConversationRow?
        if let exact = try readV2ConversationRowExact(identifier: identifier, db: db, state: &state) {
            conversationRow = exact
        } else if let lowerMatched = try readV2ConversationRowCaseInsensitive(identifier: identifier, db: db, state: &state) {
            conversationRow = lowerMatched
        } else {
            conversationRow = nil
        }
        guard let conversation = conversationRow else { return nil }

        let messages = try readV2MessageRows(conversationId: conversation.objectId, db: db, schema: schema, state: &state)
        var attachments: [LegacyAttachmentRow] = []
        let messageIds = messages.map(\.objectId)
        for start in stride(from: 0, to: messageIds.count, by: 500) {
            let chunk = Array(messageIds[start ..< min(start + 500, messageIds.count)])
            attachments.append(contentsOf: try readV2AttachmentRows(messageIds: chunk, db: db, state: state))
        }
        return LegacyConversationSnapshot(conversation: conversation, messages: messages, attachments: attachments)
    }

    /// From `objectId`, `title`, `creation`, `modified` and `removed`.
    static func decodeConversationSummary(_ stmt: OpaquePointer) -> LegacyConversationSummary {
        let creation = optionalDate(stmt, 2) ?? Date(timeIntervalSince1970: 0)
        return LegacyConversationSummary(
            objectId: columnString(stmt, 0),
            title: columnString(stmt, 1),
            creation: creation,
            modified: optionalDate(stmt, 3) ?? creation,
            removed: columnBool(stmt, 4, default: false),
        )
    }

    private static func readV2ConversationRowExact(
        identifier: String,
        db: OpaquePointer,
        state: inout ConnectionState,
    ) throws -> LegacyConversationRow? {
        let stmt: OpaquePointer
        if let cached = state.cachedConversationExactStmt {
            stmt = cached
        } else {
            let sql = """
            SELECT "objectId", "title", "creation", "icon", "isFavorite", "shouldAutoRename", "removed", "modified"
            FROM "Conversation"
            WHERE "objectId" = ?
            LIMIT 1
            """
            stmt = try prepare(db, sql)
            state.cachedConversationExactStmt = stmt
        }
        defer {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        try bindText(stmt, index: 1, value: identifier)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
        return try decodeConversationRow(stmt)
    }

    private static func readV2ConversationRowCaseInsensitive(
        identifier: String,
        db: OpaquePointer,
        state: inout ConnectionState,
    ) throws -> LegacyConversationRow? {
        let stmt: OpaquePointer
        if let cached = state.cachedConversationLowerStmt {
            stmt = cached
        } else {
            let sql = """
            SELECT "objectId", "title", "creation", "icon", "isFavorite", "shouldAutoRename", "removed", "modified"
            FROM "Conversation"
            WHERE lower("objectId") = lower(?)
            LIMIT 1
            """
            stmt = try prepare(db, sql)
            state.cachedConversationLowerStmt = stmt
        }
        defer {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        try bindText(stmt, index: 1, value: identifier)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            return try decodeConversationRow(stmt)
        }
        guard rc == SQLITE_DONE else { throw queryError(db, code: rc) }

        // SQLite's built-in lower() is ASCII-only; fall back to Swift Unicode lowercasing only for non-ASCII ids.
        guard !identifier.allSatisfy(\.isASCII) else { return nil }
        let targetLower = identifier.lowercased()
        let scan = try prepare(
            db,
            """
            SELECT "objectId", "title", "creation", "icon", "isFavorite", "shouldAutoRename", "removed", "modified"
            FROM "Conversation"
            """,
        )
        defer { sqlite3_finalize(scan) }
        while true {
            let stepRC = sqlite3_step(scan)
            if stepRC == SQLITE_DONE { return nil }
            guard stepRC == SQLITE_ROW else { throw queryError(db, code: stepRC) }
            if columnString(scan, 0).lowercased() == targetLower {
                return try decodeConversationRow(scan)
            }
        }
    }

    private static func decodeConversationRow(_ stmt: OpaquePointer) throws -> LegacyConversationRow {
        let objectId = columnString(stmt, 0)
        return try LegacyConversationRow(
            objectId: objectId,
            title: columnString(stmt, 1),
            creation: requiredDate(stmt, 2, table: Conversation.tableName, objectId: objectId, column: "creation"),
            icon: columnData(stmt, 3),
            isFavorite: columnBool(stmt, 4, default: false),
            shouldAutoRename: columnBool(stmt, 5, default: true),
            removed: columnBool(stmt, 6, default: false),
            modified: requiredDate(stmt, 7, table: Conversation.tableName, objectId: objectId, column: "modified"),
        )
    }

    private static func readV2MessageRows(
        conversationId: String,
        db: OpaquePointer,
        schema: SchemaInfo,
        state: inout ConnectionState,
    ) throws -> [LegacyMessageRow] {
        let stmt: OpaquePointer
        if let cached = state.cachedMessagesByConversationStmt {
            stmt = cached
        } else {
            // Explicitly omits `documentNodes`; projects `NULL` when V2 databases lack the V3 `metadata` column.
            let metadataExpr = optionalColumnExpr("metadata", in: Message.tableName, schema: schema, fallbackSQL: "NULL")
            let sql = """
            SELECT "objectId", "creation", "modified", "role", "thinkingDuration", "reasoningContent",
                   "isThinkingFold", "document", "webSearchStatus", "toolStatus", "removed", \(metadataExpr)
            FROM "Message"
            WHERE \(state.damage == nil ? "\"conversationId\"" : "rowid") = ?
            """
            stmt = try prepare(db, sql)
            state.cachedMessagesByConversationStmt = stmt
        }
        defer {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        var rows: [LegacyMessageRow] = []
        if state.damage != nil {
            for rowId in try rowIds(in: Message.tableName, of: conversationId, db: db) {
                guard try isReadable(stmt, at: rowId, db: db), sqlite3_data_count(stmt) > 0,
                      var row = try? decodeMessageRow(stmt, isDamaged: true)
                else { continue }
                row.modified -= state.damagedRowAge
                rows.append(row)
            }
            return rows
        }
        try bindText(stmt, index: 1, value: conversationId)
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            try rows.append(decodeMessageRow(stmt, isDamaged: false))
        }
        return rows
    }

    /// Of a damaged database also a message whose search or tools cannot be read: the text is what counts.
    private static func decodeMessageRow(_ stmt: OpaquePointer, isDamaged: Bool) throws -> LegacyMessageRow {
        let objectId = columnString(stmt, 0)
        let metadata = columnData(stmt, 11)
        func status<T: Decodable>(_ index: Int32, empty: T, column: String) throws -> T {
            do {
                return try requiredJSONBlob(stmt, index, empty: empty, table: Message.tableName, objectId: objectId, column: column)
            } catch where isDamaged {
                return empty
            }
        }
        return try LegacyMessageRow(
            objectId: objectId,
            creation: requiredDate(stmt, 1, table: Message.tableName, objectId: objectId, column: "creation"),
            modified: requiredDate(stmt, 2, table: Message.tableName, objectId: objectId, column: "modified"),
            role: columnString(stmt, 3),
            thinkingDuration: columnDouble(stmt, 4, default: 0),
            reasoningContent: columnString(stmt, 5),
            isThinkingFold: columnBool(stmt, 6, default: false),
            document: columnString(stmt, 7),
            webSearchStatus: status(8, empty: emptyWebSearchStatus, column: "webSearchStatus"),
            toolStatus: status(9, empty: emptyToolStatus, column: "toolStatus"),
            removed: columnBool(stmt, 10, default: false),
            metadata: metadata.isEmpty ? nil : metadata,
        )
    }

    /// The rows whose `column` is `condition`; of a damaged database found without the index of the column (`rowIds`).
    private static func rowsCondition(in table: String, where column: String, _ condition: String = "= ?", state: ConnectionState) -> String {
        guard state.damage != nil else { return "\"\(column)\" \(condition)" }
        return "\"\(table)\".rowid IN (SELECT id FROM temp.\"rows\(table)\" WHERE owner \(condition))"
    }

    private static func readV2AttachmentRows(messageIds: [String], db: OpaquePointer, state: ConnectionState) throws -> [LegacyAttachmentRow] {
        guard !messageIds.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: messageIds.count).joined(separator: ", ")
        // Explicitly omits `data`; selects SQLite `rowid` to preserve same-timestamp attachment ordering.
        let sql = """
        SELECT "objectId", "messageId", "type", "name", "storageSuffix", "previewImageData",
               "imageRepresentation", "representedDocument", "removed", "creation", "modified", rowid
        FROM "Attachment"
        WHERE \(state.damage == nil ? "\"messageId\" IN (\(placeholders))" : "rowid = ?")
        """
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        if state.damage != nil {
            var rows: [LegacyAttachmentRow] = []
            for rowId in try messageIds.flatMap({ try rowIds(in: Attachment.tableName, of: $0, db: db) }) {
                guard try isReadable(stmt, at: rowId, db: db), sqlite3_data_count(stmt) > 0, var row = try? decodeAttachmentRow(stmt) else { continue }
                row.modified -= state.damagedRowAge
                rows.append(row)
            }
            return rows
        }
        for (idx, messageId) in messageIds.enumerated() {
            try bindText(stmt, index: Int32(idx + 1), value: messageId)
        }

        var rows: [LegacyAttachmentRow] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            try rows.append(decodeAttachmentRow(stmt))
        }
        return rows
    }

    private static func decodeAttachmentRow(_ stmt: OpaquePointer) throws -> LegacyAttachmentRow {
        let objectId = columnString(stmt, 0)
        return try LegacyAttachmentRow(
            objectId: objectId,
            messageId: columnString(stmt, 1),
            type: columnString(stmt, 2),
            name: columnString(stmt, 3),
            storageSuffix: columnString(stmt, 4),
            previewImageData: columnData(stmt, 5),
            imageRepresentation: columnData(stmt, 6),
            representedDocument: columnString(stmt, 7),
            removed: columnBool(stmt, 8, default: false),
            creation: requiredDate(stmt, 9, table: Attachment.tableName, objectId: objectId, column: "creation"),
            modified: requiredDate(stmt, 10, table: Attachment.tableName, objectId: objectId, column: "modified"),
            rowId: columnInt64(stmt, 11),
        )
    }

    private static func readV2ActiveConversations(
        db: OpaquePointer,
        schema: SchemaInfo,
        exactObjectId: String?,
    ) throws -> [Conversation] {
        try requireColumns(["objectId", "title", "creation"], in: Conversation.tableName, schema: schema)
        let deviceIdExpr = optionalColumnExpr("deviceId", in: Conversation.tableName, schema: schema, fallbackSQL: "''")
        let iconExpr = optionalColumnExpr("icon", in: Conversation.tableName, schema: schema, fallbackSQL: "X''")
        let favExpr = optionalColumnExpr("isFavorite", in: Conversation.tableName, schema: schema, fallbackSQL: "0")
        let renameExpr = optionalColumnExpr("shouldAutoRename", in: Conversation.tableName, schema: schema, fallbackSQL: "1")
        let modelIdExpr = optionalColumnExpr("modelId", in: Conversation.tableName, schema: schema, fallbackSQL: "NULL")
        let modifiedExpr = optionalColumnExpr("modified", in: Conversation.tableName, schema: schema, fallbackSQL: "\"creation\"")

        var conditions = ["(\"removed\" = 0 OR \"removed\" IS NULL)"]
        if exactObjectId != nil {
            conditions.append("\"objectId\" = ?")
        }
        let whereClause = " WHERE " + conditions.joined(separator: " AND ")
        let orderClause = exactObjectId == nil ? " ORDER BY \"creation\" DESC" : " LIMIT 1"
        let sql = """
        SELECT "objectId", \(deviceIdExpr), "title", "creation", \(iconExpr), \(favExpr), \(renameExpr), \(modelIdExpr), \(modifiedExpr)
        FROM "Conversation"\(whereClause)\(orderClause)
        """
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        if let exactObjectId {
            try bindText(stmt, index: 1, value: exactObjectId)
        }
        var results: [Conversation] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            let creation = optionalDate(stmt, 3) ?? Date(timeIntervalSince1970: 0)
            let modified = optionalDate(stmt, 8) ?? creation
            let conv = Conversation(deviceId: columnString(stmt, 1))
            conv.objectId = columnString(stmt, 0)
            conv.title = columnString(stmt, 2)
            conv.creation = creation
            conv.icon = columnData(stmt, 4)
            conv.isFavorite = columnBool(stmt, 5, default: false)
            conv.shouldAutoRename = columnBool(stmt, 6, default: true)
            conv.modelId = columnOptionalString(stmt, 7)
            conv.removed = false
            conv.modified = modified
            results.append(conv)
        }
        return results
    }

    private static func readV2ActiveMessages(
        conversationId: String,
        db: OpaquePointer,
        schema: SchemaInfo,
        state: ConnectionState,
    ) throws -> [Message] {
        try requireColumns(["objectId", "conversationId", "creation", "role"], in: Message.tableName, schema: schema)
        let deviceIdExpr = optionalColumnExpr("deviceId", in: Message.tableName, schema: schema, fallbackSQL: "''")
        let modifiedExpr = optionalColumnExpr("modified", in: Message.tableName, schema: schema, fallbackSQL: "\"creation\"")
        let thinkingExpr = optionalColumnExpr("thinkingDuration", in: Message.tableName, schema: schema, fallbackSQL: "0.0")
        let reasoningExpr = optionalColumnExpr("reasoningContent", in: Message.tableName, schema: schema, fallbackSQL: "''")
        let foldExpr = optionalColumnExpr("isThinkingFold", in: Message.tableName, schema: schema, fallbackSQL: "0")
        let docExpr = optionalColumnExpr("document", in: Message.tableName, schema: schema, fallbackSQL: "''")
        let webExpr = optionalColumnExpr("webSearchStatus", in: Message.tableName, schema: schema, fallbackSQL: "X''")
        let toolExpr = optionalColumnExpr("toolStatus", in: Message.tableName, schema: schema, fallbackSQL: "X''")
        let metadataExpr = optionalColumnExpr("metadata", in: Message.tableName, schema: schema, fallbackSQL: "NULL")

        let sql = """
        SELECT "objectId", \(deviceIdExpr), "conversationId", "creation", \(modifiedExpr), "role",
               \(thinkingExpr), \(reasoningExpr), \(foldExpr), \(docExpr), \(webExpr), \(toolExpr), \(metadataExpr)
        FROM "Message"
        WHERE \(rowsCondition(in: Message.tableName, where: "conversationId", state: state)) AND ("removed" = 0 OR "removed" IS NULL)
        ORDER BY "creation" ASC
        """
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: conversationId)

        var results: [Message] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            let creation = optionalDate(stmt, 3) ?? Date(timeIntervalSince1970: 0)
            let modified = optionalDate(stmt, 4) ?? creation
            let metadata = columnData(stmt, 12)
            let message = Message(deviceId: columnString(stmt, 1))
            message.objectId = columnString(stmt, 0)
            message.conversationId = columnString(stmt, 2)
            message.creation = creation
            message.modified = modified
            message.role = Message.Role(rawValue: columnString(stmt, 5)) ?? .system
            message.thinkingDuration = columnDouble(stmt, 6, default: 0)
            message.reasoningContent = columnString(stmt, 7)
            message.isThinkingFold = columnBool(stmt, 8, default: false)
            message.document = columnString(stmt, 9)
            message.webSearchStatus = lenientJSONBlob(stmt, 10, default: emptyWebSearchStatus)
            message.toolStatus = lenientJSONBlob(stmt, 11, default: emptyToolStatus)
            message.removed = false
            message.metadata = metadata.isEmpty ? nil : metadata
            results.append(message)
        }
        return results
    }

    private static func readV2ActiveAttachments(
        forMessageId messageId: String,
        db: OpaquePointer,
        schema: SchemaInfo,
        state: ConnectionState,
    ) throws -> [Attachment] {
        try requireColumns(["objectId", "messageId", "type"], in: Attachment.tableName, schema: schema)
        let deviceIdExpr = optionalColumnExpr("deviceId", in: Attachment.tableName, schema: schema, fallbackSQL: "''")
        let previewExpr = optionalColumnExpr("previewImageData", in: Attachment.tableName, schema: schema, fallbackSQL: "X''")
        let imageExpr = optionalColumnExpr("imageRepresentation", in: Attachment.tableName, schema: schema, fallbackSQL: "X''")
        let docExpr = optionalColumnExpr("representedDocument", in: Attachment.tableName, schema: schema, fallbackSQL: "''")
        let nameExpr = optionalColumnExpr("name", in: Attachment.tableName, schema: schema, fallbackSQL: "''")
        let suffixExpr = optionalColumnExpr("storageSuffix", in: Attachment.tableName, schema: schema, fallbackSQL: "''")
        let creationExpr = optionalColumnExpr("creation", in: Attachment.tableName, schema: schema, fallbackSQL: "0.0")
        let modifiedExpr = optionalColumnExpr("modified", in: Attachment.tableName, schema: schema, fallbackSQL: creationExpr)

        let sql = """
        SELECT "objectId", \(deviceIdExpr), "messageId", \(previewExpr), \(imageExpr), \(docExpr),
               "type", \(nameExpr), \(suffixExpr), \(creationExpr), \(modifiedExpr)
        FROM "Attachment"
        WHERE \(rowsCondition(in: Attachment.tableName, where: "messageId", state: state)) AND ("removed" = 0 OR "removed" IS NULL)
        ORDER BY \(creationExpr) ASC, rowid ASC
        """
        let stmt = try prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: messageId)

        var results: [Attachment] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            let creation = optionalDate(stmt, 9) ?? Date(timeIntervalSince1970: 0)
            let modified = optionalDate(stmt, 10) ?? creation
            let attachment = Attachment(deviceId: columnString(stmt, 1))
            attachment.objectId = columnString(stmt, 0)
            attachment.messageId = columnString(stmt, 2)
            attachment.previewImageData = columnData(stmt, 3)
            attachment.imageRepresentation = columnData(stmt, 4)
            attachment.representedDocument = columnString(stmt, 5)
            attachment.type = columnString(stmt, 6)
            attachment.name = columnString(stmt, 7)
            attachment.storageSuffix = columnString(stmt, 8)
            attachment.removed = false
            attachment.creation = creation
            attachment.modified = modified
            results.append(attachment)
        }
        return results
    }

    // MARK: V1 In-Memory Read-Only Transform (Zero Writes to V1 DB)

    private static func readV1ConversationSummaries(
        db: OpaquePointer,
        schema: SchemaInfo,
    ) throws -> [LegacyConversationSummary] {
        try requireColumns(["id", "title", "creation"], in: Conversation.tableName, schema: schema)
        let stmt = try prepare(db, "SELECT \"id\", \"title\", \"creation\" FROM \"Conversation\"")
        defer { sqlite3_finalize(stmt) }
        var rows: [LegacyConversationSummary] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            rows.append(decodeV1ConversationSummary(stmt))
        }
        return rows
    }

    /// From `id`, `title` and `creation`.
    static func decodeV1ConversationSummary(_ stmt: OpaquePointer) -> LegacyConversationSummary {
        let creation = optionalDate(stmt, 2) ?? Date(timeIntervalSince1970: 0)
        return LegacyConversationSummary(
            objectId: v1ConversationObjectId(columnInt64(stmt, 0)),
            title: columnString(stmt, 1),
            creation: creation,
            modified: creation,
            removed: false,
        )
    }

    private static func resolveV1ConversationRowId(
        identifier: String,
        db: OpaquePointer,
        state: inout ConnectionState,
    ) throws -> Int64? {
        if !state.v1Cache.loadedConversations {
            let stmt = try prepare(db, "SELECT \"id\" FROM \"Conversation\"")
            defer { sqlite3_finalize(stmt) }
            var map: [String: Int64] = [:]
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
                let rowId = columnInt64(stmt, 0)
                map[v1ConversationObjectId(rowId).lowercased()] = rowId
            }
            state.v1Cache.conversationRowIdByLowerUUID = map
            state.v1Cache.loadedConversations = true
        }
        return state.v1Cache.conversationRowIdByLowerUUID[identifier.lowercased()]
    }

    private static func readV1ConversationSnapshot(
        identifier: Conversation.ID,
        db: OpaquePointer,
        schema: SchemaInfo,
        state: inout ConnectionState,
    ) throws -> LegacyConversationSnapshot? {
        try requireColumns(["id", "title", "creation"], in: Conversation.tableName, schema: schema)
        try requireColumns(["id", "conversationId", "creation", "role"], in: Message.tableName, schema: schema)
        try requireColumns(["id", "messageId", "type"], in: Attachment.tableName, schema: schema)

        guard let convRowId = try resolveV1ConversationRowId(identifier: identifier, db: db, state: &state) else {
            return nil
        }

        let iconExpr = optionalColumnExpr("icon", in: Conversation.tableName, schema: schema, fallbackSQL: "X''")
        let favExpr = optionalColumnExpr("isFavorite", in: Conversation.tableName, schema: schema, fallbackSQL: "0")
        let renameExpr = optionalColumnExpr("shouldAutoRename", in: Conversation.tableName, schema: schema, fallbackSQL: "1")
        let convStmt = try prepare(
            db,
            "SELECT \"id\", \"title\", \"creation\", \(iconExpr), \(favExpr), \(renameExpr) FROM \"Conversation\" WHERE \"id\" = ? LIMIT 1",
        )
        defer { sqlite3_finalize(convStmt) }
        try bindInt64(convStmt, index: 1, value: convRowId)
        let convRC = sqlite3_step(convStmt)
        if convRC == SQLITE_DONE { return nil }
        guard convRC == SQLITE_ROW else { throw queryError(db, code: convRC) }

        let convObjectId = v1ConversationObjectId(convRowId)
        let convCreation = try requiredDate(convStmt, 2, table: Conversation.tableName, objectId: convObjectId, column: "creation")
        let conversationRow = LegacyConversationRow(
            objectId: convObjectId,
            title: columnString(convStmt, 1),
            creation: convCreation,
            icon: columnData(convStmt, 3),
            isFavorite: columnBool(convStmt, 4, default: false),
            shouldAutoRename: columnBool(convStmt, 5, default: true),
            removed: false,
            modified: convCreation,
        )

        // Read V1 messages belonging to this conversation (mirrors MigrationV1ToV2).
        let thinkingExpr = optionalColumnExpr("thinkingDuration", in: Message.tableName, schema: schema, fallbackSQL: "0.0")
        let reasoningExpr = optionalColumnExpr("reasoningContent", in: Message.tableName, schema: schema, fallbackSQL: "''")
        let foldExpr = optionalColumnExpr("isThinkingFold", in: Message.tableName, schema: schema, fallbackSQL: "0")
        let docExpr = optionalColumnExpr("document", in: Message.tableName, schema: schema, fallbackSQL: "''")
        let webExpr = optionalColumnExpr("webSearchStatus", in: Message.tableName, schema: schema, fallbackSQL: "X''")
        let toolExpr = optionalColumnExpr("toolStatus", in: Message.tableName, schema: schema, fallbackSQL: "X''")
        let msgStmt = try prepare(
            db,
            """
            SELECT "id", "creation", "role", \(thinkingExpr), \(reasoningExpr), \(foldExpr), \(docExpr), \(webExpr), \(toolExpr)
            FROM "Message"
            WHERE \(rowsCondition(in: Message.tableName, where: "conversationId", state: state))
            """,
        )
        defer { sqlite3_finalize(msgStmt) }
        try bindInt64(msgStmt, index: 1, value: convRowId)

        var messages: [LegacyMessageRow] = []
        var messageCreationByV1Id: [Int64: (objectId: String, creation: Date)] = [:]
        var messageV1Ids: [Int64] = []
        while true {
            let rc = sqlite3_step(msgStmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            let msgV1Id = columnInt64(msgStmt, 0)
            let msgObjectId = v1MessageObjectId(msgV1Id)
            let creation = try requiredDate(msgStmt, 1, table: Message.tableName, objectId: msgObjectId, column: "creation")
            try messages.append(LegacyMessageRow(
                objectId: msgObjectId,
                creation: creation,
                modified: creation,
                role: columnString(msgStmt, 2),
                thinkingDuration: columnDouble(msgStmt, 3, default: 0),
                reasoningContent: columnString(msgStmt, 4),
                isThinkingFold: columnBool(msgStmt, 5, default: false),
                document: columnString(msgStmt, 6),
                webSearchStatus: requiredJSONBlob(
                    msgStmt,
                    7,
                    empty: emptyWebSearchStatus,
                    table: Message.tableName,
                    objectId: msgObjectId,
                    column: "webSearchStatus",
                ),
                toolStatus: requiredJSONBlob(
                    msgStmt,
                    8,
                    empty: emptyToolStatus,
                    table: Message.tableName,
                    objectId: msgObjectId,
                    column: "toolStatus",
                ),
                removed: false,
                metadata: nil,
            ))
            messageCreationByV1Id[msgV1Id] = (msgObjectId, creation)
            messageV1Ids.append(msgV1Id)
        }

        // Read V1 attachments ordered by `id ASC` per message, assigning `message.creation + 0.1 * index`
        // to match `MigrationV1ToV2.performDataMigration`.
        var attachments: [LegacyAttachmentRow] = []
        let nameExpr = optionalColumnExpr("name", in: Attachment.tableName, schema: schema, fallbackSQL: "''")
        let suffixExpr = optionalColumnExpr("storageSuffix", in: Attachment.tableName, schema: schema, fallbackSQL: "''")
        let previewExpr = optionalColumnExpr("previewImageData", in: Attachment.tableName, schema: schema, fallbackSQL: "X''")
        let imageExpr = optionalColumnExpr("imageRepresentation", in: Attachment.tableName, schema: schema, fallbackSQL: "X''")
        let repDocExpr = optionalColumnExpr("representedDocument", in: Attachment.tableName, schema: schema, fallbackSQL: "''")

        var perMessageIndex: [Int64: Int] = [:]
        for start in stride(from: 0, to: messageV1Ids.count, by: 500) {
            let chunk = Array(messageV1Ids[start ..< min(start + 500, messageV1Ids.count)])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let attStmt = try prepare(
                db,
                """
                SELECT "id", "messageId", "type", \(nameExpr), \(suffixExpr), \(previewExpr), \(imageExpr), \(repDocExpr)
                FROM "Attachment"
                WHERE \(rowsCondition(in: Attachment.tableName, where: "messageId", "IN (\(placeholders))", state: state))
                ORDER BY "messageId" ASC, "id" ASC
                """,
            )
            defer { sqlite3_finalize(attStmt) }
            for (idx, msgId) in chunk.enumerated() {
                try bindInt64(attStmt, index: Int32(idx + 1), value: msgId)
            }
            while true {
                let rc = sqlite3_step(attStmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
                let attV1Id = columnInt64(attStmt, 0)
                let msgV1Id = columnInt64(attStmt, 1)
                guard let msgInfo = messageCreationByV1Id[msgV1Id] else { continue }
                let offset = perMessageIndex[msgV1Id, default: 0]
                perMessageIndex[msgV1Id] = offset + 1
                let attDate = msgInfo.creation.addingTimeInterval(Double(offset) * 0.1)
                attachments.append(LegacyAttachmentRow(
                    objectId: v1AttachmentObjectId(attV1Id),
                    messageId: msgInfo.objectId,
                    type: columnString(attStmt, 2),
                    name: columnString(attStmt, 3),
                    storageSuffix: columnString(attStmt, 4),
                    previewImageData: columnData(attStmt, 5),
                    imageRepresentation: columnData(attStmt, 6),
                    representedDocument: columnString(attStmt, 7),
                    removed: false,
                    creation: attDate,
                    modified: attDate,
                    rowId: attV1Id,
                ))
            }
        }

        return LegacyConversationSnapshot(conversation: conversationRow, messages: messages, attachments: attachments)
    }

    private static func readV1ActiveConversations(db: OpaquePointer, schema: SchemaInfo) throws -> [Conversation] {
        try requireColumns(["id", "title", "creation"], in: Conversation.tableName, schema: schema)
        let iconExpr = optionalColumnExpr("icon", in: Conversation.tableName, schema: schema, fallbackSQL: "X''")
        let favExpr = optionalColumnExpr("isFavorite", in: Conversation.tableName, schema: schema, fallbackSQL: "0")
        let renameExpr = optionalColumnExpr("shouldAutoRename", in: Conversation.tableName, schema: schema, fallbackSQL: "1")
        let modelIdExpr = optionalColumnExpr("modelId", in: Conversation.tableName, schema: schema, fallbackSQL: "NULL")
        let stmt = try prepare(
            db,
            """
            SELECT "id", "title", "creation", \(iconExpr), \(favExpr), \(renameExpr), \(modelIdExpr)
            FROM "Conversation"
            ORDER BY "creation" DESC
            """,
        )
        defer { sqlite3_finalize(stmt) }
        var results: [Conversation] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            results.append(decodeV1ConversationObject(stmt))
        }
        return results
    }

    private static func readV1ActiveConversation(
        rowId: Int64,
        db: OpaquePointer,
        schema: SchemaInfo,
    ) throws -> Conversation? {
        try requireColumns(["id", "title", "creation"], in: Conversation.tableName, schema: schema)
        let iconExpr = optionalColumnExpr("icon", in: Conversation.tableName, schema: schema, fallbackSQL: "X''")
        let favExpr = optionalColumnExpr("isFavorite", in: Conversation.tableName, schema: schema, fallbackSQL: "0")
        let renameExpr = optionalColumnExpr("shouldAutoRename", in: Conversation.tableName, schema: schema, fallbackSQL: "1")
        let modelIdExpr = optionalColumnExpr("modelId", in: Conversation.tableName, schema: schema, fallbackSQL: "NULL")
        let stmt = try prepare(
            db,
            """
            SELECT "id", "title", "creation", \(iconExpr), \(favExpr), \(renameExpr), \(modelIdExpr)
            FROM "Conversation"
            WHERE "id" = ?
            LIMIT 1
            """,
        )
        defer { sqlite3_finalize(stmt) }
        try bindInt64(stmt, index: 1, value: rowId)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
        return decodeV1ConversationObject(stmt)
    }

    private static func decodeV1ConversationObject(_ stmt: OpaquePointer) -> Conversation {
        let rowId = columnInt64(stmt, 0)
        let creation = optionalDate(stmt, 2) ?? Date(timeIntervalSince1970: 0)
        let conv = Conversation(deviceId: "")
        conv.objectId = v1ConversationObjectId(rowId)
        conv.title = columnString(stmt, 1)
        conv.creation = creation
        conv.icon = columnData(stmt, 3)
        conv.isFavorite = columnBool(stmt, 4, default: false)
        conv.shouldAutoRename = columnBool(stmt, 5, default: true)
        conv.modelId = columnOptionalString(stmt, 6)
        conv.removed = false
        conv.modified = creation
        return conv
    }

    private static func readV1ActiveMessages(
        conversationRowId: Int64,
        conversationObjectId: String,
        db: OpaquePointer,
        schema: SchemaInfo,
    ) throws -> [Message] {
        try requireColumns(["id", "conversationId", "creation", "role"], in: Message.tableName, schema: schema)
        let thinkingExpr = optionalColumnExpr("thinkingDuration", in: Message.tableName, schema: schema, fallbackSQL: "0.0")
        let reasoningExpr = optionalColumnExpr("reasoningContent", in: Message.tableName, schema: schema, fallbackSQL: "''")
        let foldExpr = optionalColumnExpr("isThinkingFold", in: Message.tableName, schema: schema, fallbackSQL: "0")
        let docExpr = optionalColumnExpr("document", in: Message.tableName, schema: schema, fallbackSQL: "''")
        let webExpr = optionalColumnExpr("webSearchStatus", in: Message.tableName, schema: schema, fallbackSQL: "X''")
        let toolExpr = optionalColumnExpr("toolStatus", in: Message.tableName, schema: schema, fallbackSQL: "X''")

        let stmt = try prepare(
            db,
            """
            SELECT "id", "creation", "role", \(thinkingExpr), \(reasoningExpr), \(foldExpr), \(docExpr), \(webExpr), \(toolExpr)
            FROM "Message"
            WHERE "conversationId" = ?
            ORDER BY "creation" ASC
            """,
        )
        defer { sqlite3_finalize(stmt) }
        try bindInt64(stmt, index: 1, value: conversationRowId)
        var results: [Message] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            let rowId = columnInt64(stmt, 0)
            let creation = optionalDate(stmt, 1) ?? Date(timeIntervalSince1970: 0)
            let msg = Message(deviceId: "")
            msg.objectId = v1MessageObjectId(rowId)
            msg.conversationId = conversationObjectId
            msg.creation = creation
            msg.modified = creation
            msg.role = Message.Role(rawValue: columnString(stmt, 2)) ?? .system
            msg.thinkingDuration = columnDouble(stmt, 3, default: 0)
            msg.reasoningContent = columnString(stmt, 4)
            msg.isThinkingFold = columnBool(stmt, 5, default: false)
            msg.document = columnString(stmt, 6)
            msg.webSearchStatus = lenientJSONBlob(stmt, 7, default: emptyWebSearchStatus)
            msg.toolStatus = lenientJSONBlob(stmt, 8, default: emptyToolStatus)
            msg.removed = false
            msg.metadata = nil
            results.append(msg)
        }
        return results
    }

    private static func readV1ActiveAttachments(
        forMessageObjectId messageObjectId: String,
        db: OpaquePointer,
        schema: SchemaInfo,
    ) throws -> [Attachment] {
        guard schema.hasTable(Message.tableName), schema.isV1Table(Message.tableName) else { return [] }
        let targetLower = messageObjectId.lowercased()
        let msgStmt = try prepare(db, "SELECT \"id\", \"creation\" FROM \"Message\"")
        defer { sqlite3_finalize(msgStmt) }
        var matchedMessage: (rowId: Int64, creation: Date)?
        while true {
            let rc = sqlite3_step(msgStmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            let rowId = columnInt64(msgStmt, 0)
            if v1MessageObjectId(rowId).lowercased() == targetLower {
                matchedMessage = (rowId, optionalDate(msgStmt, 1) ?? Date(timeIntervalSince1970: 0))
                break
            }
        }
        guard let matched = matchedMessage else { return [] }

        let nameExpr = optionalColumnExpr("name", in: Attachment.tableName, schema: schema, fallbackSQL: "''")
        let suffixExpr = optionalColumnExpr("storageSuffix", in: Attachment.tableName, schema: schema, fallbackSQL: "''")
        let previewExpr = optionalColumnExpr("previewImageData", in: Attachment.tableName, schema: schema, fallbackSQL: "X''")
        let imageExpr = optionalColumnExpr("imageRepresentation", in: Attachment.tableName, schema: schema, fallbackSQL: "X''")
        let repDocExpr = optionalColumnExpr("representedDocument", in: Attachment.tableName, schema: schema, fallbackSQL: "''")
        let stmt = try prepare(
            db,
            """
            SELECT "id", "type", \(nameExpr), \(suffixExpr), \(previewExpr), \(imageExpr), \(repDocExpr)
            FROM "Attachment"
            WHERE "messageId" = ?
            ORDER BY "id" ASC
            """,
        )
        defer { sqlite3_finalize(stmt) }
        try bindInt64(stmt, index: 1, value: matched.rowId)
        var results: [Attachment] = []
        var offset = 0
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            let attRowId = columnInt64(stmt, 0)
            let date = matched.creation.addingTimeInterval(Double(offset) * 0.1)
            offset += 1
            let att = Attachment(deviceId: "")
            att.objectId = v1AttachmentObjectId(attRowId)
            att.messageId = v1MessageObjectId(matched.rowId)
            att.type = columnString(stmt, 1)
            att.name = columnString(stmt, 2)
            att.storageSuffix = columnString(stmt, 3)
            att.previewImageData = columnData(stmt, 4)
            att.imageRepresentation = columnData(stmt, 5)
            att.representedDocument = columnString(stmt, 6)
            att.removed = false
            att.creation = date
            att.modified = date
            results.append(att)
        }
        return results
    }

    // MARK: Message Text, Activity & Attachment Name Helpers

    private static func readV2MessageTexts(
        conversationID: Conversation.ID,
        roles: Set<Message.Role>,
        includesReasoning: Bool,
        hiding filter: HiddenReplyFilter?,
        db: OpaquePointer,
        schema: SchemaInfo,
    ) throws -> [MessageTextRecord] {
        try requireColumns(["objectId", "conversationId", "role", "creation"], in: Message.tableName, schema: schema)
        let sortedRoles = roles.map(\.rawValue).sorted()
        let rolePlaceholders = Array(repeating: "?", count: sortedRoles.count).joined(separator: ", ")
        let docCol = schema.hasColumn("document", in: Message.tableName) ? "m.\"document\"" : "''"
        let reasoningCol = (includesReasoning && schema.hasColumn("reasoningContent", in: Message.tableName))
            ? "m.\"reasoningContent\""
            : "''"
        let msgRemovedClause = schema.hasColumn("removed", in: Message.tableName)
            ? "AND (m.\"removed\" = 0 OR m.\"removed\" IS NULL)"
            : ""
        let hasAttExpr: String
        if filter != nil, schema.hasTable(Attachment.tableName), schema.hasColumn("messageId", in: Attachment.tableName) {
            let attRemovedClause = schema.hasColumn("removed", in: Attachment.tableName)
                ? "AND (a.\"removed\" = 0 OR a.\"removed\" IS NULL)"
                : ""
            hasAttExpr = "EXISTS(SELECT 1 FROM \"Attachment\" a WHERE a.\"messageId\" = m.\"objectId\" \(attRemovedClause))"
        } else {
            hasAttExpr = "0"
        }

        let stmt = try prepare(
            db,
            """
            SELECT m."objectId", m."role", m."creation", \(docCol), \(reasoningCol), \(hasAttExpr)
            FROM "Message" m
            WHERE m."conversationId" = ? \(msgRemovedClause) AND m."role" IN (\(rolePlaceholders))
            ORDER BY m."creation" ASC
            """,
        )
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: conversationID)
        for (idx, rawRole) in sortedRoles.enumerated() {
            try bindText(stmt, index: Int32(idx + 2), value: rawRole)
        }

        var results: [MessageTextRecord] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            guard let role = Message.Role(rawValue: columnString(stmt, 1)),
                  roles.contains(role),
                  let creation = optionalDate(stmt, 2)
            else { continue }
            var document = columnString(stmt, 3)
            let reasoning = includesReasoning ? columnString(stmt, 4) : ""
            let hasAttachments = columnBool(stmt, 5, default: false)
            if role == .assistant, let filter {
                if filter.hidesAssistantReply(
                    document: document,
                    reasoningContent: reasoning,
                    hasAttachments: hasAttachments,
                    showingReasoning: includesReasoning,
                ) {
                    continue
                }
                if filter.isEmptyReply(document) {
                    document = ""
                }
            }
            results.append(MessageTextRecord(
                id: columnString(stmt, 0),
                conversationId: conversationID,
                role: role,
                creation: creation,
                document: document,
                reasoningContent: reasoning,
            ))
        }
        return results
    }

    private static func readV1MessageTexts(
        conversationID: Conversation.ID,
        roles: Set<Message.Role>,
        includesReasoning: Bool,
        hiding filter: HiddenReplyFilter?,
        db: OpaquePointer,
        schema: SchemaInfo,
        state: inout ConnectionState,
    ) throws -> [MessageTextRecord] {
        guard let rowId = try resolveV1ConversationRowId(identifier: conversationID, db: db, state: &state) else { return [] }
        let convObjectId = v1ConversationObjectId(rowId)
        let messages = try readV1ActiveMessages(conversationRowId: rowId, conversationObjectId: convObjectId, db: db, schema: schema)
        var results: [MessageTextRecord] = []
        for message in messages where roles.contains(message.role) {
            var document = message.document
            let reasoning = includesReasoning ? message.reasoningContent : ""
            if message.role == .assistant, let filter {
                let hasAttachments: Bool
                if filter.isEmptyReply(document), schema.hasTable(Attachment.tableName) {
                    hasAttachments = !(try readV1ActiveAttachments(forMessageObjectId: message.objectId, db: db, schema: schema)).isEmpty
                } else {
                    hasAttachments = false
                }
                if filter.hidesAssistantReply(
                    document: document,
                    reasoningContent: reasoning,
                    hasAttachments: hasAttachments,
                    showingReasoning: includesReasoning,
                ) {
                    continue
                }
                if filter.isEmptyReply(document) {
                    document = ""
                }
            }
            results.append(MessageTextRecord(
                id: message.objectId,
                conversationId: conversationID,
                role: message.role,
                creation: message.creation,
                document: document,
                reasoningContent: reasoning,
            ))
        }
        return results
    }

    private static func readV2MessageActivity(
        roles: Set<Message.Role>,
        hiding filter: HiddenReplyFilter?,
        db: OpaquePointer,
        schema: SchemaInfo,
    ) throws -> [Conversation.ID: ConversationMessageActivity] {
        try requireColumns(["objectId", "conversationId", "role", "creation"], in: Message.tableName, schema: schema)
        let sortedRoles = roles.map(\.rawValue).sorted()
        let rolePlaceholders = Array(repeating: "?", count: sortedRoles.count).joined(separator: ", ")
        let msgRemovedClause = schema.hasColumn("removed", in: Message.tableName)
            ? "AND (m.\"removed\" = 0 OR m.\"removed\" IS NULL)"
            : ""

        if filter == nil {
            let stmt = try prepare(
                db,
                """
                SELECT m."conversationId", COUNT(m."objectId"), MAX(m."creation")
                FROM "Message" m
                WHERE m."role" IN (\(rolePlaceholders)) \(msgRemovedClause)
                GROUP BY m."conversationId"
                """,
            )
            defer { sqlite3_finalize(stmt) }
            for (idx, rawRole) in sortedRoles.enumerated() {
                try bindText(stmt, index: Int32(idx + 1), value: rawRole)
            }
            var result: [Conversation.ID: ConversationMessageActivity] = [:]
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
                let count = Int(columnInt64(stmt, 1))
                guard count > 0, let latest = optionalDate(stmt, 2) else { continue }
                result[columnString(stmt, 0)] = ConversationMessageActivity(messageCount: count, latestMessage: latest)
            }
            return result
        }

        let docCol = schema.hasColumn("document", in: Message.tableName) ? "m.\"document\"" : "''"
        let hasAttExpr: String
        if schema.hasTable(Attachment.tableName), schema.hasColumn("messageId", in: Attachment.tableName) {
            let attRemovedClause = schema.hasColumn("removed", in: Attachment.tableName)
                ? "AND (a.\"removed\" = 0 OR a.\"removed\" IS NULL)"
                : ""
            hasAttExpr = "EXISTS(SELECT 1 FROM \"Attachment\" a WHERE a.\"messageId\" = m.\"objectId\" \(attRemovedClause))"
        } else {
            hasAttExpr = "0"
        }
        let stmt = try prepare(
            db,
            """
            SELECT m."conversationId", m."role", m."creation", \(docCol), \(hasAttExpr)
            FROM "Message" m
            WHERE m."role" IN (\(rolePlaceholders)) \(msgRemovedClause)
            """,
        )
        defer { sqlite3_finalize(stmt) }
        for (idx, rawRole) in sortedRoles.enumerated() {
            try bindText(stmt, index: Int32(idx + 1), value: rawRole)
        }
        var result: [Conversation.ID: ConversationMessageActivity] = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            guard let role = Message.Role(rawValue: columnString(stmt, 1)),
                  roles.contains(role),
                  let creation = optionalDate(stmt, 2)
            else { continue }
            if role == .assistant, let filter {
                let document = columnString(stmt, 3)
                let hasAttachments = columnBool(stmt, 4, default: false)
                if filter.hidesAssistantReply(
                    document: document,
                    reasoningContent: "",
                    hasAttachments: hasAttachments,
                    showingReasoning: false,
                ) {
                    continue
                }
            }
            let convId = columnString(stmt, 0)
            if var existing = result[convId] {
                existing.messageCount += 1
                if creation > existing.latestMessage { existing.latestMessage = creation }
                result[convId] = existing
            } else {
                result[convId] = ConversationMessageActivity(messageCount: 1, latestMessage: creation)
            }
        }
        return result
    }

    private static func readV1MessageActivity(
        roles: Set<Message.Role>,
        hiding filter: HiddenReplyFilter?,
        db: OpaquePointer,
        schema: SchemaInfo,
    ) throws -> [Conversation.ID: ConversationMessageActivity] {
        try requireColumns(["id", "conversationId", "role", "creation"], in: Message.tableName, schema: schema)
        let docCol = schema.hasColumn("document", in: Message.tableName) ? "m.\"document\"" : "''"
        let hasAttExpr = (filter != nil && schema.hasTable(Attachment.tableName) && schema.hasColumn("messageId", in: Attachment.tableName))
            ? "EXISTS(SELECT 1 FROM \"Attachment\" a WHERE a.\"messageId\" = m.\"id\")"
            : "0"
        let stmt = try prepare(
            db,
            """
            SELECT m."conversationId", m."role", m."creation", \(docCol), \(hasAttExpr)
            FROM "Message" m
            """,
        )
        defer { sqlite3_finalize(stmt) }
        var result: [Conversation.ID: ConversationMessageActivity] = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            guard let role = Message.Role(rawValue: columnString(stmt, 1)),
                  roles.contains(role),
                  let creation = optionalDate(stmt, 2)
            else { continue }
            if role == .assistant, let filter {
                let document = columnString(stmt, 3)
                let hasAttachments = columnBool(stmt, 4, default: false)
                if filter.hidesAssistantReply(
                    document: document,
                    reasoningContent: "",
                    hasAttachments: hasAttachments,
                    showingReasoning: false,
                ) {
                    continue
                }
            }
            let convId = v1ConversationObjectId(columnInt64(stmt, 0))
            if var existing = result[convId] {
                existing.messageCount += 1
                if creation > existing.latestMessage { existing.latestMessage = creation }
                result[convId] = existing
            } else {
                result[convId] = ConversationMessageActivity(messageCount: 1, latestMessage: creation)
            }
        }
        return result
    }

    private static func readV2AttachmentNames(
        forMessages messageIDs: [Message.ID],
        db: OpaquePointer,
        schema: SchemaInfo,
    ) throws -> [Message.ID: [String]] {
        try requireColumns(["messageId"], in: Attachment.tableName, schema: schema)
        let nameCol = schema.hasColumn("name", in: Attachment.tableName) ? "\"name\"" : "''"
        let typeCol = schema.hasColumn("type", in: Attachment.tableName) ? "\"type\"" : "''"
        let removedClause = schema.hasColumn("removed", in: Attachment.tableName)
            ? "AND (\"removed\" = 0 OR \"removed\" IS NULL)"
            : ""
        let orderClause = schema.hasColumn("creation", in: Attachment.tableName)
            ? "ORDER BY \"creation\" ASC, rowid ASC"
            : "ORDER BY rowid ASC"

        var uniqueIds: [Message.ID] = []
        var seen: Set<Message.ID> = []
        for id in messageIDs where seen.insert(id).inserted {
            uniqueIds.append(id)
        }
        var result: [Message.ID: [String]] = [:]
        for start in stride(from: 0, to: uniqueIds.count, by: 500) {
            let chunk = Array(uniqueIds[start ..< min(start + 500, uniqueIds.count)])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let stmt = try prepare(
                db,
                """
                SELECT "messageId", \(nameCol), \(typeCol)
                FROM "Attachment"
                WHERE "messageId" IN (\(placeholders)) \(removedClause)
                \(orderClause)
                """,
            )
            defer { sqlite3_finalize(stmt) }
            for (idx, id) in chunk.enumerated() {
                try bindText(stmt, index: Int32(idx + 1), value: id)
            }
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
                let msgId = columnString(stmt, 0)
                let name = columnString(stmt, 1).trimmingCharacters(in: .whitespacesAndNewlines)
                let type = columnString(stmt, 2).trimmingCharacters(in: .whitespacesAndNewlines)
                result[msgId, default: []].append(name.isEmpty ? type : name)
            }
        }
        return result
    }

    private static func readV1AttachmentNames(
        forMessages messageIDs: [Message.ID],
        db: OpaquePointer,
        schema: SchemaInfo,
    ) throws -> [Message.ID: [String]] {
        var result: [Message.ID: [String]] = [:]
        var seen: Set<Message.ID> = []
        for messageID in messageIDs where seen.insert(messageID).inserted {
            let list = try readV1ActiveAttachments(forMessageObjectId: messageID, db: db, schema: schema)
            guard !list.isEmpty else { continue }
            result[messageID] = list.map { att in
                let name = att.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let type = att.type.trimmingCharacters(in: .whitespacesAndNewlines)
                return name.isEmpty ? type : name
            }
        }
        return result
    }

    // MARK: Batched Reverse Lookup Helper

    private static func batchedLowerParentLookup(
        db: OpaquePointer,
        table: String,
        childColumn: String,
        parentColumn: String,
        childLowerIds: Set<String>,
    ) throws -> Set<String> {
        let allASCII = childLowerIds.allSatisfy { $0.allSatisfy(\.isASCII) }
        var result: Set<String> = []
        if allASCII {
            let sortedIds = Array(childLowerIds)
            for start in stride(from: 0, to: sortedIds.count, by: 500) {
                let chunk = Array(sortedIds[start ..< min(start + 500, sortedIds.count)])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
                let sql = """
                SELECT "\(parentColumn)"
                FROM "\(table)"
                WHERE lower("\(childColumn)") IN (\(placeholders))
                """
                let stmt = try prepare(db, sql)
                defer { sqlite3_finalize(stmt) }
                for (idx, lowerId) in chunk.enumerated() {
                    try bindText(stmt, index: Int32(idx + 1), value: lowerId)
                }
                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE { break }
                    guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
                    result.insert(columnString(stmt, 0).lowercased())
                }
            }
            return result
        }

        let stmt = try prepare(db, "SELECT \"\(childColumn)\", \"\(parentColumn)\" FROM \"\(table)\"")
        defer { sqlite3_finalize(stmt) }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw queryError(db, code: rc) }
            if childLowerIds.contains(columnString(stmt, 0).lowercased()) {
                result.insert(columnString(stmt, 1).lowercased())
            }
        }
        return result
    }
}
