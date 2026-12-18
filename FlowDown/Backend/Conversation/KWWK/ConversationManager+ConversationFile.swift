import Foundation
import Storage

/// The conversation list's Duplicate and Delete for a conversation on the 6.0 path (review items 10 and 11): Duplicate
/// copies its conversation file, Delete removes it, and neither opens (and so converts) the conversation to do it.
extension ConversationManager {
    /// Whether the conversation goes by its conversation file: the development switch is on, or its session runs on the
    /// 6.0 path.
    func usesConversationFile(_ identifier: Conversation.ID) -> Bool {
        ConversationSessionManager.usesConversationFile() || ConversationSessionManager.shared.cachedSession(for: identifier)?.engine != nil
    }

    enum FileDuplicate {
        /// The conversation has no file (never opened on the 6.0 path): today's copy of its database rows, which are all
        /// it has.
        case noFile
        case copied(Conversation.ID)
        /// It has a file that could not be copied: no copy, rather than one of the database rows it outgrew.
        case failed
    }

    /// Duplicate on the 6.0 path: a conversation row like the original's (\"… Copy\", as today names it), and a copy of
    /// its file under the copy's id and creation time (`FDConvStore.duplicate`); no message row is copied. In a data area
    /// the copy gets no row (`duplicateConversationInDataArea`).
    func duplicateConversationFile(identifier: Conversation.ID) -> FileDuplicate {
        guard usesConversationFile(identifier), let source = conversation(identifier: identifier) else { return .noFile }
        let root: URL
        do { root = try FDConvSession.packageRoot() } catch {
            // Whether it has a file cannot be told: no copy, rather than one of rows it may have outgrown (review item 7).
            Logger.app.errorFile("[KWWK] duplicate: no folder for conversation files: \(error)")
            return .failed
        }
        let store: FDConvStore
        if let engine = ConversationSessionManager.shared.cachedSession(for: identifier)?.engine {
            guard engine.openError == nil else { return .failed }
            store = engine.store
        } else {
            guard FDConvStore.hasPackage(conversationId: identifier, creation: source.creation, root: root) else { return .noFile }
            do { store = try FDConvStore.open(conversationId: identifier, creation: source.creation, root: root) } catch {
                Logger.app.errorFile("[KWWK] duplicate: cannot open the file of \(identifier): \(error)")
                return .failed
            }
        }
        if DataAreaRegistry.area(containing: root) != nil { return duplicateConversationInDataArea(source, store: store, root: root) }
        let copy = sdb.conversationMake { conversation in
            conversation.update(\.title, to: String(localized: "\(source.title) Copy"))
            conversation.update(\.icon, to: source.icon)
            conversation.update(\.isFavorite, to: source.isFavorite)
            conversation.update(\.shouldAutoRename, to: source.shouldAutoRename)
            conversation.update(\.modelId, to: source.modelId)
        }
        do {
            // The creation time as the database gives it back, as every open of the copy reads it (it names the package).
            let creation = sdb.conversationWith(identifier: copy.id)?.creation ?? copy.creation
            let package = try store.duplicate(as: copy.id, creation: creation, root: root)
            Logger.app.infoFile("[KWWK] duplicated \(identifier) as \(copy.id) in \(package.lastPathComponent)")
        } catch {
            Logger.app.errorFile("[KWWK] cannot copy the file of \(identifier): \(error)")
            sdb.conversationRemove(conversationWith: copy.id)
            scanAll()
            return .failed
        }
        scanAll()
        return .copied(copy.id)
    }

    /// Delete on the 6.0 path: as today, and the conversation's file removed (local only; in a data area the deletion
    /// marker other devices read is written instead of the row's mark, `deleteConversationInDataArea`). A session that
    /// is not open is not made for it; a send still running in it is stopped with its file closed first, so it writes
    /// nothing more there (not what it received, nor the stop hint).
    ///
    /// The file goes on the list of deletions in progress (`FDConvStore.pendingDeletions`) before anything changes, then
    /// the row is marked deleted and the entry says so (`PendingDeletion.marked`), then the file goes and comes off the
    /// list (review of commit 8, H2; review item 5 of commit 7). An app killed in between, or a file that cannot be
    /// removed, leaves a listed file of a deleted conversation, which the next launch removes
    /// (`FDConvSession.removeDeletedPackages`), never a conversation without its file (which the next open would convert
    /// again from the rows it had before 6.0). A row that cannot be marked deleted stops the delete there (review of
    /// commit 8, L4): the conversation stays, with its file and its session, and comes off the list; an entry that cannot
    /// come off says the row was never marked, so it never has the file removed, even once a sign-out took the row
    /// (review of commit 9, L-b).
    func deleteConversationAndFile(identifier: Conversation.ID) {
        let session = ConversationSessionManager.shared.cachedSession(for: identifier)
        let root = try? FDConvSession.packageRoot()
        var package = session?.engine?.store.packageURL
        if package == nil, let creation = conversation(identifier: identifier)?.creation, let root {
            package = FDConvStore.packageURL(conversationId: identifier, creation: creation, root: root)
        }
        // A conversation of a data area (step 3): its deletion marker, no row marked.
        if let root, DataAreaRegistry.area(containing: root) != nil {
            return deleteConversationInDataArea(identifier: identifier, session: session, package: package, root: root)
        }
        let list = root.map(FDConvSession.pendingDeletionsURL(root:))
        var listed: FDConvStore.PendingDeletion?
        if let package, let root, let list, FileManager.default.fileExists(atPath: package.path),
           let path = FDConvStore.relativePath(ofPackage: package, root: root)
        {
            let deletion = FDConvStore.PendingDeletion(conversationId: identifier, package: path)
            do {
                try FDConvStore.addPendingDeletion(deletion, in: list)
                listed = deletion
            } catch {
                Logger.app.errorFile("[KWWK] cannot list the file of conversation \(identifier) for deletion: \(error)")
            }
        }
        do {
            try FDConvSession.markConversationRemoved(identifier)
        } catch {
            Logger.app.errorFile("[KWWK] cannot mark conversation \(identifier) deleted, it stays with its file: \(error)")
            if listed != nil, let list {
                do { try FDConvStore.removePendingDeletion(conversationId: identifier, in: list) } catch {
                    Logger.app.errorFile("[KWWK] cannot take conversation \(identifier) off the list of deletions, its file stays listed as not deleted: \(error)")
                }
            }
            return
        }
        if var deletion = listed, let list {
            deletion.marked = true
            do { try FDConvStore.addPendingDeletion(deletion, in: list) } catch {
                Logger.app.errorFile("[KWWK] cannot note the delete of conversation \(identifier) on the list, its file goes while its row is marked deleted: \(error)")
            }
        }
        session?.engine?.close()
        session?.cancelCurrentTask {}
        if let package, FileManager.default.fileExists(atPath: package.path) {
            do {
                try FDConvSession.removePackage(package)
                Logger.app.infoFile("[KWWK] removed the file of conversation \(identifier)")
                if listed != nil, let list { try? FDConvStore.removePendingDeletion(conversationId: identifier, in: list) }
            } catch {
                Logger.app.errorFile("[KWWK] cannot remove the file of conversation \(identifier), the next launch removes it: \(error)")
            }
        } else if listed != nil, let list {
            try? FDConvStore.removePendingDeletion(conversationId: identifier, in: list)
        }
        try? Storage.db().deleteSummary(forConversation: identifier.description)
        setRichEditorObject(identifier: identifier, nil)
        scanAll()
        ConversationSessionManager.shared.invalidateSession(for: identifier)
    }
}
