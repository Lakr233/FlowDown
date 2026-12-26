import Foundation
import os

/// Deleting a conversation in a data area (step 3, mapping 二.12–二.13): its deletion marker, the local list of deletions
/// in progress, and the rule the launch applies to both.
///
/// - The marker is `Deleted/<id>` beside `Conversations/` (`ConversationPackage.deletedMarkerURL`), holding
///   `{"deletedAt":<ms>}`. It syncs with the data area and is never cleaned up: a device that syncs late, or converts
///   its rows late, sees it and does not bring the conversation back. A marker that is empty or cannot be read (written
///   before step 3, or by hand) says the conversation was deleted at no particular time: `deletedAt` is infinite and it
///   always wins.
/// - A delete here: the conversation goes on this device's list of deletions (`FDConvStore.pendingDeletions`, in
///   `Local/`, never synced), then the marker is written, then the package removed (coordinated), then the entry comes
///   off the list (`delete`). The launch finishes a delete that stopped half-way (`cleanUp`).
/// - A package is removed only when its conversation has a marker. A package that comes back with a marker (another
///   device synced it late) is removed again, unless it holds a record that is not erased and was written after the
///   marker's `deletedAt` (the conversation went on on a device that had not seen the delete): it stays, and the marker
///   goes, so the conversation is back everywhere (mapping 二.13, the one exception; Ato's review: kept as it is).
/// - A package or a marker not downloaded yet is never removed, nor decided on: its download is asked for, and a later
///   launch decides (Ato 二.中.1).
///
/// This replaces step 2's rule, which removed packages by the state of their database rows
/// (`FDConvSession.removeDeletedPackages`), for the conversations of a data area; a folder of conversations that is not
/// a data area's (step 2's own, a test's) keeps that rule.
public enum ConversationDeletion {
    /// Validation errors for deletion markers.
    public enum DeletionError: Error, Equatable, CustomStringConvertible {
        /// A placeholder id (`fdconv-pending:...`) or path-containing id was passed where a real conversation id is
        /// required.
        case invalidConversationId(String)
        /// Another device wrote to the conversation after the delete, which only a conflict version said.
        case wentOnElsewhere(String)

        public var description: String {
            switch self {
            case let .invalidConversationId(id):
                "invalid conversation id for deletion marker: \(id)"
            case let .wentOnElsewhere(id):
                "another device wrote to conversation \(id) after its delete"
            }
        }
    }

    /// Outcome of finalizing a locally recorded pending deletion for a not-downloaded placeholder package.
    public enum PlaceholderDeletionResult: Equatable, Sendable {
        /// Package downloaded; real UUID read from header, `Deleted/<realId>` written with the original `deletedAt`,
        /// package removed, and pending deletion cleared.
        case completed(realId: String, removedPackage: URL?)
        /// Package is still in iCloud and not downloaded yet; download was requested and the local entry stays.
        case waitingForDownload
        /// Package is already gone from the data area; local entry cleared.
        case missing
        /// Another device wrote a non-erased record after the local offline delete timestamp; package kept and
        /// local pending deletion cleared without writing a marker (Ato 5778 edge case 1).
        case resurrected(realId: String)
        /// Package is downloaded but could not be read or removed yet; local entry stays so a later attempt retries.
        case failed
    }

    /// What a marker says about the time of the delete.
    public enum Marker: Equatable, Sendable {
        /// The conversation was deleted at this time (milliseconds; `Int64.max` for a marker that says no time).
        case deletedAt(Int64)
        /// The marker is in iCloud and not on this device yet: its download was asked for.
        case notDownloaded
    }

    /// Whether `conversationId` is a valid flat filename under `Deleted/`: never empty, never hidden, never containing
    /// path separators, never a `fdconv-pending:` placeholder id, and never a small-file marker (`.fdmodel`/`.fdmcp`/`.fdtemplate`/`.fdmm`).
    public static func isValidMarkerConversationId(_ conversationId: String) -> Bool {
        let lower = conversationId.lowercased()
        guard !lower.isEmpty, lower != "..", !lower.hasPrefix(".") else { return false }
        guard !lower.hasPrefix(ConversationIndex.placeholderIdPrefix) else { return false }
        guard !lower.contains("/"), !lower.contains("\\") else { return false }
        guard SmallFileKind.parseMarkerName(lower) == nil else { return false }
        return true
    }

