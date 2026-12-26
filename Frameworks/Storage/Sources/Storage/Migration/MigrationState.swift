import Foundation

/// Kind of legacy item migrated from FlowDown 5.x `Objects.db` / CloudKit into a 6.0 data area.
public enum MigrationItemKind: String, CaseIterable, Codable, Hashable, Sendable {
    case model
    case mcp
    case template
    case conversation

    public var smallFileKind: SmallFileKind? {
        switch self {
        case .model: .model
        case .mcp: .mcp
        case .template: .template
        case .conversation: nil
        }
    }

    /// Nil for what 5.x did not have.
    public init?(_ smallFileKind: SmallFileKind) {
        switch smallFileKind {
        case .model: self = .model
        case .mcp: self = .mcp
        case .template: self = .template
        case .managedModel: return nil
        }
    }
}

/// Identifies a single migration item across Phase 1 (small files) and Phase 2 (conversations).
public struct MigrationItemKey: Equatable, Hashable, Sendable {
    public let kind: MigrationItemKind
    public let id: String

    public init(kind: MigrationItemKind, id: String) {
        self.kind = kind
        self.id = id
    }

    public var storageKey: String {
        MigrationState.failureKey(kind: kind, id: id)
    }
}

/// Persistent failure record for one item that failed conversion, write, or verification (table 2.1 item 6).
/// Stored strictly in `Local/migration.json` (never inside a data area; never contains secrets).
public struct MigrationFailureRecord: Codable, Equatable, Hashable, Sendable {
    public var kind: MigrationItemKind
    public var id: String
    public var title: String
    public var attempts: Int
    public var lastError: String
    public var lastAttemptMs: Int64
    /// Whether only the old iCloud history has this conversation, not the old database of this device. Nil when that is not known.
    public var isOnlyInLegacyHistory: Bool?

    public init(
        kind: MigrationItemKind,
        id: String,
        title: String,
        attempts: Int,
        lastError: String,
        lastAttemptMs: Int64,
        isOnlyInLegacyHistory: Bool? = nil,
    ) {
        self.kind = kind
        self.id = id
        self.title = title
        self.attempts = attempts
        self.lastError = lastError
        self.lastAttemptMs = lastAttemptMs
        self.isOnlyInLegacyHistory = isOnlyInLegacyHistory
    }
}

