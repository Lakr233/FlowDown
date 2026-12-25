import Foundation
@testable import Storage
import Testing

/// Run with `swift test` on a Mac: its disk finds a file under other capitals too, which a simulator does not let an app see.
struct RenamedCapitalsTests {
    private final class NoScanner: DataAreaPackageScanner {
        func scan() -> DataAreaDiscovery { DataAreaDiscovery() }
        func start(onUpdate _: @escaping @Sendable (DataAreaDiscovery) -> Void, onDelta _: @escaping @Sendable (DataAreaDelta) -> Void) {}
        func triggerScan() {}
        func stop() {}
    }

    @Test(arguments: [DataAreaKind.local, .iCloud], [true, false])
    func `a conversation is one row after only the capitals of its name or folder changed`(kind: DataAreaKind, isDownloaded: Bool) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("capitals-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("FlowDown", isDirectory: true)
        let area: any DataArea = kind == .local ? LocalDataArea(rootURL: root) : ICloudDataArea(rootURL: root, identity: "icloud-1", download: { _ in })
        let index = try ConversationIndex(fileURL: folder.appendingPathComponent("index.sqlite"), rootIdentity: area.identity)
        let reconciler = ConversationIndexReconciler(area: area, index: index, scanner: NoScanner())
        defer {
            reconciler.stopAndWait()
            index.close()
        }
        func paths() throws -> [String] {
            reconciler.reconcile(discovery: LocalDirectoryPackageScanner.scanDirectories(conversationsURL: area.conversationsURL, deletedURL: area.deletedURL))
            return try index.allEntries().map(\.packagePath)
        }
        func url(_ path: String) -> URL {
            let package = area.conversationsURL.appendingPathComponent(path, isDirectory: true)
            return isDownloaded || !path.hasSuffix(".fdconv") ? package : FilesCopy.placeholderURL(for: package)
        }

        let bread = url("2025-12/recipes/bread.fdconv")
        if isDownloaded {
            let header = PISessionHeader(id: UUID().uuidString.lowercased(), timestamp: ConversationTimestamp.string(milliseconds: 1_765_785_867_123))
            try ConversationPackage.write(jsonl: ConversationFileWriter.newFile(header: header), attachments: [:], to: bread)
        } else {
            try FileManager.default.createDirectory(at: bread.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: bread)
        }
        #expect(try paths() == ["2025-12/recipes/bread.fdconv"])
        try #require(rename(url("2025-12/recipes").path, url("2025-12/Recipes").path) == 0)
        #expect(try paths() == ["2025-12/Recipes/bread.fdconv"])
        try #require(rename(url("2025-12/Recipes/bread.fdconv").path, url("2025-12/Recipes/Bread.fdconv").path) == 0)
        #expect(try paths() == ["2025-12/Recipes/Bread.fdconv"])
    }
}
