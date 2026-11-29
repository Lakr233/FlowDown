//
//  SyncPreferences.swift
//  Storage
//
//  Created by AI on 2025/10/22.
//

import Foundation

/// User preferences controlling iCloud sync behavior.
public enum SyncPreferences {
    // MARK: - Keys

    private static let manualSyncKey = "com.flowdown.storage.sync.manual.enabled"

    // MARK: - Manual Mode

    public static var isManualSyncEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: manualSyncKey) }
        set { UserDefaults.standard.set(newValue, forKey: manualSyncKey) }
    }
}
