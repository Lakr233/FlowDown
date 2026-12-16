import Foundation
@_exported import Logger
import os
import OSLog
import WCDBSwift
import ZIPFoundation

protocol StorageExecutor: HandleRepresentable, SelectInterface, RowSelectInterface, InsertInterface,
    UpdateInterface, DeleteInterface, StatementSelectInterface, TransactionInterface, TableInterface
{
    func exec(_ statement: any WCDBSwift.Statement) throws
}

extension Handle: StorageExecutor {}
extension Database: StorageExecutor {}

public class Storage {
    private static let DeviceIDKey = "FlowdownStorageDeviceId"
    private static let cachedDeviceId = OSAllocatedUnfairLock<String?>(initialState: nil)
    // WCDB's C++ BaseBinding index map is not thread-safe during concurrent createTable calls.
    static let schemaSetupLock = OSAllocatedUnfairLock()
    private static var instance: Storage?

    /// Soft-deleted rows are physically purged after 30 days.
    static let DeleteAfterDuration: TimeInterval = 60 * 60 * 24 * 30

    static let syncableTables: [any Syncable.Type] = [
        CloudModel.self, ModelContextServer.self, Conversation.self,
        Message.self, Attachment.self, ChatTemplateRecord.self, ConversationSummary.self,
    ]

    static func syncableTable(named name: String) -> (any Syncable.Type)? {
        syncableTables.first { $0.tableName == name }
    }

    let db: Database
    let initVersion: DBVersion
    public let databaseDir: URL
    public let databaseLocation: URL
    package weak var syncEngine: SyncEngine?
    package typealias UploadQueueEnqueueHandler = () -> Void
    package var uploadQueueEnqueueHandler: UploadQueueEnqueueHandler?
    /// Keeps a database shrink apart from export and import.
    let maintenanceGate = MaintenanceGate()
    private let conversationFilesRootLock = OSAllocatedUnfairLock<(@Sendable () -> URL?)?>(initialState: nil)

    /// Where the 6.0 path keeps conversation files (`FDConvStore`), so that the files of conversations whose rows this
    /// database removes for good go on the list the launch clean-up reads (`listFilesOfDeletedConversations`, review of
    /// commit 9, M-1). The app points it at its root as it starts, switch on or off; nil (a database of its own, a test)
    /// lists nothing.
    public var conversationFilesRoot: (@Sendable () -> URL?)? {
        get { conversationFilesRootLock.withLock { $0 } }
        set { conversationFilesRootLock.withLock { $0 = newValue } }
    }

    private let existsDatabaseFile: Bool
    private let migrations: [any DBMigration]

    public static var deviceId: String {
        cachedDeviceId.withLock { cached in
            if let cached { return cached }
            let id = UserDefaults.standard.string(forKey: DeviceIDKey) ?? UUID().uuidString
            UserDefaults.standard.set(id, forKey: DeviceIDKey)
            cached = id
            return id
        }
    }

    #if DEBUG
        static let databaseBaseName = "Objects+Debug"
    #else
        static let databaseBaseName = "Objects"
    #endif

    public static func db() throws -> Storage {
        if let instance { return instance }
        let new = try Storage(name: "Main")
        instance = new
        return new
    }

    public static func setSyncEngine(_ syncEngine: SyncEngine) { instance?.syncEngine = syncEngine }

    convenience init(name: String) throws {
        try self.init(
            name: name,
            documentsDirectory: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!,
            baseName: Storage.databaseBaseName,
        )
    }

