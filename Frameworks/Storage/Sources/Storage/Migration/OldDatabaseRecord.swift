import Foundation

/// `Local/old-database.json`: what this device knows about its 5.x database (`Documents/Objects.db`), which stays where it
/// is after it was moved. In a file of its own: build 706 drops what it does not know when it writes `migration.json`.
///
/// A field that is missing was not known to the version that wrote the file, and says nothing.
public struct OldDatabaseRecord: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    /// The iCloud data area the database was moved into first, and the account's archived identity token. The database is
    /// that account's: it goes into no other one, and not back onto this device when the account is gone. Nil while it was
    /// only moved on this device.
    public var ownerIdentity: String?
    public var ownerToken: Data?
    /// Everything was erased on this device: nothing of the database is moved or shown any more.
    public var isErased: Bool?
    /// Left by a reset that deleted the iCloud data, too: the `MigrationState.legacyPullCompletions` the new `migration.json`
    /// starts with, so that the old iCloud history is not read into the emptied iCloud again. Nil once it is there.
    public var pulledHistories: [String: Int64]?

    public init(
        version: Int = currentVersion,
        ownerIdentity: String? = nil,
        ownerToken: Data? = nil,
        isErased: Bool? = nil,
        pulledHistories: [String: Int64]? = nil,
    ) {
        self.version = version
        self.ownerIdentity = ownerIdentity
        self.ownerToken = ownerToken
        self.isErased = isErased
        self.pulledHistories = pulledHistories
    }

    /// The record of a device that moved its database with build 706, which kept none: the owner is the first iCloud data
    /// area `migration.json` names. Nil when it names none.
    public init?(movedWithoutRecord state: MigrationState) {
        guard let owner = state.firstICloudAreaIdentity else { return nil }
        self.init(ownerIdentity: owner)
    }

    /// Whether the database is this iCloud account's. The identity is a hash of the token, whose bytes can change with the
    /// system for the same account.
    public func isOwned(byArea identity: String?, token: Data?) -> Bool {
        guard let ownerIdentity else { return false }
        if ownerIdentity == identity || token.map(DataAreaChooser.identity(token:)) == ownerIdentity { return true }
        guard let ownerToken, let token else { return false }
        return DataAreaAccountIdentity.tokensEqual(ownerToken, token)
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
