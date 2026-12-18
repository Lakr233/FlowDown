import Foundation
import os
import Storage
import UIKit

/// An emoji icon (step 3): the conversation list shows a conversation's icon as a picture (`Conversation.icon`), and the
/// file keeps an emoji as the character (`flowdown.meta` `iconEmoji`), not a picture. The places that set an
/// emoji icon draw it here, which notes the emoji the picture was drawn from, so the change is written as the emoji.
enum ConversationIcon {
    private static let drawn = OSAllocatedUnfairLock<[Data: String]>(initialState: [:])

    /// The picture of an emoji icon, as `Conversation.icon` holds it (drawn as before step 3).
    static func data(emoji: String) -> Data {
        let data = emoji.textToImage(size: 128)?.pngData() ?? .init()
        if !data.isEmpty { drawn.withLock { $0[data] = emoji } }
        return data
    }

    /// The emoji `data` was drawn from (`data(emoji:)`), if it was.
    static func emoji(of data: Data) -> String? { drawn.withLock { $0[data] } }

    /// What the file says for the icon the list holds as `data`: removed when empty, the emoji it was drawn from, or a
    /// picture of the package (named by its content) with its bytes.
    static func icon(of data: Data) -> (icon: ConversationInfo.Icon, picture: Data?) {
        if data.isEmpty { return (.removed, nil) }
        if let emoji = emoji(of: data) { return (.emoji(emoji), nil) }
        let name = ConversationAttachmentFile.fileName(for: data, type: ConversationAttachmentFile.detectType(data))
        return (.attachment(name), data)
    }

    /// Resolves icon bytes for display from `ConversationInfo.Icon` and optional cached attachment bytes.
    static func resolvedData(for icon: ConversationInfo.Icon?, cachedAttachmentData: Data?) -> Data? {
        switch icon {
        case let .emoji(emoji)?: data(emoji: emoji)
        case .attachment?: cachedAttachmentData
        case .removed?, nil: nil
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
/// - With `KWWKPathSwitch` off, none of this is in use and the database rows pass through unchanged.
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
        /// The conversation as the list shows it when the database has no row for it (kept stable across refreshes).
        var conversation: Conversation?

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
            self.conversation = conversation
        }

        init(indexEntry entry: ConversationIndexEntry, existingConversation: Conversation? = nil) {
            id = entry.originalId
            creation = entry.creationDate
            info = entry.info
            iconData = ConversationIcon.resolvedData(for: entry.icon, cachedAttachmentData: entry.iconData)
            packagePath = entry.packagePath
            isDownloaded = entry.isDownloaded
            lastActivity = entry.lastActivityDate
            lastMessagePreview = entry.lastMessagePreview
            rowCount = entry.rowCount
            hasChatMessages = entry.hasChatMessages
            conversation = existingConversation
        }
    }

    private enum LaunchState { case none, listing, listed }

    private let lock = NSLock()
    /// By lowercased id.
    private var entries: [String: Described] = [:]
    /// Conversations with a deletion marker or deleted locally during this launch, by lowercased id.
    private var deletedIds: Set<String> = []
    /// Conversations created locally whose package may not be discovered by a concurrent background scan yet.
    private var optimisticCreatedIds: Set<String> = []
    /// Conversations with an in-flight local metadata write (create/edit) that has not yet been re-indexed from disk,
    /// keyed by lowercased id -> monotonic write generation, so stale background scans never clobber newer local edits.
    private var localInfoGeneration: [String: Int] = [:]
    private var nextLocalInfoGeneration = 0
    /// Cached snapshot of `Local/pending-info-edits.json` overlaid onto not-downloaded conversations.
    private var pendingEdits: [PendingConversationEdit] = []
    private var inUse = false
    private var launch = LaunchState.none
    private var waiting: [() -> Void] = []
    private var generation = 0
    private var reconciler: ConversationIndexReconciler?
    private var index: ConversationIndex?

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

