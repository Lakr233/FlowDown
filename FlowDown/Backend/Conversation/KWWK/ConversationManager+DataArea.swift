import Foundation
import OrderedCollections
import os
import Storage
import UIKit

/// An emoji icon (step 3): the conversation list shows a conversation's icon as a picture (`Conversation.icon`), and the
/// file keeps an emoji as the character (`flowdown.meta` `iconEmoji`), not a picture. The places that set an
/// emoji icon draw it here, which notes the emoji the picture was drawn from, so the change is written as the emoji.
enum ConversationIcon {
    private struct Cache {
        var emojiByData: [Data: String] = [:]
        var dataByEmoji: [String: Data] = [:]
        var onDrawEmoji: (@Sendable (_ emoji: String, _ isMainThread: Bool) -> Void)?
    }

    private static let cache = OSAllocatedUnfairLock<Cache>(initialState: Cache())

    /// Optional test hook invoked whenever `textToImage` draws an uncached emoji icon (`emoji`, `isMainThread`).
    static var onDrawEmoji: (@Sendable (_ emoji: String, _ isMainThread: Bool) -> Void)? {
        get { cache.withLock { $0.onDrawEmoji } }
        set { cache.withLock { $0.onDrawEmoji = newValue } }
    }

    /// Clears the in-memory emoji PNG cache (tests).
    static func resetCache() {
        cache.withLock {
            $0.emojiByData.removeAll()
            $0.dataByEmoji.removeAll()
        }
    }

    /// Returns previously drawn PNG bytes for `emoji` without invoking UIKit (safe on any thread and under locks).
    static func cachedData(emoji: String) -> Data? {
        cache.withLock { $0.dataByEmoji[emoji] }
    }

    /// The picture of an emoji icon, as `Conversation.icon` holds it (drawn as before step 3). Cached by emoji so
    /// repeated refreshes do not redraw via UIKit.
    static func data(emoji: String) -> Data {
        if let existing = cachedData(emoji: emoji) { return existing }
        let hook = cache.withLock { $0.onDrawEmoji }
        hook?(emoji, Thread.isMainThread)
        let data = emoji.textToImage(size: 128)?.pngData() ?? .init()
        if !data.isEmpty {
            cache.withLock {
                $0.emojiByData[data] = emoji
                $0.dataByEmoji[emoji] = data
            }
        }
        return data
    }

    /// Pre-draws uncached emoji icons on the main thread outside any `ConversationFileList` lock.
    static func prewarmEmojis(_ emojis: Set<String>) {
        guard Thread.isMainThread, !emojis.isEmpty else { return }
        for emoji in emojis where cachedData(emoji: emoji) == nil {
            _ = data(emoji: emoji)
        }
    }

    /// The emoji `data` was drawn from (`data(emoji:)`), if it was.
    static func emoji(of data: Data) -> String? { cache.withLock { $0.emojiByData[data] } }

    /// What the file says for the icon the list holds as `data`: removed when empty, the emoji it was drawn from, or a
    /// picture of the package (named by its content) with its bytes.
    static func icon(of data: Data) -> (icon: ConversationInfo.Icon, picture: Data?) {
        if data.isEmpty { return (.removed, nil) }
        if let emoji = emoji(of: data) { return (.emoji(emoji), nil) }
        let name = ConversationAttachmentFile.fileName(for: data, type: ConversationAttachmentFile.detectType(data))
        return (.attachment(name), data)
    }

    /// Resolves icon bytes from cache/attachments only without ever invoking UIKit drawing (safe under locks and off
    /// the main thread).
    static func resolvedCachedData(for icon: ConversationInfo.Icon?, cachedAttachmentData: Data?) -> Data? {
        switch icon {
        case let .emoji(emoji)?: cachedData(emoji: emoji)
        case .attachment?: cachedAttachmentData
        case .removed?, nil: nil
        }
    }

    /// Resolves icon bytes for display from `ConversationInfo.Icon` and optional cached attachment bytes. Emoji drawing
    /// via UIKit runs only when `renderEmoji` is true AND on the main thread (Ato 5768 H4).
    static func resolvedData(
        for icon: ConversationInfo.Icon?,
        cachedAttachmentData: Data?,
        renderEmoji: Bool = true,
    ) -> Data? {
        switch icon {
        case let .emoji(emoji)?:
            if let cached = cachedData(emoji: emoji) { return cached }
            guard renderEmoji, Thread.isMainThread else { return nil }
            return data(emoji: emoji)
        case .attachment?:
            return cachedAttachmentData
        case .removed?, nil:
            return nil
        }
    }
}

/// The conversation list's index-backed view of the data area (step 3, commit 4; replaces commit 3's full-package
/// launch scan on the new path while keeping the overlay over pre-6.0 database rows until commit 7's migration).
///
/// - On warm launch, the first screen is populated directly from `Application Support/FlowDown/Index/<root id>/index.sqlite`
///   without reading any `.fdconv` package (Ato 5738 item 2).
/// - Background reconciliation (`ConversationIndexReconciler`) keeps rows, previews, and full-text search up to date
///   via `NSMetadataQuery` (iCloud) or local directory scanning.
/// - Not-downloaded packages are listed with their local creation date and downloading state until their package arrives.
/// - Pending local edits recorded in `Local/pending-info-edits.json` (Ato 5738 item 1) overlay the list across
///   relaunches until written to the downloaded package.
final class ConversationFileList: @unchecked Sendable {
    /// One indexed or locally created conversation in the list cache.
    struct Described: @unchecked Sendable {
        let id: String
        let creation: Date
        var info: ConversationInfo
        /// The icon as the list shows it (`Conversation.icon`): an emoji drawn, or the package's picture.
        var iconData: Data?
        /// Package relative path under `Conversations/`, when known.
        var packagePath: String?
        /// Whether the conversation's package is currently downloaded locally.
        var isDownloaded: Bool = true
        /// Latest activity timestamp from the index.
        var lastActivity: Date
        /// Latest visible non-system message preview from the index.
        var lastMessagePreview: String?
        /// Visible display row count from the index.
        var rowCount: Int = 0
        /// Whether the conversation has at least one visible user or assistant message row (nil when not yet indexed).
        var hasChatMessages: Bool?
        /// Total user/assistant display row count from the index.
        var chatMessageCount: Int = 0
        /// Visible (non-empty/non-failed) user/assistant row count from the index.
        var visibleChatMessageCount: Int = 0
        /// Latest timestamp among all user/assistant rows from the index.
        var latestChatMessage: Date?
        /// Latest timestamp among visible user/assistant rows from the index.
        var latestVisibleChatMessage: Date?
        /// True when this entry has been parsed and indexed into `index.sqlite` (false for optimistic local creations).
        var isIndexed: Bool = false
        /// The conversation as the list shows it when the database has no row for it (kept stable across refreshes).
        var conversation: Conversation?
        /// Why the row stands for a package the app does not open, if it does.
        var problem: ConversationPackageProblem? { ConversationIndex.packageProblem(ofRowId: id) }

        init(
            id: String,
            creation: Date,
            info: ConversationInfo,
            iconData: Data? = nil,
            packagePath: String? = nil,
            isDownloaded: Bool = true,
            lastActivity: Date? = nil,
            lastMessagePreview: String? = nil,
            rowCount: Int = 0,
            hasChatMessages: Bool? = nil,
            chatMessageCount: Int = 0,
            visibleChatMessageCount: Int = 0,
            latestChatMessage: Date? = nil,
            latestVisibleChatMessage: Date? = nil,
            isIndexed: Bool = false,
            conversation: Conversation? = nil,
        ) {
            self.id = id
            self.creation = creation
            self.info = info
            self.iconData = iconData
            self.packagePath = packagePath
            self.isDownloaded = isDownloaded
            self.lastActivity = lastActivity ?? creation
            self.lastMessagePreview = lastMessagePreview
            self.rowCount = rowCount
            self.hasChatMessages = hasChatMessages
            self.chatMessageCount = chatMessageCount
            self.visibleChatMessageCount = visibleChatMessageCount
            self.latestChatMessage = latestChatMessage
            self.latestVisibleChatMessage = latestVisibleChatMessage
            self.isIndexed = isIndexed
            self.conversation = conversation
        }

        init(indexEntry entry: ConversationIndexEntry, existingConversation: Conversation? = nil) {
            id = entry.id
            creation = entry.creationDate
            info = entry.info
            iconData = ConversationIcon.resolvedCachedData(for: entry.icon, cachedAttachmentData: entry.iconData)
            packagePath = entry.packagePath
            isDownloaded = entry.isDownloaded
            lastActivity = entry.lastActivityDate
            lastMessagePreview = entry.lastMessagePreview
            rowCount = entry.rowCount
            hasChatMessages = entry.hasChatMessages
            chatMessageCount = entry.chatMessageCount
            visibleChatMessageCount = entry.visibleChatMessageCount
            latestChatMessage = entry.latestChatMessageDate
            latestVisibleChatMessage = entry.latestVisibleChatMessageDate
            isIndexed = entry.isDownloaded && entry.jsonlSize >= 0
            conversation = existingConversation
        }
    }

    private enum LaunchState { case none, listing, listed }

    /// One conversation of the list, as `merging(rows:)` would give it now.
    struct Listed {
        var id: String
        /// Nil when it is not in the list.
        var conversation: Conversation?
    }

    private let lock = NSLock()
    /// By lowercased id.
    private var entries: [String: Described] = [:]
    /// Remote deletion markers synced from the reconciler / `index.sqlite`, replaced on reconciled updates so
    /// resurrected conversations reappear immediately (Ato 5768 H2).
    private var remoteDeletedIds: Set<String> = []
    /// Locally initiated deletions not yet reflected in the reconciler's remote marker set, keyed by lowercased id
    /// -> deletion timestamp in ms.
    private var localPendingDeletes: [String: Int64] = [:]
    /// Relative package paths of locally deleted placeholder conversations (`fdconv-pending:<path>`) kept hidden
    /// until the package downloads and its real-UUID marker is written (Ato 5768 H1).
    private var localPendingDeletedPaths: Set<String> = []
    /// Conversations created locally whose package no listing has had yet (`ConversationIndexReconciler.isAwaitingListing`).
    private var optimisticCreatedIds: Set<String> = []
    /// Those of them an index update already had: once a listing had them too, an update without them means deleted.
    private var indexedCreatedIds: Set<String> = []
    /// Conversations with an in-flight local metadata write (create/edit) that has not yet been re-indexed from disk,
    /// keyed by lowercased id -> monotonic write generation, so stale background scans never clobber newer local edits.
    private var localInfoGeneration: [String: Int] = [:]
    private var nextLocalInfoGeneration = 0
    /// Cached snapshot of `Local/pending-info-edits.json` overlaid onto not-downloaded conversations.
    private var pendingEdits: [PendingConversationEdit] = []
    /// Relative package paths under `Conversations/` whose `conversation.jsonl` could not be parsed.
    private var unreadablePackages: Set<String> = []
    /// Relative package paths of the conversations open now, with how many sessions have each.
    private var openPackages: [String: Int] = [:]
    private var inUse = false
    /// While data areas are switched there is no list to publish: the one published before stays (`scanAll`).
    private var holdsList = false
    private var launch = LaunchState.none
    private var waiting: [() -> Void] = []
    private var generation = 0
    private var reconciler: ConversationIndexReconciler?
    private var index: ConversationIndex?
    /// The launch started `reconciler`: what it changes is published.
    private var isReconcilerStarted = false
    private var startWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    private func isDeletedLocked(_ key: String) -> Bool {
        remoteDeletedIds.contains(key) || localPendingDeletes[key] != nil
    }

    private func isHiddenLocked(_ entry: ConversationIndexEntry) -> Bool {
        let key = entry.id.lowercased()
        if isDeletedLocked(key) { return true }
        if !entry.packagePath.isEmpty, localPendingDeletedPaths.contains(entry.packagePath) { return true }
        return false
    }

    private static func emojisIn(_ entries: [ConversationIndexEntry]?, _ edits: [PendingConversationEdit]) -> Set<String> {
        var emojis: Set<String> = []
        if let entries {
            for entry in entries {
                if case let .emoji(emoji)? = entry.icon { emojis.insert(emoji) }
            }
        }
        for edit in edits {
            if case let .emoji(emoji)? = edit.icon { emojis.insert(emoji) }
        }
        return emojis
    }

    private static let placeholderDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    /// Formats the creation date shown in the list for a not-downloaded conversation whose title is not known yet.
    static func placeholderDateTitle(for date: Date) -> String {
        placeholderDateFormatter.string(from: date)
    }

    /// The active reconciler for the current data area, if any.
    var activeReconciler: ConversationIndexReconciler? { lock.withLock { reconciler } }

    /// The active SQLite index for the current data area, if any.
    var activeIndex: ConversationIndex? { lock.withLock { index } }

    /// Whether a data area is currently attached to the conversation file list.
    var isDataAreaInUse: Bool { lock.withLock { inUse } }

    /// Count of unreadable `.fdconv` packages observed by the active reconciler.
    var unreadablePackageCount: Int { lock.withLock { unreadablePackages.count } }

    /// Count of not-downloaded conversations currently listed in the active data area.
    var downloadingCount: Int {
        lock.withLock {
            guard inUse else { return 0 }
            return entries.values.filter { !$0.isDownloaded }.count
        }
    }

    /// The short ids (`ConversationPackage.shortId`) of the packages only iCloud has: there may be nothing of them on the disk.
    /// Until one was downloaded, only its name says whose it is.
    var shortIdsNotDownloaded: Set<String> {
        lock.withLock {
            guard inUse else { return [] }
            return Set(entries.values.filter { !$0.isDownloaded }.map { described in
                guard ConversationIndex.packagePath(fromPlaceholderId: described.id) != nil, let path = described.packagePath else {
                    return ConversationPackage.shortId(described.id)
                }
                return String((path as NSString).deletingPathExtension.suffix(8))
            })
        }
    }

    /// The rows with what the index/files say over them (title, icon, favourite, auto-rename), the row-less indexed
    /// conversations added, and those with a deletion marker left out, newest first. Passes rows through unchanged when
    /// no data area is in use.
    func merging(rows: [Conversation]) -> [Conversation] {
        // A damaged old database can have a conversation in two rows, and the list has each once.
        let newest = Dictionary(rows.map { ($0.id.lowercased(), $0) }) { $0.modified > $1.modified ? $0 : $1 }
        let rows = newest.count == rows.count ? rows : rows.filter { newest[$0.id.lowercased()] === $0 }
        if Thread.isMainThread {
            let uncachedEmojis: Set<String> = lock.withLock {
                guard inUse else { return [] }
                var emojis: Set<String> = []
                for described in entries.values {
                    if case let .emoji(emoji)? = described.info.icon,
                       described.iconData == nil,
                       ConversationIcon.cachedData(emoji: emoji) == nil
                    {
                        emojis.insert(emoji)
                    }
                }
                for edit in pendingEdits {
                    if case let .emoji(emoji)? = edit.icon, ConversationIcon.cachedData(emoji: emoji) == nil {
                        emojis.insert(emoji)
                    }
                }
                return emojis
            }
            ConversationIcon.prewarmEmojis(uncachedEmojis)
        }
        return lock.withLock {
            guard inUse else { return rows }
            var result: [Conversation] = []
            var seen: Set<String> = []
            for row in rows {
                let key = row.id.lowercased()
                seen.insert(key)
                guard !isDeletedLocked(key) else { continue }
                if let described = entries[key] {
                    let effective = Self.applyingPendingEdit(pendingEdits, to: described, renderEmojiIcon: false)
                    Self.apply(effective, to: row, preserveExistingTitleWhenUnset: true)
                } else if let pending = Self.matchingPendingEdit(pendingEdits, id: key, packagePath: nil) {
                    Self.applyPendingEditFields(pending, to: row)
                }
                result.append(row)
            }
            for key in entries.keys.sorted() where !seen.contains(key) && !isDeletedLocked(key) {
                guard var described = entries[key] else { continue }
                if described.iconData == nil, case let .emoji(emoji)? = described.info.icon {
                    described.iconData = ConversationIcon.cachedData(emoji: emoji)
                    entries[key] = described
                }
                let effective = Self.applyingPendingEdit(pendingEdits, to: described, renderEmojiIcon: false)
                if described.conversation == nil {
                    let conversation = Conversation.inMemory(id: described.id, creation: described.creation)
                    described.conversation = conversation
                    entries[key] = described
                }
                guard let conversation = described.conversation else { continue }
                Self.apply(effective, to: conversation, preserveExistingTitleWhenUnset: false)
                result.append(conversation)
            }
            // Compare creation timestamps at millisecond precision (matching `.fdconv` and `index.sqlite`) with a
            // case-insensitive ID tie-breaker so moving rows from read-only `Objects.db` to `.fdconv` never flips
            // same-millisecond neighbors.
            return result.sorted(by: Self.isListedBefore)
        }
    }

