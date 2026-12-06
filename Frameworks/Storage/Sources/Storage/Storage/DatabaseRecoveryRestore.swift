//
//  DatabaseRecoveryRestore.swift
//  Storage
//

import Foundation
import OSLog
import SQLite3

/// Puts back a database that an open moved aside because a shrink had reset its version.
///
/// A shrink used to leave `user_version` at 0; the next launch then failed to migrate the database,
/// moved it to `<baseName>+Recovery+<timestamp>.db` and made an empty one in its place. At launch,
/// when the database in use holds nothing the user made and a recovery folder holds such a
/// database, the two trade places. The one in use is kept as `<baseName>+Replaced+<timestamp>.db`;
/// nothing is deleted.
///
/// The recovery folders are only read, with the system SQLite in read-only mode; no migration runs
/// on one before it is in place. Every decision is logged to the log file.
struct DatabaseRecoveryRestore {
    let documentsDirectory: URL
    let baseName: String
    var fileManager: FileManager = .default
    var now: () -> Date = { Date() }

    /// The shrink first shipped in 5.2.11, when the latest version was 7. A recovery folder from
    /// 5.3.0 holds version 7, and opening it migrates it to version 8 as any upgrade does.
    static let minimumRestorableVersion: DBVersion = .Version7
    /// The empty database is made right after its predecessor is moved aside, in the same launch.
    static let replacementWindow: ClosedRange<TimeInterval> = -5 ... 120

