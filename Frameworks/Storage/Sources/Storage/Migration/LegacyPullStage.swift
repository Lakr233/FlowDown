import Foundation
import os

// MARK: - Fetched Values

/// One record read from a legacy (5.x) CloudKit zone, reduced to what `LegacyCloudKitRecordDecoder` needs.
/// Never logged: a `CloudModel` payload may hold its token.
public struct LegacyFetchedRecord: Codable, Equatable, Sendable {
    public var recordName: String
    public var payload: Data?
    /// The payload as a file, for payloads too large to hold in memory with the rest: a path while the record is being
    /// received, then the name of a file in the stage folder.
    public var payloadFile: String?
    public var lastModifiedMs: Int64

    public init(recordName: String, payload: Data?, payloadFile: String? = nil, lastModifiedMs: Int64 = 0) {
        self.recordName = recordName
        self.payload = payload
        self.payloadFile = payloadFile
        self.lastModifiedMs = lastModifiedMs
    }
}

/// Everything one zone fetch brought, up to the change token returned with it.
public struct LegacyFetchedBatch: Codable, Equatable, Sendable {
    public var records: [LegacyFetchedRecord]
    public var deletedRecordNames: [String]

    public init(records: [LegacyFetchedRecord] = [], deletedRecordNames: [String] = []) {
        self.records = records
        self.deletedRecordNames = deletedRecordNames
    }
}

/// A pulled attachment whose bytes stay in the stage folder until its conversation is migrated.
public struct LegacyStagedAttachment: Equatable, Sendable {
    var file: URL
    var lastModifiedMs: Int64
}

// MARK: - Checkpoint

/// Where an unfinished legacy pull stands, zone by zone. A zone's `token` never covers a record that is not in one of
/// its `batches` files.
struct LegacyPullCheckpoint: Codable, Equatable {
    struct Zone: Codable, Equatable {
        /// Archived `CKServerChangeToken`; `nil` reads the zone from its beginning.
        var token: Data?
        /// Number of staged batch files, `1 ... batches`. A file with a higher number belongs to no checkpoint.
        var batches = 0
        var records = 0
        var deletions = 0
        var finished = false
        /// Consecutive attempts at the next batch in which iCloud could not deliver every record.
        var incompleteAttempts = 0
        /// Records iCloud failed to deliver even after exhausting retries, moved past so the pull can finish.
        var skipped: Int?
    }

    static let currentVersion = 1

    var version = currentVersion
    /// iCloud user the tokens and records belong to.
    var account: String?
    /// The person asked for this pull, so it continues on the next launch even while sync is off.
    var requested = false
    var zones: [String: Zone] = [:]
}

// MARK: - Stage

/// Records of an unfinished legacy pull, kept on disk so the next launch continues where this one stopped.
///
/// Batches are staged rather than merged one by one because a batch is not a mergeable unit: CloudKit returns records in
/// change order, so a message can arrive long before its conversation, and a conversation package is written and verified
/// as a whole. The merge therefore runs once, over the complete history.
///
/// Order of writes: the batch file is written and synced to disk first, then the checkpoint that counts it and moves the
/// token past it. A crash in between leaves an uncounted file, which the same batch overwrites when it is read again.
///
/// The folder is beside `migration.json` in the local state folder: never in the data area, never in a backup, and removed
/// as soon as the pulled history is merged.
public final class LegacyPullStage: @unchecked Sendable {
    public static let folderName = "legacy-pull"
    static let checkpointFileName = "checkpoint.json"
    /// Payloads being received from iCloud; nothing refers to them until their batch is saved.
    static let incomingFolderName = "incoming"
    /// Conversations already written from exactly the batches that are saved: they are not written again when the app was
    /// closed before all of them were.
    private static let writtenFileName = "written.json"
    /// Larger payloads (attachments, mostly) get a file of their own.
    static let inlinePayloadLimit = 16 * 1024

    enum StageError: Error, LocalizedError {
        case superseded
        case unreadableBatch(zone: String)