/// Per-device checkpointed migration state persisted at `Application Support/FlowDown/Local/migration.json`
/// (step 3, commit 7; mapping sections 1, 2.1, 5). Never placed inside a data area.
public struct MigrationState: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var targetAreaIdentity: String?
    public var smallFilesCompleted: Bool
    public var conversationsCompleted: Bool
    public var pendingLegacyCloudPull: Bool
    /// The legacy CloudKit history of the iCloud account in use was read to its end AND merged. From then on only the
    /// person starts a pull. Follows the account when the data area changes (`legacyPullCompletions`).
    public var legacyPullCompletedOnce: Bool
    /// When that happened; `nil` when it was before this was recorded.
    public var legacyPullCompletedAtMs: Int64?
    /// Completed pulls in milliseconds, by `"account:<CloudKit user>"` and by `"area:<iCloud data area identity>"`: this file
    /// serves every data area of the device, and each iCloud account has its own history.
    public var legacyPullCompletions: [String: Int64]?
    /// Failure keys of pulled items that could not be merged, or not yet, without a file to be downloaded. While all of them are out of automatic retries, the pull
    /// waits for the person, with its saved batches kept (`isLegacyPullWaitingForPerson`). Empty when the history was read to its
    /// end and has nothing for what waits for a download; nil before a pull got that far, and once it is completed.
    public var legacyPullBlockedItems: Set<String>?
    /// Non-retired records iCloud could not deliver or that could not be decoded in the last completed legacy pull.
    /// Kept non-nil when positive so "Delete Old Data" stays unavailable until a clean rerun succeeds.
    public var legacyPullSkippedRecords: Int?
    public var legacyPullChangeToken: Data?
    /// `"<kind>:<lowerId>" -> source modifiedMs` for verified small files (and tombstones).
    public var completedSmallFiles: [String: Int64]
    /// `"<lowerId>" -> max source modifiedMs` across conversation + messages + attachments.
    public var completedConversations: [String: Int64]
    /// The `completedConversations` of the iCloud data areas used before, by their identity: back in one, a conversation
    /// moved into it then and without a package now was deleted there, and is not made again. By `local`, what is not to be made
    /// again on this device once sync is turned off (`leaveOut`).
    public var completedConversationsByArea: [String: [String: Int64]]?
    /// By data area, which of its `completedConversations` may still have to be moved although they have a deletion marker. 6.0.1
    /// counted each of those as moved, also one 5.x went on with after the delete. No entry: nobody looked yet. Empty: all done.
    public var deletionsToCompare: [String: Set<String>]?
    /// `"<kind>:<lowerId>" -> failure record` (auto-retried up to 3 launches; manual retry ignores cap).
    public var failedItems: [String: MigrationFailureRecord]
    /// The failure keys of what can only be moved once a file of this version is downloaded from iCloud. As long as there is one,
    /// the old data stays: `conversationsCompleted` may be from before. 706 and 707 drop this.
    public var itemsNotDownloaded: Set<String>?
    /// For the migration page, as of the last run that went through them, and nil before one did: the conversations of the old
    /// database that are in this version, those of them that were deleted, and those only the old iCloud history had.
    public var deviceConversationCount: Int?
    public var deletedConversationCount: Int?
    public var addedConversationCount: Int?
    /// How many `deviceConversationCount` and `addedConversationCount` would be if nothing had failed: what failed may be there
    /// all the same, as it was before.
    public var deviceConversationTotal: Int?
    public var addedConversationTotal: Int?
    /// Set when the old database is damaged and only what can be read of it was moved: what is lost, as far as it did not come
    /// from elsewhere, like the old iCloud history.
    public var oldDatabaseDamage: LegacyDatabaseDamage?
    /// Those of `completedConversations` that were read before the old database turned out to be damaged where the check sees nothing:
    /// a part of them may not have been found. Each is read once more.
    public var conversationsToReadAgain: Set<String>?
    /// `DataAreaMigrationOrchestrator.putBackLostSecrets` went through everything.
    public var lookedForLostSecrets: Bool?

    public init(
        version: Int = currentVersion,
        targetAreaIdentity: String? = nil,
        smallFilesCompleted: Bool = false,
        conversationsCompleted: Bool = false,
        pendingLegacyCloudPull: Bool = false,
        legacyPullCompletedOnce: Bool = false,
        legacyPullCompletedAtMs: Int64? = nil,
        legacyPullCompletions: [String: Int64]? = nil,
        legacyPullBlockedItems: Set<String>? = nil,
        legacyPullSkippedRecords: Int? = nil,
        legacyPullChangeToken: Data? = nil,
        completedSmallFiles: [String: Int64] = [:],
        completedConversations: [String: Int64] = [:],
        failedItems: [String: MigrationFailureRecord] = [:],
    ) {
        self.version = version
        self.targetAreaIdentity = targetAreaIdentity
        self.smallFilesCompleted = smallFilesCompleted
        self.conversationsCompleted = conversationsCompleted
        self.pendingLegacyCloudPull = pendingLegacyCloudPull
        self.legacyPullCompletedOnce = legacyPullCompletedOnce
        self.legacyPullCompletedAtMs = legacyPullCompletedAtMs
        self.legacyPullCompletions = legacyPullCompletions
        self.legacyPullBlockedItems = legacyPullBlockedItems
        self.legacyPullSkippedRecords = legacyPullSkippedRecords
        self.legacyPullChangeToken = legacyPullChangeToken
        self.completedSmallFiles = completedSmallFiles
        self.completedConversations = completedConversations
        self.failedItems = failedItems
    }

    public static func smallFileKey(kind: SmallFileKind, id: String) -> String {
        "\(kind.rawValue):\(id.lowercased())"
    }

    public static func conversationKey(id: String) -> String {
        id.lowercased()
    }

    public static func failureKey(kind: MigrationItemKind, id: String) -> String {
        "\(kind.rawValue):\(id.lowercased())"
    }

    /// Lowercased ids of conversations currently listed in `failedItems`.
    public var failedConversationIds: Set<String> {
        Set(failedItems.values.filter { $0.kind == .conversation }.map { $0.id.lowercased() })
    }

    /// Whether any failed item still has automatic retry attempts remaining (`attempts < maxAutoRetryAttempts`; Ato 5824 M1).
    public func hasRetriableFailures(
        maxAutoRetryAttempts: Int = DataAreaMigrationOrchestrator.defaultMaxAutoRetryAttempts,
    ) -> Bool {
        failedItems.values.contains { $0.attempts < maxAutoRetryAttempts }
    }

    /// Whether any failed small-file item (`model`, `mcp`, `template`) still has automatic retries remaining (Ato 5824 M1).
    public func hasRetriableSmallFileFailures(
        maxAutoRetryAttempts: Int = DataAreaMigrationOrchestrator.defaultMaxAutoRetryAttempts,
    ) -> Bool {
        failedItems.values.contains { $0.kind != .conversation && $0.attempts < maxAutoRetryAttempts }
    }

    /// Log line for a launch that does not read the legacy CloudKit history because that is already done.
    public var legacyPullSkippedLogLine: String {
        let date = legacyPullCompletedAtMs
            .flatMap { $0 > 0 ? $0 : nil }
            .map { Date(millisecondsSince1970: $0).formatted(.iso8601) } ?? "an unrecorded date"
        return "[MigrationPull] skipped: already completed at \(date)"
    }

    /// Returns whether this state's completion flags apply to `areaIdentity`.
    public func matchesAreaIdentity(_ areaIdentity: String) -> Bool {
        targetAreaIdentity == areaIdentity
    }

    /// The conversations moved into the data area `areaIdentity` so far, also while another one is in use.
    public func completedConversations(inArea areaIdentity: String) -> [String: Int64] {
        matchesAreaIdentity(areaIdentity) ? completedConversations : completedConversationsByArea?[areaIdentity] ?? [:]
    }

    /// Whether some conversations with a deletion marker were never compared with the old database.
    public func hasDeletionsToCompare(inArea areaIdentity: String) -> Bool {
        matchesAreaIdentity(areaIdentity) && deletionsToCompare?[areaIdentity]?.isEmpty != true
    }

    /// Up to when the rows of a conversation with a deletion marker were compared with it; nil when they were not.
    func comparedMs(_ lowerId: String) -> Int64? {
        guard let area = targetAreaIdentity, let left = deletionsToCompare?[area], !left.contains(lowerId),
              failedItems[Self.failureKey(kind: .conversation, id: lowerId)] == nil
        else { return nil }
        return completedConversations[lowerId]
    }

    // MARK: Legacy Pull Completion

    private static let iCloudAreaPrefix = "icloud-"

    /// CloudKit users whose legacy history was already merged on this device.
    public var completedLegacyPullAccounts: Set<String> {
        Set((legacyPullCompletions ?? [:]).keys.compactMap { key in
            key.hasPrefix("account:") ? String(key.dropFirst("account:".count)) : nil
        })
    }

    /// The first iCloud data area this device moved its data into, as far as it is known: the one whose history was merged
    /// first, else the one in use.
    var firstICloudAreaIdentity: String? {
        let merged = (legacyPullCompletions ?? [:]).filter { $0.key.hasPrefix("area:" + Self.iCloudAreaPrefix) }
        let first = merged.min { ($0.value, $0.key) < ($1.value, $1.key) }
        return first.map { String($0.key.dropFirst("area:".count)) }
            ?? targetAreaIdentity.flatMap { $0.hasPrefix(Self.iCloudAreaPrefix) ? $0 : nil }
    }

    /// The completed pulls to keep when the iCloud data area `identity` was deleted by the person: its history counts as
    /// merged, too, however far it was read.
    public func legacyPullCompletions(afterDeleting identity: String, atMs: Int64) -> [String: Int64] {
        (legacyPullCompletions ?? [:]).merging(["area:\(identity)": atMs], uniquingKeysWith: max)
    }

    /// Records that the legacy history of the iCloud account in use needs no further pull.
    public mutating func completeLegacyPull(account: String?, atMs: Int64, skippedRecords: Int = 0) {
        legacyPullCompletedOnce = true
        legacyPullCompletedAtMs = atMs
        pendingLegacyCloudPull = false
        legacyPullBlockedItems = nil
        legacyPullSkippedRecords = skippedRecords > 0 ? skippedRecords : nil
        if let account {
            legacyPullCompletions = (legacyPullCompletions ?? [:]).merging(["account:\(account)": atMs], uniquingKeysWith: max)
        }
        if let targetAreaIdentity, targetAreaIdentity.hasPrefix(Self.iCloudAreaPrefix) {
            legacyPullCompletions = (legacyPullCompletions ?? [:]).merging(["area:\(targetAreaIdentity)": atMs], uniquingKeysWith: max)
        }
    }

    /// Whether the old iCloud history is still to be read. It was, to its end, when only single items are left.
    public var hasUnreadLegacyHistory: Bool {
        pendingLegacyCloudPull && legacyPullBlockedItems == nil
    }

    /// Whether every conversation of this device was gone through. `conversationsCompleted` says more: that none of them waits for
    /// a download.
    public var hasGoneThroughDevice: Bool {
        conversationsCompleted || deviceConversationCount != nil
    }

    /// Whether something of the old database on this device waits for a download. What the old iCloud history has new is due with
    /// that, by `legacyPullBlockedItems`.
    public var hasDeviceItemsNotDownloaded: Bool {
        itemsNotDownloaded?.subtracting(legacyPullBlockedItems ?? []).isEmpty == false
    }

    /// Whether one of `itemsNotDownloaded` waits for no download any more. For callers off the main thread; `packages` are those of
    /// `area`, listed once for all items.
    private static func isDownloaded(_ key: String, in area: any DataArea, packages: FDConvStore.PackageListing) -> Bool {
        let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let kind = MigrationItemKind(rawValue: parts[0]) else { return true }
        if let kind = kind.smallFileKind { return area.status(of: kind.fileURL(in: area, id: parts[1])) != .notDownloaded }
        let marker = ConversationDeletion.markerURL(root: area.conversationsURL, conversationId: parts[1])
        return ConversationDeletion.marker(at: marker) != .notDownloaded
            && packages.package(of: parts[1]).map(FDConvStore.packageStatus(of:)) != .notDownloaded
    }

    /// The ones of `itemsNotDownloaded` that wait for no download any more. For callers off the main thread.
    public func itemsDownloadedSince(in area: any DataArea) -> Set<String> {
        let packages = FDConvStore.PackageListing(root: area.conversationsURL)
        return (itemsNotDownloaded ?? []).filter { Self.isDownloaded($0, in: area, packages: packages) }
    }

    /// Whether that is all of them; ends at the first one that is missing.
    public func isEverythingDownloaded(in area: any DataArea) -> Bool {
        let packages = FDConvStore.PackageListing(root: area.conversationsURL)
        return (itemsNotDownloaded ?? []).allSatisfy { Self.isDownloaded($0, in: area, packages: packages) }
    }

    /// Whether the item can only be moved once a file is downloaded; nil changes nothing.
    mutating func note(isNotDownloaded: Bool?, for key: MigrationItemKey) {
        guard let isNotDownloaded else { return }
        var keys = itemsNotDownloaded ?? []
        if isNotDownloaded { keys.insert(key.storageKey) } else { keys.remove(key.storageKey) }
        itemsNotDownloaded = keys.isEmpty ? nil : keys
    }

    /// The old data was gone through, and has only `items` of these kinds: nothing waits for others any more.
    mutating func forgetNotDownloaded(besides items: [MigrationItemKey], of kinds: Set<MigrationItemKind>) {
        guard let keys = itemsNotDownloaded else { return }
        let there = Set(items.map(\.storageKey))
        let left = keys.filter { key in there.contains(key) || !kinds.contains { key.hasPrefix("\($0.rawValue):") } }
        itemsNotDownloaded = left.isEmpty ? nil : left
    }

    /// Whether the pull is only held up by items that used up their automatic retries. Launches then leave it alone;
    /// "Try Again" and "Migrate Data" continue it. Once one of those items is migrated or deleted, it is due again.
    public func isLegacyPullWaitingForPerson(
        maxAutoRetryAttempts: Int = DataAreaMigrationOrchestrator.defaultMaxAutoRetryAttempts,
    ) -> Bool {
        guard let blocked = legacyPullBlockedItems, !blocked.isEmpty else { return false }
        return blocked.allSatisfy { (failedItems[$0]?.attempts ?? 0) >= maxAutoRetryAttempts }
    }

    /// Resets per-area progress when targeting a different data area root. The legacy pull follows the iCloud account: an
    /// iCloud data area of another account has its own; the data area on this device names no account and changes nothing.
    public mutating func prepareForAreaIdentity(_ areaIdentity: String) {
        guard targetAreaIdentity != areaIdentity else { return }
        let completedBefore = completedConversations(inArea: areaIdentity)
        if let left = targetAreaIdentity, left.hasPrefix(Self.iCloudAreaPrefix), !completedConversations.isEmpty {
            completedConversationsByArea = (completedConversationsByArea ?? [:]).merging([left: completedConversations]) { $1 }
        }
        if areaIdentity.hasPrefix(Self.iCloudAreaPrefix) {
            // A completion from before accounts were recorded belongs to the data area used until now. When that one names no
            // account either, it goes on counting for the new one.
            if legacyPullCompletedOnce, legacyPullCompletions == nil {
                if targetAreaIdentity?.hasPrefix(Self.iCloudAreaPrefix) != true { targetAreaIdentity = areaIdentity }
                completeLegacyPull(account: nil, atMs: legacyPullCompletedAtMs ?? 0)
            }
            let completedAt = legacyPullCompletions?["area:\(areaIdentity)"]
            legacyPullCompletedOnce = completedAt != nil
            legacyPullCompletedAtMs = completedAt
            legacyPullSkippedRecords = nil
            legacyPullChangeToken = nil
        }
        pendingLegacyCloudPull = false
        legacyPullBlockedItems = nil
        targetAreaIdentity = areaIdentity
        smallFilesCompleted = false
        conversationsCompleted = false
        completedSmallFiles = [:]
        completedConversations = completedBefore
        // Whatever is moved from now on is compared at once.
        if completedBefore.isEmpty { deletionsToCompare = (deletionsToCompare ?? [:]).merging([areaIdentity: []]) { $1 } }
        failedItems = [:]
        itemsNotDownloaded = nil
        deviceConversationCount = nil
        deletedConversationCount = nil
        addedConversationCount = nil
        deviceConversationTotal = nil
        addedConversationTotal = nil
        oldDatabaseDamage = nil
        conversationsToReadAgain = nil
    }
}