    static func validateMarkerURL(_ url: URL) throws {
        let standardized = url.standardizedFileURL
        let name = standardized.lastPathComponent
        guard isValidMarkerConversationId(name) else {
            throw DeletionError.invalidConversationId(name)
        }
        let components = standardized.pathComponents
        if components.contains(where: { $0.lowercased().hasPrefix(ConversationIndex.placeholderIdPrefix) }) {
            throw DeletionError.invalidConversationId(url.path)
        }
        if let deletedIndex = components.lastIndex(of: ConversationPackage.deletedDirectoryName),
           deletedIndex != components.count - 2
        {
            let nested = components[(deletedIndex + 1)...].joined(separator: "/")
            throw DeletionError.invalidConversationId(nested)
        }
    }

    /// The marker of a conversation of the folder of conversations `root`.
    public static func markerURL(root: URL, conversationId: String) -> URL {
        ConversationPackage.deletedMarkerURL(root: root, conversationId: conversationId)
    }

    /// The folder of markers beside `root` (`Deleted/`).
    public static func markersFolder(root: URL) -> URL {
        root.deletingLastPathComponent().appendingPathComponent(ConversationPackage.deletedDirectoryName, isDirectory: true)
    }

    /// The bytes of a marker: `{"deletedAt":<ms>}`; empty for a delete at no particular time (`Int64.max`).
    public static func markerData(deletedAt: Int64) -> Data {
        deletedAt == .max ? Data() : ConversationJSON.object(["deletedAt": .int(deletedAt)]).canonicalData()
    }

    /// The time a marker's bytes give: its `deletedAt`, or `Int64.max` when it has none (empty, not JSON, no number).
    public static func deletedAt(markerData data: Data) -> Int64 {
        guard let json = try? ConversationJSON.parse(data), let ms = json["deletedAt"]?.int64Value else { return .max }
        return ms
    }

    /// The marker at `url`, read in a coordinated access: nil when there is none. A marker not downloaded has its download
    /// asked for. One that cannot be read now counts as a marker at no particular time (`Int64.max`), as the table says
    /// for an unreadable marker: it always wins.
    public static func marker(at url: URL) -> Marker? {
        switch DataAreaItems.status(of: url) {
        case .missing:
            return nil
        case .notDownloaded:
            try? DataAreaRegistry.area(containing: url)?.startDownloading(url)
            return .notDownloaded
        case .downloaded:
            do {
                guard let data = try DataAreaFiles.readIfPresent(url) else { return nil }
                return .deletedAt(deletedAt(markerData: data))
            } catch {
                Logger.database.errorFile("[KWWK] cannot read the deletion marker \(SyncLog.file(url.lastPathComponent)): \(error.logCode)")
                return .deletedAt(.max)
            }
        }
    }

    /// What reading a marker finds, telling one that cannot be read now from an empty one.
    enum MarkerReading: Equatable {
        case none
        case notDownloaded
        /// It is here, and reading it failed.
        case unreadable
        case deletedAt(Int64)
    }

    /// The marker at `url` for a decision that throws away something kept nowhere else (a pending edit): one that cannot be
    /// read decides nothing, unlike `marker(at:)`, for which it always wins.
    static func readMarker(at url: URL) -> MarkerReading {
        switch DataAreaItems.status(of: url) {
        case .missing:
            return .none
        case .notDownloaded:
            try? DataAreaRegistry.area(containing: url)?.startDownloading(url)
            return .notDownloaded
        case .downloaded:
            do {
                guard let data = try DataAreaFiles.readIfPresent(url) else { return .none }
                return .deletedAt(deletedAt(markerData: data))
            } catch {
                Logger.database.errorFile("[KWWK] cannot read the deletion marker \(SyncLog.file(url.lastPathComponent)), edits waiting for it stay: \(error.logCode)")
                return .unreadable
            }
        }
    }

    /// Every conversation deletion marker in a folder of markers, by conversation id (lowercased).
    public static func markers(in folder: URL) -> [String: Marker] {
        var found: [String: Marker] = [:]
        for item in DataAreaItems.list(in: folder) where !item.isDirectory {
            guard isValidMarkerConversationId(item.name) else { continue }
            if let marker = marker(at: item.url) { found[item.name.lowercased()] = marker }
        }
        return found
    }