    /// Opens `<baseName>.db` in `documentsDirectory`, applying any scheduled recovery first
    /// and setting aside an unreadable database as `<baseName>+Recovery+<timestamp>.db`.
    convenience init(
        name: String,
        documentsDirectory: URL,
        baseName: String,
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default,
    ) throws {
        let databaseDir = documentsDirectory.appendingPathComponent("\(baseName).db")
        let recovery = DatabaseRecovery(documentsDirectory: documentsDirectory, baseName: baseName, defaults: defaults, fileManager: fileManager)
        if let swap = recovery.performScheduledRecovery(databaseDir: databaseDir) {
            do {
                try self.init(name: name, databaseDir: databaseDir)
                Logger.database.infoFile("opened the database recovered from \(swap.recoveryDir.lastPathComponent)")
                return
            } catch {
                Logger.database.errorFile("unable to open the database recovered from \(swap.recoveryDir.lastPathComponent): \(error.localizedDescription)")
                swap.undo()
            }
        }

        do {
            try self.init(name: name, databaseDir: databaseDir)
        } catch {
            Logger.database.errorFile("unable to initialize database at \(databaseDir): \(error.localizedDescription)")
            let backupPath = documentsDirectory.appendingPathComponent("\(baseName)+Recovery+\(Date().timeIntervalSince1970).db")
            try? FileManager.default.removeItem(at: backupPath)
            try FileManager.default.moveItem(at: databaseDir, to: backupPath)
            Logger.database.infoFile("moved corrupted database to \(backupPath)")
            try self.init(name: name, databaseDir: databaseDir)
        }
    }

    package init(name: String, databaseDir: URL) throws {
        self.databaseDir = databaseDir
        databaseLocation = databaseDir.appendingPathComponent("database").appendingPathExtension("db")
        existsDatabaseFile = FileManager.default.fileExists(atPath: databaseLocation.path)
        migrations = DBMigrations.all(deviceId: Storage.deviceId, includeV0ToV1: existsDatabaseFile, requiresDataMigration: existsDatabaseFile)
        initVersion = existsDatabaseFile ? .Version0 : .Version1

        db = Database(at: databaseLocation.path)
        db.setAutoBackup(enable: true)
        db.setAutoMigration(enable: true)
        db.enableAutoCompression(true)
        Logger.database.infoFile("[*] database location: \(self.databaseLocation)")

        for migration in migrations where !migration.isSingleStep {
            fatalError("Invalid migration: \(migration) crosses multiple versions or uses unknown version")
        }

        #if DEBUG
            db.traceSQL { _, _, _, sql, _ in print("[\(name)-sql]: \(sql)") }
        #endif

        try setup(db: db)
        try resetUploadQueueSequence(on: db)
        try db.run(transaction: { [unowned self] in try pendingUploadRestToPendingState(handle: $0) })
    }

    #if DEBUG
        /// Tests: every statement the database runs from now on, with the connection it ran on (WCDB's handle id), in
        /// place of the trace `init` sets (review of commit 11, L-c: the order of the steps of a transaction).
        func traceStatements(_ trace: @escaping @Sendable (_ connection: String, _ sql: String) -> Void) {
            db.traceSQL { _, _, handle, sql, _ in trace("\(handle)", sql) }
        }
    #endif

    func setup(db: Database) throws {
        var version = existsDatabaseFile ? try currentVersion() : initVersion
        // A shrink used to reset user_version to 0; recover it from the existing tables.
        if existsDatabaseFile, version == .Version0, let restored = restoreVersionFromSchema() {
            version = restored
        }
        while let migration = migrations.first(where: { $0.fromVersion == version }) {
            try migration.migrate(db: db)
            version = migration.toVersion
        }
    }

    private func currentVersion() throws -> DBVersion {
        guard let result = try db.getValue(from: StatementPragma().pragma(.userVersion)) else { return initVersion }
        return DBVersion(rawValue: result.intValue) ?? initVersion
    }

    public func reset() {
        db.purge()
        db.close()
        try? FileManager.default.removeItem(at: databaseDir)
        Task.detached {
            try? await Task.sleep(for: .seconds(1))
            exit(0)
        }
    }

    func runTransaction(handle: Handle? = nil, _ transaction: @escaping (Handle) throws -> Void) throws {
        if let handle { try handle.run(transaction: transaction) } else { try db.run(transaction: transaction) }
    }

    func resetUploadQueueSequence<E: StorageExecutor>(on executor: E) throws {
        let row = try executor.getRow(on: UploadQueue.Properties.id.count(), fromTable: UploadQueue.tableName)
        guard row.first?.int64Value == 0 else { return }
        let update = StatementUpdate().update(table: "sqlite_sequence")
            .set(Column(named: "seq")).to(0)
            .where(Column(named: "name") == UploadQueue.tableName)
        try executor.exec(update)
    }