/// Thread-safe atomic reader/writer for `Local/migration.json` (never inside a data area).
/// Corrupt JSON files are moved aside as `migration.json.corrupt-<ms>-<rand>` and never overwritten.
public enum MigrationStateStore {
    public static let fileName = "migration.json"
    private static let lock = NSLock()

    /// `<local state>/migration.json` for `area`, resolved via `DataAreaRegistry` (always outside the data area).
    public static func fileURL(for area: any DataArea) -> URL {
        let folder = DataAreaRegistry.localFolder(for: area)
            ?? FDConvStore.localStateFolder(forRoot: area.conversationsURL)
        return folder.appendingPathComponent(fileName, isDirectory: false)
    }

    public static func read(from url: URL) -> MigrationState {
        lock.withLock {
            readLocked(from: url)
        }
    }

    public static func write(_ state: MigrationState, to url: URL) throws {
        try lock.withLock {
            try writeLocked(state, to: url)
        }
    }

    /// Atomically reads, mutates, and persists `Local/migration.json` under lock so concurrent background
    /// checkpoints and on-demand single-conversation migrations never clobber one another.
    @discardableResult
    public static func update(at url: URL, _ mutate: (inout MigrationState) -> Void) throws -> MigrationState {
        try lock.withLock {
            var state = readLocked(from: url)
            mutate(&state)
            try writeLocked(state, to: url)
            return state
        }
    }

