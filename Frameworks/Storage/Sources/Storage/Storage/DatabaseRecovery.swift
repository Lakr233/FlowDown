import Foundation
import OSLog
import SQLite3

/// Discovers, probes, and schedules recovery of set-aside `<baseName>+Recovery+<timestamp>.db` folders.
public struct DatabaseRecovery {
    public struct Candidate: Hashable, Identifiable, Sendable {
        public let directory: URL
        public let date: Date
        public let size: Int64
        public var id: String { directory.lastPathComponent }
    }

    public enum ProbeError: Error, LocalizedError, Equatable {
        case missing, unreadable(String), damaged, unrecognizedTables, newerVersion(Int)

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

    public struct ProbeResult: Equatable, Sendable {
        public let userVersion: Int
        public let schemaVersion: Int
        public let conversations: Int
    }

    static let scheduledKey = "FlowDownScheduledDatabaseRecovery"
    static let databaseFiles = ["database.db", "database.db-wal", "database.db-shm"]
    /// Up to 5.3.2 even DEBUG builds named recovery folders `Objects+Recovery+<timestamp>.db`.
    static let legacyRecoveryPrefix = "Objects+Recovery+"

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

    public static var main: DatabaseRecovery {
        DatabaseRecovery(
            documentsDirectory: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!,
            baseName: Storage.databaseBaseName,
        )
    }

    var recoveryPrefixes: [String] {
        let prefix = "\(baseName)+Recovery+"
        return prefix == Self.legacyRecoveryPrefix ? [prefix] : [prefix, Self.legacyRecoveryPrefix]
    }

    public func candidates() -> [Candidate] {
        let contents = (try? fileManager.contentsOfDirectory(at: documentsDirectory, includingPropertiesForKeys: nil)) ?? []
        return contents.compactMap(candidate(at:)).sorted { $0.date > $1.date }
    }

    func candidate(at url: URL) -> Candidate? {
        let suffix = ".db"
        let name = url.lastPathComponent
        guard let prefix = recoveryPrefixes.first(where: { name.hasPrefix($0) }),
              name.hasSuffix(suffix), name.count > prefix.count + suffix.count,
              let timestamp = TimeInterval(name.dropFirst(prefix.count).dropLast(suffix.count)),
              fileManager.fileExists(atPath: url.appendingPathComponent("database.db").path)
        else { return nil }
        let size = Self.databaseFiles.reduce(Int64(0)) { total, file in
            let attrs = try? fileManager.attributesOfItem(atPath: url.appendingPathComponent(file).path)
            return total + ((attrs?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        return Candidate(directory: url, date: Date(timeIntervalSince1970: timestamp), size: size)
    }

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

    public func schedule(_ candidate: Candidate) {
        defaults.set(candidate.directory.lastPathComponent, forKey: Self.scheduledKey)
        defaults.synchronize() // The app exits right after scheduling recovery.
        Logger.database.infoFile("recovery of \(candidate.directory.lastPathComponent) scheduled for the next launch")
    }

    public var scheduledName: String? { defaults.string(forKey: Self.scheduledKey) }

    struct Swap {
        let databaseDir: URL
        let recoveryDir: URL
        let replacedDir: URL?
        let fileManager: FileManager

        func undo() {
            guard DatabaseRecovery.moveSafely(fileManager, from: databaseDir, to: recoveryDir) else { return }
            if let replacedDir, !DatabaseRecovery.moveSafely(fileManager, from: replacedDir, to: databaseDir) { return }
            Logger.database.infoFile("recovery undone, \(recoveryDir.lastPathComponent) and \(databaseDir.lastPathComponent) are back")
        }
    }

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
            let destination = documentsDirectory.appendingPathComponent("\(baseName)+Replaced+\(now().timeIntervalSince1970).db", isDirectory: true)
            guard Self.moveSafely(fileManager, from: databaseDir, to: destination) else { return nil }
            replacedDir = destination
            Logger.database.infoFile("recovery moved \(databaseDir.lastPathComponent) to \(destination.lastPathComponent)")
        }

        // Move the whole directory so database.db stays paired with its -wal and -shm.
        guard Self.moveSafely(fileManager, from: candidate.directory, to: databaseDir) else {
            if let replacedDir { _ = Self.moveSafely(fileManager, from: replacedDir, to: databaseDir) }
            return nil
        }
        Logger.database.infoFile("recovery moved \(name) to \(databaseDir.lastPathComponent)")
        return Swap(databaseDir: databaseDir, recoveryDir: candidate.directory, replacedDir: replacedDir, fileManager: fileManager)
    }

    private static func moveSafely(_ fileManager: FileManager, from source: URL, to destination: URL) -> Bool {
        do {
            try fileManager.moveItem(at: source, to: destination)
            return true
        } catch {
            Logger.database.errorFile("recovery unable to move \(source.lastPathComponent) to \(destination.lastPathComponent): \(error.localizedDescription)")
            return false
        }
    }
}

/// Read-only system SQLite handle for files not opened by WCDB (two SQLite libraries on one file drop locks).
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

    deinit { sqlite3_close(handle) }

    func rows(_ sql: String) throws -> [[String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw Failure(message: String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        var rows: [[String]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return rows }
            guard step == SQLITE_ROW else { throw Failure(message: String(cString: sqlite3_errmsg(handle))) }
            rows.append((0 ..< sqlite3_column_count(statement)).map { i in
                sqlite3_column_text(statement, i).map { String(cString: $0) } ?? ""
            })
        }
    }

    func integer(_ sql: String) throws -> Int {
        guard let text = try rows(sql).first?.first, let value = Int(text) else { throw Failure(message: "no number from \(sql)") }
        return value
    }

    func userVersion() throws -> Int { try integer("PRAGMA user_version") }
    func hasTable(_ name: String) throws -> Bool { try integer("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = '\(name)'") > 0 }
    func quickCheckPasses() throws -> Bool { try rows("PRAGMA quick_check(1)") == [["ok"]] }

    func count(in table: String, where condition: String? = nil) throws -> Int {
        guard try hasTable(table) else { return 0 }
        return try integer("SELECT count(*) FROM \"\(table)\"\(condition.map { " WHERE \($0)" } ?? "")")
    }

    func schema() throws -> DatabaseSchema {
        var columns: [String: Set<String>] = [:]
        for table in DatabaseSchema.inspectedTables where try hasTable(table) {
            columns[table] = try Set(rows("PRAGMA table_info(\"\(table)\")").map { $0[1] })
        }
        return DatabaseSchema(columns: columns)
    }
}