    /// The rows of `keys` (display or lowercased ids) as `merging(rows:)` would give them with no database rows. Main thread.
    func listed(_ keys: Set<String>) -> [Listed] {
        let emojis: Set<String> = lock.withLock {
            Set(keys.compactMap { rawKey in
                let key = rawKey.lowercased()
                guard let described = entries[key], described.iconData == nil, case let .emoji(emoji)? = described.info.icon else { return nil }
                return emoji
            }).union(Self.emojisIn(nil, pendingEdits))
        }
        ConversationIcon.prewarmEmojis(emojis)
        return lock.withLock {
            keys.sorted().map { rawKey in
                let key = rawKey.lowercased()
                guard inUse, !isDeletedLocked(key), var described = entries[key] else { return Listed(id: rawKey, conversation: nil) }
                if described.iconData == nil, case let .emoji(emoji)? = described.info.icon {
                    described.iconData = ConversationIcon.cachedData(emoji: emoji)
                }
                let conversation = described.conversation ?? Conversation.inMemory(id: described.id, creation: described.creation)
                described.conversation = conversation
                entries[key] = described
                Self.apply(Self.applyingPendingEdit(pendingEdits, to: described, renderEmojiIcon: false), to: conversation, preserveExistingTitleWhenUnset: false)
                return Listed(id: described.id, conversation: conversation)
            }
        }
    }

    /// Where the list has a conversation: newest first by creation time in milliseconds, then by id.
    static func isListedBefore(_ lhs: Conversation, _ rhs: Conversation) -> Bool {
        let lhsMs = ConversationTimestamp.milliseconds(of: lhs.creation)
        let rhsMs = ConversationTimestamp.milliseconds(of: rhs.creation)
        if lhsMs != rhsMs { return lhsMs > rhsMs }
        return lhs.id.lowercased() < rhs.id.lowercased()
    }

    private static func matchingPendingEdit(_ pendingEdits: [PendingConversationEdit], id: String, packagePath: String?) -> PendingConversationEdit? {
        guard !pendingEdits.isEmpty else { return nil }
        return PendingConversationEdits.matching(conversationId: id, packagePath: packagePath, among: pendingEdits)
    }

    private static func applyingPendingEdit(
        _ pendingEdits: [PendingConversationEdit],
        to described: Described,
        renderEmojiIcon: Bool,
    ) -> Described {
        let pending = matchingPendingEdit(pendingEdits, id: described.id.lowercased(), packagePath: described.packagePath)
        return applyingPendingEdit(pending, to: described, renderEmojiIcon: renderEmojiIcon)
    }

    private static func applyingPendingEdit(
        _ pending: PendingConversationEdit?,
        to described: Described,
        renderEmojiIcon: Bool,
    ) -> Described {
        var copy = described
        if let pending {
            copy.info = copy.info.applying(pending.info)
            if let icon = pending.icon {
                copy.iconData = renderEmojiIcon
                    ? ConversationIcon.resolvedData(for: icon, cachedAttachmentData: pending.iconPicture, renderEmoji: true)
                    : ConversationIcon.resolvedCachedData(for: icon, cachedAttachmentData: pending.iconPicture)
            }
        } else if renderEmojiIcon, copy.iconData == nil, let icon = copy.info.icon {
            copy.iconData = ConversationIcon.resolvedData(for: icon, cachedAttachmentData: nil, renderEmoji: true)
        }
        return copy
    }

    private static func apply(_ described: Described, to conversation: Conversation, preserveExistingTitleWhenUnset: Bool) {
        if let title = described.info.title {
            conversation.update(\.title, to: title)
        } else if !preserveExistingTitleWhenUnset {
            let fallback = described.isDownloaded ? String(localized: "Conversation") : placeholderDateTitle(for: described.creation)
            conversation.update(\.title, to: fallback)
        }
        if described.info.icon != nil {
            conversation.update(\.icon, to: described.iconData ?? .init())
        } else if !preserveExistingTitleWhenUnset {
            conversation.update(\.icon, to: .init())
        }
        if let isFavorite = described.info.isFavorite {
            conversation.update(\.isFavorite, to: isFavorite)
        } else if !preserveExistingTitleWhenUnset {
            conversation.update(\.isFavorite, to: false)
        }
        if let autoRename = described.info.autoRename {
            conversation.update(\.shouldAutoRename, to: autoRename)
        } else if !preserveExistingTitleWhenUnset {
            conversation.update(\.shouldAutoRename, to: true)
        }
        if let modelId = described.info.modelId { conversation.update(\.modelId, to: modelId) }
    }

    private static func applyPendingEditFields(_ pending: PendingConversationEdit, to conversation: Conversation) {
        if let title = pending.title { conversation.update(\.title, to: title) }
        if let icon = pending.icon {
            conversation.update(\.icon, to: ConversationIcon.resolvedCachedData(for: icon, cachedAttachmentData: pending.iconPicture) ?? .init())
        }
        if let isFavorite = pending.isFavorite { conversation.update(\.isFavorite, to: isFavorite) }
        if let autoRename = pending.autoRename { conversation.update(\.shouldAutoRename, to: autoRename) }
        if let modelId = pending.modelId { conversation.update(\.modelId, to: modelId) }
    }

    /// A conversation made locally, with no DB row, and what its file will say.
    func made(_ conversation: Conversation, info: ConversationInfo, packagePath: String? = nil, hasChatMessages: Bool? = nil) {
        lock.withLock {
            let key = conversation.id.lowercased()
            let relPath = packagePath ?? ConversationPackage.relativePath(
                conversationId: key,
                creationMilliseconds: ConversationTimestamp.milliseconds(of: conversation.creation),
            )
            remoteDeletedIds.remove(key)
            localPendingDeletes.removeValue(forKey: key)
            localPendingDeletedPaths.remove(relPath)
            optimisticCreatedIds.insert(key)
            indexedCreatedIds.remove(key)
            reconciler?.noteCreatedHere(id: key, packagePath: relPath)
            entries[key] = Described(
                id: conversation.id,
                creation: conversation.creation,
                info: info,
                iconData: conversation.icon.isEmpty ? nil : conversation.icon,
                packagePath: relPath,
                isDownloaded: true,
                lastActivity: conversation.creation,
                lastMessagePreview: nil,
                rowCount: 0,
                hasChatMessages: hasChatMessages,
                conversation: conversation,
            )
            inUse = true
        }
    }

    /// Refreshes the in-memory pending offline edits overlay (used when an async open/describe hands off to
    /// `PendingConversationEdits`).
    func refreshPendingEdits(_ edits: [PendingConversationEdit]) {
        ConversationIcon.prewarmEmojis(Self.emojisIn(nil, edits))
        lock.withLock {
            pendingEdits = edits
        }
    }

    /// Updates the in-memory `hasChatMessages` flag for `id` immediately when an open session adds or deletes chat
    /// messages, so context menus and empty-chat reuse stay accurate before the debounced index reconciler runs.
    func updateHasChatMessages(_ id: String, hasChatMessages: Bool) {
        lock.withLock {
            let key = id.lowercased()
            guard var described = entries[key], described.hasChatMessages != hasChatMessages else { return }
            described.hasChatMessages = hasChatMessages
            entries[key] = described
        }
    }

    /// `change` written to the file (or queued in `Local/pending-info-edits.json` when not downloaded) of `edited`.
    func changed(_ edited: Conversation, by change: ConversationInfo, pendingEdit: PendingConversationEdit? = nil) {
        lock.withLock {
            let key = edited.id.lowercased()
            var described = entries[key] ?? Described(id: edited.id, creation: edited.creation, info: ConversationInfo())
            described.info = described.info.applying(change)
            if change.icon != nil { described.iconData = edited.icon.isEmpty ? nil : edited.icon }
            if described.conversation != nil { described.conversation = edited }
            entries[key] = described
            if let pendingEdit {
                if let idx = pendingEdits.firstIndex(where: { $0.matches(conversationId: pendingEdit.conversationId, packagePath: pendingEdit.packagePath) }) {
                    pendingEdits[idx] = pendingEdits[idx].merging(pendingEdit)
                } else {
                    pendingEdits.append(pendingEdit)
                }
            }
            inUse = true
        }
    }

    /// Records that a local create/edit write is in flight for `id` and returns its monotonic generation token.
    @discardableResult
    func markLocalInfoPending(_ id: String) -> Int {
        lock.withLock {
            nextLocalInfoGeneration += 1
            let token = nextLocalInfoGeneration
            localInfoGeneration[id.lowercased()] = token
            return token
        }
    }

    /// Returns the current pending local-info write generation for `id`, if any.
    func currentLocalInfoGeneration(_ id: String) -> Int? {
        lock.withLock { localInfoGeneration[id.lowercased()] }
    }

    /// Whether any local conversation create/edit metadata write is currently in flight.
    var hasPendingLocalInfoWrites: Bool {
        lock.withLock { !localInfoGeneration.isEmpty }
    }

    /// Clears the pending local-info write marker for `id` once its disk write has been re-indexed (or reverted).
    func clearLocalInfoPending(_ id: String, ifAtMost limit: Int? = nil) {
        lock.withLock {
            let key = id.lowercased()
            guard let current = localInfoGeneration[key] else { return }
            if let limit, current > limit { return }
            localInfoGeneration.removeValue(forKey: key)
        }
    }

    /// What the file of an open conversation says now (another device changed it in `FDConvSession.reload`, or a failed
    /// write reloaded from disk with `replace: true`). Returns whether the list changes.
    func described(_ id: String, info: ConversationInfo, replace: Bool = false) -> Bool {
        let emojiData: Data? = if case let .emoji(emoji)? = info.icon {
            Thread.isMainThread ? ConversationIcon.data(emoji: emoji) : ConversationIcon.cachedData(emoji: emoji)
        } else {
            nil
        }
        return lock.withLock {
            let key = id.lowercased()
            if replace { localInfoGeneration.removeValue(forKey: key) }
            guard inUse, var described = entries[key] else { return false }
            guard replace || described.info != info else { return false }
            if info.icon != described.info.icon || replace {
                switch info.icon {
                case .emoji?: described.iconData = emojiData
                case .removed?, nil: described.iconData = nil
                case .attachment?: break
                }
            }
            described.info = info
            entries[key] = described
            return true
        }
    }

    /// What the list knows of a conversation from the in-memory index cache: deleted (a marker or pending local
    /// delete), there (indexed or created), or unknown (fall back to the legacy database overlay; always unknown when
    /// no data area is in use). Never synchronously queries SQLite (Ato 5768 H4).
    enum Known { case deleted, described, unknown }

    func known(_ id: String) -> Known {
        lock.withLock {
            let key = id.lowercased()
            guard inUse else { return .unknown }
            if isDeletedLocked(key) { return .deleted }
            if entries[key] != nil { return .described }
            return .unknown
        }
    }

    /// Thread-safe in-memory lookup of a data-area conversation by id (case-insensitive; used by `ScriptConversationAPI`,
    /// Shortcuts, and `ConversationManager.conversation(identifier:)`). Never synchronously queries SQLite and never
    /// triggers UIKit emoji drawing under `lock` or off the main thread (Ato 5768 H4).
    func conversation(for id: String, renderEmojiIcon: Bool = true) -> Conversation? {
        let snapshot: (described: Described, pending: PendingConversationEdit?)? = lock.withLock {
            let key = id.lowercased()
            guard inUse, !isDeletedLocked(key), let cached = entries[key] else { return nil }
            let pending = Self.matchingPendingEdit(pendingEdits, id: key, packagePath: cached.packagePath)
            return (cached, pending)
        }
        guard let snapshot else { return nil }
        let allowEmojiDraw = renderEmojiIcon && Thread.isMainThread
        let effective = Self.applyingPendingEdit(snapshot.pending, to: snapshot.described, renderEmojiIcon: allowEmojiDraw)
        let result = Conversation.inMemory(id: snapshot.described.id, creation: snapshot.described.creation)
        Self.apply(effective, to: result, preserveExistingTitleWhenUnset: false)
        return result
    }

    /// Whether the conversation's package is currently not downloaded from iCloud.
    func isDownloading(_ id: String) -> Bool {
        lock.withLock {
            guard inUse, let described = entries[id.lowercased()] else { return false }
            return !described.isDownloaded
        }
    }

    /// Whether the conversation's package is one the reconciler could not read (shown with a red dot in the list).
    func isUnreadable(_ id: String) -> Bool {
        lock.withLock {
            guard inUse, let described = entries[id.lowercased()] else { return false }
            if described.problem == .unreadable { return true }
            guard !unreadablePackages.isEmpty, let path = described.packagePath, !path.isEmpty else { return false }
            return unreadablePackages.contains(path)
        }
    }

    /// Whether the conversation has a real title (from its file, index, or a local pending edit) rather than a
    /// date-only placeholder while downloading.
    func hasKnownTitle(_ id: String) -> Bool {
        lock.withLock {
            let key = id.lowercased()
            guard inUse, let described = entries[key] else { return true }
            let effective = Self.applyingPendingEdit(pendingEdits, to: described, renderEmojiIcon: false)
            return effective.info.title != nil || described.isDownloaded
        }
    }

    /// Whether the conversation was made in this process and its file was not found yet.
    func isMadeHere(_ id: String) -> Bool {
        lock.withLock { inUse && optimisticCreatedIds.contains(id.lowercased()) }
    }

    /// Whether the conversation was made during a switch and has no file until that is over. One made before was in an index update,
    /// also when no listing has had its file yet.
    func isMadeDuringSwitch(_ id: String) -> Bool {
        lock.withLock {
            let key = id.lowercased()
            return inUse && optimisticCreatedIds.contains(key) && !indexedCreatedIds.contains(key)
        }
    }

    /// Cached index entry metadata for `id`, if present (zero disk I/O).
    func entry(for id: String) -> Described? {
        lock.withLock {
            guard inUse else { return nil }
            let key = id.lowercased()
            guard !isDeletedLocked(key) else { return nil }
            return entries[key]
        }
    }

    /// Thread-safe snapshot of all active (non-deleted) described entries with pending offline edits applied, without the
    /// rows of packages that are not conversations (`ConversationPackageProblem`).
    /// Zero disk I/O and never touches `ConversationIndex.lock` or UIKit.
    func allDescribedEntries() -> [Described] {
        lock.withLock {
            guard inUse else { return [] }
            return entries.values.compactMap { described in
                guard !isDeletedLocked(described.id.lowercased()), described.problem == nil else { return nil }
                return Self.applyingPendingEdit(pendingEdits, to: described, renderEmojiIcon: false)
            }
        }
    }

    /// Every package the list has in `area`, also one that is damaged or a duplicate, by path, for the copy Files reads
    /// (`FilesCopyKeeper`). Nil while there is no list of that data area.
    func packages(of area: any DataArea) -> FilesCopyKeeper.List? {
        let (found, currentReconciler, currentIndex) = lock.withLock { () -> ([String: String]?, ConversationIndexReconciler?, ConversationIndex?) in
            guard inUse, !holdsList else { return (nil, nil, nil) }
            var found: [String: String] = [:]
            for described in entries.values {
                guard let path = described.packagePath, !path.isEmpty, !isDeletedLocked(described.id.lowercased()) else { continue }
                found[path] = described.id
            }
            return (found, reconciler, index)
        }
        guard let found, let currentReconciler, currentReconciler.area === area, let currentIndex else { return nil }
        return FilesCopyKeeper.List(packages: found, isWhole: !currentIndex.needsFullRebuild)
    }

