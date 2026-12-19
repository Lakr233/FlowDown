import Foundation

/// Retires legacy Sync Scope group preferences by resyncing any previously disabled tables once.
package enum SyncScopeMigration {
    package static let legacyGroups: [(key: String, tables: [String])] = [
        ("com.flowdown.storage.sync.group.conversations", [Conversation.tableName, Message.tableName, Attachment.tableName, ConversationSummary.tableName]),
        // Memory was removed; only delete the preference key.
        ("com.flowdown.storage.sync.group.memory", []),
        ("com.flowdown.storage.sync.group.mcp", [ModelContextServer.tableName]),
        ("com.flowdown.storage.sync.group.models", [CloudModel.tableName]),
        ("com.flowdown.storage.sync.group.templates", [ChatTemplateRecord.tableName]),
    ]

    package enum Plan: Equatable {
        case none
        case removePreferences
        case resync(tables: [String])
    }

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
        for group in legacyGroups { defaults.removeObject(forKey: group.key) }
    }
}

public extension SyncEngine {
    func migrateSyncScopeIfNeeded() async {
        await migrateSyncScopeIfNeeded(
            defaults: .standard,
            isSyncEnabled: SyncEngine.isSyncEnabled && SyncEngine.isCloudSyncSupported,
        )
    }
}

extension SyncEngine {
    package func migrateSyncScopeIfNeeded(defaults: UserDefaults, isSyncEnabled: Bool) async {
        guard !storage.isReadOnly else { return }
        switch SyncScopeMigration.plan(defaults: defaults, isSyncEnabled: isSyncEnabled) {
        case .none:
            return
        case .removePreferences:
            Logger.syncEngine.infoFile("SyncScopeMigration removing preferences, nothing to resync")
            SyncScopeMigration.removePreferences(defaults: defaults)
        case let .resync(tables):
            Logger.syncEngine.infoFile("SyncScopeMigration resyncing tables \(tables)")
            do {
                try await stopSyncIfNeeded()
                try await reloadDataForcefully()
                // Queue merged rows after the full fetch so uploads preserve server change tags.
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
