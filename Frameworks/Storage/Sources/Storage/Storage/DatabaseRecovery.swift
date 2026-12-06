//
//  DatabaseRecovery.swift
//  Storage
//

import Foundation
import OSLog
import SQLite3

/// The copies of the database that an open moved aside, and the recovery of one the user picks.
///
/// An open that cannot open the database moves it to `<baseName>+Recovery+<timestamp>.db` and makes
/// an empty one in its place. A shrink used to cause that: it left `user_version` at 0. Settings
/// list these folders. The one the user picks is first opened read-only and checked; once confirmed
/// it is recorded, and the next launch, before the database opens, puts it in place of the database
/// in use, which is kept as `<baseName>+Replaced+<timestamp>.db`. Nothing is deleted. A launch with
/// nothing recorded leaves the recovery folders alone.
public struct DatabaseRecovery {
    /// A recovery folder.
    public struct Candidate: Hashable, Identifiable, Sendable {
        public let directory: URL
        /// When the database was moved aside, from the name of the folder.
        public let date: Date
        /// The bytes of the database file with its -wal and -shm.
        public let size: Int64

        public var id: String {
            directory.lastPathComponent
        }
    }

    /// Why a recovery folder cannot be recovered.
    public enum ProbeError: Error, LocalizedError, Equatable {
        case missing
        case unreadable(String)
        case damaged
        case unrecognizedTables
        case newerVersion(Int)

        public var errorDescription: String? {
            switch self {
            case .missing: "the database file is missing"
            case let .unreadable(message): "unable to read the database: \(message)"
            case .damaged: "the quick check found damage"
            case .unrecognizedTables: "the tables are not those of version 2 or later"
            case let .newerVersion(version): "user_version \(version) is newer than this app"
            }
        }
    }

    /// What the probe found in a recovery folder that can be recovered.
    public struct ProbeResult: Equatable, Sendable {
        public let userVersion: Int
        /// The version the tables show.
        public let schemaVersion: Int
        /// The conversations that are not removed.
        public let conversations: Int
    }

    static let scheduledKey = "FlowDownScheduledDatabaseRecovery"
    static let databaseFiles = ["database.db", "database.db-wal", "database.db-shm"]

    let documentsDirectory: URL
    let baseName: String
    let defaults: UserDefaults
    let fileManager: FileManager
    let now: () -> Date

    public init(
        documentsDirectory: URL,
        baseName: String,
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default,
        now: @escaping () -> Date = { Date() },
    ) {
        self.documentsDirectory = documentsDirectory
        self.baseName = baseName
        self.defaults = defaults
        self.fileManager = fileManager
        self.now = now
    }

    /// The recovery folders of the app's database.
    public static var main: DatabaseRecovery {
        DatabaseRecovery(
            documentsDirectory: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!,
            baseName: Storage.databaseBaseName,
        )
    }

    // MARK: - Listing

    /// The recovery folders that hold a database file, the newest first.
    public func candidates() -> [Candidate] {
        let contents = (try? fileManager.contentsOfDirectory(at: documentsDirectory, includingPropertiesForKeys: nil)) ?? []
        return contents.compactMap { candidate(at: $0) }
            .sorted { $0.date > $1.date }
    }

    /// Up to 5.3.2 every build named the folder `Objects+Recovery+<timestamp>.db`, a DEBUG build
    /// too, whose database is `Objects+Debug.db`.
    static let legacyRecoveryPrefix = "Objects+Recovery+"

    /// The name prefixes of a recovery folder of this database.
    var recoveryPrefixes: [String] {
        let prefix = "\(baseName)+Recovery+"
        return prefix == Self.legacyRecoveryPrefix ? [prefix] : [prefix, Self.legacyRecoveryPrefix]
    }

