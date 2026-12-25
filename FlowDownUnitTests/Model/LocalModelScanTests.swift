import Combine
@preconcurrency @testable import FlowDown
import Foundation
import Storage
import Testing

/// The model directory will be visible in Files: whatever people do there, a scan must not destroy anything.
@Suite(.serialized)
struct LocalModelScanTests {
    private let fm = FileManager.default

    private func withManager(_ body: (ModelManager) async throws -> Void) async throws {
        try await ModelTest.withIsolatedManager("LocalModelScan", bootstrap: false, createDirs: true, gpu: true) { manager, _ in try await body(manager) }
    }

    private func rescan(_ manager: ModelManager) { manager.localModels.send(manager.scanLocalModels()) }

    /// Relative path -> bytes of every file, to prove nothing was added, changed or removed.
    private func contents(of directory: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        for path in try fm.subpathsOfDirectory(atPath: directory.path) {
            var isDirectory: ObjCBool = false
            let url = directory.appendingPathComponent(path)
            _ = fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
            result[path] = isDirectory.boolValue ? Data() : try Data(contentsOf: url)
        }
        return result
    }

    @Test
    func `a renamed folder is the same model for content, size, edit, export and delete`() async throws {
        try await withManager { manager in
            let model = ModelTest.localModel("model-a", "mlx-community/a")
            let original = try ModelTest.writeLocalModel(model, into: manager.localModelDir, files: ["weights.bin": Data(repeating: 1, count: 5)])
            rescan(manager)
            // Renamed after the scan: the remembered folder is stale and must be found again.
            let renamed = manager.localModelDir.appendingPathComponent("My Favourite")
            try fm.moveItem(at: original, to: renamed)
            #expect(manager.modelContent(for: model)?.path == renamed.appendingPathComponent("content").path)

            #expect(manager.scanLocalModels().map(\.id) == [model.id] && manager.localModelIssues.isEmpty)
            #expect(manager.calibrateLocalModelSize(identifier: model.id) == 5)
            manager.editLocalModel(identifier: model.id) { $0.context = .medium_64k }
            #expect(LocalModelFolders.readModel(in: renamed)?.context == .medium_64k && LocalModelFolders.readModel(in: renamed)?.size == 5)
            #expect(!fm.fileExists(atPath: original.path))

            let archive = try await ModelTest.pack(model: model, with: manager)
            defer { archive.cleanUp() }
            #expect(fm.fileExists(atPath: archive.url.path))

            manager.removeLocalModel(identifier: model.id)
            #expect(!fm.fileExists(atPath: renamed.path) && manager.localModels.value.isEmpty)
        }
    }

    @Test
    func `stray files and broken folders survive repeated scans and are reported`() async throws {
        try await withManager { manager in
            let root = manager.localModelDir
            let valid = try ModelTest.writeLocalModel(ModelTest.localModel("valid", "mlx-community/valid"), into: root)
            try Data("note".utf8).write(to: valid.appendingPathComponent("notes.txt"))
            try Data("loose".utf8).write(to: root.appendingPathComponent("loose.txt"))
            let noManifest = try ModelTest.writeLocalModel(ModelTest.localModel("1", "mlx-community/1"), into: root, dirName: "no-manifest")
            try fm.removeItem(at: noManifest.appendingPathComponent("manifest"))
            let badManifest = try ModelTest.writeLocalModel(ModelTest.localModel("2", "mlx-community/2"), into: root, dirName: "bad-manifest")
            let goodBytes = try Data(contentsOf: LocalModelFolders.manifestURL(in: badManifest))
            try Data("garbage".utf8).write(to: LocalModelFolders.manifestURL(in: badManifest))
            let noContent = try ModelTest.writeLocalModel(ModelTest.localModel("3", "mlx-community/3"), into: root, dirName: "no-content")
            try fm.removeItem(at: noContent.appendingPathComponent("content"))

            let before = try contents(of: root)
            let expected = [
                LocalModelIssue(folderName: "bad-manifest", reason: .unreadableManifest),
                LocalModelIssue(folderName: "no-content", reason: .missingContent),
                LocalModelIssue(folderName: "no-manifest", reason: .missingManifest),
            ]
            for _ in 0 ..< 2 {
                #expect(manager.scanLocalModels().map(\.id) == ["valid"] && manager.localModelIssues == expected)
            }
            #expect(try contents(of: root) == before)

            // A repaired folder comes back, and its issue goes away.
            try goodBytes.write(to: LocalModelFolders.manifestURL(in: badManifest))
            #expect(manager.scanLocalModels().map(\.id) == ["2", "valid"] && manager.localModelIssues == Array(expected.dropFirst()))

            // Deleting a model takes its folder with the stray file and nothing else.
            rescan(manager)
            manager.removeLocalModel(identifier: "valid")
            #expect(!fm.fileExists(atPath: valid.path))
            let others = before.filter { $0.key != "valid" && !$0.key.hasPrefix("valid/") }
            #expect(try Set(contents(of: root).keys) == Set(others.keys))
        }
    }

    @Test
    func `issues are logged when they change, not on every scan`() async throws {
        try await withManager { manager in
            let logged = ModelTest.Locked([String]())
            let folders = LocalModelFolders(directory: manager.localModelDir, log: { logged.append("\($0.rawValue) \($1)") })
            let broken = manager.localModelDir.appendingPathComponent("broken")
            try fm.createDirectory(at: broken, withIntermediateDirectories: true)
            for _ in 0 ..< 3 { folders.refresh() }
            // A person may have named the folder.
            let name = SyncLog.file("broken")
            #expect(name != "broken" && logged.value == ["ERROR local model folder not usable, kept on disk: \(name): missing manifest"])
            try fm.removeItem(at: broken)
            for _ in 0 ..< 3 { folders.refresh() }
            #expect(Array(logged.value.dropFirst()) == ["INFO local model folder issue cleared: \(name): missing manifest"])
        }
    }

