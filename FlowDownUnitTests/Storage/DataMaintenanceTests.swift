//
//  DataMaintenanceTests.swift
//  FlowDownUnitTests
//

import Combine
@testable import FlowDown
import Foundation
import Storage
import Testing

/// The file and settings work behind Clean Up and Reset on the Maintenance page.
@Suite(.serialized)
struct DataMaintenanceTests {
    @Test
    func removeContents_removesEverythingInsideAndKeepsTheDirectory() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("file.txt")
        let nested = directory.appendingPathComponent("nested/deeper", isDirectory: true)
        try Data("file".utf8).write(to: file)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: nested.appendingPathComponent("item.bin"))

        DataMaintenance.removeContents(of: directory)

        #expect(FileManager.default.fileExists(atPath: directory.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test
    func removeContents_keepsTheListedItemsAndSymbolicLinks() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let kept = directory.appendingPathComponent("kept", isDirectory: true)
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: kept.appendingPathComponent("payload.asset"))
        let target = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: target) }
        try Data("target".utf8).write(to: target.appendingPathComponent("outside.txt"))
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        try Data("removed".utf8).write(to: directory.appendingPathComponent("removed.txt"))

        DataMaintenance.removeContents(of: directory, keeping: [kept])

        let names = try Set(FileManager.default.contentsOfDirectory(atPath: directory.path))
        #expect(names == ["kept", "link"])
        #expect(FileManager.default.fileExists(atPath: kept.appendingPathComponent("payload.asset").path))
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("outside.txt").path))
    }

    @Test
    func cleanUp_keepsThePayloadsTheSyncEngineIsSending() {
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL
        #expect(SyncEngine.temporaryDirectory.deletingLastPathComponent().standardizedFileURL == temporary)
    }

    @Test
    func removeAppFiles_keepsPreferencesAndTheDatabaseUntilItCloses() throws {
        let root = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        let library = root.appendingPathComponent("Library", isDirectory: true)
        let temporary = root.appendingPathComponent("tmp", isDirectory: true)
        let database = documents.appendingPathComponent("Objects.db", isDirectory: true)
        let models = documents.appendingPathComponent("Models.Local/model/content", isDirectory: true)
        let preferences = library.appendingPathComponent("Preferences", isDirectory: true)
        let caches = library.appendingPathComponent("Caches", isDirectory: true)
        let support = library.appendingPathComponent("Application Support/FlowDown/EvaluationSessions", isDirectory: true)
        for directory in [database, models, preferences, caches, support, temporary] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data("db".utf8).write(to: database.appendingPathComponent("database.db"))
        try Data("weights".utf8).write(to: models.appendingPathComponent("weights.safetensors"))
        try Data("plist".utf8).write(to: preferences.appendingPathComponent("wiki.qaq.flow.plist"))
        try Data("cache".utf8).write(to: caches.appendingPathComponent("image.png"))
        try Data("session".utf8).write(to: support.appendingPathComponent("session.json"))
        try Data("temp".utf8).write(to: temporary.appendingPathComponent("export.zip"))

        DataMaintenance.removeAppFiles(
            documents: [documents],
            library: [library],
            temporary: temporary,
            keeping: [database],
        )

        #expect(try FileManager.default.contentsOfDirectory(atPath: documents.path) == ["Objects.db"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: library.path) == ["Preferences"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: temporary.path).isEmpty)
        #expect(FileManager.default.fileExists(atPath: database.appendingPathComponent("database.db").path))
    }

    @Test
    func resetSettings_removesEveryValueOfTheDomain() throws {
        let suiteName = "DataMaintenanceTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: SyncEngine.syncEnabledDefaultsKey)
        defaults.set("value", forKey: "wiki.qaq.some.setting")
        defaults.set(Data("drafts".utf8), forKey: "wiki.qaq.conversation.editor.objects")

        DataMaintenance.resetSettings(defaults: defaults, domain: suiteName)

        #expect(defaults.persistentDomain(forName: suiteName)?.isEmpty ?? true)
        #expect(defaults.object(forKey: SyncEngine.syncEnabledDefaultsKey) == nil)
        #expect(defaults.object(forKey: "wiki.qaq.some.setting") == nil)
        #expect(defaults.object(forKey: "wiki.qaq.conversation.editor.objects") == nil)
    }

    @Test
    @MainActor
    func removeAllEditorObjects_deletesTheUnsentDraftsAndTellsTheEditor() {
        let manager = ConversationManager.shared
        let saved = manager.temporaryEditorObjects
        defer { manager.temporaryEditorObjects = saved }
        let identifier = "DataMaintenanceTests.\(UUID().uuidString)"
        var draft = RichEditorView.Object()
        draft.text = "unsent"
        manager.setRichEditorObject(identifier: identifier, draft)
        var notified = false
        let subscription = ConversationManager.removeAllEditorObjectsPublisher.sink { notified = true }
        defer { subscription.cancel() }

        manager.removeAllEditorObjects()

        #expect(manager.getRichEditorObject(identifier: identifier) == nil)
        #expect(manager.temporaryEditorObjects.isEmpty)
        #expect(notified)
    }
}

private extension DataMaintenanceTests {
    static func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DataMaintenanceTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
