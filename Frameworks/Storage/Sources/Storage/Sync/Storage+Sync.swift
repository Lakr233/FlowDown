import CloudKit
import Foundation
import WCDBSwift

package extension Storage {
    /// Deletes the rows iCloud says were deleted. Returns the conversations among them that had a row here (their files go
    /// on the list of deletions once the transaction the caller runs this in is through, review of commit 9, M-1).
    @discardableResult
    func handleRemoteDeleted(
        deletions: [(recordID: CKRecord.ID, recordType: CKRecord.RecordType)],
        handle: Handle,
    ) throws -> [DeletedConversation] {
        guard !deletions.isEmpty else { return [] }
        var conversations: [DeletedConversation] = []
        try handle.run(transaction: { handle in
            for deletion in deletions {
                let recordID = deletion.recordID
                guard let (objectId, tableName) = UploadQueue.parseCKRecordID(recordID.recordName) else { continue }
                if let table = Storage.syncableTable(named: tableName) {
                    if table.tableName == Conversation.tableName {
                        conversations += try self.deletedConversations(where: SyncColumn.objectId == objectId, handle: handle)
                    }
                    try handle.delete(fromTable: table.tableName, where: SyncColumn.objectId == objectId)
                    Logger.syncEngine.infoFile("handleRemoteDeleted\(table.tableName) \(objectId)")
                }
                try handle.delete(fromTable: SyncMetadata.tableName, where: SyncMetadata.Properties.recordName == recordID.recordName)
            }
        })
        return conversations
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
