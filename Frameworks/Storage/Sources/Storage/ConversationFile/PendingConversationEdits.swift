import Foundation

/// A rename, icon change, favourite toggle, or auto-rename change made while a conversation's package is not
/// downloaded from iCloud yet (step 3, commit 4; Ato 5738 item 1).
///
/// Kept in `Application Support/FlowDown/Local/pending-info-edits.json` (never inside the data area, never synced):
/// survives relaunch, drives the list display while the package downloads, is appended to the package's jsonl once it
/// arrives, and is removed from `Local/` only after that coordinated write succeeds.
public struct PendingConversationEdit: Codable, Equatable, Sendable {
    /// Lowercased conversation id when known; nil when edited as a brand-new not-downloaded placeholder whose header has
    /// not been read yet.
    public var conversationId: String?
    /// Package relative path under `Conversations/` (`yyyy-MM/yyyy-MM-dd/HH-mm-ss-<id8>.fdconv`), when known.
    public var packagePath: String?
    /// Creation timestamp in milliseconds (UTC).
    public var creationMs: Int64
    public var title: String?
    /// `"emoji"`, `"attachment"`, or `"removed"`.
    public var iconKind: String?
    public var iconValue: String?
    /// Attachment bytes when `iconKind == "attachment"`.
    public var iconPicture: Data?
    public var isFavorite: Bool?
    public var autoRename: Bool?
    public var modelId: String?
    public var updatedAtMs: Int64
    /// When a field was changed, for those changed before `updatedAtMs` (by `Field`). An app that does not know it takes
    /// `updatedAtMs` for all.
    public var earlierMs: [String: Int64]?

    /// What an edit can change, as `earlierMs` names it.
    enum Field: String, CaseIterable {
        case title, icon, isFavorite, autoRename, modelId

        /// Its name in the records of the file.
        var key: String { self == .title ? "name" : rawValue }
    }

    public init(
        conversationId: String?,
        packagePath: String?,
        creationMs: Int64,
        info: ConversationInfo,
        iconPicture: Data? = nil,
        updatedAtMs: Int64 = ConversationTimestamp.milliseconds(of: Date()),
    ) {
        self.conversationId = conversationId?.lowercased()
        self.packagePath = packagePath
        self.creationMs = creationMs
        title = info.title
        switch info.icon {
        case let .emoji(emoji)?:
            iconKind = "emoji"
            iconValue = emoji
            self.iconPicture = nil
        case let .attachment(name)?:
            iconKind = "attachment"
            iconValue = name
            self.iconPicture = iconPicture
        case .removed?:
            iconKind = "removed"
            iconValue = nil
            self.iconPicture = nil
        case nil:
            iconKind = nil
            iconValue = nil
            self.iconPicture = nil
        }
        isFavorite = info.isFavorite
        autoRename = info.autoRename
        modelId = info.modelId
        self.updatedAtMs = updatedAtMs
    }

    public var icon: ConversationInfo.Icon? {
        switch iconKind {
        case "emoji": iconValue.map { .emoji($0) }
        case "attachment": iconValue.map { .attachment($0) }
        case "removed": .removed
        default: nil
        }
    }

    public var info: ConversationInfo {
        ConversationInfo(title: title, icon: icon, isFavorite: isFavorite, autoRename: autoRename, modelId: modelId)
    }

    public var isEmpty: Bool { info.isEmpty }

    /// Whether this edit changes `field`.
    private func changes(_ field: Field) -> Bool { info.has(field) }

    /// When `field` was changed.
    private func time(of field: Field) -> Int64 { earlierMs?[field.rawValue] ?? updatedAtMs }

    /// What this edit changes with the time it was changed, the earliest first.
    var timedChanges: [(info: ConversationInfo, milliseconds: Int64)] {
        var changes: [Int64: ConversationInfo] = [:]
        for field in Field.allCases where self.changes(field) { changes[time(of: field), default: ConversationInfo()].take(field, from: info) }
        return changes.sorted { $0.key < $1.key }.map { ($0.value, $0.key) }
    }