    struct Candidate {
        let directory: URL
        let timestamp: TimeInterval
    }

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
                Logger.database.errorFile("recovery restore unable to move \(databaseDir.lastPathComponent) back to \(recoveryDir.lastPathComponent): \(error.localizedDescription)")
                return
            }
            if let replacedDir {
                do {
                    try fileManager.moveItem(at: replacedDir, to: databaseDir)
                } catch {
                    Logger.database.errorFile("recovery restore unable to move \(replacedDir.lastPathComponent) back to \(databaseDir.lastPathComponent): \(error.localizedDescription)")
                    return
                }
            }
            Logger.database.infoFile("recovery restore undone, \(recoveryDir.lastPathComponent) and \(databaseDir.lastPathComponent) are back")
        }
    }

    /// The recovery folders with a database file, the newest first.
    func candidates() -> [Candidate] {
        let prefix = "\(baseName)+Recovery+"
        let suffix = ".db"
        let contents = (try? fileManager.contentsOfDirectory(at: documentsDirectory, includingPropertiesForKeys: nil)) ?? []
        return contents.compactMap { url -> Candidate? in
            let name = url.lastPathComponent
            guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count > prefix.count + suffix.count else { return nil }
            guard let timestamp = TimeInterval(name.dropFirst(prefix.count).dropLast(suffix.count)) else { return nil }
            guard fileManager.fileExists(atPath: url.appendingPathComponent("database.db").path) else { return nil }
            return Candidate(directory: url, timestamp: timestamp)
        }
        .sorted { $0.timestamp > $1.timestamp }
    }

    /// Trades the database in use for the newest recovery folder that qualifies, when the one in use
    /// holds nothing the user made. Returns the trade, or nil when the folders were left as they were.
    func restoreIfNeeded(databaseDir: URL) -> Swap? {
        let candidates = candidates()
        guard !candidates.isEmpty else { return nil }
        let names = candidates.map(\.directory.lastPathComponent)

        let databaseFile = databaseDir.appendingPathComponent("database.db")
        guard fileManager.fileExists(atPath: databaseFile.path) else {
            // a reset deletes the folder: what it erased is not brought back
            Logger.database.infoFile("recovery restore skipped, no database in use, \(names) left alone")
            return nil
        }
        let created: Date
        do {
            let values = try databaseFile.resourceValues(forKeys: [.creationDateKey])
            guard let date = values.creationDate else { throw CocoaError(.fileReadUnknown) }
            created = date
        } catch {
            Logger.database.errorFile("recovery restore skipped, unable to read when the database in use was made: \(error.localizedDescription)")
            return nil
        }
        do {
            let content = try ReadOnlyDatabase(file: databaseFile).userContent()
            guard content.isEmpty else {
                Logger.database.infoFile("recovery restore skipped, the database in use has \(content.joined(separator: ", ")), \(names) left alone")
                return nil
            }
        } catch {
            Logger.database.errorFile("recovery restore skipped, unable to read the database in use: \(error.localizedDescription)")
            return nil
        }

        for candidate in candidates {
            let name = candidate.directory.lastPathComponent
            // The database in use has to be the empty one made when this folder was moved aside,
            // not one made later by a reset or an erase.
            let madeAfter = created.timeIntervalSince1970 - candidate.timestamp
            guard Self.replacementWindow.contains(madeAfter) else {
                Logger.database.infoFile("recovery restore passed over \(name), the database in use was made \(Int(madeAfter))s after it was moved aside")
                continue
            }
            if let reason = rejection(of: candidate) {
                Logger.database.infoFile("recovery restore passed over \(name): \(reason)")
                continue
            }
            return swap(databaseDir: databaseDir, with: candidate)
        }
        Logger.database.infoFile("recovery restore found no database to restore in \(names)")
        return nil
    }

    /// Why a recovery folder is not restored, or nil when it is.
    func rejection(of candidate: Candidate) -> String? {
        do {
            let database = try ReadOnlyDatabase(file: candidate.directory.appendingPathComponent("database.db"))
            // A database moved aside for another reason kept its version; only a shrink reset it.
            let version = try database.userVersion()
            guard version == 0 else { return "user_version is \(version), not reset by a shrink" }
            guard let schemaVersion = try database.schema().inferredVersion,
                  schemaVersion.rawValue >= Self.minimumRestorableVersion.rawValue
            else { return "the tables are not those of version \(Self.minimumRestorableVersion.rawValue) or later" }
            let conversations = try database.count(in: Conversation.tableName, where: "removed = 0")
            guard conversations > 0 else { return "no conversation" }
            guard try database.quickCheckPasses() else { return "the quick check found damage" }
            Logger.database.infoFile("recovery restore found \(candidate.directory.lastPathComponent) with version \(schemaVersion.rawValue) tables and \(conversations) conversations")
            return nil
        } catch {
            return "unable to read it: \(error.localizedDescription)"
        }
    }

    private func swap(databaseDir: URL, with candidate: Candidate) -> Swap? {
        let replacedDir = documentsDirectory
            .appendingPathComponent("\(baseName)+Replaced+\(now().timeIntervalSince1970).db")
        do {
            try fileManager.moveItem(at: databaseDir, to: replacedDir)
        } catch {
            Logger.database.errorFile("recovery restore unable to move \(databaseDir.lastPathComponent) aside: \(error.localizedDescription)")
            return nil
        }
        do {
            // the folder holds database.db with its -wal and -shm
            try fileManager.moveItem(at: candidate.directory, to: databaseDir)
        } catch {
            Logger.database.errorFile("recovery restore unable to move \(candidate.directory.lastPathComponent) in place: \(error.localizedDescription)")
            do {
                try fileManager.moveItem(at: replacedDir, to: databaseDir)
            } catch {
                Logger.database.errorFile("recovery restore unable to move \(replacedDir.lastPathComponent) back: \(error.localizedDescription)")
            }
            return nil
        }
        Logger.database.infoFile("recovery restore moved \(candidate.directory.lastPathComponent) to \(databaseDir.lastPathComponent), the database in use is kept as \(replacedDir.lastPathComponent)")
        return Swap(
            databaseDir: databaseDir,
            recoveryDir: candidate.directory,
            replacedDir: replacedDir,
            fileManager: fileManager,
        )
    }
}

/// A database file opened read-only with the system SQLite, for a file this process has not opened
/// with WCDB: two SQLite libraries holding one file at once would drop each other's locks.
final class ReadOnlyDatabase {
    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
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

    /// What the user made in this database, removed or not, as "3 user messages" and the like.
    /// The conversation made at launch and the welcome in it are not counted; neither is any row
    /// of a table that does not exist.
    ///
    /// Sync metadata counts as content: it means this database exchanged records with iCloud,
    /// which a swap would leave out of step with what the sync engine has seen.
    func userContent() throws -> [String] {
        let counts = try [
            ("user messages", count(in: Message.tableName, where: "role = '\(Message.Role.user.rawValue)'")),
            ("cloud models", count(in: CloudModel.tableName)),
            ("MCP servers", count(in: ModelContextServer.tableName)),
            ("chat templates", count(in: ChatTemplateRecord.tableName)),
            ("sync metadata", count(in: SyncMetadata.tableName)),
        ]
        return counts.filter { $0.1 > 0 }.map { "\($0.1) \($0.0)" }
    }
}