    /// Lowercased IDs of active conversations that are downloaded and have been indexed in `index.sqlite`.
    func indexedConversationIds() -> Set<String> {
        lock.withLock {
            guard inUse else { return [] }
            var ids: Set<String> = []
            for (key, described) in entries where !isDeletedLocked(key) && described.isIndexed && described.problem == nil {
                ids.insert(key)
            }
            return ids
        }
    }

    /// Thread-safe fresh `Conversation` snapshots of all active data-area conversations (safe off-main; never mutates
    /// shared `Described.conversation` instances and never invokes UIKit off the main thread).
    func allConversationSnapshots(renderEmojiIcon: Bool = true) -> [Conversation] {
        let snapshots: [(described: Described, pending: PendingConversationEdit?)] = lock.withLock {
            guard inUse else { return [] }
            return entries.values.compactMap { described in
                let key = described.id.lowercased()
                guard !isDeletedLocked(key), described.problem == nil else { return nil }
                let pending = Self.matchingPendingEdit(pendingEdits, id: key, packagePath: described.packagePath)
                return (described, pending)
            }
        }
        let allowEmojiDraw = renderEmojiIcon && Thread.isMainThread
        return snapshots.map { snapshot in
            let effective = Self.applyingPendingEdit(snapshot.pending, to: snapshot.described, renderEmojiIcon: allowEmojiDraw)
            let conversation = Conversation.inMemory(id: snapshot.described.id, creation: snapshot.described.creation)
            Self.apply(effective, to: conversation, preserveExistingTitleWhenUnset: false)
            return conversation
        }
    }

    /// Known relative package path for `id` (from the index, or from a `fdconv-pending:` placeholder id that has no row).
    func packagePath(for id: String) -> String? {
        let listed = lock.withLock { inUse ? entries[id.lowercased()]?.packagePath : nil }
        return listed ?? ConversationIndex.packagePath(fromPlaceholderId: id)
    }

    /// The conversation a temporary id stood for, once its package has arrived; nil while it has not, and for other ids.
    func arrivedConversationId(for id: String) -> String? {
        let key = id.lowercased()
        guard let path = ConversationIndex.packagePath(fromPlaceholderId: key) else { return nil }
        return lock.withLock {
            guard inUse, entries[key] == nil else { return nil }
            var found = entries.filter { $0.value.packagePath == path }
            if found.isEmpty {
                // Up to 708 the id had the path without its capitals. With two such names it may be either.
                found = entries.filter { $0.value.packagePath?.lowercased() == path }
                guard found.count == 1 else { return nil }
            }
            return found.first { entry in
                entry.value.problem == nil && !entry.key.hasPrefix(ConversationIndex.placeholderIdPrefix) && !isDeletedLocked(entry.key)
            }?.value.id
        }
    }

    /// Last-message preview from the index for `id`. `found == false` means the conversation is not in the index (caller
    /// falls back to pre-6.0 database rows).
    func lastMessagePreview(for id: String) -> (found: Bool, preview: String?) {
        lock.withLock {
            let key = id.lowercased()
            guard inUse, let described = entries[key] else { return (false, nil) }
            if let preview = described.lastMessagePreview { return (true, preview) }
            if !described.isDownloaded { return (true, String(localized: "Downloading from iCloud")) }
            return (true, nil)
        }
    }

    /// A conversation deleted locally: hidden immediately until the reconciler reflects its marker (or, for a
    /// placeholder, until the package downloads and its real-UUID marker is written).
    func deleted(
        _ id: String,
        packagePath: String? = nil,
        deletedAt: Int64 = ConversationTimestamp.milliseconds(of: Date()),
    ) {
        lock.withLock {
            let key = id.lowercased()
            let path = packagePath ?? entries[key]?.packagePath ?? ConversationIndex.packagePath(fromPlaceholderId: key)
            localPendingDeletes[key] = deletedAt
            if key.hasPrefix(ConversationIndex.placeholderIdPrefix), let path, !path.isEmpty {
                localPendingDeletedPaths.insert(path)
            }
            optimisticCreatedIds.remove(key)
            reconciler?.forgetCreatedHere(id: key)
            localInfoGeneration.removeValue(forKey: key)
            entries[key] = nil
            pendingEdits.removeAll { $0.matches(conversationId: key, packagePath: path) }
            inUse = true
        }
    }

    /// "Erase All Data" is going to delete them: they are gone at once.
    func hide(_ deletedAt: [Conversation.ID: Int64]) {
        lock.withLock {
            for (key, time) in deletedAt {
                localPendingDeletes[key] = time
                optimisticCreatedIds.remove(key)
                reconciler?.forgetCreatedHere(id: key)
                localInfoGeneration.removeValue(forKey: key)
                entries[key] = nil
            }
        }
    }

    /// The next listing has them again: they were not erased.
    func stopHiding(_ keys: Set<Conversation.ID>) {
        lock.withLock {
            for key in keys {
                localPendingDeletes[key] = nil
                if let path = ConversationIndex.packagePath(fromPlaceholderId: key) { localPendingDeletedPaths.remove(path) }
            }
        }
    }

    /// Rolls back an optimistically created entry (such as a failed duplicate) without recording a deletion marker.
    func removeOptimistic(_ id: String) {
        lock.withLock {
            let key = id.lowercased()
            let path = entries[key]?.packagePath
            optimisticCreatedIds.remove(key)
            reconciler?.forgetCreatedHere(id: key)
            localInfoGeneration.removeValue(forKey: key)
            entries[key] = nil
            pendingEdits.removeAll { $0.matches(conversationId: key, packagePath: path) }
        }
    }

    /// Stops any active reconciler/index and resets all list state: tests end with it so a test's data area leaves
    /// nothing in the list of the next one. What waited for a listing runs on the main thread.
    func reset(holdingList: Bool = false) {
        let (waiters, oldReconciler, oldIndex): ([() -> Void], ConversationIndexReconciler?, ConversationIndex?) = lock.withLock {
            generation += 1
            entries.removeAll()
            remoteDeletedIds.removeAll()
            localPendingDeletes.removeAll()
            localPendingDeletedPaths.removeAll()
            optimisticCreatedIds.removeAll()
            indexedCreatedIds.removeAll()
            localInfoGeneration.removeAll()
            pendingEdits.removeAll()
            unreadablePackages.removeAll()
            inUse = false
            holdsList = holdingList
            launch = .none
            let w = waiting
            waiting.removeAll()
            let r = reconciler
            reconciler = nil
            let i = index
            index = nil
            return (w, r, i)
        }
        oldReconciler?.stopAndWait()
        oldIndex?.close()
        for waiter in waiters {
            FDConvSession.onMain(waiter)
        }
    }

    /// Stops the active reconciler and awaits its background queues before clearing state (tests).
    func resetAndStopReconciler(holdingList: Bool = false) async {
        let (oldReconciler, oldIndex): (ConversationIndexReconciler?, ConversationIndex?) = lock.withLock {
            let r = reconciler
            reconciler = nil
            let i = index
            index = nil
            return (r, i)
        }
        if let oldReconciler {
            await oldReconciler.stopAndWaitAsync()
        }
        oldIndex?.close()
        reset(holdingList: holdingList)
    }

    /// Whether the published list stays as it is until the next data area's list is adopted.
    var isHoldingList: Bool { lock.withLock { holdsList } }

    /// No data area follows the one that was closed: the list is published again as it is.
    func stopHoldingList() { lock.withLock { holdsList = false } }

    // MARK: The Launch & Index Reconciliation

    /// Marks launch listing in progress and returns its generation token (so a cancelled/reset launch never attaches).
    @discardableResult
    func startListing() -> Int {
        lock.withLock {
            generation += 1
            if launch == .none || launch == .listed { launch = .listing }
            return generation
        }
    }

    /// Whether `generation` is still the current launch generation.
    func isCurrentGeneration(_ token: Int) -> Bool { lock.withLock { generation == token } }

    /// The reconciler attached was started: whoever waits for it goes on.
    func reconcilerStarted(_ started: ConversationIndexReconciler) {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard reconciler === started else { return [] }
            isReconcilerStarted = true
            defer { startWaiters.removeAll() }
            return Array(startWaiters.values)
        }
        for waiter in waiters { waiter.resume() }
    }

    private func stopWaitingForStart(_ id: UUID) {
        lock.withLock { startWaiters.removeValue(forKey: id) }?.resume()
    }

    /// The reconciler of `area` once the launch has started it; nil when there is none after `timeout`, or the task is
    /// cancelled.
    func startedReconciler(for area: any DataArea, within timeout: TimeInterval) async -> ConversationIndexReconciler? {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let waits: Bool = lock.withLock {
                    guard reconciler == nil || !isReconcilerStarted || reconciler?.area !== area, !Task.isCancelled else { return false }
                    startWaiters[id] = continuation
                    return true
                }
                guard waits else { return continuation.resume() }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { self.stopWaitingForStart(id) }
            }
        } onCancel: {
            stopWaitingForStart(id)
        }
        return lock.withLock { isReconcilerStarted && reconciler?.area === area ? reconciler : nil }
    }

    /// Attaches the data area's reconciler and index if `token` is still current. Returns false when superseded.
    @discardableResult
    func attach(reconciler newReconciler: ConversationIndexReconciler, index newIndex: ConversationIndex, generation token: Int) -> Bool {
        let (accepted, previousReconciler, previousIndex): (Bool, ConversationIndexReconciler?, ConversationIndex?) = lock.withLock {
            guard generation == token else { return (false, nil, nil) }
            let oldR = reconciler
            let oldI = index
            reconciler = newReconciler
            isReconcilerStarted = false
            index = newIndex
            // Made while there was no reconciler (the data area was being opened).
            for key in optimisticCreatedIds {
                if let path = entries[key]?.packagePath { newReconciler.noteCreatedHere(id: key, packagePath: path) }
            }
            return (true, oldR, oldI)
        }
        if !accepted {
            newReconciler.stop()
            newIndex.close()
            return false
        }
        previousReconciler?.stop()
        previousIndex?.close()
        let open = lock.withLock { Set(openPackages.keys) }
        if !open.isEmpty { newReconciler.scanner.setOpenPackages(open) }
        return true
    }

    /// Whether the launch is opening the data area / loading the initial index: the list is not whole yet, so no
    /// placeholder conversation is created (`ConversationSelectionView`), and the first one is selected once ready
    /// (`ChatSelection`).
    var isListing: Bool { lock.withLock { launch == .listing } }

    /// Adopts the initial index entries (from `index.sqlite` on warm launch, or the newest month on cold launch) on the
    /// main thread. Nil when no data area is in use. `beforeNotifying` runs before queued waiters so callers see the
    /// refreshed conversation list (`scanAll`).
    func adopt(
        indexEntries found: [ConversationIndexEntry]?,
        deletedIds markers: Set<String> = [],
        pendingEdits edits: [PendingConversationEdit],
        activePendingDeletionPaths: Set<String> = [],
        localPendingDeletedIds: [String: Int64] = [:],
        unreadablePackages unreadable: [String] = [],
        generation token: Int? = nil,
        beforeNotifying: () -> Void = {},
    ) {
        ConversationIcon.prewarmEmojis(Self.emojisIn(found, edits))
        let waiters: [() -> Void] = lock.withLock {
            if let token, generation != token { return [] }
            holdsList = false
            if let found {
                mergeReconciledLocked(
                    found,
                    deletedIds: markers,
                    pendingEdits: edits,
                    activePendingDeletionPaths: activePendingDeletionPaths,
                    seedLocalPendingDeletedIds: localPendingDeletedIds,
                )
                unreadablePackages = Set(unreadable)
                inUse = true
            } else {
                unreadablePackages.removeAll()
            }
            launch = .listed
            defer { waiting.removeAll() }
            return waiting
        }
        beforeNotifying()
        for waiter in waiters {
            waiter()
        }
    }

    /// Applies a live reconciler update (foreign package added/changed, download finished, deletion marker added or
    /// removed on resurrection).
    func applyReconciled(
        indexEntries found: [ConversationIndexEntry],
        deletedIds markers: Set<String> = [],
        pendingEdits edits: [PendingConversationEdit],
        activePendingDeletionPaths: Set<String> = [],
        unreadablePackages unreadable: [String] = [],
        generation token: Int? = nil,
    ) -> Bool {
        ConversationIcon.prewarmEmojis(Self.emojisIn(found, edits))
        return lock.withLock {
            if let token, generation != token { return false }
            mergeReconciledLocked(
                found,
                deletedIds: markers,
                pendingEdits: edits,
                activePendingDeletionPaths: activePendingDeletionPaths,
            )
            unreadablePackages = Set(unreadable)
            inUse = true
            return true
        }
    }

    private func mergeReconciledLocked(
        _ found: [ConversationIndexEntry],
        deletedIds markers: Set<String>,
        pendingEdits edits: [PendingConversationEdit],
        activePendingDeletionPaths: Set<String> = [],
        seedLocalPendingDeletedIds: [String: Int64] = [:],
    ) {
        pendingEdits = edits
        // Replace the remote marker set rather than unioning monotonically so resurrected conversations immediately
        // reappear in the sidebar (Ato 5768 H2).
        remoteDeletedIds = markers
        for (id, deletedAt) in seedLocalPendingDeletedIds where localPendingDeletes[id] == nil {
            localPendingDeletes[id] = deletedAt
        }
        localPendingDeletedPaths.formUnion(activePendingDeletionPaths)

        settlePendingDeletesLocked(found, markers: markers, activePendingDeletionPaths: activePendingDeletionPaths)

        var next: [String: Described] = [:]
        var foundIds: Set<String> = []
        for entry in found {
            let key = entry.id.lowercased()
            foundIds.insert(key)
            guard !isHiddenLocked(entry) else { continue }
            next[key] = describedLocked(entry, key: key)
            noteIndexedLocked(key, packagePath: entry.packagePath)
        }
        for key in indexedCreatedIds where !foundIds.contains(key) {
            if let path = entries[key]?.packagePath, reconciler?.isAwaitingListing(packagePath: path) == true { continue }
            optimisticCreatedIds.remove(key)
            indexedCreatedIds.remove(key)
        }
        // Keep conversations just created on this device whose package no listing has had yet, and those with a title or
        // icon being written right now.
        let writing = localInfoGeneration.keys.filter { !$0.hasPrefix(ConversationIndex.placeholderIdPrefix) }
        for key in optimisticCreatedIds.union(writing) where !foundIds.contains(key) && !isDeletedLocked(key) {
            if let kept = entries[key] { next[key] = kept }
        }
        entries = next
    }

    /// The index has a row as soon as the conversation is made: only a listing that had its package ends its protection.
    private func noteIndexedLocked(_ key: String, packagePath: String) {
        guard optimisticCreatedIds.contains(key) else { return }
        if reconciler?.isAwaitingListing(packagePath: packagePath) == true {
            indexedCreatedIds.insert(key)
        } else {
            optimisticCreatedIds.remove(key)
            indexedCreatedIds.remove(key)
        }
    }

    /// Promotes or drops local deletes the reconciler has caught up with. `found` are the rows it told of.
    private func settlePendingDeletesLocked(_ found: [ConversationIndexEntry], markers: Set<String>, activePendingDeletionPaths: Set<String>) {
        guard !localPendingDeletes.isEmpty || !localPendingDeletedPaths.isEmpty else { return }
        var foundById: [String: ConversationIndexEntry] = [:]
        var foundByPath: [String: ConversationIndexEntry] = [:]
        var foundPaths: Set<String> = []
        for entry in found {
            foundById[entry.id.lowercased()] = entry
            if !entry.packagePath.isEmpty {
                foundPaths.insert(entry.packagePath)
                foundByPath[entry.packagePath] = entry
            }
        }

        // Promote locally pending deletes once the reconciler reflects them (or clear them if a newer reply after the
        // local delete resurrected the conversation and removed its marker, including offline-deleted placeholders per
        // Ato 5778 edge case 1).
        for (key, localDeletedAt) in Array(localPendingDeletes) {
            if key.hasPrefix(ConversationIndex.placeholderIdPrefix) {
                let path = ConversationIndex.packagePath(fromPlaceholderId: key) ?? ""
                if !activePendingDeletionPaths.contains(path) {
                    let resurrected = foundByPath[path].map { !$0.isPlaceholderId && $0.lastActivityMs > localDeletedAt } ?? false
                    if !foundPaths.contains(path) || resurrected {
                        localPendingDeletes.removeValue(forKey: key)
                        if !path.isEmpty { localPendingDeletedPaths.remove(path) }
                    }
                }
            } else if markers.contains(key) {
                localPendingDeletes.removeValue(forKey: key)
            } else if let entry = foundById[key], !entry.isPlaceholderId, entry.lastActivityMs > localDeletedAt {
                localPendingDeletes.removeValue(forKey: key)
            }
        }
        for path in Array(localPendingDeletedPaths) where !activePendingDeletionPaths.contains(path) {
            let placeholderKey = ConversationIndex.placeholderId(forPackagePath: path)
            let localDeletedAt = localPendingDeletes[placeholderKey]
            let resurrected = foundByPath[path].map { entry in
                !entry.isPlaceholderId && (localDeletedAt == nil || entry.lastActivityMs > localDeletedAt!)
            } ?? false
            if !foundPaths.contains(path) || resurrected {
                localPendingDeletedPaths.remove(path)
                localPendingDeletes.removeValue(forKey: placeholderKey)
            }
        }
    }

    private func describedLocked(_ entry: ConversationIndexEntry, key: String) -> Described {
        let existing = entries[key]
        var described = Described(indexEntry: entry, existingConversation: existing?.conversation)
        // Keep locally edited metadata while a local create/edit write is still being flushed and re-indexed so an
        // earlier background scan never clobbers a newer local edit.
        if localInfoGeneration[key] != nil, let existing {
            described.info = existing.info
            described.iconData = existing.iconData
        } else if described.iconData == nil, described.info.icon == existing?.info.icon, let cachedIcon = existing?.iconData {
            described.iconData = cachedIcon
        }
        return described
    }

    /// Applies what the reconciler changed, and nothing else. Returns the rows (display ids when known, otherwise
    /// lowercased ids) that may show something else now; nil when the update is not for the current data area.
    func apply(
        _ changes: ConversationIndexChangeSet,
        pendingEdits edits: [PendingConversationEdit],
        activePendingDeletionPaths: Set<String> = [],
        generation token: Int? = nil,
    ) -> Set<String>? {
        lock.withLock {
            if let token, generation != token { return nil }
            inUse = true
            // An edit written to its file, or recorded, shows in its row.
            var touched = Set((pendingEdits + edits).filter { edit in !(pendingEdits.contains(edit) && edits.contains(edit)) }.compactMap { edit -> String? in
                let key = edit.conversationId?.lowercased() ?? edit.packagePath.map { ConversationIndex.placeholderId(forPackagePath: $0).lowercased() }
                return key.map { entries[$0]?.id ?? $0 }
            })
            pendingEdits = edits
            remoteDeletedIds.formUnion(changes.deletedMarkersAdded)
            remoteDeletedIds.subtract(changes.deletedMarkersRemoved)
            localPendingDeletedPaths.formUnion(activePendingDeletionPaths)
            settlePendingDeletesLocked(changes.upserted, markers: changes.deletedMarkersAdded, activePendingDeletionPaths: activePendingDeletionPaths)

            for id in changes.removedIds {
                let key = id.lowercased()
                // Just created on this device, and no listing has had its package yet.
                if optimisticCreatedIds.contains(key), !isDeletedLocked(key), let path = entries[key]?.packagePath,
                   reconciler?.isAwaitingListing(packagePath: path) == true { continue }
                optimisticCreatedIds.remove(key)
                indexedCreatedIds.remove(key)
                if let removed = entries.removeValue(forKey: key) { touched.insert(removed.id) }
            }
            for entry in changes.upserted {
                let key = entry.id.lowercased()
                if isHiddenLocked(entry) {
                    if let removed = entries.removeValue(forKey: key) { touched.insert(removed.id) }
                } else {
                    let described = describedLocked(entry, key: key)
                    entries[key] = described
                    touched.insert(described.id)
                }
                noteIndexedLocked(key, packagePath: entry.packagePath)
            }
            for id in changes.deletedMarkersAdded {
                let key = id.lowercased()
                if let removed = entries.removeValue(forKey: key) {
                    touched.insert(removed.id)
                } else {
                    touched.insert(key)
                }
            }
            unreadablePackages.formUnion(changes.unreadableAdded)
            unreadablePackages.subtract(changes.unreadableCleared)
            let redrawn = changes.unreadableAdded.union(changes.unreadableCleared)
            if !redrawn.isEmpty {
                for (_, described) in entries where described.packagePath.map(redrawn.contains) == true { touched.insert(described.id) }
            }
            return touched
        }
    }

    // MARK: Open Conversations

    /// A session has the package open (or closed it): its files are watched while any has.
    func setOpen(_ isOpen: Bool, packageAt path: String) {
        let update: (scanner: (any DataAreaPackageScanner)?, paths: Set<String>) = lock.withLock {
            let count = (openPackages[path] ?? 0) + (isOpen ? 1 : -1)
            openPackages[path] = count > 0 ? count : nil
            return (reconciler?.scanner, Set(openPackages.keys))
        }
        update.scanner?.setOpenPackages(update.paths)
    }

    /// Runs `work` on the main thread once the launch has loaded the initial index, or at once when not listing.
    func whenListed(_ work: @escaping () -> Void) {
        let now: Bool = lock.withLock {
            guard launch == .listing else { return true }
            waiting.append(work)
            return false
        }
        if now { FDConvSession.onMain(work) }
    }
}