    /// This edit without what `lines` changed later: the last change wins, whichever device wrote it.
    func withoutFields(changedLaterIn lines: [ConversationLine]) -> PendingConversationEdit {
        var kept = self
        for field in Field.allCases where changes(field) {
            let time = time(of: field)
            guard ConversationInfo(lines: lines.filter { ConversationInfo.time(of: field.key, in: $0) > time }).has(field) else { continue }
            switch field {
            case .title: kept.title = nil
            case .icon: (kept.iconKind, kept.iconValue, kept.iconPicture) = (nil, nil, nil)
            case .isFavorite: kept.isFavorite = nil
            case .autoRename: kept.autoRename = nil
            case .modelId: kept.modelId = nil
            }
        }
        return kept
    }

    /// Whether this edit is for the conversation `id`, or for the package at `path`. Two known ids decide alone: a path can
    /// hold another conversation than the one the edit was made to. The path counts only when an id is not known.
    public func matches(conversationId id: String?, packagePath path: String?) -> Bool {
        if let id = Self.known(id), let mine = Self.known(conversationId) { return id == mine }
        if let path, !path.isEmpty, let mine = packagePath { return mine == path }
        return false
    }

    /// `id` lowercased; nil when it is empty or a placeholder's, which name no conversation.
    private static func known(_ id: String?) -> String? {
        guard let id = id?.lowercased(), !id.isEmpty, !id.hasPrefix(ConversationIndex.placeholderIdPrefix) else { return nil }
        return id
    }

    /// Merges a later edit over this one, keeping earlier fields that the later edit leaves unset.
    public func merging(_ newer: PendingConversationEdit) -> PendingConversationEdit {
        var merged = self
        var earlier = earlierMs ?? [:]
        for field in Field.allCases {
            if newer.changes(field) {
                earlier[field.rawValue] = newer.earlierMs?[field.rawValue]
            } else if changes(field), earlier[field.rawValue] == nil {
                earlier[field.rawValue] = updatedAtMs
            }
        }
        merged.earlierMs = earlier.isEmpty ? nil : earlier
        if let id = Self.known(newer.conversationId) { merged.conversationId = id }
        if let path = newer.packagePath, !path.isEmpty { merged.packagePath = path }
        if let title = newer.title { merged.title = title }
        if let iconKind = newer.iconKind {
            merged.iconKind = iconKind
            merged.iconValue = newer.iconValue
            merged.iconPicture = newer.iconPicture
        }
        if let isFavorite = newer.isFavorite { merged.isFavorite = isFavorite }
        if let autoRename = newer.autoRename { merged.autoRename = autoRename }
        if let modelId = newer.modelId { merged.modelId = modelId }
        merged.updatedAtMs = max(updatedAtMs + 1, newer.updatedAtMs)
        return merged
    }
}

extension ConversationInfo {
    func has(_ field: PendingConversationEdit.Field) -> Bool {
        switch field {
        case .title: title != nil
        case .icon: icon != nil
        case .isFavorite: isFavorite != nil
        case .autoRename: autoRename != nil
        case .modelId: modelId != nil
        }
    }

    mutating func take(_ field: PendingConversationEdit.Field, from other: ConversationInfo) {
        switch field {
        case .title: title = other.title
        case .icon: icon = other.icon
        case .isFavorite: isFavorite = other.isFavorite
        case .autoRename: autoRename = other.autoRename
        case .modelId: modelId = other.modelId
        }
    }
}

/// Manages `Local/pending-info-edits.json` (never inside the data area) for edits made to not-downloaded conversations
/// (Ato 5738 item 1).
public enum PendingConversationEdits {
    public static let fileName = "pending-info-edits.json"
    private static let lock = NSLock()
    /// By the path of the file: edits it could not take (a full disk), the only copy of what the person changed. They count
    /// like those in the file, which takes them the next time it is read or written.
    private nonisolated(unsafe) static var unstored: [String: [PendingConversationEdit]] = [:]