    @Test
    func `two folders with one id use the same folder every time and keep both`() async throws {
        try await withManager { manager in
            let root = manager.localModelDir
            let model = ModelTest.localModel("twin", "mlx-community/twin")
            let copy = try ModelTest.writeLocalModel(model, into: root, dirName: "a copy")
            let original = try ModelTest.writeLocalModel(model, into: root)
            let before = try contents(of: root)
            for _ in 0 ..< 3 {
                rescan(manager)
                #expect(manager.localModels.value.map(\.id) == [model.id] && manager.dirForLocalModel(identifier: model.id)?.path == original.path)
                #expect(manager.localModelIssues == [LocalModelIssue(folderName: "a copy", reason: .duplicate(identifier: "twin", usedFolder: "twin"))])
            }
            #expect(try contents(of: root) == before)

            // Only the folder in use is deleted; the other one then stands on its own.
            manager.removeLocalModel(identifier: model.id)
            #expect(!fm.fileExists(atPath: original.path) && fm.fileExists(atPath: copy.path))
            #expect(manager.localModels.value.map(\.id) == [model.id] && manager.localModelIssues.isEmpty)
        }
    }

    @Test(arguments: [true, false])
    func `a manifest without an id gets one identity that survives scans, renames and edits`(emptyRatherThanMissing: Bool) async throws {
        try await withManager { manager in
            let folder = try ModelTest.writeLocalModel(ModelTest.localModel("", "mlx-community/anonymous"), into: manager.localModelDir, dirName: "anonymous")
            if !emptyRatherThanMissing {
                let url = LocalModelFolders.manifestURL(in: folder)
                var plist = try #require(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
                plist["id"] = nil
                try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: url)
            }
            rescan(manager)
            let id = try #require(manager.localModels.value.first?.id)
            #expect(UUID(uuidString: id) != nil && manager.scanLocalModels().map(\.id) == [id])
            let renamed = manager.localModelDir.appendingPathComponent("renamed")
            try fm.moveItem(at: folder, to: renamed)
            #expect(manager.scanLocalModels().map(\.id) == [id])
            manager.editLocalModel(identifier: id) { $0.context = .medium_64k }
            #expect(manager.localModels.value.map(\.id) == [id] && manager.localModels.value.first?.context == .medium_64k)
            manager.removeLocalModel(identifier: id)
            #expect(!fm.fileExists(atPath: renamed.path))
        }
    }

    @Test
    func `delete follows the manifest when folders swapped names`() async throws {
        try await withManager { manager in
            let root = manager.localModelDir
            let a = try ModelTest.writeLocalModel(ModelTest.localModel("a", "mlx-community/a"), into: root)
            let b = try ModelTest.writeLocalModel(ModelTest.localModel("b", "mlx-community/b"), into: root)
            rescan(manager)
            let swap = root.appendingPathComponent("swap")
            try fm.moveItem(at: a, to: swap)
            try fm.moveItem(at: b, to: a)
            try fm.moveItem(at: swap, to: b)
            manager.removeLocalModel(identifier: "a")
            #expect(LocalModelFolders.readModel(in: a)?.id == "b" && !fm.fileExists(atPath: b.path))
            #expect(manager.localModels.value.map(\.id) == ["b"])
            manager.removeLocalModel(identifier: "not-installed")
            #expect(fm.fileExists(atPath: a.path))
        }
    }

    @Test
    func `import replaces the renamed model, spares foreign folders and leaves no zip behind`() async throws {
        try await withManager { source in
            let model = ModelTest.localModel("imported", "mlx-community/imported")
            _ = try ModelTest.writeLocalModel(model, into: source.localModelDir, files: ["weights.bin": Data(repeating: 9, count: 3)])
            let archive = try await ModelTest.pack(model: model, with: source)
            defer { archive.cleanUp() }

            try await withManager { manager in
                // Another model sits in the folder named after the imported id. 5.x deletes a folder with any other name.
                let foreign = try ModelTest.writeLocalModel(ModelTest.localModel("foreign", "mlx-community/foreign"), into: manager.localModelDir, dirName: model.id)
                await #expect(throws: (any Error).self) { try await ModelTest.unpackAndImport(url: archive.url, with: manager).get() }
                #expect(LocalModelFolders.readModel(in: foreign)?.id == "foreign")
                #expect(try fm.contentsOfDirectory(atPath: manager.localModelDir.path) == [model.id])

                let aside = manager.localModelDownloadTempDir.appendingPathComponent("foreign")
                try fm.moveItem(at: foreign, to: aside)
                _ = try await ModelTest.unpackAndImport(url: archive.url, with: manager).get()
                let installed = try #require(manager.dirForLocalModel(identifier: model.id))
                #expect(try Set(fm.contentsOfDirectory(atPath: installed.path)) == ["manifest", "content"])

                let renamed = manager.localModelDir.appendingPathComponent("renamed")
                try fm.moveItem(at: installed, to: renamed)
                try fm.moveItem(at: aside, to: foreign)
                try Data("old".utf8).write(to: renamed.appendingPathComponent("content/weights.bin"))
                _ = try await ModelTest.unpackAndImport(url: archive.url, with: manager).get()
                #expect(try Data(contentsOf: renamed.appendingPathComponent("content/weights.bin")) == Data(repeating: 9, count: 3))
                #expect(try Set(fm.contentsOfDirectory(atPath: manager.localModelDir.path)) == ["renamed", model.id] && manager.localModelIssues.isEmpty)
            }
        }
    }
}
