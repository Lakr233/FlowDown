import Foundation
import Logger
import os
import SQLite3

// MARK: - Protocol

/// Strictly read-only interface over a legacy FlowDown 5.x `Objects.db` database.
///
/// Implemented by `LegacySQLiteReader` (system `SQLite3`) so 6.0 migration, temporary pre-migration overlays,
/// failed-item read-only fallbacks, and erase-all-data ID collection run strictly read-only without ever
/// mutating `Objects.db`.
public protocol LegacyDatabaseReading: AnyObject {
    var isReadOnly: Bool { get }
    var hasBackingDatabase: Bool { get }
    var hasLegacyDatabase: Bool { get }
    var databaseDir: URL { get }
    var databaseLocation: URL { get }

    func close()
    /// Looks at the database again after it could not be read (`LegacySQLiteError.isTemporary`).
    func forgetError()

    // MARK: Core Migration Queries

    /// What is lost of the database, and nil when it is whole. The rows that can be read are then in the answers of the other
    /// queries.
    func legacyDamage() throws -> LegacyDatabaseDamage?
    /// Whether `legacyDamage` is what the check of the database does not see: it was found while it was read, and what was read
    /// before may not be all there is.
    var hasHiddenDamage: Bool { get }
    /// Reads it as damaged from the beginning, as that was found when the database was like this. Nothing when it is another one by now.
    func expectHiddenDamage(_ found: OldDatabaseFingerprint?)

    func legacyAllCloudModels() throws -> [LegacyCloudModelRow]
    func legacyAllMCPServers() throws -> [LegacyMCPServerRow]
    func legacyAllChatTemplates() throws -> [LegacyChatTemplateRow]
    func legacyAllConversationSummaries() throws -> [LegacyConversationSummary]
    func legacyConversationIdentifiers() throws -> [Conversation.ID]
    func legacyConversationChangeDates() throws -> [Conversation.ID: Date]
    func legacyConversationSnapshot(identifier: Conversation.ID) throws -> LegacyConversationSnapshot?
    /// The same without attachments and with nothing of the messages but their ids, dates and whether they are removed.
    func legacyConversationDates(identifier: Conversation.ID) throws -> LegacyConversationSnapshot?
    func legacyModelLookup(localModels: [String: String]) throws -> LegacyConversationConverter.ModelLookup
    func legacyConversationLowerIds(forMessageLowerIds lowerIds: Set<String>) -> Set<String>
    func legacyMessageLowerIds(forAttachmentLowerIds lowerIds: Set<String>) -> Set<String>

    // MARK: Active Overlay, Fallback & Erase Helpers

    func conversationList() -> [Conversation]
    func conversationWith(identifier: Conversation.ID) -> Conversation?
    func conversationActiveIdentifiers() throws -> Set<Conversation.ID>
    func conversationIdentifiersByRemoval() throws -> (active: Set<Conversation.ID>, removed: Set<Conversation.ID>)
    func listMessages(within conv: Conversation.ID) -> [Message]
    func listMessageTexts(
        within conversationID: Conversation.ID,
        roles: Set<Message.Role>,
        includesReasoning: Bool,
        hiding filter: HiddenReplyFilter?,
    ) -> [MessageTextRecord]
    func messageActivity(
        roles: Set<Message.Role>,
        hiding filter: HiddenReplyFilter?,
    ) -> [Conversation.ID: ConversationMessageActivity]
    func attachment(for messageID: String) -> [Attachment]
    func attachmentNames(forMessages messageIDs: [Message.ID]) -> [Message.ID: [String]]
    func cloudModelList() -> [CloudModel]
    func cloudModel(with identifier: CloudModel.ID) -> CloudModel?
    func modelContextServerList() -> [ModelContextServer]
    func modelContextServerWith(_ identifier: ModelContextServer.ID) -> ModelContextServer?
    func templateList() -> [ChatTemplateRecord]
    func template(with identifier: ChatTemplateRecord.ID) -> ChatTemplateRecord?
}

public extension LegacyDatabaseReading {
    var isReadOnly: Bool { true }
    var hasLegacyDatabase: Bool { hasBackingDatabase }

    func forgetError() {}
    func legacyDamage() throws -> LegacyDatabaseDamage? { nil }
    var hasHiddenDamage: Bool { false }
    func expectHiddenDamage(_: OldDatabaseFingerprint?) {}
    func legacyConversationDates(identifier: Conversation.ID) throws -> LegacyConversationSnapshot? {
        try legacyConversationSnapshot(identifier: identifier)
    }

    func legacyModelLookup() throws -> LegacyConversationConverter.ModelLookup {
        try legacyModelLookup(localModels: [:])
    }
}

// MARK: - Errors

/// Errors reported by `LegacySQLiteReader` when a legacy `database.db` cannot be opened, verified, or queried.
public enum LegacySQLiteError: Error, LocalizedError, Equatable, Sendable {
    case corruptDatabase(String)
    case openFailed(code: Int32, message: String)
    case queryFailed(code: Int32, message: String)
    case missingTable(String)
    case missingColumn(table: String, column: String)
    case snapshotCopyFailed(String)