    /// Writes a conversation's marker (a small file, `DataAreaFiles.writeSmallFile` in one coordinated write with the
    /// read of the one there): a marker that says a later time, or none, stays as it is, so a marker is never moved
    /// earlier. Rejects any nested path under `Deleted/` or any `fdconv-pending:` placeholder id. Returns whether it
    /// was written.
    @discardableResult
    public static func writeMarker(at url: URL, deletedAt: Int64) throws -> Bool {
        try validateMarkerURL(url)
        return try DataAreaFiles.writing(url, options: .forReplacing) { actual in
            let manager = FileManager.default
            if manager.fileExists(atPath: actual.path) {
                let existing = Self.deletedAt(markerData: try Data(contentsOf: actual))
                guard existing < deletedAt else { return false }
            }
            try manager.createDirectory(at: actual.deletingLastPathComponent(), withIntermediateDirectories: true)
            try DataAreaFiles.replaceItem(at: actual, with: markerData(deletedAt: deletedAt))
            return true
        }
    }

    /// Whether the file holds a record that is not erased and was written after `deletedAt`: the conversation went on on a
    /// device that had not seen its delete. Never for a marker at no particular time (`Int64.max`).
    public static func hasRecords(after deletedAt: Int64, in contents: ConversationFileContents) -> Bool {
        guard deletedAt != .max else { return false }
        return contents.lines.contains { !$0.isErased && ($0.timestampMilliseconds ?? .min) > deletedAt }
    }

    // MARK: A Delete

    /// The steps of a delete after its listing (`FDConvStore.addPendingDeletion`, done first by the caller): the marker,
    /// then the edits waiting for its package dropped (never before the marker: a delete that fails there loses nothing), then the package removed when it is downloaded (a package not downloaded stays where it is: the marker removes it
    /// on the devices that have it), then the entry off the list. Coordinated; runs on the conversation's queue
    /// (`DataAreaQueue.conversation`), after the writes handed to it before. Throws at the first step that fails: the
    /// entry then stays on the list, and the next launch finishes the delete (`cleanUp`). So does a package with a conflict
    /// version that cannot be read, or that has something newer than the delete.
    public static func delete(conversationId: String, package: URL?, root: URL, deletedAt: Int64) throws {
        let id = conversationId.lowercased()
        guard isValidMarkerConversationId(id) else {
            throw DeletionError.invalidConversationId(conversationId)
        }
        let list = FDConvStore.pendingDeletionsURL(root: root)
        let isWritten = try writeMarker(at: markerURL(root: root, conversationId: id), deletedAt: deletedAt)
        SyncLog.deleted(id, deletedAt: deletedAt, isWritten: isWritten)
        let listed = FDConvStore.pendingDeletions(in: list).filter { $0.conversationId == id }
        listedWithMarker.withLock { $0.formUnion(listed) }
        // The package where it is now (renamed or moved, say), never one at its path that names another conversation. A header
        // whose id is no conversation's is damaged: that package is this conversation's own.
        var target = package
        if let expected = package {
            let status = FDConvStore.packageStatus(of: expected)
            if status == .missing || (status == .downloaded && FDConvStore.conversationId(ofPackage: expected).map { $0 != id && UUID(uuidString: $0) != nil } == true) {
                target = FDConvStore.existingPackage(conversationId: id, root: root)
            }
        } else {
            target = FDConvStore.existingPackage(conversationId: id, root: root)
        }
        if let target, FDConvStore.packageStatus(of: target) == .downloaded, try hasNewerConflictVersion(target, than: deletedAt) {
            throw DeletionError.wentOnElsewhere(id)
        }
        do {
            try PendingConversationEdits.remove(
                conversationId: id,
                packagePath: target.flatMap { FDConvStore.relativePath(ofPackage: $0, root: root) },
                in: PendingConversationEdits.fileURL(root: root),
            )
        } catch {
            Logger.database.errorFile("[KWWK] cannot drop the pending edit of deleted conversation \(id): \(error.logCode)")
        }
        if let target, FDConvStore.packageStatus(of: target) == .downloaded {
            try DataAreaFiles.remove(target)
        }
        // A reply kept because the package had gone (`UnwrittenRecords`) goes with the conversation.
        FDConvStore.removeReplyDrafts(conversationId: id, root: root)
        try FDConvStore.removePendingDeletion(conversationId: id, in: list)
        listedWithMarker.withLock { $0.subtract(listed) }
    }