    /// Merges a checkpoint snapshot from an orchestrator run into disk state without losing concurrent on-demand
    /// completions recorded for the same `targetAreaIdentity`.
    @discardableResult
    public static func mergeCheckpoint(
        _ snapshot: MigrationState,
        touchedFailureKeys: Set<String>,
        to url: URL,
    ) throws -> MigrationState {
        try lock.withLock {
            var current = readLocked(from: url)
            if current.targetAreaIdentity == nil || current.targetAreaIdentity == snapshot.targetAreaIdentity {
                current.version = snapshot.version
                current.targetAreaIdentity = snapshot.targetAreaIdentity
                current.smallFilesCompleted = current.smallFilesCompleted || snapshot.smallFilesCompleted
                current.conversationsCompleted = current.conversationsCompleted || snapshot.conversationsCompleted
                current.pendingLegacyCloudPull = snapshot.pendingLegacyCloudPull
                current.legacyPullCompletedOnce = current.legacyPullCompletedOnce || snapshot.legacyPullCompletedOnce
                if let completedAt = snapshot.legacyPullCompletedAtMs {
                    current.legacyPullCompletedAtMs = max(current.legacyPullCompletedAtMs ?? .min, completedAt)
                }
                current.legacyPullBlockedItems = snapshot.legacyPullBlockedItems
                current.legacyPullSkippedRecords = snapshot.legacyPullSkippedRecords
                if let completions = snapshot.legacyPullCompletions {
                    current.legacyPullCompletions = (current.legacyPullCompletions ?? [:]).merging(completions, uniquingKeysWith: max)
                }
                if let token = snapshot.legacyPullChangeToken {
                    current.legacyPullChangeToken = token
                }
                current.itemsNotDownloaded = snapshot.itemsNotDownloaded
                current.deviceConversationCount = snapshot.deviceConversationCount ?? current.deviceConversationCount
                current.deletedConversationCount = snapshot.deletedConversationCount ?? current.deletedConversationCount
                current.addedConversationCount = snapshot.addedConversationCount ?? current.addedConversationCount
                current.deviceConversationTotal = snapshot.deviceConversationTotal ?? current.deviceConversationTotal
                current.addedConversationTotal = snapshot.addedConversationTotal ?? current.addedConversationTotal
                current.oldDatabaseDamage = snapshot.oldDatabaseDamage
                current.conversationsToReadAgain = snapshot.conversationsToReadAgain
                for (key, ms) in snapshot.completedSmallFiles {
                    current.completedSmallFiles[key] = max(current.completedSmallFiles[key] ?? .min, ms)
                }
                for (key, ms) in snapshot.completedConversations {
                    current.completedConversations[key] = max(current.completedConversations[key] ?? .min, ms)
                }
                if let left = snapshot.deletionsToCompare {
                    current.deletionsToCompare = (current.deletionsToCompare ?? [:]).merging(left) { $0.intersection($1) }
                }
                for key in touchedFailureKeys {
                    if let record = snapshot.failedItems[key] {
                        current.failedItems[key] = record
                    } else {
                        current.failedItems.removeValue(forKey: key)
                    }
                }
                // Also clear any failure whose item is now marked completed.
                for (key, record) in Array(current.failedItems) {
                    switch record.kind {
                    case .conversation:
                        if current.completedConversations[record.id.lowercased()] != nil,
                           snapshot.failedItems[key] == nil
                        {
                            current.failedItems.removeValue(forKey: key)
                        }
                    case .model, .mcp, .template:
                        if let sfKind = record.kind.smallFileKind,
                           current.completedSmallFiles[MigrationState.smallFileKey(kind: sfKind, id: record.id)] != nil,
                           snapshot.failedItems[key] == nil
                        {
                            current.failedItems.removeValue(forKey: key)
                        }
                    }
                }
                try writeLocked(current, to: url)
                return current
            }
            // Different area identity: write snapshot cleanly for the new target area.
            try writeLocked(snapshot, to: url)
            return snapshot
        }
    }

