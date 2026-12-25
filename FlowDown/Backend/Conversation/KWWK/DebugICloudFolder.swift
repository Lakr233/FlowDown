#if DEBUG
    import Foundation
    import os
    import Storage

    /// Debug-only stand-in for iCloud on the simulator, which has none: launch with `FLOWDOWN_DEBUG_ICLOUD=1` and a plain
    /// folder in Application Support is the app's iCloud container, signed in. Needed at every launch; without it the
    /// app is signed out.
    ///
    /// Other launch values, done once before the data opens:
    /// - `FLOWDOWN_DEBUG_ICLOUD_SEED=<count>`: that many conversations and two models, when there are none. The oldest is
    ///   not downloaded.
    /// - `FLOWDOWN_DEBUG_ICLOUD_REPLY=<title>`: another device added a message to the conversation of that title.
    /// - `FLOWDOWN_DEBUG_ICLOUD_ARRIVE=1`: what was not downloaded is now.
    enum DebugICloudFolder {
        private static let didPrepare = OSAllocatedUnfairLock(initialState: false)

        static func environment(syncEnabled: Bool) -> DataAreaEnvironment? {
            let values = ProcessInfo.processInfo.environment
            guard values["FLOWDOWN_DEBUG_ICLOUD"] == "1" else { return nil }
            let container = URL.applicationSupportDirectory.appendingPathComponent("DebugICloud", isDirectory: true)
            let isFirst = didPrepare.withLock { done in
                defer { done = true }
                return !done
            }
            if isFirst {
                do {
                    try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
                    try prepare(container, values)
                } catch { Logger.app.errorFile("[FilesCopy] DEBUG: cannot prepare the iCloud folder: \(error.logCode)") }
            }
            return DataAreaEnvironment(ubiquityContainer: container, ubiquityIdentityToken: Data("debug-account".utf8), syncEnabled: syncEnabled, isDebug: true)
        }

        private static func prepare(_ container: URL, _ values: [String: String]) throws {
            let area = container.appendingPathComponent(DataAreaLayout.iCloudFolderName(isDebug: true), isDirectory: true)
            let root = area.appendingPathComponent(DataAreaLayout.conversations, isDirectory: true)
            let away = container.appendingPathComponent("NotDownloaded", isDirectory: true)
            let manager = FileManager.default

            if let count = values["FLOWDOWN_DEBUG_ICLOUD_SEED"].flatMap(Int.init), count > 0, !manager.fileExists(atPath: root.path) {
                let now = ConversationTimestamp.milliseconds(of: Date())
                for index in 0 ..< count {
                    let package = try writeConversation(number: index + 1, created: now - Int64(index) * 3_600_000 - 60000, root: root)
                    guard index == count - 1, count > 1 else { continue }
                    try manager.createDirectory(at: away, withIntermediateDirectories: true)
                    try manager.moveItem(at: package, to: away.appendingPathComponent(package.lastPathComponent, isDirectory: true))
                    try Data().write(to: FilesCopy.placeholderURL(for: package))
                }
                let models = area.appendingPathComponent(DataAreaLayout.models, isDirectory: true)
                try manager.createDirectory(at: models, withIntermediateDirectories: true)
                for (id, name) in [("debug-model-1", "Fast Model"), ("debug-model-2", "Smart Model")] {
                    let model = CloudModelFile(
                        objectId: id, deviceId: "debug", model_identifier: "debug/\(id)", model_list_endpoint: "", creation: Date(), modified: Date(),
                        endpoint: "https://api.example.com/v1/chat/completions", name: name, modifiedMs: now - 3_600_000,
                    )
                    try model.encode().write(to: models.appendingPathComponent(SmallFileKind.model.fileName(for: id)))
                }
            }
            if let title = values["FLOWDOWN_DEBUG_ICLOUD_REPLY"] {
                for package in packages(root) {
                    let url = ConversationPackage.jsonlURL(package: package)
                    guard let data = try? Data(contentsOf: url) else { continue }
                    let contents = ConversationFileContents.parse(data)
                    guard ConversationInfo(contents: contents).title == title else { continue }
                    let last = contents.lines.compactMap(\.id).last
                    try ConversationFileWriter.appending(message("From another device", after: last, at: Date()), to: data).write(to: url)
                }
            }
            if values["FLOWDOWN_DEBUG_ICLOUD_ARRIVE"] == "1" {
                for case let placeholder as URL in manager.enumerator(at: root, includingPropertiesForKeys: nil) ?? .init() {
                    guard let name = DataAreaItems.placeholderTarget(placeholder.lastPathComponent) else { continue }
                    let package = placeholder.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
                    try manager.moveItem(at: away.appendingPathComponent(name, isDirectory: true), to: package)
                    try manager.removeItem(at: placeholder)
                }
            }
        }

        private static func packages(_ root: URL) -> [URL] {
            (manager.subpaths(atPath: root.path) ?? []).filter { $0.hasSuffix("." + ConversationFileFormat.packageExtension) }
                .map { root.appendingPathComponent($0, isDirectory: true) }
        }

        private static var manager: FileManager { .default }

        private static func writeConversation(number: Int, created: Int64, root: URL) throws -> URL {
            let id = UUID().uuidString.lowercased()
            var data = try ConversationFileWriter.newFile(header: PISessionHeader(id: id, timestamp: ConversationTimestamp.string(milliseconds: created)))
            let date = Date(timeIntervalSince1970: TimeInterval(created) / 1000)
            let first = message("Question \(number)", after: nil, at: date)
            data = try ConversationFileWriter.appending(first, to: data)
            data = try ConversationFileWriter.appending(ConversationEntry(
                id: UUID().uuidString.lowercased(), parentId: first.id, timestamp: ConversationTimestamp.string(milliseconds: created + 10),
                body: .sessionInfo(name: "Conversation \(number)"),
            ), to: data)
            let package = ConversationPackage.packageURL(root: root, conversationId: id, creationMilliseconds: created)
            try ConversationPackage.write(jsonl: data, attachments: [:], to: package)
            return package
        }

        private static func message(_ text: String, after parent: String?, at date: Date) -> ConversationEntry {
            let ms = ConversationTimestamp.milliseconds(of: date)
            return ConversationEntry(
                id: UUID().uuidString.lowercased(), parentId: parent, timestamp: ConversationTimestamp.string(milliseconds: ms),
                body: .message(.user(PIUserMessage(content: .text(text), timestamp: ms))),
            )
        }
    }
#endif