    /// `<local state>/pending-info-edits.json` (`FDConvStore.localStateFolder(forRoot:)`).
    public static func fileURL(root: URL) -> URL {
        FDConvStore.localStateFolder(forRoot: root).appendingPathComponent(fileName, isDirectory: false)
    }

    /// Every pending edit in `file`, and those it could not take yet; empty when there is none or the file cannot be read. A
    /// file that fails to decode is moved aside as `pending-info-edits.json.corrupt-<ms>-<rand>` beside it in `Local/`.
    public static func all(in file: URL) -> [PendingConversationEdit] {
        lock.withLock {
            let list: [PendingConversationEdit]
            do { list = try read(file) } catch {
                Logger.database.errorFile("[KWWK] cannot read pending conversation edits: \(error.logCode)")
                return unstored[file.path] ?? []
            }
            if unstored[file.path] != nil, (try? write(list, to: file)) != nil {
                SyncLog.info("changes to conversations not downloaded are stored now")
            }
            return list
        }
    }

    /// The pending edit matching `conversationId` or `packagePath`, if any.
    public static func matching(conversationId: String?, packagePath: String?, in file: URL) -> PendingConversationEdit? {
        matching(conversationId: conversationId, packagePath: packagePath, among: all(in: file))
    }

    /// All edits in `edits` for `conversationId` or `packagePath` as one. There can be two: one knows only the id, the other
    /// only the path.
    public static func matching(conversationId: String?, packagePath: String?, among edits: [PendingConversationEdit]) -> PendingConversationEdit? {
        let found = edits.filter { $0.matches(conversationId: conversationId, packagePath: packagePath) }.sorted { $0.updatedAtMs < $1.updatedAtMs }
        guard let oldest = found.first else { return nil }
        return found.dropFirst().reduce(oldest) { $0.merging($1) }
    }

    /// Records `edit` in `file`, merging with any existing pending edit for the same conversation or package path. When it
    /// throws, the edit is kept in memory and stored later.
    public static func record(_ edit: PendingConversationEdit, in file: URL) throws {
        guard !edit.isEmpty else { return }
        try lock.withLock {
            do { try write(adding(edit, to: read(file)), to: file) } catch {
                unstored[file.path] = adding(edit, to: unstored[file.path] ?? [])
                throw error
            }
        }
    }

    private static func adding(_ edit: PendingConversationEdit, to list: [PendingConversationEdit]) -> [PendingConversationEdit] {
        guard let index = list.firstIndex(where: { $0.matches(conversationId: edit.conversationId, packagePath: edit.packagePath) }) else { return list + [edit] }
        var list = list
        list[index] = list[index].merging(edit)
        return list
    }

    /// Gives what was changed at `old`, without an id, to the package at `path`, as one with what waits for that already: a
    /// later change is added to the first it finds.
    static func move(from old: String, to path: String, in file: URL) throws {
        try lock.withLock {
            let list = try read(file)
            var moved = list.filter { $0.conversationId == nil && ($0.packagePath == old || $0.packagePath == path) }
            guard moved.contains(where: { $0.packagePath == old }) else { return }
            let kept = list.filter { !moved.contains($0) }
            for index in moved.indices { moved[index].packagePath = path }
            guard let edit = matching(conversationId: nil, packagePath: path, among: moved) else { return }
            do { try write(kept + [edit], to: file) } catch {
                unstored[file.path] = adding(edit, to: unstored[file.path] ?? [])
                throw error
            }
        }
    }

    /// Everything is erased: what `file` could not take must not be written to it afterwards.
    public static func forgetUnstored(in file: URL) {
        lock.withLock { unstored[file.path] = nil }
    }

    /// For "Erase All Data": only the edits of `conversations` stay, each until its conversation is erased.
    public static func removeAll(exceptOf conversations: [EraseRecord.Conversation], in file: URL) throws {
        try lock.withLock {
            let kept = try read(file).filter { edit in
                conversations.contains { edit.matches(conversationId: $0.id, packagePath: $0.package) }
            }
            try write(kept, to: file)
        }
    }

