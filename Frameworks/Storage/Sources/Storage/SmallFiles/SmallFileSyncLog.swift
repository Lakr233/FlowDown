import Foundation
import os

/// What the log said last of the models, tool servers, templates or accounts of a data area (`[Sync]`, see `SyncLog`): they are read
/// again often, and only what changed is said. The time is the one a file says it was changed at, the same on every device.
public final class SmallFileSyncLog: Sendable {
    private struct Told: Equatable {
        var areaRootPath: String
        var times: [String: Int64] = [:]
        var waiting = 0
        var unreadable = 0
    }

    private let told = OSAllocatedUnfairLock<Told?>(initialState: nil)

    public init() {}

    public func note<T: SmallFilePayload>(_ result: SmallFileLoadResult<T>, areaRootPath: String) {
        var now = Told(areaRootPath: areaRootPath, waiting: result.downloadingFiles.count, unreadable: result.unreadableFiles.count)
        for item in result.items {
            let id = item.fileObjectId.lowercased()
            if !result.deletedIds.contains(id) { now.times[id] = item.effectiveModifiedMs }
        }
        let latest = now
        let before = told.withLock { told -> Told? in
            defer { told = latest }
            return told
        }
        guard before != latest else { return }
        let known = before?.areaRootPath == areaRootPath ? before?.times ?? [:] : [:]
        let added = latest.times.filter { known[$0.key] == nil }
        let changed = latest.times.filter { id, time in known[id].map { $0 != time } ?? false }
        let removed = known.filter { latest.times[$0.key] == nil }
        var text = "\(T.kind.folderName.lowercased()) total=\(latest.times.count) added=\(added.count) changed=\(changed.count) "
            + "removed=\(removed.count) waiting=\(latest.waiting) unreadable=\(latest.unreadable)"
        if added.count + changed.count + removed.count <= SyncLog.namedLimit {
            for (sign, files) in [("+", added), ("~", changed), ("-", removed)] {
                for (id, time) in files.sorted(by: { $0.key < $1.key }) { text += " \(sign)\(SyncLog.name(id))@\(SyncLog.time(time))" }
            }
        }
        SyncLog.info(text)
    }
}
