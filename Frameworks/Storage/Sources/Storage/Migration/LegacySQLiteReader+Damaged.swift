import Foundation
import Logger
import SQLite3

/// What is lost of a damaged database.
public struct LegacyDatabaseDamage: Codable, Equatable, Sendable {
    /// The conversations that were in it and cannot be read, by lowercased id.
    public var unreadableIds: Set<String>
    /// Others may be lost, too: nothing says which were there.
    public var hasUnknownLoss: Bool
    /// Nothing in it can be read, so no model or tool either.
    public var isUnreadable: Bool

    public init(unreadableIds: Set<String> = [], hasUnknownLoss: Bool = false, isUnreadable: Bool = false) {
        self.unreadableIds = unreadableIds
        self.hasUnknownLoss = hasUnknownLoss
        self.isUnreadable = isUnreadable
    }
}

/// What can be told of the conversations in a database that may be damaged.
public struct LegacyReadableConversations: Sendable {
    public var summaries: [LegacyConversationSummary] = []
    /// Set when the database failed the check: then also what could be read of it may not be whole.
    public var damage: LegacyDatabaseDamage?
}

public extension LegacySQLiteReader {
    func legacyDamage() throws -> LegacyDatabaseDamage? {
        _ = try withConnection { _, _, _ in }
        return stateLock.withLock { $0.damage }
    }

    /// Every conversation, removed ones included. Of a damaged database (`readsDamaged`) those that can still be read; throws
    /// when nothing of it can be.
    func legacyReadableConversations() throws -> LegacyReadableConversations {
        let summaries = try legacyAllConversationSummaries()
        let damage = try legacyDamage()
        if let error = stateLock.withLock({ $0.unreadableError }) { throw error }
        return LegacyReadableConversations(summaries: summaries, damage: damage)
    }
}

extension LegacySQLiteReader {
    /// How much older than it is, in seconds, everything in a damaged database counts. Whatever is wrong or missing in it is
    /// then set right by a whole copy: from the old iCloud history, from another device, or from this database once it is
    /// repaired.
    static let damagedAge = 0.002

    /// Rows looked for one by one behind what cannot be read, in each table, and as many more as could be read before. SQLite
    /// logs every one that is not found.
    private static let probedRows = 1000

    /// The tables everything is read from, with the columns they must have as of V2, and those a row is nothing without.
    private static let salvagedTables: [(name: String, columns: Set<String>, needed: Set<String>)] = [
        (
            Conversation.tableName,
            ["objectId", "title", "creation", "icon", "isFavorite", "shouldAutoRename", "removed", "modified"],
            ["id", "objectId"],
        ),
        (
            Message.tableName,
            [
                "objectId", "conversationId", "creation", "modified", "role", "thinkingDuration", "reasoningContent",
                "isThinkingFold", "document", "webSearchStatus", "toolStatus", "removed",
            ],
            [],
        ),
        (
            Attachment.tableName,
            [
                "objectId", "messageId", "type", "name", "storageSuffix", "previewImageData", "imageRepresentation",
                "representedDocument", "removed", "creation", "modified",
            ],
            [],
        ),
        (
            CloudModel.tableName,
            ["objectId", "model_identifier", "endpoint"],
            ["id", "objectId", "model_identifier", "endpoint", "removed"],
        ),
        (
            ModelContextServer.tableName,
            ["objectId", "name", "endpoint"],
            ["id", "objectId", "name", "endpoint", "removed"],
        ),
        (
            ChatTemplateRecord.tableName,
            ["objectId", "name", "prompt"],
            ["objectId", "name", "prompt", "removed"],
        ),
    ]

