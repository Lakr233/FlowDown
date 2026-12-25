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
    /// The data area in use then.
    public var erasedArea: String?
    /// The archived identity tokens of the accounts signed in whenever everything was erased, also on a device without a
    /// database. Their old iCloud history was erased with it, and is not read again to be on the safe side. Versions 709 and 710
    /// kept an empty one when there was no token, which says nothing about whose history it was.
    public var erasedHistories: [Data]?
    /// The CloudKit users of those accounts that gave no token: iCloud Drive is off.
    public var erasedHistoryUsers: Set<String>?
    /// The iCloud data area that was erased by a version before 709, which kept `erasedArea` only.
    public var erasedHistoryArea: String?
    /// Left by a reset that deleted the iCloud data, too: the `MigrationState.legacyPullCompletions` the new `migration.json`
    /// starts with, so that the old iCloud history is not read into the emptied iCloud again. Nil once it is there.
    public var pulledHistories: [String: Int64]?
    /// The database as it was when its models, servers and templates, and when its conversations were last gone through to
    /// the end. Nil or another one than now: something may have been written in 5.x since, and they are gone through again.
    public var readSmallFiles: OldDatabaseFingerprint?
    public var readConversations: OldDatabaseFingerprint?
    /// The database as it was when everything in it was moved, or erased, with nothing left over: only that one may be deleted
    /// without the person being told what is lost with it.
    public var moved: OldDatabaseFingerprint?
    /// The database as it was when it turned out to be damaged where the check of the database sees nothing.
    public var hiddenDamage: OldDatabaseFingerprint?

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

    /// `user` is the CloudKit user, for an account without a token. Nobody's history was erased when neither is known.
    public mutating func noteErasedHistory(token: Data?, user: String? = nil) {
        keepErasedHistoryOfEarlierVersion()
        if let token {
            guard erasedHistories?.contains(where: { DataAreaAccountIdentity.tokensEqual($0, token) }) != true else { return }
            erasedHistories?.append(token)
        } else if let user {
            erasedHistoryUsers = (erasedHistoryUsers ?? []).union([user])
        }
    }

    /// The person had the old iCloud history read again: what is in it counts, and so does what 5.x adds to it from then on.
    /// Which CloudKit user is signed in is not known yet, so none of them counts as erased any more.
    public mutating func forgetErasedHistory(area: String, token: Data?) {
        keepErasedHistoryOfEarlierVersion()
        erasedHistoryUsers = nil
        erasedHistories?.removeAll { $0.isEmpty }
        if let token { erasedHistories?.removeAll { DataAreaAccountIdentity.tokensEqual($0, token) } }
        if erasedHistoryArea == area || erasedHistoryArea == token.map(DataAreaChooser.identity(token:)) { erasedHistoryArea = nil }
    }

    /// The CloudKit users whose old iCloud history counts as erased. `known` are those whose history this device has read. After
    /// an erase of 709 or 710 without a token it may be any of these, and nobody else's: theirs is still read.
    public func erasedUsers(token: Data?, known: Set<String>) -> Set<String> {
        let users = erasedHistoryUsers ?? []
        return token == nil && erasedHistories?.contains(Data()) == true ? users.union(known) : users
    }

    /// Whether the old iCloud history of the account signed in now was erased. `area` is the data area in use. Without a token
    /// nobody knows whose history it is before it is read (`erasedUsers`).
    public func isHistoryErased(area: String, token: Data?) -> Bool {
        let erased = erasedHistories == nil ? isErased == true ? erasedArea : nil : erasedHistoryArea
        if let erased, erased == area || erased == token.map(DataAreaChooser.identity(token:)) { return true }
        guard let token else { return false }
        return erasedHistories?.contains { DataAreaAccountIdentity.tokensEqual($0, token) } == true
    }

    /// Once `erasedHistories` is there, `erasedArea` says nothing about a history. The data on this device is no account's.
    private mutating func keepErasedHistoryOfEarlierVersion() {
        guard erasedHistories == nil else { return }
        erasedHistories = []
        if isErased == true, erasedArea != LocalDataArea.identity { erasedHistoryArea = erasedArea }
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

/// Size and date of the 5.x database and of its `-wal` file, which tell whether something was written since.
public struct OldDatabaseFingerprint: Codable, Equatable, Sendable {
    public var size: Int64
    public var modifiedMs: Int64
    public var walSize: Int64
    public var walModifiedMs: Int64

    /// Nil without a database, and when it cannot be looked at now.
    public init?(databaseAt url: URL) {
        guard let database = try? Self.sizeAndDate(of: url), database.size > 0,
              let wal = try? Self.sizeAndDate(of: URL(fileURLWithPath: url.path + "-wal"))
        else { return nil }
        (size, modifiedMs) = database
        // An empty one says nothing, and is made by opening the database.
        (walSize, walModifiedMs) = wal.size > 0 ? wal : (0, 0)
    }

    /// When it was last written to.
    public var writtenMs: Int64 { max(modifiedMs, walModifiedMs) }

    /// Zero for a file that is not there.
    private static func sizeAndDate(of url: URL) throws -> (size: Int64, modifiedMs: Int64) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (0, 0) }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber, let date = attributes[.modificationDate] as? Date else {
            throw CocoaError(.fileReadUnknown)
        }
        return (size.int64Value, Int64((date.timeIntervalSince1970 * 1000).rounded()))
    }
}

public enum OldDatabaseRecordStore {
    public static let fileName = "old-database.json"
    private static let lock = NSLock()

    /// Beside `migration.json`, outside every data area.
    public static func fileURL(for area: any DataArea) -> URL {
        fileURL(besideStateFile: MigrationStateStore.fileURL(for: area))
    }

    /// Beside `migrationStateURL`.
    static func fileURL(besideStateFile migrationStateURL: URL) -> URL {
        migrationStateURL.deletingLastPathComponent().appendingPathComponent(fileName, isDirectory: false)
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