    /// The database could not be read now: the device was locked, or without free space for the copy to read from. That says
    /// nothing about what is in it.
    public var isTemporary: Bool {
        switch self {
        case .snapshotCopyFailed: true
        case let .openFailed(code, _), let .queryFailed(code, _): LegacySQLiteReader.isTemporaryCode(code)
        case .corruptDatabase, .missingTable, .missingColumn: false
        }
    }

    /// The database is not as it should be, which is not what a mistake in a query looks like.
    var saysDamaged: Bool {
        switch self {
        case .corruptDatabase, .missingTable, .missingColumn: true
        case .openFailed, .queryFailed, .snapshotCopyFailed: false
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .corruptDatabase(detail): "Legacy SQLite database is corrupt: \(detail)"
        case let .openFailed(code, message): "Unable to open legacy SQLite database (\(code)): \(message)"
        case let .queryFailed(code, message): "Legacy SQLite query failed (\(code)): \(message)"
        case let .missingTable(table): "Legacy SQLite database is missing required table \(table)"
        case let .missingColumn(table, column): "Legacy SQLite table \(table) is missing required column \(column)"
        case let .snapshotCopyFailed(detail): "Unable to create temporary read-only SQLite snapshot: \(detail)"
        }
    }
}

// MARK: - Reader Core

/// Lightweight read-only reader for FlowDown 5.x `Objects.db` built directly on system `SQLite3`.
///
/// Guarantees zero mutations and zero sidecar files (`-wal`/`-shm`) inside the original `Objects.db` folder:
/// - Absent `database.db`: `hasBackingDatabase == false`, never invokes `sqlite3_open_v2`, never creates files or folders.
/// - Clean database (no non-empty `-wal` and no non-empty `-journal`): opens directly via SQLite URI
///   `file:<encodedPath>?immutable=1` (`SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX`) + `PRAGMA query_only = ON`.
/// - Uncheckpointed `-wal` or hot `-journal`: copies `database.db` plus any existing `-wal`/`-journal` via
///   `FileManager.copyItem` (APFS clonefile CoW) into a private directory under `NSTemporaryDirectory()`, reads from
///   the isolated copy with `PRAGMA query_only = ON`, and removes the temporary directory on `close()` / `deinit`.
/// - Supports historical schemas V1 through V8 via `sqlite_master` + `PRAGMA table_info` dynamic projection, while
///   strictly throwing on corrupt headers, failed `PRAGMA quick_check(1)`, or missing core V1/V2 tables.
/// - With `readsDamaged` such a database is read as far as that goes, from a private copy: `legacyDamage` says what is lost.
public final class LegacySQLiteReader: LegacyDatabaseReading, @unchecked Sendable {
    private static let sqliteHeaderSize = 100
    private static let sqliteHeaderMagic = Data("SQLite format 3\0".utf8)
    private static let snapshotPrefix = "FlowDownLegacySnapshot-"
    private static let staleCleanupCompleted = OSAllocatedUnfairLock<Bool>(initialState: false)
    private static let liveSnapshotNames = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    static let emptyStatusId = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    static let coreTableNames: Set<String> = [
        Conversation.tableName,
        Message.tableName,
        Attachment.tableName,
        CloudModel.tableName,
        ModelContextServer.tableName,
    ]

    static let optionalPostV4TableNames: Set<String> = [
        ChatTemplateRecord.tableName,
        "ConversationSummary",
        "SyncDeferredDeletion",
    ]

    static let inspectedTableNames: [String] = [
        Conversation.tableName,
        Message.tableName,
        Attachment.tableName,
        CloudModel.tableName,
        ModelContextServer.tableName,
        ChatTemplateRecord.tableName,
        "ConversationSummary",
        "SyncDeferredDeletion",
        "SyncMetadata",
        "UploadQueue",
        "Memory",
    ]

    struct SchemaInfo {
        let tables: Set<String>
        let columnsByTable: [String: Set<String>]

        func hasTable(_ name: String) -> Bool {
            tables.contains(name)
        }

        func columns(for table: String) -> Set<String> {
            columnsByTable[table] ?? []
        }

        func hasColumn(_ column: String, in table: String) -> Bool {
            columnsByTable[table]?.contains(column) == true
        }

        /// True when `table` exists in the V1 layout (uses `id` primary key and lacks V2 `objectId`).
        func isV1Table(_ table: String) -> Bool {
            guard let cols = columnsByTable[table] else { return false }
            return cols.contains("id") && !cols.contains("objectId")
        }

        /// Infers schema version 1..8 from actual table/column presence without trusting `PRAGMA user_version`
        /// (legacy `Storage+Shrink` vacuum could reset `user_version` to 0).
        var inferredVersion: Int? {
            if isV1Table(Conversation.tableName), isV1Table(Message.tableName) {
                return 1
            }
            let syncedColumns: Set<String> = ["objectId", "deviceId", "removed", "modified"]
            let v2Core = [
                Conversation.tableName,
                Message.tableName,
                Attachment.tableName,
                CloudModel.tableName,
                ModelContextServer.tableName,
            ]
            guard v2Core.allSatisfy({ columnsByTable[$0]?.isSuperset(of: syncedColumns) == true }) else {
                return nil
            }
            if hasTable(ChatTemplateRecord.tableName) {
                if !hasTable("ConversationSummary") { return 5 }
                if !hasTable("SyncDeferredDeletion") { return 6 }
                return hasTable("Memory") ? 7 : 8
            }
            if hasColumn("bodyFields", in: CloudModel.tableName)
                || hasColumn("body_fields", in: CloudModel.tableName)
                || hasColumn("response_format", in: CloudModel.tableName)
            {
                return 4
            }
            if hasColumn("metadata", in: Message.tableName) {
                return 3
            }
            return 2
        }
    }