    /// Finds what can be read of a damaged database. Its indexes may be what is damaged, so they are not relied on.
    ///
    /// The small tables are copied into temporary ones of the same names, which then answer every query. Messages and
    /// attachments stay where they are, and a temporary table says in which rows (`rowIds`). A table that is lost is replaced by
    /// an empty one. All of that is in the temporary database: pages added to a copy that ends too early would be taken for
    /// those that are lost. No transaction is open meanwhile: in one, SQLite writes nothing more after it found damage.
    static func salvage(_ db: OpaquePointer, schema: SchemaInfo) throws -> (SchemaInfo, LegacyDatabaseDamage) {
        guard schema.hasTable(Conversation.tableName) || schema.hasTable(Message.tableName) else {
            throw LegacySQLiteError.missingTable(Conversation.tableName)
        }
        var tables = schema.tables
        var columnsByTable = schema.columnsByTable
        var hasEveryConversation = false
        for table in salvagedTables {
            let name = table.name
            let isThere = schema.isV1Table(name) || schema.columns(for: name).isSuperset(of: table.columns)
            // Only since V5.
            if !isThere, name == ChatTemplateRecord.tableName {
                tables.remove(name)
                continue
            }
            // What is read of V1 asks for the id.
            let columns = isThere ? schema.columns(for: name) : table.columns.union(["id"])
            tables.insert(name)
            columnsByTable[name] = columns
            let owner = [Message.tableName: "conversationId", Attachment.tableName: "messageId"][name]
            if owner == nil || !isThere {
                try execPragma(db, "CREATE TEMP TABLE \"\(name)\" (\(quoted(columns)))")
            }
            if let owner {
                try execPragma(db, "CREATE TEMP TABLE \"rows\(name)\" (id INTEGER PRIMARY KEY, owner, objectId)")
                if isThere {
                    let hasId = columns.contains("objectId")
                    try noteRows(of: name, columns: hasId ? [owner, "objectId"] : [owner], db: db)
                    if hasId { try dropOldCopies(in: "temp.\"rows\(name)\"", datedBy: "main.\"\(name)\"", db: db) }
                }
                try execPragma(db, "CREATE INDEX temp.\"owners\(name)\" ON \"rows\(name)\" (owner)")
            } else if isThere {
                let isWhole = try copyRows(of: name, columns: columns, needed: table.needed, db: db)
                if name == Conversation.tableName { hasEveryConversation = isWhole }
                if columns.contains("modified") {
                    try execPragma(db, "UPDATE temp.\"\(name)\" SET modified = modified - \(damagedAge) WHERE modified IS NOT NULL")
                    if columns.contains("objectId") { try dropOldCopies(in: "temp.\"\(name)\"", datedBy: "temp.\"\(name)\"", db: db) }
                }
            }
        }
        var damage = LegacyDatabaseDamage(hasUnknownLoss: !hasEveryConversation)
        if !schema.isV1Table(Conversation.tableName) {
            damage = try restoreConversations(hasAll: hasEveryConversation, hasIndex: schema.hasTable(Conversation.tableName), db: db)
            try execPragma(db, "CREATE INDEX temp.\"idsConversation\" ON \"Conversation\" (objectId)")
        }
        return (SchemaInfo(tables: tables, columnsByTable: columnsByTable), damage)
    }

    /// The rows of a damaged database's messages or attachments that belong to `owner`: to a conversation or a message.
    static func rowIds(in table: String, of owner: String, db: OpaquePointer) throws -> [Int64] {
        let statement = try prepare(db, "SELECT id FROM temp.\"rows\(table)\" WHERE owner = ? ORDER BY id")
        defer { sqlite3_finalize(statement) }
        try bindText(statement, index: 1, value: owner)
        var ids: [Int64] = []
        while sqlite3_step(statement) == SQLITE_ROW { ids.append(columnInt64(statement, 0)) }
        return ids
    }

    /// Steps `statement`. False when that cannot be read; throws when it cannot be now.
    static func isReadable(_ statement: OpaquePointer, db: OpaquePointer) throws -> Bool {
        let code = sqlite3_step(statement)
        guard code != SQLITE_ROW, code != SQLITE_DONE else { return true }
        let error = queryError(db, code: code)
        guard !error.isTemporary else { throw error }
        return false
    }

    /// Steps `statement` for the row `rowId`.
    static func isReadable(_ statement: OpaquePointer, at rowId: Int64, db: OpaquePointer) throws -> Bool {
        sqlite3_reset(statement)
        try bindInt64(statement, index: 1, value: rowId)
        return try isReadable(statement, db: db)
    }

