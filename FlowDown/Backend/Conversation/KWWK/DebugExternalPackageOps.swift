#if DEBUG
    import Foundation
    import os
    import Storage

    /// Debug-only simulator verification helper for raw, uncoordinated `.fdconv` package operations in the local data
    /// area while the app runs. Completely inert unless launched with `FLOWDOWN_DEBUG_EXTERNAL_PACKAGE_OPS=1`.
    enum DebugExternalPackageOps {
        static let environmentKey = "FLOWDOWN_DEBUG_EXTERNAL_PACKAGE_OPS"
        private static let queue = DispatchQueue(label: "wiki.qaq.flowdown.debug-external-package-ops")
        private static let stashedPackage = OSAllocatedUnfairLock<(original: URL, stash: URL)?>(initialState: nil)
        private static let targetPackage = OSAllocatedUnfairLock<URL?>(initialState: nil)
        private static let newestPackage = OSAllocatedUnfairLock<URL?>(initialState: nil)

        static var isEnabled: Bool {
            ProcessInfo.processInfo.environment[environmentKey] == "1"
        }

        /// Handles `flowdown://debug-package/<op>` when enabled; returns true if consumed.
        @MainActor
        static func handleIfEnabled(_ url: URL, source: FlowDownURLSource) -> Bool {
            guard isEnabled, source == .external, url.host()?.lowercased() == "debug-package" else { return false }
            let op = url.pathComponents.dropFirst().first?.lowercased() ?? ""
            guard !op.isEmpty else { return false }
            queue.async { perform(op) }
            return true
        }

        private static func perform(_ op: String) {
            guard let root = try? FDConvSession.packageRoot() else {
                Logger.app.errorFile("[Index] DEBUG: cannot resolve package root for \(op)")
                return
            }
            let fm = FileManager.default
            do {
                switch op {
                case "seed":
                    let nowMs = ConversationTimestamp.milliseconds(of: Date())
                    let specs: [(String, Int64)] = [
                        ("Delta Log", nowMs - 40_000),
                        ("Gamma Draft", nowMs - 30_000),
                        ("Beta Plan", nowMs - 20_000),
                        ("Alpha Notes", nowMs - 10_000),
                    ]
                    var created: [String: URL] = [:]
                    for (title, ms) in specs {
                        created[title] = try writeRawPackage(title: title, creationMs: ms, root: root)
                    }
                    targetPackage.withLock { $0 = created["Beta Plan"] }
                    newestPackage.withLock { $0 = created["Alpha Notes"] }
                    Logger.app.infoFile("[Index] DEBUG: seeded \(created.count) raw packages in \(root.path)")

                case "remove":
                    guard let original = targetPackage.withLock({ $0 }), fm.fileExists(atPath: original.path) else {
                        Logger.app.errorFile("[Index] DEBUG: no target package to remove")
                        return
                    }
                    let stash = fm.temporaryDirectory.appendingPathComponent("fd-debug-removed-\(original.lastPathComponent)", isDirectory: true)
                    try? fm.removeItem(at: stash)
                    try fm.moveItem(at: original, to: stash)
                    stashedPackage.withLock { $0 = (original, stash) }
                    Logger.app.infoFile("[Index] DEBUG: moved package out of container: \(original.lastPathComponent)")

                case "restore":
                    guard let pair = stashedPackage.withLock({ $0 }), fm.fileExists(atPath: pair.stash.path) else {
                        Logger.app.errorFile("[Index] DEBUG: no stashed package to restore")
                        return
                    }
                    try fm.createDirectory(at: pair.original.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: pair.stash, to: pair.original)
                    stashedPackage.withLock { $0 = nil }
                    Logger.app.infoFile("[Index] DEBUG: restored package into container: \(pair.original.lastPathComponent)")

                case "corrupt":
                    guard let target = targetPackage.withLock({ $0 }) else {
                        Logger.app.errorFile("[Index] DEBUG: no target package to corrupt")
                        return
                    }
                    let jsonl = ConversationPackage.jsonlURL(package: target)
                    let before = (try? fm.attributesOfItem(atPath: jsonl.path)[.modificationDate] as? Date) ?? Date()
                    try Data("corrupted externally \(UUID().uuidString)\n".utf8).write(to: jsonl)
                    try fm.setAttributes([.modificationDate: before.addingTimeInterval(2)], ofItemAtPath: jsonl.path)
                    Logger.app.infoFile("[Index] DEBUG: corrupted existing package jsonl: \(target.lastPathComponent)")

                case "corrupt-new":
                    guard let newest = newestPackage.withLock({ $0 }) else {
                        Logger.app.errorFile("[Index] DEBUG: no day folder for corrupt-new")
                        return
                    }
                    let broken = newest.deletingLastPathComponent().appendingPathComponent("corrupt-sample.fdconv", isDirectory: true)
                    try? fm.removeItem(at: broken)
                    try fm.createDirectory(at: broken, withIntermediateDirectories: true)
                    try Data("not a valid fdconv header\n".utf8).write(to: ConversationPackage.jsonlURL(package: broken))
                    Logger.app.infoFile("[Index] DEBUG: dropped brand-new corrupt package: \(broken.lastPathComponent)")

                case "duplicate":
                    guard let newest = newestPackage.withLock({ $0 }), fm.fileExists(atPath: newest.path) else {
                        Logger.app.errorFile("[Index] DEBUG: no package to duplicate")
                        return
                    }
                    let copy = newest.deletingLastPathComponent().appendingPathComponent("duplicate-copy.fdconv", isDirectory: true)
                    try? fm.removeItem(at: copy)
                    try fm.copyItem(at: newest, to: copy)
                    Logger.app.infoFile("[Index] DEBUG: copied duplicate package: \(copy.lastPathComponent)")

                case "noop":
                    Logger.app.infoFile("[Index] DEBUG: noop resume")

                default:
                    Logger.app.errorFile("[Index] DEBUG: unknown package op \(op)")
                }
            } catch {
                Logger.app.errorFile("[Index] DEBUG: package op \(op) failed: \(error.logCode)")
            }
        }

        private static func writeRawPackage(title: String, creationMs: Int64, root: URL) throws -> URL {
            let id = FDConvStore.newId()
            let header = PISessionHeader(id: id, timestamp: ConversationTimestamp.string(milliseconds: creationMs))
            var data = try ConversationFileWriter.newFile(header: header)
            let userId = FDConvStore.newId()
            let userEntry = ConversationEntry(
                id: userId,
                parentId: nil,
                timestamp: ConversationTimestamp.string(milliseconds: creationMs + 1),
                body: .message(.user(PIUserMessage(content: .blocks([.text(PITextContent(text: "Sample message for \(title)"))]), timestamp: creationMs + 1))),
            )
            data = try ConversationFileWriter.appending(userEntry, to: data)
            let info = ConversationInfo(title: title, autoRename: false)
            var tick: Int64 = 2
            for record in info.records(parentId: userId) {
                let entry = ConversationEntry(
                    id: record.id,
                    parentId: record.parentId,
                    timestamp: ConversationTimestamp.string(milliseconds: creationMs + tick),
                    body: record.body,
                )
                data = try ConversationFileWriter.appending(entry, to: data)
                tick += 1
            }
            let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: creationMs)
            let stage = FileManager.default.temporaryDirectory.appendingPathComponent("fd-debug-stage-\(id).fdconv", isDirectory: true)
            try? FileManager.default.removeItem(at: stage)
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
            try data.write(to: ConversationPackage.jsonlURL(package: stage))
            try FileManager.default.createDirectory(at: package.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: stage, to: package)
            return package
        }
    }
#endif
