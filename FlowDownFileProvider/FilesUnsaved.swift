#if !targetEnvironment(macCatalyst)

    #if FLOWDOWN_UNIT_TESTS
        @preconcurrency @testable import FlowDown
    #endif
    import Foundation
    import os
    import Storage

    /// Why what another app wrote into an item was not saved.
    struct FilesUnsavedReason: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case containsKey, modelFormat, damaged, failed }

        var kind: Kind
        /// The system error, for the log.
        var domain: String
        var code: Int
        var atMs: Int64

        func sentence(_ text: FilesText) -> String {
            switch kind {
            case .containsKey: text.modelContainsKey
            case .modelFormat: text.modelFormatWrong
            case .damaged: text.changeDamaged
            case .failed: text.changeFailed
            }
        }
    }

    /// Changes that could not be saved: why, by item, so Files shows it on the item, and what was written, kept aside.
    /// Files gives an extension no way to answer a save with an error.
    final class FilesUnsavedStore: Sendable {
        /// The person may never save the item again, and an old mark tells nothing any more.
        static let lifetimeMs: Int64 = 7 * 86_400_000

        private let stateFolder: URL
        private let stateURL: URL
        private let lock = OSAllocatedUnfairLock()

        init(stateFolder: URL) {
            self.stateFolder = stateFolder
            stateURL = stateFolder.appendingPathComponent(FileProviderBridgeContract.unsavedStateFileName, isDirectory: false)
        }

        func all(nowMs: Int64) -> [String: FilesUnsavedReason] {
            lock.withLock { read() }.filter { nowMs - $0.value.atMs < Self.lifetimeMs }
        }

        func set(_ reason: FilesUnsavedReason?, for identifier: String) throws {
            try lock.withLock {
                var all = read()
                guard all[identifier] != nil || reason != nil else { return }
                all[identifier] = reason
                try write(all)
            }
        }

        /// For items that are gone.
        func clear(where isGone: (String) -> Bool) throws {
            try lock.withLock {
                let all = read(), left = all.filter { !isGone($0.key) }
                if left.count != all.count { try write(left) }
            }
        }

        /// Keeps a copy of what was written (`FilesUnsavedFolder`).
        func keep(_ url: URL, atMs: Int64, secretStripping: FilesUnsavedFolder.SecretStrippingMode = .automatic) throws {
            try FilesUnsavedFolder.keep(
                url,
                as: url.lastPathComponent,
                atMs: atMs,
                stateFolder: stateFolder,
                secretStripping: secretStripping,
            )
        }

        private func write(_ all: [String: FilesUnsavedReason]) throws {
            try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(all).write(to: stateURL, options: .atomic)
        }

        private func read() -> [String: FilesUnsavedReason] {
            (try? Data(contentsOf: stateURL)).flatMap { try? JSONDecoder().decode([String: FilesUnsavedReason].self, from: $0) } ?? [:]
        }
    }

#endif