    private static func quoted(_ columns: Set<String>) -> String {
        columns.sorted().map { "\"\($0)\"" }.joined(separator: ", ")
    }

    // MARK: Rows

    /// Goes through the rows of `table` in the order of their ids, and on behind every place that cannot be read. False when
    /// there was one.
    private static func walk(
        _ table: String,
        reading names: [String] = [],
        db: OpaquePointer,
        _ body: (OpaquePointer) throws -> Void,
    ) throws -> Bool {
        let columns = (["rowid"] + names.map { "\"\($0)\"" }).joined(separator: ", ")
        let rows = try prepare(db, "SELECT \(columns) FROM main.\"\(table)\" NOT INDEXED WHERE rowid >= ?1 ORDER BY rowid")
        defer { sqlite3_finalize(rows) }
        var isWhole = true
        var probesLeft = probedRows
        var start = Int64.min
        while true {
            var last = max(start, 0)
            var canGoOn = try isReadable(rows, at: start, db: db)
            while canGoOn, sqlite3_data_count(rows) > 0 {
                try body(rows)
                probesLeft += 1
                last = max(last, columnInt64(rows, 0))
                canGoOn = try isReadable(rows, db: db)
            }
            if canGoOn { return isWhole }
            isWhole = false
            guard let next = try nextReadable(rows, behind: last, probesLeft: &probesLeft, db: db) else { return false }
            start = next
        }
    }

    /// From where on rows can be read again behind the row `lost`. A page has the rows of a range of ids, which are not all in use.
    private static func nextReadable(_ rows: OpaquePointer, behind lost: Int64, probesLeft: inout Int, db: OpaquePointer) throws -> Int64? {
        var lost = lost
        while probesLeft > 0, lost < .max / 4 {
            if try isReadable(rows, at: lost + 1, db: db) { return lost + 1 }
            lost += 1
            probesLeft -= 1
        }
        // Further and further away, and from there back.
        var step: Int64 = 1
        while true {
            guard lost < .max / 4, step < .max / 4 else { return nil }
            if try isReadable(rows, at: lost + step, db: db) { break }
            lost += step
            step *= 2
        }
        var next = lost + step
        while next - lost > 1 {
            let middle = lost + (next - lost) / 2
            if try isReadable(rows, at: middle, db: db) { next = middle } else { lost = middle }
        }
        return next
    }

    /// Notes the first of `columns` as the owner, and the id when that is the second.
    private static func noteRows(of table: String, columns: [String], db: OpaquePointer) throws {
        let note = try prepare(db, "INSERT OR IGNORE INTO temp.\"rows\(table)\" (id, owner, objectId) VALUES (?1, ?2, ?3)")
        defer { sqlite3_finalize(note) }
        _ = try walk(table, reading: columns, db: db) { row in
            sqlite3_reset(note)
            for index in columns.indices { sqlite3_bind_value(note, Int32(index + 2), sqlite3_column_value(row, Int32(index + 1))) }
            _ = try isReadable(note, at: columnInt64(row, 0), db: db)
        }
    }

    /// 5.x writes a changed row to a new place. When the page of the old one was not written, that is still there, and may be what
    /// was deleted since. Of every id only the row that was changed last stays in `list`; its date is in the same row of `table`.
    private static func dropOldCopies(in list: String, datedBy table: String, db: OpaquePointer) throws {
        let copies = try prepare(db, """
        SELECT rowid, lower(objectId) FROM \(list)
        WHERE lower(objectId) IN (SELECT lower(objectId) FROM \(list) GROUP BY 1 HAVING COUNT(*) > 1) ORDER BY rowid
        """)
        defer { sqlite3_finalize(copies) }
        let modified = try prepare(db, "SELECT modified FROM \(table) WHERE rowid = ?1")
        defer { sqlite3_finalize(modified) }
        var newest: [String: (rowId: Int64, date: Date)] = [:]
        var old: [Int64] = []
        while sqlite3_step(copies) == SQLITE_ROW {
            let rowId = columnInt64(copies, 0), id = columnString(copies, 1)
            let isThere = try isReadable(modified, at: rowId, db: db) && sqlite3_data_count(modified) > 0
            // One without a date is the oldest.
            let date = isThere ? optionalDate(modified, 0) ?? .distantPast : .distantPast
            if let other = newest[id] {
                old.append(date < other.date ? rowId : other.rowId)
                if date < other.date { continue }
            }
            newest[id] = (rowId, date)
        }
        for rowId in old { try execPragma(db, "DELETE FROM \(list) WHERE rowid = \(rowId)") }
        if !old.isEmpty { Logger.database.infoFile("[LegacySQLite] damaged database: left out \(old.count) old row(s) in \(list)") }
    }