        var errorDescription: String? {
            switch self {
            case .superseded: "Another pull took over."
            case let .unreadableBatch(zone): "A saved batch of \(zone) cannot be read."
            }
        }
    }

    /// Latest stage opened for each folder: a cancelled pull that is still winding down must not write over its successor.
    private static let owners = OSAllocatedUnfairLock(initialState: [String: UUID]())

    let folder: URL
    private let owner = UUID()
    /// Only read and changed inside `owners`, or by the single pull using this stage.
    private(set) var checkpoint = LegacyPullCheckpoint()

    static func folder(besideStateFile stateURL: URL) -> URL {
        stateURL.deletingLastPathComponent().appendingPathComponent(folderName, isDirectory: true)
    }

    /// Removes the stage at `folder` (merged, or the person erased all data). A pull still using it can no longer write.
    static func discard(_ folder: URL) {
        owners.withLockUnchecked { owners in
            owners[folder.standardizedFileURL.path] = nil
            guard FileManager.default.fileExists(atPath: folder.path) else { return }
            do {
                // The checkpoint goes first: batch files alone mean nothing.
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(checkpointFileName))
                try FileManager.default.removeItem(at: folder)
            } catch {
                Logger.syncEngine.errorFile("[MigrationPull] cannot remove saved batches: \(error.logCode)")
            }
        }
    }

    public static func discard(besideStateFile stateURL: URL) {
        discard(folder(besideStateFile: stateURL))
    }

    public static func account(besideStateFile stateURL: URL) -> String? {
        account(at: folder(besideStateFile: stateURL))
    }

    init(folder: URL) throws {
        self.folder = folder
        try Self.owners.withLockUnchecked { owners in
            owners[folder.standardizedFileURL.path] = owner
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var excluded = folder
            try? excluded.setResourceValues(values)
            try? FileManager.default.removeItem(at: Self.incomingFolder(in: folder))
        }
        checkpoint = Self.readCheckpoint(at: checkpointURL)
    }

    /// Whether the pull saved at `folder` was started by the person.
    static func wasRequested(at folder: URL) -> Bool {
        readCheckpoint(at: folder.appendingPathComponent(checkpointFileName, isDirectory: false)).requested
    }

    /// How many records the pull saved beside `stateURL` has read so far.
    public static func savedRecords(besideStateFile stateURL: URL) -> Int {
        savedRecords(at: folder(besideStateFile: stateURL))
    }

    static func savedRecords(at folder: URL) -> Int {
        readCheckpoint(at: folder.appendingPathComponent(checkpointFileName, isDirectory: false)).zones.values.reduce(0) { $0 + $1.records }
    }

    static func writtenConversations(at folder: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(writtenFileName, isDirectory: false)) else { return [] }
        return (try? JSONDecoder().decode(Set<String>.self, from: data)) ?? []
    }

    /// Only for a pull with saved batches: what another one brings says nothing about the next.
    static func saveWrittenConversations(_ ids: Set<String>, at folder: URL) {
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(checkpointFileName, isDirectory: false).path) else { return }
        do {
            try LocalStateFiles.encoded(ids.sorted()).write(to: folder.appendingPathComponent(writtenFileName, isDirectory: false), options: .atomic)
        } catch {
            // They are written once more, which changes nothing.
            Logger.syncEngine.errorFile("[MigrationPull] cannot save which conversations were written: \(error.logCode)")
        }
    }

    /// Before anything new is saved, which may change any of them.
    private func forgetWrittenConversations() throws {
        let url = folder.appendingPathComponent(Self.writtenFileName, isDirectory: false)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    static func incomingFolder(in folder: URL) -> URL {
        folder.appendingPathComponent(incomingFolderName, isDirectory: true)
    }

    /// The iCloud user whose records are saved at `folder`.
    static func account(at folder: URL) -> String? {
        readCheckpoint(at: folder.appendingPathComponent(checkpointFileName, isDirectory: false)).account
    }

    var isFresh: Bool {
        checkpoint.zones.values.allSatisfy { $0 == LegacyPullCheckpoint.Zone() }
    }

    func zone(_ name: String) -> LegacyPullCheckpoint.Zone {
        checkpoint.zones[name] ?? .init()
    }

    // MARK: Changes

    /// Stores `batch` durably, then moves the zone's token past it.
    func append(_ batch: LegacyFetchedBatch, zone name: String, token: Data?, finished: Bool, skipped: Int = 0) throws {
        var zone = zone(name)
        if !batch.records.isEmpty || !batch.deletedRecordNames.isEmpty {
            try forgetWrittenConversations()
            var batch = batch
            for index in batch.records.indices {
                let payloadName = "\(name)-\(zone.batches + 1)-\(index).payload"
                if let received = batch.records[index].payloadFile {
                    try install(URL(fileURLWithPath: received), as: folder.appendingPathComponent(payloadName))
                } else if let payload = batch.records[index].payload, payload.count > Self.inlinePayloadLimit {
                    try write(payload, to: folder.appendingPathComponent(payloadName))
                } else {
                    continue
                }
                batch.records[index].payload = nil
                batch.records[index].payloadFile = payloadName
            }
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try write(encoder.encode(batch), to: batchURL(zone: name, number: zone.batches + 1))
            zone.batches += 1
            zone.records += batch.records.count
            zone.deletions += batch.deletedRecordNames.count
        }
        zone.token = token
        zone.finished = finished
        zone.incompleteAttempts = 0
        if skipped > 0 {
            zone.skipped = (zone.skipped ?? 0) + skipped
        }
        try update { $0.zones[name] = zone }
    }

    /// Ends a zone that no longer exists, keeping what was read from it.
    func finish(zone name: String) throws {
        var zone = zone(name)
        zone.finished = true
        try update { $0.zones[name] = zone }
    }

    /// Reads the zone from its beginning again. Its files are left for the new batches to overwrite.
    func restart(zone name: String) throws {
        try forgetWrittenConversations()
        try update { $0.zones[name] = .init() }
    }

    /// The person asked for a pull: finished zones are read again from their last token.
    func markRequested() throws {
        try update { checkpoint in
            checkpoint.requested = true
            for name in checkpoint.zones.keys {
                checkpoint.zones[name]?.finished = false
            }
        }
    }

    /// Ties the stage to one iCloud user; tokens and records of another user are dropped. Returns false when they were.
    func bind(account: String) throws -> Bool {
        guard checkpoint.account != account else { return true }
        let hadOther = !isFresh
        try update { checkpoint in
            if hadOther {
                checkpoint.zones = [:]
                checkpoint.requested = false
            }
            checkpoint.account = account
        }
        if hadOther {
            removeStagedFiles()
        }
        return !hadOther
    }

    func countIncompleteAttempt(zone name: String) throws -> Int {
        var zone = zone(name)
        zone.incompleteAttempts += 1
        try update { $0.zones[name] = zone }
        return zone.incompleteAttempts
    }

    // MARK: Result

    /// Decodes everything staged, except the bytes of large attachments: those are read when their conversation is migrated,
    /// so attachments never sit in memory all at once. A record that appears in several batches (it changed while the pull was
    /// interrupted) counts once, as the latest batch has it: changed or deleted.
    func loadDelta(zoneNames: [String]) throws -> LegacyPullDelta {
        var delta = LegacyPullDelta(nextChangeToken: zoneNames.first.flatMap { zone($0).token })
        delta.account = checkpoint.account
        for name in zoneNames {
            delta.skippedRecordCount += zone(name).skipped ?? 0
            var seen: Set<String> = []
            for number in stride(from: zone(name).batches, to: 0, by: -1) {
                do {
                    try autoreleasepool {
                        let batch = try PropertyListDecoder().decode(
                            LegacyFetchedBatch.self,
                            from: Data(contentsOf: batchURL(zone: name, number: number)),
                        )
                        // Within one batch CloudKit reports each record once.
                        let deleted = batch.deletedRecordNames.filter { seen.insert($0).inserted }
                        let records = batch.records.filter { seen.insert($0.recordName).inserted }
                        try delta.append(LegacyCloudKitRecordDecoder.decode(
                            fetched: records, deletedRecordNames: deleted, payloadFolder: folder,
                        ))
                    }
                } catch {
                    Logger.syncEngine.errorFile("[MigrationPull] saved batch \(number) of \(name) cannot be read, reading the zone again: \(error.logCode)")
                    try restart(zone: name)
                    throw StageError.unreadableBatch(zone: name)
                }
            }
        }
        return delta
    }

    // MARK: Files

    func batchURL(zone: String, number: Int) -> URL {
        folder.appendingPathComponent("\(zone)-\(number).batch", isDirectory: false)
    }

    private var checkpointURL: URL {
        folder.appendingPathComponent(Self.checkpointFileName, isDirectory: false)
    }

    private static func readCheckpoint(at checkpointURL: URL) -> LegacyPullCheckpoint {
        guard FileManager.default.fileExists(atPath: checkpointURL.path) else { return .init() }
        do {
            let saved = try JSONDecoder().decode(LegacyPullCheckpoint.self, from: Data(contentsOf: checkpointURL))
            if saved.version == LegacyPullCheckpoint.currentVersion { return saved }
            Logger.syncEngine.errorFile("[MigrationPull] checkpoint version \(saved.version) is unknown, starting over")
        } catch {
            Logger.syncEngine.errorFile("[MigrationPull] checkpoint cannot be read, starting over: \(error.logCode)")
        }
        return .init()
    }

    private func update(_ change: (inout LegacyPullCheckpoint) -> Void) throws {
        var next = checkpoint
        change(&next)
        try write(LocalStateFiles.encoded(next), to: checkpointURL)
        checkpoint = next
    }

    /// Replaces `url` with `data` atomically, after `data` itself has reached the disk.
    private func write(_ data: Data, to url: URL) throws {
        try Self.owners.withLockUnchecked { owners in
            guard owners[folder.standardizedFileURL.path] == owner else { throw StageError.superseded }
            let temporary = url.appendingPathExtension("tmp")
            try data.write(to: temporary)
            try Self.syncAndRename(temporary, to: url)
        }
    }

    /// Removes staged batch/payload files left behind by a previous iCloud account after the checkpoint was reset.
    private func removeStagedFiles() {
        Self.owners.withLockUnchecked { owners in
            guard owners[folder.standardizedFileURL.path] == owner else { return }
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
            for entry in entries {
                let name = entry.lastPathComponent
                if name == Self.checkpointFileName || name == Self.incomingFolderName { continue }
                try? fm.removeItem(at: entry)
            }
        }
    }

    /// Moves a received payload into the stage, after it has reached the disk.
    private func install(_ received: URL, as url: URL) throws {
        try Self.owners.withLockUnchecked { owners in
            guard owners[folder.standardizedFileURL.path] == owner else { throw StageError.superseded }
            // Files copied from CloudKit's CKAsset cache may carry read-only permissions (0400/0444); ensure owner
            // write permission before opening for fsync and keep sensitive payloads owner-only.
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: received.path)
            try Self.syncAndRename(received, to: url)
        }
    }

    private static func syncAndRename(_ temporary: URL, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard rename(temporary.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

extension LegacyPullDelta {
    mutating func append(_ other: LegacyPullDelta) {
        conversations += other.conversations
        messages += other.messages
        attachments += other.attachments
        cloudModels += other.cloudModels
        mcpServers += other.mcpServers
        chatTemplates += other.chatTemplates
        deletedRecordKeys += other.deletedRecordKeys
        stagedAttachments.merge(other.stagedAttachments) { current, _ in current }
        skippedRecordCount += other.skippedRecordCount
    }
}