    /// Removes any pending edit for `conversationId` or `packagePath`: only for a conversation deleted here, once its marker
    /// is written (`ConversationDeletion.delete`). Anywhere else, `discardIfDeleted` looks at the marker first.
    public static func remove(conversationId: String?, packagePath: String?, in file: URL) throws {
        try lock.withLock {
            let list = try read(file)
            let kept = list.filter { !$0.matches(conversationId: conversationId, packagePath: packagePath) }
            guard kept.count != list.count else { return }
            try write(kept, to: file)
        }
    }

    /// Removes the pending edit of a conversation that has a downloaded, readable marker (an empty one counts). A marker that
    /// is not downloaded or cannot be read, or none, keeps it: the edit may be the only copy of what the user changed.
    /// Returns whether the conversation is deleted.
    @discardableResult
    public static func discardIfDeleted(conversationId: String, packagePath: String?, root: URL) -> Bool {
        let id = conversationId.lowercased()
        guard ConversationDeletion.isValidMarkerConversationId(id),
              case .deletedAt = ConversationDeletion.readMarker(at: ConversationDeletion.markerURL(root: root, conversationId: id))
        else { return false }
        do { try remove(conversationId: id, packagePath: packagePath, in: fileURL(root: root)) } catch {
            Logger.database.errorFile("[KWWK] cannot discard the pending edit of deleted conversation \(id): \(error.logCode)")
        }
        return true
    }

    /// Removes `written` only if no newer edit superseded it while the file write was in flight. Passing a known
    /// `conversationId` ensures a path-only edit never removes a different known conversation's edit at the same path.
    public static func removeWritten(_ written: PendingConversationEdit, conversationId: String? = nil, in file: URL) throws {
        let matchId = conversationId ?? written.conversationId
        try lock.withLock {
            let list = try read(file)
            let kept = list.filter { item in
                guard item.matches(conversationId: matchId, packagePath: written.packagePath) else { return true }
                return item.updatedAtMs > written.updatedAtMs
            }
            guard kept.count != list.count else { return }
            try write(kept, to: file)
        }
    }

    /// Decision before flushing a pending offline metadata edit into a downloaded package (Ato 5768 M3).
    public enum FlushDecision: Equatable, Sendable {
        /// Safe to append pending edits into the downloaded package.
        case flush
        /// A downloaded deletion marker exists and the package has no newer non-erased records: discard the local
        /// pending edit so flushing it never resurrects the deleted conversation under the post-delete reply rule.
        case discardDeleted
        /// A deletion marker exists in iCloud and is not downloaded yet: wait before deciding.
        case deferUndownloadedMarker
        /// A deletion marker is here and cannot be read now: wait, it may read the next time.
        case deferUnreadableMarker
        /// The conversation is being deleted here and its marker is not written yet: a record written now would be newer
        /// than the delete, and bring the conversation back.
        case deferPendingDeletion
        /// The conversation's id is not known, so no marker can be looked up for it.
        case deferUnknownId
    }

    /// Evaluates whether a pending offline edit for `conversationId` should be flushed into `contents`, discarded
    /// because a downloaded deletion marker exists, or deferred because its deletion marker is not downloaded yet.
    public static func flushDecision(
        for conversationId: String,
        contents: ConversationFileContents,
        root: URL,
    ) -> FlushDecision {
        let id = conversationId.lowercased()
        guard ConversationDeletion.isValidMarkerConversationId(id) else { return .deferUnknownId }
        let markerURL = ConversationDeletion.markerURL(root: root, conversationId: id)
        switch ConversationDeletion.readMarker(at: markerURL) {
        case .none:
            let isBeingDeleted = FDConvStore.pendingDeletions(in: FDConvStore.pendingDeletionsURL(root: root))
                .contains { $0.marked && !$0.isPlaceholder && $0.conversationId.lowercased() == id }
            return isBeingDeleted ? .deferPendingDeletion : .flush
        case .notDownloaded:
            return .deferUndownloadedMarker
        case .unreadable:
            return .deferUnreadableMarker
        case let .deletedAt(deletedAt):
            return ConversationDeletion.hasRecords(after: deletedAt, in: contents) ? .flush : .discardDeleted
        }
    }