    // MARK: - Maintenance & Transfer

    @discardableResult
    public func clearDeletedRecords() -> Task<Void, Never> {
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let nowDate = Date.now
            let deleteAt = nowDate.addingTimeInterval(-Storage.DeleteAfterDuration)
            do {
                Logger.database.infoFile("clearDeletedRecords begin")
                try db.run(transaction: { handle in
                    // Conversations deleted long ago lose their rows here: their files go on the list of deletions first
                    // (review of commit 9, M-1). When the list cannot be written, their rows stay, marked deleted, for the
                    // next launch.
                    let purged = try self.deletedConversations(where: SyncColumn.modified <= deleteAt && SyncColumn.removed == true, handle: handle)
                    var listed = true
                    do { try self.listFilesOfDeletedConversations(purged) } catch {
                        listed = false
                        Logger.database.errorFile("clearDeletedRecords keeps \(purged.count) conversation rows, their files cannot be listed: \(error)")
                    }
                    for table in Storage.syncableTables where listed || table.tableName != Conversation.tableName {
                        try handle.delete(fromTable: table.tableName, where: SyncColumn.modified <= deleteAt && SyncColumn.removed == true)
                    }
                    try handle.delete(fromTable: CloudModel.tableName, where: CloudModel.Properties.objectId == "")
                    try handle.delete(
                        fromTable: UploadQueue.tableName,
                        where: UploadQueue.Properties.tableName.in(Storage.syncableTables.map { $0.tableName })
                            && (UploadQueue.Properties.state == UploadQueue.State.finish
                                || (UploadQueue.Properties.state.in([UploadQueue.State.pending, UploadQueue.State.failed])
                                    && UploadQueue.Properties.failCount >= UploadQueue.maxFailCount)),
                    )
                    try self.clearRemovedContent(modifiedAfter: deleteAt, handle: handle)
                })
                Logger.database.infoFile("clearDeletedRecords end elapsed \(Int(Date.now.timeIntervalSince(nowDate) * 1000.0))ms")
            } catch {
                Logger.database.errorFile("clearDeletedRecords error \(error.localizedDescription)")
            }
        }
    }

    /// Marks every row of every synced table removed in one transaction and empties message/attachment payloads. The files
    /// of the conversations go on the list of deletions once the rows are marked (review of commit 9, M-1).
    public func eraseAllData() throws {
        var erased: [DeletedConversation] = []
        try db.run(transaction: { [self] handle in
            erased = try deletedConversations(where: SyncColumn.objectId.isNotNull(), handle: handle)
            let order: [any Syncable.Type] = [
                Conversation.self, Message.self, Attachment.self, ConversationSummary.self,
                CloudModel.self, ModelContextServer.self, ChatTemplateRecord.self,
            ]
            for table in order { try markAllRemoved(table, handle: handle) }
            try clearRemovedContent(modifiedAfter: .distantPast, handle: handle)
        })
        listFilesOfDeletedConversationsLoggingErrors(erased, "Erase All Data")
    }

    private func markAllRemoved<T: Syncable>(_ type: T.Type, handle: Handle) throws {
        try markRemoved(type, where: SyncColumn.removed == false, handle: handle)
    }

    public func exportDatabase() -> Result<URL, Error> {
        maintenanceGate.beginBlocking()
        defer { maintenanceGate.endBlocking() }

        let exportDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        do {
            let exportStorage = try Storage(name: "Export", databaseDir: exportDir)
            var copyError: Error?
            try exportStorage.db.run { [self] expdb in
                do {
                    for table in Storage.syncableTables { try copyTableForExport(table, to: expdb) }
                    return true
                } catch {
                    copyError = error
                    return false
                }
            }
            if let copyError { throw copyError }

            let sem = DispatchSemaphore(value: 0)
            try exportStorage.db.close { sem.signal() }
            sem.wait()
            return .success(exportDir)
        } catch {
            try? FileManager.default.removeItem(at: exportDir)
            return .failure(error)
        }
    }

    // Export strips content from removed Message/Attachment rows while keeping tombstones for iCloud sync.
    private func copyTableForExport<T: Syncable>(_: T.Type, to target: Handle) throws {
        let objects: [T] = try db.getObjects(fromTable: T.tableName)
        objects.filter(\.removed).forEach { $0.clearContentForExport() }
        try target.insert(objects, intoTable: T.tableName)
    }

    public func importDatabase(from url: URL, completeHandler: @escaping (Result<Void, Error>) -> Void) {
        // Blocking stays held on success because the app restarts immediately after swapping files.
        maintenanceGate.beginBlocking()

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let unzipTarget = tempDir.appendingPathComponent("imported")
        var originPath = databaseDir.path()
        if originPath.hasSuffix("/") { originPath.removeLast() }
        let backupDatabaseDir = URL(filePath: "\(originPath).backup")

        func fail(_ error: Error, removeTemp: Bool) {
            let fm = FileManager.default
            Logger.database.errorFile("imported database error: \(error)")
            if fm.fileExists(atPath: backupDatabaseDir.path) { try? fm.moveItem(at: backupDatabaseDir, to: databaseDir) }
            if removeTemp { try? fm.removeItem(at: tempDir) }
            maintenanceGate.endBlocking()
            Task { @MainActor in completeHandler(.failure(error)) }
        }

        do {
            let fm = FileManager.default
            try fm.createDirectory(at: unzipTarget, withIntermediateDirectories: true)
            try fm.unzipItem(at: url, to: unzipTarget)
            guard fm.fileExists(atPath: unzipTarget.appendingPathComponent("database.db").path) else {
                throw NSError(domain: "Storage", code: -1, userInfo: [NSLocalizedDescriptionKey: "Missing database.db in archive"])
            }

            let tempDB = try Storage(name: "Import", databaseDir: unzipTarget)
            try tempDB.reinitializeUploadQueue()
            tempDB.db.close()

            Task { @MainActor [self] in
                let fm = FileManager.default
                db.purge()
                db.close()
                defer { try? fm.removeItem(at: tempDir) }
                do {
                    if fm.fileExists(atPath: backupDatabaseDir.path()) { try fm.removeItem(at: backupDatabaseDir) }
                    try fm.moveItem(at: databaseDir, to: backupDatabaseDir)
                    try fm.moveItem(at: unzipTarget, to: databaseDir)
                    try fm.removeItem(at: backupDatabaseDir)
                    Logger.database.infoFile("Database import successful")
                    completeHandler(.success(()))
                } catch {
                    fail(error, removeTemp: false)
                }
            }
        } catch {
            fail(error, removeTemp: true)
        }
    }

    // MARK: - Testing Seams

    #if DEBUG
        package static func makeForTesting(name: String = "Test", databaseDir: URL) throws -> Storage {
            try Storage(name: name, databaseDir: databaseDir)
        }

        package static func runMigrationsFromVersion0ForTesting(databaseDir: URL, upTo lastVersion: Int = DBVersion.latest.rawValue) -> Error? {
            let database = Database(at: databaseDir.appendingPathComponent("database.db").path)
            defer { database.close() }
            for migration in DBMigrations.all(deviceId: deviceId, includeV0ToV1: true, requiresDataMigration: true)
                where migration.toVersion.rawValue <= lastVersion
            {
                do { try migration.migrate(db: database) } catch { return error }
            }
            return nil
        }

        package static func makeShrunkVersion7DatabaseForTesting(databaseDir: URL, title: String) throws -> Conversation.ID {
            if let error = runMigrationsFromVersion0ForTesting(databaseDir: databaseDir, upTo: DBVersion.Version7.rawValue) {
                throw error
            }
            let database = Database(at: databaseDir.appendingPathComponent("database.db").path)
            defer { database.close() }
            let conversation = Conversation(deviceId: deviceId)
            conversation.title = title
            try database.insert(conversation, intoTable: Conversation.tableName)
            let message = Message(deviceId: deviceId)
            message.conversationId = conversation.objectId
            message.role = .user
            message.document = "\(title) document"
            try database.insert(message, intoTable: Message.tableName)
            try database.exec(StatementPragma().pragma(.userVersion).to(0))
            return conversation.objectId
        }

        package func closeForTesting() { db.close() }
    #endif
}