    private static func readLocked(from url: URL) -> MigrationState {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else { return MigrationState() }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            Logger.database.errorFile("[Migration] cannot read \(url.lastPathComponent): \(error.logCode)")
            return MigrationState()
        }
        do {
            return try JSONDecoder().decode(MigrationState.self, from: data)
        } catch {
            let aside = LocalStateFiles.asideURL(for: url)
            do {
                try manager.moveItem(at: url, to: aside)
                Logger.database.errorFile(
                    "[Migration] \(url.lastPathComponent) cannot be decoded, moved aside as \(aside.lastPathComponent)",
                )
            } catch {
                Logger.database.errorFile(
                    "[Migration] \(url.lastPathComponent) cannot be decoded nor moved aside: \(error.logCode)",
                )
            }
            return MigrationState()
        }
    }

    private static func writeLocked(_ state: MigrationState, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LocalStateFiles.encoded(state).write(to: url, options: .atomic)
    }
}

/// Batched atomic checkpoint writer flushing `Local/migration.json` every `itemThreshold` items (20)
/// OR `flushInterval` seconds (2 s), plus on explicit phase boundaries, stop, and errors (table 5).
final class MigrationCheckpointWriter {
    let url: URL
    let itemThreshold: Int
    let flushInterval: TimeInterval
    private var dirtyItems = 0
    private var touchedFailureKeys: Set<String> = []
    private var lastFlush: Date

    init(url: URL, itemThreshold: Int = 20, flushInterval: TimeInterval = 2.0, now: Date = Date()) {
        self.url = url
        self.itemThreshold = max(1, itemThreshold)
        self.flushInterval = max(0.05, flushInterval)
        lastFlush = now
    }

    func markItemChanged(touchedFailureKey: String? = nil, state: MigrationState, now: Date = Date()) throws {
        dirtyItems += 1
        if let touchedFailureKey {
            touchedFailureKeys.insert(touchedFailureKey)
        }
        if dirtyItems >= itemThreshold || now.timeIntervalSince(lastFlush) >= flushInterval {
            try flushNow(state: state, now: now)
        }
    }

    func recordFailureKey(_ key: String) {
        touchedFailureKeys.insert(key)
    }

    @discardableResult
    func flushNow(state: MigrationState, now: Date = Date()) throws -> MigrationState {
        let merged = try MigrationStateStore.mergeCheckpoint(state, touchedFailureKeys: touchedFailureKeys, to: url)
        dirtyItems = 0
        touchedFailureKeys.removeAll()
        lastFlush = now
        return merged
    }
}
