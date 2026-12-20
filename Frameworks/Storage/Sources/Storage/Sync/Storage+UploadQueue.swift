import Foundation
import WCDBSwift

package extension Storage {
    /// Writes rows that differ from local copies and queues their changes for upload, oldest first.
    func putSyncable<T: Syncable>(_ objects: [T], restoreInsertModified: Bool = true, skipSync: Bool = false) throws {
        guard !objects.isEmpty else { return }
        let modified = Date.now

        try runTransaction { [self] handle in
            let existing: [T] = try handle.getObjects(fromTable: T.tableName, where: SyncColumn.objectId.in(objects.map(\.objectId)))
            let localByID = Dictionary(uniqueKeysWithValues: existing.map { ($0.objectId, $0) })

            var inserted: [T] = []
            var updated: [T] = []
            var deleted: [T] = []
            for obj in objects {
                if let local = localByID[obj.objectId] {
                    if obj.removed { deleted.append(obj) }
                    else if obj.modified > local.modified { updated.append(obj) }
                } else {
                    inserted.append(obj)
                }
            }
            guard !inserted.isEmpty || !updated.isEmpty || !deleted.isEmpty else { return }

            if restoreInsertModified { inserted.forEach { $0.markModified($0.creation) } }
            try handle.insertOrReplace(inserted + updated, intoTable: T.tableName)
            if !deleted.isEmpty {
                try execMarkRemoved(table: T.tableName, modified: modified, where: SyncColumn.objectId.in(deleted.map(\.objectId)), handle: handle)
            }
            guard !skipSync else { return }

            var changes: [(any Syncable, UploadQueue.Changes)] =
                inserted.map { ($0, .insert) } + updated.map { ($0, .update) } + deleted.map { ($0, .delete) }
            changes.sort { $0.0.modified < $1.0.modified }
            try pendingUploadEnqueue(sources: changes, handle: handle)
        }
    }

    func pendingUploadEnqueue(
        sources: [(source: any Syncable, changes: UploadQueue.Changes)],
        skipEnqueueHandler: Bool = false,
        handle: Handle? = nil,
    ) throws {
        guard !isReadOnly, !sources.isEmpty else { return }
        if let handle { try enqueueUpload(sources, on: handle) } else { try enqueueUpload(sources, on: db) }
        if !skipEnqueueHandler { uploadQueueEnqueueHandler?() }
    }

    private func enqueueUpload<E: StorageExecutor>(_ sources: [(source: any Syncable, changes: UploadQueue.Changes)], on executor: E) throws {
        guard !isReadOnly else { return }
        var nextId = try Self.maxUploadQueueId(on: executor) + 1
        let queues = try sources.map { source, changes -> UploadQueue in
            let item = try UploadQueue(source: source, changes: changes)
            item.id = nextId
            nextId += 1
            return item
        }
        try executor.insert(queues, intoTable: UploadQueue.tableName)
    }

    private static func maxUploadQueueId<E: StorageExecutor>(on executor: E) throws -> Int64 {
        let row = try executor.getRow(on: UploadQueue.Properties.id.max(), fromTable: UploadQueue.tableName)
        precondition(row.count == 1, "unexpected result shape when reading max upload queue id")
        return row[0].int64Value
    }

    func pendingUploadDequeue(by deleting: [(queueId: UploadQueue.ID, objectId: String, tableName: String)], handle: Handle) throws {
        guard !deleting.isEmpty else { return }
        try runTransaction(handle: handle) { handle in
            for item in deleting {
                try handle.delete(
                    fromTable: UploadQueue.tableName,
                    where: UploadQueue.Properties.id <= item.queueId
                        && UploadQueue.Properties.tableName == item.tableName
                        && UploadQueue.Properties.objectId == item.objectId,
                )
            }
        }
    }

    func pendingUploadDequeueDeleted(by deleting: [(objectId: String, tableName: String)], handle: Handle? = nil) throws {
        guard !deleting.isEmpty else { return }
        try runTransaction(handle: handle) { handle in
            for item in deleting {
                try handle.delete(
                    fromTable: UploadQueue.tableName,
                    where: UploadQueue.Properties.tableName == item.tableName && UploadQueue.Properties.objectId == item.objectId,
                )
                let recordName = "\(item.objectId)\(UploadQueue.CKRecordIDSeparator)\(item.tableName)"
                try handle.delete(fromTable: SyncMetadata.tableName, where: SyncMetadata.Properties.recordName == recordName)
            }
        }
    }

    func pendingUploadChangeState(by changes: [(queueId: UploadQueue.ID, state: UploadQueue.State)]) throws {
        guard !changes.isEmpty else { return }
        try runTransaction { handle in
            for (state, group) in Dictionary(grouping: changes, by: \.state) {
                let ids = group.map(\.queueId)
                let update = StatementUpdate().update(table: UploadQueue.tableName)
                if case .failed = state {
                    update.set(UploadQueue.Properties.failCount).to(UploadQueue.Properties.failCount + 1)
                        .set(UploadQueue.Properties.state).to(UploadQueue.State.pending)
                        .where(UploadQueue.Properties.id.in(ids))
                } else {
                    update.set(UploadQueue.Properties.state).to(state).where(UploadQueue.Properties.id.in(ids))
                }
                try handle.exec(update)
            }
        }
    }

    /// Resets `uploading`/`failed` rows below `maxFailCount` back to `pending` on launch.
    func pendingUploadRestToPendingState(handle: Handle) throws {
        let update = StatementUpdate().update(table: UploadQueue.tableName)
            .set(UploadQueue.Properties.state).to(UploadQueue.State.pending)
            .where(
                UploadQueue.Properties.state.in([UploadQueue.State.uploading, UploadQueue.State.failed])
                    && UploadQueue.Properties.failCount < UploadQueue.maxFailCount,
            )
        try handle.exec(update)
    }

    func pendingUploadList(tables: [String], batchSize: Int = 0) -> [UploadQueue] {
        guard hasBackingDatabase, !tables.isEmpty, let select = try? db.prepareSelect(of: UploadQueue.self, fromTable: UploadQueue.tableName) else { return [] }
        let subSelect = StatementSelect()
            .select(UploadQueue.Properties.id.max())
            .from(UploadQueue.tableName)
            .where(
                UploadQueue.Properties.tableName.in(tables)
                    && UploadQueue.Properties.state == UploadQueue.State.pending
                    && UploadQueue.Properties.failCount < UploadQueue.maxFailCount,
            )
            .group(by: UploadQueue.Properties.objectId)
            .order(by: UploadQueue.Properties.creation.order(.ascending))
        if batchSize > 0 { subSelect.limit(batchSize) }

        guard let rows = try? db.getRows(from: subSelect), !rows.isEmpty else { return [] }
        select.where(UploadQueue.Properties.id.in(rows.map { $0[0].int64Value }))
            .order(by: [UploadQueue.Properties.id.order(.ascending)])
        do { return try select.allObjects() } catch {
            Logger.database.errorFile("query pending upload error: \(error)")
            return []
        }
    }

    func pendingUploadList(queueIds: [UploadQueue.ID], queryRealObject: Bool = false) -> [UploadQueue] {
        guard hasBackingDatabase, let select = try? db.prepareSelect(of: UploadQueue.self, fromTable: UploadQueue.tableName) else { return [] }
        select.where(
            UploadQueue.Properties.id.in(queueIds)
                && UploadQueue.Properties.state != UploadQueue.State.finish
                && UploadQueue.Properties.failCount < UploadQueue.maxFailCount,
        ).order(by: [UploadQueue.Properties.id.order(.ascending)])

        guard let objects: [UploadQueue] = try? select.allObjects() else { return [] }
        if queryRealObject {
            for item in objects {
                if let table = Storage.syncableTable(named: item.tableName) {
                    item.realObject = fetchRealObject(table, objectId: item.objectId)
                }
            }
        }
        return objects
    }

    private func fetchRealObject<T: Syncable>(_: T.Type, objectId: String) -> (any Syncable)? {
        let object: T? = try? db.getObject(fromTable: T.tableName, where: SyncColumn.objectId == objectId)
        return object
    }

    func reinitializeUploadQueue() throws {
        let start = Date.now
        Logger.database.infoFile("[*] reinitializeUploadQueue begin")
        try db.run(transaction: { [self] handle in
            try handle.delete(fromTable: UploadQueue.tableName)
            try Storage.enqueueAllRows(for: Storage.syncableTables, db: db, handle: handle)
        })
        Logger.database.infoFile("[*] reinitializeUploadQueue end elapsed \(Int(Date.now.timeIntervalSince(start) * 1000.0))ms")
    }

    func pendingUploadEnqueueAll(tables: [String]) throws {
        guard !isReadOnly else { return }
        let matched = Storage.syncableTables.filter { tables.contains($0.tableName) }
        try db.run(transaction: { [self] handle in
            try Storage.enqueueAllRows(for: matched, db: db, handle: handle)
        })
        uploadQueueEnqueueHandler?()
    }

    static func enqueueAllRows(for tables: [any Syncable.Type], db: Database, handle: Handle? = nil) throws {
        let currentMax = if let handle { try maxUploadQueueId(on: handle) } else { try maxUploadQueueId(on: db) }
        var nextId = currentMax + 1
        for table in tables where try db.isTableExists(table.tableName) {
            nextId = try enqueueRows(of: table, db: db, handle: handle, startId: nextId)
        }
    }

    private static func enqueueRows<T: Syncable>(of _: T.Type, db: Database, handle: Handle?, startId: Int64) throws -> Int64 {
        let batchSize = 500
        var nextId = startId
        var lastObjectId: String?
        var lastCreation: Date?

        while true {
            var finished = false
            func processPage(_ pageHandle: Handle) throws {
                // Page by (creation, objectId) so rows sharing a timestamp are read once.
                let order: [any OrderingTermConvertible] = [SyncColumn.creation.order(.ascending), SyncColumn.objectId.order(.ascending)]
                let condition: WCDBSwift.Expression? = if let lastObjectId, let lastCreation {
                    SyncColumn.creation > lastCreation || (SyncColumn.creation == lastCreation && SyncColumn.objectId > lastObjectId)
                } else {
                    nil
                }
                let objects: [T] = try pageHandle.getObjects(fromTable: T.tableName, where: condition, orderBy: order, limit: batchSize)
                guard !objects.isEmpty else {
                    finished = true
                    return
                }
                lastObjectId = objects.last?.objectId
                lastCreation = objects.last?.creation
                let queues = try objects.map { obj -> UploadQueue in
                    let queue = try UploadQueue(source: obj, changes: obj.removed ? .delete : .insert)
                    queue.id = nextId
                    nextId += 1
                    return queue
                }
                try pageHandle.insert(queues, intoTable: UploadQueue.tableName)
                if objects.count < batchSize { finished = true }
            }

            if let handle { try processPage(handle) } else { try db.run(transaction: processPage) }
            if finished { break }
        }
        return nextId
    }
}