    /// The rows with what the index/files say over them (title, icon, favourite, auto-rename), the row-less indexed
    /// conversations added, and those with a deletion marker left out, newest first. Passes rows through unchanged when
    /// the switch is off or no data area is in use.
    func merging(rows: [Conversation]) -> [Conversation] {
        guard ConversationSessionManager.usesConversationFile() else { return rows }
        return lock.withLock {
            guard inUse else { return rows }
            var result: [Conversation] = []
            var seen: Set<String> = []
            for row in rows {
                let key = row.id.lowercased()
                seen.insert(key)
                guard !deletedIds.contains(key) else { continue }
                if let described = entries[key] {
                    let effective = Self.applyingPendingEdit(pendingEdits, to: described)
                    Self.apply(effective, to: row, preserveExistingTitleWhenUnset: true)
                } else if let pending = Self.matchingPendingEdit(pendingEdits, id: key, packagePath: nil) {
                    Self.applyPendingEditFields(pending, to: row)
                }
                result.append(row)
            }
            for key in entries.keys.sorted() where !seen.contains(key) && !deletedIds.contains(key) {
                guard var described = entries[key] else { continue }
                let effective = Self.applyingPendingEdit(pendingEdits, to: described)
                if described.conversation == nil {
                    let conversation = Conversation.inMemory(id: described.id, creation: described.creation)
                    described.conversation = conversation
                    entries[key] = described
                }
                guard let conversation = described.conversation else { continue }
                Self.apply(effective, to: conversation, preserveExistingTitleWhenUnset: false)
                result.append(conversation)
            }
            return result.sorted { $0.creation != $1.creation ? $0.creation > $1.creation : $0.id < $1.id }
        }
    }

    private static func matchingPendingEdit(_ pendingEdits: [PendingConversationEdit], id: String, packagePath: String?) -> PendingConversationEdit? {
        guard !pendingEdits.isEmpty else { return nil }
        return pendingEdits.first { $0.matches(conversationId: id, packagePath: packagePath) }
    }

