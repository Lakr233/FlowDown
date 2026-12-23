import Foundation
import Storage

/// Text of the footer under the iCloud Sync group on Settings > Data: the live sync status as its first sentence
/// (same wording and sources as the sidebar status row), then the Advanced Data Protection note.
enum DataSyncFooterModel {
    /// "Uploading 3 conversations.", "iCloud storage is full.", or, when the sidebar row would be hidden, the idle
    /// status ("Up to date with iCloud.", "Stored only on this device.").
    static func statusSentence(
        migration: MigrationProgress,
        status: DataAreaSyncStatus,
        transfer: DataAreaSyncTransfer,
        isHistoryUnread: Bool = false,
    ) -> String {
        if migration.phase == .pullingLegacyCloud, migration.completed > 0 {
            return migration.completed == 1
                ? String(localized: "Reading previous iCloud history, 1 item so far.")
                : String(format: String(localized: "Reading previous iCloud history, %lld items so far."), migration.completed)
        }
        let input = SidebarSyncStatusInput(
            migration: migration,
            uploadingConversations: transfer.uploadingConversations,
            downloadingConversations: transfer.downloadingConversations,
            issue: SidebarSyncStatusInput.issue(for: status),
        )
        if let display = SidebarSyncStatusModel.display(for: input) {
            return String(localized: "\(display.text).")
        }
        if status == .synced, isHistoryUnread {
            return String(localized: "Previous iCloud history has not been fully read. To continue, choose Migrate Data in Maintenance.")
        }
        return status.localizedDescription
    }

    /// Whether a part of the previous iCloud history is still missing, and nothing reads it now. Also a new install asks for that
    /// history when sync is on: without old data nobody is told.
    static func isHistoryUnread(_ snapshot: MigrationFlowSnapshot, hasOldData: @autoclosure () -> Bool) -> Bool {
        snapshot.legacyCloudPullDeferred && !snapshot.progress.isMigrating && hasOldData()
    }

    static func footerText(statusSentence: String) -> String {
        String(localized: "\(statusSentence) To keep your iCloud data end-to-end encrypted, turn on Advanced Data Protection for iCloud in system Settings. Turning off sync keeps your data on this device and does not delete iCloud data.")
    }

    static func footerText(
        migration: MigrationProgress,
        status: DataAreaSyncStatus,
        transfer: DataAreaSyncTransfer,
        isHistoryUnread: Bool = false,
    ) -> String {
        footerText(statusSentence: statusSentence(migration: migration, status: status, transfer: transfer, isHistoryUnread: isHistoryUnread))
    }
}

#if DEBUG
    /// Debug-only fixed states for simulator screenshots of Settings > Data and its Maintenance page.
    /// `FLOWDOWN_DATA_SYNC_PREVIEW=<synced|uploading|reading|storage-full|off>` fixes the footer status;
    /// `FLOWDOWN_LEGACY_DATA_PREVIEW=<ready|incomplete|failed|deleted>` fixes the old-data rows in Maintenance. With `ready`,
    /// confirming the deletion runs against fakes that fail in iCloud, so nothing real is deleted.
    enum DataControlPreview {
        static let syncKey = "FLOWDOWN_DATA_SYNC_PREVIEW"
        static let legacyKey = "FLOWDOWN_LEGACY_DATA_PREVIEW"

        static var syncFooter: (migration: MigrationProgress, status: DataAreaSyncStatus, transfer: DataAreaSyncTransfer)? {
            switch ProcessInfo.processInfo.environment[syncKey] {
            case "synced": (MigrationProgress(), .synced, .idle)
            case "uploading": (MigrationProgress(), .synced, DataAreaSyncTransfer(uploadingConversations: 3, downloadingConversations: 0))
            case "reading": (MigrationProgress(phase: .pullingLegacyCloud, completed: 3335), .synced, .idle)
            case "storage-full": (MigrationProgress(), .storageFull, .idle)
            case "off": (MigrationProgress(), .syncOff, .idle)
            default: nil
            }
        }

        /// `(showMigrate, showDelete)` for the fixed old-data state.
        static var legacyRows: (showMigrate: Bool, showDelete: Bool)? {
            switch ProcessInfo.processInfo.environment[legacyKey] {
            case "ready": (true, true)
            case "incomplete", "failed": (true, false)
            case "deleted": (false, false)
            default: nil
            }
        }

        static var cleanupDependencies: LegacyDataCleanup.Dependencies {
            LegacyDataCleanup.Dependencies(
                documentsDirectory: { FileManager.default.temporaryDirectory.appendingPathComponent("legacy-cleanup-preview", isDirectory: true) },
                fileManager: .default,
                closeLegacyReader: {},
                deleteCloudZone: { throw LegacyDataCleanupError.cloudDeleteFailed },
                defaults: UserDefaults(suiteName: "wiki.qaq.flowdown.legacy-cleanup-preview") ?? .standard,
            )
        }
    }
#endif
