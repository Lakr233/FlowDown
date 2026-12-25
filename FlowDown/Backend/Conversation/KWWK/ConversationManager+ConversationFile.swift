import Foundation
import OrderedCollections
import Storage

/// The conversation list's Duplicate and Delete on the 6.0 data-area path: Duplicate copies its conversation package,
/// Delete records its deletion marker and removes its package, and neither opens the conversation on the main thread.
extension ConversationManager {
    enum FileDuplicate {
        case copied(Conversation.ID)
        /// The conversation package could not be copied.
        case failed
    }

    /// Duplicate on the 6.0 data-area path: the copy gets no legacy database row, and is made on the queues without
    /// the main thread waiting (`duplicateConversationInDataArea`).
    func duplicateConversationFile(identifier: Conversation.ID) -> FileDuplicate {
        guard ConversationIndex.packageProblem(ofRowId: identifier) == nil, let source = conversation(identifier: identifier) else { return .failed }
        let root: URL
        switch FDConvSession.rootState() {
        case let .ready(known): root = known
        case .opening:
            if DataAreaMigrationCoordinator.shared.isFailedConversation(identifier) {
                Logger.app.errorFile("[KWWK] duplicate: failed-migration conversation \(identifier) cannot be duplicated")
                return .failed
            }
            guard files.known(identifier) == .described || ConversationSessionManager.shared.cachedSession(for: identifier)?.engine != nil else {
                Logger.app.errorFile("[KWWK] duplicate: the data area is still being opened, \(SyncLog.id(identifier)) is not copied")
                return .failed
            }
            return duplicateConversationInDataArea(source, root: nil)
        case .unavailable:
            Logger.app.errorFile("[KWWK] duplicate: no folder for conversation files")
            return .failed
        }
        guard DataAreaRegistry.area(containing: root) != nil else {
            Logger.app.errorFile("[KWWK] duplicate: data area is not registered for \(SyncLog.id(identifier))")
            return .failed
        }
        if DataAreaMigrationCoordinator.shared.isFailedConversation(identifier) {
            Logger.app.errorFile("[KWWK] duplicate: failed-migration conversation \(identifier) cannot be duplicated")
            return .failed
        }
        if files.isDownloading(identifier) {
            Logger.app.errorFile("[KWWK] duplicate: conversation \(SyncLog.id(identifier)) is still downloading from iCloud")
            return .failed
        }
        if let engine = ConversationSessionManager.shared.cachedSession(for: identifier)?.engine {
            guard engine.isOpening || engine.openError == nil else { return .failed }
        }
        // Always duplicate via the data-area queue (converting unmigrated legacy conversations on-demand off-main);
        // NEVER probe `FDConvStore.hasPackage` on main or write to any legacy database.
        return duplicateConversationInDataArea(source, root: root)
    }

    /// Delete on the 6.0 data-area path: records the deletion marker and removes the conversation package on its queue
    /// without blocking the main thread (`deleteConversationInDataArea`). A session that is not open is not made for it;
    /// a send still running in it is stopped with its file closed first so it writes nothing more there.
    func deleteConversationAndFile(identifier: Conversation.ID) {
        // A damaged or duplicate package is never removed by the app: it may hold the only copy of something.
        guard ConversationIndex.packageProblem(ofRowId: identifier) == nil else { return }
        // To another account nothing is taken along: a conversation is deleted in the data area that is left, as at any other time.
        if isMovingConversationFiles, FDConvDataArea.activeArea?.kind == .local || !DataAreaSwitchCoordinator.shared.showsSyncOn,
           ConversationDeletion.isValidMarkerConversationId(identifier)
        {
            return deleteWhileFilesAreMoved(identifier)
        }
        // Never waits for the data area: capture the creation time before clearing `files`, immediately stop and
        // invalidate any session, and finish deleting the package once the folder is known.
        if isOpeningDataArea {
            Logger.app.infoFile("[KWWK] the delete of \(SyncLog.id(identifier)) waits for the data area to open")
            let creation = conversation(identifier: identifier)?.creation
            let capturedPath = files.packagePath(for: identifier)
            let session = ConversationSessionManager.shared.cachedSession(for: identifier)
            session?.engine?.close()
            session?.cancelCurrentTask {}
            files.deleted(identifier, packagePath: capturedPath)
            // Never mutate `Objects.db` when deleting inside a 6.0 data area.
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

    /// While the conversations are taken to the next data area its file may be there already. It is listed for deletion at once, for
    /// the app may be closed before the switch is over, and deleted in the data area that follows.
    private func deleteWhileFilesAreMoved(_ identifier: Conversation.ID) {
        let id = identifier.lowercased()
        let deletedAt = ConversationTimestamp.milliseconds(of: Date())
        if let root = dataAreaConversationsRoot() {
            // Without its path, which is not known during a switch: the file is found by the id.
            do {
                try DataAreaQueue.timingMainThreadWait("list conversation \(SyncLog.id(id)) for deletion") {
                    try FDConvStore.addPendingDeletion(
                        FDConvStore.PendingDeletion(conversationId: id, package: "", marked: true, deletedAt: deletedAt),
                        in: FDConvSession.pendingDeletionsURL(root: root),
                    )
                }
            } catch {
                Logger.app.errorFile("[KWWK] cannot list conversation \(SyncLog.id(id)) for deletion during a switch: \(error.logCode)")
            }
        }
        let session = ConversationSessionManager.shared.cachedSession(for: identifier)
        session?.engine?.close()
        session?.cancelCurrentTask {}
        files.deleted(id, deletedAt: deletedAt)
        var list = conversations.value
        for shown in Set([identifier, id]) { list[shown] = nil }
        conversations.send(list)
        whenConversationFilesMoved { [self] in deleteConversationAndFile(identifier: identifier) }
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
        guard let root, DataAreaRegistry.area(containing: root) != nil else {
            Logger.app.errorFile("[KWWK] data area unavailable; refusing conversation delete for \(SyncLog.id(identifier))")
            return
        }
        deleteConversationInDataArea(identifier: identifier, session: session, package: package, root: root)
    }
}
