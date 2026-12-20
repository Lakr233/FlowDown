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
    /// the copy gets no row, and is made on the queues without the main thread waiting (`duplicateConversationInDataArea`,
    /// step 3, commit 3.5).
    func duplicateConversationFile(identifier: Conversation.ID) -> FileDuplicate {
        guard usesConversationFile(identifier), let source = conversation(identifier: identifier) else { return .noFile }
        let root: URL
        switch FDConvSession.rootState() {
        case let .ready(known): root = known
        case .opening:
            // In a 6.0 data area, never fall back to `.noFile` / `sdb.conversationDuplicate` (Ato 5824 H4).
            if DataAreaMigrationCoordinator.shared.isFailedConversation(identifier) {
                Logger.app.errorFile("[KWWK] duplicate: failed-migration conversation \(identifier) cannot be duplicated")
                return .failed
            }
            guard files.known(identifier) == .described || ConversationSessionManager.shared.cachedSession(for: identifier)?.engine != nil else {
                Logger.app.errorFile("[KWWK] duplicate: the data area is still being opened, \(identifier) is not copied")
                return .failed
            }
            return duplicateConversationInDataArea(source, root: nil)
        case .unavailable:
            // Whether it has a file cannot be told: no copy, rather than one of rows it may have outgrown (review item 7).
            Logger.app.errorFile("[KWWK] duplicate: no folder for conversation files")
            return .failed
        }
        if DataAreaRegistry.area(containing: root) != nil {
            if DataAreaMigrationCoordinator.shared.isFailedConversation(identifier) {
                Logger.app.errorFile("[KWWK] duplicate: failed-migration conversation \(identifier) cannot be duplicated")
                return .failed
            }
            if files.isDownloading(identifier) {
                Logger.app.errorFile("[KWWK] duplicate: conversation \(identifier) is still downloading from iCloud")
                return .failed
            }
            if let engine = ConversationSessionManager.shared.cachedSession(for: identifier)?.engine {
                guard engine.isOpening || engine.openError == nil else { return .failed }
            }
            // Always duplicate via the data-area queue (converting unmigrated legacy conversations on-demand off-main);
            // NEVER probe `FDConvStore.hasPackage` on main or fall back to writable `sdb.conversationDuplicate` (Ato 5824 H4).
            return duplicateConversationInDataArea(source, root: root)
        }
        // Step 2's folder (no data area: tests): the original's store, waited for as before (an engine still opening has
        // none yet: the file is opened here, after its opening on the conversation's queue).
        guard !legacyDB.isReadOnly else {
            Logger.app.errorFile("[KWWK] duplicate: legacy database is read-only without a registered data area; refusing copy of \(identifier)")
            return .failed
        }
        let store: FDConvStore
        if let engine = ConversationSessionManager.shared.cachedSession(for: identifier)?.engine, !engine.isOpening {
            guard engine.openError == nil else { return .failed }
            store = engine.store
        } else {
            guard FDConvStore.hasPackage(conversationId: identifier, creation: source.creation, root: root) else { return .noFile }
            do { store = try FDConvStore.open(conversationId: identifier, creation: source.creation, root: root) } catch {
                Logger.app.errorFile("[KWWK] duplicate: cannot open the file of \(identifier): \(error)")
                return .failed
            }
        }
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
        // Never waits for the data area (step 3, commit 3.5; Ato 5757 H3): capture the creation time before clearing
        // `files`, immediately stop and invalidate any session, and finish deleting the package once the folder is known.
        if isOpeningDataArea {
            Logger.app.infoFile("[KWWK] the delete of \(identifier) waits for the data area to open")
            let creation = conversation(identifier: identifier)?.creation
            let capturedPath = files.packagePath(for: identifier)
            let session = ConversationSessionManager.shared.cachedSession(for: identifier)
            session?.engine?.close()
            session?.cancelCurrentTask {}
            files.deleted(identifier, packagePath: capturedPath)
            // Never mutate `Objects.db` when deleting inside a 6.0 data area (table 5).
            DataAreaMigrationCoordinator.shared.clearFailedItem(kind: .conversation, id: identifier)
            setRichEditorObject(identifier: identifier, nil)
            scanAll()
            ConversationSessionManager.shared.invalidateSession(for: identifier)
            return whenDataAreaOpened { [self] in
                deleteConversationAndFile(
                    identifier: identifier, root: FDConvSession.packageRootWithoutWaiting(),
                    capturedCreation: creation, capturedPackagePath: capturedPath,
                )
            }
        }
        deleteConversationAndFile(
            identifier: identifier, root: FDConvSession.packageRootWithoutWaiting(),
            capturedCreation: nil, capturedPackagePath: nil,
        )
    }

    private func deleteConversationAndFile(
        identifier: Conversation.ID, root: URL?, capturedCreation: Date?, capturedPackagePath: String?,
    ) {
        let session = ConversationSessionManager.shared.cachedSession(for: identifier)
        var package = session?.engine.flatMap { $0.isOpening ? nil : $0.store.packageURL }
        if package == nil, let root {
            if let relPath = capturedPackagePath ?? files.packagePath(for: identifier) {
                package = root.appendingPathComponent(relPath, isDirectory: true)
            } else if let creation = capturedCreation ?? conversation(identifier: identifier)?.creation {
                package = FDConvStore.packageURL(conversationId: identifier, creation: creation, root: root)
            }
        }
        // A conversation of a data area (step 3): its deletion marker, no row marked.
        if let root, DataAreaRegistry.area(containing: root) != nil {
            return deleteConversationInDataArea(identifier: identifier, session: session, package: package, root: root)
        }
        if isDataAreaUnavailableOrReadOnlyDB {
            Logger.app.errorFile("[KWWK] data area unavailable or legacy DB read-only; refusing conversation delete for \(identifier)")
            return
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
