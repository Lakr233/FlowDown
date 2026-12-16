import Foundation
import WCDBSwift

/// The files of conversations whose rows the database removes for good (review of commit 9, M-1). The 6.0 path keeps a
/// conversation's messages in its file (`FDConvStore`), and the launch clean-up (`FDConvSession.removeDeletedPackages`)
/// removes a file only when the conversation was deleted on purpose: its row marked deleted, or the conversation on the
/// list of deletions (`FDConvStore.pendingDeletions`). A file whose row is gone stays, since a sign-out or an account
/// switch empties the synced tables. So where the database removes the row of a deleted conversation (a delete or Erase
/// All Data on another device, which arrive as the rows' removal; rows marked deleted and purged after 30 days or at a
/// sign-out, such as those deleted with the switch off), the conversation's file goes on the list first, as deleted
/// (`PendingDeletion.marked`). Erase All Data here lists every file too. Only when the root exists and the conversation
/// has a file there; with the switch off nothing else changes.
extension Storage {
    /// A conversation whose row goes: its id and its creation time, which names its file.
    package struct DeletedConversation: Sendable {
        package let id: String
        package let creation: Date
    }

    /// The conversations `condition` picks, read in `handle` (before their rows go).
    func deletedConversations(where condition: WCDBSwift.Expression, handle: Handle) throws -> [DeletedConversation] {
        let rows: [Conversation] = try handle.getObjects(fromTable: Conversation.tableName, where: condition)
        return rows.map { DeletedConversation(id: $0.objectId, creation: $0.creation) }
    }

    /// Puts the files `conversations` have under `conversationFilesRoot` on the list of deletions, as deleted. Throws when
    /// the list cannot be written. Returns how many were listed: none without a root, or without a file there.
    @discardableResult
    func listFilesOfDeletedConversations(_ conversations: [DeletedConversation]) throws -> Int {
        guard !conversations.isEmpty, let root = conversationFilesRoot?() else { return 0 }
        let manager = FileManager.default
        guard manager.fileExists(atPath: root.path) else { return 0 }
        let deletions = conversations.compactMap { conversation -> FDConvStore.PendingDeletion? in
            let package = FDConvStore.packageURL(conversationId: conversation.id, creation: conversation.creation, root: root)
            guard manager.fileExists(atPath: package.path), let path = FDConvStore.relativePath(ofPackage: package, root: root) else { return nil }
            return FDConvStore.PendingDeletion(conversationId: conversation.id, package: path, marked: true)
        }
        guard !deletions.isEmpty else { return 0 }
        try FDConvStore.addPendingDeletions(deletions, in: FDConvStore.pendingDeletionsURL(root: root))
        Logger.database.infoFile("[KWWK] listed the files of \(deletions.count) deleted conversations for the next launch to remove")
        return deletions.count
    }

    /// `listFilesOfDeletedConversations`, an error logged (the rows are gone already, or go anyway).
    func listFilesOfDeletedConversationsLoggingErrors(_ conversations: [DeletedConversation], _ reason: String) {
        do { try listFilesOfDeletedConversations(conversations) } catch {
            Logger.database.errorFile("[KWWK] cannot list the files of conversations removed by \(reason): \(error)")
        }
    }
}
