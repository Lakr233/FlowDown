import Foundation
import os

/// `Local/migration-session.json`: the migration the person sees as one, from its start until it is ended by hand, with the
/// account, with sync or with an erase. In a file of its own: build 706 drops what it does not know when it writes
/// `migration.json`.
public struct MigrationSessionRecord: Codable, Equatable, Sendable {
    public var areaIdentity: String
    /// The archived identity token of the iCloud account signed in then: the data area on this device names none.
    public var accountToken: Data?
    /// The person started it with "Migrate Data". Otherwise the app did, at a launch or for another data area.
    public var isRequested: Bool
    public var isFinished: Bool
    /// The lowercased ids of the conversations it updated, each once however often it was written.
    public var updatedIds: Set<String>?
    /// `MigrationState.legacyPullCompletedAtMs` when it began, 0 for none. Nil when that is not known.
    public var legacyPullBefore: Int64?
    /// Every conversation was looked at. What was gone was made again, or counts as not moved until the old iCloud history is
    /// read. What is gone after that was deleted since.
    public var lookedForLostConversations: Bool?
    /// The person closed its page with "Later": it goes on by itself, and no launch opens the page for it again.
    public var isPutOff: Bool?

    /// How many conversations it updated, for the completed page after the app was closed.
    public var updatedConversations: Int? { updatedIds?.count }

    public init(areaIdentity: String, accountToken: Data?, isRequested: Bool) {
        self.areaIdentity = areaIdentity
        self.accountToken = accountToken
        self.isRequested = isRequested
        isFinished = false
    }

    /// Whether it did everything and was only closed before that was noted: the old iCloud history is merged since it began.
    /// Known from the same write that says so in `migration.json`, and by another value, not a later one: the clock may have
    /// been set back.
    public func isOver(with state: MigrationState) -> Bool {
        guard !isRequested || lookedForLostConversations == true, let legacyPullBefore, state.matchesAreaIdentity(areaIdentity), state.legacyPullCompletedOnce, !state.pendingLegacyCloudPull,
              let completedAt = state.legacyPullCompletedAtMs
        else { return false }
        return completedAt != legacyPullBefore
    }

    /// Whether it may go on in this data area with this account.
    public func belongs(toArea identity: String, accountToken: Data?) -> Bool {
        areaIdentity == identity && DataAreaAccountIdentity.tokensEqual(self.accountToken, accountToken)
    }
}

public enum MigrationSessionStore {
    public static let fileName = "migration-session.json"

    /// Beside `migration.json`, outside every data area.
    public static func fileURL(for area: any DataArea) -> URL {
        MigrationStateStore.fileURL(for: area).deletingLastPathComponent().appendingPathComponent(fileName, isDirectory: false)
    }

    /// Nil without a file, and for one that cannot be read: a migration that was not finished is due again without it.
    public static func read(from url: URL) -> MigrationSessionRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(MigrationSessionRecord.self, from: data)
    }

    /// Replaces the file, or removes it for nil.
    public static func save(_ record: MigrationSessionRecord?, to url: URL) throws {
        if let record {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try LocalStateFiles.encoded(record).write(to: url, options: .atomic)
        } else if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}