    struct V1Cache {
        var conversationRowIdByLowerUUID: [String: Int64] = [:]
        var loadedConversations = false
    }

    struct ConnectionState {
        var handle: OpaquePointer?
        var snapshotDir: URL?
        var usedSnapshotCopy = false
        /// Set when it is damaged, and read as far as that goes (`readsDamaged`).
        var damage: LegacyDatabaseDamage?
        /// The database as it was when it turned out to be damaged where the check sees nothing. Kept when it is closed.
        var hiddenDamage: OldDatabaseFingerprint?
        /// How much older than it is a message or an attachment of a damaged one counts (`damagedAge`). Where the check sees nothing, what
        /// can be read is whole, and may have been moved before without the message it hangs under: as old as then, it goes back to that one.
        var damagedRowAge: TimeInterval { hiddenDamage == nil ? LegacySQLiteReader.damagedAge : 0 }
        /// Why nothing at all can be read of a damaged one. Queries then find it empty.
        var unreadableError: (any Error)?
        var schema: SchemaInfo?
        var openError: (any Error)?
        var hasAttemptedOpen = false
        var openCount = 0
        var cachedConversationExactStmt: OpaquePointer?
        var cachedConversationLowerStmt: OpaquePointer?
        var cachedMessagesByConversationStmt: OpaquePointer?
        var v1Cache = V1Cache()
    }

    public var isReadOnly: Bool { true }
    public let hasBackingDatabase: Bool
    public let databaseDir: URL
    public let databaseLocation: URL
    /// Whether a damaged database is read as far as that goes, and not refused.
    let readsDamaged: Bool

    let stateLock = OSAllocatedUnfairLock<ConnectionState>(initialState: ConnectionState())

