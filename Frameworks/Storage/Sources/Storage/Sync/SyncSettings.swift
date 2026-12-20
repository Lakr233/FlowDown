import Foundation

/// WCDB-free sync preferences and legacy CloudKit wire constants shared by FlowDown 6.0 (`DataAreaSetup`,
/// `LegacyCloudKitPuller`) and 5.x (`SyncEngine`, `UploadQueue`).
///
/// `syncEnabledDefaultsKey` MUST keep the exact 5.x UserDefaults key (`"com.flowdown.storage.sync.manually.enabled"`)
/// so users upgrading from 5.x to 6.0 inherit their existing iCloud Sync toggle seamlessly.
public enum SyncSettings {
    public static let syncEnabledDefaultsKey = "com.flowdown.storage.sync.manually.enabled"

    /// Tables synced by earlier versions and retired; ignored during read-only legacy CloudKit pulls.
    public static let retiredTables: Set<String> = ["Memory"]

    /// Separator used in legacy 5.x `FlowDownSync` `CKRecord.ID.recordName` (`"<objectId>:<tableName>"`).
    public static let ckRecordIDSeparator: String = ":"

    public static var isSyncEnabled: Bool {
        UserDefaults.standard.bool(forKey: syncEnabledDefaultsKey)
    }

    public static func setSyncEnabled(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: syncEnabledDefaultsKey)
    }

    public static var isCloudSyncSupported: Bool {
        #if targetEnvironment(simulator)
            return false
        #else
            return true
        #endif
    }

    public static func isCloudSyncSupported(containerIdentifier _: String?) -> Bool {
        isCloudSyncSupported
    }

    /// Parses a legacy `FlowDownSync` `CKRecord.ID.recordName` (`"<objectId>:<tableName>"`).
    public static func parseCKRecordID(_ recordID: String) -> (objectId: String, tableName: String)? {
        let splits = recordID.split(separator: ckRecordIDSeparator)
        guard splits.count == 2 else { return nil }
        return (String(splits[0]), String(splits[1]))
    }
}
