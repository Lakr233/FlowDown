//
//  SyncScopeMigration.swift
//  Storage
//

import Foundation

/// Retires the Sync Scope preferences that let earlier versions keep groups of tables out of iCloud.
///
/// Every table syncs now. A group that was turned off never uploaded its rows, and the change token
/// moved past the records other devices saved for it, so a device that had one off while sync was on
/// fetches everything again and queues every row of that group for upload, once.
package enum SyncScopeMigration {
    /// The preference key each group was stored under, and the tables the group covered.
    package static let legacyGroups: [(key: String, tables: [String])] = [
        (
            "com.flowdown.storage.sync.group.conversations",
            [Conversation.tableName, Message.tableName, Attachment.tableName, ConversationSummary.tableName]
        ),
        // Memory was removed, so turning its group off left nothing to sync again; the key is only removed.
        ("com.flowdown.storage.sync.group.memory", []),
        ("com.flowdown.storage.sync.group.mcp", [ModelContextServer.tableName]),
        ("com.flowdown.storage.sync.group.models", [CloudModel.tableName]),
        ("com.flowdown.storage.sync.group.templates", [ChatTemplateRecord.tableName]),
    ]

    package enum Plan: Equatable {
        /// No group preference is stored, so the device never changed Sync Scope or already migrated.
        case none
        /// Preferences are stored but nothing has to sync again: every group was on, or sync is off.
        case removePreferences
        /// Some groups were off while sync is on: fetch everything, queue these tables for upload,
        /// then remove the preferences.
        case resync(tables: [String])
    }

    /// Decides what the stored Sync Scope preferences need. An earlier version read a missing or
    /// non-Bool value as on, so only a stored `false` marks a group as off.
    package static func plan(defaults: UserDefaults, isSyncEnabled: Bool) -> Plan {
        let stored = legacyGroups.filter { defaults.object(forKey: $0.key) != nil }
        guard !stored.isEmpty else { return .none }

        let excludedTables = stored
            .filter { defaults.object(forKey: $0.key) as? Bool == false }
            .flatMap(\.tables)
        guard isSyncEnabled, !excludedTables.isEmpty else { return .removePreferences }
        return .resync(tables: excludedTables)
    }

    package static func removePreferences(defaults: UserDefaults) {
        for group in legacyGroups {
            defaults.removeObject(forKey: group.key)
        }
    }
}

public extension SyncEngine {
    /// Finishes the removal of Sync Scope on the first launch after upgrading; later launches do nothing.
    ///
    /// Call it before the launch fetch. A failed fetch keeps the preferences, so the next launch tries again.
    func migrateSyncScopeIfNeeded() async {
        await migrateSyncScopeIfNeeded(
            defaults: .standard,
            isSyncEnabled: SyncEngine.isSyncEnabled && SyncEngine.isCloudSyncSupported,
        )
    }
}

extension SyncEngine {
    package func migrateSyncScopeIfNeeded(defaults: UserDefaults, isSyncEnabled: Bool) async {
        switch SyncScopeMigration.plan(defaults: defaults, isSyncEnabled: isSyncEnabled) {
        case .none:
            return

        case .removePreferences:
            Logger.syncEngine.infoFile("SyncScopeMigration removing preferences, nothing to resync")
            SyncScopeMigration.removePreferences(defaults: defaults)

        case let .resync(tables):
            Logger.syncEngine.infoFile("SyncScopeMigration resyncing tables \(tables)")
            do {
                // The same path as turning a group back on: the change token moved past the records
                // dropped while the group was off, so fetch from a nil token. It applies the kept deletions
                // first, then merges every remote record by its modified time.
                try await stopSyncIfNeeded()
                try await reloadDataForcefully()
                // Queue the merged rows after the fetch, so each one goes out with its current modified time
                // over the record and change tag the fetch stored, or as a new record when iCloud has none.
                try storage.pendingUploadEnqueueAll(tables: tables)
            } catch {
                Logger.syncEngine.errorFile("SyncScopeMigration failed, retrying next launch: \(error)")
                return
            }
            SyncScopeMigration.removePreferences(defaults: defaults)
            Logger.syncEngine.infoFile("SyncScopeMigration finished")
        }
    }
}
