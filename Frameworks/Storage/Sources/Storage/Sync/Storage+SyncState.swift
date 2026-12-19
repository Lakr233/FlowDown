import Foundation
import WCDBSwift

extension Storage {
    /// Clears synced tables and account-bound sync state after sign-out or account switch. The files of the conversations
    /// marked deleted (deleted with the 6.0 switch off, or before their files could be removed) go on the list of deletions
    /// first (review of commit 9, M-1); those of the others stay, as the messages since 6.0 are in them alone.
    func clearLocalData(tables: [String]) throws {
        try db.run(transaction: { handle in
            if tables.contains(Conversation.tableName) {
                let deleted = try self.deletedConversations(where: SyncColumn.removed == true, handle: handle)
                self.listFilesOfDeletedConversationsLoggingErrors(deleted, "a sign-out")
            }
            for table in tables {
                try handle.delete(fromTable: table)
            }
            if !tables.isEmpty {
                try handle.delete(fromTable: UploadQueue.tableName, where: UploadQueue.Properties.tableName.in(tables))
            }
            try handle.delete(fromTable: SyncMetadata.tableName)
            try handle.delete(fromTable: SyncDeferredDeletion.tableName)
            try self.resetUploadQueueSequence(on: handle)
        })
    }
}

package extension Storage {
    func syncMetadataUpdate(_ metadatas: [SyncMetadata], handle: Handle? = nil) throws {
        guard !metadatas.isEmpty else { return }
        if let handle {
            try handle.insertOrReplace(metadatas, intoTable: SyncMetadata.tableName)
        } else {
            try db.insertOrReplace(metadatas, intoTable: SyncMetadata.tableName)
        }
    }

    func syncMetadataRemoveAll() throws {
        try db.delete(fromTable: SyncMetadata.tableName)
    }

    func syncMetadataRemove(zoneName: String, ownerName: String, recordName: String) throws {
        try db.delete(
            fromTable: SyncMetadata.tableName,
            where: SyncMetadata.Properties.recordName == recordName
                && SyncMetadata.Properties.zoneName == zoneName
                && SyncMetadata.Properties.ownerName == ownerName,
        )
    }

    func findSyncMetadata(zoneName: String, ownerName: String, recordName: String) throws -> SyncMetadata? {
        guard hasBackingDatabase, try db.isTableExists(SyncMetadata.tableName) else { return nil }
        return try db.getObject(
            fromTable: SyncMetadata.tableName,
            where: SyncMetadata.Properties.recordName == recordName
                && SyncMetadata.Properties.zoneName == zoneName
                && SyncMetadata.Properties.ownerName == ownerName,
        )
    }

    func syncDeferredDeletionSave(_ deletions: [SyncDeferredDeletion]) throws {
        guard !deletions.isEmpty else { return }
        try db.insertOrReplace(deletions, intoTable: SyncDeferredDeletion.tableName)
    }

    func syncDeferredDeletionList(tables: [String]) throws -> [SyncDeferredDeletion] {
        guard hasBackingDatabase, !tables.isEmpty, try db.isTableExists(SyncDeferredDeletion.tableName) else { return [] }
        return try db.getObjects(
            fromTable: SyncDeferredDeletion.tableName,
            where: SyncDeferredDeletion.Properties.tableName.in(tables),
        )
    }

    func syncDeferredDeletionRemove(recordNames: [String], handle: Handle? = nil) throws {
        guard !recordNames.isEmpty else { return }
        let condition = SyncDeferredDeletion.Properties.recordName.in(recordNames)
        if let handle {
            try handle.delete(fromTable: SyncDeferredDeletion.tableName, where: condition)
        } else {
            try db.delete(fromTable: SyncDeferredDeletion.tableName, where: condition)
        }
    }
}