extension ConversationManager {
    /// The folder of conversations when a data area is registered and ready: conversations keep their info in their
    /// files, a new one gets no legacy DB row, and a delete writes a deletion marker. Nil while the data area is being
    /// opened (`isOpeningDataArea`) or unavailable; the main thread never waits for opening.
    func dataAreaConversationsRoot() -> URL? {
        guard let root = FDConvSession.packageRootWithoutWaiting(), DataAreaRegistry.area(containing: root) != nil else { return nil }
        return root
    }

    /// The data area is being opened: a conversation made or changed meanwhile goes by the data area's rules, its file
    /// written on its queue, which waits there for the folder (`FDConvStore.describe`).
    var isOpeningDataArea: Bool {
        FDConvSession.rootState() == .opening
    }

    /// True when no writable data area is ready or opening (for example, opening failed with `.unavailable`).
    var isDataAreaUnavailable: Bool {
        dataAreaConversationsRoot() == nil && !isOpeningDataArea
    }

    /// Opens the data area at launch (`FDConvDataArea.prepare`). Tests replace this to run the launch path against a
    /// sandbox data area whose opening is delayed (for example, `format.json` not downloaded yet).
    static var prepareDataAreaAtLaunch: @Sendable () throws -> Void {
        get { prepareDataAreaAtLaunchLock.withLock { $0 } }
        set { prepareDataAreaAtLaunchLock.withLock { $0 = newValue } }
    }

    private static let prepareDataAreaAtLaunchLock = OSAllocatedUnfairLock<@Sendable () throws -> Void>(initialState: {
        _ = try FDConvDataArea.prepare()
    })

    /// Optional factory tests set to supply a custom `DataAreaPackageScanner` (e.g., fake metadata scanner).
    static var makePackageScanner: (@Sendable (any DataArea) -> any DataAreaPackageScanner)? {
        get { makePackageScannerLock.withLock { $0 } }
        set { makePackageScannerLock.withLock { $0 = newValue } }
    }

    private static let makePackageScannerLock = OSAllocatedUnfairLock<(@Sendable (any DataArea) -> any DataAreaPackageScanner)?>(initialState: nil)

    /// The launch with the switch on (`AppDelegate`; step 3, commit 4): off the main thread, opens the data area and
    /// its per-root `index.sqlite`.
    /// - Warm launch (valid index exists): populates the first screen straight from `index.sqlite` with ZERO `.fdconv`
    ///   package reads (Ato 5738 item 2), then starts background reconciliation, deletion clean-up, and newest-to-oldest
    ///   download requests after the first screen and initial selection complete.
    /// - Cold launch (index missing / corrupt / version changed / new root id): runs deletion clean-up and builds the
    ///   index newest-month-first off main, publishing the newest month first and older months progressively.
    static func listConversationFilesAtLaunch() {
        let token = shared.files.startListing()
        let prepare = prepareDataAreaAtLaunch
        let scannerFactory = makePackageScanner
        DispatchQueue.global(qos: .userInitiated).async {
            do { try prepare() } catch {
                Logger.app.errorFile("[DataArea] cannot open the data area: \(error.logCode)")
            }
            guard shared.files.isCurrentGeneration(token) else { return }
            guard let root = try? FDConvSession.packageRoot(), let area = DataAreaRegistry.area(containing: root) else {
                FDConvSession.removeDeletedPackages()
                DispatchQueue.main.async {
                    shared.files.adopt(indexEntries: nil, pendingEdits: [], generation: token) { shared.scanAll() }
                }
                return
            }

            attachDataAreaOnBackground(area: area, token: token, scannerFactory: scannerFactory, onAdopted: nil)
        }
    }

    /// Active data area for conversations, if open.
    func activeDataAreaForConversations() -> (any DataArea)? {
        if let root = FDConvSession.packageRootWithoutWaiting(), let area = DataAreaRegistry.area(containing: root) {
            return area
        }
        return FDConvDataArea.activeArea
    }

    /// The row under the id the conversation has everywhere else, also before anything was moved: a chat opened from it goes on
    /// under that id once it has a file. `legacyDatabaseConversationId(for:)` is the way back.
    private func normalizedLegacyOverlayRow(_ row: Conversation) -> Conversation {
        let lower = row.id.lowercased()
        guard row.id != lower else { return row }
        let copy = row.copy()
        copy.update(\.objectId, to: lower)
        return copy
    }

    /// Which rows of the old database lie under the files. The state of the migration says it, whenever it is asked for: the
    /// table itself is large, and the migration reads from the same database.
    enum LegacyOverlay: Equatable { case none, failed(Set<String>), all }

    func legacyOverlay(in area: (any DataArea)?) -> LegacyOverlay {
        guard legacyDB.hasLegacyDatabase else { return .none }
        if DataAreaMigrationCoordinator.shared.shouldOverlayLegacyConversations(for: area) { return .all }
        let failed = DataAreaMigrationCoordinator.shared.failedConversationIds(for: area)
        return failed.isEmpty ? .none : .failed(failed)
    }

    /// Read-only legacy database conversation rows to overlay into `ConversationFileList.merging(rows:)`.
    /// Retires normal legacy rows once Phase 2 migration completes (`conversationsCompleted == true`),
    /// keeping ONLY conversations in `failedItems` visible from read-only `Objects.db` (Ato 5817 item 2).
    /// Normalizes legacy overlay IDs to canonical lowercase so `UITableViewDiffableDataSource`
    /// never flashes or loses selection as conversations move from read-only `Objects.db` to `.fdconv` packages.
    func legacyConversationRowsForOverlay() -> [Conversation] {
        let area = activeDataAreaForConversations()
        switch legacyOverlay(in: area) {
        case .none:
            return []
        case let .failed(failedIds):
            return legacyDB.conversationList()
                .filter { failedIds.contains($0.id.lowercased()) }
                .map(normalizedLegacyOverlayRow)
        case .all:
            let rows = legacyDB.conversationList()
            return (area.map { withoutDeletedSinceMoved(rows, in: $0) } ?? rows).map(normalizedLegacyOverlayRow)
        }
    }

    /// Leaves out the old rows that were moved into `area` before it was opened and have no package any more: they cannot be
    /// opened and are not made again. While the launch has not listed the packages, none of the moved ones shows, as while
    /// `area` was being opened. All stay when that list has to be made again.
    private func withoutDeletedSinceMoved(_ rows: [Conversation], in area: any DataArea) -> [Conversation] {
        let moved = DataAreaMigrationCoordinator.shared.conversationsMovedBeforeOpening(area)
        guard !moved.isEmpty, files.activeIndex.map({ !$0.needsFullRebuild }) ?? files.isListing else { return rows }
        let notDownloaded = files.shortIdsNotDownloaded
        return rows.filter { row in
            guard let movedMs = moved[row.id.lowercased()], movedMs >= ConversationTimestamp.milliseconds(of: row.modified),
                  files.known(row.id) == .unknown
            else { return true }
            return notDownloaded.contains(ConversationPackage.shortId(row.id))
        }
    }

    /// Read-only fallback lookup of one legacy conversation row (respecting Phase 2 overlay retirement).
    func legacyConversationOverlayRow(identifier: Conversation.ID) -> Conversation? {
        let area = activeDataAreaForConversations()
        if let area {
            let allowsOverlay = DataAreaMigrationCoordinator.shared.shouldOverlayLegacyConversations(for: area)
                || DataAreaMigrationCoordinator.shared.isFailedConversation(identifier, for: area)
            guard allowsOverlay else { return nil }
        }
        let lower = identifier.lowercased()
        guard let row = legacyDB.conversationWith(identifier: identifier) ?? legacyDB.conversationList().first(where: { $0.id.lowercased() == lower }) else {
            return nil
        }
        if let area, withoutDeletedSinceMoved([row], in: area).isEmpty { return nil }
        return normalizedLegacyOverlayRow(row)
    }

    /// Resolves the exact conversation ID stored in the legacy database when `identifier` is allowed to read legacy rows
    /// (non-data-area fallback or an active/failed Phase 2 overlay row). Preserves original DB casing even when the
    /// overlay row's ID was normalized to lowercase.
    func legacyDatabaseConversationId(for identifier: Conversation.ID) -> Conversation.ID? {
        if let area = activeDataAreaForConversations() {
            let allowsOverlay = DataAreaMigrationCoordinator.shared.shouldOverlayLegacyConversations(for: area)
                || DataAreaMigrationCoordinator.shared.isFailedConversation(identifier, for: area)
            guard allowsOverlay else { return nil }
        }
        if let exact = legacyDB.conversationWith(identifier: identifier) {
            return exact.id
        }
        let lower = identifier.lowercased()
        return legacyDB.conversationList().first(where: { $0.id.lowercased() == lower })?.id
    }

    /// Thread-safe snapshot of all active conversations (6.0 indexed/created data-area files merged with any allowed
    /// legacy overlay rows, excluding deleted markers, sorted newest first).
    func snapshotActiveConversations(renderEmojiIcon: Bool = true) -> [Conversation] {
        let fileSnapshots = files.allConversationSnapshots(renderEmojiIcon: renderEmojiIcon)
        let overlayRows = legacyConversationRowsForOverlay()
        if fileSnapshots.isEmpty, files.known("") == .unknown {
            // Merge via `files` filtering in case `files` is in use with only deletion markers.
            let filteredOverlay = overlayRows.filter { files.known($0.id) != .deleted }
            return filteredOverlay.sorted { $0.creation != $1.creation ? $0.creation > $1.creation : $0.id < $1.id }
        }
        var byKey: [String: Conversation] = [:]
        for conv in fileSnapshots {
            byKey[conv.id.lowercased()] = conv
        }
        for row in overlayRows {
            let key = row.id.lowercased()
            guard byKey[key] == nil, files.known(row.id) != .deleted else { continue }
            byKey[key] = row
        }
        return byKey.values.sorted { $0.creation != $1.creation ? $0.creation > $1.creation : $0.id < $1.id }
    }

