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
}

/// The conversation list's view of the conversations of a data area (step 3), until commit 4's index lists them: there,
/// a conversation's title, icon, favourite and auto-rename are records of its file (`ConversationInfo`), and a
/// conversation made on the 6.0 path has no row in the database. The list is still read from the rows (those made
/// before), with what the files say over them, the conversations with no row added, and those with a deletion marker
/// left out (`merging(rows:)`). What the files say is read once, at launch, off the main thread (`list(root:)`), and kept
/// up to date by what this device changes (`ConversationManager`'s new conversation, edit, duplicate and delete in a data
/// area) and by what the open conversations' watchers see. With the switch off, none of this is in use: the rows are
/// the list, as before.
final class ConversationFileList: @unchecked Sendable {
    /// One conversation as its file describes it.
    struct Described: @unchecked Sendable {
        let id: String
        let creation: Date
        var info: ConversationInfo
        /// The icon as the list shows it (`Conversation.icon`): an emoji drawn, or the package's picture.
        var iconData: Data?
        /// The conversation as the list shows it when the database has no row for it (made on the main thread, kept).
        var conversation: Conversation?
    }

    struct Listing: @unchecked Sendable {
        /// By id, lowercased.
        var files: [String: Described] = [:]
        /// The conversations with a deletion marker, by id lowercased.
        var deleted: Set<String> = []
    }

    private enum LaunchState { case none, listing, listed }

    private let lock = NSLock()
    private var listing = Listing()
    private var inUse = false
    private var launch = LaunchState.none
    private var waiting: [() -> Void] = []

    /// The rows with what the files say over them (title, icon, favourite, auto-rename), the conversations with no row
    /// added, those with a deletion marker left out, newest first. The rows as they are while no data area is in use
    /// (switch off).
    func merging(rows: [Conversation]) -> [Conversation] {
        guard ConversationSessionManager.usesConversationFile() else { return rows }
        return lock.withLock {
            guard inUse else { return rows }
            var result: [Conversation] = []
            var seen: Set<String> = []
            for row in rows {
                let key = row.id.lowercased()
                seen.insert(key)
                guard !listing.deleted.contains(key) else { continue }
                if let described = listing.files[key] { Self.apply(described, to: row) }
                result.append(row)
            }
            for key in listing.files.keys.sorted() where !seen.contains(key) && !listing.deleted.contains(key) {
                guard var described = listing.files[key] else { continue }
                if described.conversation == nil {
                    let conversation = Conversation.inMemory(id: described.id, creation: described.creation)
                    conversation.update(\.title, to: String(localized: "Conversation"))
                    described.conversation = conversation
                    listing.files[key] = described
                }
                guard let conversation = described.conversation else { continue }
                Self.apply(described, to: conversation)
                result.append(conversation)
            }
            return result.sorted { $0.creation != $1.creation ? $0.creation > $1.creation : $0.id < $1.id }
        }
    }

    private static func apply(_ described: Described, to conversation: Conversation) {
        if let title = described.info.title { conversation.update(\.title, to: title) }
        if described.info.icon != nil { conversation.update(\.icon, to: described.iconData ?? .init()) }
        if let isFavorite = described.info.isFavorite { conversation.update(\.isFavorite, to: isFavorite) }
        if let autoRename = described.info.autoRename { conversation.update(\.shouldAutoRename, to: autoRename) }
    }

    /// A conversation made here, with no row, and what its file says.
    func made(_ conversation: Conversation, info: ConversationInfo) {
        lock.withLock {
            listing.files[conversation.id.lowercased()] = Described(
                id: conversation.id, creation: conversation.creation, info: info, iconData: conversation.icon.isEmpty ? nil : conversation.icon, conversation: conversation,
            )
            inUse = true
        }
    }

