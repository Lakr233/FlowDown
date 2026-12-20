import Combine
@testable import FlowDown
import Foundation
@testable import Storage
import Testing

@Suite(.serialized)
struct DataMaintenanceTests {
    @Test
    func removeContents_removesEverythingInsideAndKeepsTheDirectory() throws {
        let dir = try StorageUnitTestSupport.makeTempDir("DataMaintenanceTests")
        defer { try? FileManager.default.removeItem(at: dir) }
        try StorageUnitTestSupport.writeFiles(["file.txt": Data("file".utf8), "nested/deeper/item.bin": Data("nested".utf8)], in: dir)
        DataMaintenance.removeContents(of: dir)
        #expect(try FileManager.default.fileExists(atPath: dir.path) && FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test
    func removeContents_keepsTheListedItemsAndSymbolicLinks() throws {
        let (dir, target) = try (StorageUnitTestSupport.makeTempDir("DataMaintenanceTests"), StorageUnitTestSupport.makeTempDir("DataMaintenanceTests"))
        defer { for url in [dir, target] { try? FileManager.default.removeItem(at: url) } }
        try StorageUnitTestSupport.writeFiles(["kept/payload.asset": Data("kept".utf8), "removed.txt": Data("removed".utf8)], in: dir)
        try StorageUnitTestSupport.writeFiles(["outside.txt": Data("target".utf8)], in: target)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link"), withDestinationURL: target)
        let kept = dir.appendingPathComponent("kept", isDirectory: true)
        DataMaintenance.removeContents(of: dir, keeping: [kept])
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: dir.path)) == ["kept", "link"])
        #expect(FileManager.default.fileExists(atPath: kept.appendingPathComponent("payload.asset").path) && FileManager.default.fileExists(atPath: target.appendingPathComponent("outside.txt").path))
    }

    @Test
    func removeAppFiles_keepsPreferencesAndTheDatabaseUntilItCloses() throws {
        let root = try StorageUnitTestSupport.makeTempDir("DataMaintenanceTests")
        defer { try? FileManager.default.removeItem(at: root) }
        try StorageUnitTestSupport.writeFiles([
            "Documents/Objects.db/database.db": Data("db".utf8),
            "Documents/Models.Local/model/content/weights.safetensors": Data("weights".utf8),
            "Library/Preferences/wiki.qaq.flow.plist": Data("plist".utf8),
            "Library/Caches/image.png": Data("cache".utf8),
            "Library/Application Support/FlowDown/EvaluationSessions/session.json": Data("session".utf8),
            "tmp/export.zip": Data("temp".utf8),
        ], in: root)
        let (docs, lib, tmp) = (root.appendingPathComponent("Documents", isDirectory: true), root.appendingPathComponent("Library", isDirectory: true), root.appendingPathComponent("tmp", isDirectory: true))
        let db = docs.appendingPathComponent("Objects.db", isDirectory: true)
        DataMaintenance.removeAppFiles(documents: [docs], library: [lib], temporary: tmp, keeping: [db])
        #expect(try FileManager.default.contentsOfDirectory(atPath: docs.path) == ["Objects.db"] && FileManager.default.contentsOfDirectory(atPath: lib.path) == ["Preferences"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: tmp.path).isEmpty && FileManager.default.fileExists(atPath: db.appendingPathComponent("database.db").path))
    }

    @Test
    func resetSettings_removesEveryValueOfTheDomain() throws {
        let (defaults, suite) = try StorageUnitTestSupport.makeDefaults("DataMaintenanceTests")
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = [SyncSettings.syncEnabledDefaultsKey, "wiki.qaq.some.setting", "wiki.qaq.conversation.editor.objects"]
        defaults.set(true, forKey: keys[0])
        defaults.set("value", forKey: keys[1])
        defaults.set(Data("drafts".utf8), forKey: keys[2])
        DataMaintenance.resetSettings(defaults: defaults, domain: suite)
        #expect((defaults.persistentDomain(forName: suite)?.isEmpty ?? true) && keys.allSatisfy { defaults.object(forKey: $0) == nil })
    }

    @Test
    @MainActor
    func removeAllEditorObjects_deletesTheUnsentDraftsAndTellsTheEditor() {
        let manager = ConversationManager.shared
        let saved = manager.temporaryEditorObjects
        defer { manager.temporaryEditorObjects = saved }
        let id = "DataMaintenanceTests.\(UUID().uuidString)"
        var draft = RichEditorView.Object()
        draft.text = "unsent"
        manager.setRichEditorObject(identifier: id, draft)
        var notified = false
        let sub = ConversationManager.removeAllEditorObjectsPublisher.sink { notified = true }
        defer { sub.cancel() }
        manager.removeAllEditorObjects()
        #expect(manager.getRichEditorObject(identifier: id) == nil && manager.temporaryEditorObjects.isEmpty && notified)
    }

    @Test
    func removeTemporaryContents_preservesActiveLegacySQLiteSnapshotAndDeletesOtherTempFiles() throws {
        let workDir = try StorageUnitTestSupport.makeTempDir("DataMaintenanceWALWork")
        let walDir = try StorageUnitTestSupport.makeTempDir("DataMaintenanceWALTarget")
        let fakeTempDir = try StorageUnitTestSupport.makeTempDir("DataMaintenanceFakeTmp")
        defer {
            try? FileManager.default.removeItem(at: workDir)
            try? FileManager.default.removeItem(at: walDir)
            try? FileManager.default.removeItem(at: fakeTempDir)
        }

        // Create an uncheckpointed WAL database so LegacySQLiteReader activates a private snapshot folder.
        let seeder = try SQLiteTestSeeder(databaseDir: workDir)
        try seeder.exec("PRAGMA journal_mode = WAL")
        try seeder.exec("PRAGMA wal_autocheckpoint = 0")
        let conv = try seeder.conversationMake { $0.update(\.title, to: "WAL Protected Chat") }
        try SQLiteProbe.copyDatabaseFiles(from: workDir, to: walDir)
        seeder.close()

        let reader = LegacySQLiteReader(databaseDir: walDir)
        defer { reader.close() }
        #expect(reader.conversationList().map(\.id) == [conv.id])
        #expect(reader.usedSnapshotCopy)
        let activeSnapshot = try #require(reader.activeSnapshotDirectoryURL)
        let snapshotName = activeSnapshot.lastPathComponent
        #expect(LegacySQLiteReader.isProtectedTemporaryDirectory(snapshotName))

        // Populate a sandbox temp directory with both the active snapshot folder name and disposable temp files.
        try StorageUnitTestSupport.writeFiles([
            "\(snapshotName)/database.db": Data("live-snapshot".utf8),
            "stale-export.zip": Data("disposable".utf8),
            "FlowDownLegacySnapshot-stale-old/database.db": Data("stale".utf8),
        ], in: fakeTempDir)

        // Clean Up must skip the active snapshot folder while removing all disposable temp files and stale snapshots.
        DataMaintenance.removeTemporaryContents(in: fakeTempDir)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: fakeTempDir.path)
        #expect(remaining == [snapshotName])
        #expect(FileManager.default.fileExists(atPath: activeSnapshot.appendingPathComponent("database.db").path))
        // Reader continues serving WAL rows cleanly after Clean Up runs.
        #expect(reader.conversationWith(identifier: conv.id)?.title == "WAL Protected Chat")

        // Once the reader closes, the snapshot name is no longer protected and Clean Up clears it.
        reader.close()
        #expect(!LegacySQLiteReader.isProtectedTemporaryDirectory(snapshotName))
        DataMaintenance.removeTemporaryContents(in: fakeTempDir)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fakeTempDir.path).isEmpty)
    }
}