    /// Attaches `area` to `ConversationManager` for a launch whose Phase 1 small-file migration has already completed
    /// (step 3, commit 7; Ato question 4 item 1), awaiting initial index adoption without blocking the main thread.
    static func attachDataAreaForLaunch(area: any DataArea, token: Int) async {
        let scannerFactory = makePackageScanner
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                attachDataAreaOnBackground(area: area, token: token, scannerFactory: scannerFactory) {
                    continuation.resume()
                }
            }
        }
    }

    /// Switches `ConversationManager` live to `area` (step 3, commit 6): stops any previous reconciler, opens the new
    /// per-root `index.sqlite`, starts background reconciliation, and awaits the initial index adoption without
    /// blocking the main thread. The list is adopted whole, with everything on disk (just merged or copied there), so no
    /// conversation is missing after the switch and the open one can be selected again.
    static func switchDataArea(to area: any DataArea) async {
        await shared.files.resetAndStopReconciler(holdingList: true)
        let token = shared.files.startListing()
        let scannerFactory = makePackageScanner
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                attachDataAreaOnBackground(area: area, token: token, scannerFactory: scannerFactory, listsDiskFirst: true) {
                    continuation.resume()
                }
            }
        }
    }

    private final class OneShotAdoptionCallback: @unchecked Sendable {
        private let pending: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

        init(_ callback: (@Sendable () -> Void)?) {
            pending = OSAllocatedUnfairLock(initialState: callback)
        }

        func invokeOnce() {
            let callback = pending.withLock { value -> (@Sendable () -> Void)? in
                defer { value = nil }
                return value
            }
            callback?()
        }

        deinit {
            invokeOnce()
        }
    }

    private static func attachDataAreaOnBackground(
        area: any DataArea,
        token: Int,
        scannerFactory: (@Sendable (any DataArea) -> any DataAreaPackageScanner)?,
        listsDiskFirst: Bool = false,
        onAdopted: (@Sendable () -> Void)?,
    ) {
        let finish = OneShotAdoptionCallback(onAdopted)
        let root = area.conversationsURL
        let indexURL = ConversationIndex.defaultFileURL(for: area)
        let pendingFile = PendingConversationEdits.fileURL(root: root)
        let pendingDeletionsFile = FDConvStore.pendingDeletionsURL(root: root)
        let index: ConversationIndex
        do {
            index = try ConversationIndex(fileURL: indexURL, rootIdentity: area.identity)
        } catch {
            Logger.app.errorFile("[Index] cannot open conversation index at \(indexURL.path): \(error.logCode)")
            DispatchQueue.main.async {
                shared.files.adopt(indexEntries: nil, pendingEdits: [], generation: token) { shared.scanAll() }
                finish.invokeOnce()
            }
            return
        }

        #if DEBUG
            let debugScanner = scannerFactory == nil ? StaleListingScanner.fromEnvironment(for: area) : nil
        #else
            let debugScanner: (any DataAreaPackageScanner)? = nil
        #endif
        let scanner = scannerFactory?(area) ?? debugScanner ?? DataAreaPackageScanners.make(for: area)
        let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: scanner)
        guard shared.files.attach(reconciler: reconciler, index: index, generation: token) else {
            finish.invokeOnce()
            return
        }
        shared.ensureFileProviderDarwinObserverInstalled()

        if listsDiskFirst {
            FDConvSession.removeDeletedPackages()
            reconciler.reconcileDisk()
        }

        let readPendingDeletionState: @Sendable () -> (ids: [String: Int64], paths: Set<String>) = {
            let entries = FDConvStore.pendingDeletions(in: pendingDeletionsFile)
            var ids = ConversationsBeingErased.deletionTimes(root: root)
            var paths: Set<String> = []
            for entry in entries where entry.marked {
                ids[entry.conversationId] = entry.deletedAt ?? .max
                if entry.isPlaceholder, !entry.package.isEmpty {
                    paths.insert(entry.package)
                }
            }
            return (ids, paths)
        }

        let onChange: @Sendable (ConversationIndexChangeSet) -> Void = { changes in
            let pending = PendingConversationEdits.all(in: pendingFile)
            let pendingDel = readPendingDeletionState()
            Logger.app.infoFile("[Index] delta: \(changes.logText)")
            DispatchQueue.main.async {
                shared.applyIndexUpdate(changes, pendingEdits: pending, activePendingDeletionPaths: pendingDel.paths, generation: token)
            }
        }
        // The index was made again: the whole list is published.
        let onReload: @Sendable ([ConversationIndexEntry], Set<String>) -> Void = { [weak reconciler] entries, deleted in
            let pending = PendingConversationEdits.all(in: pendingFile)
            let pendingDel = readPendingDeletionState()
            let unreadable = reconciler?.unreadablePackagePaths ?? []
            DispatchQueue.main.async {
                shared.applyIndexUpdate(
                    entries: entries,
                    deletedIds: deleted,
                    pendingEdits: pending,
                    activePendingDeletionPaths: pendingDel.paths,
                    unreadablePackages: unreadable,
                    generation: token,
                )
            }
        }

        if !index.needsFullRebuild {
            let cached = reconciler.entriesWithPackage()
            let deleted = (try? index.allDeletedIds()) ?? []
            let pending = PendingConversationEdits.all(in: pendingFile)
            let pendingDel = readPendingDeletionState()
            DispatchQueue.main.async {
                guard shared.files.isCurrentGeneration(token) else {
                    finish.invokeOnce()
                    return
                }
                shared.files.adopt(
                    indexEntries: cached,
                    deletedIds: deleted,
                    pendingEdits: pending,
                    activePendingDeletionPaths: pendingDel.paths,
                    localPendingDeletedIds: pendingDel.ids,
                    unreadablePackages: reconciler.unreadablePackagePaths,
                    generation: token,
                ) { shared.scanAll() }
                shared.moveDraftsOfArrivedConversations()
                shared.scheduleFileProviderTitleSnapshot(forceSignal: true)
                Self.filesListed()
                Logger.app.infoFile("[Index] warm launch listed \(cached.count) conversations from index without reading packages")
                reconciler.start(
                    initialFullBuild: false,
                    beforeFirstScan: { cleanUpBeforeFirstScan(area) },
                    onInitialBatch: nil,
                    onChange: onChange,
                    onReload: onReload,
                )
                shared.files.reconcilerStarted(reconciler)
                finish.invokeOnce()
            }
        } else {
            reconciler.start(
                initialFullBuild: true,
                beforeFirstScan: { cleanUpBeforeFirstScan(area) },
                onInitialBatch: { [weak reconciler] entries, deleted in
                    let pending = PendingConversationEdits.all(in: pendingFile)
                    let pendingDel = readPendingDeletionState()
                    let unreadable = reconciler?.unreadablePackagePaths ?? []
                    DispatchQueue.main.async {
                        shared.files.adopt(
                            indexEntries: entries,
                            deletedIds: deleted,
                            pendingEdits: pending,
                            activePendingDeletionPaths: pendingDel.paths,
                            localPendingDeletedIds: pendingDel.ids,
                            unreadablePackages: unreadable,
                            generation: token,
                        ) { shared.scanAll() }
                        shared.moveDraftsOfArrivedConversations()
                        shared.scheduleFileProviderTitleSnapshot(forceSignal: true)
                        Self.filesListed()
                        Logger.app.infoFile("[Index] cold launch listed \(entries.count) conversations (newest month first)")
                        finish.invokeOnce()
                    }
                },
                onChange: onChange,
                onReload: onReload,
                onStoppedBeforeInitialBatch: {
                    // Ensure `switchDataArea(to:)` and `DataAreaSwitchCoordinator`'s serial gate can never deadlock if
                    // this reconciler is stopped before its first cold-rebuild batch completes (Ato 5807 High 4).
                    if shared.files.isCurrentGeneration(token) {
                        DispatchQueue.main.async {
                            shared.files.adopt(indexEntries: nil, pendingEdits: [], generation: token) { shared.scanAll() }
                            finish.invokeOnce()
                        }
                    } else {
                        finish.invokeOnce()
                    }
                },
            )
            shared.files.reconcilerStarted(reconciler)
        }
    }

    private static func cleanUpBeforeFirstScan(_ area: any DataArea) {
        FDConvSession.removeDeletedPackages()
        AttachmentCleanup.didRemove = { FilesCopyKeeper.shared.changed(conversations: [$0]) }
        AttachmentCleanup.lookAndConfirm(in: area)
    }

    /// Applies the whole index on the main thread (after it was made again).
    func applyIndexUpdate(
        entries: [ConversationIndexEntry],
        deletedIds: Set<String> = [],
        pendingEdits: [PendingConversationEdit],
        activePendingDeletionPaths: Set<String> = [],
        unreadablePackages: [String] = [],
        generation token: Int? = nil,
    ) {
        guard files.applyReconciled(
            indexEntries: entries,
            deletedIds: deletedIds,
            pendingEdits: pendingEdits,
            activePendingDeletionPaths: activePendingDeletionPaths,
            unreadablePackages: unreadablePackages,
            generation: token,
        ) else { return }
        moveDraftsOfArrivedConversations()
        scanAll()
        scheduleFileProviderTitleSnapshot(forceSignal: true)
        Self.filesListed()
    }

    /// There is a new list: the copy for Files is compared with it, and what waits from Files can be carried out.
    private static func filesListed() {
        FilesCopyKeeper.shared.changed(everything: true)
        FilesRequestRunner.shared.wake()
    }

    /// Applies what the reconciler changed on the main thread: only those rows are published. A selected placeholder (or
    /// damaged package) whose conversation arrived gives way to it.
    func applyIndexUpdate(
        _ changes: ConversationIndexChangeSet,
        pendingEdits: [PendingConversationEdit] = [],
        activePendingDeletionPaths: Set<String> = [],
        generation token: Int? = nil,
    ) {
        guard let touched = files.apply(
            changes, pendingEdits: pendingEdits, activePendingDeletionPaths: activePendingDeletionPaths, generation: token,
        ) else { return }
        // The selection moves to the real id before the list without the placeholder is published, so the open
        // conversation is never one the list does not have.
        let replaced = changes.replacedPlaceholders.filter { $0.key != $0.value }
        moveDraftsOfArrivedConversations(replaced)
        var replacedSelectedIds: [String] = []
        for (oldId, newId) in replaced where ChatSelection.shared.latestSelection.identifier?.lowercased() == oldId.lowercased() {
            if let currentSelected = ChatSelection.shared.latestSelection.identifier {
                replacedSelectedIds.append(currentSelected)
            }
            ChatSelection.shared.select(files.entry(for: newId)?.id ?? newId)
        }
        // What was only moved is in the list already, with its row of the old database.
        let isOnlyMoved = !changes.isOwnWrite && changes.removedIds.isEmpty && changes.replacedPlaceholders.isEmpty
            && changes.deletedMarkersAdded.isEmpty && changes.deletedMarkersRemoved.isEmpty
        publish(touched, canWait: isOnlyMoved)
        for oldId in Set(replaced.keys).union(replacedSelectedIds) {
            if let oldSession = ConversationSessionManager.shared.cachedSession(for: oldId) {
                oldSession.engine?.close()
                oldSession.cancelCurrentTask {}
            }
            ConversationSessionManager.shared.invalidateSession(for: oldId)
        }
        // An open conversation takes what another process wrote to its file (its own lines are not news to it).
        for entry in changes.upserted {
            let displayId = entry.problem == nil ? entry.originalId : entry.id
            let session = ConversationSessionManager.shared.cachedSession(for: displayId)
                ?? ConversationSessionManager.shared.cachedSession(for: entry.id)
            session?.engine?.rowDidChange(isOwnWrite: changes.isOwnWrite)
            session?.engine?.lookForMissingPackageNow()
        }
        scheduleFileProviderTitleSnapshot(forceSignal: true)
        FilesCopyKeeper.shared.changed(conversations: Set(changes.upserted.map(\.packagePath)))
        FilesRequestRunner.shared.wake()
    }

    /// What was typed under the temporary id of a conversation that has arrived since goes to the conversation, unless
    /// something else is typed there already: a key typed just as it arrived is only in the later of the two, which has all
    /// of the earlier one. `replaced` names those whose package arrived at another place, `opening` the
    /// conversation whose draft the composer is about to take. The one on screen is left out: its composer would not show the
    /// draft, and writes over it at the next key.
    func moveDraftsOfArrivedConversations(_ replaced: [String: String] = [:], opening: Conversation.ID? = nil) {
        for (oldId, draft) in temporaryEditorObjects where oldId.lowercased().hasPrefix(ConversationIndex.placeholderIdPrefix) {
            let arrived = replaced.first { $0.key.lowercased() == oldId.lowercased() }.map { files.entry(for: $0.value)?.id ?? $0.value }
            guard let newId = arrived ?? files.arrivedConversationId(for: oldId), ConversationIndex.packageProblem(ofRowId: newId) == nil,
                  newId == opening || newId.lowercased() != ChatSelection.shared.latestSelection.identifier?.lowercased()
            else { continue }
            if !draft.text.isEmpty || !draft.attachments.isEmpty {
                if let own = getRichEditorObject(identifier: newId),
                   !draft.text.hasPrefix(own.text) || !own.attachments.allSatisfy(draft.attachments.contains) { continue }
                setRichEditorObject(identifier: newId, draft)
            }
            setRichEditorObject(identifier: oldId, nil)
        }
    }

    /// Publishes the list with only the rows of `keys` looked at again. `canWait`: for a moment, while the old database lies
    /// under all of it.
    private func publish(_ keys: Set<String>, canWait: Bool = false) {
        guard !keys.isEmpty else { return }
        // Between two data areas there is no list: what is shown stays until the next one is adopted.
        guard !files.isHoldingList else { return }
        // While database rows lie under the files (a migration), which row shows depends on both.
        let needsOldDatabase = switch legacyOverlay(in: activeDataAreaForConversations()) {
        case .none: false
        case let .failed(ids): !ids.isDisjoint(with: keys.map { $0.lowercased() })
        case .all: true
        }
        guard !needsOldDatabase else { return canWait ? scanSoon(keys) : scanAll() }
        var list = conversations.value
        var changed = false
        for listed in files.listed(keys) {
            let candidateKey = listed.conversation.map(\.id) ?? listed.id
            let previousKey: Conversation.ID? = if list[candidateKey] != nil {
                candidateKey
            } else if listed.conversation == nil {
                // Removal fallback when a caller passed a lowercased id for a mixed-case key (5.x UUID or placeholder).
                list.keys.first { $0.lowercased() == candidateKey.lowercased() }
            } else {
                nil
            }
            if let previousKey, let previous = list[previousKey] {
                changed = true
                if let conversation = listed.conversation, previous.creation == conversation.creation {
                    list[previousKey] = conversation
                    continue
                }
                list.removeValue(forKey: previousKey)
            }
            guard let conversation = listed.conversation else { continue }
            changed = true
            var low = 0
            var high = list.count
            while low < high {
                let middle = (low + high) / 2
                if ConversationFileList.isListedBefore(list.elements[middle].value, conversation) { low = middle + 1 } else { high = middle }
            }
            list.updateValue(conversation, forKey: conversation.id, insertingAt: low)
        }
        guard changed else { return }
        conversations.send(list)
    }

    struct WaitingListChanges {
        var ids: Set<String> = []
        var timer: DispatchWorkItem?
        /// When the whole list was made last.
        var listedAt: DispatchTime?

        mutating func takeAll() -> Set<String> {
            defer { (ids, timer) = ([], nil) }
            timer?.cancel()
            return ids
        }
    }

    /// The least time between two looks at the whole old database for what the migration moves. Tests change it.
    static var scanInterval: TimeInterval = 1

    /// `scanAll()` for `keys`, together with what else changes until `scanInterval` has passed since the last one.
    private func scanSoon(_ keys: Set<String>) {
        let isTime = waitingChanges.withLockUnchecked { waiting -> Bool in
            waiting.ids.formUnion(keys)
            guard let listedAt = waiting.listedAt, listedAt + Self.scanInterval > .now() else { return true }
            guard waiting.timer == nil else { return false }
            let timer = DispatchWorkItem { [weak self] in self?.showWaitingChanges() }
            waiting.timer = timer
            DispatchQueue.main.asyncAfter(deadline: listedAt + Self.scanInterval, execute: timer)
            return false
        }
        if isTime { showWaitingChanges() }
    }

    /// Main thread. Takes what waits in `scanSoon` into the list now. By then the old database may be out of it: only these rows
    /// are looked at again, or one whose file is not listed yet would go.
    func showWaitingChanges() {
        let ids = waitingChanges.withLockUnchecked { $0.takeAll() }
        guard files.isDataAreaInUse else { return }
        publish(ids)
    }

    /// Main thread. Takes the row of a conversation out that the migration found deleted on another device.
    func showDeletion(of id: String) {
        guard files.isDataAreaInUse else { return }
        publish([id], canWait: true)
    }

    /// The conversations of the list the app can open, newest first: not the rows of damaged or duplicate packages.
    var usableConversations: [Conversation] {
        conversations.value.values.filter { ConversationIndex.packageProblem(ofRowId: $0.id) == nil }
    }

    /// Looks once, metadata only, for what changed in the data area while the app was not active, and for the attachment
    /// files whose time was over meanwhile.
    func checkForMissedConversationChanges(wasInBackground: Bool = false) {
        guard let reconciler = files.activeReconciler else { return }
        reconciler.scanner.checkForChanges()
        DispatchQueue.global(qos: .utility).async {
            if wasInBackground {
                AttachmentCleanup.lookAndConfirm(in: reconciler.area)
            } else {
                AttachmentCleanup.lookAtDue(in: reconciler.area)
            }
        }
    }

    /// Count of unreadable `.fdconv` packages observed in the active data area.
    var unreadableConversationCount: Int { files.unreadablePackageCount }

    /// Count of conversations currently downloading from iCloud in the active data area.
    var downloadingConversationCount: Int { files.downloadingCount }

    /// Whether the conversation is currently not downloaded from iCloud (shown with date + downloading state in the list).
    func isConversationDownloading(_ identifier: Conversation.ID) -> Bool {
        files.isDownloading(identifier)
    }

    /// Whether the conversation's package could not be read (download failed or the file is damaged).
    func isConversationUnreadable(_ identifier: Conversation.ID) -> Bool {
        files.isUnreadable(identifier)
    }

    /// Whether the conversation has a known title rather than a date-only placeholder while downloading.
    func conversationHasKnownTitle(_ identifier: Conversation.ID) -> Bool {
        files.hasKnownTitle(identifier)
    }

    /// Known relative package path for `identifier`, from the index or a placeholder id.
    func packageRelativePath(for identifier: Conversation.ID) -> String? {
        files.packagePath(for: identifier)
    }

    /// Thread-safe lookup of a conversation by id (in-memory index cache + pre-6.0 DB fallback; safe from background
    /// script threads, never queries SQLite under `files.lock` and never triggers UIKit emoji drawing; Ato 5768 H4).
    func lookupConversation(identifier: Conversation.ID) -> Conversation? {
        switch files.known(identifier) {
        case .deleted: return nil
        case .described: return files.conversation(for: identifier, renderEmojiIcon: false)
        case .unknown: return legacyConversationOverlayRow(identifier: identifier)
        }
    }

    /// Whether the conversation is there: its row, or (in a data area) its indexed file, and no deletion marker.
    /// The row alone with the switch off, as before.
    func conversationExists(_ identifier: Conversation.ID) -> Bool {
        switch files.known(identifier) {
        case .deleted: false
        case .described: true
        case .unknown: legacyConversationOverlayRow(identifier: identifier) != nil
        }
    }

    /// Runs `work` on the main thread once the launch has loaded the initial conversation index (at once when not listing).
    func whenConversationFilesListed(_ work: @escaping () -> Void) { files.whenListed(work) }

    /// Runs `work` on the main thread once the data area is open (or could not be): the opening is waited for off the main
    /// thread (step 3, commit 3.5).
    func whenDataAreaOpened(_ work: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? FDConvSession.packageRoot()
            DispatchQueue.main.async(execute: work)
        }
    }

    /// Waits, without holding the main thread, until the launch has loaded the initial conversation index, and until a
    /// switch of the data area is over.
    func conversationFilesListed() async {
        await withCheckedContinuation { continuation in whenConversationFilesListed { continuation.resume() } }
        await DataAreaSwitchCoordinator.shared.chatsGoOn()
    }

    /// Whether the conversation list is not whole yet: the launch is opening the data area / loading the initial index.
    var isListingConversationFiles: Bool { files.isListing }

    /// Between two data areas the rows shown are the ones before the switch, and what is written to a file may stay behind.
    var isMovingConversationFiles: Bool { files.isHoldingList && DataAreaSwitchCoordinator.shared.isHoldingChats }

    /// Runs `work` on the main thread once the conversations are in the data area switched to.
    func whenConversationFilesMoved(_ work: @escaping () -> Void) {
        FDConvSession.onMain { DataAreaSwitchCoordinator.shared.whenChatsGoOn(work) }
    }

    /// A new conversation in a data area: no row (step 3). What `block` sets beyond a new conversation's
    /// defaults (a template's title and avatar) is written to its file on the conversation's queue without the main
    /// thread waiting, and its metadata is recorded in the index asynchronously. `made`: the conversation is known already.
    func makeConversationInDataArea(root: URL?, made: Conversation? = nil, _ block: Storage.ConversationMakeInitDataBlock?) -> Conversation {
        let now = ConversationTimestamp.milliseconds(of: Date())
        let initialCreation = Date(timeIntervalSince1970: TimeInterval(now) / 1000)
        let conversation = made ?? Conversation.inMemory(id: FDConvStore.newId(), creation: initialCreation)
        let defaultTitle = String(localized: "Conversation")
        if made == nil { conversation.update(\.title, to: defaultTitle) }
        block?(conversation)
        let createdMs = ConversationTimestamp.milliseconds(of: conversation.creation)
        let creation = Date(timeIntervalSince1970: TimeInterval(createdMs) / 1000)
        conversation.update(\.creation, to: creation)
        var info = ConversationInfo()
        var picture: Data?
        if conversation.title != defaultTitle { info.title = conversation.title }
        if !conversation.icon.isEmpty {
            let icon = ConversationIcon.icon(of: conversation.icon)
            info.icon = icon.icon
            picture = icon.picture
        }
        if conversation.isFavorite { info.isFavorite = true }
        if !conversation.shouldAutoRename { info.autoRename = false }
        let relPath = ConversationPackage.relativePath(conversationId: conversation.id, creationMilliseconds: createdMs)
        if DataAreaSwitchCoordinator.shared.isHoldingChats {
            // Its file is made in the data area switched to.
            files.made(conversation, info: info, packagePath: relPath, hasChatMessages: false)
            DataAreaSwitchCoordinator.shared.whenChatsGoOn { [self] in
                _ = makeConversationInDataArea(root: dataAreaConversationsRoot(), made: conversation, nil)
            }
            return conversation
        }
        let reconciler = files.activeReconciler
        let fileList = files
        let convId = conversation.id
        let writeGen = fileList.markLocalInfoPending(convId)
        FDConvStore.describe(
            info, iconPicture: picture, conversationId: convId, creation: creation, packagePath: relPath,
            root: try root ?? FDConvSession.packageRoot(),
        ) { error in
            guard error == nil, let reconciler, let resolvedRoot = try? root ?? FDConvSession.packageRoot() else {
                fileList.clearLocalInfoPending(convId, ifAtMost: writeGen)
                return
            }
            reconciler.reconcilePackage(at: resolvedRoot.appendingPathComponent(relPath, isDirectory: true)) {
                fileList.clearLocalInfoPending(convId, ifAtMost: writeGen)
            }
        }
        files.made(conversation, info: info, packagePath: relPath, hasChatMessages: false)
        reconciler?.upsertOptimistic(ConversationIndexEntry(
            id: convId,
            originalId: convId,
            packagePath: relPath,
            createdMs: createdMs,
            title: info.title,
            icon: info.icon,
            iconData: picture,
            isFavorite: info.isFavorite ?? false,
            autoRename: info.autoRename ?? true,
            lastActivityMs: createdMs,
            lastMessagePreview: nil,
            rowCount: 0,
            hasChatMessages: false,
            isDownloaded: true,
        ))
        scanAll()
        scheduleFileProviderTitleSnapshot(forceSignal: true)
        return conversation
    }

    /// An edit in a data area: what `block` changed (title, icon, favourite, auto-rename) appended to the conversation's
    /// file as records, through its open store when it has one (once it is open when it is being opened), else on its
    /// queue (`FDConvStore.describe`). If the package is not downloaded yet (Ato 5738 item 1), the edit is recorded in
    /// `Local/pending-info-edits.json` immediately, download is requested off main, and the list shows the new value
    /// across relaunches until the package arrives and the records are written.
    func editConversationInDataArea(
        identifier: Conversation.ID, root: URL?, chosenModelId: String? = nil, isAutomatic: Bool = false, block: (inout Conversation) -> Void,
    ) {
        guard ConversationIndex.packageProblem(ofRowId: identifier) == nil else { return }
        if DataAreaMigrationCoordinator.shared.isFailedConversation(identifier) {
            Logger.app.infoFile("[Migration] refusing metadata edit on read-only failed conversation \(identifier)")
            return
        }
        let listed = conversation(identifier: identifier)
        guard let current = listed ?? conversationNotListed(identifier) else {
            SyncLog.error("\(SyncLog.name(identifier)) is not in the list, what was changed is not kept")
            return
        }
        guard listed != nil else {
            // What it is now is not known. What `block` sets differs from one of these two, also when it takes something back.
            let edits = [false, true].map { isSet -> Edit in
                let blank = current.copy()
                blank.update(\.isFavorite, to: isSet)
                blank.update(\.shouldAutoRename, to: isSet)
                blank.update(\.icon, to: isSet ? Data([0]) : Data())
                return Self.edit(blank, chosenModelId: chosenModelId, by: block)
            }
            let change = edits[0].change.applying(edits[1].change)
            guard !change.isEmpty else {
                SyncLog.info("\(SyncLog.name(identifier)) is not in the list, nothing to keep of what was changed")
                return
            }
            SyncLog.info("\(SyncLog.name(identifier)) is not in the list, what was changed is kept until it is")
            keepEditOfConversationNotListed(
                change, iconPicture: edits[1].picture, identifier: identifier, creation: current.creation, root: root,
            )
            return
        }
        let (conversation, change, picture) = Self.edit(current, chosenModelId: chosenModelId, by: block)
        guard !change.isEmpty else { return }
        let packagePath = files.packagePath(for: identifier)
        let isNotDownloaded = files.isDownloading(identifier)
            || ConversationSessionManager.shared.cachedSession(for: identifier)?.engine?.isWaitingForDownload == true
        // Its file may have a title that was chosen.
        if isNotDownloaded, isAutomatic { return }
        FDConvSession.onMain { [self] in
            if isNotDownloaded {
                recordPendingEditForNotDownloaded(
                    change, iconPicture: picture, edited: conversation, identifier: identifier, packagePath: packagePath, root: root,
                )
                return
            }
            let applyOptimisticUpdate = {
                self.files.changed(conversation, by: change)
                if let entry = self.files.entry(for: identifier), let relPath = entry.packagePath {
                    self.files.activeReconciler?.upsertOptimistic(ConversationIndexEntry(
                        id: entry.id,
                        originalId: entry.id,
                        packagePath: relPath,
                        createdMs: ConversationTimestamp.milliseconds(of: entry.creation),
                        title: entry.info.title,
                        icon: entry.info.icon,
                        iconData: picture ?? (entry.info.icon.flatMap { if case .attachment = $0 { entry.iconData } else { nil } }),
                        isFavorite: entry.info.isFavorite ?? false,
                        autoRename: entry.info.autoRename ?? true,
                        lastActivityMs: ConversationTimestamp.milliseconds(of: entry.lastActivity),
                        lastMessagePreview: entry.lastMessagePreview,
                        rowCount: entry.rowCount,
                        hasChatMessages: entry.hasChatMessages ?? false,
                        chatMessageCount: entry.chatMessageCount,
                        visibleChatMessageCount: entry.visibleChatMessageCount,
                        latestChatMessageMs: entry.latestChatMessage.map { ConversationTimestamp.milliseconds(of: $0) },
                        latestVisibleChatMessageMs: entry.latestVisibleChatMessage.map { ConversationTimestamp.milliseconds(of: $0) },
                        isDownloaded: entry.isDownloaded,
                    ))
                }
                self.scanAll()
                self.scheduleFileProviderTitleSnapshot(forceSignal: true)
            }
            let writeGen = files.markLocalInfoPending(identifier)
            let replacedTitle = isAutomatic ? current.title : nil
            // One opened during a switch is written to when that is over, in memory until then. Only one made during it has no file yet.
            if let engine = ConversationSessionManager.shared.cachedSession(for: identifier)?.engine,
               !engine.waitsForSwitch || files.isMadeDuringSwitch(identifier),
               engine.isOpening || (engine.openError == nil && !engine.store.isClosed)
            {
                guard engine.describe(change, iconPicture: picture, writeGeneration: writeGen, replacedTitle: replacedTitle) else {
                    files.clearLocalInfoPending(identifier, ifAtMost: writeGen)
                    return
                }
                applyOptimisticUpdate()
            } else {
                // Apply optimistic sidebar update BEFORE enqueuing off-main migration + store write so a fast failure
                // rollback (`removeOptimistic`) on `DataAreaQueue.conversation` can never race ahead of `files.changed`.
                applyOptimisticUpdate()
                describeConversationOnQueue(
                    change, iconPicture: picture, conversationId: identifier, creation: conversation.creation,
                    packagePath: packagePath, root: root, writeGeneration: writeGen, replacedTitle: replacedTitle,
                )
            }
        }
    }

    private typealias Edit = (conversation: Conversation, change: ConversationInfo, picture: Data?)

    /// What `block` makes of `current`.
    private static func edit(_ current: Conversation, chosenModelId: String?, by block: (inout Conversation) -> Void) -> Edit {
        var edited = current.copy()
        block(&edited)
        if let chosenModelId { edited.update(\.modelId, to: chosenModelId) }
        var change = ConversationInfo()
        var picture: Data?
        change.modelId = chosenModelId
        if edited.title != current.title { change.title = edited.title }
        if edited.icon != current.icon {
            let icon = ConversationIcon.icon(of: edited.icon)
            change.icon = icon.icon
            picture = icon.picture
        }
        if edited.isFavorite != current.isFavorite { change.isFavorite = edited.isFavorite }
        if edited.shouldAutoRename != current.shouldAutoRename { change.autoRename = edited.shouldAutoRename }
        return (edited, change, picture)
    }

    /// An edit between two data areas (`isMovingConversationFiles`): in the held list, where the next edit looks, and stored on this
    /// device at once, for the app may be closed before the switch is over. Then it goes into the file, or waits until a data area
    /// has the conversation. `later` is the whole edit once more: for a conversation made during the switch, which has no file yet.
    func editWhileFilesAreMoved(
        identifier: Conversation.ID, chosenModelId: String? = nil, by block: @escaping (inout Conversation) -> Void, later: @escaping () -> Void,
    ) {
        FDConvSession.onMain { [self] in
            var list = conversations.value
            guard isMovingConversationFiles, let root = dataAreaConversationsRoot(), ConversationIndex.packageProblem(ofRowId: identifier) == nil,
                  !DataAreaMigrationCoordinator.shared.isFailedConversation(identifier),
                  let id = [identifier, identifier.lowercased()].first(where: { list[$0] != nil }), let shown = list[id]
            else { return whenConversationFilesMoved(later) }
            let (edited, change, picture) = Self.edit(shown, chosenModelId: chosenModelId, by: block)
            guard !change.isEmpty else { return }
            list[id] = edited
            conversations.send(list)
            storeEditUntilListed(change, iconPicture: picture, identifier: id, creation: edited.creation, root: root)
            whenConversationFilesMoved { [self] in
                if let path = files.packagePath(for: id), let reconciler = files.activeReconciler {
                    writeStoredEdit(of: id, to: path, with: reconciler)
                } else if conversation(identifier: id) != nil {
                    // Of the old database: its file is made with the edit.
                    later()
                }
            }
        }
    }

    private func writeStoredEdit(of id: Conversation.ID, to path: String, with reconciler: ConversationIndexReconciler) {
        let root = reconciler.area.conversationsURL
        let fileList = files
        DataAreaQueue.conversation(id.lowercased()).enqueue {
            // The list may have been read before the edit was stored.
            let pending = PendingConversationEdits.all(in: PendingConversationEdits.fileURL(root: root))
            DispatchQueue.main.async {
                fileList.refreshPendingEdits(pending)
                ConversationManager.shared.scanAll()
            }
            let package = root.appendingPathComponent(path, isDirectory: true)
            if FDConvStore.packageStatus(of: package) == .notDownloaded { try? reconciler.area.startDownloading(package) }
            reconciler.reconcilePackage(at: package)
        }
    }

    /// A conversation the list lost sight of while a dialog about it was open (iCloud lists it again later), or that was not
    /// downloaded and stayed behind when the data area was switched. Nil for a deleted one.
    private func conversationNotListed(_ identifier: Conversation.ID) -> Conversation? {
        let path = ConversationIndex.packagePath(fromPlaceholderId: identifier)
        guard files.known(identifier) == .unknown, path != nil || ConversationDeletion.isValidMarkerConversationId(identifier) else { return nil }
        // Its path or its id finds it. The time does not matter when it is not known.
        let creation = path.flatMap(ConversationPackage.creationMilliseconds(fromRelativePath:)).map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
        return .inMemory(id: identifier, creation: creation ?? Date())
    }

    private func keepEditOfConversationNotListed(
        _ change: ConversationInfo, iconPicture: Data?, identifier: Conversation.ID, creation: Date, root: URL?,
    ) {
        if let path = ConversationIndex.packagePath(fromPlaceholderId: identifier) {
            return FDConvStore.describe(
                change, iconPicture: iconPicture, conversationId: identifier, creation: creation,
                packagePath: path, root: try root ?? FDConvSession.packageRoot(),
            )
        }
        storeEditUntilListed(change, iconPicture: iconPicture, identifier: identifier, creation: creation, root: root)
    }

    /// The file may not be in this data area at all: written once it is listed, by its id, or by its path while it has none.
    private func storeEditUntilListed(_ change: ConversationInfo, iconPicture: Data?, identifier: Conversation.ID, creation: Date, root: URL?) {
        let path = ConversationIndex.packagePath(fromPlaceholderId: identifier)
        let edit = PendingConversationEdit(
            conversationId: path == nil ? identifier : nil, packagePath: path, creationMs: ConversationTimestamp.milliseconds(of: creation),
            info: change, iconPicture: iconPicture,
        )
        // Now, not on the queue: a switch may be over by then, and the place of `root` not known any more.
        let file = root.map(PendingConversationEdits.fileURL(root:))
        DataAreaQueue.conversation(identifier.lowercased()).enqueue {
            do { try PendingConversationEdits.record(edit, in: file ?? PendingConversationEdits.fileURL(root: FDConvSession.packageRoot())) } catch {
                SyncLog.error("\(SyncLog.name(identifier)) is not in the list, what was changed cannot be stored: \(error.logCode)")
            }
        }
    }

    private func recordPendingEditForNotDownloaded(
        _ change: ConversationInfo,
        iconPicture: Data?,
        edited: Conversation,
        identifier: Conversation.ID,
        packagePath: String?,
        root: URL?,
    ) {
        let lowerId = identifier.lowercased()
        let creationMs = ConversationTimestamp.milliseconds(of: edited.creation)
        let resolvedPath = packagePath ?? ConversationPackage.relativePath(conversationId: lowerId, creationMilliseconds: creationMs)
        let pendingEdit = PendingConversationEdit(
            conversationId: lowerId.hasPrefix(ConversationIndex.placeholderIdPrefix) ? nil : lowerId,
            packagePath: resolvedPath,
            creationMs: creationMs,
            info: change,
            iconPicture: iconPicture,
        )
        if let root {
            let file = PendingConversationEdits.fileURL(root: root)
            do {
                try DataAreaQueue.timingMainThreadWait("record pending edit for conversation \(SyncLog.id(lowerId))") {
                    try PendingConversationEdits.record(pendingEdit, in: file)
                }
            } catch {
                Logger.app.errorFile("[KWWK] cannot record pending edit for not-downloaded conversation \(SyncLog.id(lowerId)): \(error.logCode)")
            }
            DataAreaQueue.conversation(lowerId).enqueue {
                let package = FDConvStore.locatePackage(conversationId: lowerId, creation: edited.creation, indexedPath: resolvedPath, root: root)
                try? DataAreaRegistry.area(containing: package)?.startDownloading(package)
            }
        } else {
            DataAreaQueue.conversation(lowerId).enqueue {
                let resolvedRoot: URL
                do {
                    resolvedRoot = try FDConvSession.packageRoot()
                    try PendingConversationEdits.record(pendingEdit, in: PendingConversationEdits.fileURL(root: resolvedRoot))
                } catch {
                    SyncLog.error("\(SyncLog.name(lowerId)) not downloaded, what was changed while the data area opens cannot be stored: \(error.logCode)")
                    return
                }
                let package = FDConvStore.locatePackage(conversationId: lowerId, creation: edited.creation, indexedPath: resolvedPath, root: resolvedRoot)
                try? DataAreaRegistry.area(containing: package)?.startDownloading(package)
            }
        }
        files.changed(edited, by: change, pendingEdit: pendingEdit)
        scanAll()
        scheduleFileProviderTitleSnapshot(forceSignal: true)
    }

    private static func enqueueStoreDescribe(
        _ change: ConversationInfo,
        iconPicture: Data?,
        conversationId: Conversation.ID,
        creation: Date,
        packagePath: String?,
        root: URL?,
        writeGeneration: Int,
        changedAt: Int64,
        replacedTitle: String?,
        reconciler: ConversationIndexReconciler?,
        fileList: ConversationFileList,
        localModels: [String: String],
    ) {
        FDConvStore.describe(
            change, iconPicture: iconPicture, conversationId: conversationId, creation: creation, packagePath: packagePath,
            root: try root ?? FDConvSession.packageRoot(), storage: legacyDB, localModels: localModels,
            createIfMissing: FDConvSession.mayCreatePackage(conversationId), changedAt: changedAt,
            isAutomatic: replacedTitle != nil, replacedTitle: replacedTitle,
        ) { error in
            guard error == nil, let reconciler, let resolvedRoot = try? root ?? FDConvSession.packageRoot() else {
                fileList.clearLocalInfoPending(conversationId, ifAtMost: writeGeneration)
                return
            }
            let relPath = packagePath ?? ConversationPackage.relativePath(
                conversationId: conversationId, creationMilliseconds: ConversationTimestamp.milliseconds(of: creation),
            )
            let package = FDConvStore.locatePackage(conversationId: conversationId, creation: creation, indexedPath: relPath, root: resolvedRoot)
            if FDConvStore.packageStatus(of: package) == .downloaded {
                // It may not be written: the list takes what the file says.
                if replacedTitle != nil { fileList.clearLocalInfoPending(conversationId, ifAtMost: writeGeneration) }
                reconciler.reconcilePackage(at: package) {
                    fileList.clearLocalInfoPending(conversationId, ifAtMost: writeGeneration)
                }
            } else {
                fileList.clearLocalInfoPending(conversationId, ifAtMost: writeGeneration)
                let pending = PendingConversationEdits.all(in: PendingConversationEdits.fileURL(root: resolvedRoot))
                DispatchQueue.main.async {
                    fileList.refreshPendingEdits(pending)
                    ConversationManager.shared.scanAll()
                }
            }
        }
    }

    private func describeConversationOnQueue(
        _ change: ConversationInfo, iconPicture: Data?, conversationId: Conversation.ID, creation: Date,
        packagePath: String?, root: URL?, writeGeneration: Int, replacedTitle: String?,
    ) {
        let changedAt = ConversationTimestamp.milliseconds(of: Date())
        let reconciler = files.activeReconciler
        let fileList = files
        let localModels = FDConvSession.localModelNames()
        let lowerId = conversationId.lowercased()
        // On-demand verified migration BEFORE writing metadata when the conversation is not yet migrated
        // (step 3, commit 7; Ato Q4 item 3): runs on the same serial conversation queue right ahead of `FDConvStore.describe`.
        if !lowerId.hasPrefix(ConversationIndex.placeholderIdPrefix) {
            DataAreaQueue.conversation(lowerId).enqueue {
                if let resolvedRoot = try? root ?? FDConvSession.packageRoot(),
                   let area = DataAreaRegistry.area(containing: resolvedRoot)
                {
                    let relPath = packagePath ?? ConversationPackage.relativePath(
                        conversationId: lowerId, creationMilliseconds: ConversationTimestamp.milliseconds(of: creation),
                    )
                    let package = FDConvStore.locatePackage(conversationId: lowerId, creation: creation, indexedPath: relPath, root: resolvedRoot)
                    if FDConvStore.packageStatus(of: package) == .missing, FDConvSession.mayCreatePackage(conversationId) {
                        do {
                            let outcome = try DataAreaMigrationCoordinator.shared.ensureConversationMigratedOnQueue(
                                id: conversationId,
                                area: area,
                                legacyReader: legacyDB,
                                localModels: localModels,
                            )
                            if outcome == .deleted || outcome == .readOnly
                                || outcome == .notFoundInLegacyDB && DataAreaMigrationCoordinator.shared.isLeftInOldDatabase(conversationId, for: area)
                            {
                                fileList.clearLocalInfoPending(conversationId, ifAtMost: writeGeneration)
                                fileList.removeOptimistic(conversationId)
                                DispatchQueue.main.async { ConversationManager.shared.scanAll() }
                                return
                            }
                        } catch {
                            fileList.clearLocalInfoPending(conversationId, ifAtMost: writeGeneration)
                            fileList.removeOptimistic(conversationId)
                            DispatchQueue.main.async { ConversationManager.shared.scanAll() }
                            return
                        }
                    }
                }
                Self.enqueueStoreDescribe(
                    change, iconPicture: iconPicture, conversationId: conversationId, creation: creation,
                    packagePath: packagePath, root: root, writeGeneration: writeGeneration, changedAt: changedAt, replacedTitle: replacedTitle,
                    reconciler: reconciler, fileList: fileList, localModels: localModels,
                )
            }
        } else {
            Self.enqueueStoreDescribe(
                change, iconPicture: iconPicture, conversationId: conversationId, creation: creation,
                packagePath: packagePath, root: root, writeGeneration: writeGeneration, changedAt: changedAt, replacedTitle: replacedTitle,
                reconciler: reconciler, fileList: fileList, localModels: localModels,
            )
        }
    }

    /// What the file of an open conversation says now, after another device changed it (`FDConvSession.reload`) or
    /// after an async file write failed and reloaded from disk (`replace: true`).
    func conversationFileDescribed(_ identifier: Conversation.ID, info: ConversationInfo, replace: Bool = false) {
        if files.described(identifier, info: info, replace: replace) {
            scanAll()
            scheduleFileProviderTitleSnapshot(forceSignal: true)
        }
    }

    /// Notifies the active reconciler that a conversation package was written on disk so its index row and FTS rows stay
    /// fresh. When `clearPendingWrites` is true, any pending local metadata write generation captured now is cleared
    /// once the reconciler finishes reading the updated package. `completion` runs then, on any thread.
    func conversationFileWritten(
        _ identifier: Conversation.ID, packageURL: URL, clearPendingWrites: Bool = false, completion: @escaping @Sendable () -> Void = {},
    ) {
        let gen = clearPendingWrites ? files.currentLocalInfoGeneration(identifier) : nil
        guard let reconciler = files.activeReconciler else {
            if let gen { files.clearLocalInfoPending(identifier, ifAtMost: gen) }
            return completion()
        }
        let fileList = files
        let path = FDConvStore.relativePath(ofPackage: packageURL, root: reconciler.area.conversationsURL)
        reconciler.refreshAfterOwnWrite(at: packageURL) {
            if let gen { fileList.clearLocalInfoPending(identifier, ifAtMost: gen) }
            if let path { FilesCopyKeeper.shared.changed(conversations: [path]) }
            completion()
        }
    }

    /// Duplicate in a data area: the copy gets no row. Its file is the original's, with records for what the copy says
    /// that its lines do not (its title "… Copy"), written on the copy's queue after the original's writes
    /// (`FDConvStore.duplicate(conversationId:…)`): the main thread does not wait (step 3, commit 3.5). The copy is in the
    /// list at once, and a session of it opens on its queue after the copy; a copy that fails is taken off the list. While
    /// the data area is being opened (`root` nil) the copy's queue waits there for the folder.
    func duplicateConversationInDataArea(_ source: Conversation, root: URL?) -> FileDuplicate {
        let now = ConversationTimestamp.milliseconds(of: Date())
        let creation = Date(timeIntervalSince1970: TimeInterval(now) / 1000)
        let copy = Conversation.inMemory(id: FDConvStore.newId(), creation: creation)
        copy.update(\.title, to: String(localized: "\(source.title) Copy"))
        copy.update(\.icon, to: source.icon)
        copy.update(\.isFavorite, to: source.isFavorite)
        copy.update(\.shouldAutoRename, to: source.shouldAutoRename)
        copy.update(\.modelId, to: source.modelId)
        let icon = ConversationIcon.icon(of: copy.icon)
        let wanted = ConversationInfo(title: copy.title, icon: icon.icon, isFavorite: copy.isFavorite, autoRename: copy.shouldAutoRename)
        let sourceId = source.id
        let sourceLowerId = sourceId.lowercased()
        let sourceCreation = source.creation
        let sourcePath = files.packagePath(for: sourceId)
        let localModels = FDConvSession.localModelNames()
        let copyId = copy.id
        FDConvSession.beginDuplicate(copyId)
        let relPath = ConversationPackage.relativePath(conversationId: copyId, creationMilliseconds: now)
        let reconciler = files.activeReconciler
        // Convert an unmigrated legacy source conversation on its serial queue BEFORE `FDConvStore.duplicate` reads
        // it on that same queue (step 3, commit 7.1; Ato 5824 H4). Zero main-thread I/O, zero `Objects.db` writes.
        if !sourceLowerId.hasPrefix(ConversationIndex.placeholderIdPrefix) {
            DataAreaQueue.conversation(sourceLowerId).enqueue {
                guard let resolvedRoot = try? root ?? FDConvSession.packageRoot(),
                      let area = DataAreaRegistry.area(containing: resolvedRoot)
                else { return }
                let sourcePkg = FDConvStore.locatePackage(
                    conversationId: sourceLowerId, creation: sourceCreation, indexedPath: sourcePath, root: resolvedRoot,
                )
                guard FDConvStore.packageStatus(of: sourcePkg) == .missing, FDConvSession.mayCreatePackage(sourceId) else { return }
                _ = try? DataAreaMigrationCoordinator.shared.ensureConversationMigratedOnQueue(
                    id: sourceId,
                    area: area,
                    legacyReader: legacyDB,
                    localModels: localModels,
                )
            }
        }
        FDConvStore.duplicate(
            conversationId: sourceId, creation: sourceCreation, packagePath: sourcePath, root: try root ?? FDConvSession.packageRoot(), as: copyId, copyCreation: creation, wanted: wanted,
            iconPicture: icon.picture,
        ) { result in
            switch result {
            case let .success(package?):
                FDConvSession.finishDuplicate(copyId, succeeded: true)
                Logger.app.infoFile("[KWWK] duplicated \(SyncLog.id(sourceId)) as \(copyId) in \(SyncLog.package(package))")
                reconciler?.reconcilePackage(at: package)
            case .success(nil):
                FDConvSession.finishDuplicate(copyId, succeeded: false)
                Logger.app.errorFile("[KWWK] cannot copy the file of \(SyncLog.id(sourceId)): it has none")
                DispatchQueue.main.async { ConversationManager.shared.duplicateFailed(copyId, creation: creation) }
            case let .failure(error):
                FDConvSession.finishDuplicate(copyId, succeeded: false)
                Logger.app.errorFile("[KWWK] cannot copy the file of \(SyncLog.id(sourceId)): \(error.logCode)")
                DispatchQueue.main.async { ConversationManager.shared.duplicateFailed(copyId, creation: creation) }
            }
        }
        files.made(copy, info: wanted, packagePath: relPath)
        scanAll()
        scheduleFileProviderTitleSnapshot(forceSignal: true)
        return .copied(copy.id)
    }

    /// A copy whose file could not be made (Duplicate, in a data area): off the list, its session closed and any send
    /// cancelled, and any stray package removed on its queue (step 3, commit 3.6; Ato 5757 H2).
    func duplicateFailed(_ copyId: Conversation.ID, creation: Date) {
        let id = copyId.lowercased()
        files.removeOptimistic(copyId)
        files.activeReconciler?.removeOptimistic(id: copyId, recordDeletedMarker: false)
        if let session = ConversationSessionManager.shared.cachedSession(for: copyId) {
            session.engine?.close()
            session.cancelCurrentTask {}
        }
        ConversationSessionManager.shared.invalidateSession(for: copyId)
        scanAll()
        DataAreaQueue.conversation(id).enqueue {
            if let root = try? FDConvSession.packageRoot() {
                let package = FDConvStore.packageURL(conversationId: id, creation: creation, root: root)
                if FileManager.default.fileExists(atPath: package.path) {
                    try? DataAreaFiles.remove(package)
                    Self.removeEmptyDateFolders(around: package, root: root)
                }
            }
            FDConvSession.clearDuplicateState(id)
        }
    }

    private static func removeEmptyDateFolders(around package: URL, root: URL) {
        let top = root.standardizedFileURL.path + "/"
        var parent = package.standardizedFileURL.deletingLastPathComponent()
        while parent.path.hasPrefix(top) {
            let status: Int32? = try? DataAreaFiles.writing(parent, options: .forDeleting) { rmdir($0.path) }
            guard status == 0 else { break }
            parent = parent.deletingLastPathComponent()
        }
    }

    /// Delete in a data area (step 3): the conversation goes on this device's list of deletions, then (on its
    /// queue, without the main thread waiting) its deletion marker is written, its package removed and the entry taken
    /// off the list (`ConversationDeletion.delete`); the launch finishes a delete that stopped half-way. No row is marked:
    /// the marker says it is deleted, here and on every device. A send still running is stopped with the file closed
    /// first, as on step 2's path.
    /// `deletedInFilesAt`: when it was deleted in Files. `FilesRequestRunner` has carried that out in the data area, and only
    /// the app's own list and what it has open are left.
    func deleteConversationInDataArea(
        identifier: Conversation.ID, session: ConversationSession?, package: URL?, root: URL, deletedInFilesAt: Int64? = nil,
    ) {
        let id = identifier.lowercased()
        let isPlaceholder = id.hasPrefix(ConversationIndex.placeholderIdPrefix)
        let list = FDConvSession.pendingDeletionsURL(root: root)
        let path = package.flatMap { FDConvStore.relativePath(ofPackage: $0, root: root) }
            ?? files.packagePath(for: identifier)
            ?? ConversationIndex.packagePath(fromPlaceholderId: id)
            ?? ""
        let deletedAt = deletedInFilesAt ?? ConversationTimestamp.milliseconds(of: Date())
        let pendingEntry = FDConvStore.PendingDeletion(conversationId: id, package: path, marked: true, deletedAt: deletedAt)
        // On the main thread, before anything else (step 3, commit 3.5): a small local file (`Local/`, never in the data
        // area nor coordinated, so iCloud never holds it), written first so an app killed right after the tap still
        // finishes the delete at the next launch, even while the conversation's queue is busy with a slow file. Timed: a
        // write that takes longer than 100 ms is logged.
        if deletedInFilesAt == nil {
            do {
                try DataAreaQueue.timingMainThreadWait("list conversation \(SyncLog.id(id)) for deletion") {
                    // The edits waiting for its package stay until the marker is written (`ConversationDeletion.delete`).
                    try FDConvStore.addPendingDeletion(pendingEntry, in: list)
                }
            } catch {
                Logger.app.errorFile("[KWWK] cannot list conversation \(SyncLog.id(identifier)) for deletion, its marker decides: \(error.logCode)")
            }
        }
        session?.engine?.close()
        session?.cancelCurrentTask {}
        let reconciler = files.activeReconciler
        if isPlaceholder {
            // Never write a `Deleted/` marker with a `fdconv-pending:` placeholder id (Ato 5768 H1): keep hidden in
            // list and index, request download of the package, and once downloaded read the real UUID from its header,
            // write `Deleted/<realUUID>` with the original `deletedAt`, and delete the package.
            files.deleted(id, packagePath: path.isEmpty ? nil : path, deletedAt: deletedAt)
            reconciler?.removeOptimistic(id: id, recordDeletedMarker: false)
            DataAreaQueue.conversation(id).enqueue {
                if case let .completed(realId, _) = ConversationDeletion.completePendingPlaceholderDeletion(pendingEntry, root: root) {
                    reconciler?.removeOptimistic(id: realId, recordDeletedMarker: true)
                    reconciler?.scanner.triggerScan()
                }
            }
        } else {
            if deletedInFilesAt == nil {
                DataAreaQueue.conversation(id).enqueue {
                    do {
                        let effectiveDeletedAt = max(deletedAt, ConversationTimestamp.milliseconds(of: Date()))
                        try ConversationDeletion.delete(conversationId: id, package: package, root: root, deletedAt: effectiveDeletedAt)
                        Logger.app.infoFile("[KWWK] deleted conversation \(id): marker written, file removed")
                    } catch {
                        Logger.app.errorFile("[KWWK] cannot finish the delete of conversation \(id), the next launch does: \(error.logCode)")
                    }
                }
            }
            files.deleted(id, packagePath: path.isEmpty ? nil : path, deletedAt: deletedAt)
            reconciler?.removeOptimistic(id: id, recordDeletedMarker: true)
        }
        // Never mutate `Objects.db` (including `ConversationSummary`) when deleting inside a 6.0 data area (table 5).
        DataAreaMigrationCoordinator.shared.clearFailedItem(kind: .conversation, id: id)
        setRichEditorObject(identifier: identifier, nil)
        scanAll()
        scheduleFileProviderTitleSnapshot(forceSignal: true)
        FilesCopyKeeper.shared.changed()
        ConversationSessionManager.shared.invalidateSession(for: identifier)
    }

    // MARK: File Provider Cross-Process Bridge

    /// Injectable App Group container lookup for `titles.json` publication (defaults to `FileProviderBridgeContract.appGroupContainerURL()`).
    static var fileProviderContainerURLProvider: @Sendable () -> URL? {
        get { FileProviderConversationBridge.shared.containerURLProvider }
        set { FileProviderConversationBridge.shared.containerURLProvider = newValue }
    }

    /// Debounce interval before writing `titles.json` off-main (defaults to 250 ms; adjustable in tests).
    static var fileProviderTitleDebounceInterval: DispatchTimeInterval {
        get { FileProviderConversationBridge.shared.debounceInterval }
        set { FileProviderConversationBridge.shared.debounceInterval = newValue }
    }

    /// Installs the `FileProviderDarwinNotify` observer once so external edits/renames/deletes/imports performed in
    /// the Files app immediately trigger an incremental stat-only delta reconciliation pass with zero full rebuild.
    func ensureFileProviderDarwinObserverInstalled(
        name: String = FileProviderBridgeContract.darwinDidChangeNotificationName,
    ) {
        FileProviderConversationBridge.shared.ensureObserverInstalled(name: name) { [weak self] in
            self?.handleFileProviderExternalChange()
        }
    }

    /// Replaces the active Darwin notification observer (tests).
    func reinstallFileProviderDarwinObserverForTesting(name: String) {
        FileProviderConversationBridge.shared.reinstallObserver(name: name) { [weak self] in
            self?.handleFileProviderExternalChange()
        }
    }

    /// Resets bridge test hooks and cancels pending debounced writes (tests).
    static func resetFileProviderBridgeForTesting() {
        FileProviderConversationBridge.shared.resetForTesting()
    }

    static func finishFileProviderTitles() async {
        await FileProviderConversationBridge.shared.finishNow()
    }

    static func removeFileProviderTitles(containerURL: URL) {
        FileProviderConversationBridge.shared.removeSnapshot(containerURL: containerURL)
    }

    /// Waits for any queued off-main `titles.json` write to finish (tests).
    static func drainFileProviderTitleWritesForTesting() async {
        await FileProviderConversationBridge.shared.drainForTesting()
    }

    /// Schedules a debounced (~250 ms) off-main atomic write of `FileProviderTitleSnapshot` (`titles.json`) to the
    /// shared App Group state directory and signals `SharedFilesDomain` on iOS.
    func scheduleFileProviderTitleSnapshot(forceSignal: Bool = false) {
        let areaRootPath = activeDataAreaForConversations()?.rootURL.standardizedFileURL.path
        FileProviderConversationBridge.shared.scheduleSnapshot(
            files: files,
            areaRootPath: areaRootPath,
            forceSignal: forceSignal,
            isPaced: DataAreaMigrationCoordinator.shared.isMovingInFront,
        )
    }

    /// Handles a Darwin notification from `FlowDownFileProvider`. In iCloud the extension changes nothing itself: it leaves
    /// requests, and `FilesRequestRunner` tells of each it carries out. On local data it writes the files, so an incremental,
    /// stat-only pass looks for what changed.
    func handleFileProviderExternalChange() {
        Logger.app.infoFile("[FileProvider] external change notification received")
        FilesRequestRunner.shared.wake()
        guard files.activeReconciler?.area.kind != .iCloud else { return }
        checkForMissedConversationChanges()
    }
}