    /// Opens a read-only reader targeting `<databaseDir>/database.db`.
    /// Never creates `databaseDir` or any files on disk; actual SQLite opening is deferred until first query.
    public init(databaseDir: URL, readsDamaged: Bool = false) {
        let standardizedDir = databaseDir.standardizedFileURL
        let location = standardizedDir.appendingPathComponent("database.db", isDirectory: false)
        self.databaseDir = standardizedDir
        self.databaseLocation = location
        self.readsDamaged = readsDamaged
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: location.path, isDirectory: &isDirectory)
        hasBackingDatabase = exists && !isDirectory.boolValue
    }

    /// Convenience initializer matching `Storage(documentsDirectory:baseName:)`.
    public convenience init(documentsDirectory: URL, baseName: String, readsDamaged: Bool = false) {
        self.init(databaseDir: documentsDirectory.appendingPathComponent("\(baseName).db", isDirectory: true), readsDamaged: readsDamaged)
    }

    /// Returns a read-only reader for the app's default legacy `Documents/Objects(+Debug).db` directory. 5.x never looked for
    /// damage, so people can have some without knowing.
    public static func main() -> LegacySQLiteReader {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return LegacySQLiteReader(documentsDirectory: documents, baseName: Storage.databaseBaseName, readsDamaged: true)
    }

    deinit {
        stateLock.withLock { Self.closeLocked(&$0) }
    }

    /// Releases the underlying SQLite handle, cached prepared statements, and any private WAL/journal snapshot folder.
    /// Safe to call multiple times (for example when migration finishes with zero failures or before resetting data).
    public func close() {
        stateLock.withLock { Self.closeLocked(&$0) }
    }

    public func forgetError() {
        stateLock.withLock { if $0.openError != nil { Self.closeLocked(&$0) } }
    }

    public var hasHiddenDamage: Bool {
        stateLock.withLock { $0.hiddenDamage != nil && $0.damage != nil }
    }

    public func expectHiddenDamage(_ found: OldDatabaseFingerprint?) {
        guard readsDamaged, let found, found == OldDatabaseFingerprint(databaseAt: databaseLocation) else { return }
        stateLock.withLock { state in
            guard state.hiddenDamage != found else { return }
            if state.damage == nil { Self.closeLocked(&state) }
            state.hiddenDamage = found
        }
    }

    // MARK: Active Snapshot Protection (DataMaintenance Clean Up)

    /// Snapshot directory names under `NSTemporaryDirectory()` currently owned by live `LegacySQLiteReader` instances.
    public static var activeSnapshotDirectoryNames: Set<String> {
        liveSnapshotNames.withLock { $0 }
    }

    /// Returns true when `directoryName` belongs to an active `LegacySQLiteReader` private WAL/journal snapshot
    /// under `NSTemporaryDirectory()` and must be skipped by temporary-file cleanup.
    public static func isProtectedTemporaryDirectory(_ directoryName: String) -> Bool {
        liveSnapshotNames.withLock { $0.contains(directoryName) }
    }

    // MARK: Package Inspection Helpers (Tests & Diagnostics)

    package var isOpen: Bool {
        stateLock.withLock { $0.handle != nil }
    }

    /// How often the database was opened, each time with a check of the whole file.
    package var openCount: Int {
        stateLock.withLock { $0.openCount }
    }

    package var usedSnapshotCopy: Bool {
        stateLock.withLock { $0.usedSnapshotCopy }
    }

    package var activeSnapshotDirectoryURL: URL? {
        stateLock.withLock { $0.snapshotDir }
    }

    package func inferredSchemaVersion() throws -> Int? {
        let result: Int?? = try withConnection { _, schema, _ -> Int? in
            schema.inferredVersion
        }
        return result ?? nil
    }

    package func detectedTableNames() throws -> Set<String> {
        try withConnection { _, schema, _ in
            schema.tables
        } ?? []
    }

    // MARK: Connection Management

    /// Executes `body` under the reader's serialization lock with an opened, integrity-checked read-only handle.
    /// Returns `nil` when no backing `database.db` exists, or nothing of a damaged one can be read (`readsDamaged`); throws when
    /// the backing database is corrupt or unreadable.
    func withConnection<T>(_ body: (OpaquePointer, SchemaInfo, inout ConnectionState) throws -> T) throws -> T? {
        guard hasBackingDatabase else { return nil }
        let waited = MigrationTimes.wait(for: .lock)
        return try stateLock.withLock { state in
            waited?()
            guard let (db, schema) = try ensureOpenLocked(&state) else { return nil }
            do {
                return try body(db, schema, &state)
            } catch let error as LegacySQLiteError where readsDamaged && state.damage == nil && error.saysDamaged {
                // The check does not see everything, for example an index that does not fit its table.
                Self.closeLocked(&state)
                state.hiddenDamage = OldDatabaseFingerprint(databaseAt: databaseLocation)
                guard let (db, schema) = try openDamagedLocked(&state) else { return nil }
                return try body(db, schema, &state)
            } catch let error as LegacySQLiteError {
                if case let .queryFailed(code, message) = error, Self.isCorruptionCode(code) {
                    let corrupt = LegacySQLiteError.corruptDatabase(message)
                    state.openError = corrupt
                    throw corrupt
                }
                throw error
            }
        }
    }

    private func ensureOpenLocked(_ state: inout ConnectionState) throws -> (OpaquePointer, SchemaInfo)? {
        if let cachedError = state.openError {
            throw cachedError
        }
        if state.unreadableError != nil { return nil }
        if let handle = state.handle, let schema = state.schema {
            return (handle, schema)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: databaseLocation.path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else {
            return nil
        }

        state.hasAttemptedOpen = true
        state.openCount += 1
        Self.cleanupStaleSnapshotsIfNeeded()

        do {
            try validateHeader(at: databaseLocation)
            if let hidden = state.hiddenDamage, hidden == OldDatabaseFingerprint(databaseAt: databaseLocation) {
                throw LegacySQLiteError.corruptDatabase("found while it was read")
            }

            let walURL = URL(fileURLWithPath: databaseLocation.path + "-wal")
            let journalURL = URL(fileURLWithPath: databaseLocation.path + "-journal")
            let hasNonEmptyWAL = Self.nonEmptyFileSize(at: walURL) > 0
            let hasNonEmptyJournal = Self.nonEmptyFileSize(at: journalURL) > 0

            let openedHandle: OpaquePointer
            if !hasNonEmptyWAL, !hasNonEmptyJournal {
                openedHandle = try Self.openImmutable(at: databaseLocation)
                state.usedSnapshotCopy = false
            } else {
                let (handle, snapshotDir) = try Self.openViaPrivateSnapshot(
                    databaseLocation: databaseLocation,
                    walURL: walURL,
                    journalURL: journalURL,
                    hasNonEmptyWAL: hasNonEmptyWAL,
                    hasNonEmptyJournal: hasNonEmptyJournal,
                )
                openedHandle = handle
                state.snapshotDir = snapshotDir
                state.usedSnapshotCopy = true
            }

            state.handle = openedHandle
            try Self.verifyQuickCheck(openedHandle)
            let schema = try Self.loadSchema(openedHandle)
            state.schema = schema
            return (openedHandle, schema)
        } catch {
            Self.closeLocked(&state)
            if readsDamaged, (error as? LegacySQLiteError)?.isTemporary == false {
                return try openDamagedLocked(&state)
            }
            state.openError = error
            state.hasAttemptedOpen = true
            throw error
        }
    }

    /// Opens a private copy of a damaged database without the check, with what can be read of it (`salvage`). Nil when that is
    /// nothing.
    private func openDamagedLocked(_ state: inout ConnectionState) throws -> (OpaquePointer, SchemaInfo)? {
        do {
            return try openDamagedCopyLocked(&state)
        } catch {
            Self.closeLocked(&state)
            state.hasAttemptedOpen = true
            guard (error as? LegacySQLiteError)?.isTemporary == false else {
                state.openError = error
                throw error
            }
            Logger.database.errorFile("[LegacySQLite] nothing can be read of a damaged database: \(error.logCode)")
            state.unreadableError = error
            state.damage = LegacyDatabaseDamage(hasUnknownLoss: true, isUnreadable: true)
            return nil
        }
    }

    private func openDamagedCopyLocked(_ state: inout ConnectionState) throws -> (OpaquePointer, SchemaInfo) {
        let manager = FileManager.default
        let folderName = "\(Self.snapshotPrefix)\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"
        let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent(folderName, isDirectory: true)
        _ = Self.liveSnapshotNames.withLock { $0.insert(folderName) }
        state.snapshotDir = folder
        state.usedSnapshotCopy = true
        let copy = folder.appendingPathComponent("database.db", isDirectory: false)
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try manager.copyItem(at: databaseLocation, to: copy)
            for suffix in ["-wal", "-journal"] where Self.nonEmptyFileSize(at: URL(fileURLWithPath: databaseLocation.path + suffix)) > 0 {
                try manager.copyItem(atPath: databaseLocation.path + suffix, toPath: copy.path + suffix)
            }
            try Self.makeWritableForSnapshotRecovery(in: folder)
            // Without the number of pages in the header (at byte 28) the size of the file counts: otherwise nothing is read of
            // one that ends too early.
            let file = try FileHandle(forUpdating: copy)
            defer { try? file.close() }
            try file.seek(toOffset: 28)
            try file.write(contentsOf: Data(count: 4))
        } catch {
            throw LegacySQLiteError.snapshotCopyFailed(error.localizedDescription)
        }

        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(copy.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil)
        state.handle = handle
        guard rc == SQLITE_OK, let db = handle else {
            throw LegacySQLiteError.openFailed(code: rc, message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)")
        }
        let (schema, damage) = try Self.salvage(db, schema: Self.loadSchema(db))
        try Self.execPragma(db, "PRAGMA query_only = ON")
        state.schema = schema
        state.damage = damage
        return (db, schema)
    }

    private static func closeLocked(_ state: inout ConnectionState) {
        if let stmt = state.cachedConversationExactStmt {
            sqlite3_finalize(stmt)
            state.cachedConversationExactStmt = nil
        }
        if let stmt = state.cachedConversationLowerStmt {
            sqlite3_finalize(stmt)
            state.cachedConversationLowerStmt = nil
        }
        if let stmt = state.cachedMessagesByConversationStmt {
            sqlite3_finalize(stmt)
            state.cachedMessagesByConversationStmt = nil
        }
        if let handle = state.handle {
            sqlite3_close_v2(handle)
            state.handle = nil
        }
        if let snapshotDir = state.snapshotDir {
            let name = snapshotDir.lastPathComponent
            try? FileManager.default.removeItem(at: snapshotDir)
            _ = liveSnapshotNames.withLock { $0.remove(name) }
            state.snapshotDir = nil
        }
        state.schema = nil
        state.openError = nil
        state.hasAttemptedOpen = false
        state.usedSnapshotCopy = false
        state.damage = nil
        state.unreadableError = nil
        state.v1Cache = V1Cache()
    }

    private func validateHeader(at url: URL) throws {
        let header: Data
        do {
            let fileHandle = try FileHandle(forReadingFrom: url)
            defer { try? fileHandle.close() }
            header = try fileHandle.read(upToCount: Self.sqliteHeaderSize) ?? Data()
        } catch {
            throw LegacySQLiteError.openFailed(code: SQLITE_CANTOPEN, message: "cannot read header: \(error.localizedDescription)")
        }
        guard header.count == Self.sqliteHeaderSize,
              header.prefix(Self.sqliteHeaderMagic.count) == Self.sqliteHeaderMagic
        else {
            throw LegacySQLiteError.corruptDatabase("invalid SQLite format 3 header (\(header.count) bytes)")
        }
    }

    private static func openImmutable(at url: URL) throws -> OpaquePointer {
        let uri = sqliteImmutableURI(for: url)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        let rc = sqlite3_open_v2(uri, &handle, flags, nil)
        guard rc == SQLITE_OK, let db = handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close_v2(handle) }
            if isCorruptionCode(rc) {
                throw LegacySQLiteError.corruptDatabase(message)
            }
            throw LegacySQLiteError.openFailed(code: rc, message: message)
        }
        do {
            try execPragma(db, "PRAGMA query_only = ON")
        } catch {
            sqlite3_close_v2(db)
            throw error
        }
        return db
    }

    /// Percent-encodes path characters significant to SQLite `file:` URIs (`%`, `?`, `#`).
    static func sqliteImmutableURI(for url: URL) -> String {
        let encoded = url.path
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "?", with: "%3F")
            .replacingOccurrences(of: "#", with: "%23")
        return "file:\(encoded)?immutable=1"
    }

    private static func openViaPrivateSnapshot(
        databaseLocation: URL,
        walURL: URL,
        journalURL: URL,
        hasNonEmptyWAL: Bool,
        hasNonEmptyJournal: Bool,
    ) throws -> (OpaquePointer, URL) {
        let fm = FileManager.default
        let pid = ProcessInfo.processInfo.processIdentifier
        let folderName = "\(snapshotPrefix)\(pid)-\(UUID().uuidString)"
        let snapshotDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
        _ = liveSnapshotNames.withLock { $0.insert(folderName) }

        do {
            try fm.createDirectory(at: snapshotDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let copiedDB = snapshotDir.appendingPathComponent("database.db", isDirectory: false)
            try fm.copyItem(at: databaseLocation, to: copiedDB)
            if hasNonEmptyWAL, fm.fileExists(atPath: walURL.path) {
                let copiedWAL = URL(fileURLWithPath: copiedDB.path + "-wal")
                try fm.copyItem(at: walURL, to: copiedWAL)
            }
            if hasNonEmptyJournal, fm.fileExists(atPath: journalURL.path) {
                let copiedJournal = URL(fileURLWithPath: copiedDB.path + "-journal")
                try fm.copyItem(at: journalURL, to: copiedJournal)
            }

            if hasNonEmptyJournal {
                // Roll back uncommitted hot-journal pages on our isolated private snapshot copy only.
                try makeWritableForSnapshotRecovery(in: snapshotDir)
                try recoverSnapshotReadWriteOnce(at: copiedDB)
            }

            do {
                let handle = try openReadOnlyFile(at: copiedDB)
                do {
                    try probeSnapshotReadable(handle)
                } catch {
                    sqlite3_close_v2(handle)
                    throw error
                }
                return (handle, snapshotDir)
            } catch {
                // If an uncheckpointed WAL without `-shm` requires read-write recovery on the isolated copy
                // (for example when `database.db` / `-wal` were copied with 0o444 read-only permissions),
                // run one recovery pass on the private temp copy and reopen strictly read-only.
                if hasNonEmptyWAL {
                    try makeWritableForSnapshotRecovery(in: snapshotDir)
                    try recoverSnapshotReadWriteOnce(at: copiedDB)
                    let handle = try openReadOnlyFile(at: copiedDB)
                    do {
                        try probeSnapshotReadable(handle)
                    } catch {
                        sqlite3_close_v2(handle)
                        throw error
                    }
                    return (handle, snapshotDir)
                }
                throw error
            }
        } catch {
            try? fm.removeItem(at: snapshotDir)
            _ = liveSnapshotNames.withLock { $0.remove(folderName) }
            if let sqliteError = error as? LegacySQLiteError {
                throw sqliteError
            }
            throw LegacySQLiteError.snapshotCopyFailed(error.localizedDescription)
        }
    }

    private static func makeWritableForSnapshotRecovery(in directory: URL) throws {
        let fm = FileManager.default
        let items = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for item in items {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: item.path)
        }
    }

    private static func recoverSnapshotReadWriteOnce(at fileURL: URL) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(fileURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let db = handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close_v2(handle) }
            if isCorruptionCode(rc) {
                throw LegacySQLiteError.corruptDatabase(message)
            }
            throw LegacySQLiteError.openFailed(code: rc, message: message)
        }
        defer { sqlite3_close_v2(db) }
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master LIMIT 1", -1, &stmt, nil)
        if let stmt {
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        } else if isCorruptionCode(prepRC) {
            throw LegacySQLiteError.corruptDatabase(String(cString: sqlite3_errmsg(db)))
        }
    }

    private static func openReadOnlyFile(at url: URL) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let db = handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close_v2(handle) }
            if isCorruptionCode(rc) {
                throw LegacySQLiteError.corruptDatabase(message)
            }
            throw LegacySQLiteError.openFailed(code: rc, message: message)
        }
        do {
            try execPragma(db, "PRAGMA query_only = ON")
        } catch {
            sqlite3_close_v2(db)
            throw error
        }
        return db
    }

    /// Forces SQLite to read disk pages and attach any `-wal` index so read-time WAL recovery errors surface inside
    /// `openViaPrivateSnapshot` (where the read-write recovery fallback on the isolated private copy can handle them).
    private static func probeSnapshotReadable(_ db: OpaquePointer) throws {
        let stmt = try prepare(db, "SELECT 1 FROM sqlite_master LIMIT 1")
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW || rc == SQLITE_DONE else {
            throw queryError(db, code: rc)
        }
    }

    private static func verifyQuickCheck(_ db: OpaquePointer) throws {
        let stmt = try prepare(db, "PRAGMA quick_check(1)")
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else {
            let message = String(cString: sqlite3_errmsg(db))
            if isTemporaryCode(rc) { throw LegacySQLiteError.queryFailed(code: rc, message: message) }
            throw LegacySQLiteError.corruptDatabase("quick_check failed (\(rc)): \(message)")
        }
        let result = columnString(stmt, 0)
        guard result == "ok" else {
            // A page that cannot be read now is reported like one that is damaged, with the code of the error.
            if let code = result.components(separatedBy: "error code=").dropFirst().first.flatMap({ Int32($0.prefix { $0.isNumber }) }),
               isTemporaryCode(code)
            {
                throw LegacySQLiteError.queryFailed(code: code, message: result)
            }
            throw LegacySQLiteError.corruptDatabase("quick_check reported: \(result)")
        }
    }

    private static func loadSchema(_ db: OpaquePointer) throws -> SchemaInfo {
        var tables: Set<String> = []
        do {
            let stmt = try prepare(db, "SELECT name FROM sqlite_master WHERE type = 'table'")
            defer { sqlite3_finalize(stmt) }
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    throw queryError(db, code: rc)
                }
                tables.insert(columnString(stmt, 0))
            }
        }

        var columnsByTable: [String: Set<String>] = [:]
        for table in inspectedTableNames where tables.contains(table) {
            let stmt = try prepare(db, "PRAGMA table_info(\"\(table)\")")
            defer { sqlite3_finalize(stmt) }
            var cols: Set<String> = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    throw queryError(db, code: rc)
                }
                cols.insert(columnString(stmt, 1))
            }
            columnsByTable[table] = cols
        }

        return SchemaInfo(tables: tables, columnsByTable: columnsByTable)
    }

    private static func cleanupStaleSnapshotsIfNeeded() {
        let shouldRun = staleCleanupCompleted.withLock { done -> Bool in
            if done { return false }
            done = true
            return true
        }
        guard shouldRun else { return }
        removeStaleSnapshots()
    }

    /// Deletes the private copies of databases that nobody reads any more: the app was closed before it could.
    public static func removeStaleSnapshots() {
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil) else {
            return
        }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        // After the folder was listed: a copy has its name here before it is made.
        let active = liveSnapshotNames.withLock { $0 }
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix(snapshotPrefix), !active.contains(name) else { continue }
            let suffix = name.dropFirst(snapshotPrefix.count)
            guard let dashIndex = suffix.firstIndex(of: "-"),
                  let pid = Int32(suffix[..<dashIndex])
            else { continue }
            // Only remove snapshots left behind by processes that are no longer running. One of those may have had the id of
            // this one, whose own are all in `active`.
            if pid == currentPID || kill(pid, 0) != 0 && errno == ESRCH {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }

    private static func nonEmptyFileSize(at url: URL) -> UInt64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber
        else { return 0 }
        return size.uint64Value
    }

    // MARK: SQLite Statement & Column Primitives

    static func isCorruptionCode(_ code: Int32) -> Bool {
        code == SQLITE_CORRUPT || code == SQLITE_NOTADB || code == SQLITE_FORMAT
    }

    static func isTemporaryCode(_ code: Int32) -> Bool {
        [
            SQLITE_PERM, SQLITE_BUSY, SQLITE_LOCKED, SQLITE_NOMEM, SQLITE_READONLY, SQLITE_INTERRUPT, SQLITE_IOERR, SQLITE_FULL,
            SQLITE_CANTOPEN, SQLITE_PROTOCOL, SQLITE_AUTH,
        ].contains(code & 0xFF)
    }

    static func queryError(_ db: OpaquePointer, code: Int32) -> LegacySQLiteError {
        let message = String(cString: sqlite3_errmsg(db))
        if isCorruptionCode(code) {
            return .corruptDatabase(message)
        }
        return .queryFailed(code: code, message: message)
    }

    static func execPragma(_ db: OpaquePointer, _ sql: String) throws {
        var errmsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errmsg)
        if rc != SQLITE_OK {
            let message = errmsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let errmsg { sqlite3_free(errmsg) }
            if isCorruptionCode(rc) {
                throw LegacySQLiteError.corruptDatabase(message)
            }
            throw LegacySQLiteError.queryFailed(code: rc, message: message)
        }
    }

    static func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            throw queryError(db, code: rc)
        }
        return prepared
    }

    static func bindText(_ stmt: OpaquePointer, index: Int32, value: String) throws {
        let utf8 = Array(value.utf8)
        let rc: Int32 = utf8.withUnsafeBufferPointer { buffer in
            if let base = buffer.baseAddress {
                return base.withMemoryRebound(to: CChar.self, capacity: buffer.count) { ptr in
                    sqlite3_bind_text(stmt, index, ptr, Int32(buffer.count), sqliteTransient)
                }
            }
            return sqlite3_bind_text(stmt, index, "", 0, sqliteTransient)
        }
        guard rc == SQLITE_OK else {
            throw LegacySQLiteError.queryFailed(code: rc, message: "sqlite3_bind_text failed at index \(index)")
        }
    }

    static func bindInt64(_ stmt: OpaquePointer, index: Int32, value: Int64) throws {
        let rc = sqlite3_bind_int64(stmt, index, value)
        guard rc == SQLITE_OK else {
            throw LegacySQLiteError.queryFailed(code: rc, message: "sqlite3_bind_int64 failed at index \(index)")
        }
    }

    /// Reads a UTF-8 string using `sqlite3_column_bytes` so embedded NUL bytes are preserved byte-for-byte.
    static func columnString(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return "" }
        let byteCount = Int(sqlite3_column_bytes(stmt, index))
        guard byteCount > 0, let ptr = sqlite3_column_text(stmt, index) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: byteCount), as: UTF8.self)
    }

    static func columnOptionalString(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return columnString(stmt, index)
    }

    static func columnData(_ stmt: OpaquePointer, _ index: Int32) -> Data {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return Data() }
        let byteCount = Int(sqlite3_column_bytes(stmt, index))
        guard byteCount > 0, let ptr = sqlite3_column_blob(stmt, index) else { return Data() }
        return Data(bytes: ptr, count: byteCount)
    }

    static func columnBool(_ stmt: OpaquePointer, _ index: Int32, default defaultValue: Bool) -> Bool {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return defaultValue }
        return sqlite3_column_int64(stmt, index) != 0
    }

    static func columnInt(_ stmt: OpaquePointer, _ index: Int32, default defaultValue: Int) -> Int {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return defaultValue }
        return Int(sqlite3_column_int64(stmt, index))
    }

    static func columnInt64(_ stmt: OpaquePointer, _ index: Int32, default defaultValue: Int64 = 0) -> Int64 {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return defaultValue }
        return sqlite3_column_int64(stmt, index)
    }

    static func columnDouble(_ stmt: OpaquePointer, _ index: Int32, default defaultValue: Double) -> Double {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return defaultValue }
        let value = sqlite3_column_double(stmt, index)
        return ConversationTimestamp.isPossible(value) ? value : defaultValue
    }

    /// Reads a SQLite Unix-seconds `Date` column, returning `nil` on `NULL`, non-numeric values, NaN/Infinity, or a number that
    /// no date has: in a damaged database it can be any.
    static func optionalDate(_ stmt: OpaquePointer, _ index: Int32) -> Date? {
        switch sqlite3_column_type(stmt, index) {
        case SQLITE_FLOAT:
            let seconds = sqlite3_column_double(stmt, index)
            guard ConversationTimestamp.isPossible(seconds) else { return nil }
            return Date(timeIntervalSince1970: seconds)
        case SQLITE_INTEGER:
            let seconds = Double(sqlite3_column_int64(stmt, index))
            guard ConversationTimestamp.isPossible(seconds) else { return nil }
            return Date(timeIntervalSince1970: seconds)
        default:
            return nil
        }
    }

    /// Reads a required Unix-seconds `Date` column, throwing `LegacySnapshotError.unreadableDate` if unreadable.
    static func requiredDate(_ stmt: OpaquePointer, _ index: Int32, table: String, objectId: String, column: String) throws -> Date {
        guard let date = optionalDate(stmt, index) else {
            throw LegacySnapshotError.unreadableDate(table: table, objectId: objectId, column: column)
        }
        return date
    }

    /// Reads a `JSONBlobColumnCodable` column using default `JSONDecoder()` (`timeIntervalSinceReferenceDate` for
    /// embedded `Date`s). Empty/NULL returns `empty` with fixed zero UUID; invalid non-empty JSON throws.
    static func requiredJSONBlob<T: Decodable>(
        _ stmt: OpaquePointer,
        _ index: Int32,
        empty: T,
        table: String,
        objectId: String,
        column: String,
    ) throws -> T {
        let data = columnData(stmt, index)
        if data.isEmpty { return empty }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw LegacySnapshotError.undecodableColumn(table: table, objectId: objectId, column: column)
        }
    }

    static func lenientJSONBlob<T: Decodable>(_ stmt: OpaquePointer, _ index: Int32, default defaultValue: T) -> T {
        let data = columnData(stmt, index)
        if data.isEmpty { return defaultValue }
        return (try? JSONDecoder().decode(T.self, from: data)) ?? defaultValue
    }

    static func decodeCapabilities(_ stmt: OpaquePointer, _ index: Int32) -> Set<ModelCapabilities> {
        let data = columnData(stmt, index)
        if data.isEmpty { return [] }
        if let decoded = try? JSONDecoder().decode(Set<ModelCapabilities>.self, from: data) {
            return decoded
        }
        if let rawList = try? JSONDecoder().decode([String].self, from: data) {
            return Set(rawList.compactMap(ModelCapabilities.init(rawValue:)))
        }
        return []
    }

    static func decodeStringArrayCodable(_ stmt: OpaquePointer, _ index: Int32) -> StringArrayCodable {
        let data = columnData(stmt, index)
        if data.isEmpty { return StringArrayCodable([]) }
        if let decoded = try? JSONDecoder().decode([String].self, from: data) {
            return StringArrayCodable(decoded)
        }
        return StringArrayCodable([])
    }

    static var emptyWebSearchStatus: Message.WebSearchStatus {
        var status = Message.WebSearchStatus()
        status.id = emptyStatusId
        return status
    }

    static var emptyToolStatus: Message.ToolStatus {
        var status = Message.ToolStatus()
        status.id = emptyStatusId
        return status
    }

    // MARK: Deterministic V1 In-Memory ID Mapping

    static func v1ConversationObjectId(_ id: Int64) -> String {
        DeterministicLegacyID.uuidString(seed: "v1|conversation|\(id)")
    }

    static func v1MessageObjectId(_ id: Int64) -> String {
        DeterministicLegacyID.uuidString(seed: "v1|message|\(id)")
    }

    static func v1AttachmentObjectId(_ id: Int64) -> String {
        DeterministicLegacyID.uuidString(seed: "v1|attachment|\(id)")
    }
}
