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
    public var updatedAtMs: Int64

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
        ConversationInfo(title: title, icon: icon, isFavorite: isFavorite, autoRename: autoRename)
    }

    public var isEmpty: Bool { info.isEmpty }

    public func matches(conversationId id: String?, packagePath path: String?) -> Bool {
        if let id = id?.lowercased(), !id.isEmpty, let mine = conversationId, mine == id { return true }
        if let path, !path.isEmpty, let mine = packagePath, mine == path { return true }
        return false
    }

    /// Merges a later edit over this one, keeping earlier fields that the later edit leaves unset.
    public func merging(_ newer: PendingConversationEdit) -> PendingConversationEdit {
        var merged = self
        if let id = newer.conversationId, !id.isEmpty { merged.conversationId = id }
        if let path = newer.packagePath, !path.isEmpty { merged.packagePath = path }
        if let title = newer.title { merged.title = title }
        if let iconKind = newer.iconKind {
            merged.iconKind = iconKind
            merged.iconValue = newer.iconValue
            merged.iconPicture = newer.iconPicture
        }
        if let isFavorite = newer.isFavorite { merged.isFavorite = isFavorite }
        if let autoRename = newer.autoRename { merged.autoRename = autoRename }
        merged.updatedAtMs = max(updatedAtMs + 1, newer.updatedAtMs)
        return merged
    }
}

/// Manages `Local/pending-info-edits.json` (never inside the data area) for edits made to not-downloaded conversations
/// (Ato 5738 item 1).
public enum PendingConversationEdits {
    public static let fileName = "pending-info-edits.json"
    private static let lock = NSLock()

    /// `<local state>/pending-info-edits.json` (`FDConvStore.localStateFolder(forRoot:)`).
    public static func fileURL(root: URL) -> URL {
        FDConvStore.localStateFolder(forRoot: root).appendingPathComponent(fileName, isDirectory: false)
    }

    /// Every pending edit in `file`; empty when there is none or the file cannot be read. A file that fails to decode is
    /// moved aside as `pending-info-edits.json.corrupt-<ms>-<rand>` beside it in `Local/`.
    public static func all(in file: URL) -> [PendingConversationEdit] {
        lock.withLock {
            do { return try read(file) } catch {
                Logger.database.errorFile("[KWWK] cannot read pending conversation edits: \(error)")
                return []
            }
        }
    }

    /// The pending edit matching `conversationId` or `packagePath`, if any.
    public static func matching(conversationId: String?, packagePath: String?, in file: URL) -> PendingConversationEdit? {
        all(in: file).first { $0.matches(conversationId: conversationId, packagePath: packagePath) }
    }

    /// Records `edit` in `file`, merging with any existing pending edit for the same conversation or package path.
    public static func record(_ edit: PendingConversationEdit, in file: URL) throws {
        guard !edit.isEmpty else { return }
        try lock.withLock {
            var list = try read(file)
            if let index = list.firstIndex(where: { $0.matches(conversationId: edit.conversationId, packagePath: edit.packagePath) }) {
                list[index] = list[index].merging(edit)
            } else {
                list.append(edit)
            }
            try write(list, to: file)
        }
    }

    /// Removes any pending edit for `conversationId` or `packagePath` (used when deleting a conversation).
    public static func remove(conversationId: String?, packagePath: String?, in file: URL) throws {
        try lock.withLock {
            let list = try read(file)
            let kept = list.filter { !$0.matches(conversationId: conversationId, packagePath: packagePath) }
            guard kept.count != list.count else { return }
            try write(kept, to: file)
        }
    }

    /// Removes `written` only if no newer edit superseded it while the file write was in flight.
    public static func removeWritten(_ written: PendingConversationEdit, in file: URL) throws {
        try lock.withLock {
            let list = try read(file)
            let kept = list.filter { item in
                guard item.matches(conversationId: written.conversationId, packagePath: written.packagePath) else { return true }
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
    }

    /// Evaluates whether a pending offline edit for `conversationId` should be flushed into `contents`, discarded
    /// because a downloaded deletion marker exists, or deferred because its deletion marker is not downloaded yet.
    public static func flushDecision(
        for conversationId: String,
        contents: ConversationFileContents,
        root: URL,
    ) -> FlushDecision {
        let id = conversationId.lowercased()
        guard ConversationDeletion.isValidMarkerConversationId(id) else { return .discardDeleted }
        let markerURL = ConversationDeletion.markerURL(root: root, conversationId: id)
        switch ConversationDeletion.marker(at: markerURL) {
        case nil:
            return .flush
        case .notDownloaded:
            return .deferUndownloadedMarker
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
        let package = root.appendingPathComponent(packagePath, isDirectory: true)
        return try DataAreaQueue.conversation(id).run("flush pending info edits for conversation \(id)") {
            guard let pending = matching(conversationId: id, packagePath: packagePath, in: file) else { return false }
            let status = FDConvStore.packageStatus(of: package)
            guard status == .downloaded else {
                if status == .notDownloaded { try? DataAreaRegistry.area(containing: package)?.startDownloading(package) }
                return false
            }
            let creation = Date(timeIntervalSince1970: TimeInterval(pending.creationMs) / 1000)
            let store = try FDConvStore.openOnQueue(
                id: id,
                conversationId: conversationId,
                creation: creation,
                root: root,
                packageOverride: package,
                storage: storage,
                localModels: localModels,
                applyPendingEdits: false,
                now: { Date() },
            )
            switch flushDecision(for: store.conversationId, contents: store.contents, root: root) {
            case .flush:
                try applyPending(pending, to: store, file: file)
                return true
            case .discardDeleted:
                try removeWritten(pending, in: file)
                Logger.database.infoFile("[KWWK] discarded pending local edits for deleted conversation \(store.conversationId)")
                return false
            case .deferUndownloadedMarker:
                return false
            }
        }
    }

    /// Applies `pending` to an already-open `store` on its conversation queue and removes the local record only after
    /// the file write and fsync succeed.
    static func applyPending(_ pending: PendingConversationEdit, to store: FDConvStore, file: URL) throws {
        guard !pending.isEmpty else {
            try removeWritten(pending, in: file)
            return
        }
        try store.describe(pending.info, iconPicture: pending.iconPicture)
        try store.synchronize()
        try removeWritten(pending, in: file)
        Logger.database.infoFile("[KWWK] flushed pending local edits into downloaded conversation \(store.conversationId)")
    }

    private static func read(_ file: URL) throws -> [PendingConversationEdit] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: file.path) else { return [] }
        let data = try Data(contentsOf: file)
        do { return try JSONDecoder().decode([PendingConversationEdit].self, from: data) } catch {
            let aside = LocalStateFiles.asideURL(for: file)
            try manager.moveItem(at: file, to: aside)
            Logger.database.errorFile("[KWWK] pending conversation edits cannot be decoded (\(error)), moved aside as \(aside.lastPathComponent)")
            return []
        }
    }

    private static func write(_ list: [PendingConversationEdit], to file: URL) throws {
        let manager = FileManager.default
        guard !list.isEmpty else {
            if manager.fileExists(atPath: file.path) { try manager.removeItem(at: file) }
            return
        }
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LocalStateFiles.encoded(list).write(to: file, options: .atomic)
    }
}