    private static func applyingPendingEdit(_ pendingEdits: [PendingConversationEdit], to described: Described) -> Described {
        guard let pending = matchingPendingEdit(pendingEdits, id: described.id.lowercased(), packagePath: described.packagePath) else {
            return described
        }
        var copy = described
        copy.info = copy.info.applying(pending.info)
        if let icon = pending.icon {
            copy.iconData = ConversationIcon.resolvedData(for: icon, cachedAttachmentData: pending.iconPicture)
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
    }

    private static func applyPendingEditFields(_ pending: PendingConversationEdit, to conversation: Conversation) {
        if let title = pending.title { conversation.update(\.title, to: title) }
        if let icon = pending.icon {
            conversation.update(\.icon, to: ConversationIcon.resolvedData(for: icon, cachedAttachmentData: pending.iconPicture) ?? .init())
        }
        if let isFavorite = pending.isFavorite { conversation.update(\.isFavorite, to: isFavorite) }
        if let autoRename = pending.autoRename { conversation.update(\.shouldAutoRename, to: autoRename) }
    }

    /// A conversation made locally, with no DB row, and what its file will say.
    func made(_ conversation: Conversation, info: ConversationInfo, packagePath: String? = nil, hasChatMessages: Bool? = nil) {
        lock.withLock {
            let key = conversation.id.lowercased()
            let relPath = packagePath ?? ConversationPackage.relativePath(
                conversationId: key,
                creationMilliseconds: ConversationTimestamp.milliseconds(of: conversation.creation),
            )
            deletedIds.remove(key)
            optimisticCreatedIds.insert(key)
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
        lock.withLock {
            let key = id.lowercased()
            if replace { localInfoGeneration.removeValue(forKey: key) }
            guard inUse, var described = entries[key] else { return false }
            guard replace || described.info != info else { return false }
            if info.icon != described.info.icon || replace {
                switch info.icon {
                case let .emoji(emoji)?: described.iconData = ConversationIcon.data(emoji: emoji)
                case .removed?, nil: described.iconData = nil
                case .attachment?: break
                }
            }
            described.info = info
            entries[key] = described
            return true
        }
    }

    /// What the list knows of a conversation from the index/files: deleted (a marker), there (indexed or created), or
    /// unknown (fall back to the database rows; always unknown when the switch is off or no data area is in use).
    enum Known { case deleted, described, unknown }

    func known(_ id: String) -> Known {
        guard ConversationSessionManager.usesConversationFile() else { return .unknown }
        return lock.withLock {
            let key = id.lowercased()
            guard inUse else { return .unknown }
            if deletedIds.contains(key) { return .deleted }
            if entries[key] != nil { return .described }
            if let index, (try? index.entry(id: key)) != nil { return .described }
            return .unknown
        }
    }

    /// Thread-safe lookup of a data-area conversation by id (case-insensitive; used by `ScriptConversationAPI`,
    /// Shortcuts, and `ConversationManager.conversation(identifier:)`). Returns nil if deleted or not indexed.
    func conversation(for id: String) -> Conversation? {
        guard ConversationSessionManager.usesConversationFile() else { return nil }
        return lock.withLock {
            let key = id.lowercased()
            guard inUse, !deletedIds.contains(key) else { return nil }
            let described: Described
            if let cached = entries[key] {
                described = cached
            } else if let index, let row = try? index.entry(id: key) {
                described = Described(indexEntry: row)
            } else {
                return nil
            }
            let effective = Self.applyingPendingEdit(pendingEdits, to: described)
            let result = Conversation.inMemory(id: described.id, creation: described.creation)
            Self.apply(effective, to: result, preserveExistingTitleWhenUnset: false)
            return result
        }
    }

    /// Whether the conversation's package is currently not downloaded from iCloud.
    func isDownloading(_ id: String) -> Bool {
        guard ConversationSessionManager.usesConversationFile() else { return false }
        return lock.withLock {
            guard inUse, let described = entries[id.lowercased()] else { return false }
            return !described.isDownloaded
        }
    }

    /// Whether the conversation has a real title (from its file, index, or a local pending edit) rather than a
    /// date-only placeholder while downloading.
    func hasKnownTitle(_ id: String) -> Bool {
        guard ConversationSessionManager.usesConversationFile() else { return true }
        return lock.withLock {
            let key = id.lowercased()
            guard inUse, let described = entries[key] else { return true }
            let effective = Self.applyingPendingEdit(pendingEdits, to: described)
            return effective.info.title != nil || described.isDownloaded
        }
    }

    /// Cached index entry metadata for `id`, if present (zero disk I/O).
    func entry(for id: String) -> Described? {
        guard ConversationSessionManager.usesConversationFile() else { return nil }
        return lock.withLock {
            guard inUse else { return nil }
            let key = id.lowercased()
            guard !deletedIds.contains(key) else { return nil }
            return entries[key]
        }
    }

    /// Known relative package path for `id` (from the index or a `fdconv-pending:` placeholder id).
    func packagePath(for id: String) -> String? {
        if let fromPlaceholder = ConversationIndex.packagePath(fromPlaceholderId: id) { return fromPlaceholder }
        guard ConversationSessionManager.usesConversationFile() else { return nil }
        return lock.withLock {
            guard inUse else { return nil }
            return entries[id.lowercased()]?.packagePath
        }
    }

    /// Last-message preview from the index for `id`. `found == false` means the conversation is not in the index (caller
    /// falls back to pre-6.0 database rows).
    func lastMessagePreview(for id: String) -> (found: Bool, preview: String?) {
        guard ConversationSessionManager.usesConversationFile() else { return (false, nil) }
        return lock.withLock {
            let key = id.lowercased()
            guard inUse, let described = entries[key] else { return (false, nil) }
            if let preview = described.lastMessagePreview { return (true, preview) }
            if !described.isDownloaded { return (true, String(localized: "Downloading from iCloud")) }
            return (true, nil)
        }
    }

    /// A conversation deleted locally: left out from now on and cleared from any pending local edits.
    func deleted(_ id: String) {
        lock.withLock {
            let key = id.lowercased()
            let path = entries[key]?.packagePath
            deletedIds.insert(key)
            optimisticCreatedIds.remove(key)
            localInfoGeneration.removeValue(forKey: key)
            entries[key] = nil
            pendingEdits.removeAll { $0.matches(conversationId: key, packagePath: path) }
            inUse = true
        }
    }

    /// Stops any active reconciler/index and resets all list state: tests end with it so a test's data area leaves
    /// nothing in the list of the next one. What waited for a listing runs on the main thread.
    func reset() {
        let (waiters, oldReconciler, oldIndex): ([() -> Void], ConversationIndexReconciler?, ConversationIndex?) = lock.withLock {
            generation += 1
            entries.removeAll()
            deletedIds.removeAll()
            optimisticCreatedIds.removeAll()
            localInfoGeneration.removeAll()
            pendingEdits.removeAll()
            inUse = false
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
    func resetAndStopReconciler() async {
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
        reset()
    }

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

    /// Attaches the data area's reconciler and index if `token` is still current. Returns false when superseded.
    @discardableResult
    func attach(reconciler newReconciler: ConversationIndexReconciler, index newIndex: ConversationIndex, generation token: Int) -> Bool {
        let (accepted, previousReconciler, previousIndex): (Bool, ConversationIndexReconciler?, ConversationIndex?) = lock.withLock {
            guard generation == token else { return (false, nil, nil) }
            let oldR = reconciler
            let oldI = index
            reconciler = newReconciler
            index = newIndex
            return (true, oldR, oldI)
        }
        if !accepted {
            newReconciler.stop()
            newIndex.close()
            return false
        }
        previousReconciler?.stop()
        previousIndex?.close()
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
        generation token: Int? = nil,
        beforeNotifying: () -> Void = {},
    ) {
        let waiters: [() -> Void] = lock.withLock {
            if let token, generation != token { return [] }
            if let found {
                mergeReconciledLocked(found, deletedIds: markers, pendingEdits: edits)
                inUse = true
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

    /// Applies a live reconciler update (foreign package added/changed, download finished, deletion marker added).
    func applyReconciled(
        indexEntries found: [ConversationIndexEntry],
        deletedIds markers: Set<String> = [],
        pendingEdits edits: [PendingConversationEdit],
        generation token: Int? = nil,
    ) -> Bool {
        lock.withLock {
            if let token, generation != token { return false }
            mergeReconciledLocked(found, deletedIds: markers, pendingEdits: edits)
            inUse = true
            return true
        }
    }

    private func mergeReconciledLocked(_ found: [ConversationIndexEntry], deletedIds markers: Set<String>, pendingEdits edits: [PendingConversationEdit]) {
        pendingEdits = edits
        deletedIds.formUnion(markers)
        var next: [String: Described] = [:]
        var foundIds: Set<String> = []
        for entry in found {
            let key = entry.id.lowercased()
            foundIds.insert(key)
            guard !deletedIds.contains(key) else { continue }
            let existing = entries[key]
            var described = Described(indexEntry: entry, existingConversation: existing?.conversation)
            // Keep locally edited metadata while a local create/edit write is still being flushed and re-indexed so an
            // earlier background scan never clobbers a newer local edit.
            if localInfoGeneration[key] != nil, let existing {
                described.info = existing.info
                described.iconData = existing.iconData
            } else if described.info.icon == existing?.info.icon, let cachedIcon = existing?.iconData {
                // Keep locally known icon bytes when the icon did not change to avoid redrawing emojis on every refresh.
                described.iconData = cachedIcon
            }
            next[key] = described
            optimisticCreatedIds.remove(key)
        }
        // Keep conversations just created on this device whose package write has not yet been picked up by a scan.
        for key in optimisticCreatedIds where !foundIds.contains(key) && !deletedIds.contains(key) {
            if let kept = entries[key] { next[key] = kept }
        }
        entries = next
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
    /// The folder of conversations when it is a data area's (the switch on, step 3): conversations there keep their info
    /// in their files, a new one gets no row, and a delete writes a deletion marker. Nil otherwise (switch off, or a
    /// folder that is no data area's: step 2's rules), and while the data area is being opened (`isOpeningDataArea`):
    /// the main thread never waits for that (step 3, commit 3.5).
    func dataAreaConversationsRoot() -> URL? {
        guard ConversationSessionManager.usesConversationFile(), let root = FDConvSession.packageRootWithoutWaiting(), DataAreaRegistry.area(containing: root) != nil else { return nil }
        return root
    }

    /// The data area is being opened (the launch, step 3, commit 3.5): with the switch on, the folder of conversations is
    /// the data area's once it is open. A conversation made or changed meanwhile goes by the data area's rules, its file
    /// written on its queue, which waits there for the folder (`FDConvStore.describe`).
    var isOpeningDataArea: Bool {
        ConversationSessionManager.usesConversationFile() && FDConvSession.rootState() == .opening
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
        DispatchQueue.global(qos: .utility).async {
            do { try prepare() } catch {
                Logger.app.errorFile("[DataArea] cannot open the data area: \(error)")
            }
            guard shared.files.isCurrentGeneration(token) else { return }
            guard let root = try? FDConvSession.packageRoot(), let area = DataAreaRegistry.area(containing: root) else {
                FDConvSession.removeDeletedPackages()
                DispatchQueue.main.async {
                    shared.files.adopt(indexEntries: nil, pendingEdits: [], generation: token) { shared.scanAll() }
                }
                return
            }

            let indexURL = ConversationIndex.defaultFileURL(for: area)
            let pendingFile = PendingConversationEdits.fileURL(root: root)
            let index: ConversationIndex
            do {
                index = try ConversationIndex(fileURL: indexURL, rootIdentity: area.identity)
            } catch {
                Logger.app.errorFile("[Index] cannot open conversation index at \(indexURL.path): \(error)")
                DispatchQueue.main.async {
                    shared.files.adopt(indexEntries: nil, pendingEdits: [], generation: token) { shared.scanAll() }
                }
                return
            }

            let scanner = scannerFactory?(area) ?? DataAreaPackageScanners.make(for: area)
            let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: scanner)
            guard shared.files.attach(reconciler: reconciler, index: index, generation: token) else { return }

            let onChange: @Sendable ([ConversationIndexEntry], Set<String>, [String: String]) -> Void = { entries, deleted, replaced in
                let pending = PendingConversationEdits.all(in: pendingFile)
                DispatchQueue.main.async {
                    shared.applyIndexUpdate(entries: entries, deletedIds: deleted, pendingEdits: pending, replacedPlaceholders: replaced, generation: token)
                }
            }

            if !index.needsFullRebuild {
                let cached = (try? index.allEntries()) ?? []
                let deleted = (try? index.allDeletedIds()) ?? []
                let pending = PendingConversationEdits.all(in: pendingFile)
                DispatchQueue.main.async {
                    guard shared.files.isCurrentGeneration(token) else { return }
                    shared.files.adopt(indexEntries: cached, deletedIds: deleted, pendingEdits: pending, generation: token) { shared.scanAll() }
                    Logger.app.infoFile("[Index] warm launch listed \(cached.count) conversations from index without reading packages")
                    reconciler.start(
                        initialFullBuild: false,
                        beforeFirstScan: { FDConvSession.removeDeletedPackages() },
                        onInitialBatch: nil,
                        onChange: onChange,
                    )
                }
            } else {
                reconciler.start(
                    initialFullBuild: true,
                    beforeFirstScan: { FDConvSession.removeDeletedPackages() },
                    onInitialBatch: { entries, deleted in
                        let pending = PendingConversationEdits.all(in: pendingFile)
                        DispatchQueue.main.async {
                            shared.files.adopt(indexEntries: entries, deletedIds: deleted, pendingEdits: pending, generation: token) { shared.scanAll() }
                            Logger.app.infoFile("[Index] cold launch listed \(entries.count) conversations (newest month first)")
                        }
                    },
                    onChange: onChange,
                )
            }
        }
    }

    /// Applies a live reconciler update on the main thread, seamlessly transitioning any selected placeholder id to its
    /// real conversation id once its package finishes downloading.
    func applyIndexUpdate(
        entries: [ConversationIndexEntry],
        deletedIds: Set<String> = [],
        pendingEdits: [PendingConversationEdit],
        replacedPlaceholders: [String: String],
        generation token: Int? = nil,
    ) {
        guard files.applyReconciled(indexEntries: entries, deletedIds: deletedIds, pendingEdits: pendingEdits, generation: token) else { return }
        scanAll()
        for (oldId, newId) in replacedPlaceholders {
            ConversationSessionManager.shared.cachedSession(for: oldId)?.engine?.close()
            ConversationSessionManager.shared.invalidateSession(for: oldId)
            if ChatSelection.shared.latestSelection.identifier == oldId {
                ChatSelection.shared.select(newId)
            }
        }
    }

    /// Whether the conversation is currently not downloaded from iCloud (shown with date + downloading state in the list).
    func isConversationDownloading(_ identifier: Conversation.ID) -> Bool {
        files.isDownloading(identifier)
    }

    /// Whether the conversation has a known title rather than a date-only placeholder while downloading.
    func conversationHasKnownTitle(_ identifier: Conversation.ID) -> Bool {
        files.hasKnownTitle(identifier)
    }

    /// Known relative package path for `identifier`, from the index or a placeholder id.
    func packageRelativePath(for identifier: Conversation.ID) -> String? {
        files.packagePath(for: identifier)
    }

    /// Thread-safe lookup of a conversation by id (index + pre-6.0 DB fallback; safe from background script threads).
    func lookupConversation(identifier: Conversation.ID) -> Conversation? {
        switch files.known(identifier) {
        case .deleted: return nil
        case .described: return files.conversation(for: identifier)
        case .unknown: return sdb.conversationWith(identifier: identifier)
        }
    }

    /// Whether the conversation is there: its row, or (in a data area) its indexed file, and no deletion marker.
    /// The row alone with the switch off, as before.
    func conversationExists(_ identifier: Conversation.ID) -> Bool {
        switch files.known(identifier) {
        case .deleted: false
        case .described: true
        case .unknown: sdb.conversationWith(identifier: identifier) != nil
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

    /// Waits, without holding the main thread, until the launch has loaded the initial conversation index.
    func conversationFilesListed() async {
        await withCheckedContinuation { continuation in whenConversationFilesListed { continuation.resume() } }
    }

    /// Whether the conversation list is not whole yet: the launch is opening the data area / loading the initial index.
    var isListingConversationFiles: Bool { files.isListing }

    /// A new conversation in a data area: no row (step 3). What `block` sets beyond a new conversation's
    /// defaults (a template's title and avatar) is written to its file on the conversation's queue without the main
    /// thread waiting, and its metadata is recorded in the index asynchronously.
    func makeConversationInDataArea(root: URL?, _ block: Storage.ConversationMakeInitDataBlock?) -> Conversation {
        let now = ConversationTimestamp.milliseconds(of: Date())
        let creation = Date(timeIntervalSince1970: TimeInterval(now) / 1000)
        let conversation = Conversation.inMemory(id: FDConvStore.newId(), creation: creation)
        let defaultTitle = String(localized: "Conversation")
        conversation.update(\.title, to: defaultTitle)
        if conversation.modelId?.isEmpty ?? true { conversation.update(\.modelId, to: ModelManager.ModelIdentifier.defaultModelForConversation) }
        block?(conversation)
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
        let relPath = ConversationPackage.relativePath(conversationId: conversation.id, creationMilliseconds: now)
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
            createdMs: now,
            title: info.title,
            icon: info.icon,
            iconData: picture,
            isFavorite: info.isFavorite ?? false,
            autoRename: info.autoRename ?? true,
            lastActivityMs: now,
            lastMessagePreview: nil,
            rowCount: 0,
            hasChatMessages: false,
            isDownloaded: true,
        ))
        scanAll()
        return conversation
    }

    /// An edit in a data area: what `block` changed (title, icon, favourite, auto-rename) appended to the conversation's
    /// file as records, through its open store when it has one (once it is open when it is being opened), else on its
    /// queue (`FDConvStore.describe`). If the package is not downloaded yet (Ato 5738 item 1), the edit is recorded in
    /// `Local/pending-info-edits.json` immediately, download is requested off main, and the list shows the new value
    /// across relaunches until the package arrives and the records are written.
    func editConversationInDataArea(identifier: Conversation.ID, root: URL?, block: (inout Conversation) -> Void) {
        guard let current = conversation(identifier: identifier) else { return }
        var edited = current.copy()
        block(&edited)
        var change = ConversationInfo()
        var picture: Data?
        if edited.title != current.title { change.title = edited.title }
        if edited.icon != current.icon {
            let icon = ConversationIcon.icon(of: edited.icon)
            change.icon = icon.icon
            picture = icon.picture
        }
        if edited.isFavorite != current.isFavorite { change.isFavorite = edited.isFavorite }
        if edited.shouldAutoRename != current.shouldAutoRename { change.autoRename = edited.shouldAutoRename }
        guard !change.isEmpty else { return }
        let conversation = edited
        let packagePath = files.packagePath(for: identifier)
        let isNotDownloaded = files.isDownloading(identifier)
            || ConversationSessionManager.shared.cachedSession(for: identifier)?.engine?.isWaitingForDownload == true
        FDConvSession.onMain { [self] in
            if isNotDownloaded {
                recordPendingEditForNotDownloaded(
                    change, iconPicture: picture, edited: conversation, identifier: identifier, packagePath: packagePath, root: root,
                )
                return
            }
            let writeGen = files.markLocalInfoPending(identifier)
            if let engine = ConversationSessionManager.shared.cachedSession(for: identifier)?.engine,
               engine.isOpening || (engine.openError == nil && !engine.store.isClosed)
            {
                guard engine.describe(change, iconPicture: picture) else {
                    files.clearLocalInfoPending(identifier, ifAtMost: writeGen)
                    return
                }
            } else {
                describeConversationOnQueue(
                    change, iconPicture: picture, conversationId: identifier, creation: conversation.creation,
                    packagePath: packagePath, root: root, writeGeneration: writeGen,
                )
            }
            files.changed(conversation, by: change)
            if let entry = files.entry(for: identifier), let relPath = entry.packagePath {
                files.activeReconciler?.upsertOptimistic(ConversationIndexEntry(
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
                    isDownloaded: entry.isDownloaded,
                ))
            }
            scanAll()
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
                try DataAreaQueue.timingMainThreadWait("record pending edit for conversation \(lowerId)") {
                    try PendingConversationEdits.record(pendingEdit, in: file)
                }
            } catch {
                Logger.app.errorFile("[KWWK] cannot record pending edit for not-downloaded conversation \(lowerId): \(error)")
            }
            DataAreaQueue.conversation(lowerId).enqueue {
                let package = root.appendingPathComponent(resolvedPath, isDirectory: true)
                try? DataAreaRegistry.area(containing: package)?.startDownloading(package)
            }
        } else {
            DataAreaQueue.conversation(lowerId).enqueue {
                guard let resolvedRoot = try? FDConvSession.packageRoot() else { return }
                let file = PendingConversationEdits.fileURL(root: resolvedRoot)
                try? PendingConversationEdits.record(pendingEdit, in: file)
                let package = resolvedRoot.appendingPathComponent(resolvedPath, isDirectory: true)
                try? DataAreaRegistry.area(containing: package)?.startDownloading(package)
            }
        }
        files.changed(edited, by: change, pendingEdit: pendingEdit)
        scanAll()
    }

    private func describeConversationOnQueue(
        _ change: ConversationInfo, iconPicture: Data?, conversationId: Conversation.ID, creation: Date,
        packagePath: String?, root: URL?, writeGeneration: Int,
    ) {
        let reconciler = files.activeReconciler
        let fileList = files
        FDConvStore.describe(
            change, iconPicture: iconPicture, conversationId: conversationId, creation: creation, packagePath: packagePath,
            root: try root ?? FDConvSession.packageRoot(), storage: sdb, localModels: FDConvSession.localModelNames(),
            createIfMissing: !FDConvSession.hasDuplicateState(conversationId),
        ) { error in
            guard error == nil, let reconciler, let resolvedRoot = try? root ?? FDConvSession.packageRoot() else {
                fileList.clearLocalInfoPending(conversationId, ifAtMost: writeGeneration)
                return
            }
            let relPath = packagePath ?? ConversationPackage.relativePath(
                conversationId: conversationId, creationMilliseconds: ConversationTimestamp.milliseconds(of: creation),
            )
            let package = resolvedRoot.appendingPathComponent(relPath, isDirectory: true)
            if FDConvStore.packageStatus(of: package) == .downloaded {
                reconciler.reconcilePackage(at: package) {
                    fileList.clearLocalInfoPending(conversationId, ifAtMost: writeGeneration)
                }
            } else {
                fileList.clearLocalInfoPending(conversationId, ifAtMost: writeGeneration)
            }
        }
    }

    /// What the file of an open conversation says now, after another device changed it (`FDConvSession.reload`) or
    /// after an async file write failed and reloaded from disk (`replace: true`).
    func conversationFileDescribed(_ identifier: Conversation.ID, info: ConversationInfo, replace: Bool = false) {
        if files.described(identifier, info: info, replace: replace) { scanAll() }
    }

    /// Notifies the active reconciler that a conversation package was written on disk so its index row and FTS rows stay
    /// fresh. When `clearPendingWrites` is true, any pending local metadata write generation captured now is cleared
    /// once the reconciler finishes reading the updated package.
    func conversationFileWritten(_ identifier: Conversation.ID, packageURL: URL, clearPendingWrites: Bool = false) {
        let gen = clearPendingWrites ? files.currentLocalInfoGeneration(identifier) : nil
        guard let reconciler = files.activeReconciler else {
            if let gen { files.clearLocalInfoPending(identifier, ifAtMost: gen) }
            return
        }
        let fileList = files
        reconciler.reconcilePackage(at: packageURL) {
            if let gen { fileList.clearLocalInfoPending(identifier, ifAtMost: gen) }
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
        let copyId = copy.id
        FDConvSession.beginDuplicate(copyId)
        let relPath = ConversationPackage.relativePath(conversationId: copyId, creationMilliseconds: now)
        let reconciler = files.activeReconciler
        FDConvStore.duplicate(
            conversationId: sourceId, creation: source.creation, root: try root ?? FDConvSession.packageRoot(), as: copyId, copyCreation: creation, wanted: wanted,
            iconPicture: icon.picture,
        ) { result in
            switch result {
            case let .success(package?):
                FDConvSession.finishDuplicate(copyId, succeeded: true)
                Logger.app.infoFile("[KWWK] duplicated \(sourceId) as \(copyId) in \(package.lastPathComponent)")
                reconciler?.reconcilePackage(at: package)
            case .success(nil):
                FDConvSession.finishDuplicate(copyId, succeeded: false)
                Logger.app.errorFile("[KWWK] cannot copy the file of \(sourceId): it has none")
                DispatchQueue.main.async { ConversationManager.shared.duplicateFailed(copyId, creation: creation) }
            case let .failure(error):
                FDConvSession.finishDuplicate(copyId, succeeded: false)
                Logger.app.errorFile("[KWWK] cannot copy the file of \(sourceId): \(error)")
                DispatchQueue.main.async { ConversationManager.shared.duplicateFailed(copyId, creation: creation) }
            }
        }
        files.made(copy, info: wanted, packagePath: relPath)
        scanAll()
        return .copied(copy.id)
    }

    /// A copy whose file could not be made (Duplicate, in a data area): off the list, its session closed and any send
    /// cancelled, and any stray package removed on its queue (step 3, commit 3.6; Ato 5757 H2).
    func duplicateFailed(_ copyId: Conversation.ID, creation: Date) {
        let id = copyId.lowercased()
        files.deleted(copyId)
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
    func deleteConversationInDataArea(identifier: Conversation.ID, session: ConversationSession?, package: URL?, root: URL) {
        let id = identifier.lowercased()
        let list = FDConvSession.pendingDeletionsURL(root: root)
        let path = package.flatMap { FDConvStore.relativePath(ofPackage: $0, root: root) } ?? files.packagePath(for: identifier) ?? ""
        // On the main thread, before anything else (step 3, commit 3.5): a small local file (`Local/`, never in the data
        // area nor coordinated, so iCloud never holds it), written first so an app killed right after the tap still
        // finishes the delete at the next launch, even while the conversation's queue is busy with a slow file. Timed: a
        // write that takes longer than 100 ms is logged.
        do {
            try DataAreaQueue.timingMainThreadWait("list conversation \(id) for deletion") {
                try FDConvStore.addPendingDeletion(FDConvStore.PendingDeletion(conversationId: id, package: path, marked: true), in: list)
                try? PendingConversationEdits.remove(conversationId: id, packagePath: path.isEmpty ? nil : path, in: PendingConversationEdits.fileURL(root: root))
            }
        } catch {
            Logger.app.errorFile("[KWWK] cannot list conversation \(identifier) for deletion, its marker decides: \(error)")
        }
        session?.engine?.close()
        session?.cancelCurrentTask {}
        let deletedAt = ConversationTimestamp.milliseconds(of: Date())
        DataAreaQueue.conversation(id).enqueue {
            do {
                try ConversationDeletion.delete(conversationId: id, package: package, root: root, deletedAt: deletedAt)
                Logger.app.infoFile("[KWWK] deleted conversation \(id): marker written, file removed")
            } catch {
                Logger.app.errorFile("[KWWK] cannot finish the delete of conversation \(id), the next launch does: \(error)")
            }
        }
        files.deleted(id)
        files.activeReconciler?.removeOptimistic(id: id)
        try? Storage.db().deleteSummary(forConversation: identifier.description)
        setRichEditorObject(identifier: identifier, nil)
        scanAll()
        ConversationSessionManager.shared.invalidateSession(for: identifier)
    }
}