    /// `change` written to the file of `edited` (the conversation as the list shows it now).
    func changed(_ edited: Conversation, by change: ConversationInfo) {
        lock.withLock {
            let key = edited.id.lowercased()
            var described = listing.files[key] ?? Described(id: edited.id, creation: edited.creation, info: ConversationInfo())
            described.info = described.info.applying(change)
            if change.icon != nil { described.iconData = edited.icon }
            if described.conversation != nil { described.conversation = edited }
            listing.files[key] = described
            inUse = true
        }
    }

    /// What the file of an open conversation says now (another device changed it, `FDConvSession.reload`). Returns whether
    /// the list changes.
    func described(_ id: String, info: ConversationInfo) -> Bool {
        lock.withLock {
            let key = id.lowercased()
            guard inUse, var described = listing.files[key], described.info != info else { return false }
            if info.icon != described.info.icon {
                switch info.icon {
                case let .emoji(emoji)?: described.iconData = ConversationIcon.data(emoji: emoji)
                case .removed?: described.iconData = nil
                case .attachment?, nil: break
                }
            }
            described.info = info
            listing.files[key] = described
            return true
        }
    }

    /// What the list knows of a conversation from the files: deleted (a marker), there (a file, or a change written to
    /// one), or nothing (the rows say; always so while no data area is in use).
    enum Known { case deleted, described, unknown }

    func known(_ id: String) -> Known {
        guard ConversationSessionManager.usesConversationFile() else { return .unknown }
        return lock.withLock {
            let key = id.lowercased()
            guard inUse else { return .unknown }
            if listing.deleted.contains(key) { return .deleted }
            return listing.files[key] != nil ? .described : .unknown
        }
    }

    /// A conversation deleted here: left out from now on.
    func deleted(_ id: String) {
        lock.withLock {
            let key = id.lowercased()
            listing.deleted.insert(key)
            listing.files[key] = nil
            inUse = true
        }
    }

    /// Back to nothing in use and no launch listing: tests end with it, so a test's data area leaves nothing in the list
    /// of the next one. What waited for a listing runs (main thread).
    func reset() {
        let waiters: [() -> Void] = lock.withLock {
            listing = Listing()
            inUse = false
            launch = .none
            defer { waiting.removeAll() }
            return waiting
        }
        for waiter in waiters {
            FDConvSession.onMain(waiter)
        }
    }

    // MARK: The Launch

    /// The launch lists the files (`ConversationManager.listConversationFilesAtLaunch`); `whenListed` waits for it.
    func startListing() {
        lock.withLock { if launch == .none { launch = .listing } }
    }

    /// Whether the launch is listing the files now: the list is not whole yet, so no conversation is made for an empty
    /// one (`ConversationSelectionView`), and the first one is selected once it is (`ChatSelection`).
    var isListing: Bool { lock.withLock { launch == .listing } }