    /// The deletes on the list whose marker was here since the app started. The launch looks at every one before the
    /// conversations are listed (`cleanUp`), so one that is not in it has not run yet.
    private static let listedWithMarker = OSAllocatedUnfairLock(initialState: Set<FDConvStore.PendingDeletion>())

    /// Takes a delete off the list when another device removed its marker, as the conversation went on there, and `contents`,
    /// its file here, has that too: the next launch would write the marker again. On the conversation's queue.
    static func removeOvertakenPendingDeletion(conversationId id: String, contents: ConversationFileContents, root: URL) throws {
        let list = FDConvStore.pendingDeletionsURL(root: root)
        guard marker(at: markerURL(root: root, conversationId: id)) == nil else { return }
        for entry in FDConvStore.pendingDeletions(in: list) where entry.conversationId == id {
            guard let deletedAt = entry.deletedAt, hasRecords(after: deletedAt, in: contents), listedWithMarker.withLock({ $0.contains(entry) }) else { continue }
            try FDConvStore.removePendingDeletion(entry, in: list)
            listedWithMarker.withLock { _ = $0.remove(entry) }
            Logger.database.infoFile("[KWWK] conversation \(id) came back from another device: its delete goes off the list")
        }
    }

    /// Reads the conflict versions of a package, into its file: whether they brought something written after `deletedAt`.
    /// What was in the file already does not count, the person deleted it. Throws when one cannot be read.
    private static func hasNewerConflictVersion(_ package: URL, than deletedAt: Int64) throws -> Bool {
        let jsonl = ConversationPackage.jsonlURL(package: package)
        guard let versions = DataAreaRegistry.area(containing: package)?.versions,
              !versions.conflictVersions(of: jsonl).isEmpty || !versions.conflictVersions(of: package).isEmpty
        else { return false }
        let known = try Set(ConversationFileContents.parse(DataAreaFiles.read(jsonl)).lines.map(\.raw))
        try ConversationConflicts.resolve(package: package, versions: versions)
        var merged = try ConversationFileContents.parse(DataAreaFiles.read(jsonl))
        merged.lines.removeAll { known.contains($0.raw) }
        return hasRecords(after: deletedAt, in: merged)
    }

    // MARK: Erase All Data

    public enum ErasedConversation: Sendable {
        case erased
        /// It was gone already, or never here.
        case notHere
        /// It stays: something was written in it since, on another device or before the erase went on.
        case wentOn
    }

    /// Deletes one conversation of an erase, on its queue. Without a marker (`writesMarker`, sync off) it goes from this device
    /// only. When this throws, the conversation is still there.
    public static func erase(
        _ conversation: EraseRecord.Conversation, erasedAt: Int64, root: URL, writesMarker: Bool,
    ) throws -> ErasedConversation {
        let package = packageToErase(conversation, root: root)
        let isDownloaded = package.map { FDConvStore.packageStatus(of: $0) != .notDownloaded } ?? false
        if let package, isDownloaded, try wasWritten(package, after: erasedAt, not: conversation.fileDate) { return .wentOn }
        var isErased = package != nil
        var marker: URL?
        if writesMarker, let id = conversation.id {
            let url = markerURL(root: root, conversationId: id)
            let isNew = DataAreaItems.status(of: url) == .missing
            let isWritten = try writeMarker(at: url, deletedAt: erasedAt)
            SyncLog.deleted(id, deletedAt: erasedAt, isWritten: isWritten)
            if isNew { marker = url }
            isErased = isErased || isWritten
        }
        if let package {
            do {
                if isDownloaded {
                    try DataAreaFiles.remove(package)
                } else if let path = FDConvStore.relativePath(ofPackage: package, root: root) {
                    // Once it is downloaded it says whose it is, and goes (`completePendingPlaceholderDeletion`).
                    try FDConvStore.addPendingDeletion(.placeholder(package: path, deletedAt: erasedAt), in: FDConvStore.pendingDeletionsURL(root: root))
                    try? DataAreaRegistry.area(containing: package)?.startDownloading(package)
                }
            } catch {
                if let marker { try? DataAreaFiles.remove(marker) }
                throw error
            }
        }
        do {
            try PendingConversationEdits.remove(
                conversationId: conversation.id, packagePath: conversation.package, in: PendingConversationEdits.fileURL(root: root),
            )
        } catch {
            Logger.database.errorFile("[Erase] cannot drop a pending edit of an erased conversation: \(error.logCode)")
        }
        if let id = conversation.id { FDConvStore.removeReplyDrafts(conversationId: id, root: root) }
        return isErased ? .erased : .notHere
    }