/// Manages debounced off-main publication of `titles.json` and cross-process Darwin notification observation for
/// `ConversationManager`.
private final class FileProviderConversationBridge: @unchecked Sendable {
    static let shared = FileProviderConversationBridge()

    private struct State {
        var containerURLProvider: @Sendable () -> URL? = { FileProviderBridgeContract.appGroupContainerURL() }
        var debounceInterval: DispatchTimeInterval = .milliseconds(250)
        /// The least time between two writes while a migration changes title after title.
        var pacedInterval: TimeInterval = 5
        var pendingWork: DispatchWorkItem?
        var pendingDue: DispatchTime?
        var lastWrite: DispatchTime?
        var pendingForceSignal = false
        var lastWrittenAreaPath: String?
        var lastWrittenEntries: [String: FileProviderConversationTitleEntry]?
        var darwinObserver: FileProviderDarwinNotify.Observer?
    }

    private let queue = DispatchQueue(label: "wiki.qaq.flowdown.fileprovider.titles", qos: .utility)
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    private init() {}

    var containerURLProvider: @Sendable () -> URL? {
        get { state.withLockUnchecked { $0.containerURLProvider } }
        set {
            state.withLockUnchecked { s in
                s.containerURLProvider = newValue
                s.lastWrittenAreaPath = nil
                s.lastWrittenEntries = nil
            }
        }
    }

