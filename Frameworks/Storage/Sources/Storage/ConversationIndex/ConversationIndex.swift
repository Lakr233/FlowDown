import Foundation
import SQLite3

/// One row of the disposable conversation index (`index.sqlite`, step 3, commit 4; mapping section 二.10).
///
/// The index is a per-device cache under `Application Support/FlowDown/Index/<root id>/index.sqlite`, excluded from
/// backups, never synced, and freely deleted and rebuilt from the `.fdconv` packages in the data area.
public struct ConversationIndexEntry: Equatable, Hashable, Sendable {
    /// Lowercased conversation id from the package header, or a deterministic placeholder id
    /// (`fdconv-pending:<packagePath>`) for a brand-new not-downloaded package whose header has not been read yet.
    public var id: String
    /// Original conversation id casing when known (equals `id` for 6.0 conversations).
    public var originalId: String
    /// Relative path under `Conversations/` (`yyyy-MM/yyyy-MM-dd/HH-mm-ss-<id8>.fdconv`).
    public var packagePath: String
    /// Creation timestamp in milliseconds (UTC).
    public var createdMs: Int64
    /// Latest title (`session_info`), or nil when unset or not downloaded yet.
    public var title: String?
    /// Latest icon (`flowdown.meta`), or nil when unset or not downloaded yet.
    public var icon: ConversationInfo.Icon?
    /// Cached icon image bytes for `.attachment` icons so launch never reads packages to render the sidebar.
    public var iconData: Data?
    public var isFavorite: Bool
    public var autoRename: Bool
    /// Timestamp in milliseconds of the latest activity in the conversation (falls back to `createdMs`).
    public var lastActivityMs: Int64
    /// Single-line collapsed preview of the latest non-system visible message (up to 140 characters).
    public var lastMessagePreview: String?
    /// Number of visible display rows on the active branch.
    public var rowCount: Int
    /// Whether the conversation has at least one visible user or assistant message row.
    public var hasChatMessages: Bool
    /// Total count of user and assistant display rows on the active branch.
    public var chatMessageCount: Int
    /// Count of user and non-empty/non-failed assistant display rows (matching `HiddenReplyFilter` without reasoning).
    public var visibleChatMessageCount: Int
    /// Latest timestamp in milliseconds among all user/assistant display rows, if any.
    public var latestChatMessageMs: Int64?
    /// Latest timestamp in milliseconds among visible (non-empty/non-failed) user/assistant display rows, if any.
    public var latestVisibleChatMessageMs: Int64?
    /// Size in bytes of `conversation.jsonl` when downloaded (`-1` when not downloaded).
    public var jsonlSize: Int64
    /// Modification date in milliseconds of `conversation.jsonl` when downloaded (`-1` when not downloaded).
    public var jsonlMtimeMs: Int64
    /// Whether the package and its `conversation.jsonl` are currently downloaded locally.
    public var isDownloaded: Bool

    public init(
        id: String,
        originalId: String? = nil,
        packagePath: String,
        createdMs: Int64,
        title: String? = nil,
        icon: ConversationInfo.Icon? = nil,
        iconData: Data? = nil,
        isFavorite: Bool = false,
        autoRename: Bool = true,
        lastActivityMs: Int64? = nil,
        lastMessagePreview: String? = nil,
        rowCount: Int = 0,
        hasChatMessages: Bool = false,
        chatMessageCount: Int = 0,
        visibleChatMessageCount: Int = 0,
        latestChatMessageMs: Int64? = nil,
        latestVisibleChatMessageMs: Int64? = nil,
        jsonlSize: Int64 = -1,
        jsonlMtimeMs: Int64 = -1,
        isDownloaded: Bool = false,
    ) {
        let lower = id.lowercased()
        self.id = lower
        self.originalId = originalId ?? lower
        self.packagePath = packagePath
        self.createdMs = createdMs
        self.title = title
        self.icon = icon
        self.iconData = iconData
        self.isFavorite = isFavorite
        self.autoRename = autoRename
        self.lastActivityMs = lastActivityMs ?? createdMs
        self.lastMessagePreview = lastMessagePreview
        self.rowCount = rowCount
        self.hasChatMessages = hasChatMessages
        self.chatMessageCount = chatMessageCount
        self.visibleChatMessageCount = visibleChatMessageCount
        self.latestChatMessageMs = latestChatMessageMs
        self.latestVisibleChatMessageMs = latestVisibleChatMessageMs
        self.jsonlSize = jsonlSize
        self.jsonlMtimeMs = jsonlMtimeMs
        self.isDownloaded = isDownloaded
    }

    public var isPlaceholderId: Bool { id.hasPrefix(ConversationIndex.placeholderIdPrefix) }
    /// Why this row stands for a package the app does not open (damaged, or a second copy); nil for a conversation.
    public var problem: ConversationPackageProblem? { ConversationIndex.packageProblem(ofRowId: id) }
    public var creationDate: Date { Date(timeIntervalSince1970: TimeInterval(createdMs) / 1000) }
    public var lastActivityDate: Date { Date(timeIntervalSince1970: TimeInterval(lastActivityMs) / 1000) }
    public var latestChatMessageDate: Date? { latestChatMessageMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) } }
    public var latestVisibleChatMessageDate: Date? { latestVisibleChatMessageMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) } }

    public var info: ConversationInfo {
        ConversationInfo(title: title, icon: icon, isFavorite: isFavorite, autoRename: autoRename)
    }
}

/// Why a package has a row of its own that is not a conversation: the row names the file, shows a red dot with the reason,
/// and is only ever read. The package is never rewritten, downloaded again or deleted because of it.
public enum ConversationPackageProblem: Equatable, Hashable, Sendable {
    /// `conversation.jsonl` cannot be read, or has no usable header.
    case unreadable
    /// Another package already holds this conversation, with the same or newer content.
    case duplicate
}

/// One message text entry stored in the `message_fts` full-text table (built in commit 4; search UI switches to it in
/// step 4 per the mapping table).
public struct ConversationIndexMessageText: Equatable, Hashable, Sendable {
    public var conversationId: String
    public var messageId: String
    public var role: String
    public var createdMs: Int64
    public var content: String

    public init(conversationId: String, messageId: String, role: String, createdMs: Int64, content: String) {
        self.conversationId = conversationId.lowercased()
        self.messageId = messageId
        self.role = role
        self.createdMs = createdMs
        self.content = content
    }
}

/// System SQLite3-backed disposable cache for conversation metadata and full-text message search (`index.sqlite`).
///
/// Uses the project's system `SQLite3` library with lightweight WAL-mode SQLite and native FTS5 (`unicode61`),
/// explicit `PRAGMA user_version`, and automatic delete-and-rebuild on version mismatch, root-id mismatch,
/// missing schema, or corruption.
public final class ConversationIndex: @unchecked Sendable {
    public static let currentSchemaVersion = 3
    public static let fileName = "index.sqlite"
    public static let placeholderIdPrefix = "fdconv-pending:"
    /// Row of a package that cannot be read. Not `placeholderIdPrefix`: a row with that prefix is downloaded.
    public static let brokenIdPrefix = "fdconv-broken:"
    /// Row of a second package of a conversation; its `originalId` is the conversation's id.
    public static let duplicateIdPrefix = "fdconv-duplicate:"