    /// Where the package is now, also one that was moved since. Never one that names another conversation.
    private static func packageToErase(_ conversation: EraseRecord.Conversation, root: URL) -> URL? {
        guard let path = conversation.package else { return nil }
        let package = root.appendingPathComponent(path, isDirectory: true)
        switch FDConvStore.packageStatus(of: package) {
        case .notDownloaded: return package
        case .downloaded:
            guard let id = conversation.id, let found = FDConvStore.conversationId(ofPackage: package), found != id, UUID(uuidString: found) != nil else { return package }
        case .missing:
            // Without its file.
            if FileManager.default.fileExists(atPath: package.path) { return package }
        }
        return conversation.id.flatMap { FDConvStore.existingPackage(conversationId: $0, root: root) }
    }

    /// Only a file that changed since is read.
    private static func wasWritten(_ package: URL, after erasedAt: Int64, not fileDate: Int64?) throws -> Bool {
        if DataAreaRegistry.area(containing: package)?.kind == .iCloud, try hasNewerConflictVersion(package, than: erasedAt) { return true }
        let jsonl = ConversationPackage.jsonlURL(package: package)
        let written = LocalDirectoryPackageScanner.jsonlStat(of: jsonl).mtimeMs
        guard written > erasedAt, written != fileDate else { return false }
        return try hasRecords(after: erasedAt, in: .parse(DataAreaFiles.read(jsonl)))
    }

    /// Finishes deleting a placeholder conversation (`fdconv-pending:<path>`) whose `package` and original `deletedAt`
    /// were recorded in `Local/pending-deletions.json`: requests download while `.notDownloaded`, and once `.downloaded`
    /// reads the real UUID from the package header, writes `Deleted/<realUUID>` with the original `deletedAt`, removes
    /// the package, clears any pending offline edits, and removes the local pending-deletion entry without ever exposing
    /// the conversation in the UI.
    @discardableResult
    public static func completePendingPlaceholderDeletion(
        _ entry: FDConvStore.PendingDeletion,
        root: URL,
        now: Date = Date(),
    ) -> PlaceholderDeletionResult {
        let list = FDConvStore.pendingDeletionsURL(root: root)
        guard !entry.package.isEmpty else {
            try? FDConvStore.removePendingDeletion(entry, in: list)
            return .missing
        }
        guard FDConvStore.pendingDeletions(in: list).contains(where: { $0.isPlaceholder && $0.package == entry.package }) else {
            return .missing
        }
        let package = root.appendingPathComponent(entry.package, isDirectory: true)
        switch FDConvStore.packageStatus(of: package) {
        case .missing:
            try? FDConvStore.removePendingDeletion(entry, in: list)
            return .missing
        case .notDownloaded:
            try? DataAreaRegistry.area(containing: package)?.startDownloading(package)
            return .waitingForDownload
        case .downloaded:
            let jsonlURL = ConversationPackage.jsonlURL(package: package)
            let contents: ConversationFileContents
            do {
                contents = ConversationFileContents.parse(try DataAreaFiles.read(jsonlURL))
            } catch {
                Logger.database.errorFile("[KWWK] cannot read downloaded placeholder package \(SyncLog.package(entry.package)): \(error.logCode)")
                return .failed
            }
            guard let realId = contents.header?.id?.lowercased(),
                  isValidMarkerConversationId(realId)
            else {
                Logger.database.errorFile("[KWWK] cannot read real conversation id from downloaded placeholder package \(SyncLog.package(entry.package))")
                return .failed
            }
            do {
                let deletedAt = entry.deletedAt ?? ConversationTimestamp.milliseconds(of: now)
                let outcome: PlaceholderDeletionResult = try DataAreaQueue.conversation(realId).run("finish pending placeholder deletion for \(realId)") {
                    guard FDConvStore.pendingDeletions(in: list).contains(where: { $0.isPlaceholder && $0.package == entry.package }) else {
                        return .missing
                    }
                    let markerPath = markerURL(root: root, conversationId: realId)
                    let existingMarker = marker(at: markerPath)
                    let effectiveDeletedAt: Int64
                    switch existingMarker {
                    case .notDownloaded:
                        return .waitingForDownload
                    case let .deletedAt(existingMs)?:
                        effectiveDeletedAt = max(existingMs, deletedAt)
                    case nil:
                        effectiveDeletedAt = deletedAt
                    }
                    // What another device wrote may still be only in a conflict version.
                    let latest = try ConversationConflicts.resolve(package: package)
                        ? ConversationFileContents.parse(DataAreaFiles.read(jsonlURL)) : contents
                    // Ato 5778 edge case 1: if another device wrote a non-erased record after the offline delete
                    // timestamp (and no newer marker supersedes it), keep the package and clear the local pending
                    // deletion instead of writing a marker and destroying the reply.
                    if hasRecords(after: effectiveDeletedAt, in: latest) {
                        if existingMarker != nil {
                            try? DataAreaFiles.remove(markerPath)
                        }
                        try FDConvStore.removePendingDeletion(entry, in: list)
                        return .resurrected(realId: realId)
                    }
                    let isWritten = try writeMarker(at: markerPath, deletedAt: deletedAt)
                    SyncLog.deleted(realId, deletedAt: deletedAt, isWritten: isWritten)
                    try? PendingConversationEdits.remove(
                        conversationId: realId,
                        packagePath: entry.package,
                        in: PendingConversationEdits.fileURL(root: root),
                    )
                    var removedPackage: URL?
                    if FDConvStore.packageStatus(of: package) == .downloaded {
                        try DataAreaFiles.remove(package)
                        removedPackage = package
                    }
                    try FDConvStore.removePendingDeletion(entry, in: list)
                    return .completed(realId: realId, removedPackage: removedPackage)
                }
                switch outcome {
                case .completed:
                    Logger.database.infoFile("[KWWK] finished pending placeholder deletion: wrote marker for \(realId) and removed \(SyncLog.package(entry.package))")
                case .resurrected:
                    Logger.database.infoFile("[KWWK] downloaded placeholder \(SyncLog.package(entry.package)) (\(realId)) has records written after its offline delete: kept and cleared from pending deletions")
                default:
                    break
                }
                return outcome
            } catch {
                Logger.database.errorFile("[KWWK] cannot finish pending placeholder deletion for \(SyncLog.package(entry.package)) (\(realId)): \(error.logCode)")
                return .failed
            }
        }
    }

