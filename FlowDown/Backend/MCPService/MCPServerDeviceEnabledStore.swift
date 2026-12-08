//
//  MCPServerDeviceEnabledStore.swift
//  FlowDown
//

import Foundation
import os
import Storage

/// Stores per-device MCP server enabled states in `UserDefaults`.
///
/// Server definitions sync through Storage/iCloud, while whether a server is
/// active stays local to each device. Any server without an explicit entry on
/// this device defaults to disabled (`false`).
final class MCPServerDeviceEnabledStore: @unchecked Sendable {
    static let defaultKey = "MCP.Server.EnabledByID"

    private let defaults: UserDefaults
    private let key: String
    private let lock = OSAllocatedUnfairLock()

    init(
        defaults: UserDefaults = .standard,
        key: String = MCPServerDeviceEnabledStore.defaultKey,
    ) {
        self.defaults = defaults
        self.key = key
    }

    func isEnabled(for serverID: ModelContextServer.ID) -> Bool {
        lock.withLock {
            loadLocked()[serverID] ?? false
        }
    }

    func storedState(for serverID: ModelContextServer.ID) -> Bool? {
        lock.withLock {
            loadLocked()[serverID]
        }
    }

    func enabledServerIDs() -> Set<ModelContextServer.ID> {
        lock.withLock {
            Set(loadLocked().compactMap { $0.value ? $0.key : nil })
        }
    }

    func setEnabled(_ isEnabled: Bool, for serverID: ModelContextServer.ID) {
        lock.withLock {
            var states = loadLocked()
            states[serverID] = isEnabled
            saveLocked(states)
        }
    }

    func remove(serverID: ModelContextServer.ID) {
        lock.withLock {
            var states = loadLocked()
            guard states.removeValue(forKey: serverID) != nil else { return }
            saveLocked(states)
        }
    }

    func purge(keeping validIDs: Set<ModelContextServer.ID>) {
        lock.withLock {
            let states = loadLocked()
            let filtered = states.filter { validIDs.contains($0.key) }
            guard filtered.count != states.count else { return }
            saveLocked(filtered)
        }
    }

    func removeAll() {
        lock.withLock {
            defaults.removeObject(forKey: key)
        }
    }

    private func loadLocked() -> [ModelContextServer.ID: Bool] {
        guard let raw = defaults.dictionary(forKey: key) else { return [:] }
        var result: [ModelContextServer.ID: Bool] = [:]
        result.reserveCapacity(raw.count)
        for (id, value) in raw {
            if let boolValue = value as? Bool {
                result[id] = boolValue
            }
        }
        return result
    }

    private func saveLocked(_ states: [ModelContextServer.ID: Bool]) {
        if states.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(states, forKey: key)
        }
    }
}