    public struct UpsertItem: Sendable {
        public var entry: ConversationIndexEntry
        public var messages: [ConversationIndexMessageText]?
        public var replaceFTS: Bool

        public init(entry: ConversationIndexEntry, messages: [ConversationIndexMessageText]? = nil, replaceFTS: Bool = false) {
            self.entry = entry
            self.messages = messages
            self.replaceFTS = replaceFTS
        }
    }

    public struct FullTextMatch: Equatable, Sendable {
        public var conversationId: String
        public var messageId: String
        public var snippet: String
    }

    public struct FullTextMessageMatch: Equatable, Sendable {
        public var conversationId: String
        public var messageId: String
        public var role: String
        public var createdMs: Int64
        public var content: String
    }

    public struct IndexError: Error, LocalizedError, Equatable {
        public let code: Int32
        public let message: String
        public var errorDescription: String? { "SQLite index error (\(code)): \(message)" }
        public var isCorruption: Bool {
            code == SQLITE_CORRUPT || code == SQLITE_NOTADB || code == SQLITE_FORMAT || code == SQLITE_SCHEMA
        }
    }

    public let fileURL: URL
    public let rootIdentity: String
    public let schemaVersion: Int

    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var _needsFullRebuild = false
    private var _rebuildCount = 0

    /// True when the index was just created fresh or wiped because of missing file, version change, root-id mismatch,
    /// or corruption, so the reconciler must perform a full newest-month-first build.
    public var needsFullRebuild: Bool { lock.withLock { _needsFullRebuild } }

    /// How many times this instance wiped and recreated the index file (tests).
    public var rebuildCount: Int { lock.withLock { _rebuildCount } }

    /// Deterministic placeholder conversation id for a not-downloaded package whose header has not been read yet.
    public static func placeholderId(forPackagePath relativePath: String) -> String {
        rowId(placeholderIdPrefix, forPackagePath: relativePath)
    }

    /// The id of a row under the place of its package. Ids are compared in lower case, so what that would change is written as
    /// in an address (`B` is `%42`): the place comes out of the id as it is, and two names that differ only there stay two.
    static func rowId(_ prefix: String, forPackagePath relativePath: String) -> String {
        relativePath.unicodeScalars.reduce(into: prefix) { id, scalar in
            if scalar == "%" || scalar.properties.lowercaseMapping != String(scalar) {
                for byte in String(scalar).utf8 { id += "%" + String(byte, radix: 16) }
            } else {
                id.unicodeScalars.append(scalar)
            }
        }
    }

    /// Extracts the relative package path from a placeholder id, or nil for a real conversation id.
    public static func packagePath(fromPlaceholderId id: String) -> String? {
        guard id.hasPrefix(placeholderIdPrefix) else { return nil }
        return packagePath(ofRowId: id)
    }

    /// The path in an id that `rowId` made.
    static func packagePath(ofRowId id: String) -> String {
        let path = String(id.drop { $0 != ":" }.dropFirst())
        return path.removingPercentEncoding ?? path
    }

    /// The problem a row id stands for, or nil for a conversation or a placeholder.
    public static func packageProblem(ofRowId id: String) -> ConversationPackageProblem? {
        let lower = id.lowercased()
        if lower.hasPrefix(brokenIdPrefix) { return .unreadable }
        if lower.hasPrefix(duplicateIdPrefix) { return .duplicate }
        return nil
    }

