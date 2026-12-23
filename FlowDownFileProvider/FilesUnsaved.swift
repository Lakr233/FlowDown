#if !targetEnvironment(macCatalyst)

    #if FLOWDOWN_UNIT_TESTS
        @preconcurrency @testable import FlowDown
    #endif
    import Foundation
    import os
    import Storage

    /// Why what another app wrote into an item was not saved.
    struct FilesUnsavedReason: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case containsKey, damaged, failed }

        var kind: Kind
        /// The system error, for `failed`.
        var domain: String
        var code: Int
        var atMs: Int64

        func sentence(_ text: FilesText) -> String {
            switch kind {
            case .containsKey: text.modelContainsKey
            case .damaged: text.changeDamaged
            case .failed: text.changeFailed(FilesErrorCause(domain: domain, code: code))
            }
        }
    }

    /// Changes that could not be saved: why, by item, so Files shows it on the item, and what was written, kept aside.
    /// Files gives an extension no way to answer a save with an error.
    final class FilesUnsavedStore: Sendable {
        /// The person may never save the item again, and an old mark tells nothing any more.
        static let lifetimeMs: Int64 = 7 * 86_400_000
        static let keptCount = 20

        private let folderURL: URL
        private let stateURL: URL
        private let lock = OSAllocatedUnfairLock()

        init(stateFolder: URL) {
            folderURL = stateFolder.appendingPathComponent(FileProviderBridgeContract.unsavedFolderName, isDirectory: true)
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
                try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(all).write(to: stateURL, options: .atomic)
            }
        }

        /// Keeps a copy of what was written. A model with a key is kept without it, or not at all when it cannot be taken out.
        func keep(_ url: URL, containsKey: Bool, atMs: Int64) throws {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            let kept = folderURL.appendingPathComponent("\(atMs)-\(UUID().uuidString.prefix(8))-\(url.lastPathComponent)")
            if containsKey {
                guard case let .usable(_, data, _) = try FilesModelFile(data: Data(contentsOf: url)),
                      !CloudModelSecretSanitizer.hasPlaintextSecrets(in: data) else { return }
                try data.write(to: kept, options: .atomic)
            } else {
                try FileManager.default.copyItem(at: url, to: kept)
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: folderURL.path).sorted()
            for name in names.dropLast(Self.keptCount) { try? FileManager.default.removeItem(at: folderURL.appendingPathComponent(name)) }
        }

        private func read() -> [String: FilesUnsavedReason] {
            (try? Data(contentsOf: stateURL)).flatMap { try? JSONDecoder().decode([String: FilesUnsavedReason].self, from: $0) } ?? [:]
        }
    }

#endif