    /// Writes any pending edit for a now-downloaded package to disk on the conversation's queue, and removes the local
    /// record only after the coordinated write and fsync succeed. Returns `true` when an edit was flushed.
    @discardableResult
    public static func flushIfDownloaded(
        conversationId: String,
        packagePath: String,
        root: URL,
        storage: (any LegacyDatabaseReading)? = nil,
        localModels: [String: String] = [:],
    ) throws -> Bool {
        let id = conversationId.lowercased()
        guard ConversationDeletion.isValidMarkerConversationId(id) else { return false }
        let file = fileURL(root: root)
        guard matching(conversationId: id, packagePath: packagePath, in: file) != nil else { return false }
        return try DataAreaQueue.conversation(id).run("flush pending info edits for conversation \(id)") {
            guard let pending = matching(conversationId: id, packagePath: packagePath, in: file) else { return false }
            let creation = Date(timeIntervalSince1970: TimeInterval(pending.creationMs) / 1000)
            let package = FDConvStore.locatePackage(conversationId: id, creation: creation, indexedPath: packagePath, root: root)
            let status = FDConvStore.packageStatus(of: package)
            guard status == .downloaded else {
                if status == .notDownloaded { try? DataAreaRegistry.area(containing: package)?.startDownloading(package) }
                return false
            }
            let store = try FDConvStore.openOnQueue(
                id: id,
                conversationId: conversationId,
                creation: creation,
                root: root,
                packageOverride: package,
                storage: storage,
                localModels: localModels,
                createIfMissing: false,
                applyPendingEdits: false,
                now: { Date() },
            )
            switch flushDecision(for: store.conversationId, contents: store.contents, root: root) {
            case .flush:
                try applyPending(pending, to: store, file: file)
                return true
            case .discardDeleted:
                try removeWritten(pending, conversationId: store.conversationId, in: file)
                Logger.database.infoFile("[KWWK] discarded pending local edits for deleted conversation \(store.conversationId)")
                return false
            case .deferUndownloadedMarker, .deferUnreadableMarker, .deferPendingDeletion, .deferUnknownId:
                return false
            }
        }
    }

    /// Applies `pending` to an already-open `store` on its conversation queue and removes the local record only after
    /// the file write and fsync succeed.
    static func applyPending(_ pending: PendingConversationEdit, to store: FDConvStore, file: URL) throws {
        guard !pending.isEmpty else {
            try removeWritten(pending, conversationId: store.conversationId, in: file)
            return
        }
        let edit = pending.withoutFields(changedLaterIn: store.contents.lines)
        if !edit.isEmpty { try store.describe(edit.timedChanges, iconPicture: edit.iconPicture) }
        try store.synchronize()
        try removeWritten(pending, conversationId: store.conversationId, in: file)
        Logger.database.infoFile("[KWWK] flushed pending local edits into downloaded conversation \(store.conversationId)")
    }

    /// What is in `file`, with what it could not take.
    private static func read(_ file: URL) throws -> [PendingConversationEdit] {
        try (unstored[file.path] ?? []).reduce(readStored(file)) { adding($1, to: $0) }
    }

    private static func readStored(_ file: URL) throws -> [PendingConversationEdit] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file)
        do { return try JSONDecoder().decode([PendingConversationEdit].self, from: data) } catch {
            let aside = LocalStateFiles.asideURL(for: file)
            try manager.moveItem(at: file, to: aside)
            Logger.database.errorFile("[KWWK] pending conversation edits cannot be decoded (\(error.logCode)), moved aside as \(aside.lastPathComponent)")
            return []
        }
    }

    private static func write(_ list: [PendingConversationEdit], to file: URL) throws {
        let manager = FileManager.default
        if list.isEmpty {
            if manager.fileExists(atPath: file.path) { try manager.removeItem(at: file) }
        } else {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try LocalStateFiles.encoded(list).write(to: file, options: .atomic)
        }
        // `list` came from `read`, which has them.
        unstored[file.path] = nil
    }
}