    /// Default cache path `Application Support/FlowDown/Index/<root id>/index.sqlite` for `area`.
    public static func defaultFileURL(for area: any DataArea) -> URL {
        let safe = sanitizedIdentity(area.identity)
        if let indexRoot = DataAreaRegistry.indexDirectory(forConversationsRoot: area.conversationsURL) {
            return indexRoot
                .appendingPathComponent(safe, isDirectory: true)
                .appendingPathComponent(fileName, isDirectory: false)
        }
        return FDConvStore.localStateFolder(forRoot: area.conversationsURL)
            .deletingLastPathComponent()
            .appendingPathComponent("Index", isDirectory: true)
            .appendingPathComponent(safe, isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
    }

    private static func sanitizedIdentity(_ identity: String) -> String {
        let safe = identity.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
        return safe.isEmpty ? "local" : safe
    }

    public init(fileURL: URL, rootIdentity: String, schemaVersion: Int = currentSchemaVersion) throws {
        self.fileURL = fileURL.standardizedFileURL
        self.rootIdentity = rootIdentity
        self.schemaVersion = schemaVersion
        try lock.withLock { try openOrRebuildLocked() }
    }

    deinit {
        lock.withLock { closeLocked() }
    }

    public func close() {
        lock.withLock { closeLocked() }
    }

    /// Runs `body` while holding the SQLite serialization lock (tests verify main-thread list lookups never contend on
    /// `ConversationIndex.lock`; Ato 5768 H4).
    func withLockForTesting(_ body: () -> Void) {
        lock.withLock(body)
    }

    public func markRebuildCompleted() {
        lock.withLock {
            _needsFullRebuild = false
            guard let db = handle else { return }
            do { try execLocked(db, "DELETE FROM index_meta WHERE key = 'building'") } catch {
                Logger.database.errorFile("[Index] cannot note that the index is whole, it is built again at the next launch: \(error.logCode)")
            }
        }
    }

    /// Deletes `index.sqlite` (and its `-wal` / `-shm` sidecars) without touching any other file, then recreates an
    /// empty schema marked for full rebuild.
    public func wipeAndRecreate() throws {
        try lock.withLock {
            closeLocked()
            removeDatabaseFilesLocked()
            _rebuildCount += 1
            try createFreshDatabaseLocked()
            _needsFullRebuild = true
        }
    }

    // MARK: Queries

    public func allDeletedIds() throws -> Set<String> {
        try lock.withLock {
            let db = try requireHandleLocked()
            let stmt = try prepareLocked(db, "SELECT id FROM deleted_markers")
            defer { sqlite3_finalize(stmt) }
            var ids: Set<String> = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw lastErrorLocked(db, code: rc) }
                if let id = columnText(stmt, 0) { ids.insert(id) }
            }
            return ids
        }
    }

    /// Replaces the cached `deleted_markers` set in one transaction so warm launch drops pre-6.0 DB rows whose
    /// deletion marker exists in `Deleted/` without scanning the data area.
    public func replaceDeletedIds(_ ids: Set<String>) throws {
        let validIds = ids.map { $0.lowercased() }.filter { ConversationDeletion.isValidMarkerConversationId($0) }
        try lock.withLock {
            let db = try requireHandleLocked()
            try inTransactionLocked(db) {
                try execLocked(db, "DELETE FROM deleted_markers")
                guard !validIds.isEmpty else { return }
                let stmt = try prepareLocked(db, "INSERT OR IGNORE INTO deleted_markers (id) VALUES (?)")
                defer { sqlite3_finalize(stmt) }
                for id in Set(validIds).sorted() {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    bindText(stmt, 1, id)
                    try stepDoneLocked(db, stmt)
                }
            }
        }
    }

    public func recordDeletedId(_ id: String) throws {
        let lower = id.lowercased()
        guard ConversationDeletion.isValidMarkerConversationId(lower) else { return }
        try lock.withLock {
            let db = try requireHandleLocked()
            let stmt = try prepareLocked(db, "INSERT OR IGNORE INTO deleted_markers (id) VALUES (?)")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, lower)
            try stepDoneLocked(db, stmt)
        }
    }

    public func removeDeletedId(_ id: String) throws {
        let lower = id.lowercased()
        try lock.withLock {
            let db = try requireHandleLocked()
            let stmt = try prepareLocked(db, "DELETE FROM deleted_markers WHERE id = ?")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, lower)
            try stepDoneLocked(db, stmt)
        }
    }

    private static let selectEntryColumnsSQL = """
        SELECT id, original_id, package_path, created_ms, title, icon_kind, icon_value, icon_data,
               is_favorite, auto_rename, last_activity_ms, last_message_preview, row_count,
               has_chat_messages, jsonl_size, jsonl_mtime_ms, is_downloaded,
               chat_message_count, visible_chat_message_count, latest_chat_ms, latest_visible_chat_ms
        FROM conversations
        """

    /// The conversations here whose icon picture is not: the package's path and the picture's file name.
    func missingIconPictures() throws -> [(packagePath: String, fileName: String)] {
        try lock.withLock {
            let db = try requireHandleLocked()
            let sql = "SELECT package_path, icon_value FROM conversations WHERE icon_kind = 'attachment' AND icon_data IS NULL AND is_downloaded = 1"
            let stmt = try prepareLocked(db, sql)
            defer { sqlite3_finalize(stmt) }
            var found: [(packagePath: String, fileName: String)] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { return found }
                guard rc == SQLITE_ROW else { throw lastErrorLocked(db, code: rc) }
                if let path = columnText(stmt, 0), let name = columnText(stmt, 1) { found.append((path, name)) }
            }
        }
    }

    public func allEntries() throws -> [ConversationIndexEntry] {
        try lock.withLock {
            let db = try requireHandleLocked()
            let sql = "\(Self.selectEntryColumnsSQL) ORDER BY created_ms DESC, id ASC"
            let stmt = try prepareLocked(db, sql)
            defer { sqlite3_finalize(stmt) }
            var entries: [ConversationIndexEntry] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw lastErrorLocked(db, code: rc) }
                entries.append(readEntry(stmt))
            }
            return entries
        }
    }

    public func entry(id: String) throws -> ConversationIndexEntry? {
        let lower = id.lowercased()
        return try lock.withLock {
            let db = try requireHandleLocked()
            let sql = "\(Self.selectEntryColumnsSQL) WHERE id = ? LIMIT 1"
            let stmt = try prepareLocked(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, lower)
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return nil }
            guard rc == SQLITE_ROW else { throw lastErrorLocked(db, code: rc) }
            return readEntry(stmt)
        }
    }

    public func entry(packagePath: String) throws -> ConversationIndexEntry? {
        try lock.withLock {
            let db = try requireHandleLocked()
            let sql = "\(Self.selectEntryColumnsSQL) WHERE package_path = ? LIMIT 1"
            let stmt = try prepareLocked(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, packagePath)
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return nil }
            guard rc == SQLITE_ROW else { throw lastErrorLocked(db, code: rc) }
            return readEntry(stmt)
        }
    }

    /// The rows of the other packages of a conversation (`duplicateIdPrefix`).
    public func duplicateEntries(ofConversationId id: String) throws -> [ConversationIndexEntry] {
        try lock.withLock {
            let db = try requireHandleLocked()
            let sql = "\(Self.selectEntryColumnsSQL) WHERE original_id = ? AND id LIKE '\(Self.duplicateIdPrefix)%' ORDER BY id ASC"
            let stmt = try prepareLocked(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, id.lowercased())
            var entries: [ConversationIndexEntry] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw lastErrorLocked(db, code: rc) }
                entries.append(readEntry(stmt))
            }
            return entries
        }
    }

    /// Queries the FTS5 full-text table (used by tests in commit 4; search UI switches to it in step 4).
    public func searchFullText(_ query: String, limit: Int = 50) throws -> [FullTextMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return try lock.withLock {
            let db = try requireHandleLocked()
            let sql = """
                SELECT conversation_id, message_id, snippet(message_fts, 4, '', '', '...', 12)
                FROM message_fts
                WHERE message_fts MATCH ?
                LIMIT ?
                """
            let stmt = try prepareLocked(db, sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, trimmed)
            sqlite3_bind_int64(stmt, 2, Int64(max(1, limit)))
            var matches: [FullTextMatch] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw lastErrorLocked(db, code: rc) }
                matches.append(FullTextMatch(
                    conversationId: columnText(stmt, 0) ?? "",
                    messageId: columnText(stmt, 1) ?? "",
                    snippet: columnText(stmt, 2) ?? "",
                ))
            }
            return matches
        }
    }

    /// Searches indexed message texts case-insensitively for `query`, returning newest matches first.
    /// Combines safe FTS5 prefix lookup (for Unicode case/diacritic folding) with a `LIKE` substring pass
    /// (for CJK, punctuation, and mid-word substrings), then verifies exact case-insensitive containment in Swift.
    public func searchMessages(matching query: String) throws -> [FullTextMessageMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return try lock.withLock {
            let db = try requireHandleLocked()
            var seen: Set<String> = []
            var results: [(createdMs: Int64, rowid: Int64, match: FullTextMessageMatch)] = []

            func collect(from stmt: OpaquePointer) throws {
                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE { break }
                    guard rc == SQLITE_ROW else { throw lastErrorLocked(db, code: rc) }
                    let convId = columnText(stmt, 0) ?? ""
                    let msgId = columnText(stmt, 1) ?? ""
                    let key = "\(convId)\0\(msgId)"
                    guard seen.insert(key).inserted else { continue }
                    let content = columnText(stmt, 4) ?? ""
                    guard content.range(of: trimmed, options: [.caseInsensitive]) != nil else { continue }
                    let createdMs = sqlite3_column_int64(stmt, 3)
                    let rowid = sqlite3_column_int64(stmt, 5)
                    results.append((
                        createdMs: createdMs,
                        rowid: rowid,
                        match: FullTextMessageMatch(
                            conversationId: convId,
                            messageId: msgId,
                            role: columnText(stmt, 2) ?? "",
                            createdMs: createdMs,
                            content: content,
                        ),
                    ))
                }
            }

            if let ftsQuery = Self.makeSafeFTS5PrefixQuery(from: [trimmed]) {
                let ftsSQL = """
                    SELECT conversation_id, message_id, role, created_ms, content, rowid
                    FROM message_fts
                    WHERE message_fts MATCH ?
                    ORDER BY created_ms DESC, rowid DESC
                    """
                if let stmt = try? prepareLocked(db, ftsSQL) {
                    defer { sqlite3_finalize(stmt) }
                    bindText(stmt, 1, ftsQuery)
                    try? collect(from: stmt)
                }
            }

            let likeSQL = """
                SELECT conversation_id, message_id, role, created_ms, content, rowid
                FROM message_fts
                WHERE content LIKE ? ESCAPE '\\'
                ORDER BY created_ms DESC, rowid DESC
                """
            let likeStmt = try prepareLocked(db, likeSQL)
            defer { sqlite3_finalize(likeStmt) }
            bindText(likeStmt, 1, Self.likePattern(for: trimmed))
            try collect(from: likeStmt)

            results.sort { lhs, rhs in
                if lhs.createdMs != rhs.createdMs { return lhs.createdMs > rhs.createdMs }
                return lhs.rowid > rhs.rowid
            }
            return results.map(\.match)
        }
    }

    /// Returns lowercased conversation IDs having at least one indexed message matching all `terms`.
    /// Acts as a fast candidate pre-filter for multi-term search (e.g. `ScriptConversationAPI` and Shortcuts).
    public func searchConversationIds(matchingAllTerms terms: [String]) throws -> Set<String> {
        let cleaned = terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return [] }
        return try lock.withLock {
            let db = try requireHandleLocked()
            var ids: Set<String> = []

            if let ftsQuery = Self.makeSafeFTS5PrefixQuery(from: cleaned) {
                let ftsSQL = "SELECT DISTINCT conversation_id FROM message_fts WHERE message_fts MATCH ?"
                if let stmt = try? prepareLocked(db, ftsSQL) {
                    defer { sqlite3_finalize(stmt) }
                    bindText(stmt, 1, ftsQuery)
                    while true {
                        let rc = sqlite3_step(stmt)
                        if rc == SQLITE_DONE { break }
                        guard rc == SQLITE_ROW else { break }
                        if let id = columnText(stmt, 0) { ids.insert(id.lowercased()) }
                    }
                }
            }

            var clauses: [String] = []
            var bindings: [String] = []
            for term in cleaned {
                let halfwidth = term.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? term
                if halfwidth != term {
                    clauses.append("(content LIKE ? ESCAPE '\\' OR content LIKE ? ESCAPE '\\')")
                    bindings.append(Self.likePattern(for: term))
                    bindings.append(Self.likePattern(for: halfwidth))
                } else {
                    clauses.append("content LIKE ? ESCAPE '\\'")
                    bindings.append(Self.likePattern(for: term))
                }
            }
            let likeSQL = "SELECT DISTINCT conversation_id FROM message_fts WHERE \(clauses.joined(separator: " AND "))"
            let likeStmt = try prepareLocked(db, likeSQL)
            defer { sqlite3_finalize(likeStmt) }
            for (idx, pattern) in bindings.enumerated() {
                bindText(likeStmt, Int32(idx + 1), pattern)
            }
            while true {
                let rc = sqlite3_step(likeStmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw lastErrorLocked(db, code: rc) }
                if let id = columnText(likeStmt, 0) { ids.insert(id.lowercased()) }
            }
            return ids
        }
    }

    private static func makeSafeFTS5PrefixQuery(from terms: [String]) -> String? {
        var tokens: [String] = []
        var seen: Set<String> = []
        for term in terms {
            let halfwidth = term.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? term
            var current = ""
            for ch in halfwidth {
                if ch.isLetter || ch.isNumber {
                    current.append(ch)
                } else if !current.isEmpty {
                    let lower = current.lowercased()
                    if seen.insert(lower).inserted { tokens.append(current) }
                    current.removeAll(keepingCapacity: true)
                }
            }
            if !current.isEmpty {
                let lower = current.lowercased()
                if seen.insert(lower).inserted { tokens.append(current) }
            }
        }
        guard !tokens.isEmpty else { return nil }
        return tokens.map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"*" }.joined(separator: " ")
    }

    private static func likePattern(for substring: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(substring.count + 4)
        for ch in substring {
            switch ch {
            case "\\", "%", "_":
                escaped.append("\\")
                escaped.append(ch)
            default:
                escaped.append(ch)
            }
        }
        return "%\(escaped)%"
    }

    public func fullTextRowCount(conversationId: String) throws -> Int {
        let lower = conversationId.lowercased()
        return try lock.withLock {
            let db = try requireHandleLocked()
            let stmt = try prepareLocked(db, "SELECT count(*) FROM message_fts_map WHERE conversation_id = ?")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, lower)
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_ROW else { throw lastErrorLocked(db, code: rc) }
            return Int(sqlite3_column_int64(stmt, 0))
        }
    }

    public func fullTextTotalRowCount() throws -> Int {
        try lock.withLock {
            let db = try requireHandleLocked()
            return try scalarIntLocked(db, "SELECT count(*) FROM message_fts")
        }
    }

    // MARK: Mutations

    public func upsert(_ entry: ConversationIndexEntry, messages: [ConversationIndexMessageText]? = nil, replaceFTS: Bool = false) throws {
        try upsertBatch([UpsertItem(entry: entry, messages: messages, replaceFTS: replaceFTS)], removingIds: [])
    }

    public func delete(ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try upsertBatch([], removingIds: ids)
    }

    public func delete(packagePath: String) throws {
        try lock.withLock {
            let db = try requireHandleLocked()
            try inTransactionLocked(db) {
                let findStmt = try prepareLocked(db, "SELECT id FROM conversations WHERE package_path = ?")
                defer { sqlite3_finalize(findStmt) }
                bindText(findStmt, 1, packagePath)
                var ids: [String] = []
                while true {
                    let rc = sqlite3_step(findStmt)
                    if rc == SQLITE_DONE { break }
                    guard rc == SQLITE_ROW else { throw lastErrorLocked(db, code: rc) }
                    if let id = columnText(findStmt, 0) { ids.append(id) }
                }
                try deleteIdsInsideTransactionLocked(db, ids: ids)
            }
        }
    }

    /// Applies deletions and upserts (including optional `message_fts` replacements) inside a single SQLite transaction
    /// using reused prepared statements for fast batch indexing on large libraries.
    public func upsertBatch(_ items: [UpsertItem], removingIds: [String]) throws {
        guard !items.isEmpty || !removingIds.isEmpty else { return }
        try lock.withLock {
            let db = try requireHandleLocked()
            try inTransactionLocked(db) {
                if !removingIds.isEmpty {
                    try deleteIdsInsideTransactionLocked(db, ids: removingIds.map { $0.lowercased() })
                }
                guard !items.isEmpty else { return }
                let upsertSQL = """
                    INSERT INTO conversations (
                        id, original_id, package_path, created_ms, title, icon_kind, icon_value, icon_data,
                        is_favorite, auto_rename, last_activity_ms, last_message_preview, row_count,
                        has_chat_messages, jsonl_size, jsonl_mtime_ms, is_downloaded,
                        chat_message_count, visible_chat_message_count, latest_chat_ms, latest_visible_chat_ms
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        original_id = excluded.original_id,
                        package_path = excluded.package_path,
                        created_ms = excluded.created_ms,
                        title = excluded.title,
                        icon_kind = excluded.icon_kind,
                        icon_value = excluded.icon_value,
                        icon_data = excluded.icon_data,
                        is_favorite = excluded.is_favorite,
                        auto_rename = excluded.auto_rename,
                        last_activity_ms = excluded.last_activity_ms,
                        last_message_preview = excluded.last_message_preview,
                        row_count = excluded.row_count,
                        has_chat_messages = excluded.has_chat_messages,
                        jsonl_size = excluded.jsonl_size,
                        jsonl_mtime_ms = excluded.jsonl_mtime_ms,
                        is_downloaded = excluded.is_downloaded,
                        chat_message_count = excluded.chat_message_count,
                        visible_chat_message_count = excluded.visible_chat_message_count,
                        latest_chat_ms = excluded.latest_chat_ms,
                        latest_visible_chat_ms = excluded.latest_visible_chat_ms
                    """
                let upsertStmt = try prepareLocked(db, upsertSQL)
                defer { sqlite3_finalize(upsertStmt) }
                let ftsDelete = try prepareFTSDeleteStatementsLocked(db)
                defer { ftsDelete.finalize() }
                let insertFTSSQL = "INSERT INTO message_fts (conversation_id, message_id, role, created_ms, content) VALUES (?, ?, ?, ?, ?)"
                let insertFTSStmt = try prepareLocked(db, insertFTSSQL)
                defer { sqlite3_finalize(insertFTSStmt) }
                let insertFTSMapSQL = "INSERT INTO message_fts_map (fts_rowid, conversation_id) VALUES (?, ?)"
                let insertFTSMapStmt = try prepareLocked(db, insertFTSMapSQL)
                defer { sqlite3_finalize(insertFTSMapStmt) }

                for item in items {
                    let e = item.entry
                    let canonicalId = e.id.lowercased()
                    let encodedIcon = Self.encodeIcon(e.icon)
                    sqlite3_reset(upsertStmt)
                    sqlite3_clear_bindings(upsertStmt)
                    bindText(upsertStmt, 1, canonicalId)
                    bindText(upsertStmt, 2, e.originalId)
                    bindText(upsertStmt, 3, e.packagePath)
                    sqlite3_bind_int64(upsertStmt, 4, e.createdMs)
                    bindOptionalText(upsertStmt, 5, e.title)
                    bindOptionalText(upsertStmt, 6, encodedIcon.kind)
                    bindOptionalText(upsertStmt, 7, encodedIcon.value)
                    bindOptionalBlob(upsertStmt, 8, e.iconData)
                    sqlite3_bind_int(upsertStmt, 9, e.isFavorite ? 1 : 0)
                    sqlite3_bind_int(upsertStmt, 10, e.autoRename ? 1 : 0)
                    sqlite3_bind_int64(upsertStmt, 11, e.lastActivityMs)
                    bindOptionalText(upsertStmt, 12, e.lastMessagePreview)
                    sqlite3_bind_int64(upsertStmt, 13, Int64(e.rowCount))
                    sqlite3_bind_int(upsertStmt, 14, e.hasChatMessages ? 1 : 0)
                    sqlite3_bind_int64(upsertStmt, 15, e.jsonlSize)
                    sqlite3_bind_int64(upsertStmt, 16, e.jsonlMtimeMs)
                    sqlite3_bind_int(upsertStmt, 17, e.isDownloaded ? 1 : 0)
                    sqlite3_bind_int64(upsertStmt, 18, Int64(e.chatMessageCount))
                    sqlite3_bind_int64(upsertStmt, 19, Int64(e.visibleChatMessageCount))
                    bindOptionalInt64(upsertStmt, 20, e.latestChatMessageMs)
                    bindOptionalInt64(upsertStmt, 21, e.latestVisibleChatMessageMs)
                    try stepDoneLocked(db, upsertStmt)

                    if item.replaceFTS {
                        try deleteFTSForConversationLocked(db, conversationId: canonicalId, statements: ftsDelete)
                        for msg in item.messages ?? [] {
                            sqlite3_reset(insertFTSStmt)
                            sqlite3_clear_bindings(insertFTSStmt)
                            bindText(insertFTSStmt, 1, canonicalId)
                            bindText(insertFTSStmt, 2, msg.messageId)
                            bindText(insertFTSStmt, 3, msg.role)
                            sqlite3_bind_int64(insertFTSStmt, 4, msg.createdMs)
                            bindText(insertFTSStmt, 5, msg.content)
                            try stepDoneLocked(db, insertFTSStmt)

                            let ftsRowId = sqlite3_last_insert_rowid(db)
                            sqlite3_reset(insertFTSMapStmt)
                            sqlite3_clear_bindings(insertFTSMapStmt)
                            sqlite3_bind_int64(insertFTSMapStmt, 1, ftsRowId)
                            bindText(insertFTSMapStmt, 2, canonicalId)
                            try stepDoneLocked(db, insertFTSMapStmt)
                        }
                    }
                }
            }
        }
    }

    // MARK: Lifecycle & Validation

    private func openOrRebuildLocked() throws {
        try prepareDirectoryLocked()
        let existed = FileManager.default.fileExists(atPath: fileURL.path)
        if !existed {
            try createFreshDatabaseLocked()
            _needsFullRebuild = true
            return
        }
        do {
            try openHandleLocked()
            try configurePragmasLocked(handle!)
            guard try validateExistingDatabaseLocked(handle!) else {
                Logger.database.infoFile("[Index] index at \(fileURL.lastPathComponent) needs rebuild (version, schema, root id, or integrity mismatch); deleting and recreating")
                closeLocked()
                removeDatabaseFilesLocked()
                _rebuildCount += 1
                try createFreshDatabaseLocked()
                _needsFullRebuild = true
                return
            }
            _needsFullRebuild = try scalarIntLocked(handle!, "SELECT count(*) FROM index_meta WHERE key = 'building'") > 0
        } catch {
            Logger.database.errorFile("[Index] index at \(fileURL.lastPathComponent) cannot be opened (\(error.logCode)); deleting and rebuilding")
            closeLocked()
            removeDatabaseFilesLocked()
            _rebuildCount += 1
            try createFreshDatabaseLocked()
            _needsFullRebuild = true
        }
    }

    private func prepareDirectoryLocked() throws {
        let manager = FileManager.default
        let folder = fileURL.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableFolder = folder
        try? mutableFolder.setResourceValues(values)
        var parent = folder.deletingLastPathComponent()
        if parent.lastPathComponent == "Index" {
            try? parent.setResourceValues(values)
        }
    }

    private func createFreshDatabaseLocked() throws {
        try prepareDirectoryLocked()
        try openHandleLocked()
        guard let db = handle else { throw IndexError(code: SQLITE_CANTOPEN, message: "missing sqlite handle") }
        try configurePragmasLocked(db)
        try inTransactionLocked(db) {
            try execLocked(db, """
                CREATE TABLE index_meta (
                    key TEXT PRIMARY KEY NOT NULL,
                    value TEXT NOT NULL
                );
                CREATE TABLE deleted_markers (
                    id TEXT PRIMARY KEY NOT NULL
                );
                CREATE TABLE conversations (
                    id TEXT PRIMARY KEY NOT NULL,
                    original_id TEXT NOT NULL,
                    package_path TEXT NOT NULL,
                    created_ms INTEGER NOT NULL,
                    title TEXT,
                    icon_kind TEXT,
                    icon_value TEXT,
                    icon_data BLOB,
                    is_favorite INTEGER NOT NULL DEFAULT 0,
                    auto_rename INTEGER NOT NULL DEFAULT 1,
                    last_activity_ms INTEGER NOT NULL,
                    last_message_preview TEXT,
                    row_count INTEGER NOT NULL DEFAULT 0,
                    has_chat_messages INTEGER NOT NULL DEFAULT 0,
                    jsonl_size INTEGER NOT NULL DEFAULT -1,
                    jsonl_mtime_ms INTEGER NOT NULL DEFAULT -1,
                    is_downloaded INTEGER NOT NULL DEFAULT 0,
                    chat_message_count INTEGER NOT NULL DEFAULT 0,
                    visible_chat_message_count INTEGER NOT NULL DEFAULT 0,
                    latest_chat_ms INTEGER,
                    latest_visible_chat_ms INTEGER
                );
                CREATE INDEX idx_conversations_created ON conversations (created_ms DESC, id ASC);
                CREATE INDEX idx_conversations_package_path ON conversations (package_path);
                CREATE VIRTUAL TABLE message_fts USING fts5(
                    conversation_id UNINDEXED,
                    message_id UNINDEXED,
                    role UNINDEXED,
                    created_ms UNINDEXED,
                    content,
                    tokenize = 'unicode61'
                );
                CREATE TABLE message_fts_map (
                    fts_rowid INTEGER PRIMARY KEY NOT NULL,
                    conversation_id TEXT NOT NULL
                );
                CREATE INDEX idx_message_fts_map_conversation ON message_fts_map (conversation_id);
                """)
            let metaStmt = try prepareLocked(db, "INSERT OR REPLACE INTO index_meta (key, value) VALUES (?, ?)")
            defer { sqlite3_finalize(metaStmt) }
            bindText(metaStmt, 1, "root_id")
            bindText(metaStmt, 2, rootIdentity)
            try stepDoneLocked(db, metaStmt)
            // Until `markRebuildCompleted`: an index whose first build was cut short is not taken for the whole list.
            try execLocked(db, "INSERT INTO index_meta (key, value) VALUES ('building', '1')")
            try execLocked(db, "PRAGMA user_version = \(schemaVersion)")
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableFile = fileURL
        try? mutableFile.setResourceValues(values)
    }

    private func validateExistingDatabaseLocked(_ db: OpaquePointer) throws -> Bool {
        guard try scalarTextLocked(db, "PRAGMA quick_check(1)") == "ok" else { return false }
        let version = try scalarIntLocked(db, "PRAGMA user_version")
        guard version == schemaVersion else { return false }
        for table in ["index_meta", "deleted_markers", "conversations", "message_fts", "message_fts_map"] {
            let count = try scalarIntLocked(db, "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = '\(table)'")
            guard count == 1 else { return false }
        }
        let stmt = try prepareLocked(db, "SELECT value FROM index_meta WHERE key = 'root_id' LIMIT 1")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, columnText(stmt, 0) == rootIdentity else { return false }
        return true
    }

    private func openHandleLocked() throws {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(fileURL.path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite open failed"
            sqlite3_close(db)
            throw IndexError(code: rc, message: message)
        }
        handle = db
    }

    private func configurePragmasLocked(_ db: OpaquePointer) throws {
        sqlite3_busy_timeout(db, 5000)
        try execLocked(db, "PRAGMA journal_mode = WAL")
        try execLocked(db, "PRAGMA synchronous = NORMAL")
        try execLocked(db, "PRAGMA temp_store = MEMORY")
    }

    private func closeLocked() {
        guard let db = handle else { return }
        sqlite3_close_v2(db)
        handle = nil
    }

    private func removeDatabaseFilesLocked() {
        let manager = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let path = fileURL.path + suffix
            if manager.fileExists(atPath: path) {
                try? manager.removeItem(atPath: path)
            }
        }
    }

    // MARK: SQLite Helpers

    private func requireHandleLocked() throws -> OpaquePointer {
        guard let handle else { throw IndexError(code: SQLITE_MISUSE, message: "index database is closed") }
        return handle
    }

    private struct FTSDeleteStatements {
        let selectRowids: OpaquePointer
        let deleteFTSByRowid: OpaquePointer
        let deleteMap: OpaquePointer

        func finalize() {
            sqlite3_finalize(selectRowids)
            sqlite3_finalize(deleteFTSByRowid)
            sqlite3_finalize(deleteMap)
        }
    }

    private func prepareFTSDeleteStatementsLocked(_ db: OpaquePointer) throws -> FTSDeleteStatements {
        let selectRowids = try prepareLocked(db, "SELECT fts_rowid FROM message_fts_map WHERE conversation_id = ?")
        do {
            let deleteFTSByRowid = try prepareLocked(db, "DELETE FROM message_fts WHERE rowid = ?")
            do {
                let deleteMap = try prepareLocked(db, "DELETE FROM message_fts_map WHERE conversation_id = ?")
                return FTSDeleteStatements(selectRowids: selectRowids, deleteFTSByRowid: deleteFTSByRowid, deleteMap: deleteMap)
            } catch {
                sqlite3_finalize(deleteFTSByRowid)
                throw error
            }
        } catch {
            sqlite3_finalize(selectRowids)
            throw error
        }
    }

    private func deleteFTSForConversationLocked(
        _ db: OpaquePointer,
        conversationId: String,
        statements: FTSDeleteStatements,
    ) throws {
        sqlite3_reset(statements.selectRowids)
        sqlite3_clear_bindings(statements.selectRowids)
        bindText(statements.selectRowids, 1, conversationId)
        var rowids: [Int64] = []
        while true {
            let rc = sqlite3_step(statements.selectRowids)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                sqlite3_reset(statements.selectRowids)
                throw lastErrorLocked(db, code: rc)
            }
            rowids.append(sqlite3_column_int64(statements.selectRowids, 0))
        }
        sqlite3_reset(statements.selectRowids)
        guard !rowids.isEmpty else { return }

        for rowid in rowids {
            sqlite3_reset(statements.deleteFTSByRowid)
            sqlite3_clear_bindings(statements.deleteFTSByRowid)
            sqlite3_bind_int64(statements.deleteFTSByRowid, 1, rowid)
            try stepDoneLocked(db, statements.deleteFTSByRowid)
        }

        sqlite3_reset(statements.deleteMap)
        sqlite3_clear_bindings(statements.deleteMap)
        bindText(statements.deleteMap, 1, conversationId)
        try stepDoneLocked(db, statements.deleteMap)
    }

    private func deleteIdsInsideTransactionLocked(_ db: OpaquePointer, ids: [String]) throws {
        guard !ids.isEmpty else { return }
        let delConv = try prepareLocked(db, "DELETE FROM conversations WHERE id = ?")
        defer { sqlite3_finalize(delConv) }
        let ftsDelete = try prepareFTSDeleteStatementsLocked(db)
        defer { ftsDelete.finalize() }
        for id in ids {
            let lower = id.lowercased()
            sqlite3_reset(delConv)
            sqlite3_clear_bindings(delConv)
            bindText(delConv, 1, lower)
            try stepDoneLocked(db, delConv)

            try deleteFTSForConversationLocked(db, conversationId: lower, statements: ftsDelete)
        }
    }

    private func inTransactionLocked(_ db: OpaquePointer, _ body: () throws -> Void) throws {
        try execLocked(db, "BEGIN IMMEDIATE")
        do {
            try body()
            try execLocked(db, "COMMIT")
        } catch {
            try? execLocked(db, "ROLLBACK")
            throw error
        }
    }

    private func execLocked(_ db: OpaquePointer, _ sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errorMessage)
        if rc != SQLITE_OK {
            let message = errorMessage.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errorMessage)
            throw IndexError(code: rc, message: message)
        }
    }

    private func prepareLocked(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else { throw lastErrorLocked(db, code: rc) }
        return stmt
    }

    private func stepDoneLocked(_ db: OpaquePointer, _ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else { throw lastErrorLocked(db, code: rc) }
    }

    private func scalarIntLocked(_ db: OpaquePointer, _ sql: String) throws -> Int {
        let stmt = try prepareLocked(db, sql)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else { throw lastErrorLocked(db, code: rc) }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func scalarTextLocked(_ db: OpaquePointer, _ sql: String) throws -> String? {
        let stmt = try prepareLocked(db, sql)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else { throw lastErrorLocked(db, code: rc) }
        return columnText(stmt, 0)
    }

    private func lastErrorLocked(_ db: OpaquePointer, code: Int32) -> IndexError {
        IndexError(code: code, message: String(cString: sqlite3_errmsg(db)))
    }

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, Self.sqliteTransient)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value { bindText(stmt, index, value) } else { sqlite3_bind_null(stmt, index) }
    }

    private func bindOptionalInt64(_ stmt: OpaquePointer, _ index: Int32, _ value: Int64?) {
        if let value { sqlite3_bind_int64(stmt, index, value) } else { sqlite3_bind_null(stmt, index) }
    }

    private func bindOptionalBlob(_ stmt: OpaquePointer, _ index: Int32, _ value: Data?) {
        guard let value, !value.isEmpty else {
            sqlite3_bind_null(stmt, index)
            return
        }
        value.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(value.count), Self.sqliteTransient)
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL, let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }

    private func columnBlob(_ stmt: OpaquePointer, _ index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0, let ptr = sqlite3_column_blob(stmt, index) else { return nil }
        return Data(bytes: ptr, count: count)
    }

    private func columnInt64(_ stmt: OpaquePointer, _ index: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, index)
    }

    private func readEntry(_ stmt: OpaquePointer) -> ConversationIndexEntry {
        let id = columnText(stmt, 0) ?? ""
        let originalId = columnText(stmt, 1) ?? id
        let packagePath = columnText(stmt, 2) ?? ""
        let createdMs = sqlite3_column_int64(stmt, 3)
        let title = columnText(stmt, 4)
        let iconKind = columnText(stmt, 5)
        let iconValue = columnText(stmt, 6)
        let iconData = columnBlob(stmt, 7)
        let isFavorite = sqlite3_column_int(stmt, 8) != 0
        let autoRename = sqlite3_column_int(stmt, 9) != 0
        let lastActivityMs = sqlite3_column_int64(stmt, 10)
        let lastMessagePreview = columnText(stmt, 11)
        let rowCount = Int(sqlite3_column_int64(stmt, 12))
        let hasChatMessages = sqlite3_column_int(stmt, 13) != 0
        let jsonlSize = sqlite3_column_int64(stmt, 14)
        let jsonlMtimeMs = sqlite3_column_int64(stmt, 15)
        let isDownloaded = sqlite3_column_int(stmt, 16) != 0
        let chatMessageCount = Int(sqlite3_column_int64(stmt, 17))
        let visibleChatMessageCount = Int(sqlite3_column_int64(stmt, 18))
        let latestChatMessageMs = columnInt64(stmt, 19)
        let latestVisibleChatMessageMs = columnInt64(stmt, 20)
        return ConversationIndexEntry(
            id: id,
            originalId: originalId,
            packagePath: packagePath,
            createdMs: createdMs,
            title: title,
            icon: Self.decodeIcon(kind: iconKind, value: iconValue),
            iconData: iconData,
            isFavorite: isFavorite,
            autoRename: autoRename,
            lastActivityMs: lastActivityMs,
            lastMessagePreview: lastMessagePreview,
            rowCount: rowCount,
            hasChatMessages: hasChatMessages,
            chatMessageCount: chatMessageCount,
            visibleChatMessageCount: visibleChatMessageCount,
            latestChatMessageMs: latestChatMessageMs,
            latestVisibleChatMessageMs: latestVisibleChatMessageMs,
            jsonlSize: jsonlSize,
            jsonlMtimeMs: jsonlMtimeMs,
            isDownloaded: isDownloaded,
        )
    }

    private static func encodeIcon(_ icon: ConversationInfo.Icon?) -> (kind: String?, value: String?) {
        switch icon {
        case let .emoji(emoji)?: ("emoji", emoji)
        case let .attachment(name)?: ("attachment", name)
        case .removed?: ("removed", nil)
        case nil: (nil, nil)
        }
    }

    private static func decodeIcon(kind: String?, value: String?) -> ConversationInfo.Icon? {
        switch kind {
        case "emoji": value.map { .emoji($0) }
        case "attachment": value.map { .attachment($0) }
        case "removed": .removed
        default: nil
        }
    }
}