    // MARK: The Launch

    /// What the launch clean-up did (`cleanUp`).
    public struct CleanUp: Equatable, Sendable {
        /// Packages removed: their conversations have markers.
        public var removed: [URL] = []
        /// Conversations that came back: their packages hold records written after their markers, which were removed.
        public var cameBack: [String] = []
        /// Markers written for deletes that stopped before writing them.
        public var markersWritten: [String] = []
        /// Entries that stay on the list (their package could not be removed, or step 2's entry the rows cannot decide).
        public var stillListed: [String] = []
    }

    /// The launch's clean-up of a data area's conversations (`FDConvSession.removeDeletedPackages` with the switch on):
    ///
    /// 1. Each conversation on the list of deletions was deleted here: its marker is written if the delete stopped before
    ///    it (at the time of this launch; a later time only keeps more records). An entry step 2 wrote before its row was
    ///    marked deleted (`PendingDeletion.marked` false) and without a marker is decided by `rows`, as step 2's rule did:
    ///    a row marked deleted makes it a delete, an active row takes it off the list (the conversation stays), no row (or
    ///    rows that cannot be read) leaves it listed.
    /// 2. Each downloaded package whose conversation (by its header) has a downloaded marker is removed, unless it holds a
    ///    record written after the marker (`hasRecords(after:in:)`): the marker is then removed and the package stays.
    ///    Packages and markers not downloaded are left as they are.
    /// 3. An entry comes off the list once its package is not here (removed, or never downloaded) or stayed as above.
    @discardableResult
    public static func cleanUp(
        root: URL, rows: (() throws -> (active: Set<String>, removed: Set<String>))? = nil, now: Date = Date(),
    ) -> CleanUp {
        var result = CleanUp()
        let list = FDConvStore.pendingDeletionsURL(root: root)
        let nowMs = ConversationTimestamp.milliseconds(of: now)
        var rowState: (active: Set<String>, removed: Set<String>)??
        func readRows() -> (active: Set<String>, removed: Set<String>)? {
            if let rowState { return rowState }
            var read: (active: Set<String>, removed: Set<String>)?
            do {
                if let state = try rows?() { read = (Set(state.active.map { $0.lowercased() }), Set(state.removed.map { $0.lowercased() })) }
            } catch {
                Logger.database.errorFile("[KWWK] cannot read the conversation rows for the list of deletions: \(error.logCode)")
            }
            rowState = .some(read)
            return read
        }
        var finishing: [FDConvStore.PendingDeletion] = []
        for entry in FDConvStore.pendingDeletions(in: list) {
            if entry.isPlaceholder {
                switch completePendingPlaceholderDeletion(entry, root: root, now: now) {
                case let .completed(realId, removedPackage):
                    result.markersWritten.append(realId)
                    if let removedPackage { result.removed.append(removedPackage) }
                case let .resurrected(realId):
                    result.cameBack.append(realId)
                case .missing:
                    break
                case .waitingForDownload, .failed:
                    result.stillListed.append(entry.conversationId)
                }
                continue
            }
            let id = entry.conversationId
            guard isValidMarkerConversationId(id) else {
                Logger.database.errorFile("[KWWK] ignoring invalid pending deletion id \(SyncLog.name(id))")
                try? FDConvStore.removePendingDeletion(entry, in: list)
                continue
            }
            let url = markerURL(root: root, conversationId: id)
            let marker = marker(at: url)
            if marker == nil, !entry.marked {
                guard let state = readRows() else {
                    result.stillListed.append(id)
                    continue
                }
                if state.active.contains(id) {
                    Logger.database.infoFile("[KWWK] conversation \(id) was listed for deletion before its row was marked and is not deleted, it stays")
                    try? FDConvStore.removePendingDeletion(entry, in: list)
                    continue
                }
                guard state.removed.contains(id) else {
                    result.stillListed.append(id)
                    continue
                }
            }
            if marker == nil {
                do {
                    let isWritten = try writeMarker(at: url, deletedAt: entry.deletedAt ?? nowMs)
                    SyncLog.deleted(id, deletedAt: entry.deletedAt ?? nowMs, isWritten: isWritten)
                    result.markersWritten.append(id)
                } catch {
                    Logger.database.errorFile("[KWWK] cannot write the deletion marker of conversation \(id): \(error.logCode)")
                    result.stillListed.append(id)
                    continue
                }
            }
            listedWithMarker.withLock { _ = $0.insert(entry) }
            finishing.append(entry)
        }

        var removals: [String] = []
        let markers = markers(in: markersFolder(root: root))
        if !markers.isEmpty {
            for package in FDConvStore.packages(root: root) {
                guard let id = FDConvStore.conversationId(ofPackage: package), case .deletedAt? = markers[id] else { continue }
                let outcome: (removed: URL?, cameBack: String?) = (try? DataAreaQueue.conversation(id).run("clean up deleted conversation \(id)") {
                    guard FDConvStore.packageStatus(of: package) == .downloaded,
                          case let .deletedAt(deletedAt)? = marker(at: markerURL(root: root, conversationId: id))
                    else { return (nil, nil) }
                    let contents: ConversationFileContents
                    do {
                        // What another device wrote may still be only in a conflict version.
                        try ConversationConflicts.resolve(package: package)
                        contents = ConversationFileContents.parse(try DataAreaFiles.read(ConversationPackage.jsonlURL(package: package)))
                    } catch {
                        Logger.database.errorFile("[KWWK] cannot read the file of deleted conversation \(id), it stays: \(error.logCode)")
                        return (nil, nil)
                    }
                    if hasRecords(after: deletedAt, in: contents) {
                        do {
                            try DataAreaFiles.remove(markerURL(root: root, conversationId: id))
                            Logger.database.infoFile("[KWWK] conversation \(id) has records written after its delete: it stays, its deletion marker goes")
                            return (nil, id)
                        } catch {
                            Logger.database.errorFile("[KWWK] cannot remove the deletion marker of conversation \(id), which came back: \(error.logCode)")
                            return (nil, nil)
                        }
                    }
                    do {
                        try DataAreaFiles.remove(package)
                        // Another device may have deleted it. A second copy of it that is still here may come back.
                        if FDConvStore.existingPackage(conversationId: id, root: root) == nil { FDConvStore.removeReplyDrafts(conversationId: id, root: root) }
                        return (package, nil)
                    } catch {
                        Logger.database.errorFile("[KWWK] cannot remove the file of deleted conversation \(id): \(error.logCode)")
                        return (nil, nil)
                    }
                }) ?? (nil, nil)
                if let removed = outcome.removed {
                    result.removed.append(removed)
                    if case let .deletedAt(deletedAt)? = markers[id] { removals.append("\(id) file removed, marker deletedAt=\(SyncLog.time(deletedAt))") }
                }
                if let cameBack = outcome.cameBack { result.cameBack.append(cameBack) }
            }
        }

        SyncLog.info(each: removals) { "\($0) files removed, their conversations have markers" }

        for entry in finishing {
            let id = entry.conversationId
            let package = root.appendingPathComponent(entry.package, isDirectory: true)
            let otherAtPath = !entry.package.isEmpty
                && FDConvStore.packageStatus(of: package) == .downloaded
                && FDConvStore.conversationId(ofPackage: package).map { $0 != id } == true
            let done = entry.package.isEmpty || result.cameBack.contains(id) || FDConvStore.packageStatus(of: package) != .downloaded || otherAtPath
            guard done else {
                result.stillListed.append(id)
                continue
            }
            if !result.cameBack.contains(id) {
                FDConvStore.removeReplyDrafts(conversationId: id, root: root)
                PendingConversationEdits.discardIfDeleted(
                    conversationId: id,
                    packagePath: (entry.package.isEmpty || otherAtPath) ? nil : entry.package,
                    root: root,
                )
            }
            do { try FDConvStore.removePendingDeletion(entry, in: list) } catch {
                Logger.database.errorFile("[KWWK] cannot take conversation \(id) off the list of deletions: \(error.logCode)")
            }
        }
        if !result.removed.isEmpty || !result.cameBack.isEmpty || !result.markersWritten.isEmpty {
            Logger.database.infoFile("[KWWK] deletions: \(result.removed.count) files removed, \(result.cameBack.count) conversations back, \(result.markersWritten.count) markers written")
        }
        return result
    }