    var debounceInterval: DispatchTimeInterval {
        get { state.withLockUnchecked { $0.debounceInterval } }
        set { state.withLockUnchecked { $0.debounceInterval = newValue } }
    }

    func ensureObserverInstalled(name: String, handler: @escaping @Sendable () -> Void) {
        state.withLockUnchecked { s in
            guard s.darwinObserver == nil else { return }
            s.darwinObserver = FileProviderDarwinNotify.Observer(name: name, handler: handler)
        }
    }

    func reinstallObserver(name: String, handler: @escaping @Sendable () -> Void) {
        let old = state.withLockUnchecked { s -> FileProviderDarwinNotify.Observer? in
            let previous = s.darwinObserver
            s.darwinObserver = FileProviderDarwinNotify.Observer(name: name, handler: handler)
            return previous
        }
        old?.invalidate()
    }

    func resetForTesting() {
        let (oldWork, oldObserver) = state.withLockUnchecked { s -> (DispatchWorkItem?, FileProviderDarwinNotify.Observer?) in
            let work = s.pendingWork
            s.pendingWork = nil
            s.pendingForceSignal = false
            s.containerURLProvider = { FileProviderBridgeContract.appGroupContainerURL() }
            s.debounceInterval = .milliseconds(250)
            s.lastWrittenAreaPath = nil
            s.lastWrittenEntries = nil
            let obs = s.darwinObserver
            s.darwinObserver = nil
            return (work, obs)
        }
        oldWork?.cancel()
        oldObserver?.invalidate()
    }