    /// Takes the launch's listing (main thread): what this launch changed meanwhile stays over it. Nil when the folder of
    /// conversations is no data area's (nothing to list). `beforeNotifying` runs once the listing is adopted and before
    /// queued waiters (`whenListed`) run, so callers see the refreshed conversation list (`scanAll`).
    func adopt(_ found: Listing?, beforeNotifying: () -> Void = {}) {
        let waiters: [() -> Void] = lock.withLock {
            if var found {
                for (key, described) in listing.files {
                    if var known = found.files[key] {
                        known.info = known.info.applying(described.info)
                        if described.info.icon != nil { known.iconData = described.iconData }
                        known.conversation = described.conversation
                        found.files[key] = known
                    } else {
                        found.files[key] = described
                    }
                }
                found.deleted.formUnion(listing.deleted)
                for key in found.deleted {
                    found.files[key] = nil
                }
                listing = found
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

    /// Runs `work` on the main thread once the launch has listed the files, at once when it is not listing them.
    func whenListed(_ work: @escaping () -> Void) {
        let now: Bool = lock.withLock {
            guard launch == .listing else { return true }
            waiting.append(work)
            return false
        }
        if now { FDConvSession.onMain(work) }
    }

    /// What the files under `root` say (off the main thread, coordinated reads): each downloaded package's conversation
    /// with its creation time (its header) and its info, and the conversations with a deletion marker (downloaded or not).
    /// A package not downloaded is not listed: its header, and so its conversation, is not known yet (commit 4's index
    /// lists it as downloading). Reads every package once: the cost commit 4's index takes away.
    static func list(root: URL) -> Listing {
        var listing = Listing()
        for item in DataAreaItems.list(in: ConversationDeletion.markersFolder(root: root)) where !item.isDirectory {
            listing.deleted.insert(item.name.lowercased())
        }
        for package in FDConvStore.packages(root: root) {
            let contents: ConversationFileContents
            do { contents = ConversationFileContents.parse(try DataAreaFiles.read(ConversationPackage.jsonlURL(package: package))) } catch {
                Logger.app.errorFile("[KWWK] cannot read \(package.lastPathComponent) for the conversation list: \(error)")
                continue
            }
            guard let id = contents.header?.id?.lowercased(), let ms = contents.header?.timestampMilliseconds, !listing.deleted.contains(id) else { continue }
            let info = ConversationInfo(contents: contents)
            var iconData: Data?
            switch info.icon {
            case let .emoji(emoji)?: iconData = ConversationIcon.data(emoji: emoji)
            case let .attachment(name)?: iconData = try? DataAreaFiles.readIfPresent(ConversationPackage.attachmentURL(package: package, fileName: name))
            case .removed?, nil: break
            }
            listing.files[id] = Described(id: id, creation: Date(timeIntervalSince1970: TimeInterval(ms) / 1000), info: info, iconData: iconData)
        }
        return listing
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

    /// The launch with the switch on (`AppDelegate`): off the main thread, the data area opened, the deletes finished
    /// (`FDConvSession.removeDeletedPackages`), then the files listed for the conversation list (`ConversationFileList`).
    static func listConversationFilesAtLaunch() {
        shared.files.startListing()
        let prepare = prepareDataAreaAtLaunch
        DispatchQueue.global(qos: .utility).async {
            do { try prepare() } catch {
                Logger.app.errorFile("[DataArea] cannot open the data area: \(error)")
            }
            FDConvSession.removeDeletedPackages()
            var found: ConversationFileList.Listing?
            if let root = try? FDConvSession.packageRoot(), DataAreaRegistry.area(containing: root) != nil {
                found = ConversationFileList.list(root: root)
            }
            let listing = found
            DispatchQueue.main.async {
                shared.files.adopt(listing) { shared.scanAll() }
                Logger.app.infoFile("[KWWK] listed \(listing?.files.count ?? 0) conversation files")
            }
        }
    }

    /// Whether the conversation is there: its row, or (in a data area) its file, and no deletion marker. The row alone
    /// with the switch off, as before.
    func conversationExists(_ identifier: Conversation.ID) -> Bool {
        switch files.known(identifier) {
        case .deleted: false
        case .described: true
        case .unknown: sdb.conversationWith(identifier: identifier) != nil
        }
    }

    /// Runs `work` on the main thread once the launch has listed the conversation files (at once when it is not listing).
    func whenConversationFilesListed(_ work: @escaping () -> Void) { files.whenListed(work) }

    /// Runs `work` on the main thread once the data area is open (or could not be): the opening is waited for off the main
    /// thread (step 3, commit 3.5).
    func whenDataAreaOpened(_ work: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? FDConvSession.packageRoot()
            DispatchQueue.main.async(execute: work)
        }
    }

    /// Waits, without holding the main thread, until the launch has listed the conversation files (step 3, commit 3.5):
    /// a link or a shortcut that comes before waits for them, rather than not finding a conversation.
    func conversationFilesListed() async {
        await withCheckedContinuation { continuation in whenConversationFilesListed { continuation.resume() } }
    }

    /// Whether the conversation list is not whole yet: the launch is listing the conversation files.
    var isListingConversationFiles: Bool { files.isListing }

    /// A new conversation in a data area: no row (step 3). What `block` sets beyond a new conversation's
    /// defaults (a template's title and avatar) is written to its file, which is made on the conversation's queue without
    /// the main thread waiting; the session opened next opens on that queue after it, so it opens the file made. While
    /// the data area is being opened (`root` nil, step 3, commit 3.5) the queue waits there for the folder.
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
        FDConvStore.describe(info, iconPicture: picture, conversationId: conversation.id, creation: creation, root: try root ?? FDConvSession.packageRoot())
        files.made(conversation, info: info)
        scanAll()
        return conversation
    }

    /// An edit in a data area: what `block` changed (title, icon, favourite, auto-rename) appended to the conversation's
    /// file as records, through its open store when it has one (once it is open when it is being opened), else on its
    /// queue (`FDConvStore.describe`, which waits there for the folder while the data area is being opened, `root` nil);
    /// none waits for the file. The list shows the change at once; the database is not written.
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
        FDConvSession.onMain { [self] in
            if let engine = ConversationSessionManager.shared.cachedSession(for: identifier)?.engine, engine.isOpening || (engine.openError == nil && !engine.store.isClosed) {
                guard engine.describe(change, iconPicture: picture) else { return }
            } else {
                describeConversationOnQueue(change, iconPicture: picture, conversationId: identifier, creation: conversation.creation, root: root)
            }
            files.changed(conversation, by: change)
            scanAll()
        }
    }

    private func describeConversationOnQueue(
        _ change: ConversationInfo, iconPicture: Data?, conversationId: Conversation.ID, creation: Date, root: URL?,
    ) {
        FDConvStore.describe(
            change, iconPicture: iconPicture, conversationId: conversationId, creation: creation,
            root: try root ?? FDConvSession.packageRoot(), storage: sdb, localModels: FDConvSession.localModelNames(),
            createIfMissing: !FDConvSession.hasDuplicateState(conversationId),
        )
    }

    /// What the file of an open conversation says now, after another device changed it (`FDConvSession.reload`).
    func conversationFileDescribed(_ identifier: Conversation.ID, info: ConversationInfo) {
        if files.described(identifier, info: info) { scanAll() }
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
        FDConvStore.duplicate(
            conversationId: sourceId, creation: source.creation, root: try root ?? FDConvSession.packageRoot(), as: copyId, copyCreation: creation, wanted: wanted,
            iconPicture: icon.picture,
        ) { result in
            switch result {
            case let .success(package?):
                FDConvSession.finishDuplicate(copyId, succeeded: true)
                Logger.app.infoFile("[KWWK] duplicated \(sourceId) as \(copyId) in \(package.lastPathComponent)")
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
        files.made(copy, info: wanted)
        scanAll()
        return .copied(copy.id)
    }

    /// A copy whose file could not be made (Duplicate, in a data area): off the list, its session closed and any send
    /// cancelled, and any stray package removed on its queue (step 3, commit 3.6; Ato 5757 H2).
    func duplicateFailed(_ copyId: Conversation.ID, creation: Date) {
        let id = copyId.lowercased()
        files.deleted(copyId)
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
        let path = package.flatMap { FDConvStore.relativePath(ofPackage: $0, root: root) } ?? ""
        // On the main thread, before anything else (step 3, commit 3.5): a small local file (`Local/`, never in the data
        // area nor coordinated, so iCloud never holds it), written first so an app killed right after the tap still
        // finishes the delete at the next launch, even while the conversation's queue is busy with a slow file. Timed: a
        // write that takes longer than 100 ms is logged.
        do {
            try DataAreaQueue.timingMainThreadWait("list conversation \(id) for deletion") {
                try FDConvStore.addPendingDeletion(FDConvStore.PendingDeletion(conversationId: id, package: path, marked: true), in: list)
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
        try? Storage.db().deleteSummary(forConversation: identifier.description)
        setRichEditorObject(identifier: identifier, nil)
        scanAll()
        ConversationSessionManager.shared.invalidateSession(for: identifier)
    }
}