    // MARK: Two Data Areas

    /// What merging two folders of markers did (`mergeMarkers`).
    public struct MarkerMerge: Equatable, Sendable {
        /// Markers written: `first/<id>` or `second/<id>`.
        public var written: [String] = []
        /// Conversations whose marker is not downloaded on one side: left for a later merge (their download was asked for).
        public var waiting: [String] = []
    }

    /// Merges the markers of two data areas both ways (Ato 二.中.2: the switch between the local and the iCloud data area
    /// is commit 6's; the rule is here): for each conversation with a marker on either side, both sides end with the
    /// marker that says the later time (one at no particular time beats any time), written where it is missing or
    /// earlier. A marker is never removed and never moved earlier, so no conversation deleted on one side comes back from
    /// the other, and merging again changes nothing. A conversation whose marker is not downloaded on a side waits.
    @discardableResult
    public static func mergeMarkers(of first: any DataArea, and second: any DataArea) throws -> MarkerMerge {
        try mergeMarkers(first.deletedURL, second.deletedURL)
    }

    @discardableResult
    public static func mergeMarkers(_ first: URL, _ second: URL) throws -> MarkerMerge {
        let one = markers(in: first)
        let two = markers(in: second)
        var result = MarkerMerge()
        for id in Set(one.keys).union(two.keys).sorted() {
            let a = one[id]
            let b = two[id]
            if a == .notDownloaded || b == .notDownloaded {
                result.waiting.append(id)
                continue
            }
            func time(_ marker: Marker?) -> Int64? { if case let .deletedAt(ms)? = marker { ms } else { nil } }
            let winner = max(time(a) ?? .min, time(b) ?? .min)
            if (time(a) ?? .min) < winner, try writeMarker(at: first.appendingPathComponent(id, isDirectory: false), deletedAt: winner) {
                result.written.append("first/\(id)")
            }
            if (time(b) ?? .min) < winner, try writeMarker(at: second.appendingPathComponent(id, isDirectory: false), deletedAt: winner) {
                result.written.append("second/\(id)")
            }
        }
        return result
    }
}