/// Parses a downloaded `.fdconv` package (via coordinated off-main reads) into its index row and FTS5 message rows.
public enum ConversationPackageIndexer {
    public enum ParseOutcome: Sendable {
        case parsed(ConversationIndexEntry, [ConversationIndexMessageText])
        /// The conversation's id is in `Deleted/`: never indexed.
        case deleted(String)
        /// Missing header or unreadable file: skipped without modifying the file.
        case unreadable
    }

    public static let previewMaxLength = 140

    /// Localized empty-reply placeholder texts across all available app localizations, mirroring `MessageListView.emptyReplyPlaceholders`.
    public static let emptyReplyPlaceholders: Set<String> = {
        let keys = ["Empty message.", "Thinking finished without output any content."]
        let bundles = [Bundle.main] + Bundle.main.localizations.compactMap {
            Bundle.main.path(forResource: $0, ofType: "lproj").flatMap(Bundle.init(path:))
        }
        return Set(keys + bundles.flatMap { bundle in keys.map { bundle.localizedString(forKey: $0, value: $0, table: nil) } })
    }()

    public static func parse(
        packageURL: URL,
        relativePath: String,
        jsonlSize: Int64,
        jsonlMtimeMs: Int64,
        deletedIds: Set<String>,
    ) -> ParseOutcome {
        parse(
            packageURL: packageURL,
            relativePath: relativePath,
            jsonlSize: jsonlSize,
            jsonlMtimeMs: jsonlMtimeMs,
            isDeleted: { id, _ in deletedIds.contains(id) },
        )
    }

