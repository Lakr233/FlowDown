import Combine
@testable import FlowDown
import Foundation
import Storage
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
    func cleanUp_keepsThePayloadsTheSyncEngineIsSending() {
        #expect(SyncEngine.temporaryDirectory.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL)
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
        let keys = [SyncEngine.syncEnabledDefaultsKey, "wiki.qaq.some.setting", "wiki.qaq.conversation.editor.objects"]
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
}