    /// Whether every row of `table` can be read. One of which a part cannot is copied without that, unless it is `needed`.
    private static func copyRows(of table: String, columns: Set<String>, needed: Set<String>, db: OpaquePointer) throws -> Bool {
        let all = quoted(columns)
        let source = "FROM main.\"\(table)\" NOT INDEXED WHERE rowid = ?1"
        let copy = try prepare(db, "INSERT INTO temp.\"\(table)\" (rowid, \(all)) SELECT rowid, \(all) \(source)")
        defer { sqlite3_finalize(copy) }
        @discardableResult
        func change(_ sql: String, _ rowId: Int64) throws -> Bool {
            let statement = try prepare(db, sql)
            defer { sqlite3_finalize(statement) }
            return try isReadable(statement, at: rowId, db: db)
        }
        var isWhole = true
        let hasEveryPage = try walk(table, db: db) { row in
            let rowId = columnInt64(row, 0)
            if try isReadable(copy, at: rowId, db: db) { return }
            isWhole = false
            guard try change("INSERT INTO temp.\"\(table)\" (rowid) VALUES (?1)", rowId) else { return }
            let lost = try columns.filter { column in
                try !change("UPDATE temp.\"\(table)\" SET \"\(column)\" = (SELECT \"\(column)\" \(source)) WHERE rowid = ?1", rowId)
            }
            if !lost.isDisjoint(with: needed) {
                try change("DELETE FROM temp.\"\(table)\" WHERE rowid = ?1", rowId)
            } else if table == Conversation.tableName, lost.contains("removed") {
                try change("UPDATE temp.\"\(table)\" SET removed = \(unknownRemoval) WHERE rowid = ?1", rowId)
            }
        }
        return isWhole && hasEveryPage
    }

    // MARK: Conversations

    /// Not known whether it was deleted: `restoreConversations` asks its messages.
    private static let unknownRemoval: Int64 = -1

