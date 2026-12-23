import Foundation

/// `Local/old-database.json`: what this device knows about its 5.x database (`Documents/Objects.db`), which stays where it
/// is after it was moved. In a file of its own: build 706 drops what it does not know when it writes `migration.json`.
///
/// A field that is missing was not known to the version that wrote the file, and says nothing.
public struct OldDatabaseRecord: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    /// Everything was erased on this device: nothing of the database is moved or shown any more.
    public var isErased: Bool?

    public init(version: Int = currentVersion, isErased: Bool? = nil) {
        self.version = version
        self.isErased = isErased
    }
}

public enum OldDatabaseRecordStore {
    public static let fileName = "old-database.json"
    private static let lock = NSLock()

    /// Beside `migration.json`, outside every data area.
    public static func fileURL(for area: any DataArea) -> URL {
        MigrationStateStore.fileURL(for: area).deletingLastPathComponent().appendingPathComponent(fileName, isDirectory: false)
    }

    /// Nil without a file, and for one that cannot be decoded, which is moved aside. Throws when it is there and cannot be
    /// read now.
    public static func read(from url: URL) throws -> OldDatabaseRecord? {
        try lock.withLock { try readLocked(from: url) }
    }

    @discardableResult
    public static func update(at url: URL, _ mutate: (inout OldDatabaseRecord) -> Void) throws -> OldDatabaseRecord {
        try lock.withLock {
            var record = try readLocked(from: url) ?? OldDatabaseRecord()
            mutate(&record)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try LocalStateFiles.encoded(record).write(to: url, options: .atomic)
            return record
        }
    }

    private static func readLocked(from url: URL) throws -> OldDatabaseRecord? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        if let record = try? JSONDecoder().decode(OldDatabaseRecord.self, from: data) { return record }
        let aside = LocalStateFiles.asideURL(for: url)
        try FileManager.default.moveItem(at: url, to: aside)
        Logger.database.errorFile("[Migration] \(url.lastPathComponent) cannot be decoded, moved aside as \(aside.lastPathComponent)")
        return nil
    }
}
