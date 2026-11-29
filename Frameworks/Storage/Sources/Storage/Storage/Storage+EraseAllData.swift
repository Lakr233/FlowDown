//
//  Storage+EraseAllData.swift
//  Storage
//

import Foundation
import WCDBSwift

public extension Storage {
    /// Erases every row of every table that syncs with iCloud, in one transaction.
    ///
    /// Each row is deleted the way deleting it on its own would: it is marked removed with a new
    /// modified time and its deletion is queued for upload. With iCloud Sync on, the deletions go
    /// to iCloud and from there to the other devices, and a copy fetched back from iCloud that is
    /// older than the deletion does not bring the row back. The removed rows stay for 30 days like
    /// any other removed row; the content of the removed messages and attachments is emptied now
    /// instead of at the next launch.
    func eraseAllData() throws {
        try db.run(transaction: { [weak self] in
            guard let self else { return }
            try executeEraseAllConversations(handle: $0)
            try markAllRemoved(CloudModel.self, handle: $0)
            try markAllRemoved(Memory.self, handle: $0)
            try markAllRemoved(ModelContextServer.self, handle: $0)
            try markAllRemoved(ChatTemplateRecord.self, handle: $0)
            try clearRemovedContent(modifiedAfter: .distantPast, handle: $0)
        })
    }
}

private extension Storage {
    /// Marks every row of a table removed and queues each deletion for upload.
    func markAllRemoved<T: Syncable & SyncQueryable>(_: T.Type, handle: Handle) throws {
        let objects: [T] = try handle.getObjects(
            fromTable: T.tableName,
            where: T.SyncQuery.removed == false,
        )
        guard !objects.isEmpty else {
            return
        }

        let modified = Date.now
        for object in objects {
            object.markModified(modified)
        }

        let update = StatementUpdate().update(table: T.tableName)
            .set(T.SyncQuery.removed)
            .to(true)
            .set(T.SyncQuery.modified)
            .to(modified)
            .where(T.SyncQuery.removed == false)
        try handle.exec(update)

        let sources: [(source: any Syncable, changes: UploadQueue.Changes)] = objects.map {
            (source: $0, changes: .delete)
        }
        try pendingUploadEnqueue(sources: sources, handle: handle)
    }
}