    func drainForTesting() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    /// The data is wiped: the titles go now, and are written again whatever they are.
    func removeSnapshot(containerURL: URL) {
        state.withLockUnchecked { s in
            s.pendingWork?.cancel()
            s.pendingWork = nil
            s.lastWrittenAreaPath = nil
            s.lastWrittenEntries = nil
        }
        // After one that is being written.
        queue.sync { try? FileManager.default.removeItem(at: FileProviderBridgeContract.conversationTitlesURL(containerURL: containerURL)) }
    }

    /// Writes what is waiting now.
    func finishNow() async {
        let work = state.withLockUnchecked { $0.pendingWork }
        await withCheckedContinuation { continuation in
            queue.async {
                // Done already when it was performed, or cancelled for a later one.
                if let work, !work.isCancelled {
                    work.perform()
                    work.cancel()
                }
                continuation.resume()
            }
        }
    }

    func scheduleSnapshot(files: ConversationFileList, areaRootPath: String?, forceSignal: Bool, isPaced: Bool) {
        let work = DispatchWorkItem { [weak self] in
            self?.writeSnapshotOnQueue(files: files, areaRootPath: areaRootPath)
        }
        let (previous, due) = state.withLockUnchecked { s -> (DispatchWorkItem?, DispatchTime) in
            if forceSignal { s.pendingForceSignal = true }
            var due = DispatchTime.now() + s.debounceInterval
            if isPaced {
                // One that waits is not put off by what follows: that goes on until the migration is over.
                if s.pendingWork != nil, let pendingDue = s.pendingDue { due = pendingDue }
                else if let lastWrite = s.lastWrite { due = max(due, lastWrite + s.pacedInterval) }
            }
            let old = s.pendingWork
            (s.pendingWork, s.pendingDue) = (work, due)
            return (old, due)
        }
        previous?.cancel()
        queue.asyncAfter(deadline: due, execute: work)
        #if !targetEnvironment(macCatalyst)
            FilesSignals.shared.expectChange()
        #endif
    }

    private func writeSnapshotOnQueue(files: ConversationFileList, areaRootPath: String?) {
        let (provider, forceSignal) = state.withLockUnchecked { s -> (@Sendable () -> URL?, Bool) in
            s.pendingWork = nil
            s.lastWrite = .now()
            let signal = s.pendingForceSignal
            s.pendingForceSignal = false
            return (s.containerURLProvider, signal)
        }
        guard files.isDataAreaInUse else { return }

        let describedEntries = files.allDescribedEntries()
        var entries: [String: FileProviderConversationTitleEntry] = [:]
        entries.reserveCapacity(describedEntries.count)
        let fallbackTitle = String(localized: "Conversation")
        for described in describedEntries {
            guard let relPath = described.packagePath, !relPath.isEmpty else { continue }
            let resolvedTitle: String
            var isDate = false
            if let explicit = described.info.title, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolvedTitle = explicit
            } else if described.isDownloaded {
                resolvedTitle = fallbackTitle
            } else {
                // As the app's own list shows it.
                resolvedTitle = ConversationFileList.placeholderDateTitle(for: described.creation)
                isDate = true
            }
            entries[relPath] = FileProviderConversationTitleEntry(
                id: described.id,
                title: resolvedTitle,
                isDate: isDate,
                creationMs: ConversationTimestamp.milliseconds(of: described.creation),
                modifiedMs: ConversationTimestamp.milliseconds(of: described.lastActivity),
            )
        }

        let written = state.withLockUnchecked { $0.lastWrittenAreaPath == areaRootPath ? $0.lastWrittenEntries : nil }
        let changed = written != entries

        if changed, let containerURL = provider() {
            let titlesURL = FileProviderBridgeContract.conversationTitlesURL(containerURL: containerURL)
            let snapshot = FileProviderTitleSnapshot(
                version: FileProviderTitleSnapshot.currentVersion,
                updatedAtMs: ConversationTimestamp.milliseconds(of: Date()),
                entries: entries,
            )
            do {
                try snapshot.write(to: titlesURL)
                state.withLockUnchecked { s in
                    s.lastWrittenAreaPath = areaRootPath
                    s.lastWrittenEntries = entries
                }
            } catch {
                Logger.app.errorFile("[FileProvider] cannot write titles.json: \(error.logCode)")
            }
        }

        if changed || forceSignal {
            #if !targetEnvironment(macCatalyst)
                if let written {
                    let paths = Set(entries.keys).union(written.keys).filter { entries[$0] != written[$0] }
                    SharedFilesDomain.signalChanges(inConversations: paths)
                } else {
                    SharedFilesDomain.signalChanges()
                }
            #endif
        }
    }
}
