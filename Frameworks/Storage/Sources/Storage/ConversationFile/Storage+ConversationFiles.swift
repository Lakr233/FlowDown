import Foundation
import WCDBSwift

/// The files of conversations whose rows the database removes for good (review of commit 9, M-1). The 6.0 path keeps a
/// conversation's messages in its file (`FDConvStore`), and the launch clean-up (`FDConvSession.removeDeletedPackages`)
/// removes a file only when the conversation was deleted on purpose: its row marked deleted, or the conversation on the
/// list of deletions (`FDConvStore.pendingDeletions`). A file whose row is gone stays, since a sign-out or an account
/// switch empties the synced tables. So where the database removes the row of a deleted conversation (a delete or Erase
/// All Data on another device, which arrive as the rows' removal; rows marked deleted and purged after 30 days or at a
/// sign-out, such as those deleted with the switch off), the conversation's file goes on the list first, as deleted
/// (`PendingDeletion.marked`), in the transaction that removes the rows, before they go (review of commit 10, L-2).
/// Erase All Data here lists every file too. Only when the root exists and the conversation has a file there; with the
/// switch off nothing else changes.
extension Storage {
    /// A conversation whose row goes: its id and its creation time, which names its file.
    package struct DeletedConversation: Sendable {
        package let id: String
        package let creation: Date

        package init(id: String, creation: Date) {
            self.id = id
            self.creation = creation
        }
    }

    /// The conversations `condition` picks, read in `handle` (before their rows go).
    func deletedConversations(where condition: WCDBSwift.Expression, handle: Handle) throws -> [DeletedConversation] {
        let rows: [Conversation] = try handle.getObjects(fromTable: Conversation.tableName, where: condition)
        return rows.map { DeletedConversation(id: $0.objectId, creation: $0.creation) }
    }

    /// The files `conversations` have under `conversationFilesRoot`, as the list's entries (marked deleted), and the list
    /// they go on. Nil without a root, or when it does not exist. A conversation's files are the package its creation
    /// time names (`FDConvStore.packageURL`) and every package under the root whose header names the conversation, found
    /// by the end of its name (`-<id8>.fdconv`), so that a file named from another time is not missed (review of commit
    /// 10), nor a second one beside the first (review of commit 11, L-b: one was listed, the other stayed for good). The
    /// app names a file from the creation time its row has in the database, which no change of the row sets again; but a
    /// session opened for a conversation whose row could not be read names it from the time it opened, and a time read
    /// back from iCloud is decoded from milliseconds. The root is looked through once per call, in the transaction that
    /// removes the rows (a few hundred folders read with thousands of conversations), and its packages are sorted by the
    /// end of their name once (`packagesByShortId`): each conversation then looks up its own, not every package (review
    /// of commit 12, L-2: Erase All Data passes every conversation).
    func filesOfDeletedConversations(_ conversations: [DeletedConversation]) -> (list: URL, entries: [FDConvStore.PendingDeletion])? {
        guard !isReadOnly, !conversations.isEmpty, let root = conversationFilesRoot?() else { return nil }
        let manager = FileManager.default
        guard manager.fileExists(atPath: root.path) else { return nil }
        let packages = Self.packagesByShortId(FDConvStore.packages(root: root))
        var entries: [FDConvStore.PendingDeletion] = []
        for conversation in conversations {
            let id = conversation.id.lowercased()
            let named = FDConvStore.packageURL(conversationId: id, creation: conversation.creation, root: root)
            let found = (manager.fileExists(atPath: named.path) ? [named] : [])
                + (packages[ConversationPackage.shortId(id)] ?? []).filter { FDConvStore.conversationId(ofPackage: $0) == id }
            var paths: Set<String> = []
            for package in found {
                guard let path = FDConvStore.relativePath(ofPackage: package, root: root), paths.insert(path).inserted else { continue }
                entries.append(FDConvStore.PendingDeletion(conversationId: id, package: path, marked: true))
            }
        }
        return (FDConvStore.pendingDeletionsURL(root: root), entries)
    }

    /// `packages` (in their order) by the conversation id their name ends with (`-<id8>.fdconv`: the part after the last
    /// "-", `ConversationPackage.shortId`). A package named otherwise is left out.
    static func packagesByShortId(_ packages: [URL]) -> [String: [URL]] {
        let ending = "." + ConversationFileFormat.packageExtension
        var byShortId: [String: [URL]] = [:]
        for package in packages {
            let name = package.lastPathComponent
            guard name.hasSuffix(ending), let dash = name.lastIndex(of: "-") else { continue }
            let shortId = String(name[name.index(after: dash)...].dropLast(ending.count))
            guard !shortId.isEmpty else { continue }
            byShortId[shortId, default: []].append(package)
        }
        return byShortId
    }

    /// Puts the files `conversations` have under `conversationFilesRoot` on the list of deletions, as deleted
    /// (`filesOfDeletedConversations`). Throws when the list cannot be written. Returns how many were listed: none
    /// without a root, or without a file there.
    @discardableResult
    func listFilesOfDeletedConversations(_ conversations: [DeletedConversation]) throws -> Int {
        guard !isReadOnly else { return 0 }
        guard let files = filesOfDeletedConversations(conversations), !files.entries.isEmpty else { return 0 }
        try FDConvStore.addPendingDeletions(files.entries, in: files.list)
        Logger.database.infoFile("[KWWK] listed the files of \(files.entries.count) deleted conversations for the next launch to remove")
        return files.entries.count
    }

    /// `listFilesOfDeletedConversations`, an error logged (the rows are gone already, or go anyway).
    func listFilesOfDeletedConversationsLoggingErrors(_ conversations: [DeletedConversation], _ reason: String) {
        do { try listFilesOfDeletedConversations(conversations) } catch {
            Logger.database.errorFile("[KWWK] cannot list the files of conversations removed by \(reason): \(error)")
        }
    }
}
