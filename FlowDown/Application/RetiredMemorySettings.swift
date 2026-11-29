//
//  RetiredMemorySettings.swift
//  FlowDown
//
//  Leftovers of the removed Memory feature.
//

import ConfigurableKit
import Foundation

/// The app no longer has Memory. Its saved switches are deleted at launch;
/// once gone, this does nothing. The memories themselves went with the
/// database table (`MigrationV7ToV8` in Storage).
enum RetiredMemorySettings {
    /// The Memory switch.
    static let memoryEnabledKey = "app.memory.enabled"
    /// The Proactive Memory Context menu.
    static let proactiveScopeKey = "app.memory.proactive.provision.scope"
    /// The per-tool switches the Memory switch replaced. Versions with the
    /// Memory switch removed them already; a device that skipped those
    /// versions may still have them.
    static let legacyToolKeys: [String] = [
        "wiki.qaq.ModelTools.StoreMemoryTool.enabled",
        "wiki.qaq.ModelTools.RecallMemoryTool.enabled",
        "wiki.qaq.ModelTools.ListMemoriesTool.enabled",
        "wiki.qaq.ModelTools.UpdateMemoryTool.enabled",
        "wiki.qaq.ModelTools.DeleteMemoryTool.enabled",
    ]

    static var keys: [String] {
        [memoryEnabledKey, proactiveScopeKey] + legacyToolKeys
    }

    static func remove(storage: KeyValueStorage = ConfigurableKit.storage) {
        for key in keys {
            storage.setValue(nil, forKey: key)
        }
    }
}