    func candidate(at url: URL) -> Candidate? {
        let suffix = ".db"
        let name = url.lastPathComponent
        guard let prefix = recoveryPrefixes.first(where: { name.hasPrefix($0) }),
              name.hasSuffix(suffix), name.count > prefix.count + suffix.count,
              let timestamp = TimeInterval(name.dropFirst(prefix.count).dropLast(suffix.count))
        else { return nil }
        guard fileManager.fileExists(atPath: url.appendingPathComponent("database.db").path) else { return nil }
        let size = Self.databaseFiles.reduce(Int64(0)) { total, file in
            let attributes = try? fileManager.attributesOfItem(atPath: url.appendingPathComponent(file).path)
            return total + ((attributes?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        return Candidate(directory: url, date: Date(timeIntervalSince1970: timestamp), size: size)
    }

    // MARK: - Probing

    /// Opens the database of a recovery folder read-only with the system SQLite and checks that it
    /// can be recovered: it reads, passes a quick check, has the tables of a known version and no
    /// newer version than this app. Runs no migration and writes nothing to the database.
    @discardableResult
    public func probe(_ candidate: Candidate) throws -> ProbeResult {
        let name = candidate.directory.lastPathComponent
        do {
            let result = try probeDatabase(at: candidate.directory.appendingPathComponent("database.db"))
            Logger.database.infoFile("recovery probe of \(name) passed: user_version \(result.userVersion), version \(result.schemaVersion) tables, \(result.conversations) conversations")
            return result
        } catch {
            Logger.database.errorFile("recovery probe of \(name) failed: \(error.localizedDescription)")
            throw error
        }
    }

    private func probeDatabase(at file: URL) throws -> ProbeResult {
        guard fileManager.fileExists(atPath: file.path) else { throw ProbeError.missing }
        do {
            let database = try ReadOnlyDatabase(file: file)
            let userVersion = try database.userVersion()
            guard userVersion <= DBVersion.latest.rawValue else { throw ProbeError.newerVersion(userVersion) }
            guard let schemaVersion = try database.schema().inferredVersion else { throw ProbeError.unrecognizedTables }
            guard try database.quickCheckPasses() else { throw ProbeError.damaged }
            let conversations = try database.count(in: Conversation.tableName, where: "removed = 0")
            return ProbeResult(userVersion: userVersion, schemaVersion: schemaVersion.rawValue, conversations: conversations)
        } catch let error as ProbeError {
            throw error
        } catch {
            throw ProbeError.unreadable(error.localizedDescription)
        }
    }

    // MARK: - Recovering

    /// Records the folder to put in place of the database in use at the next launch.
    public func schedule(_ candidate: Candidate) {
        defaults.set(candidate.directory.lastPathComponent, forKey: Self.scheduledKey)
        // the app quits right after this
        defaults.synchronize()
        Logger.database.infoFile("recovery of \(candidate.directory.lastPathComponent) scheduled for the next launch")
    }

    /// The name of the folder recorded for the next launch.
    public var scheduledName: String? {
        defaults.string(forKey: Self.scheduledKey)
    }

    /// A recovery folder put in place of the database in use.
    struct Swap {
        let databaseDir: URL
        let recoveryDir: URL
        /// Where the database that was in use went, nil when there was none.
        let replacedDir: URL?
        let fileManager: FileManager

        /// Puts both folders back where they were.
        func undo() {
            do {
                try fileManager.moveItem(at: databaseDir, to: recoveryDir)
            } catch {
                Logger.database.errorFile("recovery unable to move \(databaseDir.lastPathComponent) back to \(recoveryDir.lastPathComponent): \(error.localizedDescription)")
                return
            }
            if let replacedDir {
                do {
                    try fileManager.moveItem(at: replacedDir, to: databaseDir)
                } catch {
                    Logger.database.errorFile("recovery unable to move \(replacedDir.lastPathComponent) back to \(databaseDir.lastPathComponent): \(error.localizedDescription)")
                    return
                }
            }
            Logger.database.infoFile("recovery undone, \(recoveryDir.lastPathComponent) and \(databaseDir.lastPathComponent) are back")
        }
    }

    /// Puts the recorded recovery folder in place of the database in use, which is kept as
    /// `<baseName>+Replaced+<timestamp>.db`. Call it before the database opens. Returns the swap, or
    /// nil when nothing was recorded or the folders were left as they were.
    ///
    /// The record is cleared first, so a recovery is tried at one launch only.
    func performScheduledRecovery(databaseDir: URL) -> Swap? {
        guard let name = scheduledName else { return nil }
        defaults.removeObject(forKey: Self.scheduledKey)
        Logger.database.infoFile("recovery of \(name) begins")

        guard let candidate = candidate(at: documentsDirectory.appendingPathComponent(name, isDirectory: true)) else {
            Logger.database.errorFile("recovery of \(name) skipped, it is not a recovery folder with a database")
            return nil
        }

        var replacedDir: URL?
        if fileManager.fileExists(atPath: databaseDir.path) {
            let destination = documentsDirectory
                .appendingPathComponent("\(baseName)+Replaced+\(now().timeIntervalSince1970).db", isDirectory: true)
            do {
                try fileManager.moveItem(at: databaseDir, to: destination)
            } catch {
                Logger.database.errorFile("recovery unable to move \(databaseDir.lastPathComponent) aside: \(error.localizedDescription)")
                return nil
            }
            replacedDir = destination
            Logger.database.infoFile("recovery moved \(databaseDir.lastPathComponent) to \(destination.lastPathComponent)")
        }

        do {
            // the folder holds database.db with its -wal and -shm
            try fileManager.moveItem(at: candidate.directory, to: databaseDir)
        } catch {
            Logger.database.errorFile("recovery unable to move \(name) in place: \(error.localizedDescription)")
            if let replacedDir {
                do {
                    try fileManager.moveItem(at: replacedDir, to: databaseDir)
                    Logger.database.infoFile("recovery moved \(replacedDir.lastPathComponent) back to \(databaseDir.lastPathComponent)")
                } catch {
                    Logger.database.errorFile("recovery unable to move \(replacedDir.lastPathComponent) back: \(error.localizedDescription)")
                }
            }
            return nil
        }
        Logger.database.infoFile("recovery moved \(name) to \(databaseDir.lastPathComponent)")
        return Swap(databaseDir: databaseDir, recoveryDir: candidate.directory, replacedDir: replacedDir, fileManager: fileManager)
    }
}

/// A database file opened read-only with the system SQLite, for a file this process has not opened
/// with WCDB: two SQLite libraries holding one file at once would drop each other's locks.
final class ReadOnlyDatabase {
    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? {
            message
        }
    }

    private let handle: OpaquePointer

    init(file: URL) throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READONLY, nil)
        guard result == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(result)"
            sqlite3_close(handle)
            throw Failure(message: "unable to open \(file.lastPathComponent): \(message)")
        }
        self.handle = handle
    }

    deinit {
        sqlite3_close(handle)
    }

    /// The rows of a statement, each column as text.
    func rows(_ sql: String) throws -> [[String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw Failure(message: String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        var rows: [[String]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw Failure(message: String(cString: sqlite3_errmsg(handle))) }
            rows.append((0 ..< sqlite3_column_count(statement)).map { index in
                sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
            })
        }
        return rows
    }

    func integer(_ sql: String) throws -> Int {
        guard let text = try rows(sql).first?.first, let value = Int(text) else {
            throw Failure(message: "no number from \(sql)")
        }
        return value
    }

    func userVersion() throws -> Int {
        try integer("PRAGMA user_version")
    }

    func hasTable(_ name: String) throws -> Bool {
        try integer("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = '\(name)'") > 0
    }

    /// The rows of a table that match, 0 for a table that does not exist.
    func count(in table: String, where condition: String? = nil) throws -> Int {
        guard try hasTable(table) else { return 0 }
        let filter = condition.map { " WHERE \($0)" } ?? ""
        return try integer("SELECT count(*) FROM \"\(table)\"\(filter)")
    }

    func schema() throws -> DatabaseSchema {
        var columns: [String: Set<String>] = [:]
        for table in DatabaseSchema.inspectedTables {
            guard try hasTable(table) else { continue }
            // table_info has a row per column, its name second
            columns[table] = try Set(rows("PRAGMA table_info(\"\(table)\")").map { $0[1] })
        }
        return DatabaseSchema(columns: columns)
    }

    func quickCheckPasses() throws -> Bool {
        try rows("PRAGMA quick_check(1)") == [["ok"]]
    }
}