    public static func parse(
        packageURL: URL,
        relativePath: String,
        jsonlSize: Int64,
        jsonlMtimeMs: Int64,
        isDeleted: (String, ConversationFileContents) -> Bool,
    ) -> ParseOutcome {
        let jsonlURL = ConversationPackage.jsonlURL(package: packageURL)
        let data: Data
        do {
            data = try DataAreaFiles.read(jsonlURL)
        } catch {
            Logger.database.errorFile("[Index] cannot read \(SyncLog.package(relativePath)): \(error.logCode)")
            return .unreadable
        }
        return parse(
            jsonlData: data,
            packageURL: packageURL,
            relativePath: relativePath,
            jsonlSize: jsonlSize,
            jsonlMtimeMs: jsonlMtimeMs,
            isDeleted: isDeleted,
        )
    }

    public static func parse(
        jsonlData: Data,
        packageURL: URL,
        relativePath: String,
        jsonlSize: Int64,
        jsonlMtimeMs: Int64,
        deletedIds: Set<String>,
    ) -> ParseOutcome {
        parse(
            jsonlData: jsonlData,
            packageURL: packageURL,
            relativePath: relativePath,
            jsonlSize: jsonlSize,
            jsonlMtimeMs: jsonlMtimeMs,
            isDeleted: { id, _ in deletedIds.contains(id) },
        )
    }