    /// Makes conversations whose rows are lost, or a part of them, from their messages: without a title when that is lost.
    ///
    /// Only what is known to be lost: also in a whole database there can be messages without a conversation. The index of the ids
    /// has them on other pages than the rows (`hasIndex`).
    private static func restoreConversations(hasAll: Bool, hasIndex: Bool, db: OpaquePointer) throws -> LegacyDatabaseDamage {
        var rowIds: Set<Int64> = []
        var there: Set<String> = []
        var partial: [(id: String, rowId: Int64, isRemoved: Bool?, creation: Double?)] = []
        let rows = try prepare(db, "SELECT rowid, objectId, removed, creation, modified FROM temp.\"Conversation\"")
        defer { sqlite3_finalize(rows) }
        while sqlite3_step(rows) == SQLITE_ROW {
            let id = columnString(rows, 1)
            rowIds.insert(columnInt64(rows, 0))
            there.insert(id.lowercased())
            let isRemoved = columnInt64(rows, 2) == unknownRemoval ? nil : columnBool(rows, 2, default: false)
            let creation = optionalDate(rows, 3)?.timeIntervalSince1970
            if isRemoved == nil || creation == nil || optionalDate(rows, 4) == nil {
                partial.append((id, columnInt64(rows, 0), isRemoved, creation))
            }
        }

        var lost: Set<String> = []
        var isIndexWhole = false
        for order in ["ASC", "DESC"] where hasIndex && !isIndexWhole {
            let index = try prepare(db, "SELECT \"objectId\", rowid FROM main.\"Conversation\" ORDER BY \"objectId\" \(order)")
            defer { sqlite3_finalize(index) }
            var canGoOn = try isReadable(index, db: db)
            while canGoOn, sqlite3_data_count(index) > 0 {
                let id = columnString(index, 0).lowercased()
                if !rowIds.contains(columnInt64(index, 1)), !there.contains(id) { lost.insert(id) }
                canGoOn = try isReadable(index, db: db)
            }
            isIndexWhole = canGoOn
        }

        let message = try prepare(db, "SELECT \"removed\", \"creation\" FROM \"Message\" WHERE rowid = ?1")
        defer { sqlite3_finalize(message) }
        // Whether a conversation has messages, or was deleted with them, and from when the first one is. Nil when none tells.
        func messages(of id: String) throws -> (isRemoved: Bool?, first: Double?) {
            var isRemoved: Bool?
            var first: Double?
            for rowId in try Self.rowIds(in: Message.tableName, of: id, db: db) {
                guard try isReadable(message, at: rowId, db: db), sqlite3_data_count(message) > 0 else { continue }
                let isMessageRemoved = columnBool(message, 0, default: false)
                isRemoved = (isRemoved ?? true) && isMessageRemoved
                if !isMessageRemoved, let date = optionalDate(message, 1)?.timeIntervalSince1970 { first = min(first ?? date, date) }
            }
            return (isRemoved, first)
        }

        let complete = try prepare(db, """
        UPDATE temp."Conversation" SET title = COALESCE(title, ''), removed = ?2, creation = ?3, modified = COALESCE(modified, ?3) WHERE rowid = ?1
        """)
        defer { sqlite3_finalize(complete) }
        for row in partial {
            let found = try messages(of: row.id)
            if let isRemoved = row.isRemoved ?? found.isRemoved, let creation = row.creation ?? found.first ?? (isRemoved ? 0 : nil) {
                sqlite3_reset(complete)
                try bindInt64(complete, index: 2, value: isRemoved ? 1 : 0)
                sqlite3_bind_double(complete, 3, creation)
                _ = try isReadable(complete, at: row.rowId, db: db)
            } else {
                try execPragma(db, "DELETE FROM temp.\"Conversation\" WHERE rowid = \(row.rowId)")
                there.remove(row.id.lowercased())
                lost.insert(row.id.lowercased())
            }
        }

        let add = try prepare(db, """
        INSERT INTO temp."Conversation" (objectId, title, creation, icon, isFavorite, shouldAutoRename, removed, modified)
        VALUES (?1, '', ?2, X'', 0, 1, 0, 0.001)
        """)
        defer { sqlite3_finalize(add) }
        let owners = try prepare(db, "SELECT DISTINCT owner FROM temp.\"rowsMessage\" WHERE typeof(owner) = 'text' AND owner != ''")
        defer { sqlite3_finalize(owners) }
        while sqlite3_step(owners) == SQLITE_ROW {
            let id = columnString(owners, 0)
            let lower = id.lowercased()
            guard !there.contains(lower), lost.contains(lower) || !hasAll && !isIndexWhole else { continue }
            let found = try messages(of: id)
            if found.isRemoved == nil {
                lost.insert(lower)
                continue
            }
            lost.remove(lower)
            guard found.isRemoved == false else { continue }
            there.insert(lower)
            sqlite3_reset(add)
            try bindText(add, index: 1, value: id)
            sqlite3_bind_double(add, 2, found.first ?? 0)
            _ = try isReadable(add, db: db)
        }
        if !hasAll || !lost.isEmpty {
            Logger.database.infoFile("[LegacySQLite] damaged database: \(there.count) conversation(s) found, \(lost.count) cannot be read, all known: \(hasAll || isIndexWhole)")
        }
        return LegacyDatabaseDamage(unreadableIds: lost, hasUnknownLoss: !hasAll && !isIndexWhole)
    }
}
