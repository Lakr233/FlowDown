import CloudKit
import Foundation
import WCDBSwift

package extension Storage {
    /// Deletes the rows iCloud says were deleted, in `handle`'s transaction. The files of the conversations among them go
    /// on the list of deletions first, in the same transaction, before their rows go (review of commit 10, L-2: listed
    /// once the transaction was through, an app stopped in between lost the rows and kept the files for good). A
    /// transaction rolled back after that leaves an entry noted deleted whose row is active: the launch keeps the file
    /// and takes the entry off (the conversation is "back since its delete"). When the list cannot be written, the rows
    /// of those conversations are marked deleted instead of removed (their time of change kept, so that sync goes on as
    /// before): the launch clean-up removes the file of a conversation whose row is marked deleted, and the 30-day purge
    /// removes the row later, listing its file again if it is still there. Nothing is rolled back for it: the deletions
    /// iCloud sent are not sent again.
    func handleRemoteDeleted(
        deletions: [(recordID: CKRecord.ID, recordType: CKRecord.RecordType)],
        handle: Handle,
    ) throws {
        guard !deletions.isEmpty else { return }
        try handle.run(transaction: { handle in
            var conversations: [DeletedConversation] = []
            for deletion in deletions {
                guard let (objectId, tableName) = UploadQueue.parseCKRecordID(deletion.recordID.recordName), tableName == Conversation.tableName else { continue }
                conversations += try self.deletedConversations(where: SyncColumn.objectId == objectId, handle: handle)
            }
            var unlisted: Set<String> = []
            if let files = self.filesOfDeletedConversations(conversations), !files.entries.isEmpty {
                do {
                    try FDConvStore.addPendingDeletions(files.entries, in: files.list)
                    Logger.database.infoFile("[KWWK] listed the files of \(files.entries.count) conversations deleted from iCloud for the next launch to remove")
                } catch {
                    unlisted = Set(files.entries.map(\.conversationId))
                    Logger.database.errorFile("[KWWK] cannot list the files of \(unlisted.count) conversations deleted from iCloud, their rows stay marked deleted: \(error)")
                }
            }
            for deletion in deletions {
                let recordID = deletion.recordID
                guard let (objectId, tableName) = UploadQueue.parseCKRecordID(recordID.recordName) else { continue }
                if let table = Storage.syncableTable(named: tableName) {
                    if table.tableName == Conversation.tableName, unlisted.contains(objectId.lowercased()) {
                        try handle.exec(StatementUpdate().update(table: table.tableName).set(SyncColumn.removed).to(true).where(SyncColumn.objectId == objectId))
                    } else {
                        try handle.delete(fromTable: table.tableName, where: SyncColumn.objectId == objectId)
                    }
                    Logger.syncEngine.infoFile("handleRemoteDeleted\(table.tableName) \(objectId)")
                }
                try handle.delete(fromTable: SyncMetadata.tableName, where: SyncMetadata.Properties.recordName == recordID.recordName)
            }
        })
    }

    func handleRemoteUpsert(modifications: [CKRecord]) throws {
        guard !modifications.isEmpty else { return }
        try db.run(transaction: { [self] handle in
            for modification in modifications {
                let recordID = modification.recordID
                guard let (_, tableName) = UploadQueue.parseCKRecordID(recordID.recordName) else { continue }
                // Older clients still save retired tables; skip them without storing metadata.
                guard !SyncEngine.retiredTables.contains(tableName) else {
                    Logger.syncEngine.infoFile("handleRemoteUpsert skip retired table \(tableName) record=\(recordID.recordName)")
                    continue
                }
                if let table = Storage.syncableTable(named: tableName) {
                    try upsertRemoteRow(table, serverRecord: modification, handle: handle)
                }
                try handle.insertOrReplace([SyncMetadata(record: modification)], intoTable: SyncMetadata.tableName)
            }
        })
    }

    private func upsertRemoteRow<T: Syncable>(_: T.Type, serverRecord: CKRecord, handle: Handle) throws {
        guard let payload = serverRecord.payloadData else {
            Logger.syncEngine.errorFile("handleRemoteUpsert \(T.tableName) decode payload failed record=\(serverRecord.recordID.recordName) payloadSize=-1")
            return
        }
        guard let remote = try? T.decodePayload(payload) else {
            Logger.syncEngine.errorFile("handleRemoteUpsert \(T.tableName) decode payload failed record=\(serverRecord.recordID.recordName) payloadSize=\(payload.count)")
            return
        }

        let local: T? = try? handle.getObject(fromTable: T.tableName, where: SyncColumn.objectId == remote.objectId)
        func applyLocalOnlyState(from existing: T?) {
            guard let remoteServer = remote as? ModelContextServer else { return }
            let localServer = existing as? ModelContextServer
            remoteServer.connectionStatus = localServer?.connectionStatus ?? .disconnected
            remoteServer.lastConnected = localServer?.lastConnected
            remoteServer.capabilities = localServer?.capabilities ?? .init([])
        }

        guard let local else {
            applyLocalOnlyState(from: nil)
            try? handle.insertOrReplace([remote], intoTable: T.tableName)
            return
        }

        let localMs = local.modified.millisecondsSince1970
        let remoteMs = serverRecord.lastModifiedMilliseconds
        if localMs == remoteMs { return }

        if localMs > remoteMs {
            // Re-enqueue newer local state; deleted rows must stay deletions so older server records don't resurrect them.
            let changes: UploadQueue.Changes = local.removed ? .delete : .update
            do {
                try pendingUploadEnqueue(sources: [(local, changes)], skipEnqueueHandler: true, handle: handle)
            } catch {
                if T.self == Conversation.self { throw error }
            }
            return
        }

        applyLocalOnlyState(from: local)
        try? handle.insertOrReplace([remote], intoTable: T.tableName)
    }
}