    public static func parse(
        jsonlData: Data,
        packageURL: URL,
        relativePath: String,
        jsonlSize: Int64,
        jsonlMtimeMs: Int64,
        isDeleted: (String, ConversationFileContents) -> Bool,
    ) -> ParseOutcome {
        let contents = ConversationFileContents.parse(jsonlData)
        guard let rawId = contents.header?.id, !rawId.isEmpty,
              let createdMs = contents.header?.timestampMilliseconds
        else { return .unreadable }
        let id = rawId.lowercased()
        if isDeleted(id, contents) { return .deleted(id) }

        let info = ConversationInfo(contents: contents)
        var iconData: Data?
        if case let .attachment(name)? = info.icon {
            let iconURL = ConversationPackage.attachmentURL(package: packageURL, fileName: name)
            switch DataAreaItems.status(of: iconURL) {
            case .downloaded:
                iconData = try? DataAreaFiles.readIfPresent(iconURL)
            case .notDownloaded:
                try? DataAreaRegistry.area(containing: iconURL)?.startDownloading(iconURL)
            case .missing:
                break
            }
        }

        let tree = ConversationTree(contents: contents)
        let displayItems = tree.displayItems()
        var rowCount = 0
        var hasChatMessages = false
        var chatMessageCount = 0
        var visibleChatMessageCount = 0
        var latestChatMessageMs: Int64?
        var latestVisibleChatMessageMs: Int64?
        var lastActivityMs = createdMs
        var preview: String?
        var messages: [ConversationIndexMessageText] = []
        let blankCharacterSet = CharacterSet(charactersIn: HiddenReplyFilter.blankCharacters)

        for line in contents.lines where !line.isErased {
            if let ms = line.timestampMilliseconds, ms > lastActivityMs { lastActivityMs = ms }
        }

        for item in displayItems {
            guard let role = FDConvDisplayRows.rowRole(of: item) else { continue }
            rowCount += 1
            if let ms = ConversationTimestamp.milliseconds(of: item.entry.timestamp), ms > lastActivityMs {
                lastActivityMs = ms
            }
            guard role == .user || role == .assistant, let message = item.message else { continue }
            hasChatMessages = true
            let msgMs = ConversationTimestamp.milliseconds(of: item.entry.timestamp) ?? createdMs
            chatMessageCount += 1
            if latestChatMessageMs == nil || msgMs > latestChatMessageMs! {
                latestChatMessageMs = msgMs
            }
            let visibleText: String
            let ftsText: String
            let isVisibleChatMessage: Bool
            switch message {
            case let .user(user):
                visibleText = FDConvDisplayRows.texts(user.content.blocks)
                ftsText = visibleText
                isVisibleChatMessage = true
            case let .assistant(reply):
                let body = FDConvDisplayRows.texts(reply.content)
                let thinking = FDConvDisplayRows.thinkingText(reply.content)
                let hasFiles = FDConvDisplayRows.hasAttachments(reply.content)
                visibleText = reply.fd?.placeholder ?? body
                if !body.isEmpty, !thinking.isEmpty {
                    ftsText = body + "\n" + thinking
                } else {
                    ftsText = !body.isEmpty ? body : thinking
                }
                let trimmedBody = body.trimmingCharacters(in: blankCharacterSet)
                let isFailed = visibleText.hasPrefix(LegacyConversationConverter.LegacyText.errorPrefix)
                    || body.hasPrefix(LegacyConversationConverter.LegacyText.errorPrefix)
                let isEmptyDoc = reply.fd?.placeholder != nil
                    || trimmedBody.isEmpty
                    || Self.emptyReplyPlaceholders.contains(trimmedBody)
                isVisibleChatMessage = !isFailed && (!isEmptyDoc || hasFiles)
            default:
                continue
            }
            if isVisibleChatMessage {
                visibleChatMessageCount += 1
                if latestVisibleChatMessageMs == nil || msgMs > latestVisibleChatMessageMs! {
                    latestVisibleChatMessageMs = msgMs
                }
            }
            if let collapsed = collapsedSingleLinePreview(from: visibleText) {
                preview = collapsed
            }
            let trimmedFTS = ftsText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedFTS.isEmpty {
                messages.append(ConversationIndexMessageText(
                    conversationId: id,
                    messageId: item.entry.id,
                    role: role == .user ? "user" : "assistant",
                    createdMs: msgMs,
                    content: trimmedFTS,
                ))
            }
        }

        let entry = ConversationIndexEntry(
            id: id,
            originalId: rawId,
            packagePath: relativePath,
            createdMs: createdMs,
            title: info.title,
            icon: info.icon,
            iconData: iconData,
            isFavorite: info.isFavorite ?? false,
            autoRename: info.autoRename ?? true,
            lastActivityMs: lastActivityMs,
            lastMessagePreview: preview,
            rowCount: rowCount,
            hasChatMessages: hasChatMessages,
            chatMessageCount: chatMessageCount,
            visibleChatMessageCount: visibleChatMessageCount,
            latestChatMessageMs: latestChatMessageMs,
            latestVisibleChatMessageMs: latestVisibleChatMessageMs,
            jsonlSize: jsonlSize,
            jsonlMtimeMs: jsonlMtimeMs,
            isDownloaded: true,
        )
        return .parsed(entry, messages)
    }

    public static func collapsedSingleLinePreview(from text: String, maxLength: Int = previewMaxLength) -> String? {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return collapsed.count <= maxLength ? collapsed : String(collapsed.prefix(maxLength))
    }
}
